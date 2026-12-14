# compart

compart runs AI coding agents (e.g., Claude Code, pi, and goose), or
any command, so that each is mostly stuck in its *workspace* (the
current directory, or the project it's in) and can't use your
credentials. It's for Linux; we run it in a virtual machine (VM), which
is the next boundary. For example:

```
cd ~/projects/myproj
compart claude          # Claude Code, in myproj's compartment
compart sh make test    # code an agent wrote, under the same rules
compart check           # before you run git after a session you didn't watch
```

An agent in a compartment can read and write its workspace, read
public programs and data (e.g., your installed tools and their
documentation), and reach the web as the network policy allows
(outside `~/sensitive`, GET and HEAD to any site, plus its model
provider). It can't read another project's files or state, reach the
machine's local services, see your other processes or terminals, or
get your SSH agent or tokens. `compartments.md` says exactly what it
can and can't do, and why.

## How it works

compart combines tools that already do each job, rather than doing
them itself:

- [nono](https://github.com/always-further/nono) limits what the agent
  may touch: files (Land&#108;ock), system calls (seccomp), and the
  network (through its filtering proxy). nono's maintained profile for
  each harness (e.g., `nolabs-ai/claude`) says what that harness needs.
- bwrap (bubblewrap) gives each workspace's compartment its own view of
  the filesystem: e.g., its own `/tmp`, `~/.claude`, and caches, so one
  project's agent can't leave anything for another's to read or run.
- pasta (from passt) gives each run its own network namespace, so an
  agent can't see or reach the machine's local services.
- Each workspace has a *dossier*, outside the workspace, that its agent
  can't change: its policy (e.g., ports it may use), logs, the
  harness's private state, snapshots of its files, and an inbox and
  outbox for passing files to and from the agent.
- Since an agent can write its workspace's `.git`, compart makes git
  ignore the riskiest settings a repository can plant, and asks you
  about any risky change before and after each session.

## Limits

- We've tested it only on Ubuntu 26.04 (arm64), in a VM. Other
  distributions may need changes (e.g., `profiles/default.json` grants
  Debian's package database, and other systems' AppArmor or SELinux
  rules may stop bwrap or pasta).
- It assumes the machine holds no long-lived secrets an agent could
  use. compart removes the environment variables known to hold
  credentials (e.g., `SSH_AUTH_SOCK` and `GH_TOKEN`), not every
  variable but known-safe ones, so any other secret in your environment
  reaches the agent unless your site's `env.sh` removes it. An agent
  reads only the files its profile grants, but some of those may hold
  secrets (e.g., `~/.gitconfig`); `profiles/README.md` lists them.
- The VM is the next boundary: a kernel bug in namespaces or
  Land&#108;ock could let an agent out of its compartment.

## Requirements

Linux with nono (0.83 or later), bwrap, pasta, jq, git, python3, and
flock; weston, xclip, and Xwayland for GUI programs (each compartment
gets its own window). On Debian or Ubuntu: `apt install bubblewrap
passt jq git python3 util-linux weston xwayland xclip`, and nono from
its releases. Ubuntu's AppArmor rules for bwrap and pasta need nothing
changed.

compart relies on details of nono that may change between versions
(e.g., the output of `nono profile show --format manifest`, and how its
proxy picks a credential route), so a newer nono may break something;
run `tests/compartment-test.sh` after you update nono. `install.sh`
warns if your nono is older than 0.83, the oldest we've tested.

## Install

Run `./install.sh` as yourself, outside any sandbox; it uses sudo for
the system part, and is safe to re-run (e.g., to update). Then install
each harness's nono pack (e.g., `nono pull nolabs-ai/claude`), and log
in again, so git's safety settings are in your environment. For logins
that don't read `~/.config/environment.d` (e.g., ssh), have
`~/.profile` read it:

```
f=~/.config/environment.d/50-compart-git-safety.conf
[ ! -r "$f" ] || { set -a; . "$f"; set +a; }
```

`./uninstall.sh` undoes what install did, but leaves your data (e.g.,
dossiers) and says where it is.

## What install changes

compart protects you only if some settings apply everywhere, not just
in compartments, so install changes more than compart's own files.
Read this before you install:

- **compart's files**, in `/usr/local/lib/compart`, owned by root,
  since no agent may change the code that confines it, with its
  commands linked from `/usr/local/bin`. This part is for every user.
- **nono's `default` profile**, in `~/.config/nono/profiles`, with
  compart's own profiles. Every nono pack extends `default`, so this
  changes every nono sandbox you run, even outside compart: they all
  get compart's network policy (e.g., only allowed hosts, and mostly
  read-only requests) and its added read grants (see
  `profiles/README.md`). If you had your own `default`, install keeps
  it as `default.json.before-compart`, and uninstall puts it back.
- **git's global `core.hooksPath`**, pointing at compart's hooks, so a
  hook an agent plants in a repository's `.git/hooks` can't run when
  you commit. That also stops every repository's own hooks (e.g.,
  pre-commit's, husky's, or git-lfs's) until you approve each, by its
  hash; git tells you how when it skips one. If you already set
  `core.hooksPath`, install leaves it and warns you, and you don't get
  this protection.
- **git's safety settings**, in
  `~/.config/environment.d/50-compart-git-safety.conf`, for every
  login: they keep a repository's `.git/config` from naming commands
  git runs for you (e.g., `core.fsmonitor`). They hold your own
  settings for those keys as they were when you installed, so re-run
  install after you change them (e.g., your editor or credential
  helper).

See `compartments.md`, "Git runs commands from local files", for why
git needs this.

## Your own additions

Put your site's own files in `/usr/local/etc/compart`
(`COMPART_SITE_DIR`), owned by root:

- `harnesses/NAME`: a harness of your own, or one that replaces
  compart's (e.g., pi against your own model server). See
  `harnesses/README`.
- `env.sh`: run before every session, to set or remove environment
  variables (e.g., remove your own secrets' variables).
- `git-hooks/NAME`: a git hook that runs for every repository (e.g., a
  commit message check).

## Files

- `bin/`: the commands. `compart` runs a harness (or a command) in the
  workspace's compartment; `compart-enter` builds the compartment
  (pasta and bwrap) and runs nono in it; `compart-workspace` finds the
  workspace and prepares its dossier; `compart-git-check`,
  `compart-snapshot`, and `compart-grant-check` are the checks around
  each session; `compart-display` and `compart-display-copy` give a
  compartment its own display.
- `lib/`: data and helpers they read: `compartment-paths` (what's
  private to each compartment), `workspace-forbidden` (where no agent
  may start), git's risky settings and hooks, and more.
- `harnesses/`: one file per harness.
- `profiles/`: compart's nono profiles. `default.json` is what every
  harness shares; `compart-broad.json` (GET and HEAD to the whole web)
  is regenerated by `update-broad-profile.sh`.
- `install.sh` and `uninstall.sh`: see "Install" above.
- `ci.sh`: the checks to run after every change. GitHub's CI runs it
  too (`.github/workflows/ci.yml`), but its runners lack nono, so there
  it skips the checks of your installed profiles. It never builds a
  real compartment (it checks what `compart-enter` would run), so
  `tests/compartment-test.sh` is the only test of that. `tests/` holds the
  tests you run by hand: `compartment-test.sh` builds real compartments
  (outside any sandbox), and `agent-network-test.sh` checks the network
  policy.
- `compartments.md`: what a compartment does, how to use it, and how
  it's built. `design.md`: the design decisions, and why (read it
  before you change one). `git-check-rationale.md`: why the git check
  asks about some changes and not others. `other-sandboxes.md`: other
  AI agent sandboxes, compared. `history/`: the design notes these
  came from, as written.
