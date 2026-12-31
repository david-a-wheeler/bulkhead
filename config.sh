# shellcheck shell=sh disable=SC2034 # This file only sets variables, for the scripts that source it.
# config.sh: the setup scripts' settings, with defaults for anyone.
# Sourced only (no shebang needed): must stay POSIX sh, since it's sourced
# by both host-setup.sh/host-secrets.sh (macOS) and vm-setup.sh (Ubuntu's
# dash).
#
# Sourced (not executed) by host-setup.sh, vm-setup.sh, host-secrets.sh,
# and others. Don't edit this tracked file for your own setup (so a `git
# pull` of upstream changes stays clean): copy config.local.sh.example to
# config.local.sh and set overrides there instead; it's sourced last,
# after every default below, and is gitignored. Settings you want on
# every machine can go in a tracked people/NAME/config.sh, which your
# config.local.sh sources (see people/README.md).

# Git identity (used by common.sh's configure_git_niceties); empty
# leaves git's own setting alone.
GIT_USER_NAME=""
GIT_USER_EMAIL=""

# Linux username inside every VM. Scripts assume it's the same on each
# VM so one config.sh works for all of them. By default, your user name
# on the machine running the script.
VM_USER="$(id -un)"

# The parts of bulkhead that host-setup.sh and vm-setup.sh set up, besides
# what every machine gets. Each sets up its piece on the Mac
# (host-parts/NAME.sh), on each VM (vm-parts/NAME.sh), or both:
#   secrets      the Mac's secrets server, and its clients on each VM.
#   compart      Compart, which runs each agent in its compartment.
#   engine       the Mac's local AI engine, and pi and infer-logs on VMs.
#   goose        goose (needs secrets, to check its releases).
#   goose-gui    goose's desktop app, too (about 490 MB, since it bundles
#                Electron); leaving it out removes it.
#   more-agents  Gemini CLI and Antigravity, each if you say so (asked once).
#   prose-style  check what agents write (Claude Code's hook, a pi
#                extension, and every repository's commit-msg hook) with
#                check-prose-style, which flags AI-writing tells.
#   speech       Piper (local text-to-speech) as speech-dispatcher's voice.
# Leaving out a part skips it; except for goose-gui, it doesn't undo
# what an earlier run did.
PARTS="secrets compart engine goose more-agents"

# The global instructions every harness on a VM gets, as
# ~/.agents/AGENTS.md. The default only describes the environment; put
# your own (e.g., people/NAME/AGENTS.md) here to add your preferences.
AGENTS_MD="$SCRIPT_DIR/default-AGENTS.md"

# The Python manage-models.py runs under. host-setup.sh builds this venv
# once, because stock macOS python3 has no PyYAML; it's gitignored.
MODELS_PY="$SCRIPT_DIR/.venv/bin/python3"

# Unprivileged macOS account that runs local inference engines, kept unable
# to read the primary user's home directory. See architecture.md.
# host-setup.sh creates it as a hidden role account with a group of the
# same name.
MACOS_INFER_USER="_infer"

# Local AI models, readable by MACOS_INFER_USER, writable only by you, and
# downloaded once. Which models the engine serves, their files, and
# their settings (e.g., sampling defaults) are in models.local.yaml, which
# starts as a copy of initial-models.yaml; ./manage-models.sh on the Mac
# changes it, and downloads the files.
MODELS_DIR="/Users/Shared/models"

# The local AI engine's releases. host-setup.sh installs the newest
# release of llama.cpp (a stable vX.Y.Z release, then the build it names)
# and of llama-swap that's at least INFER_COOLING_DAYS old, so we get
# improvements and security fixes, but others have had time to notice a
# bad or malicious release first. It never picks one older than the
# floor (*_MIN), e.g., the release we last tested (for llama.cpp, a
# stable release like "v0.7.0", not a build); once a newer release
# is old enough, the floor stops mattering, so there's no need to update
# it. A pin (*_PIN; for llama.cpp, a release like "v0.7.0" or a build
# like "b11721") overrides both, e.g., to hold back from a release that
# breaks something; host-setup.sh warns while one is set, so clear it
# when you can.
#
# vm-setup.sh installs pi the same way, with PI_MIN and PI_PIN (versions
# like "1.3.0"), using npm's --before, which also limits pi's
# dependencies to versions published by then. It installs goose the
# same way too, with GOOSE_MIN and GOOSE_PIN (release tags like
# "v1.59.2"); see goose.md.
INFER_COOLING_DAYS="4"
LLAMA_CPP_MIN="v0.7.0"
LLAMA_CPP_PIN=""
LLAMA_SWAP_MIN="v265"
LLAMA_SWAP_PIN=""
# stable-diffusion.cpp (for image models) releases each build, with tags
# like "master-964-1d0a58a", not versions, so it has a pin but no floor;
# it waits INFER_COOLING_DAYS like the others.
SD_CPP_PIN=""
PI_MIN="1.3.0"
PI_PIN=""
GOOSE_MIN="v1.59.2"
GOOSE_PIN=""
# Gemini CLI (npm versions like "0.74.1") and the Antigravity CLI, agy
# (release tags like "1.6.1"), if you install them (vm-setup.sh asks).
# The Antigravity GUIs have neither: they just wait INFER_COOLING_DAYS.
GEMINI_MIN=""
GEMINI_PIN=""
AGY_MIN=""
AGY_PIN=""
# compart, which runs each agent in its workspace's compartment, is its
# own project. bulkhead uses a clone of it in compart/ (which bulkhead's
# git ignores); vm-setup.sh clones it from here if it's missing, but
# never updates it: pull in compart/ yourself, after you've reviewed
# what's new, since vm-setup.sh installs it with sudo.
COMPART_URL="https://github.com/david-a-wheeler/compart.git"

