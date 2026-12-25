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

llama-swap ignores those three keys (they are not its fields) and serves
only metadata, so max_tokens and default stay there for infer-models to
read, and the rest never leaves the host.

Config comes from the environment the manage-models.sh wrapper sets:
MODELS_DIR. The list and initial-models.yaml sit beside this file.
"""

import argparse
import os
import re
import sys

import yaml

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


def die(msg):
    print("ERROR: %s" % msg, file=sys.stderr)
    sys.exit(1)


# --- literal-block notes ---------------------------------------------------
# yaml.dump would turn a multi-line notes string into an escaped blob; this
# keeps it a readable "notes: |" block (and it round-trips exactly).
class Dumper(yaml.SafeDumper):
    pass


def _str_representer(dumper, data):
    style = "|" if "\n" in data else None
    return dumper.represent_scalar("tag:yaml.org,2002:str", data, style=style)


Dumper.add_representer(str, _str_representer)


# --- loading and saving ----------------------------------------------------
def load(path):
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


def save(data, path):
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
def check(data):
    problems = []

    def bad(msg):
        problems.append(msg)

    extra = set(data) - {"models"}
    if extra:
        bad("only models: may be at the top level (found: %s)" % ", ".join(sorted(extra)))
    models = data.get("models")
    if not isinstance(models, dict) or not models:
        bad("must have a non-empty models: section")
        return problems

    seen_files = {}   # path -> (sha256, license, url), to catch a file
    seen_defaults = []  # listed twice with different details
    for name, m in models.items():
        check_model(name, m, seen_files, seen_defaults, bad)
    if len(seen_defaults) > 1:
        bad("only one model can be the default (metadata.default: true), not %d"
            % len(seen_defaults))
    return problems


def check_model(name, m, seen_files, seen_defaults, bad):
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


def used_files(cmd, name, bad):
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


def check_files(name, files, seen_files, bad):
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


def check_file_entry(name, entry, seen_files, bad):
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


def check_generated(name, generated, bad):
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


def path_ok(p):
    """A path in MODELS_DIR or one subdirectory: one or two plain name
    components, neither '.' or '..'."""
    parts = p.split("/")
    if not 1 <= len(parts) <= 2:
        return False
    return all(c not in (".", "..") and PATH_NAME.match(c) for c in parts)


# --- queries ---------------------------------------------------------------
def roles(data):
    """[(name, "generalist"|"specialist")] in file order."""
    out = []
    for name, m in (data.get("models") or {}).items():
        cmd = (m or {}).get("cmd", "")
        out.append((name, "specialist" if cmd.startswith(SD + " ") else "generalist"))
    return out


def model_files(data):
    """[(path, sha256, license, url)] for every file entry, each once (a
    file two models share is listed the same way), sorted by path."""
    rows = set()
    for m in (data.get("models") or {}).values():
        for e in (m or {}).get("files") or []:
            if isinstance(e, dict):
                rows.add((e.get("path"), e.get("sha256"), e.get("license"), e.get("url")))
    return sorted(rows)


def generated_files(data):
    out = set()
    for m in (data.get("models") or {}).values():
        for p in (m or {}).get("generated") or []:
            if isinstance(p, str):
                out.add(p)
    return sorted(out)


def default_name(data):
    for name, m in (data.get("models") or {}).items():
        if isinstance(m, dict) and (m.get("metadata") or {}).get("default") is True:
            return name
    return None


def synced(data, models_dir):
    """Problems if MODELS_DIR lacks a file the list names (by SHA256SUMS),
    or a generated file. Empty when everything is there."""
    sums = {}
    sums_path = os.path.join(models_dir, "SHA256SUMS")
    if os.path.isfile(sums_path):
        with open(sums_path) as f:
            for line in f:
                parts = line.split()
                if len(parts) == 2:
                    sums[parts[1]] = parts[0]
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
def render_config(data, api_key, llama_server, sd_server,
                  generalist_port, specialist_port, models_dir):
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


# --- CLI -------------------------------------------------------------------
def models_dir():
    d = os.environ.get("MODELS_DIR")
    if not d:
        die("MODELS_DIR isn't set; run this through ./manage-models.sh, not directly.")
    return d


def cmd_check(args):
    data = load(args.file)
    problems = check(data)
    for p in problems:
        print(p, file=sys.stderr)
    if problems:
        return 1
    print("The list follows the rules.")
    return 0


def cmd_list(args):
    data = load(args.file)
    d = default_name(data)
    for name, role in roles(data):
        print("%s %s%s" % (name, role, " (default)" if name == d else ""))
    return 0


def cmd_default(args):
    data = load(args.file)
    d = default_name(data)
    if not d:
        die("no model is the default; set one with ./manage-models.sh default NAME.")
    print(d)
    return 0


def cmd_files(args):
    data = load(args.file)
    for path, sha, lic, url in model_files(data):
        print("%s %s %s %s" % (path, sha, lic, url))
    return 0


def cmd_render(args):
    data = load(args.file)
    problems = check(data)
    if problems:
        for p in problems:
            print(p, file=sys.stderr)
        die("the list breaks the rules (above).")
    md = models_dir()
    for p in synced(data, md):
        print(p, file=sys.stderr)
    if synced(data, md):
        die("MODELS_DIR doesn't have every file the list names (above).")
    if not default_name(data):
        print("WARNING: no model is the default, so vm-setup.sh will stop; set one with "
              "./manage-models.sh default NAME.", file=sys.stderr)
    text = render_config(data, args.api_key, args.llama_server, args.sd_server,
                         args.generalist_port, args.specialist_port, md)
    if args.out:
        with open(args.out, "w") as f:
            f.write(text)
    else:
        sys.stdout.write(text)
    return 0


def main():
    ap = argparse.ArgumentParser(description="manage the host's local AI model list")
    ap.add_argument("--file", default=MODELS_FILE, help=argparse.SUPPRESS)
    sub = ap.add_subparsers(dest="command", required=True)

    sub.add_parser("check", help="check the list's rules").set_defaults(func=cmd_check)
    sub.add_parser("list", help="list each model and its role").set_defaults(func=cmd_list)
    sub.add_parser("default", help="print the default model").set_defaults(func=cmd_default)
    sub.add_parser("files", help=argparse.SUPPRESS).set_defaults(func=cmd_files)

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