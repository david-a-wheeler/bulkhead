# AGENTS.md

Notes for AI coding agents working on this repo.

## What bulkhead is

Setup scripts for running AI coding agents safely: a macOS host runs
Linux guest VMs (via UTM), and agents run inside those VMs under the
nono sandbox. The host holds every secret (in Keychain) and releases one
only after a human approves it; VMs never store long-lived credentials.
The host can also run a sandboxed local inference engine (llama-swap)
that VMs reach through SSH tunnels. VMs run Ubuntu today, but keep
VM-side code portable where it's practical.

Don't read the long docs up front; look things up as you need them:

- `README.md`: what this is and why (the two layers and threat model).
- `INSTALL.md`: how to set up the Mac and its VMs.
- `FILES.md`: what each file does.
- `compart/README.md`: Compart, the part of bulkhead meant for anyone,
  which runs each agent in its workspace's compartment. Its
  `compartments.md` (long) says how compartments work.
- `architecture.md`: why the security design is the way it is.
- `local-ai-plan.md` (long): the inference engine's design. Read only
  the section you need.
- `goose.md`: goose's own security checks, and how it fits here.
- `archive/`: history and set-aside plans (e.g., candidate models).
  Rarely relevant.

You're probably running inside one of those VMs, under nono, right now.
So you can't run the host-side scripts (they're macOS-only), and you
can't get secrets: `compart` strips `BULKHEAD_AUTH_SESSION` on purpose,
so `git push`, `gh-session`, and similar calls fail for you. That's the
design working, not a bug to fix.

## The setup scripts are idempotent

`host-setup.sh` (host) and `vm-setup.sh` (each VM) are safe to re-run
any time; they converge the machine to match `config.sh` (plus any
`config.local.sh`). Keep it that way:

- Check before you change: skip work that's already done, and don't
  rewrite a file whose content wouldn't change.
- Use `common.sh`'s helpers (e.g., dotfile block insertion,
  `git_config_set`, `install_unless_locally_newer`) rather than
  appending or overwriting directly.
- Cleanup of older layouts must be harmless when there's nothing to
  clean up.
- Put what only some people want in a part (`config.sh`'s `PARTS`), in
  `host-parts/` or `vm-parts/`, and what every machine needs in the
  setup script itself. A part may use the setup script's helpers, but
  not another part's.

## Setup scripts can break a running nono sandbox

nono binds some grants at sandbox start: a single-file grant (e.g.,
`~/.gitconfig`) follows the file's inode, and a granted directory that
didn't exist then stays denied. So replacing such a file by rename
(e.g., `git config --global`) or creating such a directory causes
<code>Permission&#32;denied</code> afterward. The fix is for the human to restart the
session; don't edit the nono profile or `chmod` around it. Don't run
`vm-setup.sh` unless asked, and if you do, say a restart may be needed.

## Keep security policy shared across harnesses

The human experiments with many AI harnesses (Claude Code, pi, goose,
and more to come), and each must get the same protections without
redoing the work. So put policy in one shared place, not in one
harness's wrapper or config:

- Sandbox policy (files, network, DNS) goes in Compart's shared nono
  profile (`compart/profiles/compart.json`), which Compart adds to
  every launch.
- Launch behavior goes in shared code: `compart`'s, after it runs the
  harness's file (the workspace's nono options, stripping credentials,
  per-directory temp and caches), or `compart-enter` (the per-project
  compartment). A harness's per-project state goes in
  `compart/lib/compartment-paths` (data).
- A harness's own file (e.g., `compart/harnesses/claude`) or small
  profile (e.g., `compart/profiles/compart-claude.json`) adds only what
  that harness alone needs, such as its model provider's hosts, and
  says why.

## Keep Compart free of bulkhead

`compart/` is a clone of Compart, its own project, with its own git
repository: commit a change to it there (`cd compart`), separately
from bulkhead's. Before you change anything in `compart/`, read
`compart/AGENTS.md`; its rules apply there too (e.g., every agent
harness's transcripts must be copied, which goes for ours in
`compart-site/harnesses/` as well). It's meant for anyone, so nothing in it may depend on the
rest of bulkhead (the Mac, the local engine, the secrets server,
`vm-setup.sh`, or `~/.config/bulkhead`); `compart/ci.sh` checks for
the obvious cases. bulkhead adds what it alone needs through Compart's
site files, in `compart-site/` (e.g., the local engine's harnesses, and
`env.sh` for our secrets). Keep Compart's security code (`compart/bin/`
and `compart/lib/`) small and clear, since a human reviews it: if a
change there is complicated, look for a simpler design first.
- Use existing systems the way their authors intend, where practical,
  and add only what's missing: e.g., start from nono's own profiles and
  network profiles, and use its profile mechanisms (`extends`,
  per-host rules), instead of writing our own launcher or lists.
