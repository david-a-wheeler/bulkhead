#!/bin/sh
# vm-setup.sh: idempotent setup for an Ubuntu VM (lftux, mytux, ...).
#
# Run this after every "git pull" of this repo to converge the VM to the
# repo's current config. Safe to re-run any time; it only ever brings state
# in line with config.sh, never accumulates changes.
#
# Needs sudo (apt, systemctl, writing /etc/nftables.conf, /etc/cups/cupsd.conf,
# /etc/cups/client.conf, /usr/local/bin). Does not touch secrets; see
# host-secrets.sh, run on the macOS host, for that.
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/config.sh"
. "$SCRIPT_DIR/common.sh"

linux_only "vm-setup.sh"

# apt_get ARGS...: sudo apt-get, but if another apt or dpkg holds its
# lock (e.g., unattended-upgrades, often just after boot), wait up to
# 15 minutes for it instead of failing. apt says it's waiting, and why.
apt_get() {
  sudo apt-get -o DPkg::Lock::Timeout=900 "$@"
}

# Our own temp directory (unless you set TMPDIR), not the shared /tmp,
# exported so mktemp uses it too.
: "${TMPDIR:=$SCRIPT_DIR/.tmp}"
export TMPDIR
mkdir -p "$TMPDIR"

# install_rendered TEMPLATE DEST MODE VAR...: renders the repo's TEMPLATE
# with VAR... (see render_template), and installs it root-owned as DEST
# with MODE.
install_rendered() {
  ir_template="$1" ir_dest="$2" ir_mode="$3"
  shift 3
  render_template "$SCRIPT_DIR/$ir_template" "$TMPDIR/rendered" "$@"
  sudo install -m "$ir_mode" "$TMPDIR/rendered" "$ir_dest"
  rm -f "$TMPDIR/rendered"
}

# jq_update FILE FILTER [JQ-OPTION...]: apply jq's FILTER to the JSON
# in FILE ("{}" if it's missing or empty), rewriting FILE in place (so a
# sandbox's grant of it, which follows the file, still sees it) only if
# that changes it. So your own settings there stay.
jq_update() {
  ju_file="$1"
  ju_filter="$2"
  shift 2
  [ -s "$ju_file" ] || printf '%s' '{}' > "$ju_file"
  jq "$ju_filter" "$ju_file" "$@" > "$TMPDIR/jq-update.json"
  cmp -s "$TMPDIR/jq-update.json" "$ju_file" || cat "$TMPDIR/jq-update.json" > "$ju_file"
  rm -f "$TMPDIR/jq-update.json"
}

echo "== Installing base packages =="
# Tools every VM needs, whatever the project (add a project's own in
# its setup, not here). Those whose reason isn't obvious:
# qemu-guest-agent (so the Mac can learn this VM's address), python3
# and jq (secrets-client, and rotate-heroku-key.sh), ripgrep (pi's
# search), wl-clipboard (e.g., Claude Code's image pasting),
# speech-dispatcher, alsa-utils, and python3-venv (speech, with Piper),
# bubblewrap and passt (compart), gawk (ci.sh's awk lint), weston,
# wayland-utils, xwayland, xclip, and python3-xlib (compart's display),
# and pandoc and poppler-utils (pages and PDFs as text, for agents).
apt_get update
apt_get install -y openssh-server nftables curl cups \
  qemu-guest-agent git shellcheck make build-essential vim python3 jq \
  ripgrep wl-clipboard speech-dispatcher alsa-utils python3-venv bubblewrap passt \
  gawk weston wayland-utils xwayland xclip python3-xlib pandoc poppler-utils

echo "== Enabling services =="
sudo systemctl enable --now ssh nftables cups qemu-guest-agent

echo "== Adding the GitHub CLI (gh) apt repo and installing gh =="
# GitHub's own apt repository and keyring, per
# https://github.com/cli/cli/blob/trunk/docs/install_linux.md, written
# every run, so a damaged file or new key gets fixed. Nothing here runs
# "gh auth login", which would keep a token on this VM; gh-session gives
# gh a token for one command.
sudo mkdir -p -m 755 /etc/apt/keyrings
curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
  -o "$TMPDIR/githubcli-archive-keyring.gpg"
