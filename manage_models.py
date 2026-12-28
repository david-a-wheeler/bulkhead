#!/usr/bin/env python3
"""manage-models.py: the host's local AI model list (models.local.yaml).

It owns the list's data: reading and checking it, the queries the other
scripts need (roles, files, default), rendering llama-swap's config from
it, and (in later stages) changing it. The per-model bookkeeping the old
format kept in "# file:" comments now lives in real YAML fields, so a
load-and-dump round trip keeps all of it:

  files:     the model files, as {path, sha256, license, url} entries.
  generated: chat templates this host writes rather than downloads.
  notes:     prose about the model (why a flag, what a variant does).
  ram:       expected RAM use (the weights a model loads, plus the KV
             cache its --ctx-size reserves), with the base size and the
             KV calculation it used. ./manage-models.sh ram writes it;
             list shows the total as it stands.

llama-swap ignores those three keys (they are not its fields) and serves
only metadata, so max_tokens and default stay there for infer-models to
read, and the rest never leaves the host.

Config comes from the environment the manage-models.sh wrapper sets:
MODELS_DIR. The list and initial-models.yaml sit beside this file.
"""

from __future__ import annotations

import argparse
import datetime
import hashlib
import json
import os
import re
import shutil
import struct
import subprocess
import sys
from typing import Any, Callable, NoReturn

import yaml

HF = "https://huggingface.co"
# Formats that can't run code when loaded. Pickle-based ones can, so a
# file with one of those extensions is refused before downloading.
PICKLE_EXT = (".bin", ".pt", ".pth", ".ckpt", ".pkl", ".pickle")

REPO = os.path.dirname(os.path.abspath(__file__))
MODELS_FILE = os.path.join(REPO, "models.local.yaml")
INITIAL_MODELS = os.path.join(REPO, "initial-models.yaml")

LLAMA = "${llama-server}"
SD = "${sd-server}"
# save() puts this at the top of every list it writes. A comment, so it
# doesn't need to be a field (and so the dump needs no field order); the
# cost of being a comment is that hand-written comments don't survive an
# edit, which is what it warns about.
HEADER = ("# models.local.yaml: the models this host's engine serves. manage-models.sh\n"
          "# rewrites this file, which removes comments; put prose in a model's notes.\n")
# A GGUF split into parts: NAME-00001-of-00004.gguf, and so on. llama-server
# is given the first part and loads the rest from beside it.
SPLIT = re.compile(r"-(\d{5})-of-(\d{5})\.gguf$")
# The characters the list's rules allow, per field.
NAME_CHARS = re.compile(r"[A-Za-z0-9._:-]+\Z")
PATH_NAME = re.compile(r"[A-Za-z0-9._-]+\Z")
SHA256 = re.compile(r"[0-9a-f]{64}\Z")
LICENSE = re.compile(r"[A-Za-z0-9._+-]+\Z")
URL = re.compile(r"https://[A-Za-z0-9._~:/%+=-]+\Z")
# A model file: a .gguf or .safetensors, in MODELS_DIR or one subdirectory.
MODEL_FILE_EXT = (".gguf", ".safetensors")


def die(msg: str) -> NoReturn:
    print("ERROR: %s" % msg, file=sys.stderr)
    sys.exit(1)


def warn(msg: str) -> None:
    print("WARNING: %s" % msg, file=sys.stderr)


def sha256_file(path: str) -> str:
    """A file's SHA-256, in hex."""
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def curl(args: list[str]) -> str:
    """Run curl with args, returning its stdout. Dies on failure. curl, not
    urllib, so the system CA bundle and HTTPS_PROXY apply as everywhere
    else in this repo."""
    p = subprocess.run(["curl", "-fsSL"] + list(args), capture_output=True, text=True)
    if p.returncode != 0:
        die("curl failed (%s): %s" % (p.returncode, p.stderr.strip()))
    return p.stdout


# --- literal-block notes ---------------------------------------------------
# yaml.dump would turn a multi-line notes string into an escaped blob; this
# keeps it a readable "notes: |" block (and it round-trips exactly).
class Dumper(yaml.SafeDumper):
    pass


def _str_representer(dumper: yaml.SafeDumper, data: str) -> Any:
    style = "|" if "\n" in data else None
    return dumper.represent_scalar("tag:yaml.org,2002:str", data, style=style)


Dumper.add_representer(str, _str_representer)


# --- loading and saving ----------------------------------------------------
def load(path: str) -> dict[str, Any]:
    """The list in path, as a dict. Dies if it isn't valid YAML or a mapping."""
    if not os.path.isfile(path):
        die("there's no %s yet; run ./manage-models.sh init." % os.path.basename(path))
    with open(path) as f:
        try:
            data = yaml.safe_load(f)
        except yaml.YAMLError as e:
            die("%s isn't valid YAML: %s" % (path, e))
    if not isinstance(data, dict):
        die("%s must be a mapping (its top level has keys like models:)." % path)
    return data


def save(data: dict[str, Any], path: str) -> None:
    """Write data to path as YAML: the HEADER comment, then the list, with
    notes kept as readable blocks."""
    with open(path, "w") as f:
        f.write(HEADER)
        yaml.dump(data, f, Dumper=Dumper, sort_keys=False,
                  default_flow_style=False, width=1000)


# --- the checker -----------------------------------------------------------
# The rules that keep each model behind the flags in its cmd and keep a bad
# entry out of llama-swap's config. They catch mistakes (a pasted
# --host 0.0.0.0), not a deliberate attacker: anyone who can write these
# files can change our scripts too. check returns a list of problems.
def check(data: dict[str, Any]) -> list[str]:
    problems = []

    def bad(msg: str) -> None:
        problems.append(msg)

    extra = set(data) - {"models", "archive"}
    if extra:
        bad("only models: and archive: may be at the top level (found: %s)"
            % ", ".join(sorted(extra)))
    models = data.get("models")
    if not isinstance(models, dict) or not models:
        bad("must have a non-empty models: section")
        return problems
    archive = data.get("archive")
    if archive is not None and not isinstance(archive, dict):
        bad("archive: must be a mapping of archived model entries")

    seen_files = {}     # path -> (sha256, license, url), to catch a file
    seen_defaults = []  # the models marked default, to catch more than one
    for name, m in models.items():
        check_model(name, m, seen_files, seen_defaults, bad)
    if len(seen_defaults) > 1:
        bad("only one model can be the default (metadata.default: true), not %d"
            % len(seen_defaults))
    return problems


def require_rules(data: dict[str, Any], msg: str) -> None:
    """check(data); print each problem and die if there's any."""
    problems = check(data)
    for p in problems:
        print(p, file=sys.stderr)
    if problems:
        die(msg)