# Port the local AI engine (llama-swap) listens on, on the Mac's
# 127.0.0.1. A VM's SSH reverse tunnel forwards the same port on the VM's
# own 127.0.0.1 to it.
INFER_PORT="8089"

# The prompt cache's size in MiB (llama-server's --cache-ram; llama.cpp's
# own default is 8192), or 0 to turn it off. It keeps copies of earlier
# prompts' KV state, so several agents taking turns reuse them instead of
# reprocessing each context from scratch; the wired KV cache alone only
# helps one conversation extend itself. It's ordinary swappable memory,
# so it can reach the encrypted swap (cleared at boot), and a client with
# the API key can time whether a prefix was sent recently (see
# local-ai-plan.md, "Keeping data off the SSD"). A change restarts the
# engine, discarding both caches.
INFER_CACHE_RAM="8192"

# The VM that holds sensitive data (its UTM name, as in ~/.ssh/config):
# infer-access.sh's "secure" mode gives only it access to the local AI
# engine, and "shared" mode gives every other running VM access, but
# never it. Empty until the secure VM exists; "secure" refuses to run
# until it's set.
INFER_SECURE_VM=""

# The local AI engine's launchd daemon, and the file holding its API key
# (on the Mac, and on each VM that may use it).
INFER_LABEL="local.infer"
INFER_KEY_FILE="$HOME/.config/bulkhead/infer-api-key"

# host-setup.sh copies that key to each running VM that has a
# ~/.config/bulkhead directory (vm-setup.sh creates it), except the VMs
# (UTM names, space-separated) listed here. A VM without the key can't
# use the engine even with a tunnel; infer-access.sh decides which VMs
# get a tunnel. To cut a VM off for good, list it here and rotate the
# key (see INSTALL.md).
INFER_NO_KEY_VMS=""

# The sleep watcher's launchd agent (see infer-watch.c), and when it
# switches to Low Power Mode: below INFER_LOW_POWER_BELOW percent of
# battery, until it's back to INFER_LOW_POWER_UNTIL percent or more
# while plugged in.
INFER_WATCH_LABEL="local.infer-watch"
INFER_LOW_POWER_BELOW="30"
INFER_LOW_POWER_UNTIL="40"

# Port the host secrets server (secrets-server.py) listens on, and that
# secrets-client (and any other VM-side caller) talks to.
SECRETS_SERVER_PORT="9876"

# Prefix every host-secrets.sh-managed Keychain entry is stored under. This
# is what marks a secret as servable at all: secrets-server.py only ever
# looks up prefixed names, so "not found" already means "not servable";
# there's no separate list of allowed secret names to maintain here. Locking
# a secret to one VM is a further naming convention on top of this: see
# host-secrets.sh and architecture.md's Secrets Server section.
KEYCHAIN_PREFIX="bulkhead-"

# git host -> logical secret name, space-separated "host:name" pairs.
# vm-setup.sh turns each pair into its own "git config --global
# credential.https://<host>.helper 'vm-git-helper <name>'" line: git
# itself picks which one applies to a given remote (by URL), so
# vm-git-helper never has to parse "host=" out of git's own stdin
# protocol or carry a host->name lookup table of its own; the name is
# just an argument baked into the config line. Add an entry here (and
# run host-secrets.sh set <name> on the host, then vm-setup.sh on the
# VM) to bring another git host under the proxy; no script changes needed.
#
# Every secret name here (and every name secrets-client takes) is
# spelled like the environment variable it stands in for, e.g. "GH_TOKEN"
# rather than "github-pat": that's the same personal access token gh(1)
# reads from its own GH_TOKEN/GITHUB_TOKEN environment variables (see
# "gh help environment"), so one Keychain entry backs both git's HTTPS
# auth (below) and gh's, with no separate token or config for gh to
# manage. gh's own "gh auth login" is deliberately never used: even with
# a system keyring available it leaves a long-lived credential resident
# in the VM (readable by any process in that login session, not just
# gh), which is exactly what this whole design keeps out of VMs.
# "gh-session" (a two-line wrapper over "secrets-client GH_TOKEN") gets
# the same token into a single child process's environment instead, the
# same ephemeral, human-approved pattern as everything else here.
#
# GH_PUBLIC_TOKEN (used by compart-site/env.sh, not listed here since it's not a
# git host secret) is stored under the name "GH_PUBLIC_TOKEN!", not
# "GH_PUBLIC_TOKEN": a trailing "!" is what marks a Keychain entry as
# releasable without a human approval dialog (see secrets-server.template.py's
# _resolve() and host-secrets.sh); every secret defaults to requiring
# approval, so this only ever happens via a deliberate choice of name at
# "host-secrets.sh set" time, and "host-secrets.sh list" shows it directly.
GIT_SECRETS="github.com:GH_TOKEN"