sudo install -m 644 "$TMPDIR/githubcli-archive-keyring.gpg" \
  /etc/apt/keyrings/githubcli-archive-keyring.gpg
rm -f "$TMPDIR/githubcli-archive-keyring.gpg"
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
  | sudo tee /etc/apt/sources.list.d/github-cli.list > /dev/null
apt_get update
apt_get install -y gh

echo "== Claude Code (native installer) =="
# If it isn't installed, ask once ever (see ask_once). We note the
# answer, since a fresh install's ~/.local/bin isn't on PATH until
# a new shell reads the .bash_aliases block below.
if command -v claude >/dev/null 2>&1; then
  echo "Claude Code is already installed."
  want_claude=true
elif ask_once install-claude-code "Install Claude Code on this VM?"; then
  curl -fsSL https://claude.ai/install.sh | bash
  want_claude=true
else
  echo "Skipping Claude Code install (recorded preference)."
  want_claude=false
fi

echo "== Rendering and applying nftables egress ruleset =="
# The secrets server's port gets its own rule, for the Mac's address
# only, not the general allowed ports, which any host may use.
nft_ports="$(printf '%s' "$NFTABLES_ALLOWED_TCP_PORTS" | sed 's/^ *//; s/ *$//; s/ /, /g')"
NFTABLES_ALLOWED_TCP_PORTS_NFT="$nft_ports"
HOST_GATEWAY_IP="$(ip route | awk '/^default/ { print $3; exit }')"
[ -n "$HOST_GATEWAY_IP" ] ||
  die "couldn't determine the default gateway; can't scope the secrets-server firewall rule safely."
install_rendered nftables.template.conf /etc/nftables.conf 755 \
  NFTABLES_ALLOWED_TCP_PORTS_NFT HOST_GATEWAY_IP SECRETS_SERVER_PORT
sudo nft -f /etc/nftables.conf

echo "== Hardening CUPS (unix socket only, no TCP listener) =="
# Only comments an uncommented "Listen localhost:631" line, so this is
# already safe to re-run: once commented, the pattern no longer matches.
sudo sed -i '/^[[:space:]]*Listen localhost:631/s/^/#/' /etc/cups/cupsd.conf
sudo systemctl restart cups

echo "== Pointing this VM's print clients at the Mac's CUPS =="
# Print dialogs and lp talk straight to the Mac's CUPS (over TCP 631,
# which the firewall allows to the Mac), so every printer the Mac shares
# shows up, with nothing to discover or add here. The Mac shows its
# printers only to a user name that's an account on the Mac, so set
# MACOS_PRINT_USER if yours differs from your name here. Agents can't
# print: nono blocks their direct connections.
{
  echo "# Written by bulkhead's vm-setup.sh; edit config.sh, not this file."
  echo "ServerName $HOST_GATEWAY_IP"
  [ -z "$MACOS_PRINT_USER" ] || echo "User $MACOS_PRINT_USER"
} > "$TMPDIR/client.conf"
if cmp -s "$TMPDIR/client.conf" /etc/cups/client.conf; then
  echo "CUPS clients: already print via $HOST_GATEWAY_IP; nothing to do."
else
  sudo install -m 644 "$TMPDIR/client.conf" /etc/cups/client.conf
  echo "CUPS clients: now print via $HOST_GATEWAY_IP."
fi
rm -f "$TMPDIR/client.conf"
# Turn off avahi (mDNS) and cups-browsed, which cups and the desktop
# pull in. Our firewall blocks outbound mDNS, so avahi only hears the
# Mac's announcements and can't resolve them; print dialogs then show
# the Mac's printers a second time, stuck on "Getting printer
# information". cups-browsed adds queues to this VM's own CUPS, which
# print clients no longer use.
for unit in avahi-daemon.socket avahi-daemon.service cups-browsed.service; do
  case "$(systemctl is-enabled "$unit" 2>/dev/null)" in
    masked) echo "$unit: already off; nothing to do." ;;
    "" | not-found) echo "$unit: not installed; nothing to do." ;;
    *)
      sudo systemctl mask --now "$unit"
      echo "$unit: turned off (masked)."
      ;;
  esac
done