def check_model(name: str, m: Any, seen_files: dict[str, tuple[Any, ...]],
                seen_defaults: list[str], bad: Callable[[str], None]) -> None:
    if not isinstance(m, dict):
        bad("%s: must be a mapping of its settings" % name)
        return
    if not NAME_CHARS.match(name):
        bad("%s: a model name may use only letters, digits, '.', '_', ':', and '-'" % name)
    if "macros" in m:
        bad("%s: a model must not set its own macros" % name)

    cmd = m.get("cmd")
    proxy = m.get("proxy")
    if not isinstance(cmd, str):
        bad("%s: needs a cmd" % name)
        return
    if cmd.startswith(LLAMA + " "):
        backend = "generalist"
        if re.search(r"--(host|port|cors-origins|api-key)([ =]|$)", cmd):
            bad("%s: cmd must not set --host, --port, --cors-origins, or --api-key" % name)
    elif cmd.startswith(SD + " "):
        backend = "specialist"
        if re.search(r" (-l|--listen-ip|--listen-port)([ =]|$)", cmd):
            bad("%s: cmd must not set -l, --listen-ip, or --listen-port" % name)
    else:
        bad("%s: cmd must start with %s or %s" % (name, LLAMA, SD))
        return

    want_proxy = "${proxy}" if backend == "generalist" else "${specialist-proxy}"
    if proxy != want_proxy:
        bad("%s: a %s needs proxy: %s" % (name, backend, want_proxy))

    caps = m.get("capabilities") or {}
    out = caps.get("out")
    ttl = m.get("ttl")
    if backend == "specialist":
        if out != ["image"]:
            bad("%s: a specialist needs capabilities.out: [image]" % name)
        if not (isinstance(ttl, int) and not isinstance(ttl, bool) and 0 < ttl <= 3600):
            bad("%s: a specialist needs a ttl of at most 3600 seconds" % name)
    else:
        if out is not None and "text" not in out:
            bad("%s: a generalist outputs text, so capabilities.out must include text" % name)
        if ttl is not None:
            bad("%s: a generalist should stay loaded, so it must not set a ttl" % name)

    ram = m.get("ram")
    if ram is not None and (not isinstance(ram, dict)
                            or not isinstance(ram.get("total"), str)
                            or not ram["total"].strip()):
        bad("%s: ram must be a mapping with a total: string;"
            " ./manage-models.sh ram %s writes it" % (name, name))

    meta = m.get("metadata") or {}
    if meta.get("default") is True:
        if backend != "generalist":
            bad("%s: only a generalist can be the default" % name)
        seen_defaults.append(name)

    used = used_files(cmd, name, bad)
    listed = check_files(name, m.get("files"), seen_files, bad)
    generated = check_generated(name, m.get("generated"), bad)
    # Each file the cmd uses must be listed, and each listed file used.
    for p in sorted(used.difference(listed, generated)):
        bad("%s: its cmd uses %s, but it has no files or generated entry for it" % (name, p))
    for p in sorted(listed.union(generated).difference(used)):
        bad("%s: it lists %s, which its cmd never uses" % (name, p))
    for p in sorted(listed.intersection(generated)):
        bad("%s: %s is both a downloaded file and a generated one" % (name, p))


def used_files(cmd: str, name: str, bad: Callable[[str], None]) -> set[str]:
    """The MODELS_DIR-relative paths cmd uses, expanding split GGUF parts."""
    used = set()
    for f in re.findall(r"\$\{models-dir\}/([^ \"\']+)", cmd):
        used.add(f)
        m = SPLIT.search(f)
        if m:
            if m.group(1) != "00001":
                bad("%s: a split GGUF's cmd must name its first part (-00001-of-...), not %s"
                    % (name, f))
                continue
            stem, total = f[:m.start()], m.group(2)
            for k in range(2, int(total) + 1):
                used.add("%s-%05d-of-%s.gguf" % (stem, k, total))
    return used


def check_files(name: str, files: Any, seen_files: dict[str, tuple[Any, ...]],
                bad: Callable[[str], None]) -> set[str]:
    """Validate a model's files list; return the set of its paths."""
    paths = set()
    if files is None:
        return paths
    if not isinstance(files, list):
        bad("%s: files must be a list" % name)
        return paths
    for entry in files:
        p = check_file_entry(name, entry, seen_files, bad)
        if p:
            paths.add(p)
    return paths


def check_file_entry(name: str, entry: Any, seen_files: dict[str, tuple[Any, ...]],
                     bad: Callable[[str], None]) -> str | None:
    if not isinstance(entry, dict):
        bad("%s: each files entry must be a mapping with path, sha256, license, and url" % name)
        return None
    path, sha, lic, url = (entry.get(k) for k in ("path", "sha256", "license", "url"))
    if not isinstance(path, str) or not path_ok(path) or not path.endswith(MODEL_FILE_EXT):
        bad("%s: a files entry's path must be a .gguf or .safetensors file in MODELS_DIR "
            "or one subdirectory of it" % name)
        return None
    if not isinstance(sha, str) or not SHA256.match(sha):
        bad("%s: %s needs a SHA-256 of 64 lowercase hex digits" % (name, path))
    if not isinstance(lic, str) or not LICENSE.match(lic):
        bad("%s: %s needs a license ID" % (name, path))
    if not isinstance(url, str) or not URL.match(url):
        bad("%s: %s needs an https URL" % (name, path))
    elif url.rsplit("/", 1)[-1] != path.rsplit("/", 1)[-1]:
        bad("%s: %s must have the same file name as its URL" % (name, path))
    key = (sha, lic, url)
    if path in seen_files and seen_files[path] != key:
        bad("%s: %s is listed with different details elsewhere" % (name, path))
    seen_files[path] = key
    return path


def check_generated(name: str, generated: Any, bad: Callable[[str], None]) -> set[str]:
    paths = set()
    if generated is None:
        return paths
    if not isinstance(generated, list):
        bad("%s: generated must be a list" % name)
        return paths
    for p in generated:
        if not isinstance(p, str) or not path_ok(p) or not p.endswith(".jinja"):
            bad("%s: each generated entry must be a .jinja chat template in MODELS_DIR "
                "or one subdirectory of it" % name)
        else:
            paths.add(p)
    return paths


def path_ok(p: str) -> bool:
    """A path in MODELS_DIR or one subdirectory: one or two plain name
    components, neither '.' or '..'."""
    parts = p.split("/")
    if not 1 <= len(parts) <= 2:
        return False
    return all(c not in (".", "..") and PATH_NAME.match(c) for c in parts)


# --- queries ---------------------------------------------------------------
def roles(data: dict[str, Any]) -> list[tuple[str, str]]:
    """[(name, "generalist"|"specialist")] in file order."""
    out = []
    for name, m in (data.get("models") or {}).items():
        cmd = (m or {}).get("cmd", "")
        out.append((name, "specialist" if cmd.startswith(SD + " ") else "generalist"))
    return out


def model_files(data: dict[str, Any]) -> list[tuple[Any, Any, Any, Any]]:
    """[(path, sha256, license, url)] for every file entry, each once (a
    file two models share is listed the same way), sorted by path."""
    rows = set()
    for m in (data.get("models") or {}).values():
        for e in (m or {}).get("files") or []:
            if isinstance(e, dict):
                rows.add((e.get("path"), e.get("sha256"), e.get("license"), e.get("url")))
    return sorted(rows)


def generated_files(data: dict[str, Any]) -> list[str]:
    out = set()
    for m in (data.get("models") or {}).values():
        for p in (m or {}).get("generated") or []:
            if isinstance(p, str):
                out.add(p)
    return sorted(out)


def default_name(data: dict[str, Any]) -> str | None:
    for name, m in (data.get("models") or {}).items():
        if isinstance(m, dict) and (m.get("metadata") or {}).get("default") is True:
            return name
    return None


def synced(data: dict[str, Any], models_dir: str) -> list[str]:
    """Problems if MODELS_DIR lacks a file the list names (by SHA256SUMS),
    or a generated file. Empty when everything is there."""
    sums = read_sums(models_dir)
    problems = []
    for path, sha, _lic, _url in model_files(data):
        if not os.path.isfile(os.path.join(models_dir, path)) or sums.get(path) != sha:
            problems.append("%s is missing, or isn't the version the list names; "
                            "run ./manage-models.sh sync." % os.path.join(models_dir, path))
    for path in generated_files(data):
        if not os.path.isfile(os.path.join(models_dir, path)):
            problems.append("%s is missing; write it with ./extract-chat-template.py."
                            % os.path.join(models_dir, path))
    return problems