- Prefer data (a profile entry) over code, and keep data in a format
  that's easy to process later (e.g., nono's JSON, one entry per line).
- Prefer a mechanism that works for any harness (nono, the VM, the
  host) over a harness's own permission settings, which the commands
  it runs can bypass.

## Read grants: public data yes, credentials no

We want agents to run publicly available programs and read publicly
available data, so we add read-only grants for shared directories that
hold them (e.g., pipx's virtual environments, gem directories, and
documentation). But we don't grant any path with a significant chance
of holding private credentials (keys, tokens, passwords), even if most
of its content is public. Grant the narrowest directory that holds
only public content, not its parent; e.g., RubyGems keeps your API key
in `~/.local/share/gem/credentials`, so we grant
`~/.local/share/gem/ruby` instead of `~/.local/share/gem`. On Linux,
nono can't deny a file inside a granted directory, so a too-broad
grant can't be patched later with a deny rule. Check where the tool
keeps credentials before adding a grant, and record in
`compart/profiles/README.md` any known exposure we can't avoid (e.g.,
`~/.cargo`).

If a change seems to need a per-harness rule, first ask whether it
belongs in the shared layer, and say so if it can't.

## Testing: ci.sh

Run `./ci.sh` after every change (GitHub CI just runs the same script).
It runs shellcheck, `dash -n`, template rendering, awk lint, `tests/`,
the Python unit tests, and `compart/ci.sh` (Compart's own checks). It
needs shellcheck, dash, jq, node, gcc, and Python with PyYAML (gawk
optional). Add any new plain script to its `PLAIN_SCRIPTS` list (or,
in Compart, to `compart/ci.sh`'s `SCRIPTS`).

## Conventions

- Shell scripts are POSIX `sh`; awk programs are POSIX awk.
- Mark code that only moves an older setup to a newer one (e.g., a
  renamed setting or file) with a `TRANSITION(YYYY-MM-DD):` comment,
  dated when you add it, so we can find and remove it later
  (`grep -rn 'TRANSITION('`).
- A `*.template.*` file gets `@@VAR@@` placeholders substituted before
  install; anything else is copied or run as-is.
- Put long embedded programs (awk, jq, Python) in their own files, so
  they can be linted and tested on their own.
- Don't commit the gitignored per-machine files `config.local.sh` and
  `models.local.yaml`.
- When you add a model to `models.local.yaml`, or change a model's `cmd`
  or context, work out its expected RAM use and record it as the model's
  `ram:` entry (`total`, `base`, and the `kv` calculation; see another
  model's entry for the shape). Base it on the files the model loads plus
  the KV cache at its context; a hybrid model's recurrent (SSM / linear
  attention) layers keep a fixed-size state, so they don't add per-token
  cache. `list` shows the total as written; nothing computes it for you.
- Temporary files go in the repo directory with a `,` prefix, not `/tmp`.
  But code that runs outside the sandbox (tests, and `compart` and what
  it calls) mustn't keep files in a workspace that it then reads or
  runs, since that workspace's agent could change them meanwhile: use
  the dossier, as `compart/tests/report.sh` does for tests (it points `TMPDIR`
  at the dossier's `scratch/`).
- Prefer existing, trusted tools over new code; avoid needing root.
- Prose (docs, comments, commit messages) is concise and plain: no em
  dashes, no hype, no AI-writing filler. `check-prose-style.sh` enforces
  common cases. `default-AGENTS.md` (the default) and
  `people/dwheeler/AGENTS.md` (the human's) are the VMs' global
  instructions for every harness and project; they're here only so
  `vm-setup.sh` can install the one `AGENTS_MD` names (as
  `~/.agents/AGENTS.md`).
- `config.sh` has defaults for anyone; the human's own settings go in
  `people/dwheeler/`, not there.
- Write agent instructions in `AGENTS.md` files, not a harness's own
  file (e.g., `CLAUDE.md`). Where a harness doesn't read `AGENTS.md`,
  give it a pointer (e.g., `claude-CLAUDE.md` imports
  `~/.agents/AGENTS.md`), so there's one copy to keep right.
- bulkhead and Compart (in `compart/`) are early prototypes, so
  commit to `main` in each, not a branch, unless the human asks for
  one.
- Don't push. The human decides what's ready to share.
