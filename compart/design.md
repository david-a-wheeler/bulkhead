# compart's design decisions

This records what we decided and why, so you can change it knowingly.
Each entry gives the decision, the reason, and what we rejected.
`compartments.md` says how it all works; `history/` holds the design
notes and plans these came from, as they were written. Add an entry
when you make a decision a later reader might undo by mistake.

## Combine existing tools; don't write a sandbox

We use nono for the sandbox (files, system calls, and the network
through its filtering proxy), bwrap (bubblewrap) for each compartment's
view of the filesystem, and pasta for its network namespace. Each is
maintained by people who know that job, and nono's packs already say
what each harness needs. Our own code only decides what goes where.
We rejected writing our own launcher or sandbox: it would be more code
to review, and we'd have to keep up with each harness ourselves.
`other-sandboxes.md` compares other sandboxes.

## A workspace is a compartment, with a dossier outside it

Each workspace (a project under `~/projects` or `~/sensitive`, or
another directory you approve) is one compartment. Its dossier holds
what its agent mustn't control or must never arrive with the
workspace's contents: its policy, logs, git approvals, snapshots, the
harnesses' private state, and its `/tmp`. The dossier is beside the
workspace or in `~/.local/state/compart/dossiers`, never inside it,
and no agent is granted any of it but its inbox (read-only) and
outbox. We rejected a dot directory in the workspace: anything there
can be planted by whoever made the workspace's contents (e.g., a
cloned repository).

## Each compartment gets its own /tmp, not just a TMPDIR

Before compartments, we only set `TMPDIR` to a per-directory temp
directory. That almost works, since many programs honor `TMPDIR`. But
a few don't, and too many check whether `/tmp` gives them access
before they'll run, so they failed under a sandbox that refused the
shared `/tmp`, or would have shared it if it didn't. Replacing `/tmp`
itself (with bwrap) is simply more reliable, so each compartment has
its own `/tmp`, and its `TMPDIR` is `/tmp` too.

## Nothing bwrap mounts comes from inside the workspace

compart and bwrap run outside every sandbox, and bwrap follows
symlinks when it mounts, so a path inside the workspace (other than
the workspace itself) must never be a mount's source: the agent can
replace it with a symlink between sessions. So each compartment's
`/tmp` is in its dossier (`DOSSIER/state/tmp`), not the workspace.

It used to be the workspace's `.tmp`, so you could see an agent's temp
files. But an agent could replace `.tmp` with a symlink to, e.g., its
own dossier's `policy/` (or `~/.config/compart`, or `~/.ssh`), and at
its next launch bwrap would mount that as `/tmp`, which most harness
profiles let agents write. The agent could then give itself any
grant (in `policy/nono-profile.json`), turn off approvals, or approve
a git hook it planted, which would then run outside every sandbox. A
check that `.tmp` isn't a symlink wouldn't do: another session in the
same workspace could swap it right after the check. We also rejected
binding an opened directory (`--bind-fd`): more code, and it depends
on pasta passing the descriptor on. The dossier is out of every
agent's reach, so there's nothing to check or race.

The same rule covers everything compart does outside the sandbox: it
never reads, runs, or keeps files in the workspace, since the
workspace's agent could change them meanwhile (it does keep
`XDG_CACHE_HOME` there, but only as a name in the session's
environment; nothing outside the sandbox uses it). `/tmp` is in code
(`compart-enter`), not in `compartment-paths`, so deleting a line
can't bring back a shared `/tmp`.

## Start each compartment's view empty

A compartment's filesystem starts empty, and we bind in only what the harness's nono profile grants (as
nono resolves it), plus what nono itself needs. So an unknown socket,
another workspace, or `~/.ssh` isn't there at all, and we needn't find
each thing to hide. We started with the opposite (the VM's whole
filesystem, minus what we'd found must be hidden), and dropped it once
the empty start had proven itself: a list of what to hide is never
done, and it was more code to review.

## Private by default

Each directory a profile lets agents write becomes the compartment's
own copy, unless `compartment-paths` says otherwise. So a path a pack
update adds is never shared between compartments by accident; at worst
the harness misses what's there. `compart-grant-check` warns about
writable files (which can't be copied that way) that
`compartment-paths` doesn't cover.

## Read public data, never credentials

Profiles grant reading public programs and data, but never a path
with a significant chance of holding credentials, since on Linux nono
can't deny a file inside a granted directory. See
`profiles/README.md`, which records the exposures we can't avoid.

## Network: a namespace of its own, and an allowlist

pasta gives each run its own network namespace, so an agent can't see
or reach the machine's local services, except the ports its policy
forwards. nono's proxy then limits which hosts it may reach and how.
Outside `~/sensitive`, agents may GET and HEAD any site, since most
work isn't sensitive and a narrow list breaks too much; under
`~/sensitive`, only a narrow list applies, and agents must ask before
they act. `history/agent-network-plan.md` has the details.

## Remove known credentials from the environment

compart removes the variables known to hold credentials (e.g.,
`SSH_AUTH_SOCK` and `GH_TOKEN`), and a site's `env.sh` may remove more.
We rejected passing only known-safe variables, since harnesses need
much of your environment. This is defense in depth: the main defense
is to keep long-lived secrets off the machine.

## Protect git outside the sandbox, not inside

An agent can write its workspace's `.git`, and git then runs what it
says when you next run git there. Rather than run git only in a
sandbox, we pin git's riskiest settings for every login, run a
repository's hooks only once you've approved each, and check each
repository's settings before and after every session.
`git-check-rationale.md` says which changes ask and why.

## Claude's login: phantom tokens

nono keeps the real Claude tokens and gives Claude phantoms that work
only through nono's proxy, so an agent can't take your login. See
`compartments.md`, "Claude's login".

## Harnesses and site additions are files

Each harness is one sourced file, and a site's files (in
`/usr/local/etc/compart`, owned by root) may replace or add harnesses,
an `env.sh`, and git hooks. So adding a harness, or adapting compart to
one site, needs no change to compart's code. They run outside every
sandbox, so only root may change them.

## Snapshots before each session

compart takes a snapshot of the files the workspace's git repository
tracks before each session, so you can undo an agent's damage.
`history/snapshot-plan.md` has the design.