echo "== Installing/updating nono =="
# A separate script, so you can also update nono without the rest of
# this. If it fails, keep going with whatever nono is installed.
"$SCRIPT_DIR/install-nono-deb.sh" ||
  echo "WARNING: couldn't install or update nono (see above)." >&2

echo "== Installing bulkhead's nono profile (nono-goose-gui-profile.json) =="
# For compart goose-gui (compart installs its own profiles). Not
# over a copy you've changed since.
mkdir -p "$HOME/.config/nono/profiles"
install_unless_locally_newer "$SCRIPT_DIR/nono-goose-gui-profile.json" \
  "$HOME/.config/nono/profiles/bulkhead-goose-gui.json"
# TRANSITION(2026-12-18): goose-desktop is now goose-gui; remove the
# profile under its old name.
if [ -f "$HOME/.config/nono/profiles/bulkhead-goose-desktop.json" ]; then
  rm "$HOME/.config/nono/profiles/bulkhead-goose-desktop.json"
  echo "Removed the nono profile bulkhead-goose-desktop (now bulkhead-goose-gui)."
fi

echo "== Installing nono agent profiles (config.sh's NONO_AGENT_PROFILES) =="
# Install each missing pack. Updating one stays your choice, so for an
# installed pack with a newer version, we only say so.
outdated_notices=""
outdated_json="$(nono outdated --json 2>/dev/null)" || outdated_json='[]'
for pack in $NONO_AGENT_PROFILES; do
  if nono list --installed --json 2>/dev/null \
      | jq -e --arg p "$pack" '.packages[$p]' >/dev/null 2>&1; then
    versions="$(printf '%s' "$outdated_json" \
      | jq -r --arg p "$pack" '.[] | select(.key == $p) | "\(.installed) \(.latest)"')"
    if [ -n "$versions" ]; then
      installed="${versions%% *}"
      latest="${versions##* }"
      if [ "$installed" != "$latest" ]; then
        # Not "nono profile diff": confirmed it can silently miss a real
        # change (a new filesystem grant), so it's not safe to suggest as
        # a review step. Just the update command itself, one per line, so
        # a run with several outdated packs can be copy-pasted as a block.
        outdated_notices="${outdated_notices}  nono pull $pack --force  # Update $installed->$latest
"
      fi
    fi
  else
    nono pull "$pack"
  fi
done
if [ -n "$outdated_notices" ]; then
  printf '\nNOTE: newer nono agent profiles are available; update any of these when ready:\n%s\n' "$outdated_notices"
fi

echo "== Speech: Piper as speech-dispatcher's default voice =="
# A local neural voice for spd-say and everything else that uses
# speech-dispatcher, including agents under nono (compart/profiles/compart.json
# grants its socket). Both run as you, without sudo; see each script.
"$SCRIPT_DIR/vm-piper-install.sh"
"$SCRIPT_DIR/vm-speech-setup.sh"

echo "== Installing bulkhead's commands =="
# secrets-client asks the Mac's secrets server for a secret (see
# secrets-client.template.py); vm-git-helper, heroku-session, and
# gh-session use it. claude-unsandboxed is the last resort when nono
# won't run.
install_rendered secrets-client.template.py /usr/local/bin/secrets-client 755 SECRETS_SERVER_PORT
sudo install -m 755 "$SCRIPT_DIR/vm-git-helper" "$SCRIPT_DIR/heroku-session" "$SCRIPT_DIR/gh-session" \
  "$SCRIPT_DIR/claude-unsandboxed" /usr/local/bin/
sudo install -m 755 "$SCRIPT_DIR/check-prose-style.sh" /usr/local/bin/check-prose-style
# git's credential helper for each GIT_SECRETS host: git picks the one
# for a remote by its URL. An absolute path, since git takes a bare name
# to mean git-credential-NAME.
for pair in $GIT_SECRETS; do
  git_config_set "credential.https://${pair%%:*}.helper" "/usr/local/bin/vm-git-helper ${pair#*:}"
done

echo "== Configuring git niceties =="
configure_git_niceties