# --- rendering llama-swap's config -----------------------------------------
def render_config(data: dict[str, Any], api_key: str, llama_server: str, sd_server: str,
                  generalist_port: int, specialist_port: int, models_dir: str) -> str:
    """llama-swap's config for the list: our settings, the models, and a
    group per role (each swaps within itself and leaves the other alone)."""
    members = {"generalists": [], "specialists": []}
    for name, role in roles(data):
        members["generalists" if role == "generalist" else "specialists"].append(name)
    config = {
        "healthCheckTimeout": 500,
        "logLevel": "info",
        "captureBuffer": 0,          # keep no prompts or replies
        "performance": {"disabled": True},
        "globalTTL": 86400,          # keep an idle model loaded for a day
        "includeAliasesInList": True,
        "apiKeys": [api_key],
        "macros": {
            "llama-server": ("%s --host 127.0.0.1 --port %d -ngl 99 -fa on --parallel 1 "
                             "--no-slots --cache-ram 0 --cors-origins http://cors.invalid"
                             % (llama_server, generalist_port)),
            "sd-server": "%s --listen-ip 127.0.0.1 --listen-port %d" % (sd_server, specialist_port),
            "models-dir": models_dir,
            "proxy": "http://127.0.0.1:%d" % generalist_port,
            "specialist-proxy": "http://127.0.0.1:%d" % specialist_port,
        },
        "models": data.get("models") or {},
        "routing": {"router": {"use": "group", "settings": {"groups": {
            role: {"swap": True, "exclusive": False, "members": names}
            for role, names in members.items()
        }}}},
    }
    return yaml.dump(config, Dumper=Dumper, sort_keys=False,
                     default_flow_style=False, width=1000)


# --- Hugging Face ----------------------------------------------------------
def hf_parse(url: str) -> tuple[str, str, str, str] | None:
    """If url is a Hugging Face file link (a blob or resolve link), return
    (repo, rev, path, download_url); else None."""
    if not url.startswith(HF + "/"):
        return None
    rest = url[len(HF) + 1:].split("?", 1)[0]
    parts = rest.split("/")
    if len(parts) < 4:
        die("%s isn't a link to a file in a Hugging Face model." % url)
    repo, kind, rev = parts[0] + "/" + parts[1], parts[2], parts[3]
    path = "/".join(parts[4:])
    if kind not in ("blob", "resolve"):
        die("%s isn't a link to a file in a Hugging Face model." % url)
    for part in (repo, rev, path):
        if (not part or not re.fullmatch(r"[A-Za-z0-9._/-]+", part)
                or any(c in (".", "..") for c in part.split("/"))):
            die("%s has characters I don't accept in a Hugging Face link." % url)
    return repo, rev, path, "%s/%s/resolve/%s/%s" % (HF, repo, rev, path)


def hf_file_info(repo: str, rev: str, path: str) -> tuple[str | None, int | None, str]:
    """(sha256, size, last-changed date) for one file, or (None, ...) if HF
    has no such file or publishes no SHA-256 for it."""
    out = curl(["--data-urlencode", "paths=" + path, "-d", "expand=true",
                "%s/api/models/%s/paths-info/%s" % (HF, repo, rev)])
    try:
        info = json.loads(out)[0]
    except (ValueError, IndexError):
        info = {}
    date = ((info.get("lastCommit") or {}).get("date") or "")[:19]
    return (info.get("lfs") or {}).get("oid"), info.get("size"), date


def hf_repo_info(repo: str) -> tuple[Any, str, Any, str | None]:
    """(gated, license, context_length, vision-projector path or None)."""
    out = curl(["-g", "%s/api/models/%s?expand[]=gguf&expand[]=cardData"
                "&expand[]=gated&expand[]=siblings" % (HF, repo)])
    try:
        info = json.loads(out)
    except ValueError:
        die("couldn't read %s's details from Hugging Face (it didn't answer with "
            "JSON)." % repo)
    license = (info.get("cardData") or {}).get("license") or ""
    ctx = (info.get("gguf") or {}).get("context_length")
    projectors = [s.get("rfilename", "") for s in info.get("siblings") or []
                  if re.search(r"(^|/)mmproj[^/]*\.gguf$", s.get("rfilename", ""), re.I)]

    def rank(p: str) -> int:
        pl = p.lower()
        if re.search(r"[-_.]f16\.gguf$", pl): return 0
        if re.search(r"bf16\.gguf$", pl): return 1
        if re.search(r"f32\.gguf$", pl): return 2
        return 3

    return info.get("gated"), license, ctx, (min(projectors, key=rank) if projectors else None)


# --- downloading and the records in MODELS_DIR -----------------------------
def model_file(url: str, subdir: str = "") -> str:
    """The path a URL's file goes to in MODELS_DIR: its file name, maybe in
    a subdirectory."""
    name = url.split("?", 1)[0].rsplit("/", 1)[-1]
    return subdir + "/" + name if subdir else name


def split_parts(url: str) -> list[str]:
    """If url names the first part of a split GGUF, every part's URL in
    order; else just url."""
    base = url.split("?", 1)[0]
    name = base.rsplit("/", 1)[-1]
    m = re.fullmatch(r"(.*)-00001-of-(\d{5})\.gguf", name)
    if not m:
        if re.search(r"-\d{5}-of-\d{5}\.gguf$", name):
            die("%s is part of a split GGUF; give its first part's URL (-00001-of-...)." % url)
        return [url]
    stem, total, prefix = m.group(1), m.group(2), base[:len(base) - len(name)]
    return ["%s%s-%05d-of-%s.gguf" % (prefix, stem, k, total)
            for k in range(1, int(total) + 1)]


def prepare_models_dir(models_dir: str) -> None:
    os.makedirs(models_dir, exist_ok=True)
    os.chmod(models_dir, 0o755)
    if shutil.which("tmutil"):  # keep multi-GB files out of Time Machine
        subprocess.run(["tmutil", "addexclusion", models_dir],
                       capture_output=True)  # best effort


def sums_path(models_dir: str) -> str:
    return os.path.join(models_dir, "SHA256SUMS")


def read_sums(models_dir: str) -> dict[str, str]:
    """{path: sha256} from MODELS_DIR's SHA256SUMS; empty if there's none."""
    rows = {}
    p = sums_path(models_dir)
    if os.path.isfile(p):
        with open(p) as f:
            for line in f:
                parts = line.split()
                if len(parts) == 2:
                    rows[parts[1]] = parts[0]
    return rows


def recorded_sha256(relpath: str, models_dir: str) -> str | None:
    return read_sums(models_dir).get(relpath)


def rewrite_sums(rows: dict[str, str], models_dir: str) -> None:
    tmp = sums_path(models_dir) + ".new"
    with open(tmp, "w") as f:
        for path in sorted(rows):
            f.write("%s  %s\n" % (rows[path], path))
    os.replace(tmp, sums_path(models_dir))


def record_sha256(relpath: str, sha: str | None, models_dir: str) -> None:
    """Record relpath's SHA-256 in MODELS_DIR's SHA256SUMS, or (sha None)
    forget it. SHA256SUMS records every checked file, used or not, so each
    is hashed once."""
    rows = read_sums(models_dir)
    rows.pop(relpath, None)
    if sha:
        rows[relpath] = sha
    rewrite_sums(rows, models_dir)


def have_file(relpath: str, sha: str, models_dir: str) -> bool:
    dest = os.path.join(models_dir, relpath)
    if not os.path.isfile(dest):
        return False
    rec = recorded_sha256(relpath, models_dir)
    if rec is None:
        rec = sha256_file(dest)
        record_sha256(relpath, rec, models_dir)
    return rec == sha


def reusable_file(relpath: str, sha: str, data: dict[str, Any],
                  models_dir: str) -> str | None:
    """Where MODELS_DIR already has this file by its SHA-256: a path the
    list names with it, or a file of the same name here. So adding a model
    doesn't download a file again just because its path differs."""
    for path, fsha, _lic, _url in model_files(data):
        if fsha == sha:
            return path
    if not os.path.isdir(models_dir):
        return None
    leaf = relpath.rsplit("/", 1)[-1]
    candidates = [leaf] + [d + "/" + leaf for d in sorted(os.listdir(models_dir))
                           if os.path.isdir(os.path.join(models_dir, d))]
    for cand in candidates:
        if have_file(cand, sha, models_dir):
            return cand
    return None


