# bulkhead's files

What each file in this repository does. For what bulkhead is, see
[README.md](README.md); to install it, see [INSTALL.md](INSTALL.md).

- `config.sh`: the setup scripts' settings (name, email, ports, ...),
  with defaults for anyone. Rather than editing this tracked file, copy
  `config.local.sh.example` to `config.local.sh` (gitignored) and set
  overrides there. `config.sh` sources it last, so anything set there
  wins, and your `git pull`s of this repo stay clean.
- `people/NAME/`: a person's tracked settings (`config.sh`, and their
  own `AGENTS.md`), which their `config.local.sh` sources; see
  `people/README.md`. `people/dwheeler/` is David A. Wheeler's.
- `common.sh`: shared shell functions (`host-setup.sh`/`vm-setup.sh` source
  it): template rendering, idempotent block-insertion into dotfiles, git
  config niceties, and a "don't clobber a locally-edited file" install helper.
- `host-backend.sh`: the host-side calls that are specific to *how* this
  host stores secrets and enumerates guests (`store_secret`,
  `retrieve_secret`, `secret_exists`, `delete_secret`, `enumerate_guests`),
  named after what they do rather than how. Today there's exactly one
  implementation of each (macOS Keychain, UTM's `utmctl`); see
  architecture.md's "Currently supported" note.
- `manage_models.py`: the host's model list (`models.local.yaml`) as
  data: reading and checking it, the queries the other scripts need
  (roles, files, default), rendering llama-swap's config, and the changes
  (`add`, `remove`, `default`, `update`, `sync`, `outdated`, `prune`,
  `restore`). A model's bookkeeping (its `files`, `generated`, and
  `notes`) lives in real YAML fields llama-swap ignores, so a load-and-dump
  keeps all of it. `tests/test_models.py` checks it.
- `host-install.sh`: where the engine's files go, and installing them
  root-owned, each checked before it replaces the running engine's.
  `host-setup.sh` and `install-models.sh` source it.
- `host-setup.sh`: host setup (macOS today): what every Mac gets, then
  each part `config.sh`'s `PARTS` lists that has a file in `host-parts/`
  (`secrets.sh`, the secrets server; `engine.sh`, the local AI engine).
- `manage-models.sh`: a thin wrapper that runs `manage_models.py` under
  the venv `host-setup.sh` builds (see that entry). It manages the host's
  models, without sudo: `list` them; `add` a generalist from its GGUF
  file's Hugging Face link (with its vision projector, if the repository
  has one), or a specialist from the sd-server arguments you'd use
  (`--sd-args`, each model file written as its link); `remove` any model
  (which archives it under the list's `archive:` section); `restore` to
  bring an archived model back; `default` to show or set the default;
  `sync` to download what the list names (only GGUF and safetensors,
  matching their published SHA-256); `outdated` and `update` to find and
  install publishers' updates (`host-setup.sh` runs `outdated --quiet`,
  which lists only what you can act on); and `prune` to find files no
  model uses, with how to serve each (and with `--delete`, delete them).
  It changes only `models.local.yaml` and `MODELS_DIR`, never the repo.
- `install-models.sh`: has the engine serve `models.local.yaml`: checks
  it, installs llama-swap's config from it (with sudo, asking for your
  password), and restarts the engine (unless `--no-restart`).
- `install-nono-deb.sh`: installs nono, or updates it to the latest
  release, on Debian, Ubuntu, or another dpkg system. nono has no apt
  repository, so this downloads the release's `.deb` from GitHub, checks
  its sha256 digest, and installs it with `sudo dpkg -i`. Run by
  `vm-setup.sh`; run it yourself (outside any sandbox) to update just
  nono, then restart agent sessions.
- `initial-models.yaml`: the models a new host starts with, with their
  sampling defaults and files, in the list's format (llama-swap's
  `models:` section plus the `files`/`generated`/`notes` fields of our
  own). Its opening comment has the rules for `models.local.yaml`.
- `infer-check.sh`: run on the Mac to check that the engine really
  serves each model (a few tokens, or one image to look at), showing
  why when one fails.
- `infer-doctor.sh`: run on the Mac when a client seems stuck or slow.
  It reports obvious problems (on battery or Low Power Mode, swap or
  memory pressure, a request making no progress, a closed tunnel, a
  recent sleep unload) and what to try, plus each loaded model's
  settings and the last few requests' context, speed, and draft
  acceptance. It only reads, so it can't disturb a running job.
  `infer-doctor-flags.awk` and `infer-doctor-requests.awk` do its
  parsing.
