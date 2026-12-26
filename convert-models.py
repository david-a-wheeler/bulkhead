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
#   - models commented out with a "## " prefix, and the explanatory
#     comments around them, are kept verbatim at the end of the file (they
#     are not active, and re-parsing them is not safe: the "##" blocks are
#     not consistently indented). They stay comments, so a later
#     manage-models.sh write removes them, as comments always were.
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

import yaml

import manage_models as mm

REPO = os.path.dirname(os.path.abspath(__file__))
# A model's name line: two spaces, then the name, alone on the line.
MODEL_NAME = re.compile(r'^  ("[^"]+"|[A-Za-z0-9._-]+):$')


def comment_text(line):
    """A comment line's text, without its leading whitespace, #, and one
    space."""
    return re.sub(r"^\s*# ?", "", line)


def convert(text):
    """(the new-format list, the verbatim lines of any "##"-parked models)."""
    structure = yaml.safe_load(text)
    if not isinstance(structure, dict) or not isinstance(structure.get("models"), dict):
        sys.exit("ERROR: that isn't a models list (it has no models: section).")
    models = structure["models"]
    # Refuse a list that's already in the new format, so a second run can't
    # mistake a comment inside a notes field for a "# file:" line.
    for name, m in models.items():
        if isinstance(m, dict) and ("files" in m or "generated" in m or "notes" in m):
            sys.exit("ERROR: that list looks already converted (a model has a "
                     "files/generated/notes field); this one-use converter is for the "
                     "old comment format, and there's nothing left to do.")
    # What each active model gains from its comment lines.
    info = {name: {"files": [], "generated": [], "prose": []} for name in models}
    parked = []          # verbatim "##"-parked lines, kept for the file's end
    current = None       # the active model whose comments we're reading
    run = []             # the prose paragraph being read
    in_models = False

    def flush():
        # A paragraph ends at a non-comment line, a structured line, or the
        # next model.
        if current in info and run:
            info[current]["prose"].append(run[:])
        run.clear()

    for raw in text.splitlines():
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
        if line.startswith("##") or (stripped.startswith("#") and indent == 0):
            # A parked model's block, or the prose explaining it.
            flush()
            parked.append(line)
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
    data = {"models": models}
    if "archive" in structure:  # not expected from the old format, but keep it
        data["archive"] = structure["archive"]
    return data, parked


def main():
    args = sys.argv[1:]
    src = args[0] if args else os.path.join(REPO, "models.local.yaml")
    dest = args[1] if len(args) > 1 else None
    if not os.path.isfile(src):
        sys.exit("ERROR: no such file: %s" % src)
    with open(src) as f:
        text = f.read()
    data, parked = convert(text)

    problems = mm.check(data)
    if problems:
        for p in problems:
            print("  " + p, file=sys.stderr)
        sys.exit("ERROR: the converted list breaks the rules (above); wrote nothing.")

    out = dest if dest else src
    if dest is None:
        shutil.copyfile(src, src + ".bak")  # back up before touching it
    mm.save(data, out)
    if parked:
        with open(out, "a") as f:
            f.write("\n" + "\n".join(parked) + "\n")

    # Verify what we wrote really loads and checks.
    problems = mm.check(mm.load(out))
    if problems:
        for p in problems:
            print("  " + p, file=sys.stderr)
        sys.exit("ERROR: the file we wrote doesn't check (above).")

    n_models = len(data["models"])
    n_files = sum(len(m.get("files", [])) for m in data["models"].values())
    print("Converted %s: %d models, %d file entries." % (out, n_models, n_files))
    if parked:
        print("Kept %d lines of ##-parked models verbatim at the end (they stay"
              " comments; a manage-models.sh write removes them)." % len(parked))
    if dest is None:
        print("The original is in %s.bak." % src)


if __name__ == "__main__":
    main()