def fetch_model(url: str, sha: str, license: str, relpath: str, models_dir: str) -> None:
    """Download one model file to MODELS_DIR/relpath, replacing any older
    copy only once the new one passes every check. It goes to .partial
    first (a rerun resumes it), is checked against its SHA-256 and its
    first bytes (GGUF, or safetensors' header-then-"{"), and is read-only.
    Pickle-based formats, which can run code when loaded, are refused."""
    dest = os.path.join(models_dir, relpath)
    if relpath.endswith(PICKLE_EXT):
        die("%s is a pickle-based format, which can run code when loaded; "
            "refusing to download it." % relpath)
    sub = os.path.dirname(dest)
    if sub:
        os.makedirs(sub, exist_ok=True)
        os.chmod(sub, 0o755)
    print("Downloading %s" % relpath)
    partial = dest + ".partial"
    headers = dest + ".headers"
    dl = subprocess.run(["curl", "-fL", "-C", "-", "-D", headers, "-o", partial, url])
    if dl.returncode != 0:
        die("couldn't download %s (curl's exit status %d); rerunning resumes the "
            ".partial." % (relpath, dl.returncode))
    if os.path.exists(headers):
        os.unlink(headers)
    if sha256_file(partial) != sha:
        os.unlink(partial)
        die("%s doesn't match its SHA-256; removed it." % relpath)
    with open(partial, "rb") as f:
        head = f.read(9)
    if not (head[:4] == b"GGUF" or (len(head) >= 9 and head[8:9] == b"{")):
        os.unlink(partial)
        die("%s is neither GGUF nor safetensors; removed it." % relpath)
    os.chmod(partial, 0o444)
    os.replace(partial, dest)
    record_sha256(relpath, sha, models_dir)


def sync_list(data: dict[str, Any], models_dir: str) -> None:
    """Make MODELS_DIR match the list, and forget records of files that are
    gone."""
    prepare_models_dir(models_dir)
    for path, sha, license, url in model_files(data):
        if not have_file(path, sha, models_dir):
            fetch_model(url, sha, license, path, models_dir)
    rows = {path: sha for path, sha in read_sums(models_dir).items()
            if os.path.isfile(os.path.join(models_dir, path))}
    rewrite_sums(rows, models_dir)


# --- cooling period --------------------------------------------------------
def cooling_cutoff() -> str:
    days = os.environ.get("INFER_COOLING_DAYS", "")
    if not days.isdigit():
        die("config.sh's INFER_COOLING_DAYS isn't a number of days.")
    moment = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(days=int(days))
    return moment.strftime("%Y-%m-%dT%H:%M:%SZ")


def too_new(date: str, cutoff: str) -> bool:
    """True if date (an HF last-changed date) is after the cutoff, or
    unknown."""
    if not date:
        return True
    d, c = re.sub(r"\D", "", date), re.sub(r"\D", "", cutoff)
    return bool(d) and bool(c) and int(d) > int(c)


# --- prompts ---------------------------------------------------------------
def confirm(message: str, yes: bool) -> None:
    print(message)
    if yes:
        return
    if not sys.stdin.isatty():
        die("rerun with --yes to do it anyway.")
    if input("Do it anyway? [y/N] ").strip().lower() not in ("y", "yes"):
        die("left models.local.yaml as it was.")


def offer_install(script_dir: str) -> None:
    install = os.path.join(script_dir, "install-models.sh")
    if sys.stdin.isatty() and shutil.which("launchctl"):
        if input("Run ./install-models.sh now, so the engine serves this? [y/N] ").strip().lower() in ("y", "yes"):
            os.execv(install, [install])
    print("To have the engine serve this, run ./install-models.sh.")


# --- CLI -------------------------------------------------------------------
def models_dir() -> str:
    """MODELS_DIR, which must be a plain absolute path below /, since
    commands delete files under it: no trailing "/", "//", ".", or ".."."""
    d = os.environ.get("MODELS_DIR")
    if not d:
        die("MODELS_DIR isn't set; run this through ./manage-models.sh, not directly.")
    if (not d.startswith("/") or d.endswith("/") or "//" in d
            or any(part in (".", "..") for part in d.split("/"))):
        die('MODELS_DIR (%s) must be a plain absolute path below /, e.g., '
            '/Users/Shared/models.' % d)
    return d


def ensure_list() -> dict[str, Any]:
    """The list, started from initial-models.yaml if there isn't one yet."""
    if not os.path.isfile(MODELS_FILE):
        initial = load(INITIAL_MODELS)
        problems = check(initial)
        if problems:
            for p in problems:
                print(p, file=sys.stderr)
            die("initial-models.yaml breaks the rules; fix it first.")
        save(initial, MODELS_FILE)
        print("Started models.local.yaml from initial-models.yaml.")
    return load(MODELS_FILE)


def set_default_in(data: dict[str, Any], name: str) -> None:
    """Make name the only model with metadata.default: true, without
    giving the others an empty metadata section they didn't have."""
    for n, m in data["models"].items():
        if n == name:
            m.setdefault("metadata", {})["default"] = True
        elif isinstance(m.get("metadata"), dict):
            m["metadata"].pop("default", None)


def cmd_check(args: argparse.Namespace) -> int:
    data = ensure_list()
    problems = check(data)
    for p in problems:
        print(p, file=sys.stderr)
    if problems:
        return 1
    print("The list follows the rules.")
    return 0


def model_role(m: Any) -> str:
    """"generalist" or "specialist", decided by the model's cmd."""
    return "specialist" if ((m or {}).get("cmd") or "").startswith(SD + " ") else "generalist"


def fmt_ctx(n: Any) -> str | None:
    """A context length as a short string: 1048576 -> "1M", 262144 -> "256K"."""
    if not isinstance(n, int) or isinstance(n, bool) or n <= 0:
        return None
    if n >= 1048576:
        m = n / 1048576
        return "%dM" % m if m == int(m) else "%.1fM" % m
    if n >= 1024:
        k = n / 1024
        return "%dK" % k if k == int(k) else "%.1fK" % k
    return str(n)


def fmt_modality(m: Any) -> str | None:
    """What a model reads and writes, briefly: "text+image" or "text->image"."""
    caps = (m or {}).get("capabilities") or {}
    ins = caps.get("in") or []
    outs = caps.get("out") or []
    if not ins and not outs:
        return None
    reads = "+".join(ins) if ins else None
    if "image" in outs and not (ins and "image" in ins):
        return (reads + "->image") if reads else "image"
    return reads


def fmt_origin(m: Any) -> str | None:
    """metadata.company and/or metadata.country as one string, e.g.
    "Mistral AI FR". Neither set, or a model without them: None."""
    meta = (m or {}).get("metadata") or {}
    parts = [meta.get(k) for k in ("company", "country")]
    parts = [p for p in parts if isinstance(p, str) and p.strip()]
    return " ".join(parts) if parts else None


def model_summary(m: Any) -> str:
    """The one-line facts list shows beside a model: its context, what it
    reads and writes, its origin, and the total from its ram: entry. Each
    part is left out when the list doesn't say it."""
    facts = []
    ctx = fmt_ctx(((m or {}).get("capabilities") or {}).get("context"))
    if ctx:
        facts.append(ctx + " ctx")
    mod = fmt_modality(m)
    if mod:
        facts.append(mod)
    origin = fmt_origin(m)
    if origin:
        facts.append(origin)
    ram = (m or {}).get("ram")
    if isinstance(ram, dict) and isinstance(ram.get("total"), str) and ram["total"].strip():
        facts.append(ram["total"].strip())
    return ", ".join(facts)


