# Converting models.local.yaml to the new format

One-time, on the Mac host. `models.local.yaml` lives only on the host (the
VMs learn the models from the engine, not from a copy of the list), so this
runs once, on the Mac, and nowhere else.

The old format kept each model's files and prose in comment lines
(`# file: PATH SHA256 LICENSE URL`, `# generated: PATH`, and free comments),
and kept retired models commented out with a `## ` prefix. The new format
keeps all of it in real YAML fields (`files`, `generated`, `notes`, and an
`archive:` section), which `manage-models.sh` preserves when it rewrites the
file and comments do not. `convert-models.py` does the conversion; it is
one-use code (marked `TRANSITION(2026-12-24)`), deleted once every host's
list is converted.

## What the converter does

- Each active model's `# file:` lines become its `files` entries, its
  `# generated:` lines become `generated`, and its free comments become one
  `notes` block.
- The header rules doc is dropped: `manage-models.sh` adds a standard header
  when it writes, and the rules live in `initial-models.yaml`.
- Each model commented out with a `## ` prefix becomes an entry under the
  list's `archive:` field, with the explanatory comments just above the block
  kept as the lead-in to its `notes`. `./manage-models.sh restore NAME` brings
  one back.
- It copies the list to `models.local.yaml.bak` before writing, refuses to run
  on a list that is already converted, and re-checks what it wrote before
  keeping it. If a `##` block does not parse as exactly one model, it keeps
  that block verbatim at the end of the file and says so.

## Steps

Run these from the bulkhead repository's top directory.

1. Get the new code:

       git pull

   Note: `manage-models.sh` is now a wrapper around `manage_models.py`, which
   reads the new format. Until you convert, any `manage-models.sh` command
   fails on the old list. That is expected; convert first.

2. Build the Python venv with PyYAML. `host-setup.sh` builds this same venv,
   and skips it if it is already there, so this is safe to run either before
   or after a `host-setup.sh` run:

       python3 -m venv .venv
       .venv/bin/pip install 'pyyaml>=6'

3. Convert the list in place (it backs up to `models.local.yaml.bak` first):

       .venv/bin/python3 convert-models.py

   It prints how many models and file entries it converted and how many it
   archived.

4. Check the result:

       ./manage-models.sh check

   This must print "The list follows the rules." To see what was archived:

       .venv/bin/python3 -c "import yaml; print(sorted(yaml.safe_load(open('models.local.yaml')).get('archive', {})))"

   And confirm the backup exists:

       ls -l models.local.yaml.bak

5. Carry on as usual. The list is now in the new format, so the engine
   commands work: `./host-setup.sh`, or `./manage-models.sh sync` and
   `./install-models.sh` if the engine is already installed.

## After: the archived models

The models that were commented out are now under `archive:` in
`models.local.yaml`. To use one again:

    ./manage-models.sh restore NAME
    ./manage-models.sh sync        # fetches its files if they are gone

Two things to know:

- A parked model whose files still say `FILL-IN-SHA256` (in the current list,
  `mistral-5-nano`) cannot be restored until you put the real SHA-256s in its
  `archive:` entry's `files`. `restore` refuses it (and leaves the file
  untouched) until then; its `notes` say where to get the values.
- The archived models' `notes` keep the old instructions verbatim (for
  example, "uncomment" or "restore with: sed -i 's/^## //'"). Those no longer
  apply, since `restore` is now a command; edit the notes if you want them to
  match.

## If something goes wrong

- The converter writes nothing unless the result checks. If it reports that
  the converted list breaks the rules, it names the problem and leaves
  `models.local.yaml` as it was; the backup is untouched.
- To undo a conversion that completed but that you do not want:

      cp models.local.yaml.bak models.local.yaml

- It refuses to run twice (a second run sees the new-format fields and stops),
  so you cannot accidentally convert an already-converted list.
- If it warns that a `##` block did not parse as one model, that block is kept
  verbatim at the end of the file. Convert that model by hand, then delete the
  kept block.

## Cleanup

Once every host's list is converted, delete `convert-models.py` and this file.
`grep -rn 'TRANSITION('` finds the converter again.