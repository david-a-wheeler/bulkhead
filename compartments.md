# Compartments

Every agent you start with `compart` (e.g., `compart claude` or
`compart pi`) runs in its workspace's *compartment*. A compartment keeps one
project's agent from reading, changing, or reaching what belongs to
another project's agent, or to the VM itself. This file explains what
a compartment gives you, how to use it (including each workspace's
*dossier*), and how it's built. For the overall security design, see
`architecture.md`; `archive/workspace-dossier-plan.md` has the
dossier's original plan and lessons learned.

## What a compartment can and can't do

A workspace is `~/projects/NAME` or `~/sensitive/NAME`, with its
dossier beside it (`NAME.dossier`), and every directory inside it
shares its compartment. Elsewhere, a workspace is just the directory
you start in, with its dossier in `~/.local/state/bulkhead/dossiers`
(see "Where dossiers live"). Either way, `compart dossier` prints it.

An agent in a compartment **can**:

- Read and write its own workspace (the directory it started in and
  below, as the harness's nono profile grants).
- Read the files you put in the dossier's `inbox/`, and read and
  write files for you in its `outbox/`.
- Keep its own harness state: its own `/tmp`, `~/.claude` (transcripts,
  history, todos, its config file), `~/.cache`, Claude's sockets, and
  pi's agent directory (its sessions and trust decisions). These persist between runs in the same compartment.
- Read your shared harness setup (e.g., `~/.agents`, including the
  global instructions `~/.agents/AGENTS.md`, and `~/.claude/CLAUDE.md`,
  `settings.json`, skills, and plugins, and pi's setup in `~/.pi`), so it
  applies everywhere.
- Reach the web through nono's proxy, as the network policy allows:
  outside `~/sensitive`, GET and HEAD to any site plus the harness's
  own hosts (e.g., Claude's API); under `~/sensitive`, only the narrow
  allowlist.
- Reach sites by name: nono's proxy looks them up, through the VM's
  resolver.
- Run its own servers and tests on its own loopback: on any port the
  kernel picks for it (port 0, e.g., chromedriver's), on ports you list
  in the dossier's `policy/local-ports`, or on ports you list in
  `policy/expose-ports` to let you reach them from the VM.
- Reach a VM port its harness needs (e.g., `compart pi`'s local AI
  engine tunnel), or that you list in `policy/forward-ports` (see
  "Workspace policy"), and only those.
- Show GUI programs (Wayland only) in its own window on your desktop,
  titled with the compartment's name, when you start it from a
  terminal on that desktop (see "GUI programs").

An agent in a compartment **can't**:

- Read or change another compartment's state, `/tmp`, or workspace.
- Open another terminal (yours or another agent's): it has its own
  `/dev`, with only its own ptys, and its own empty `/dev/shm` (where,
  e.g., Python's `multiprocessing` makes its semaphores).
- Read or change its own dossier, except `inbox/` (read only) and
  `outbox/`. So it can't change its own policy or erase its own log.
- Change your shared harness setup (it's read-only inside), even when a
  harness's pack grants it write access (e.g., `nolabs-ai/goose` grants
  `~/.agents` read-write), or write nono's profile drafts.
- Read the rest of your home directory, beyond what the nono profiles
  grant.
- Reach your desktop session: its clipboard, other windows, input, or
  screen. Its GUI programs show only inside its own `weston` window.
- See or reach the VM's local services (e.g., sshd, or other agents'
  servers), except those you list in `policy/forward-ports`. It has
  its own loopback, and `/proc/self/net` lists only its own sockets.
- See the VM's other processes: it has its own PID namespace.
- Use abstract Unix sockets at all: nono's socket mediation denies
  them (each compartment's network namespace already kept them apart).
- Connect to the VM's service sockets in `/run` (e.g., Docker's, the
  session bus, systemd's, and your SSH and GPG agents): it has its own
  empty `/run`, with only the sockets `compartment-paths` lists (e.g.,
  speech-dispatcher).
- See other workspaces: `~/projects` and `~/sensitive` are empty but
  for its own workspace and its dossier's `inbox/` and `outbox/`.
- Read or leave kernel keys for another compartment: it has its own
  session keyring, and its `/proc/keys` is empty.
- Use a fixed loopback port below 32768 or above 60999 that you
  haven't listed in `local-ports` (see "Ports").
- Accept connections from outside, except on ports you list in
  `policy/expose-ports`: those you (and other VM processes outside a
  compartment) can reach at `127.0.0.1:PORT` on the VM.
- Create a UDP socket (so it can't do its own DNS lookups), or open a
  TCP connection anywhere except nono's proxy and its opened ports.
- Reach a site, or use an HTTP method, the network policy doesn't
  allow.
- Use your credentials: `anon-access` strips them from the environment
  (e.g., `BULKHEAD_AUTH_SESSION`, `SSH_AUTH_SOCK`, GitHub and Heroku
  tokens), and gives `gh` only a read-only public-repositories token.
  `secrets-client` refuses inside a compartment, saying so.

What a compartment does **not** protect against:

- Two runs in the *same* compartment share its files (workspace,
  state, `/tmp`). They don't share a network: each run gets a fresh
  network namespace, so they can't talk over loopback.
- Everything runs as you, on one kernel. A kernel bug that breaks out
  of namespaces or Land&#108;ock breaks out of the compartment; the VM is
  the next boundary.
- Claude's credentials are shared on purpose
  (`CLAUDE_SECURESTORAGE_CONFIG_DIR`), so one login works everywhere.
  They're only nono's phantom tokens, though (see "Claude's login"),
  so an agent can use your login through nono's proxy while it runs,
  but can't take it elsewhere.
- Broad GET to the web is a way to send data out (e.g., in a URL's
  query string). That's a policy choice for workspaces outside
  `~/sensitive`; put a workspace under `~/sensitive` when that matters.
- An agent's own servers on fixed ports below 32768 (e.g., Rails's
  3000) need those ports listed in `local-ports` (see "Ports").
- Git runs commands named in a repository's local files, so an agent
  can make git run its code outside the compartment, the next time
  *you* run git in its workspace. See "Git runs commands from local
  files".

### Git runs commands from local files

An agent can write its workspace's `.git`, on purpose, so it can
commit. (It can't push: the network policy refuses it.) But git runs
commands named in `.git/config` (e.g., `core.fsmonitor`, `core.pager`,
or a `filter.NAME.smudge` that a `.gitattributes` line selects) and in
`.git/hooks`. So an agent could plant a command there that runs,
unsandboxed, the next time you run git in that workspace, or your shell
prompt does. git's own documentation (git(1), "SECURITY") says it isn't
safe to run git in a `.git` directory from an untrusted source, and
that's what this is.

We can't stop the agent writing `.git`, so `vm-setup.sh` makes your git
ignore the riskiest parts of a repository's own config and hooks. This
is cheap insurance against surprise commands, not a boundary:

- **Pinned settings.** git reads command-scope settings
  (`GIT_CONFIG_COUNT`, `GIT_CONFIG_KEY_n`, and `GIT_CONFIG_VALUE_n`)
  after a repository's config, so they win, and a few environment
  variables beat the matching key. `make-git-safety-env` writes them to
  `~/.config/environment.d/50-bulkhead-git-safety.conf`, which your
  desktop session reads, and `~/.profile` reads it too (for ssh and
  console logins). They pin `core.hooksPath`, `core.fsmonitor`,
  `protocol.ext.allow` (an `ext::` remote runs a command),
  `gpg.program` and its relatives, the pager, the editors,
  `GIT_SSH_COMMAND`, `GIT_ASKPASS`, and your credential helpers. The
  last matters most: git hands every helper your password on "store",
  so a planted one would get your GitHub token when you push. The pins
  reset the list and add back yours. The values come from your own
  config when `vm-setup.sh` runs, so re-run it after you change them;
  they take effect at your next login. They reach agents too, which is
  harmless: an agent can change its own environment anyway.
- **Approved hooks.** `git-hook-passthrough` (which your global
  `core.hooksPath` runs for every hook name) runs a repository's own
  hook only if its path and SHA-256 hash are a line in
  `~/.config/bulkhead/approved-git-hooks`, in `sha256sum`'s format. When
  it skips one, it prints the command to approve it. No nono profile
  grants that file, so an agent can't approve its own hook, and a
  changed hook needs a new approval. Approving a framework's hook (e.g.,
  pre-commit's or git-lfs's) trusts its config files too, which the
  agent can change (e.g., `.pre-commit-config.yaml`). There's also a
  brief window between the check and the run.

- **Approved repository settings.** Pins can't cover keys whose names
  a repository picks, so `compart` runs `bulkhead-git-check` before
  each session and again when it ends. It records, for each `.git`
  (directory or file) anywhere in the workspace (except below a `.tmp`,
  a compartment's `/tmp`), where git keeps the
  repository (so a planted `.git` file or `.git/commondir` shows), its
  local and worktree config as git reads it (`git config --list
  --show-scope --includes`, so included files count), and each hook's
  hash. Reading these runs nothing from the repository. It compares
  that with what you approved, in the dossier's `git/approved`, which
  no agent can reach. If an added line is risky (marked "ask" in
  `git-config-risks`: it can run a program without your spelling it
  out, or change where a plain `git push` goes), it shows that line
  and what it can do (e.g., "a filter driver: runs a command
  when..."), and asks you to approve. It records any other change
  without a word, since you can't act on it. `git-check-rationale.md` says why each kind is in or out. If
  you don't approve, `compart` won't start a session, and after one it
  warns you not to run git there. So a risky change can't go unnoticed
  for long. The first run for a workspace records what's
  there without asking. So you aren't buried in harmless changes,
  it skips the boilerplate `git init` and `git clone` write (e.g.,
  `core.filemode`), and instead of the keys that pick where a push goes
  (`branch.*`, `remote.pushdefault`, and `remote.NAME.url`, `pushurl`,
  and `fetch`), it records where a plain `git push` sends each branch.
  So adding a remote shows nothing, but pointing a branch (or `origin`)
  somewhere new does. Run `compart check` in a workspace
  before you run git there after a session you didn't watch, since
  another session may still be running. It runs the same checks as a
  launch (the dossier, its port lists, and this one), and also warns
  if git's pins aren't in your environment (log in again after
  `vm-setup.sh`) or a dossier's workspace is gone, and starts nothing.
  `compart` runs the same checks when a session ends, and reminds you
  that you can run them any time.

What's still open, so check these before you run git after a session
you didn't watch:

- Changes you approve without reading. The check can only show you.
- A repository git finds without a `.git` (e.g., a bare one, if you
  run git inside it).
- Files that tools beside git read from the work tree (e.g., git-lfs's
  `.lfsconfig`, which can set where LFS pushes go).
- Programs that don't get your login environment (e.g., cron), which
  miss the pins.
- Anything else that runs from the workspace (e.g., `Makefile`,
  `ci.sh`, `package.json` scripts, or `.envrc`).

E.g., `git config --local --list`, `git remote -v`, `ls .git/hooks`,
`ls .git/commondir`, and `find . -name .git` (for a repository the
agent created below the workspace).

We tried and rejected these:

- **Read-only `.git/config` and `.git/hooks`** (bwrap binds, with `.git`
  bound onto itself so it can't be swapped). git honors a
  `.git/commondir` file in any repository, not only in worktrees, and
  then reads config and hooks from the directory it names. I tested
  that: planting one made `git config user.name` return the planted
  repository's value. A bind can't stop a file being created, and a
  placeholder at that name makes git refuse to run. It also wouldn't
  cover a repository the agent creates below the workspace. (The pins
  above don't care where config comes from, so `commondir` doesn't
  defeat them.)
- **nono:** Land&#108;ock is allow-only, so nono can't make part of a
  writable workspace read-only on Linux; it refuses to start instead.
- **A read-only `.git`:** that works, but then the agent can't commit.
- **`~/.gitconfig`:** a repository's config overrides it. git honors
  only a few keys (e.g., `safe.directory`) solely from your own config.

## Running your own commands in a compartment

An agent's workspace holds code it wrote, and running that code (e.g.,
`make`, `npm test`, or a script) outside a compartment gives it your
full access. So run it in the compartment instead:

```sh
compart sh make test     # or any command; with none, your $SHELL
```

It runs under the same shared policy as any harness. Its exit status
is the command's, and its standard output is the command's alone
(`compart`'s own messages go to standard error), so you can use it in
scripts, e.g., `compart sh make test && git commit`.

To tell a compartment's shell from your own, look at the hostname: in
a compartment it's `c-` and at most 8 characters of the workspace's
name (e.g., `c-bulkhead` for `~/projects/bulkhead`), so a prompt that
shows the host (`\h`, as Ubuntu's does) shows it, from any harness.
A prompt you write yourself can also test `BULKHEAD_COMPARTMENT`,
e.g., `PS1='${BULKHEAD_COMPARTMENT:+[c] }'"$PS1"` in your `~/.bashrc`.

## Workspaces and their dossiers

### Choosing the workspace

`bulkhead-workspace` decides which workspace a directory belongs to,
so every script computes it the same way:

- Anything under `~/projects/NAME` or `~/sensitive/NAME` belongs to
  that `NAME`.
- Else, the directory itself. So `~/junk` and `~/junk/sub` are separate
  workspaces, with separate compartments.

Its compartment's key is `projects-NAME`, `sensitive-NAME`, or
`dir%PATH` (the path with `/` as `%`).

### Where an agent may not start

Everything runs as you, so the sandbox's grants are the only thing
keeping an agent away from data, and an agent gets its whole workspace.
Starting in `~` or `~/projects` would quietly grant every workspace and
every dossier. So `bulkhead-workspace` refuses (and so `compart`
and `anon-access` refuse, before anything else, even the secrets dialog):

- A directory, or a workspace, matching a pattern in
  `workspace-forbidden` (data: shell `case` patterns, one per line).
  It lists `~/projects` and `~/sensitive` themselves, `~/.*` (e.g.,
  `~/.ssh` and `~/.config`), any dossier, and `/tmp`, `/var/tmp`,
  `/dev/shm`, and everything in them, where another user could plant
  files (e.g., a workspace's `.tmp`) before you.
- `~` and every directory above it (in code; it's not one pattern).

`bulkhead-workspace prepare` also refuses a workspace you can't write,
and a dossier that isn't a directory you own (e.g., a symlink).
Outside `~/projects` and `~/sensitive`, before it creates a dossier,
it asks on the terminal (`make DIR a workspace, ...? [y/N]`), in case
you started in the wrong place, e.g., `~/Downloads`. Anything but yes
refuses, and so does having no terminal (e.g., a script); `prepare
--yes` skips the question.

### The dossier

Each workspace gets a dossier directory, mode 700 (see "Where dossiers
live"), for data that's *about* the workspace and mustn't be under its agent's
control: what the agent did, what it's allowed, and the harness's
private state. To find a workspace's dossier, run `compart dossier`
in it (e.g., `cd "$(compart dossier)"`); it works the path out from
the workspace's own, so no agent can redirect it. `bulkhead-workspace
prepare` (run by `anon-access`)
creates it before any sandbox starts; it must exist first, since nono
binds its grants at start, so a directory made later stays denied.

| Path | Agent's access | Holds |
| --- | --- | --- |
| `workspace` | none | `DIR`'s real path when last launched |
| `state/` | read-write, through bwrap's binds only | the harness's private files (e.g., `~/.claude`) |
| `logs/` | none | `nono.log` and its one rotated copy; `sessions.lock` (see "Snapshots") |
| `policy/` | none | what you let its agents do beyond the defaults (see "Workspace policy") |
| `git/` | none | `approved`: the repositories' git settings you've approved (see `bulkhead-git-check`) |
| `snapshots/` | none | snapshots of the workspace's tracked files (see "Snapshots") |
| `inbox/` | read-only (nono `--read`) | files you give the agent |
| `outbox/` | read-write (nono `--allow`) | files the agent gives you |

nono grants the workspace (`--allow-cwd`) and its profiles' paths, and
none of those covers a sibling or `~/.local/state/bulkhead/dossiers`,
so "none" needs no rule of its own.
`state/` holds one subdirectory per `private` path in
`compartment-paths`, named by its path with `/` as `%`; bwrap binds each
over its path. The shared Claude credentials aren't here
(`~/.local/state/bulkhead/claude-credentials`): they're shared on
purpose.

### Where dossiers live

To find a workspace's dossier, run `compart dossier` in it. The rule
it follows:

- **Under `~/projects` and `~/sensitive`**, `NAME`'s dossier is the
  sibling `NAME.dossier`.
- **Elsewhere**, `DIR`'s dossier is
  `~/.local/state/bulkhead/dossiers/KEY`, where `KEY` is `dir%PATH`
  (`DIR`'s real path with `/` as `%`), e.g.,
  `dir%srv%foo` for `/srv/foo`.

A dossier is never inside its own workspace:

- **What's inside a workspace can arrive with its contents**: a
  tarball, a zip, a submodule, or a branch you check out. If harness
  state lived there, a planted `~/.claude` could hold an `mcpServers`
  entry (which Claude Code runs at startup without asking), an
  already-accepted folder-trust prompt, or a `MEMORY.md` or transcript
  the agent trusts as its own notes. What these run stays in the
  sandbox, but each skips a point where you'd normally decide. A
  dossier outside the workspace can't arrive that way, so the state
  comes only from the harness.
- **Ordinary tools would treat it as project files**: `git clean -fdx`
  would delete your transcripts, and archiving the project to share it
  would copy transcripts that may hold secrets you pasted.

Beside the workspace, you see it (`ls` shows `NAME.dossier` right
beside `NAME`). But a dossier must also never be inside *another*
workspace: that workspace's agent could then read this one's
transcripts, change its policy, or plant a `MEMORY.md` in its private
`~/.claude`, which is what compartments exist to stop. Under
`~/projects` and `~/sensitive`, that can't happen: the only
directories holding `~/projects/NAME.dossier` are `~/projects`, `~`,
and above, and no agent may start there. Elsewhere it could: a dossier
beside `~/junk/sub` is inside `~/junk`.

So elsewhere, dossiers live in one central directory, under `~/.*`,
where no agent may start. We used to put them beside their workspaces
there too, with a registry of every workspace, so we could refuse a
workspace that held another's dossier, and so a subdirectory of a
registered workspace could share its compartment. That took about 40
lines of code (finding the nearest registered workspace, the nested
check, and keeping the registry up to date), and it trusted that our
code had made every dossier: one you made by hand wasn't in the
registry, so the check couldn't see it. The central directory makes
the whole problem impossible instead, with no registry. The cost:
outside `~/projects` and `~/sensitive`, you can't see the dossier
beside the workspace, a subdirectory is a separate workspace, and the
dossier doesn't follow the workspace when you move it (see below).

We don't move the dossiers under `~/projects` and `~/sensitive` to the
central directory too, though one rule would be simpler. Beside the
workspace, moving it is just two side-by-side `mv`s, `ls` shows the
dossier, and whatever you do to protect `~/sensitive` (e.g., keeping
it out of backups) covers its dossiers too. The central directory only
solves a problem these can't have.

### Moving a workspace

A dossier doesn't move by itself, so **move or delete a workspace and
its dossier together, with `mv`**:

- Under `~/projects` and `~/sensitive`, move both:
  `mv ~/projects/a ~/projects/b && mv ~/projects/a.dossier ~/projects/b.dossier`.
- Elsewhere, the dossier's name comes from the workspace's path, so
  rename it to the new path's key, e.g., for `/srv/a` to `/srv/b`:
  `mv /srv/a /srv/b && mv ~/.local/state/bulkhead/dossiers/dir%srv%a ~/.local/state/bulkhead/dossiers/dir%srv%b`.

`bulkhead-workspace prepare` helps you notice:

- It records the workspace in the dossier's `workspace` file.
- When it creates a dossier, it says so, so if you moved a workspace
  without its dossier, you notice and can move the old one.
- When a dossier's `workspace` names another path, it says so and
  updates it (you moved both).
- `bulkhead-workspace orphans` lists dossiers whose workspace is gone,
  and `vm-setup.sh` warns about them.

Transitional, until every VM has run it: it moves older layouts in.
Each registered workspace's old dossier beside it, outside `~/projects`
and `~/sensitive`, moves to the central directory, all at once (since
one workspace could hold another's), and then the registry goes. A
workspace's `.bulkhead` (the old place for harness state) moves into
`state/`, but only one we made (its `.gitignore` is `*`) that git
doesn't track; it warns about any other. And it moves old logs from
`~/.local/state/bulkhead/logs/KEY`.

### Inbox and outbox

Put files in `inbox/` that you want an agent to read but not change,
e.g., a task description, a spec, or reference data. An agent puts
files in `outbox/` that are for you but don't belong in the workspace,
e.g., a proposed PR description. `compart` sets `BULKHEAD_INBOX` and
`BULKHEAD_OUTBOX`, and the global instructions (`agents-AGENTS.md`)
tell agents about them.

The agent can read and change files in `outbox/`, so it can revise a
draft with you over a session; so don't treat an outbox file as final
until the session's over. Each outbox belongs to one workspace's
dossier, and no other compartment can reach it, so this shares nothing
new. (It used to be write-only, which kept an agent from checking or
revising what it wrote, for no security gain.)

### Ports: local-ports and expose-ports

Each compartment has its own loopback, so an agent's servers can't
clash with, or be reached by, another compartment's. But nono still
refuses any loopback port it isn't told to open, since it doesn't know
the namespace is private.

So `compart` always adds the `bulkhead-loopback` profile
(`nono-loopback-profile.json`), which opens two things:

- Listening on port 0, i.e., letting the kernel pick a free port, as
  chromedriver, Capybara, and many test frameworks do. Land&#108;ock checks
  `bind()` against the port asked for, so this needs a rule for port 0
  itself; opening the ports the kernel picks from isn't enough.
- Every port in Linux's default ephemeral range, 32768 to 60999 (the
  VM's `/proc/sys/net/ipv4/ip_local_port_range`), the ports the kernel
  picks from, so the program can connect to the port it got.

Those programs then work unchanged, with nothing to list. It's
harmless because the loopback is the compartment's own: no VM port is
reachable there except the ones pasta forwards in (`--forward-port`),
and `compart` refuses to start if one of those is in that range.
(nono's `--open-port` takes only one port, and one per port overflows
bwrap's argument limit, so a profile is the only practical way to open
a range.) If you change the VM's `ip_local_port_range`, change
`nono-loopback-profile.json` and `compart`'s `eph_lo` and `eph_hi` to
match.

For a fixed port outside that range (e.g., a Rails server's 3000),
list it. Two files in `policy/` list ports, one port
number per line (e.g., `8089`); lines starting with `#`, and blank
lines, don't count. So `echo 3000 >> ~/projects/NAME.dossier/policy/expose-ports`
exposes a port. `bulkhead-workspace prepare` creates both, with only
comments:

- `local-ports`: ports the agent may use on its own loopback (connect
  and listen), e.g., for its tests' servers. Nothing outside the
  compartment can reach them.
- `expose-ports`: ports the agent may also use, and that you can reach
  from the VM at `127.0.0.1:PORT`, e.g., a dev server you open in a
  browser. pasta listens on the VM's `127.0.0.1` only and forwards to
  the agent's server.

`compart` reads and checks both (a line that isn't a port from 1 to
65535, without leading zeros, stops the launch). It turns both into
nono's `--open-port`, and `expose-ports` into `bulkhead-compartment`'s
`--expose-port`, which becomes pasta's `--tcp-ports 127.0.0.1/PORTS`.

Warnings about `expose-ports`:

- Every process on the VM outside a compartment can reach an exposed
  port, not just you.
- Other compartments can't, since their `127.0.0.1` is their own, with
  one exception: a port a harness needs forwarded in (`--forward-port`,
  e.g., `compart pi`'s for the local AI engine, `INFER_PORT`). If you expose
  that port, the other compartment's harness reaches this agent's
  server instead of the real service. Don't expose a port some VM
  service uses.
- The agent's server takes the port on the VM while it runs, so a VM
  program that wants it gets "address in use", and vice versa (then
  pasta fails to start, and the agent with it).
- Changes take effect at the next launch.

For example, to run a Rails server in a compartment and use it from a
browser outside every compartment:

1. `echo 3000 >> "$(compart dossier)/policy/expose-ports"` (run in the
   workspace).
2. Start the server in the compartment, e.g., `compart sh bin/rails
   server`, or have an agent start it.
3. Open `http://localhost:3000` in your browser. pasta listens on the
   VM's IPv4 loopback only, so if that fails, try
   `http://127.0.0.1:3000`, or start Rails with `-b 127.0.0.1`.

A browser outside a compartment has its own protections, but remember
that the agent controls everything that server sends you:

- **Browsers don't separate cookies by port** ([RFC 6265, section 8.5](https://www.rfc-editor.org/rfc/rfc6265#section-8.5)). `localhost:3000` and
  `localhost:8080` share cookies, so the agent's server can read and set
  cookies for every other web app of yours on `localhost` (and the
  other apps' pages can read its cookies). Don't log in to other local
  web apps in that browser profile while you use it; a separate
  browser profile for agents' servers avoids the problem.
- Its pages run JavaScript in your browser, which can send requests to
  other `localhost` ports. Browsers' same-origin rules keep it from
  reading their replies, but not from sending them.
- Treat its downloads as you'd treat any untrusted download.

### Workspace policy

Each workspace's dossier has a `policy/` directory: what you let its
agents do beyond the shared defaults. By default it lets them do
nothing extra. Only you can change it, from outside every compartment;
agents can't see it, so no agent can grant itself anything. That makes
it the place to poke a hole for one workspace when you need to, and
only there.

`compart policy` (run in the workspace) shows it, and changes it,
saying what it did:

```
compart policy                              # show it
compart policy add forward-ports 5432       # add a port to a port list
compart policy add env PGHOST=127.0.0.1     # set a variable (replaces its old value)
compart policy remove env PGHOST            # remove a port, or a variable by name
compart policy set approvals none           # "YOLO" here; "ask" undoes it
compart policy help                         # explain these
```

You can also edit the files yourself (`cd "$(compart dossier)/policy"`).
`bulkhead-workspace prepare` creates each one but `nono-profile.json`,
with comments that say what it does. `compart` checks them all at every
launch, and `compart check` checks them too; a bad line stops the
launch. Changes take effect at the next launch: a running session
keeps what it started with.

| File | Format | Lets agents |
| --- | --- | --- |
| `local-ports` | port numbers | serve on these ports on the compartment's own loopback (see "Ports") |
| `expose-ports` | port numbers | serve on these ports, and you reach them from the VM (see "Ports") |
| `forward-ports` | port numbers | connect to these services on the VM, at `127.0.0.1:PORT` |
| `env` | `NAME=VALUE` lines | have these environment variables |
| `approvals` | `ask` or `none` | act without asking you first, with `none` |
| `nono-profile.json` | a nono profile | do whatever more it grants (files, hosts, ports) |

In each file but `nono-profile.json`, blank lines and lines starting
with `#` don't count.

#### forward-ports: reaching a service on the VM

Each port here becomes a `--forward-port` for `bulkhead-compartment`
(so pasta forwards `127.0.0.1:PORT` in the compartment to
`127.0.0.1:PORT` on the VM), and an `--open-port` for nono. For
example, to let a Rails app's agents use the VM's PostgreSQL:

```
compart policy add forward-ports 5432
compart policy add env PGHOST=127.0.0.1
```

`PGHOST` matters because libpq (and so Rails) otherwise tries only the
VM's Unix socket (e.g., `/var/run/postgresql`), which isn't in any
compartment: its `/run` is its own. So a forwarded TCP port is the way
to reach a VM service; there's no way to forward a Unix socket.

This is a real hole, so think about what's on the other side:

- Agents get whatever that service lets *any* local client do. The
  service sees connections from `127.0.0.1`, so it can't tell an agent
  from you or any other process on the VM. Make sure its own
  authentication limits what agents get.
- For PostgreSQL, that means checking `pg_hba.conf`. A `trust` line
  for `127.0.0.1` lets agents log in as any role, superusers included.
  A superuser can run commands as the `postgres` user on the VM (e.g.,
  `COPY ... TO PROGRAM`), outside every sandbox. So give agents a role
  that isn't a superuser, with a password (put it in `env`, e.g.,
  `PGPASSWORD`, or in the app's own config), limited by `pg_hba.conf` to
  the databases this workspace needs. Some test setups (e.g., Rails
  fixtures, to turn off foreign-key checks) want a superuser; if
  yours does, run a database in the compartment instead (see below).
- The data on the other side isn't in the workspace, so snapshots
  (see "Snapshots") don't cover it. Back it up first (e.g., `pg_dump`)
  if you'd mind losing it.
- Only this workspace's sessions get the forward; other compartments
  still can't reach the service.
- A forwarded port can't be in the range every compartment may use on
  its own loopback (32768 to 60999; see "Ports"), and can't also be in
  `local-ports` or `expose-ports`, since pasta holds it inside the
  compartment, so no agent can serve on it. `compart` refuses both.

When you can, run the service in the compartment instead, which needs
no hole at all. E.g., a private PostgreSQL works in a compartment: run
`initdb` (from `/usr/lib/postgresql/VERSION/bin`) into a gitignored
directory in the workspace, and start it with `pg_ctl`, listening on a
Unix socket in the workspace (`unix_socket_directories`, which can't
hold a comma) or on a port in `local-ports` or the range above. An
agent that's that database's superuser gains nothing, since it runs as
the agent, in the same sandbox. `forward-ports` is for when you need
the VM's own copy, e.g., data you've already loaded there.

#### env: environment variables

Each line is `NAME=VALUE`, and `VALUE` is the rest of the line, as is,
with no quoting or expansion. These go into the session's environment
after the harness's own settings, so they can override what `compart`
sets for it (e.g., `GOOSE_MODEL`), but not what `anon-access` sets
afterward (e.g., `TMPDIR` and `GH_TOKEN`) or removes (credentials).
`compart` refuses names starting with `NONO_` or `BULKHEAD_`, which
would change the sandbox itself; that's what `nono-profile.json` is
for. They apply to `compart sh` too.

Agents can read these, and could send them out, so put a secret here
only if it's fine for an agent to have it (e.g., the password of a
database role that's limited to this workspace's data).

#### approvals: "YOLO" in one workspace

With `none`, each harness skips its own approval prompts while it runs
in this workspace's compartment, quietly:

- `compart claude` adds `--dangerously-skip-permissions` (before your
  own arguments, so, e.g., `compart claude --continue` resumes your last
  conversation in that mode). Claude asks
  you once to accept that mode, and saves your answer in your shared
  settings, which compartments see read-only, so it'd ask at every
  launch. So `compart` also passes `--settings` with
  `skipDangerousMode&#80;ermissionPrompt`, for that session only, which
  skips the question. Your shared settings don't change, so Claude
  elsewhere still asks.
- `compart goose` and `compart goose-desktop` set `GOOSE_MODE=auto`.
  goose takes its environment over its `config.yaml`, so the app's mode
  setting can't change it.
- `compart pi` needs nothing: pi has no approval prompts. (Its
  `--approve` is something else: it trusts the settings and extensions
  a workspace holds.)

The compartment limits agents just as much either way (everything
under "What a compartment can and can't do" still holds), and snapshots and
the git check still work. What you lose is a person seeing each step
first. So, unasked, an agent can change the workspace (snapshots undo
changes to tracked files), send data out through broad GET, and use
every hole this policy pokes, e.g., change the data behind a
`forward-ports` service. `compart` refuses `none` under `~/sensitive`,
where a person's judgment is the point. An agent can't change this
setting, since it can't see `policy/`.

#### nono-profile.json: anything else nono can grant

A nono profile (see `nono profile guide`) whose grants add to the
harness's, e.g., to read a data directory and use one more site for
GET only:

```json
{
  "meta": { "name": "my-workspace" },
  "filesystem": { "read": ["/srv/shared-data"] },
  "network": {
    "allow_domain": [
      { "domain": "api.example.org",
        "endpoints": [{ "method": "GET", "path": "/**" }] }
    ]
  }
}
```

A plain `"api.example.org"` in `allow_domain` would allow every HTTP
method there, not just GET; use endpoints, as nono's shared profile
does.

nono's `--extends` takes only a profile's name, so `compart` runs nono
with `--profile FILE --extends HARNESS-PROFILE`: the harness's profile
is the base, and this file is the last layer. So its lists (paths,
hosts, ports) add to the harness's, and any setting it names overrides
the harness's: it can loosen anything nono controls, so name only what
you mean to change. With a file that adds nothing, nono's sandbox is
the same as without one (checked with `nono run --dry-run` for each
harness's profile). `compart` checks the file with `nono profile show`
at each launch, and `bulkhead-compartment` adds what it grants to what
the compartment sees, as it does for the harness's own profile, and
binds the file itself read-only (nono reads it there, and grants the
agent none of the dossier). As for any profile's grant, a directory it
lets agents write outside the workspace becomes the compartment's own
copy (see "bwrap: the filesystem view"), unless `compartment-paths` says otherwise,
and a path in `/run` is the compartment's own. So this file can't
share a directory, or a VM service's socket, with the VM; use
`forward-ports` for a service.

Follow the same rule as the shared profiles for read grants: public
data yes, credentials no (see `AGENTS.md`).

### GUI programs

When you start `compart` from a terminal on your desktop (so
`WAYLAND_DISPLAY` is set), its compartment gets a display of its own:
a nested `weston` window, titled "Weston Compositor - WL Compartment
NAME" (NAME is `FOO` for `~/projects/FOO`). Nothing shows until a
program in the compartment opens a window; then `weston` starts, and
every GUI program in that compartment, from any of its sessions, shows
inside that one window. You move and resize it by its title bar and
edges; inside it, you move a program's window by its own title bar, or
with Alt and drag. If you close it, its programs lose their display,
and the next one to start opens a new window. When the compartment's
last session ends, `compart` closes it.

For example, in `compart sh`, `gnome-text-editor &` opens the editor in
the compartment's window. A browser works too (e.g., Chromium with
`--ozone-platform=wayland`), but treat it as a test browser, not one
for general browsing: Chrome's own sandbox can't run inside a
compartment, so it prints a warning about `--no-sandbox`, and the
compartment is its only sandbox.

How it works, and what it means:

- `bulkhead-display` (which `compart` runs) keeps each compartment's
  socket in `$XDG_RUNTIME_DIR/bulkhead-display/`, named by a hash of the
  compartment's key, and the compartment sees only that socket's
  directory, read-only. `systemd-socket-activate` holds the socket and
  starts `weston` when a program first connects; `weston`'s own
  `systemd-notify` module then serves it, and every later program.
- `weston` runs beside the compartment, not in it, in its own bwrap
  sandbox: read-only `/usr`, your desktop's socket, and none of your
  files. It draws its window's frame and title itself, so nothing in
  the compartment can change them, though a program can draw anything
  inside the window, including something that looks like a title bar.
- Programs in one compartment share its `weston`, so they share its
  clipboard and drag and drop. That adds little, since they share
  files anyway. Programs in different compartments never share one.
- Text you copy in the compartment's window goes to your desktop's
  clipboard too, so you can paste it elsewhere. It's one way: nothing in
  the compartment can read what you copy elsewhere, and you can't paste
  into the window from outside. The catch: `weston` lets any program
  set its clipboard at any time, with no keypress, so a program in the
  compartment could replace your clipboard (e.g., with a command you'd
  then paste into a terminal). Look before you paste into a terminal,
  or set `BULKHEAD_DISPLAY_COPY=no` (before `compart`) to turn copying
  off. It copies only text, up to 1 MB.
- How copying works: `weston` runs with Xwayland, which only it (and
  the copying) can reach, so Xwayland needs no cookies, and puts each new clipboard of its own on Xwayland's
  clipboard. `bulkhead-display-copy`, in its own bwrap sandbox with
  only that X server and your desktop's Xwayland (`DISPLAY`), copies
  it across with `xclip`. To learn of a new copy, it holds `weston`'s
  clipboard itself (with the same text), so pasting within the window
  gives plain text, not formatting.
- Wayland only: `compart` unsets `DISPLAY`, and sets variables that
  steer toolkits to Wayland (`GDK_BACKEND`, `QT_QPA_PLATFORM`,
  `SDL_VIDEODRIVER`, `MOZ_ENABLE_WAYLAND`, and
  `ELECTRON_OZONE_PLATFORM_HINT`).
- No desktop settings or input methods: a compartment can't reach
  your desktop's dconf or ibus, so `compart` sets
  `GSETTINGS_BACKEND=memory` and `GTK_IM_MODULE=simple`, and unsets
  `QT_IM_MODULE`, `QT_IM_MODULES`, and `XMODIFIERS`. Otherwise GTK
  programs try to write `/run/user/UID/dconf` and `~/.config/ibus`,
  which nono refuses, and you'd get many warnings and a list of
  denials to review when the session ends. A program's settings last
  only while it runs.
- Its log is the dossier's `logs/display.log`.
- Set `BULKHEAD_NO_DISPLAY=1` for no display, and, e.g.,
  `BULKHEAD_DISPLAY_SIZE=1280x720` for another size. By default, it's
  70% of your monitor each way (from `wayland-info`), since GNOME
  maximizes a new window nearly as big as the screen. Over SSH (no
  `WAYLAND_DISPLAY`), there's no display, and the compartment gets no
  `WAYLAND_DISPLAY` either.

### Snapshots

An agent can damage its workspace, by mistake or on purpose, and its
own git history is no help, since it can rewrite that too. So at each
launch, after `bulkhead-git-check`, `compart` runs `bulkhead-snapshot
take`, which saves the files that the workspace's top repository
tracks, as they are in the working tree, in the dossier's
`snapshots/`, where no agent can reach them. If it fails, the session
doesn't start. A workspace with no repository at its top gets none.

In the workspace, outside every sandbox:

- `bulkhead-snapshot list`: the snapshots, newest first.
- `bulkhead-snapshot diff [SNAPSHOT] [PATH...]`: what changed since a
  snapshot (by default the newest), plus files tracked now that it
  lacks.
- `bulkhead-snapshot restore [SNAPSHOT] [PATH...]`: put back the
  snapshot's files (or only those under each PATH). It takes a
  snapshot first, so you can undo a restore. It doesn't delete files
  the snapshot lacks; it lists them. It refuses while a session runs
  in the workspace (`compart` holds a shared lock on the dossier's
  `logs/sessions.lock` for each session), and refuses to write below a
  directory that's now a symlink, which an agent could have planted
  to make it write elsewhere.
- `bulkhead-snapshot refs [SNAPSHOT]`: the repository's refs at the
  time, so you can bring back a deleted branch (`git branch NAME ID`)
  while its commit still exists.

`snapshots/` is a bare git repository, separate from the workspace's
`.git`; each snapshot is a root commit at `refs/snapshots/TIME` (UTC).
`snapshot-feed.py` reads each file (through directory descriptors,
never following a symlink) and gives its exact bytes to `git
fast-import`, so no repository's filters, attributes, or config apply,
and the store's git ignores your own config too. To limit space and SSD
wear, a launch where nothing changed writes nothing (a cache of each
file's inode, size, and times means it doesn't even read unchanged
files), and a launch where something did writes one pack holding only
what's new. One snapshot of a typical set of workspaces took about 145
MiB, and later ones add only what changed.

It always keeps the newest 3 snapshots, and prunes others once they're
30 days old. The space they used comes back at the next full repack,
at most once a week.

It doesn't cover untracked files, history (commits that were never
pushed and got garbage-collected), tracked paths below a symlink, or
damage done during a session, since the newest snapshot is from its
start. `snapshot-plan.md` has the design and why.

## How it's built

`compart` starts every agent like this:

```
compart claude → anon-access → pasta → bwrap → nono run → claude
```

Each layer does a different job, and each backs up the others:

| Layer | Answers | Mechanism |
|---|---|---|
| `compart`, `anon-access` | What does the agent start with? | prepare the dossier, build arguments, strip secrets |
| pasta | What network exists at all? | user, network, and PID namespaces |
| bwrap | What is each path? | a nested user namespace and bind mounts |
| nono | What may the agent touch? | Land&#108;ock, seccomp, and a filtering proxy |
| nftables | Where may the VM send traffic? | the VM's firewall (ports 22, 53, 80, 443, and the secrets server) |

We wrote as little of this as we could. Each of pasta, bwrap, and nono
does one job we'd otherwise have to build and maintain, and all three
are packaged, maintained tools that run without root:

- **pasta** gives each run its own network: a private loopback and
  process list, with a route out to the web but no view of the VM's
  own services. We'd otherwise write port relays and DNS plumbing
  (we tried; see "Why nono doesn't make the namespace").
- **bwrap** decides what some paths *are*: it mounts the compartment's
  own `/tmp`, `~/.claude`, and so on over the shared ones, and makes
  shared setup read-only. It's the only layer that can change what a
  path refers to; it doesn't limit access.
- **nono** decides what the agent may *do*: which files it may read or
  write, which sites, methods, and paths it may reach, and which
  sockets it may open. It does that from profiles (data), and ships
  maintained profiles for each harness. It saves us the most work:
  we'd otherwise write a filtering proxy, Land&#108;ock and seccomp rules,
  and per-harness policy.

Where they overlap, they back each other up. bwrap alone wouldn't stop
an agent from reading the rest of your home, and nono alone wouldn't
stop two projects' agents sharing `/tmp` or `~/.claude`. If the proxy
were bypassed, pasta would still block the VM's local services and
nftables would still limit ports; without pasta, Land&#108;ock would still
refuse connections to those services, though the agent could list
them again.

The sections below say how each one is set up.

### compart and anon-access

`compart sh COMMAND...` runs COMMAND the same way, but with no
harness: under `bulkhead-sh` (nono's own `linux-host-compat`, plus the
runtimes and git config the harness packs add, and a writable
workspace), with your `$SHELL` if you give no COMMAND. Use it to see
what an agent sees (e.g., `compart sh ls -A /tmp`), or to run a tool
you don't trust.

Unlike any harness, `compart sh` may read bash's startup files
(`/etc/bash.bashrc`, `/etc/profile`, `~/.bashrc`, `~/.profile`,
`~/.bash_aliases`, and friends), so your shell works as usual. nono's
`deny_shell_configs` denies them to every harness, since they may hold
secrets; `bulkhead-sh` lifts that for reading only
(`bypass_protection` plus `read_file`). No sandbox can write them,
since nothing grants writing in `~` or `/etc`. So **never put secrets
in your shell's startup files**: keep them on the host (see
`secrets-client`), where every release needs your approval. Bash's
history stays in memory (`HISTFILE` is empty), since nono denies
writing `~/.bash_history`.

Inside any compartment or nono sandbox, `~/.bash_aliases` makes no
`BULKHEAD_AUTH_SESSION` (it unsets it), and `secrets-client` refuses at
once, saying you're inside compartment NAME, rather than asking the
secrets server, which would refuse anyway.

`compart` runs one harness's setup (see its `case`), then
`bulkhead-workspace prepare`, which finds the current directory's
workspace and creates its dossier. It refuses a directory no agent may
start in: anything matching `workspace-forbidden` (e.g., `~`,
`~/projects` itself, dot directories, a dossier, `/tmp`), a workspace
at or above `~`, or one that holds another workspace's dossier.

`compart` then builds the harness's `nono run` command, adding:

- `--extends bulkhead-loopback` always (port 0 and the ephemeral range;
  see "Ports").
- `--extends bulkhead-broad` outside `~/sensitive` (broad GET and HEAD).
- `--log-file` in the dossier's `logs/`, outside every sandbox grant.
- `--read DOSSIER/inbox`, `--read DOSSIER/outbox` plus `--write
  DOSSIER/outbox` (nono merges them into read-write; nono splits
  `--allow`'s path at commas), and an `--open-port` for each port in
  `DOSSIER/policy/local-ports`, `expose-ports`, and `forward-ports`.
- With a `DOSSIER/policy/nono-profile.json`, `--profile` names that
  file, and `--extends` the harness's profile (see "Workspace policy").

It runs that through `anon-access`, with options for
`bulkhead-compartment`: an `--expose-port` for each port in
`expose-ports`, a `--forward-port` for each VM port the harness
needs (e.g., `compart pi`'s for the AI engine) or `forward-ports`
lists, so pasta forwards that VM port in, and `--nono-extra` for
`nono-profile.json`. The dossier's `local-ports` aren't forwarded:
they're for the agent's own servers. Before that, it sets the
dossier's `env` variables, and, with `approvals` set to `none`, the
harness's own way of not asking (see "Workspace policy").

`anon-access` works for any command, not only a harness (e.g.,
`anon-access gh ...`, or your shell when you give no command). It runs
`bulkhead-workspace prepare` too, strips credentials from the
environment, and runs `bulkhead-compartment` with the command.

### pasta: the network namespace

pasta's job is to give each run a network of its own that still has a
route out. A new network namespace alone has no route out, and the
agent needs one to reach nono's proxy's upstream; sharing the VM's
namespace would let the agent see (in `/proc/self/net`) and try every
service listening on the VM. pasta makes the namespace and connects it
to the outside through ordinary sockets on the VM, forwarding only what
we ask. It also forwards DNS, and its PID namespace hides the VM's
other processes.

pasta (from Ubuntu's `passt` package, the default network for rootless
podman) creates new user, network, and PID namespaces and runs bwrap
in them. `bulkhead-compartment` runs it as:

```
pasta --config-net --quiet \
  --tcp-ports none --udp-ports none --udp-ns none --tcp-ns PORTS \
  --map-host-loopback none --map-guest-addr none \
  --dns-forward 169.254.53.53 --dns-host 127.0.0.53 -- bwrap ...
```

pasta's defaults suit containers, not us, so we override them:

- `--tcp-ns` and `--udp-ns` default to `auto`, which forwards every
  port listening on the VM's loopback into the namespace. We forward
  none, except `--tcp-ns` for each `--forward-port` (`PORTS`, or
  `none`). A connection to `127.0.0.1:PORT` inside then reaches
  `127.0.0.1:PORT` on the VM.
- `--tcp-ports` and `--udp-ports` default to `auto`, which forwards
  ports the agent listens on out to the VM. We forward none, except
  `--tcp-ports 127.0.0.1/PORTS` for the dossier's `expose-ports`. Then
  we add `--host-lo-to-ns-lo`, so these connections reach the
  namespace's `127.0.0.1`, where agents' servers usually listen.
  Without it, pasta sends them to the namespace's public address from
  the `--map-host-loopback` address, and since that's `none`, it drops
  them. It applies only to the ports `--tcp-ports` lists.
- By default, connections to the namespace's gateway address go to the
  VM's loopback. `--map-host-loopback none` and `--map-guest-addr none`
  turn that off.

pasta gives the namespace a route out through ordinary sockets on the
VM, so nftables still applies to everything it sends. In practice only
nono's proxy uses that route, since Land&#108;ock confines the agent itself
to the proxy and its opened ports.

DNS needs one more step. Ubuntu's `/etc/resolv.conf` points to
systemd-resolved at `127.0.0.53`, which is on the VM's loopback and so
out of reach. pasta maps `169.254.53.53` inside to the VM's first IPv4
resolver (read from `/etc/resolv.conf`), and bwrap mounts
`netns-resolv.conf`, which names that address, over the file
`/etc/resolv.conf` points to.

pasta's own AppArmor profile runs its command unconfined (`Ux`), so
bwrap still runs under its usual profile. But the capital `U` also
scrubs the environment: glibc drops its "unsecure" variables, such as
`TMPDIR`, `TZDIR`, `LOCPATH`, and the `LD_*` and `MALLOC_*` debugging
knobs. Without `TMPDIR`, nono expands `$TMPDIR` in `bulkhead-claude` to
`/tmp`, and Claude Code refuses `/tmp/claude-UID`. So bwrap sets
`TMPDIR` again. We let the rest go: they're rarely set, and a sandbox
is better off without the loader's debugging knobs. If one of them
turns out to matter, have bwrap set it too. pasta passes through the
terminal, the rest of the environment, and the exit status. Each run
gets a fresh namespace, which goes away when the command exits.

### bwrap: the filesystem view

bwrap's job is to give each compartment its own copy of the paths
every harness writes to (e.g., `/tmp` and `~/.claude`), so one
project's agent can't leave something there for another's to read or
run. nono can only allow or deny a path, not redirect it, so without
bwrap every agent would share those paths. bwrap starts from the real
filesystem, so agents use the tools installed on the VM, and it leaves
access control to nono.

A compartment sees one of two views of the filesystem (TRANSITIONAL;
`BULKHEAD_VIEW` picks one):

- `allowlist` (the default): an empty root with only what the
  harness's nono profile grants (as nono resolves it at launch,
  read-only where nono says read), what nono itself needs before it
  sandboxes the agent (its config and state, and the dossier's
  `logs/`), and what we provide (our own `/proc`, `/dev`, `/run`, and
  `/tmp`, and the symlinks in `/`, `/etc`, and `/var`, which hold only
  their targets' names). A grant inside `/dev`, `/proc`, `/run`, or
  `/tmp` means only what `compartment-paths` says, since those are the
  compartment's own (`linux-host-compat` grants all of `/run`, for
  one). Anything else (an unknown socket, another workspace, `~/.ssh`)
  isn't there at all, so we needn't find each thing to hide.
  `tests/compartment-test.sh` checks, under each harness's profile,
  that what nono doesn't grant is absent and what it grants is present.
- `full`, the fallback (`BULKHEAD_VIEW=full compart claude`): the VM's
  whole filesystem, with what we've found must be hidden or replaced
  (below). nono still denies everything it doesn't grant. If something
  works only with `full`, the allowlist view is missing a path; once
  it's gone a while without that, `full` goes.

Both start each compartment's writable grants as private copies (see
below), and apply `compartment-paths` last.

bwrap (bubblewrap) runs unprivileged in a nested user namespace and,
in the full view, starts from the real filesystem (`--dev-bind / /`), except `/dev`,
which is the compartment's own minimal one (`--dev /dev`) with its own
ptys. The VM's `/dev/pts` holds every terminal, yours and other
agents', all owned by you, so with it an agent could read another
terminal's input (e.g., a password you type) or write into it. It then mounts
over the paths `compartment-paths` lists, each as one of these kinds:

- `private`: the compartment's own copy, from `DOSSIER/state/` (named
  by the path with `/` as `%`), created empty the first time. E.g.,
  `~/.cache`, `~/.claude`, `~/.local/state/claude`,
  `$XDG_RUNTIME_DIR/cc-socks`, and `~/.pi/agent`.
- `ro`: the real path, read-only, so shared setup applies everywhere
  but no compartment can change it. E.g., `~/.agents`, `~/.pi`,
  `~/.claude/CLAUDE.md`,
  `settings.json`, `keybindings.json`, `agents`, `commands`, `hooks`,
  `skills`, and `plugins`.
- `tmpdir`: `/tmp` becomes the current directory's `.tmp` (on disk),
  which is also the compartment's `TMPDIR`.
- `shared`: nothing; it records a path every compartment shares on
  purpose (Claude's login, in `~/.local/state/bulkhead/claude-credentials`).

A `ro` path inside a `private` one (e.g., `~/.pi/agent/settings.json`)
needs a placeholder in the compartment's copy for bwrap to mount over,
and bwrap makes an empty one. If you later delete the shared file, the
harness would find that empty placeholder instead of no file. So each
launch first tidies each such path's place in the copy: it removes a
symlink (which would send the bind elsewhere), and an empty
placeholder that's of the wrong kind or for a path that's gone. Any
other file there is the compartment's own, so it stays.
`bulkhead-compartment --tidy` does only that. Any new `ro` line inside
a `private` one gets this, with no new code.

`ro` also covers paths a harness's nono pack grants read-write that no
compartment should write for another to read, since a profile that
extends a pack can't take back its grants: nono's
`~/.config/nono/profile-drafts` (to draft a profile, write it in a
workspace and move it there yourself), and the `~/.claude.json`,
`~/.claude.json.lock`, and `~/.claude.lock` that `nolabs-ai/claude`
grants (Claude doesn't need them, since its config is in its private
`~/.claude`), and the `~/.pi` that `nolabs-ai/pi` grants. pi writes lock files
beside the files it reads (e.g., `trust.json.lock`), so `~/.pi/agent`
is private instead, with your shared pi setup (e.g., `settings.json`,
`models.json`, `AGENTS.md`, and `extensions`) read-only inside it.
`compart pi` rewrites `models.json` before the compartment starts.
Each compartment keeps its own `trust.json`, so an agent can't mark
another project trusted, and doesn't see your `auth.json`. To change
pi's shared settings, run pi outside any compartment. For a path that doesn't exist, `ro` binds nothing, and
then nono can't grant it either, since Land&#108;ock grants only paths that
exist when the sandbox starts.

The lesson: a pack's write grant to a real path outside the workspace
is a channel between compartments unless `compartment-paths` makes it
private or read-only. We found these by hand, and a pack update can
add more, so `bulkhead-grant-check` now checks: it asks nono for each
profile `compart` uses (`nono profile show --format manifest`, which
resolves `extends` and groups) and warns about each path it lets
agents write, outside `/dev`, `/proc`, and the workspace, that
`compartment-paths` doesn't cover. `compart` runs it after every
session, as does `compart check`, and `ci.sh` runs it where nono's
packs are installed. It found one we'd missed: `bulkhead-sh` and
`nolabs-ai/pi` grant all of `~/.cache`, so it's now private.

That still meant finding each one and patching it, so now a new one
can't leak in the first place: each directory the harness's profile
lets agents write (as nono resolves it, at launch) is the
compartment's own copy by default, unless `compartment-paths` says
otherwise (e.g., `ro` for your shared setup, or `shared`), or it's the
workspace, the dossier, `/dev`, or `/proc`. `compart` passes the
profile (`--nono-profile`). At worst, a harness then misses what's in
a directory it shared before, which you'd notice, rather than sharing
it with every compartment, which you wouldn't. If nono can't say what
the profile grants, or it grants a directory holding the workspace,
the compartment doesn't start. A file can't get a private copy that
way, so `bulkhead-grant-check` now warns only about writable files
`compartment-paths` doesn't cover.

bwrap also mounts `netns-resolv.conf` (see above), sets
`BULKHEAD_COMPARTMENT` to the compartment's key (`projects-NAME`,
`sensitive-NAME`, or `dir%PATH`), and sets the hostname to `c-` and
at most 8 characters of the workspace's name, in a UTS namespace of
its own (pasta already gave each run a hostname, `pasta-...`, so
nothing can depend on the VM's). The state lives in the dossier, outside
the workspace rather than in it, so it can't arrive with a workspace's
contents, and nono doesn't grant the agent the dossier directly.

Anything a harness writes that another compartment could read or run
belongs in `compartment-paths`; list every harness's paths there.

### nono: what the agent may touch

By default, nono doesn't limit connecting to a Unix socket by path on
Linux: its capability file says
`"pathname_socket_enforcement": "linux_unmediated"`, so the sockets
its profiles list aren't enforced. We found this with a probe from
inside a compartment; until then, an agent could connect to Docker's
socket (root on the VM, if you're in the `docker` group), the session
bus (through which systemd runs programs outside every sandbox), your
SSH and GPG agents, another compartment's browser and nono
supervisor, and nono's control sockets for every session. Now our
shared profiles turn on nono's `linux.af_unix_mediation`
(`"pathname"`), a default-deny supervisor for those sockets, and allow
back only the agent's own (in its workspace and `/tmp`) and the ones
a profile lists (e.g., speech-dispatcher, and Claude's `cc-socks`).
bwrap's empty `/run` and hidden workspaces are a second layer. nono
reports every connect it blocks when a session ends, so a blocked
connect that's routine would be a useless warning, which trains you
(and agents) to ignore warnings. glibc's connect to nscd's socket, on
every user lookup, is one: so in a compartment that socket is one
nothing listens on (nono insists an allowed socket be a real one),
which the profiles allow, and the kernel refuses the connect at once.
SSSD's socket (`/var/lib/sss/pipes/nss`, which glibc tries for a name
`/etc/passwd` lacks) and the system D-Bus (which Chromium and Electron
apps try) get the same stand-in. The VM's real ones are never behind
it. The lesson: check what a sandbox really enforces, from inside it, rather
than what its policy says.

nono splits an `--allow` path at each comma (it also reads
`NONO_ALLOW`, a list), but not a `--read` or `--write` path. So
`--allow ~/projects/,x.dossier/outbox` once granted `~/projects/`
read-write, which let an agent write its inbox and logs. `compart` now
grants the outbox as `--read` plus `--write`, which nono merges into
one read-write grant. `compartment-test.sh` caught it only because its
workspaces' names start with a comma, and because its sweep plants
markers in the grants nono actually made, not the ones we asked for.
The lessons: test with names holding characters a tool might treat
specially, and check the grants that result.

nono's job is to limit what the agent can touch, from policy written as
data. It runs inside bwrap and sandboxes the harness with Land&#108;ock and
seccomp, using its shared `default` profile (`nono-default-profile.json`)
plus the harness's pack and small profile (e.g., `bulkhead-claude`).

The shared profile lets agents read what's installed and where it comes
from (dpkg's and apt's state and settings), so, e.g., `apt-cache policy`
and `apt download` work; that's no more than `/usr` already shows. It
doesn't grant apt's credentials (`/etc/apt/auth.conf` and
`auth.conf.d`), which `ci.sh` checks no profile grants. Keep passwords
out of apt's other files (e.g., a proxy's in `apt.conf.d`, or one in a
`sources.list` URL), which agents can read.

Without nono, we'd have to write and maintain all of this ourselves:

- **A filtering proxy.** It allows only listed sites and, per site,
  only listed HTTP methods and paths; to see those inside HTTPS it
  terminates TLS with a per-session certificate authority. Land&#108;ock
  then makes sure the agent can't go around it.
- **Filesystem rules.** bwrap could build an allowlisted view by
  mounting only granted paths, but we'd have to write code turning a
  policy into mount arguments. Land&#108;ock checks every access by path,
  independently of mounts, so a mount mistake (or
  `BULKHEAD_NO_COMPARTMENT=1`) still doesn't expose your home
  directory.
- **seccomp rules**, e.g., refusing UDP sockets.
- **Per-harness policy.** nono's packs (e.g., `nolabs-ai/pi`) already
  list what each harness needs, and profiles can `extends` one
  another, so we write only a shared default and a small profile per
  harness.
- **Diagnosis.** `nono why` explains any denial.

Files:

- The workspace and the paths the profiles grant; the rest of home is
  denied.
- `/tmp`, read and write. bwrap makes it the compartment's own, so
  reading it can't reveal another compartment's files. nono alone
  grants only write there, so tools that hard-code `/tmp` (ignoring
  `TMPDIR`) couldn't read back their own files.
- `inbox/` read-only, `outbox/` read-write, and nothing else in the
  dossier.

Network:

- nono starts a proxy on the namespace's loopback and points the agent
  at it. The proxy allows only the domains, paths, and methods the
  network policy lists, and refuses the rest before anything leaves.
- Land&#108;ock lets the agent open TCP connections only to the proxy and
  to ports opened with `--open-port`, and bind only those ports.
  seccomp refuses to create UDP sockets, so the agent can't do its own
  DNS lookups; the proxy resolves names for it.
- Land&#108;ock scopes abstract Unix sockets to the sandbox, so the agent
  can't connect to one made outside it. (pasta's network namespace
  separates them too, since abstract sockets belong to a network
  namespace.)

## Why nono doesn't make the namespace

nono can make a network namespace itself (`--isolate net,loopback`),
and with it, the agent could use any loopback port. But not inside
bwrap on Ubuntu. Ubuntu's AppArmor profile for bwrap
(`/etc/apparmor.d/bwrap-userns-restrict`) runs everything bwrap starts
under the stacked profile `unpriv_bwrap`, which has
`audit deny capability`. Creating a network namespace needs
`CAP_SYS_ADMIN`, even inside nono's own user namespace, so nono fails
with "Operation&#32;not permitted". The kernel log shows the denial:

```
apparmor="DENIED" operation="capable" profile="unpriv_bwrap" comm="nono" capname="sys_admin"
```

nono's error message blames `kernel.apparmor_restrict_unprivileged_userns`
and suggests an AppArmor profile for nono, but that's not the cause, and
such a profile wouldn't help: bwrap's exec rule picks the profile, and
`deny` beats any `allow` in it.

We rejected these alternatives:

- **Loosening AppArmor** (e.g., a rule in
  `/etc/apparmor.d/local/bwrap-userns-restrict` sending nono to a
  profile with `capability sys_admin`): that gives nono more privilege.
- **Running nono outside bwrap:** bwrap can't run inside nono.
- **bwrap's own `--unshare-net`:** then nono's proxy has no route out.
  We tested a fix: socat-style relays over Unix sockets (which cross
  network namespaces) for each forwarded port, nono's `--upstream-proxy`
  pointed at a CONNECT proxy outside, and care over startup order. It
  worked, and nono didn't need DNS inside, but it needed more pieces
  than pasta, which does all of it.

## Why bwrap and pasta, not a higher-level tool

We need the VM's real filesystem (so agents use the tools installed
there), a few private per-project paths, and a network namespace that
still has a route out, all without root. bwrap and pasta are Ubuntu
packages that do exactly that, and they're already the parts Flatpak
(bwrap) and rootless podman (pasta) are built on. We looked at these
alternatives in Ubuntu's repositories and rejected them:

- **Rootless podman:** it handles the environment and pasta networking
  for you, but it's built around images. Agents would lose direct use
  of the VM's installed tools unless we built and maintained an image
  of them.
- **firejail:** closest in features (`--private-tmp`, `--whitelist`,
  per-run networks), but it's setuid root, with a long history of
  vulnerabilities, so it adds root attack surface we otherwise avoid.
  It scrubs the environment too.
- **`systemd-run --user`:** it offers `PrivateTmp`, `BindPaths`, and
  `TemporaryFileSystem`, but its `PrivateNetwork` gives no route out,
  so we'd still need pasta. It would also tie the agent's lifetime to
  a transient systemd unit, which is more to manage than one `exec`.
- **systemd-nspawn, LXD, and full containers:** they need root (or a
  privileged daemon) and, like podman, a separate root filesystem.

## Claude's login

When you log in (`/login`) in `compart claude`, nono's `oauth_capture`
(in `nono-claude-profile.json`, following nono's own example for
Claude Code) intercepts Claude's token endpoint
(`https://platform.claude.com/v1/oauth/token`). It keeps the real
access and refresh tokens in its own state (`~/.local/state/nono`,
which no sandbox can read; `ci.sh` checks), and gives Claude phantom
tokens instead, which Claude saves in the shared credentials file. When
Claude calls `https://api.anthropic.com`, nono's proxy swaps the
phantom for the real token; nowhere else does a phantom work. A
refresh goes the same way, so the file never holds a real token. nono
keeps the real tokens for up to 90 days; after that, log in again.

The route's name, `_anthropic_oauth`, matters. nono (0.82) makes a
route named `_ep_HOST` for each `allow_domain` entry with endpoints
(ours for `api.anthropic.com`, and broad mode's `*.com`), and for each
request it uses the first matching route in name order. It swaps
phantoms only on the oauth route, so if an `_ep_` route sorts first,
Claude's phantom reaches Anthropic unchanged and every call gets a 401.
So the name starts with `_a`, which sorts first.

This protects your login from being taken: an agent, or anything it
downloads, can copy the phantoms, but they're useless outside nono's
proxy. It doesn't stop an agent using your account through the proxy
while it runs, as Claude itself does.

`compart claude` sets `CLAUDE_SECURESTORAGE_CONFIG_DIR` to the shared
credentials directory in nono's own environment. A profile's
`set_vars` can't do it: unless nono already has that variable, it sets
it to "" for Claude (to keep macOS Keychain lookups working), and with
"" Claude keeps its login in `~/.claude`, i.e., in each compartment,
outside `compart claude`'s checks.

`compart claude` refuses to start if the shared credentials file, or
the compartment's own `~/.claude/.credentials.json`, holds a real
refresh token (anything not starting with `nono_`): a login from before
this, or one copied in. Delete the file, revoke that login in your
Claude account's settings (every agent could read it), and, if
`compart claude` asks, log in again. With `BULKHEAD_NO_COMPARTMENT=1`,
it checks your own `~/.claude/.credentials.json` instead, since the
agent then sees it.

## Escape hatches

- `BULKHEAD_NO_COMPARTMENT=1 compart claude` (or another harness):
  skip bwrap and pasta entirely, if compartments won't start. nono
  still runs, with its phantom-token login, but compartments share
  `/tmp`, `~/.claude`, and so on. Since the default profile grants
  reading `/tmp`, the agent can then read the VM's shared `/tmp`, too.
  It prints a warning.
- `claude-unsandboxed`: the last resort, if nono itself won't run.
  It runs Claude Code with no sandbox at all, so it can read and
  change all your files. The shared login's phantoms don't work
  without nono, so it needs its own, real login, which it keeps with
  the rest of its state in `~/.local/state/bulkhead/claude-unsandboxed`
  (its `CLAUDE_CONFIG_DIR`). No nono profile grants that directory
  (`ci.sh` checks), so no sandbox can read that login. It links your
  `~/.claude/CLAUDE.md` in, strips the same session handle and tokens
  `anon-access` does, and refuses to run inside a sandbox. Log out
  (`/logout`) when you're done.

Use these only to work around a breakage.

## Known gaps

- An agent's own sockets must be in its workspace or `/tmp`; one
  elsewhere needs a `unix_socket` entry in a profile.
- A compartment can't use your desktop's clipboard (e.g., Claude's
  `/copy`), and you can't paste into its `weston` window from the rest
  of your desktop (copying out works).
- GUI programs must speak Wayland; there's no X11 (Xwayland).
- nono still refuses loopback ports that aren't opened, even though
  the namespace is private, because it doesn't know that.
  `bulkhead-loopback` opens port 0 and the ephemeral range, but you
  still list fixed ports outside that range (e.g., 3000) in
  `policy/local-ports`. A nono option to allow every loopback port in a
  namespace it didn't make would close this.
- Snapshots (see "Snapshots") cover only tracked files, taken at
  launch. nono's own rollback snapshots wouldn't help, since
  `--rollback-dest` must be a directory the sandbox can already write.
- An agent can't read its own `policy/`, so it can't see why something
  is allowed; `nono why --self` usually explains it.
- An agent can't install or change shared setup from inside a
  compartment, since it's read-only there. E.g., goose can't install a
  plugin into `~/.agents/plugins`, and Claude can't add a skill to
  `~/.claude/skills`. Do that from outside any compartment (e.g., run
  the harness's install command in a plain shell), and every
  compartment then sees it.
- nono's error message for the AppArmor denial points to the wrong
  cause; it's worth reporting upstream.
- pi can't change its shared settings from inside a compartment (e.g.,
  with `/settings`), since they're read-only there; how pi reacts to
  that isn't tested yet.
- goose's settings (e.g., `/mode`, "always allow" for a tool, and its
  telemetry answer) are per compartment, so goose asks its first-run
  questions in each; your shared goose setup (e.g., its `AGENTS.md` and
  skills) is read-only there (see `goose.md`).

## Testing

`./ci.sh` checks the workspace refusals, that
`bulkhead-workspace prepare` makes the dossier and notices moves, the
arguments `bulkhead-compartment` builds (with `--dry-run`), including
that pasta forwards nothing unless asked, and the command line
`compart claude` builds (with a stand-in `anon-access`), including the
port lists, and that `bulkhead-git-check` notices and explains new
repository settings (filters, hooks, nested repositories, included
files, and a planted `commondir`) and that `compart` won't start until
you approve them. It also checks that `compart claude` points Claude at the shared
credentials directory and refuses a real Claude login there or in the
compartment's `~/.claude`, and that no nono profile
grants `claude-unsandboxed`'s directory or nono's token store.
`tests/compartment-test.sh` runs
real compartments; run it by hand in a VM, outside any sandbox (bwrap
can't run inside nono). It checks the file isolation, the inbox and
outbox, that an agent can't see or reach the VM's loopback services,
that a compartment keeps your uid and `TMPDIR`, that names resolve in
the compartment, that a forwarded port works and an unforwarded one
doesn't, that you can reach an exposed port and another compartment
can't, that an agent reaches an allowed site through nono's proxy,
that an agent can't reach the host's secrets server (directly or
through the proxy), and that abstract sockets stay apart.

It also sweeps for anything a compartment shares, under each harness's
profile (`tests/compartment-sweep.py`): it tries every Unix socket on
the VM (only the allowed ones may connect), plants a marker in every
directory nono lets the agent write (none may show outside the
compartment, or in another, but its outbox's), and holds a kernel key
(another compartment mustn't see it). These test what matters, not how
we do it, so they still mean something if the mechanism changes. Each
has a positive control (e.g., the outbox's marker must show), so a
sweep that found nothing can't pass. Run it after a nono or pack
update.
