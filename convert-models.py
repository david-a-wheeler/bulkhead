#!/usr/bin/env python3
# convert-models.py: ONE-USE. Converts a models.local.yaml in the old
# format to the new one, then this file is dead; delete it once every
# host's list is converted.
#
# The old format kept each model's files and prose in comment lines
# ("# file: PATH SHA LICENSE URL", "# generated: PATH", and free comments).
# The new format keeps them in real fields (files, generated, notes), so a
# load-and-dump by manage-models.sh preserves them. This converts:
#   - each active model's "# file:"/"# generated:" lines into its files
#     and generated fields, and its free comments into one notes block;
#   - the header rules doc is dropped (manage-models.sh's save() adds the
#     standard header, and the rules live in initial-models.yaml);
#   - models commented out with a "## " prefix become entries under the
#     list's archive: field, with the explanatory comments above them kept
#     as their notes, so "manage-models.sh restore NAME" brings one back.
#     A block that doesn't parse as exactly one model is kept verbatim at
#     the end of the file instead, with a warning.
#
# Usage: convert-models.py [INPUT] [OUTPUT]
#   INPUT   the list to convert (default: models.local.yaml beside this
#           file). OUTPUT defaults to converting INPUT in place, after
#           copying it to INPUT.bak.
# TRANSITION(2026-12-24):
import os
import re
import shutil
import sys
import textwrap

try:
    import yaml
except ImportError:
    sys.exit("ERROR: this needs PyYAML. Run it with the venv python that "
             "host-setup.sh builds: .venv/bin/python3 convert-models.py")

import manage_models as mm

REPO = os.path.dirname(os.path.abspath(__file__))
# A model's name line: two spaces, then the name, alone on the line.
MODEL_NAME = re.compile(r'^  ("[^"]+"|[A-Za-z0-9._-]+):$')


def comment_text(line):
    """A comment line's text, without its leading whitespace, #, and one
    space."""
    return re.sub(r"^\s*# ?", "", line)


def uncomment(line):
    """A "## "-parked line's original text."""
    if line.startswith("## "):
        return line[3:]
    if line.startswith("##"):
        return line[2:]
    return line


def parse_extras(lines):
    """The files, generated, and prose paragraphs in a model's old-format
    lines (its comment lines). A paragraph is a run of consecutive comment
    lines; any other line ends one."""
    files, generated, prose = [], [], []
    run = []

    def flush():
        if run:
            prose.append(run[:])
            run.clear()

    for line in lines:
        if not line.lstrip(" ").startswith("#"):
            flush()
            continue
        t = comment_text(line)
        if t.startswith("file: "):
            flush()
            parts = t.split()
            if len(parts) == 5:
                files.append({"path": parts[1], "sha256": parts[2],
                              "license": parts[3], "url": parts[4]})
            continue
        if t.startswith("generated: "):
            flush()
            generated.append(t.split(" ", 1)[1].strip())
            continue
        run.append(comment_text(line))
    flush()
    return files, generated, prose