# --- RAM estimates ----------------------------------------------------------
def _gguf_parse_kv(buf: bytes) -> dict:
    """The metadata key/value pairs of a GGUF v3 header, parsed from buf,
    which must start at the file's magic. Parsing stops at the first
    tokenizer.* key, since everything the RAM estimate needs sits before it.
    Returns {} for anything it can't read."""
    if len(buf) < 24 or buf[:4] != b"GGUF":
        return {}
    if struct.unpack("<I", buf[4:8])[0] != 3:
        return {}
    n_kv = struct.unpack("<Q", buf[16:24])[0]
    SC = {0: ("<B", 1), 1: ("<b", 1), 2: ("<H", 2), 3: ("<h", 2), 4: ("<I", 4),
          5: ("<i", 4), 6: ("<f", 4), 10: ("<Q", 8), 11: ("<q", 8), 12: ("<d", 8)}

    def elem(o, t):
        if t == 8:
            n = struct.unpack("<Q", buf[o:o + 8])[0]
            return buf[o + 8:o + 8 + n].decode("utf-8", "replace"), o + 8 + n
        if t == 7:
            return bool(buf[o]), o + 1
        if t in SC:
            fmt, sz = SC[t]
            return struct.unpack(fmt, buf[o:o + sz])[0], o + sz
        raise ValueError("element type %d" % t)

    def val(o):
        t = struct.unpack("<I", buf[o:o + 4])[0]
        o += 4
        if t == 9:
            et = struct.unpack("<I", buf[o:o + 4])[0]
            n = struct.unpack("<Q", buf[o + 4:o + 12])[0]
            o += 12
            if n > 4096:
                raise ValueError("array too long")
            items = []
            for _ in range(n):
                v, o = elem(o, et)
                items.append(v)
            return items, o
        return elem(o, t)

    out = {}
    o = 24
    for _ in range(n_kv):
        try:
            n = struct.unpack("<Q", buf[o:o + 8])[0]
            k = buf[o + 8:o + 8 + n].decode("utf-8", "replace")
            o += 8 + n
            if k.startswith("tokenizer."):
                break
            v, o = val(o)
            out[k] = v
        except (struct.error, ValueError, IndexError):
            break
    return out


def gguf_kv_cache_params(path: str):
    """(n_layers_with_kv, n_layers, n_kv_heads, key_len, val_len) from a
    GGUF's header, or None when it can't be read or lacks those keys. Only
    the header is read, so this stays cheap even for a multi-gigabyte
    file.

    n_layers_with_kv counts only the layers that keep a per-token KV
    cache: a hybrid model's recurrent (SSM / linear attention) layers keep
    a fixed-size state instead, whatever the context grows to. The header
    says which layers those are with attention.recurrent_layers, else
    llama.cpp's own rule from full_attention_interval (a layer is
    recurrent when (i + 1) % interval != 0, see qwen4exp.cpp and
    qwen3next.cpp); with neither, every layer keeps one."""
    try:
        with open(path, "rb") as f:
            meta = _gguf_parse_kv(f.read(1 << 20))
    except OSError:
        return None
    arch = meta.get("general.architecture")
    if not isinstance(arch, str):
        return None

    def num(suffix):
        v = meta.get(arch + suffix)
        if isinstance(v, list):
            v = v[0] if v else None
        return v if isinstance(v, int) and not isinstance(v, bool) else None

    n_layers = num(".block_count")
    n_kv = num(".attention.head_count_kv")
    if n_kv is None:
        n_kv = num(".attention.head_count")
    key_len = num(".attention.key_length")
    val_len = num(".attention.value_length")
    if not n_layers or not n_kv or not key_len:
        return None
    rec = meta.get(arch + ".attention.recurrent_layers")
    if isinstance(rec, list) and len(rec) == n_layers:
        n_with_kv = sum(1 for r in rec if r is not True)
    else:
        interval = num(".full_attention_interval")
        if interval and interval > 1:
            n_with_kv = sum(1 for i in range(n_layers) if (i + 1) % interval == 0)
        else:
            n_with_kv = n_layers
    return n_with_kv, n_layers, n_kv, key_len, (val_len or key_len)


def kv_cache_bytes(params, ctx: int, dtype_bytes: int = 2) -> int:
    """The KV cache llama.cpp reserves for ctx tokens: every layer that
    keeps a per-token cache gets the whole context, so n_layers_with_kv *
    ctx * n_kv_heads * (key_len + val_len) * dtype_bytes, K and V together
    at dtype_bytes each (2, F16, llama.cpp's default, unless cmd's
    --cache-type-k/v says otherwise)."""
    n_with_kv, _n_layers, n_kv, key_len, val_len = params
    return n_with_kv * ctx * n_kv * (key_len + val_len) * dtype_bytes


def loaded_model_files(m: Any) -> list[str]:
    """The MODELS_DIR-relative model files (not chat templates) a model's
    cmd loads, with a split GGUF expanded to all its parts."""
    out = []
    for f in re.findall(r"\$\{models-dir\}/([^ \"\']+)", (m or {}).get("cmd") or ""):
        if not f.endswith(MODEL_FILE_EXT):
            continue
        mt = SPLIT.search(f)
        if mt:
            stem, total = f[:mt.start()], mt.group(2)
            out += ["%s-%05d-of-%s.gguf" % (stem, k, total)
                    for k in range(1, int(total) + 1)]
        else:
            out.append(f)
    return out


def _main_gguf(m: Any, models_dir: str):
    """The main GGUF (cmd's --model) a model's cmd hands to --model, when
    it is present; its header carries the KV-cache parameters."""
    mt = re.search(r"--model \$\{models-dir\}/(\S+)", (m or {}).get("cmd") or "")
    if not mt:
        return None
    p = os.path.join(models_dir, mt.group(1))
    return p if os.path.isfile(p) else None


def cache_dtype_bytes(cmd: str) -> int:
    """Bytes per KV-cache value: 2 (F16, llama.cpp's default) unless cmd
    sets --cache-type-k/v to a q8_0/q8_1 (1). An unknown type counts as 2."""
    mt = re.search(r"--cache-type-[kv][ =](\S+)", cmd or "")
    if mt and mt.group(1) in ("q8_0", "q8_1"):
        return 1
    return 2


def ram_fields(m: Any, models_dir: str) -> dict[str, str] | None:
    """The ram: entry for one model, or None when it has no files here to
    size (e.g. an archived model never downloaded).

    Expected RAM, not disk use: the base is the size of the model files
    cmd loads, which for quantized GGUF is what llama.cpp holds in RAM
    (quantized weights are stored as they're written to disk), plus the KV
    cache the server reserves for cmd's --ctx-size, computed from the main
    GGUF's header. Recurrent (SSM / linear attention) layers keep a
    fixed-size state instead of a per-token cache, and the estimate counts
    only the layers that keep one. It ignores those fixed states (they're
    small and don't grow with the context), qwen4exp's indexer cache, and
    compute buffers, so treat it as close, not exact."""
    base, count = 0, 0
    for rel in loaded_model_files(m):
        p = os.path.join(models_dir, rel)
        if not os.path.isfile(p):
            return None
        base += os.path.getsize(p)
        count += 1
    kv, kv_note = 0, None
    cmd = (m or {}).get("cmd") or ""
    mt = re.search(r"--ctx-size[ =](\d+)", cmd)
    if not mt:
        kv_note = "none (cmd sets no --ctx-size)"
    else:
        ctx = int(mt.group(1))
        main = _main_gguf(m, models_dir)
        params = gguf_kv_cache_params(main) if main else None
        if params:
            dtype = cache_dtype_bytes(cmd)
            kv = kv_cache_bytes(params, ctx, dtype)
            n_with_kv, n_layers, n_kv, key_len, val_len = params
            layers = ("%d of %d layers" % (n_with_kv, n_layers)
                      if n_with_kv != n_layers else "%d layers" % n_layers)
            kv_note = ("%s x %d kv heads x %d dims x %d tokens"
                       " x %d bytes" % (layers, n_kv, key_len + val_len,
                                        ctx, dtype))
        else:
            kv_note = "unknown (the main GGUF's header can't be read)"
    return {
        "total": "~" + human_size(base + kv),
        "base": "~%s (%d model file%s cmd loads)" % (human_size(base), count,
                                                      "" if count == 1 else "s"),
        "kv": ("~%s = %s" % (human_size(kv), kv_note)) if kv else kv_note,
    }