# VM to lock the Heroku API key to (rotate-heroku-key.sh reads this): set
# to a VM hostname (e.g., "myvm") to restrict heroku-session on other VMs
# to a denial, or leave empty for a key any VM can use. See
# architecture.md's Secrets Server section for how VM-locking works.
HEROKU_API_KEY_VM=""

# Path to UTM's utmctl CLI, not on PATH by default since it ships inside
# the app bundle. host-setup.sh uses it to look up each running VM's name
# and current IP live (`utmctl list`, `utmctl ip-address <name>`) and
# builds ~/.ssh/config Host blocks from that, so "ssh lftux"/"scp x lftux:"
# work directly; we don't use mDNS's .local names, since the VM's firewall
# blocks outbound mDNS (UDP 5353), and bridging isn't an option on WiFi.
# Nothing here needs updating as VMs are added, removed, or
# change IP: every host-setup.sh run re-queries utmctl fresh. Requires
# qemu-guest-agent running in the VM (vm-setup.sh installs it).
UTMCTL="/Applications/UTM.app/Contents/MacOS/utmctl"

# Your user name on the Mac, for printing from a VM. The Mac shows its
# shared printers only to a user name that's an account on the Mac, so
# set this (in config.local.sh) if your Mac account's name differs from
# your name on the VM; leave it empty if they're the same.
MACOS_PRINT_USER=""

# TCP ports the VM is allowed to reach outbound to ANY destination
# (besides loopback and DNS). 22=SSH, 80/443=HTTP/HTTPS. Don't add
# SECRETS_SERVER_PORT here: it gets its own rule in nftables.template.conf,
# scoped to just the host's gateway address, since that port only ever has
# one legitimate destination and shouldn't be reachable anywhere else.
NFTABLES_ALLOWED_TCP_PORTS="22 80 443"

# nono agent packs vm-setup.sh installs (see `nono search <name>` for
# others). One of these, nolabs-ai/claude, is what compart claude runs under.
# Filesystem access every pack should have beyond what its own profile
# grants (toolchain dirs, etc.) isn't configured here: edit
# compart/profiles/compart.json instead, the profile compart adds to
# every launch.
NONO_AGENT_PROFILES="nolabs-ai/claude nolabs-ai/goose nolabs-ai/pi"

# Piper voices (local neural text-to-speech) that vm-piper-install.sh
# installs on each VM, one per line: NAME TYPE ONNX_SHA256 JSON_SHA256.
# NAME is a voice from https://huggingface.co/rhasspy/piper-voices (its
# MODEL_CARD gives its license), TYPE the speech-dispatcher voice type
# it answers to (MALE1-3, FEMALE1-3, CHILD_MALE, CHILD_FEMALE), and the
# SHA-256s pin its NAME.onnx and NAME.onnx.json. The first is the
# default voice for spd-say and everything else that uses
# speech-dispatcher (vm-speech-setup.sh). To add one, give "-" for both
# SHA-256s: vm-piper-install.sh then prints what it downloaded, for you
# to check (Hugging Face shows the .onnx's SHA-256) and paste in, and
# doesn't use it until you do. ljspeech's recordings are public domain.
PIPER_VOICES="
en_US-ljspeech-high FEMALE1 5d4f08ba6a2a48c44592eed3ce56bf85e9de3dd4e20df90541ae68a8310c029a 7e1f4634af596d83cca997fb7a931ba80b70f8a316a2655ee69c55365e0ace14
"


# Your settings: anything config.local.sh (gitignored) sets wins, since
# this loads last. It's usually a link to your tracked settings,
# people/NAME/config.sh. $SCRIPT_DIR is already set by whichever script
# sourced this one. Without config.local.sh, we stop, rather than
# quietly set up a machine with defaults that aren't yours (e.g.,
# removing a part you use); BULKHEAD_DEFAULTS=1 uses the defaults
# instead (ci.sh does).
if [ -f "$SCRIPT_DIR/config.local.sh" ]; then
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/config.local.sh"
elif [ -z "${BULKHEAD_DEFAULTS:-}" ]; then
  echo "ERROR: there's no $SCRIPT_DIR/config.local.sh, so I don't know whose settings to use. In $SCRIPT_DIR, create it with one of:" >&2
  echo "  ln -s people/NAME/config.sh config.local.sh  # your settings in people/NAME (see people/README.md)" >&2
  echo "  cp config.local.sh.example config.local.sh   # config.sh's defaults, plus any changes you make" >&2
  exit 1
fi