def convert(text):
    """(the new-format list, any ##-parked lines we couldn't parse)."""
    lines = text.splitlines()
    structure = yaml.safe_load(text)
    if not isinstance(structure, dict) or not isinstance(structure.get("models"), dict):
        sys.exit("ERROR: that isn't a models list (it has no models: section).")
    models = structure["models"]
    # Refuse a list that's already in the new format, so a second run can't
    # mistake a comment inside a notes field for a "# file:" line.
    for name, m in models.items():
        if isinstance(m, dict) and ("files" in m or "generated" in m or "notes" in m):
            sys.exit("ERROR: that list looks already converted (a model has a "
                     "files/generated/notes field); this one-use converter is for "
                     "the old comment format, and there's nothing left to do.")

    # The active models' comment lines. They sit at two or more spaces'
    # indent, under their model's name; "##"-parked lines are handled below.
    info = {name: {"files": [], "generated": [], "prose": []} for name in models}
    current = None
    run = []
    in_models = False

    def flush():
        if current in info and run:
            info[current]["prose"].append(run[:])
        run.clear()

    for raw in lines:
        line = raw.rstrip("\n")
        if not in_models:
            if line == "models:":
                in_models = True
            continue  # the header rules doc: dropped
        stripped = line.lstrip(" ")
        indent = len(line) - len(stripped)
        name = MODEL_NAME.match(line)
        if name:
            flush()
            current = name.group(1).strip('"')
            continue
        if line.startswith("##"):
            flush()
            continue
        if stripped.startswith("#") and indent >= 2 and current in info:
            t = comment_text(line)
            if t.startswith("file: "):
                flush()
                parts = t.split()
                if len(parts) == 5:
                    info[current]["files"].append(
                        {"path": parts[1], "sha256": parts[2],
                         "license": parts[3], "url": parts[4]})
                continue
            if t.startswith("generated: "):
                flush()
                info[current]["generated"].append(t.split(" ", 1)[1].strip())
                continue
            run.append(comment_text(line))
            continue
        flush()  # a setting line or a blank line ends a prose paragraph
    flush()
    for name, model in models.items():
        i = info[name]
        if i["files"]:
            model["files"] = i["files"]
        if i["generated"]:
            model["generated"] = i["generated"]
        if i["prose"]:
            model["notes"] = "\n\n".join("\n".join(p) for p in i["prose"])

    # The "##"-parked models become archive entries. Each is a run of "## "
    # lines, with the explanatory comments just above it as its lead-in.
    archive = {}
    preserved = []
    idx = 0
    total = len(lines)
    while idx < total:
        if not lines[idx].startswith("##"):
            idx += 1
            continue
        start = idx
        while idx < total and lines[idx].startswith("##"):
            idx += 1
        block = [uncomment(line) for line in lines[start:idx]]
        lead = []
        j = start - 1
        while j >= 0 and lines[j].startswith("#") and not lines[j].startswith("##"):
            lead.insert(0, comment_text(lines[j]))
            j -= 1
        try:
            parsed = yaml.safe_load(textwrap.dedent("\n".join(block)))
        except yaml.YAMLError:
            parsed = None
        if isinstance(parsed, dict) and len(parsed) == 1:
            name = next(iter(parsed))
            fields = parsed[name]
            files, generated, inner = parse_extras(block)
            paragraphs = (["\n".join(lead)] if lead else [])
            paragraphs += ["\n".join(p) for p in inner]
            entry = dict(fields) if isinstance(fields, dict) else {}
            if files:
                entry["files"] = files
            if generated:
                entry["generated"] = generated
            if paragraphs:
                entry["notes"] = "\n\n".join(paragraphs)
            if name in models:
                sys.exit("ERROR: the parked model %r is also an active model; resolve "
                         "that by hand before converting." % name)
            archive[name] = entry
        else:
            preserved.extend(lines[start:idx])
            print("WARNING: a ##-parked block (line %d) didn't parse as exactly one "
                  "model; kept it verbatim at the end of the file." % (start + 1),
                  file=sys.stderr)

    data = {"models": models}
    if archive:
        data["archive"] = archive
    return data, preserved


def main():
    args = sys.argv[1:]
    src = args[0] if args else os.path.join(REPO, "models.local.yaml")
    dest = args[1] if len(args) > 1 else None
    if not os.path.isfile(src):
        sys.exit("ERROR: no such file: %s" % src)
    with open(src) as f:
        text = f.read()
    data, preserved = convert(text)

    problems = mm.check(data)
    if problems:
        for p in problems:
            print("  " + p, file=sys.stderr)
        sys.exit("ERROR: the converted list breaks the rules (above); wrote nothing.")

    out = dest if dest else src
    if dest is None:
        shutil.copyfile(src, src + ".bak")  # back up before touching it
    mm.save(data, out)
    if preserved:
        with open(out, "a") as f:
            f.write("\n" + "\n".join(preserved) + "\n")

    # Verify what we wrote really loads and checks.
    problems = mm.check(mm.load(out))
    if problems:
        for p in problems:
            print("  " + p, file=sys.stderr)
        sys.exit("ERROR: the file we wrote doesn't check (above).")

    n_files = sum(len(m.get("files", [])) for m in data["models"].values())
    print("Converted %s: %d models (%d file entries), %d archived."
          % (out, len(data["models"]), n_files, len(data.get("archive", {}))))
    if preserved:
        print("NOTE: %d lines of ##-parked models are kept verbatim at the end (they "
              "stay comments; a manage-models.sh write removes them)." % len(preserved))
    if dest is None:
        print("The original is in %s.bak." % src)


if __name__ == "__main__":
    main()