def cmd_list(args: argparse.Namespace) -> int:
    data = ensure_list()
    d = default_name(data)

    def rows(models: Any, default: str | None) -> list[tuple[str, str]]:
        out = []
        for name, m in (models or {}).items():
            label = name + " " + model_role(m) + (" (default)" if name == default else "")
            out.append((label, model_summary(m)))
        return out

    def show(rs: list[tuple[str, str]], header: str | None = None) -> None:
        if header:
            print(header)
        for label, summary in rs:
            print(label + "  " + summary)

    if getattr(args, "all", False):
        show(rows(data.get("models"), d), "Active:")
        if data.get("archive"):
            print()
            show(rows(data["archive"], None), "Archived:")
    elif getattr(args, "archived", False):
        show(rows(data.get("archive"), None), "Archived:")
    else:
        show(rows(data.get("models"), d))
    return 0


def cmd_ram(args: argparse.Namespace) -> int:
    """Estimate each model's (or one named model's) expected RAM use and
    store it as its ram: entry, so list shows it and the entry keeps the
    base size and KV calculation it came from."""
    data = ensure_list()
    md = models_dir()
    models = data.get("models") or {}
    if args.name and args.name not in models:
        die("%s isn't in the list (./manage-models.sh list --all shows it)." % args.name)
    for name in [args.name] if args.name else list(models):
        ram = ram_fields(models[name], md)
        if ram is None:
            print("%s: skipped, its files aren't in MODELS_DIR;"
                  " run ./manage-models.sh sync first." % name)
            continue
        models[name]["ram"] = ram
        print("%s: %s (%s + %s)" % (name, ram["total"], ram["base"], ram["kv"]))
    require_rules(data, "the list's rules refused what ram wrote.")
    save(data, MODELS_FILE)
    return 0


def cmd_default(args: argparse.Namespace) -> int:
    data = ensure_list()
    if not args.name:
        d = default_name(data)
        if not d:
            die("no model is the default; set one with ./manage-models.sh default NAME.")
        print(d)
        return 0
    if dict(roles(data)).get(args.name) != "generalist":
        die("models.local.yaml has no generalist named %s." % args.name)
    set_default_in(data, args.name)
    require_rules(data, "making %s the default broke the list's rules." % args.name)
    save(data, MODELS_FILE)
    print("%s is now the default. Once the engine serves this, compart pi uses it the "
          "next time it starts." % args.name)
    offer_install(REPO)
    return 0


def cmd_files(args: argparse.Namespace) -> int:
    data = ensure_list()
    for path, sha, lic, url in model_files(data):
        print("%s %s %s %s" % (path, sha, lic, url))
    return 0


def cmd_init(args: argparse.Namespace) -> int:
    if os.path.isfile(MODELS_FILE):
        print("models.local.yaml already exists.")
    else:
        ensure_list()
    return 0


def cmd_sync(args: argparse.Namespace) -> int:
    data = ensure_list()
    require_rules(data, "models.local.yaml breaks the rules (above).")
    md = models_dir()
    sync_list(data, md)
    print("%s has every file models.local.yaml names." % md)
    unused = unused_files(data, md)
    if unused:
        print("%d files there aren't used by any model; ./manage-models.sh prune lists "
              "them." % len(unused))
    return 0


def cmd_remove(args: argparse.Namespace) -> int:
    data = ensure_list()
    name = args.name
    if name not in data["models"]:
        die("models.local.yaml has no model named %s." % name)
    if default_name(data) == name:
        confirm("%s is the default model. Without a default, compart pi won't pick a "
                "model until you set one (./manage-models.sh default NAME)." % name,
                args.yes)
    if len(data["models"]) == 1:
        confirm("%s is the last model. With none, install-models.sh refuses to install "
                "anything until you add one." % name, args.yes)
    data.setdefault("archive", {})[name] = data["models"].pop(name)
    save(data, MODELS_FILE)
    print("Removed %s from models.local.yaml; it's archived under archive:, so "
          "./manage-models.sh restore %s brings it back. Its files stay in MODELS_DIR; "
          "./manage-models.sh prune lists the files no model uses." % (name, name))
    offer_install(REPO)
    return 0


def cmd_restore(args: argparse.Namespace) -> int:
    data = ensure_list()
    name = args.name
    archive = data.get("archive") or {}
    if name not in archive:
        die("no model is archived under %s." % name)
    if name in data["models"]:
        die("there's already a model named %s." % name)
    entry = archive.pop(name)
    if not archive:
        data.pop("archive", None)
    data["models"][name] = entry
    require_rules(data, "restoring %s breaks the rules." % name)
    save(data, MODELS_FILE)
    print("Restored %s. Run ./manage-models.sh sync to fetch its files if they're "
          "gone." % name)
    return 0


def cmd_update(args: argparse.Namespace) -> int:
    data = ensure_list()
    md = models_dir()
    path = args.file
    entries = [e for m in data["models"].values() for e in (m.get("files") or [])
               if e.get("path") == path]
    if not entries:
        die("no model in models.local.yaml uses %s." % path)
    parsed = hf_parse(entries[0].get("url", ""))
    if not parsed:
        die("%s isn't from Hugging Face, so I can't update it; change its files entry "
            "by hand, then run ./manage-models.sh sync." % path)
    repo, rev, fpath, _dl = parsed
    sha, _size, date = hf_file_info(repo, rev, fpath)
    if not sha:
        die("%s no longer exists (or has no SHA-256)." % path)
    if sha == entries[0].get("sha256"):
        print("%s is up to date." % path)
        return 0
    if too_new(date, cooling_cutoff()) and not args.force:
        die("%s changed %s, less than INFER_COOLING_DAYS (%s) days ago. Wait, or rerun "
            "with --force." % (path, date, os.environ.get("INFER_COOLING_DAYS")))
    for e in entries:
        e["sha256"] = sha
    sync_list(data, md)
    save(data, MODELS_FILE)
    print("Updated %s to the version from %s." % (path, date))
    return 0


def cmd_outdated(args: argparse.Namespace) -> int:
    data = ensure_list()
    cutoff = cooling_cutoff()
    checked = actionable = 0
    for path, sha, _lic, url in model_files(data):
        parsed = hf_parse(url)
        if not parsed:
            if not args.quiet:
                print("%s: not from Hugging Face, so I can't check it." % path)
            continue
        repo, rev, fpath, _dl = parsed
        new_sha, _size, date = hf_file_info(repo, rev, fpath)
        checked += 1
        if not new_sha:
            actionable += 1
            print("%s: GONE; %s no longer exists (or has no SHA-256)." % (path, url))
        elif new_sha == sha:
            if not args.quiet:
                print("%s: up to date." % path)
        elif too_new(date, cutoff):
            if not args.quiet:
                print("%s: changed %s, less than %s days ago; wait to update it."
                      % (path, date, os.environ.get("INFER_COOLING_DAYS")))
        else:
            actionable += 1
            print("%s: UPDATE AVAILABLE (changed %s); run ./manage-models.sh update %s"
                  % (path, date, path))
    if args.quiet:
        print("Checked %d model files on Hugging Face; %d to act on." % (checked, actionable))
    return 0


def unused_files(data: dict[str, Any], models_dir: str) -> list[str]:
    """Files in MODELS_DIR no model uses (not our records, not hidden)."""
    if not os.path.isdir(models_dir):
        return []
    used = set(p for p, _s, _l, _u in model_files(data)) | set(generated_files(data))
    out = []
    for dirpath, _dirs, files in os.walk(models_dir):
        for fn in files:
            if fn.startswith("."):
                continue
            rel = os.path.relpath(os.path.join(dirpath, fn), models_dir)
            if rel in ("SHA256SUMS", "README.txt"):
                continue
            if rel not in used:
                out.append(rel)
    return sorted(out)