- `infer-start.sh`: what the engine's launchd daemon runs first, as
  `_infer`: it stops any backend an earlier engine left behind (one
  would hold its model's memory and port), then starts llama-swap in
  its sandbox.
- `secrets-server.template.py`, `com.user.secretsserver.template.plist`:
  the host-side secrets server (see architecture.md) and its LaunchAgent.
  Serves any secret `host-secrets.sh` has stored under Keychain's
  `KEYCHAIN_PREFIX` (`bulkhead-` by default; see `config.sh`); that
  prefix is what marks a secret as servable at all, nothing else to
  declare. Logs one JSONL record per request (approved/denied/errored,
  never the secret itself) to `/tmp/secrets-server.log`, flushed
  immediately; `tail -f` it while diagnosing.
- `host-secrets.sh`: add/rotate/delete the named secrets `secrets-server.py`
  serves. Include `@vm-hostname` in a name to lock that secret to one
  specific VM instead of leaving it available to any of them; include a
  trailing `!` to mark it as releasable without a human approval dialog
  (the two compose: `name@vm-hostname!` is both). Every secret defaults
  to requiring approval, so this only ever happens by deliberately
  choosing that name (e.g. `host-secrets.sh set 'GH_PUBLIC_TOKEN!'`).
  `list` shows every currently servable secret, `!` and all, scanning
  Keychain directly rather than relying on a declared list. `set` accepts
  a bare Enter to leave an already-existing secret unchanged, so a script
  rotating several secrets in one run (see `rotate-github-pat.sh`) can
  skip the ones that haven't actually expired.
- `rotate-github-pat.sh`: rotates both GitHub PATs this repo stores, one
  after another: `GH_TOKEN` (backs git's HTTPS auth and `gh`, since `gh`
  reads a token straight out of the `GH_TOKEN`/`GITHUB_TOKEN` env vars, no
  `gh auth login` involved) and `GH_PUBLIC_TOKEN` (a "Public Repositories
  (read-only)" fine-grained PAT `compart-site/env.sh` uses so `gh` works for a
  sandboxed AI agent reading public data, without ever handing it real
  access; see architecture.md's Secrets Server section). Doesn't touch
  `config.sh` or the currently active secrets, so there's no window where
  switching too early could break `git push`; press Enter at either
  prompt to leave that one secret alone if it hasn't actually expired.
- `rotate-heroku-key.sh`: same idea as `rotate-github-pat.sh`, for
  `HEROKU_API_KEY`. Set `config.sh`'s `HEROKU_API_KEY_VM` to store it
  locked to one VM instead of available to any of them. Once you've
  confirmed the new key works, it also finds and revokes any older Heroku
  authorization for you (via `heroku-session`, so it never touches
  `~/.netrc`), since a fresh one gets minted every time and the old one
  would otherwise stay valid.
- `vm-setup.sh`: guest VM setup (Ubuntu today): what every VM gets
  (packages, firewall, printing, encrypted swap, nono, git settings,
  agent instructions, and the `prose-style` and `speech` parts), then
  each part `PARTS` lists that has a file in `vm-parts/` (`secrets.sh`,
  `compart.sh`, `engine.sh`, `goose.sh`, and `more-agents.sh`).
- `vm-piper-install.sh`: installs Piper, a local neural text-to-speech
  engine, for you (no sudo) in `~/.local/share/piper`: the exact Python
  packages in `piper-requirements.txt`, the voices in `config.sh`'s
  `PIPER_VOICES` (pinned by SHA-256), and `speechd-piper`. Run by
  `vm-setup.sh`, if `PARTS` lists `speech`.
- `vm-speech-setup.sh`: makes Piper speech-dispatcher's default output
  module, so `spd-say` (and anything else that uses speech-dispatcher)
  speaks with the first `PIPER_VOICES` voice; espeak-ng stays available
  (`spd-say -o espeak-ng`). It silently checks that spoken text can't
  run commands; `--say` also speaks a test sentence. Run by
  `vm-setup.sh`.
- `speechd-piper`: what speech-dispatcher's Piper module runs to speak:
  text on stdin, and speech-dispatcher's voice, rate, and volume as
  arguments, converted to Piper's settings.
- `piper-requirements.txt`: the exact Python packages for Piper.
- `vm-git-helper`: the VM-side git credential helper. Plain file, not a
  template: git invokes it as `vm-git-helper NAME get|store|erase`, with
  `NAME` baked into a `credential.<url>.helper` config line per host by
  `vm-setup.sh` (from `config.sh`'s `GIT_SECRETS`), so it never has to
  parse git's own stdin protocol or carry a host->name lookup table
  itself; `store`/`erase` are no-ops, `get` shells out to
  `secrets-client --get` below.
- `secrets-client.template.py`: generic VM-side CLI for fetching any named
  secret from `secrets-server.py`, installed without a `.py` extension
  (`secrets-client`, not `secrets-client.py` - callers shouldn't need to
  know this happens to be Python). `secrets-client [--as ENV_NAME]
  [--context TEXT] NAME [COMMAND...]` fetches `NAME` once (one approval
  dialog) and runs `COMMAND` (default: an interactive `$SHELL`) as a
  *child* process with the secret set under `NAME` (or `ENV_NAME`, with
  `--as`) only there, so a burst of commands needs one click instead of
  one per command, and the secret is gone again once you exit; the
  default `--context` shown in the dialog is `COMMAND` itself (or
  `$SHELL`). `secrets-client --get NAME` prints the secret to stdout
  instead, without running anything; `vm-git-helper` and `compart-site/env.sh`
  build on that.
- `heroku-session`, `gh-session`: two-line wrapper scripts
  (`exec secrets-client HEROKU_API_KEY/GH_TOKEN "$@"`) - thin, memorable
  names for `secrets-client`'s two current recurring callers. Add another
  one the same way for a new recurring secret; a once-off use can just
  call `secrets-client NAME ...` directly.
- `compart/`: a clone of Compart (its own project, at `COMPART_URL` in
  `config.sh`; bulkhead's git ignores it, and `vm-setup.sh` clones it
  if it's missing), which runs each AI harness (or any command) in
  its workspace's compartment, under nono, bwrap, and pasta, with each
  workspace's dossier, and the git checks and snapshots around each
  session. It's meant for anyone, so it mustn't depend on the rest of
  bulkhead (`compart/ci.sh` checks); bulkhead adds to it through its
  site files (`compart-site/`, below). See `compart/README.md` for
  what it is and how to install it; `compart/compartments.md`, which
  says what a compartment does, how it's built, what's in the
  repository, and what install changes; and `compart/design.md`, which
  records its design decisions and why. Its
  `research/sandbox-survey.md` surveys other agent sandboxes and our
  research on running AI (including the local engine) securely, with
  lessons we aren't using yet. `vm-setup.sh` runs its
  `install.sh`. To have its `tests/compartment-test.sh` check our
  goose-gui's profile too, run it with
  `COMPART_TEST_EXTRA_PROFILES=bulkhead-goose-gui`.
- `compart-site/`: bulkhead's site files for Compart, which
  `vm-setup.sh` installs in `/usr/local/etc/compart` (see
  `compart/harnesses/README.md`):
  - `harnesses/pi`, `harnesses/goose`, and `harnesses/goose-gui`
    replace Compart's own pi and goose (and add goose's desktop app)
    with ones that use the Mac's local AI engine, sharing
    `engine.sh` (below).
  - `env.sh` gives `gh` a token that can only read public data
    (`GH_PUBLIC_TOKEN`, fetched from `secrets-server.py`, stored as
    `GH_PUBLIC_TOKEN!`; see `host-secrets.sh`'s trailing-`!`
    no-confirmation naming convention), since `gh` refuses to run at
    all without some token, even for public data. It also removes
    `BULKHEAD_AUTH_SESSION` and `HEROKU_API_KEY`, which Compart doesn't
    know about.
  - `engine.sh`: what the engine's harnesses share: reaching the engine
    through this VM's tunnel (`infer-models`), with its API key in the
    harness's environment, and goose's `llama_swap` setup.
  - `decoys/`: decoy secrets that fit a bulkhead VM (a saved
    `BULKHEAD_AUTH_SESSION` and a `gh` token), added to Compart's own
    generic ones; see "Decoys" in `compart/compartments.md`.
  - `git-commit-msg` (in this directory, not `compart-site/`) becomes
    its `git-hooks/commit-msg`.
- `infer-models.template.sh`: installed as `infer-models`, which asks
  the Mac's engine (through the tunnel) what models it serves now, and
  prints them in a form any client can use: each model's name, context
  window, maximum reply, and whether it takes images, plus the default.
  It treats the answer as untrusted, and checks it with
  `infer-models.jq` (installed in `/usr/local/libexec/bulkhead`). Each
  client's wrapper runs it at start, so changing the models on the Mac
  needs nothing done on a VM.
- `extract-chat-template.py`: writes the chat template embedded in a
  GGUF to a `.jinja` file beside it, for a model's `--chat-template`
  (listed in that model's `generated:` field).
- `compart pi` (`compart-site/harnesses/pi`) runs pi against the Mac's
  models, adding only the engine's port to the shared network allowlist
  (from `infer-models --url`). Each time, it turns `infer-models`'
  answer into pi's `models.json` with `pi-models.jq`, and starts pi
  with the default model. `compart pi --list-models` lists the models
  it would serve (the generalists, by their ID in `models.local.yaml`),
  and `compart pi --model FOO` runs pi against the model named FOO for
  that session, instead of the default. If the local engine hasn't
  loaded that model yet (per llama-swap's `/running`), `compart pi` and
  `compart goose` say so before starting, since the first reply then
  waits while the Mac loads it.
- `compart goose` (`compart-site/harnesses/goose`) runs goose (see
  `goose.md`) the same way, through goose's own `llama_swap` provider
  (llama-swap's OpenAI-compatible API), so goose names the engine as
  what it is, not as OpenAI. It sets goose up through its environment,
  gives each compartment's own `~/.config/goose` a `config.yaml` naming
  the provider (so goose asks only its remaining first-run questions,
  e.g., about telemetry), and uses the engine's default model unless
  you set `GOOSE_MODEL`, e.g., `compart goose run --text 'Say hello'`
  or plain `compart goose`. `vm-setup.sh` installs goose from its
  GitHub release, checked against GitHub's SHA-256 and goose's build
  attestation, after the same cooling period as the engine's releases
  (`GOOSE_MIN` and `GOOSE_PIN` in `config.sh`).
- `compart goose-gui` (`compart-site/harnesses/goose-gui`) runs
  goose's desktop app instead, set up the same way, in the
  compartment's own display, under `bulkhead-goose-gui`
  (`nono-goose-gui-profile.json`: `nolabs-ai/goose`, plus the app's
  own state in `~/.config/Goose`, which Compart makes each
  compartment's own). Its own copy of goose shares the compartment's
  `~/.config/goose` with `compart goose`, so both see the same settings
  and sessions there. `vm-setup.sh` installs it in
  `/usr/local/lib/goose-gui`, from the same release as the CLI and
  checked the same way, if `config.sh`'s `PARTS` lists
  `goose-gui`. It runs with `--no-sandbox`, since Chromium's own sandbox
  can't start in a compartment (see `compart/history/gui-plan.md`). You choose the
  provider and model in the app; a new compartment starts with
  `llama_swap` and the engine's default model. Since goose 1.60.1 lists
  a provider's models only after you check its connection in its
  settings, it writes goose's `llama_swap` provider, with the models
  llama-swap serves, into `~/.config/goose/custom_providers` (by
  `goose-llama-swap.jq`) at each launch. Set `GOOSE_MODEL` to fix a
  model instead.
- `pi-prose-style.js`: a pi extension that checks the text pi writes
  with `check-prose-style`, as Claude Code's hook does, and blocks a
  write or edit that breaks the rules. `vm-setup.sh` installs it in
  `/usr/local/libexec/bulkhead` and lists it in pi's settings.
- `pi-next-steps.js`: a pi extension that, once pi has finished its
  work, sends the text of `NEXT-STEPS.md` (in pi's working directory)
  as your next message and moves the file into `.next-steps/`, which
  keeps every version sent (e.g., to recover after a crash). So
  you can queue instructions by editing a file instead of interrupting
  pi. It has guards against looping; see its comment. Installed like
  `pi-prose-style.js`.
- `my-gen-image`: makes an image from a prompt, or edits images, with
  the Mac's image models (e.g., flux), from any client with a shell.
- `agents/`: `vm-setup.sh` copies it into `~/.agents`, where Agent
  Skills clients (e.g., pi) find skills, e.g.,
  `agents/skills/my-gen-image/SKILL.md`, which tells the model how to
  use `my-gen-image`.
- `claude-unsandboxed`: the last-resort failsafe, for when nono itself
  won't run: Claude Code with no sandbox, and its own real login in
  `~/.local/state/bulkhead/claude-unsandboxed`, which no nono profile
  grants (`ci.sh` checks), so no sandbox can read it.
- `README.md`: what bulkhead is and why: its two layers, threat model,
  goals, and non-goals.
- `INSTALL.md`: how to set up the Mac and its VMs, and keep them up to
  date.
- `FILES.md`: this file.
- `SECURITY.md`: how to report a vulnerability, privately.
- `TODO.md`: work we mean to do, not yet planned in detail.
- `goose.md`: what goose's own security checks do, why ours are
  stronger, and how goose fits in a compartment.
- `archive/`: plans that are done or set aside, and history, kept for
  their reasoning and lessons. Rarely needed:
  - `local-ai-history.md`: the local engine's state, implementation,
    measurements, and remaining work, as of October 2026
    (`local-ai-plan.md` has the design).
  - `model-candidates.md`: local models considered, mainly for code
    and math, with their trade-offs and sources.
  - `multi-agent-plan.md`: options (never implemented) for serving a
    main agent and several sub-agents from one local model.
  - `openshell.md`: what OpenShell (a CNCF agent sandbox) can and can't
    do, compared with nono for bulkhead.
  - `vm-memory-reclaim.md`: why VMs can't give a Mac RAM back.

  Compart's design notes are in `compart/history/`.
- `nftables.template.conf`: VM egress firewall ruleset.
- `vm-bash-aliases-block.sh`: the managed block installed into each VM's
  `~/.bash_aliases`: editor and `BULKHEAD_AUTH_SESSION` (none inside a
  compartment or nono sandbox, where `compart sh` may read it). Not a
  template (nothing left to substitute since the Claude Code wrapper moved
  out to its own file above). Bash-only for now: a shell like zsh doesn't source
  `~/.bash_aliases` by default; supporting another shell would mean a
  separate file in that shell's own syntax, not just installing this one
  elsewhere.
- `vm-profile-block.sh`: installed into `~/.profile`, so it reads
  Compart's git safety settings (see `compart/compartments.md`, "Git
  runs commands from local files") for logins outside the desktop
  session (e.g., ssh).
- `git-commit-msg`: a commit-msg hook that checks commit messages with
  `check-prose-style`, in every repository (as Compart's site hook), if
  `config.sh`'s `PARTS` lists `prose-style`.
- `default-AGENTS.md`: the default global instructions every harness
  shares (`config.sh`'s `AGENTS_MD` names the file to use), which only
  describe the environment. They're installed to each VM's `~/.agents/AGENTS.md` (agents run in the VMs,
  not on the host, so `host-setup.sh` doesn't install it). If you've
  edited the installed copy directly and it's newer than this file,
  `vm-setup.sh` warns instead of overwriting it; see the printed command
  to pull your edit back in here. Harnesses that don't read it directly
  get a pointer: `claude-CLAUDE.md` for Claude Code, and a symlink from
  `~/.pi/agent/AGENTS.md` for pi.
- `claude-CLAUDE.md`: installed as `~/.claude/CLAUDE.md`; it only
  imports `~/.agents/AGENTS.md` (Claude Code's `@` import), so there's
  one copy of the instructions.
- `check-prose-style.sh`: a Claude Code `PreToolUse` hook that blocks
  `Write`/`Edit`/`NotebookEdit` calls introducing common AI-writing tells
  (em dashes, banned filler phrases, canned stock phrases). Installed to
  each VM's `~/.claude/hooks/check-prose-style.sh` (if `PARTS` lists
  `prose-style`) the same
  `install_unless_locally_newer` way as `default-AGENTS.md` above, and
  wired into `~/.claude/settings.json`'s `hooks.PreToolUse` by
  `vm-setup.sh` (merged in via `jq`, so any other hand-edited settings
  survive; re-running never appends a duplicate entry).
- `ci.sh`: every check this repo has (shellcheck, syntax checks, the
  logic tests in `tests/`, the Python unit tests, and
  `compart/ci.sh`), in one script;
  the GitHub CI run (on Ubuntu) and a local run always do the same
  thing. You can run it on any Linux machine with shellcheck, jq, node,
  and Python with PyYAML to verify a change. Every test script ends the
  same way (`compart/tests/report.sh`): a full pass says `PASSED:`, and a
  failure, or a stop partway through, ends with a `FAILED:` banner.
  Their scratch files go in this workspace's dossier (`scratch/`), out
  of agents' reach, removed after a pass and kept after a failure.
A `*.template.*` file gets rendered (placeholders substituted) before
install; anything else is copied or run as-is.