echo "== Installing compart (runs AI harnesses in compartments; see compart/README.md) =="
# compart is its own project, cloned into compart/ (see COMPART_URL in
# config.sh).
[ -d "$SCRIPT_DIR/compart/.git" ] || git clone "$COMPART_URL" "$SCRIPT_DIR/compart"
# After configure_git_niceties and the credential helpers above, since
# compart's git safety settings pin their values as they are now.
"$SCRIPT_DIR/compart/install.sh"
# ~/.profile reads compart's git safety settings too, so login shells
# that aren't part of the desktop session (e.g., over ssh) get them.
install_managed_block "$SCRIPT_DIR/vm-profile-block.sh" "$HOME/.profile"
# bulkhead's site files for compart (see compart/harnesses/README.md),
# root-owned like compart: the harnesses for the Mac's engine, env.sh
# (gh's public token; our secrets removed), and git-commit-msg, which
# checks every commit message in every repository with
# check-prose-style. That's a style check, not a security control, so
# "git commit --no-verify" may skip it.
site_new=/usr/local/etc/compart.new
sudo rm -rf "$site_new"
sudo install -d -m 755 "$site_new" "$site_new/harnesses" "$site_new/git-hooks"
sudo install -m 644 "$SCRIPT_DIR/compart-site/env.sh" "$SCRIPT_DIR/compart-site/engine.sh" "$site_new/"
sudo install -m 644 "$SCRIPT_DIR"/compart-site/harnesses/* "$site_new/harnesses/"
sudo install -m 755 "$SCRIPT_DIR/git-commit-msg" "$site_new/git-hooks/commit-msg"
sudo rm -rf /usr/local/etc/compart.old
[ ! -e /usr/local/etc/compart ] || sudo mv /usr/local/etc/compart /usr/local/etc/compart.old
sudo mv "$site_new" /usr/local/etc/compart
sudo rm -rf /usr/local/etc/compart.old

echo "== Installing global agent instructions (~/.agents/AGENTS.md) =="
# One set of instructions for every harness, so they can't drift apart.
# Each harness that doesn't read ~/.agents/AGENTS.md itself gets a
# pointer to it: Claude Code's CLAUDE.md imports it, and pi's AGENTS.md
# is a symlink to it (below). Every harness's sandbox can read ~/.agents.
mkdir -p "$HOME/.agents"
install_unless_locally_newer "$SCRIPT_DIR/agents-AGENTS.md" "$HOME/.agents/AGENTS.md"

if [ "$want_claude" = true ]; then
  echo "== Pointing Claude Code at the global agent instructions (CLAUDE.md) =="
  mkdir -p "$HOME/.claude"
  install_unless_locally_newer "$SCRIPT_DIR/claude-CLAUDE.md" "$HOME/.claude/CLAUDE.md"

  echo "== Installing check-prose-style.sh (AI-writing-tell PreToolUse hook) =="
  mkdir -p "$HOME/.claude/hooks"
  install_unless_locally_newer "$SCRIPT_DIR/check-prose-style.sh" \
    "$HOME/.claude/hooks/check-prose-style.sh"
  chmod +x "$HOME/.claude/hooks/check-prose-style.sh"

  echo "== Wiring check-prose-style.sh into ~/.claude/settings.json =="
  # Register it as a PreToolUse hook, unless an entry already runs it,
  # leaving the rest of your settings alone.
  # shellcheck disable=SC2016 # jq's own variables.
  jq_update "$HOME/.claude/settings.json" '
    (.hooks.PreToolUse // []) as $existing
    | if ($existing | any(.hooks[]?.command == "~/.claude/hooks/check-prose-style.sh"))
      then .
      else .hooks.PreToolUse = ($existing + [{
          matcher: "Write|Edit|NotebookEdit",
          hooks: [{
            type: "command",
            command: "~/.claude/hooks/check-prose-style.sh",
            timeout: 10,
            statusMessage: "Checking prose style..."
          }]
        }])
      end
  '
fi

echo "== Managing ~/.bash_aliases block (editor, BULKHEAD_AUTH_SESSION) =="
# Plain file, not rendered: no @@VAR@@ substitution left in it.
install_managed_block "$SCRIPT_DIR/vm-bash-aliases-block.sh" "$HOME/.bash_aliases"

echo "== Local AI: pi, compart pi, and infer-logs =="
# See local-ai-plan.md. Only a VM with the engine's API key can use the
# Mac's engine. host-setup.sh copies the key into ~/.config/bulkhead on
# each running VM that has that directory, so we create it here (no
# nono profile grants it). We install everything else either way, so
# the order of the two runs doesn't matter; compart pi and infer-logs
# wait for the key.
key_dir="$(dirname "$INFER_KEY_FILE")"
[ -d "$key_dir" ] || { mkdir -p "$(dirname "$key_dir")" && mkdir -m 700 "$key_dir"; }
[ ! -f "$INFER_KEY_FILE" ] || chmod 600 "$INFER_KEY_FILE"
pi_package=@earendil-works/pi-coding-agent
# pi needs Node.js (Claude Code, above, doesn't).
apt_get install -y nodejs npm
npm_cache="$TMPDIR/npm-cache"

# Which pi (see config.sh): the newest release that's at least
# INFER_COOLING_DAYS old, but not older than PI_MIN; or PI_PIN. npm's
# --before limits pi and its dependencies to versions published by
# then. For the floor or a pin, that's an hour after it was published,
# since pi's sibling packages (e.g., pi-tui) come out moments after it.
pi_before="$(cooling_cutoff)"
pi_spec="$pi_package@latest"
pi_floor="${PI_PIN:-$PI_MIN}"
if [ -n "$pi_floor" ]; then
  pi_floor_time="$(npm view "$pi_package" time --json --cache "$npm_cache" |
    jq -r --arg v "$pi_floor" '.[$v] // empty')"
  [ -n "$pi_floor_time" ] || die "there's no pi release $pi_floor (config.sh's PI_PIN or PI_MIN)."
  pi_floor_before="$(date -u -d "@$(($(date -u -d "$pi_floor_time" +%s) + 3600))" +%Y-%m-%dT%H:%M:%SZ)"
  if [ -n "$PI_PIN" ]; then
    echo "WARNING: pi is pinned to $PI_PIN. Clear the pin in config.sh when you can." >&2
    pi_spec="$pi_package@$PI_PIN"
    pi_before="$pi_floor_before"
  else
    # The later of the two (same format, so they sort as text).
    pi_before="$(printf '%s\n' "$pi_before" "$pi_floor_before" | sort | tail -n 1)"
  fi
fi

# Installed as you into a scratch prefix, then copied root-owned where
# "npm install -g" would put it (/usr/local/lib/node_modules, linked
# from /usr/local/bin/pi), so npm never runs as root and a sandboxed
# agent can't change pi. It's copied only if anything differs,
# including its dependencies. --ignore-scripts: pi needs no install
# scripts, and this keeps its dependencies from running any.
pi_dir="/usr/local/lib/node_modules/$pi_package"
pi_have="$(jq -r .version "$pi_dir/package.json" 2> /dev/null)" || pi_have=""
echo "Downloading pi ($pi_spec) to compare with the installed one${pi_have:+ ($pi_have)}..."
rm -rf "${TMPDIR:?}/pi"
npm install -g --prefix "$TMPDIR/pi" --ignore-scripts --no-audit --no-fund \
  --cache "$npm_cache" --before "$pi_before" "$pi_spec"
if ! diff -rq --no-dereference "$TMPDIR/pi/lib/node_modules/$pi_package" "$pi_dir" >/dev/null 2>&1; then
  sudo mkdir -p "$(dirname "$pi_dir")"
  install_root_tree "$TMPDIR/pi/lib/node_modules/$pi_package" "$pi_dir"
  # A relative link (../lib/node_modules/...), so it works from here too.
  sudo cp -P "$TMPDIR/pi/bin/pi" /usr/local/bin/pi
  echo "Installed pi $(jq -r .version "$pi_dir/package.json")${pi_have:+ (was $pi_have)}."
else
  echo "pi $pi_have is already installed."
fi
rm -rf "${TMPDIR:?}/pi"

# infer-models (what the engine serves now, for any client, checked by
# infer-models.jq), and compart pi,
# which runs it each time pi starts and writes pi's models.json with
# pi-models.jq. So changing the models on the Mac needs nothing done
# here. An old models.json stays until compart pi first reaches the engine.
install_rendered infer-models.template.sh /usr/local/bin/infer-models 755 INFER_PORT
# pi reads global instructions from ~/.pi/agent/AGENTS.md, so point
# that at the shared ones, unless you've put your own file there.
pi_agents="$HOME/.pi/agent/AGENTS.md"
if [ ! -e "$pi_agents" ] && [ ! -L "$pi_agents" ]; then
  mkdir -p "$(dirname "$pi_agents")"
  ln -s "$HOME/.agents/AGENTS.md" "$pi_agents"
elif [ "$(readlink "$pi_agents" 2> /dev/null)" != "$HOME/.agents/AGENTS.md" ]; then
  echo "WARNING: $pi_agents isn't a link to ~/.agents/AGENTS.md, so pi doesn't get the shared instructions." >&2
fi
sudo install -d -m 755 /usr/local/libexec/bulkhead
# The engine's harnesses' jq programs, and our pi extensions:
# pi-prose-style.js makes pi check what it writes with
# check-prose-style, as Claude Code's hook does, and pi-next-steps.js
# has pi act on NEXT-STEPS.md once it's done. Root-owned, so no
# sandboxed agent can change them.
sudo install -m 644 "$SCRIPT_DIR/infer-models.jq" "$SCRIPT_DIR/pi-models.jq" "$SCRIPT_DIR/goose-llama-swap.jq" \
  "$SCRIPT_DIR/pi-prose-style.js" "$SCRIPT_DIR/pi-next-steps.js" /usr/local/libexec/bulkhead/
# pi's thinking defaults, unless you've set your own (pi saves the
# level you pick): think at "high", with 32768 tokens for it instead of
# pi's 16384. Qwen evaluated Qwen3.8-27B's coding with up to 32768
# tokens per turn. pi treats "xhigh" as "high", so this budget is
# pi's most. And our extensions (above). Other settings stay.
mkdir -p "$HOME/.pi/agent"
# shellcheck disable=SC2016 # jq's own variables.
jq_update "$HOME/.pi/agent/settings.json" '.defaultThinkingLevel //= "high" | .thinkingBudgets.high //= 32768
    | reduce ($ARGS.positional[] | "/usr/local/libexec/bulkhead/" + .) as $ext
        (.; .extensions |= (. // [] | if any(. == $ext) then . else . + [$ext] end))' \
  --args pi-prose-style.js pi-next-steps.js
# my-gen-image makes and edits images with the engine's image models,
# from any client with a shell. agents/ holds what clients look for in
# ~/.agents, e.g., its skill (agents/skills/my-gen-image), where Agent
# Skills clients (e.g., pi) find it. Other files there are kept.
sudo install -m 755 "$SCRIPT_DIR/my-gen-image" /usr/local/bin/
mkdir -p "$HOME/.agents"
cp -R "$SCRIPT_DIR/agents/." "$HOME/.agents/"
if [ ! -s "$INFER_KEY_FILE" ]; then
  echo "WARNING: no $INFER_KEY_FILE yet, so compart pi and infer-logs can't use the" >&2
  echo "local AI engine; run ./host-setup.sh on the Mac to copy it here." >&2
elif /usr/local/bin/infer-models > /dev/null; then
  echo "The engine answers; compart pi asks it for its models each time pi starts."
else
  echo "WARNING: the local AI engine didn't answer through the tunnel; compart pi needs" >&2
  echo "it (on the Mac, see ./infer-access.sh)." >&2
fi
install_rendered infer-logs.template.sh /usr/local/bin/infer-logs 755 INFER_PORT
# A systemd user unit, but root-owned in /etc/systemd/user.
sudo mkdir -p /etc/systemd/user
sudo install -m 644 "$SCRIPT_DIR/infer-logs@.service" /etc/systemd/user/
systemctl --user daemon-reload
systemctl --user enable infer-logs@proxy.service infer-logs@upstream.service
# Restart, not just start, to pick up a new infer-logs.
systemctl --user restart infer-logs@proxy.service infer-logs@upstream.service
echo "Once the Mac gives this VM access (./infer-access.sh shared), try: compart pi --print 'Say hello in five words.'"
echo "Engine logs: journalctl --user -u 'infer-logs@*'"

echo "== goose (see goose.md) =="
# The newest goose release at least INFER_COOLING_DAYS old whose files
# weren't replaced since (see cooled_release), but not older than
# GOOSE_MIN; or GOOSE_PIN (see config.sh). We keep what's installed if
# it's that release or newer (unless pinned), or if we can't choose
# one. Not through goose's installer, which checks nothing (see
# goose.md); see fetch_goose for what we check. Root-owned, so no agent
# can change it (e.g., with "goose update").
release_tmp="$TMPDIR/goose"
rm -rf "${release_tmp:?}"
mkdir -p "$release_tmp"
cooling_cutoff="$(cooling_cutoff)"
# The .tar.gz, not the .tar.bz2: same binary, also attested, and it
# unpacks in about 1 second instead of 9 (measured 2026-11-24).
goose_file="goose-$(uname -m)-unknown-linux-gnu.tar.gz"
# The desktop app's file (below), with @VERSION@ for the release's.
desktop_pattern="goose_@VERSION@_$(dpkg --print-architecture).deb"
goose_have="$(/usr/local/bin/goose --version 2> /dev/null | tr -d ' ')" || goose_have=""
goose_have="${goose_have:+v$goose_have}"
# TRANSITION(2026-12-18): GOOSE_DESKTOP is now GOOSE_GUI; honor a
# config.local.sh that still sets the old name.
if [ -n "${GOOSE_DESKTOP:-}" ]; then
  echo "NOTE: config.local.sh sets GOOSE_DESKTOP; rename it GOOSE_GUI." >&2
  GOOSE_GUI="$GOOSE_DESKTOP"
fi
if [ "$GOOSE_GUI" = yes ]; then
  set -- "$goose_file" "$desktop_pattern"
else
  set -- "$goose_file"
fi
if goose_tag="$(pick_release aaif-goose/goose '^v[0-9]+\.[0-9]+\.[0-9]+$' "$GOOSE_MIN" "$GOOSE_PIN" "$@")"; then
  :
elif [ -n "$goose_have" ]; then
  echo "WARNING: can't choose a goose release (is GitHub reachable?); keeping what's installed." >&2
  goose_tag=""
else
  die "can't choose a goose release (is GitHub reachable?)."
fi
# fetch_goose FILE: download goose $goose_tag's FILE into $release_tmp,
# checked as fetch_asset checks it, then check that GitHub attests that
# goose's own release workflow built it from that tag. gh needs a token
# to ask; the public read-only one is enough.
fetch_goose() {
  fetch_asset aaif-goose/goose "$goose_tag" "$1" ||
    die "can't download goose $goose_tag's $1."
  fg_token="$(secrets-client --context "vm-setup.sh: check goose's $1" --get GH_PUBLIC_TOKEN)" ||
    die "can't get GH_PUBLIC_TOKEN, which gh needs to check goose's build."
  GH_TOKEN="$fg_token" gh attestation verify "$release_tmp/$1" \
    --repo aaif-goose/goose --source-ref "refs/tags/$goose_tag" \
    --signer-workflow aaif-goose/goose/.github/workflows/release.yml > /dev/null ||
    die "GitHub doesn't attest that goose's release workflow built $1 for $goose_tag."
}
# keep_goose WHAT HAVE: true, saying why, if we should keep version HAVE
# of WHAT (empty if it isn't installed) instead of installing
# $goose_tag: it's the same, we couldn't choose a release, or HAVE is
# newer and there's no pin (e.g., when a newer release's files were
# replaced after we installed them; see cooled_release).
keep_goose() {
  if [ -z "$goose_tag" ]; then
    echo "Not changing $1${2:+ $2}, since we couldn't choose a release."
  elif [ "$2" = "$goose_tag" ]; then
    echo "$1 $2 is already installed."
  elif [ -n "$2" ] && [ -z "$GOOSE_PIN" ] && version_older "$goose_tag" "$2"; then
    echo "Keeping $1 $2, which is newer than $goose_tag, the newest release we'd install now."
  else
    return 1
  fi
}
if ! keep_goose goose "$goose_have"; then
  echo "Downloading, checking, and installing goose $goose_tag${goose_have:+ (replacing $goose_have)}..."
  fetch_goose "$goose_file"
  tar tzf "$release_tmp/$goose_file" > "$release_tmp/names"
  archive_names_ok < "$release_tmp/names" || die "$goose_file has an unsafe file name."
  mkdir "$release_tmp/unpack"
  tar xzf "$release_tmp/$goose_file" -C "$release_tmp/unpack"
  unpacked_tree_ok "$release_tmp/unpack" || die "$goose_file has an unsafe file."
  [ -f "$release_tmp/unpack/goose" ] || die "$goose_file has no goose."
  sudo install -m 755 "$release_tmp/unpack/goose" /usr/local/bin/goose
  echo "Installed goose $goose_tag${goose_have:+ (was $goose_have)}."
fi
# goose's desktop app (compart goose-gui), from the same release,
# checked the same way. Not its .deb, which would link /usr/bin/goose
# to the app and install a setuid-root chrome-sandbox: just the app,
# without that (no nono session could use it; see
# compart/history/gui-plan.md). Its bundled copy of the CLI tells us
# its version.
desktop_dir=/usr/local/lib/goose-gui
# TRANSITION(2026-12-18): it was in /usr/local/lib/goose-desktop; move
# it, rather than download it again.
if [ -d /usr/local/lib/goose-desktop ] && [ ! -e "$desktop_dir" ]; then
  sudo mv /usr/local/lib/goose-desktop "$desktop_dir"
  echo "Moved goose's desktop app to $desktop_dir."
fi
desktop_have="$("$desktop_dir/resources/bin/goose" --version 2> /dev/null | tr -d ' ')" || desktop_have=""
desktop_have="${desktop_have:+v$desktop_have}"
if [ "$GOOSE_GUI" != yes ]; then
  if [ -e "$desktop_dir" ]; then
    echo "Removing goose's desktop app (GOOSE_GUI isn't yes)..."
    sudo rm -rf "${desktop_dir:?}"
    echo "Removed goose's desktop app${desktop_have:+ $desktop_have}."
  fi
elif ! keep_goose "goose's desktop app" "$desktop_have"; then
  echo "Downloading (about 150 MB), checking, and installing goose's desktop app $goose_tag${desktop_have:+ (replacing $desktop_have)}..."
  desktop_file="$(printf '%s\n' "$desktop_pattern" | sed "s/@VERSION@/${goose_tag#v}/")"
  fetch_goose "$desktop_file"
  dpkg-deb --fsys-tarfile "$release_tmp/$desktop_file" > "$release_tmp/desktop.tar"
  rm "$release_tmp/$desktop_file"
  tar tf "$release_tmp/desktop.tar" > "$release_tmp/names"
  archive_names_ok < "$release_tmp/names" || die "$desktop_file has an unsafe file name."
  mkdir "$release_tmp/desktop"
  tar xf "$release_tmp/desktop.tar" -C "$release_tmp/desktop" --no-same-permissions ./usr/lib/goose
  rm "$release_tmp/desktop.tar"
  app="$release_tmp/desktop/usr/lib/goose"
  rm -f "$app/chrome-sandbox"
  unpacked_tree_ok "$app" || die "$desktop_file has an unsafe file."
  [ -f "$app/Goose" ] && [ -f "$app/resources/bin/goose" ] ||
    die "$desktop_file has no Goose app."
  install_root_tree "$app" "$desktop_dir"
  echo "Installed goose's desktop app $goose_tag${desktop_have:+ (was $desktop_have)}."
fi
rm -rf "${release_tmp:?}"
# goose reads the shared instructions (~/.agents/AGENTS.md) itself, so
# remove the link to them we used to make, which made goose read them
# twice.
goose_agents="$HOME/.config/goose/AGENTS.md"
if [ "$(readlink "$goose_agents" 2> /dev/null)" = "$HOME/.agents/AGENTS.md" ]; then
  rm "$goose_agents"
fi
echo "Once the Mac gives this VM access (./infer-access.sh shared), try: compart goose run --text 'Say hello in five words.'"
[ "$GOOSE_GUI" != yes ] ||
  echo "Or, from a terminal on your desktop, in a workspace: compart goose-gui"

echo "== vm-setup.sh done =="