def human_size(n: int) -> str:
    size = float(n)
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if size < 1024:
            return "%d %s" % (size, unit) if unit == "B" else "%.1f %s" % (size, unit)
        size /= 1024


def explain_unused(relpath: str, models_dir: str) -> None:
    size = human_size(os.path.getsize(os.path.join(models_dir, relpath)))
    if relpath.endswith(".partial"):
        print("  %s (%s): an unfinished download; rerun what started it to finish it."
              % (relpath, size))
    elif relpath.endswith(".jinja"):
        print("  %s (%s): a chat template, e.g., from ./extract-chat-template.py" % (relpath, size))
        print("    To serve it: add --chat-template ${models-dir}/%s to a generalist's "
              "cmd, and a generated entry for it." % relpath)
    elif relpath.endswith(".gguf"):
        print("  %s (%s)" % (relpath, size))
        print("    To serve it: ./manage-models.sh add NAME [--dir DIR] URL")
    else:
        print("  %s (%s)" % (relpath, size))
        print("    To serve it: name its URL in a specialist's --sd-args: "
              "./manage-models.sh add NAME [--dir DIR] --sd-args ARGS")


def cmd_prune(args: argparse.Namespace) -> int:
    data = ensure_list()
    md = models_dir()
    if args.file and not args.delete:
        die("prune names a file only with --delete; run ./manage-models.sh prune to "
            "list what no model uses.")
    unused = unused_files(data, md)
    if args.file:
        if args.file not in unused:
            die("%s isn't a file in %s that no model uses; ./manage-models.sh prune "
                "lists those." % (args.file, md))
        unused = [args.file]
    if not unused:
        print("Every file in %s is used by a model in models.local.yaml." % md)
        return 0
    if not args.delete:
        print("No model in models.local.yaml uses these files in %s:" % md)
        for f in unused:
            explain_unused(f, md)
        print("After adding a model, run ./install-models.sh to serve it. A file that's "
              "already here isn't downloaded again.")
        print("To delete one: ./manage-models.sh prune --delete FILE")
        print("To delete them all: ./manage-models.sh prune --delete")
        return 0
    for f in unused:
        os.unlink(os.path.join(md, f))
        record_sha256(f, None, md)
        sub = os.path.dirname(f)
        if sub:
            try:
                os.rmdir(os.path.join(md, sub))
            except OSError:
                pass
        print("Deleted %s." % f)
    return 0


def cmd_add(args: argparse.Namespace) -> int:
    data = ensure_list()
    md = models_dir()
    serve = args.name
    if serve in data["models"]:
        die("there's already a model named %s." % serve)
    if args.sd_args:
        for opt, val in (("--ctx", args.ctx), ("--max", args.max), ("--sha256", args.sha256),
                         ("--license", args.license), ("--mmproj", args.mmproj)):
            if val is not None:
                die("%s is for a generalist; with --sd-args, give none." % opt)
        if args.no_mmproj or args.default:
            die("--no-mmproj and --default are for a generalist; with --sd-args, give "
                "none.")
    elif args.ttl is not None:
        die("--ttl is for a specialist; a generalist stays loaded.")

    ctx_holder = {"ctx": None}
    seen_paths: set[str] = set()

    def resolve(given: str, subdir: str, require_hf: bool) -> dict[str, Any]:
        size = 0
        parsed = hf_parse(given)
        if parsed:
            repo, rev, fpath, url = parsed
            gated, hf_license, hf_ctx, _mm = hf_repo_info(repo)
            if gated is not False:
                die("%s is gated (accept its terms on Hugging Face first), and this "
                    "doesn't handle Hugging Face tokens." % repo)
            sha, hf_size, _date = hf_file_info(repo, rev, fpath)
            if not sha:
                die("Hugging Face has no file %s in %s at %s, or publishes no SHA-256 "
                    "for it." % (fpath, repo, rev))
            if args.sha256 and args.sha256 != sha:
                die("--sha256 doesn't match the SHA-256 Hugging Face publishes (%s)." % sha)
            license = args.license or hf_license
            size = hf_size or 0
            if ctx_holder["ctx"] is None and hf_ctx is not None:
                ctx_holder["ctx"] = hf_ctx
        else:
            if require_hf:
                die("%s isn't a Hugging Face file link; with --sd-args, each file must "
                    "come from Hugging Face." % given)
            if not given.startswith("https://"):
                die("the URL must use https.")
            if not args.sha256:
                die("for a URL outside Hugging Face, give --sha256 (from its publisher).")
            url, sha, license = given, args.sha256, args.license
        license = license or "NOASSERTION"
        if not re.fullmatch(r"[A-Za-z0-9._~:/%+=-]+", url):
            die("%s has characters I won't put in models.local.yaml." % url)
        if not re.fullmatch(r"[0-9a-f]{64}", sha or ""):
            die("the SHA-256 must be 64 lowercase hex digits.")
        if not re.fullmatch(r"[A-Za-z0-9._+-]+", license):
            die('"%s" isn\'t a license ID; give one with --license (e.g., apache-2.0).'
                % license)
        relpath = model_file(url, subdir)
        if not relpath.endswith((".gguf", ".safetensors")):
            die("%s isn't a .gguf or .safetensors file." % relpath)
        reused = reusable_file(relpath, sha, data, md)
        if reused:
            if reused != relpath:
                print("Reusing %s for %s, since it's the same file." % (reused, relpath))
            relpath, size = reused, 0
        listed = next((e for m in data["models"].values() for e in (m.get("files") or [])
                       if e.get("path") == relpath), None)
        if listed:
            if listed.get("sha256") != sha:
                die("another model already uses %s, in a different version; to get the "
                    "newer one, run ./manage-models.sh update %s" % (relpath, relpath))
            url, license = listed.get("url"), listed.get("license")
        if relpath in seen_paths:
            die("the URLs name %s twice (or two files with that name)." % relpath)
        seen_paths.add(relpath)
        return {"given": given, "url": url, "sha256": sha, "license": license,
                "path": relpath, "size": size}

    subdir = args.dir
    if args.sd_args:
        if args.url:
            die("with --sd-args, give no model URL.")
        ttl = 600 if args.ttl is None else args.ttl
        if not (isinstance(ttl, int) and 1 <= ttl <= 3600):
            die("--ttl must be a whole number of seconds, 1 to 3600.")
        subdir = subdir or serve
        desc = args.desc or serve
        words = args.sd_args.split()
        urls = [w for w in words if w.startswith("https://")]
        if not urls:
            die("--sd-args names no model file; write each one as its Hugging Face URL.")
        for w in words:
            if not w.startswith("https://") and not re.fullmatch(r"[A-Za-z0-9._=:+-]+", w):
                die("--sd-args may use only letters, digits, '.', '_', '=', ':', '+', and "
                    "'-', except in URLs: %s" % w)
        files = [resolve(u, subdir, True) for u in urls]
        by_given = {f["given"]: f for f in files}
        cmd = ("${sd-server} " + " ".join(
            "${models-dir}/" + by_given[w]["path"] if w.startswith("https://") else w
            for w in words))
        model = {"name": desc, "cmd": cmd, "proxy": "${specialist-proxy}", "ttl": ttl,
                 "checkEndpoint": "/v1/models",
                 "capabilities": {"in": ["text"], "out": ["image"]},
                 "files": [{k: f[k] for k in ("path", "sha256", "license", "url")}
                           for f in files]}
        kind = "specialist"
    else:
        if not args.url:
            die("give the model file's URL.")
        if args.mmproj and args.no_mmproj:
            die("give --mmproj or --no-mmproj, not both.")
        urls = split_parts(args.url)
        split = len(urls) > 1
        if split and args.sha256:
            die("--sha256 is for one file, and %s is the first of several." % args.url)
        mmproj = args.mmproj
        if not mmproj and not args.sha256 and not args.no_mmproj:
            parsed = hf_parse(args.url)
            if parsed:
                _g, _lic, _ctx, auto = hf_repo_info(parsed[0])
                if auto:
                    mmproj = "%s/%s/resolve/%s/%s" % (HF, parsed[0], parsed[1], auto)
                    print("%s has a vision projector (%s), so %s will read images too; "
                          "--no-mmproj skips it." % (parsed[0], auto, serve))
        if mmproj and args.sha256:
            die("--sha256 is for one file; with --mmproj, both files must come from "
                "Hugging Face.")
        subdir = subdir or (serve if (mmproj or split) else "")
        if mmproj:
            urls = urls + [mmproj]
        files = [resolve(u, subdir, False) for u in urls]
        main_f, mm_f = files[0], (files[-1] if mmproj else None)
        if not main_f["path"].endswith(".gguf"):
            die("llama-server only serves GGUF files.")
        if mm_f and not mm_f["path"].endswith(".gguf"):
            die("--mmproj must be a GGUF file.")
        ctx = args.ctx if args.ctx is not None else ctx_holder["ctx"]
        if ctx is None:
            die("Hugging Face doesn't say %s's context length; give --ctx." % main_f["path"])
        ctx = int(ctx)
        maxtok = min(32768, ctx) if args.max is None else args.max
        if maxtok > ctx:
            die("--max (%d) is more than the context window (%d)." % (maxtok, ctx))
        desc = args.desc or re.sub(r"-00001-of-\d+$", "",
                                   os.path.basename(main_f["path"])[:-5])
        caps = {"context": ctx}
        if mm_f:
            caps["in"], caps["out"] = ["text", "image"], ["text"]
        cmd = ("${llama-server} --model ${models-dir}/%s%s --ctx-size %d"
               % (main_f["path"],
                  " --mmproj ${models-dir}/%s" % mm_f["path"] if mm_f else "", ctx))
        model = {"name": desc, "cmd": cmd, "proxy": "${proxy}", "capabilities": caps,
                 "metadata": {"max_tokens": maxtok},
                 "files": [{k: f[k] for k in ("path", "sha256", "license", "url")}
                           for f in files]}
        kind = "generalist"

    if subdir and not re.fullmatch(r"[A-Za-z0-9._-]+", subdir):
        die("--dir must be one directory name (letters, digits, '.', '_', and '-').")
    data["models"][serve] = model
    if args.default:
        set_default_in(data, serve)
    require_rules(data, "the new entry for %s breaks the rules." % serve)

    # Check there's room, then download every file before changing the list,
    # so a failure leaves it as it was; a rerun skips files already here.
    prepare_models_dir(md)
    need = sum(f["size"] for f in files
               if not (os.path.isfile(os.path.join(md, f["path"]))
                       and recorded_sha256(f["path"], md) == f["sha256"]))
    avail = shutil.disk_usage(md).free
    if need >= avail:
        die("the files need %d GiB, but only %d GiB is free." % (need // 2**30, avail // 2**30))
    sync_list(data, md)
    save(data, MODELS_FILE)
    for f in files:
        if f["license"] == "NOASSERTION":
            warn("no license was published for %s, so I recorded NOASSERTION; check the "
                 "license before you use it." % f["path"])
        elif f["license"] == "other":
            print('%s\'s license is "other"; read it on Hugging Face before you use it.'
                  % f["path"])
    if kind == "specialist":
        print("Added %s to models.local.yaml as a specialist." % serve)
    else:
        print("Added %s to models.local.yaml; you may want to add its sampling defaults "
              "there." % serve)
        print("Once the engine serves it, pi lists it the next time compart pi starts.")
    offer_install(REPO)
    return 0


def cmd_render(args: argparse.Namespace) -> int:
    data = ensure_list()
    require_rules(data, "the list breaks the rules (above).")
    md = models_dir()
    problems = synced(data, md)
    for p in problems:
        print(p, file=sys.stderr)
    if problems:
        die("MODELS_DIR doesn't have every file the list names (above).")
    if not default_name(data):
        warn("no model is the default, so vm-setup.sh will stop; set one with "
             "./manage-models.sh default NAME.")
    text = render_config(data, args.api_key, args.llama_server, args.sd_server,
                         args.generalist_port, args.specialist_port, md)
    if args.out:
        with open(args.out, "w") as f:
            f.write(text)
    else:
        sys.stdout.write(text)
    return 0


def main() -> NoReturn:
    ap = argparse.ArgumentParser(description="manage the host's local AI model list")
    sub = ap.add_subparsers(dest="command", required=True)

    sub.add_parser("check", help="check the list's rules").set_defaults(func=cmd_check)
    lp = sub.add_parser("list", help="list each model, its role, and key facts")
    lp.add_argument("--archived", action="store_true",
                    help="list the archived models instead of the active ones")
    lp.add_argument("--all", action="store_true",
                    help="list the active and the archived models")
    lp.set_defaults(func=cmd_list)
    sub.add_parser("init", help=argparse.SUPPRESS).set_defaults(func=cmd_init)
    sub.add_parser("sync", help="download the list's missing files").set_defaults(func=cmd_sync)
    sub.add_parser("files", help=argparse.SUPPRESS).set_defaults(func=cmd_files)

    d = sub.add_parser("default", help="print the default model, or set it")
    d.add_argument("name", nargs="?")
    d.set_defaults(func=cmd_default)

    a = sub.add_parser("add", help="add a generalist (URL) or specialist (--sd-args)")
    a.add_argument("name")
    a.add_argument("url", nargs="?")
    a.add_argument("--dir")
    a.add_argument("--ctx", type=int)
    a.add_argument("--max", type=int)
    a.add_argument("--desc")
    a.add_argument("--sha256")
    a.add_argument("--license")
    a.add_argument("--default", action="store_true")
    a.add_argument("--mmproj")
    a.add_argument("--no-mmproj", action="store_true")
    a.add_argument("--sd-args")
    a.add_argument("--ttl", type=int)
    a.set_defaults(func=cmd_add)

    r = sub.add_parser("remove", help="remove a model (archives it)")
    r.add_argument("name")
    r.add_argument("--yes", action="store_true")
    r.set_defaults(func=cmd_remove)

    rs = sub.add_parser("restore", help="bring back an archived model")
    rs.add_argument("name")
    rs.set_defaults(func=cmd_restore)

    u = sub.add_parser("update", help="update a file to its publisher's newest version")
    u.add_argument("file")
    u.add_argument("--force", action="store_true")
    u.set_defaults(func=cmd_update)

    o = sub.add_parser("outdated", help="list files whose publishers changed them")
    o.add_argument("--quiet", action="store_true")
    o.set_defaults(func=cmd_outdated)

    p = sub.add_parser("prune", help="list or delete files no model uses")
    p.add_argument("file", nargs="?")
    p.add_argument("--delete", action="store_true")
    p.set_defaults(func=cmd_prune)

    rm = sub.add_parser("ram", help="estimate each model's RAM use (files it loads + KV cache) and store it")
    rm.add_argument("name", nargs="?", help="one model; the default is every model in the list")
    rm.set_defaults(func=cmd_ram)
    r = sub.add_parser("render", help="render llama-swap's config")
    r.add_argument("--api-key", required=True)
    r.add_argument("--llama-server", required=True)
    r.add_argument("--sd-server", required=True)
    r.add_argument("--generalist-port", type=int, required=True)
    r.add_argument("--specialist-port", type=int, required=True)
    r.add_argument("--out")
    r.set_defaults(func=cmd_render)

    args = ap.parse_args()
    sys.exit(args.func(args))


if __name__ == "__main__":
    main()