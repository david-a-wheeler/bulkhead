#!/bin/sh
# vm-setup.sh: idempotent setup for an Ubuntu VM (lftux, mytux, ...).
#
# Run this after every "git pull" of this repo to converge the VM to the
# repo's current config. Safe to re-run any time; it only ever brings state
# in line with config.sh, never accumulates changes.
#
# Needs sudo (apt, systemctl, writing /etc/nftables.conf, /etc/cups/cupsd.conf,
# /etc/cups/client.conf, /etc/crypttab, /etc/fstab, /etc/tmpfiles.d,
# /usr/local/bin). Does not touch secrets; see
# host-secrets.sh, run on the macOS host, for that.
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/config.sh"
. "$SCRIPT_DIR/common.sh"

linux_only "vm-setup.sh"

# vm-setup.sh asks a few questions once ("Install ... on this VM?"; see
# ask_once) and remembers your answers in confirmations/install-*.
# --ask-again forgets them, so this run asks again; deleting one of
# those files forgets just that answer.
case "${1:-}" in
  "") ;;
  --ask-again)
    rm -f "$SCRIPT_DIR"/confirmations/install-*
    echo "Forgot your answers to vm-setup.sh's install questions; this run asks them again."
    ;;
  -h | --help)
    echo "Usage: ./vm-setup.sh [--ask-again]"
    echo "  --ask-again  ask the \"Install ... on this VM?\" questions again"
    exit 0
    ;;
  *) die "unknown option $1 (try --help)." ;;
esac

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

# install_rendered TEMPLATE DEST MODE NAME=VALUE...: renders the repo's
# TEMPLATE with NAME=VALUE... (see render_template), and installs it
# root-owned as DEST with MODE.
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
# bubblewrap, passt, and wamerican (compart; the last names its
# decoys), gawk (ci.sh's awk lint), weston,
# wayland-utils, xwayland, xclip, and python3-xlib (compart's display),
# and pandoc and poppler-utils (pages and PDFs as text, for agents).
apt_get update
apt_get install -y openssh-server nftables curl cups \
  qemu-guest-agent git shellcheck make build-essential vim python3 jq \
  ripgrep wl-clipboard speech-dispatcher alsa-utils python3-venv bubblewrap passt wamerican \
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
HOST_GATEWAY_IP="$(ip route | awk '/^default/ { print $3; exit }')"
[ -n "$HOST_GATEWAY_IP" ] ||
  die "couldn't determine the default gateway; can't scope the secrets-server firewall rule safely."
install_rendered nftables.template.conf /etc/nftables.conf 755 \
  "NFTABLES_ALLOWED_TCP_PORTS_NFT=$nft_ports" "HOST_GATEWAY_IP=$HOST_GATEWAY_IP" "SECRETS_SERVER_PORT=$SECRETS_SERVER_PORT"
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

echo "== Encrypting swap, with zswap in front =="
# Swapped-out pages can hold agents' transcripts and secrets, and
# compart's ephemeral sessions promise their data stays in RAM. Plaintext
# swap would land in the VM's disk image, and from there in the Mac's
# backups and APFS snapshots, which FileVault protects only while the Mac
# is off. So swap is encrypted with a key made fresh at each boot
# (crypttab's "swap" option), and is unreadable after a reboot. zswap
# keeps swapped pages compressed in RAM, writing the coldest to swap once
# its pool reaches 20% of RAM (a cap, not a reservation). lz4 is fast and
# gives up quickly on data that doesn't compress. We use zswap, not zram,
# since zram keeps whatever arrived first and sends busier pages to disk.
swap_file=/swap.img
if grep -q '^cryptswap[[:space:]]' /etc/crypttab 2> /dev/null; then
  echo "Swap: already encrypted; nothing to do."
elif [ ! -f "$swap_file" ] || [ -L "$swap_file" ] || ! grep -q "^${swap_file}[[:space:]]" /etc/fstab; then
  echo "Swap: no $swap_file in /etc/fstab; nothing to encrypt."
elif [ "$(awk '/^SwapTotal:/ { t = $2 } /^SwapFree:/ { f = $2 } /^MemAvailable:/ { a = $2 }
    END { print (t - f + 524288 < a) ? "fits" : "no" }' /proc/meminfo)" != fits ]; then
  echo "Swap: not encrypted yet: what's swapped out won't fit back in RAM; rerun after a reboot."
else
  sudo cp -p /etc/fstab /etc/fstab.bulkhead-bak
  ! swapon --show=NAME --noheadings | grep -qx "$swap_file" || sudo swapoff "$swap_file"
  # In place, so the old plaintext is gone, not just unlinked.
  echo "Swap: overwriting $swap_file's old plaintext with zeros; this can take a minute."
  sudo shred -n 0 -z "$swap_file"
  echo "cryptswap $swap_file /dev/urandom swap,cipher=aes-xts-plain64,size=512" |
    sudo tee -a /etc/crypttab > /dev/null
  sudo sed -i "s|^${swap_file}[[:space:]].*|/dev/mapper/cryptswap none swap sw 0 0|" /etc/fstab
  sudo systemctl daemon-reload
  sudo systemctl start dev-mapper-cryptswap.swap
  echo "Swap: now encrypted, with a new key each boot; the old plaintext is erased (/etc/fstab.bulkhead-bak has the old fstab)."
fi
printf '%s\n' "# Written by bulkhead's vm-setup.sh (see its comments on swap)." \
  "w /sys/module/zswap/parameters/compressor - - - - lz4" \
  "w /sys/module/zswap/parameters/max_pool_percent - - - - 20" \
  "w /sys/module/zswap/parameters/enabled - - - - Y" > "$TMPDIR/zswap.conf"
if cmp -s "$TMPDIR/zswap.conf" /etc/tmpfiles.d/bulkhead-zswap.conf; then
  echo "zswap: already set up; nothing to do."
else
  sudo install -m 644 "$TMPDIR/zswap.conf" /etc/tmpfiles.d/bulkhead-zswap.conf
  sudo systemd-tmpfiles --create /etc/tmpfiles.d/bulkhead-zswap.conf
  z=/sys/module/zswap/parameters
  echo "zswap: now enabled=$(cat "$z/enabled"), compressor $(cat "$z/compressor"), $(cat "$z/max_pool_percent")% cap."
fi
rm -f "$TMPDIR/zswap.conf"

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

if [ "$SPEECH" = yes ]; then
  echo "== Speech: Piper as speech-dispatcher's default voice =="
  # A local neural voice for spd-say and everything else that uses
  # speech-dispatcher, including agents under nono (compart/profiles/compart.json
  # grants its socket). Both run as you, without sudo; see each script.
  "$SCRIPT_DIR/vm-piper-install.sh"
  "$SCRIPT_DIR/vm-speech-setup.sh"
fi

echo "== Installing bulkhead's commands =="
# secrets-client asks the Mac's secrets server for a secret (see
# secrets-client.template.py); vm-git-helper, heroku-session, and
# gh-session use it. claude-unsandboxed is the last resort when nono
# won't run.
install_rendered secrets-client.template.py /usr/local/bin/secrets-client 755 "SECRETS_SERVER_PORT=$SECRETS_SERVER_PORT"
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
# (gh's public token; our secrets removed), decoy secrets that fit a
# bulkhead VM, and (if PROSE_STYLE is yes) git-commit-msg, which
# checks every commit message in every repository with
# check-prose-style. That's a style check, not a security control, so
# "git commit --no-verify" may skip it.
site_new=/usr/local/etc/compart.new
sudo rm -rf "$site_new"
sudo install -d -m 755 "$site_new" "$site_new/harnesses" "$site_new/git-hooks" "$site_new/decoys"
sudo install -m 644 "$SCRIPT_DIR/compart-site/env.sh" "$SCRIPT_DIR/compart-site/engine.sh" "$site_new/"
sudo install -m 644 "$SCRIPT_DIR"/compart-site/harnesses/* "$site_new/harnesses/"
sudo install -m 644 "$SCRIPT_DIR"/compart-site/decoys/* "$site_new/decoys/"
[ "$PROSE_STYLE" != yes ] ||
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
install_unless_locally_newer "$AGENTS_MD" "$HOME/.agents/AGENTS.md"

if [ "$want_claude" = true ]; then
  echo "== Pointing Claude Code at the global agent instructions (CLAUDE.md) =="
  mkdir -p "$HOME/.claude"
  install_unless_locally_newer "$SCRIPT_DIR/claude-CLAUDE.md" "$HOME/.claude/CLAUDE.md"
fi
if [ "$want_claude" = true ] && [ "$PROSE_STYLE" = yes ]; then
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

# install_npm_tool NAME CONFIG PACKAGE MIN PIN [NPM-OPTION...]: install
# npm's PACKAGE, whose command is NAME, and whose config.sh settings are
# CONFIG_MIN (MIN) and CONFIG_PIN (PIN): the newest release that's at
# least INFER_COOLING_DAYS old, but not older than MIN; or PIN. npm's
# --before limits it and its dependencies to versions published by
# then. For the floor or a pin, that's an hour after it was published,
# since a package's siblings (e.g., pi-tui) come out moments after it.
#
# It's installed as you into a scratch prefix, then copied root-owned
# where "npm install -g" would put it (/usr/local/lib/node_modules,
# linked from /usr/local/bin/NAME), so npm never runs as root and a
# sandboxed agent can't change it. It's copied only if anything differs,
# including its dependencies. --ignore-scripts: these need no install
# scripts, and this keeps their dependencies from running any.
install_npm_tool() {
  nt_name="$1" nt_config="$2" nt_package="$3" nt_min="$4" nt_pin="$5"
  shift 5
  nt_before="$(cooling_cutoff)"
  nt_spec="$nt_package@latest"
  nt_floor="${nt_pin:-$nt_min}"
  if [ -n "$nt_floor" ]; then
    nt_floor_time="$(npm view "$nt_package" time --json --cache "$npm_cache" |
      jq -r --arg v "$nt_floor" '.[$v] // empty')"
    [ -n "$nt_floor_time" ] ||
      die "there's no $nt_name release $nt_floor (config.sh's ${nt_config}_PIN or ${nt_config}_MIN)."
    nt_floor_before="$(date -u -d "@$(($(date -u -d "$nt_floor_time" +%s) + 3600))" +%Y-%m-%dT%H:%M:%SZ)"
    if [ -n "$nt_pin" ]; then
      echo "WARNING: $nt_name is pinned to $nt_pin. Clear the pin in config.sh when you can." >&2
      nt_spec="$nt_package@$nt_pin"
      nt_before="$nt_floor_before"
    else
      # The later of the two (same format, so they sort as text).
      nt_before="$(printf '%s\n' "$nt_before" "$nt_floor_before" | sort | tail -n 1)"
    fi
  fi
  nt_dir="/usr/local/lib/node_modules/$nt_package"
  nt_have="$(jq -r .version "$nt_dir/package.json" 2> /dev/null)" || nt_have=""
  echo "Downloading $nt_name ($nt_spec) to compare with the installed one${nt_have:+ ($nt_have)}..."
  rm -rf "${TMPDIR:?}/$nt_name"
  npm install -g --prefix "$TMPDIR/$nt_name" --ignore-scripts --no-audit --no-fund \
    --cache "$npm_cache" --before "$nt_before" "$@" "$nt_spec"
  if ! diff -rq --no-dereference "$TMPDIR/$nt_name/lib/node_modules/$nt_package" "$nt_dir" >/dev/null 2>&1; then
    sudo mkdir -p "$(dirname "$nt_dir")"
    install_root_tree "$TMPDIR/$nt_name/lib/node_modules/$nt_package" "$nt_dir"
    # A relative link (../lib/node_modules/...), so it works from here too.
    sudo cp -P "$TMPDIR/$nt_name/bin/$nt_name" "/usr/local/bin/$nt_name"
    echo "Installed $nt_name $(jq -r .version "$nt_dir/package.json")${nt_have:+ (was $nt_have)}."
  else
    echo "$nt_name $nt_have is already installed."
  fi
  rm -rf "${TMPDIR:?}/$nt_name"
}
install_npm_tool pi PI "$pi_package" "$PI_MIN" "$PI_PIN"

# infer-models (what the engine serves now, for any client, checked by
# infer-models.jq), and compart pi,
# which runs it each time pi starts and writes pi's models.json with
# pi-models.jq. So changing the models on the Mac needs nothing done
# here. An old models.json stays until compart pi first reaches the engine.
install_rendered infer-models.template.sh /usr/local/bin/infer-models 755 "INFER_PORT=$INFER_PORT"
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
pi_extensions=pi-next-steps.js
[ "$PROSE_STYLE" != yes ] || pi_extensions="pi-prose-style.js $pi_extensions"
# shellcheck disable=SC2016,SC2086 # jq's own variables; split the list.
jq_update "$HOME/.pi/agent/settings.json" '.defaultThinkingLevel //= "high" | .thinkingBudgets.high //= 32768
    | reduce ($ARGS.positional[] | "/usr/local/libexec/bulkhead/" + .) as $ext
        (.; .extensions |= (. // [] | if any(. == $ext) then . else . + [$ext] end))' \
  --args $pi_extensions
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
install_rendered infer-logs.template.sh /usr/local/bin/infer-logs 755 "INFER_PORT=$INFER_PORT"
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
# keep_release WHAT HAVE WANT PIN: true, saying why, if we should keep
# version HAVE of WHAT (empty if it isn't installed) instead of
# installing version WANT: it's the same, we couldn't choose a release
# (WANT is empty), or HAVE is newer and there's no PIN (e.g., when a
# newer release's files were replaced after we installed them; see
# cooled_release).
keep_release() {
  if [ -z "$3" ]; then
    echo "Not changing $1${2:+ $2}, since we couldn't choose a release."
  elif [ "$2" = "$3" ]; then
    echo "$1 $2 is already installed."
  elif [ -n "$2" ] && [ -z "$4" ] && version_older "$3" "$2"; then
    echo "Keeping $1 $2, which is newer than $3, the newest release we'd install now."
  else
    return 1
  fi
}
if ! keep_release goose "$goose_have" "$goose_tag" "$GOOSE_PIN"; then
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
elif ! keep_release "goose's desktop app" "$desktop_have" "$goose_tag" "$GOOSE_PIN"; then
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

echo "== Gemini CLI and Antigravity =="
# Each is optional: we keep one current if it's installed, and if it
# isn't, ask once whether to install it (see ask_once). All root-owned,
# so no agent can change them, and updated only here, each to its newest
# release at least INFER_COOLING_DAYS old (see config.sh). So they can't
# update themselves; compart's harnesses tell them not to try.
# wanted NAME PATH WHAT: true if PATH exists, or you want WHAT
# installed (asked once, as NAME); otherwise says so.
wanted() {
  [ -e "$2" ] && return 0
  ask_once "$1" "Install $3 on this VM?" && return 0
  echo "Not installing $3 (you said no; run ./vm-setup.sh --ask-again to be asked again)."
  return 1
}
if wanted install-gemini /usr/local/lib/node_modules/@google/gemini-cli "Gemini CLI (gemini)"; then
  install_npm_tool gemini GEMINI @google/gemini-cli "$GEMINI_MIN" "$GEMINI_PIN" --omit=optional
fi
release_tmp="$TMPDIR/antigravity"
rm -rf "${release_tmp:?}"
mkdir -p "$release_tmp"
case "$(dpkg --print-architecture)" in
  arm64) agy_arch=arm64 ag_arch=linux-arm ;;
  amd64) agy_arch=x64 ag_arch=linux-x64 ;;
  *) die "Antigravity has no release for $(dpkg --print-architecture)." ;;
esac
# install_unpacked FILE DIR EXE VERSION: install directory $release_tmp/unpack
# (from FILE), which must have EXE, as DIR, recording VERSION in it.
install_unpacked() {
  rm -f "$release_tmp/unpack/chrome-sandbox"
  # TRANSITION(2026-12-19): the App's program was "antigravity" before
  # 2.42.0; link the new name to it. Remove once 2.42.0 is old enough to
  # install (INFER_COOLING_DAYS after 2026-12-17).
  if [ "$3" = antigravity-app ] && [ ! -e "$release_tmp/unpack/$3" ] &&
    [ -f "$release_tmp/unpack/antigravity" ]; then
    ln -s antigravity "$release_tmp/unpack/$3"
  fi
  unpacked_tree_ok "$release_tmp/unpack" || die "$1 has an unsafe file."
  [ -f "$release_tmp/unpack/$3" ] || die "$1 has no $3."
  printf '%s\n' "$4" > "$release_tmp/unpack/.bulkhead-version"
  install_root_tree "$release_tmp/unpack" "$2"
  rm -rf "${release_tmp:?}/unpack"
}
# unpack FILE [MEMBER]: unpack $release_tmp/FILE (or its MEMBER) into
# $release_tmp/unpack, without its top directory if it has one, after
# checking its names.
unpack() {
  tar tzf "$release_tmp/$1" > "$release_tmp/names"
  archive_names_ok < "$release_tmp/names" || die "$1 has an unsafe file name."
  mkdir "$release_tmp/unpack"
  if [ -n "${2:-}" ]; then
    tar xzf "$release_tmp/$1" -C "$release_tmp/unpack" --no-same-permissions "$2"
  elif [ "$(sed 's|/.*||' "$release_tmp/names" | sort -u | wc -l)" -eq 1 ]; then
    tar xzf "$release_tmp/$1" -C "$release_tmp/unpack" --no-same-permissions --strip-components=1
  else
    tar xzf "$release_tmp/$1" -C "$release_tmp/unpack" --no-same-permissions
  fi
  rm "$release_tmp/$1"
}

# The Antigravity CLI (agy), from its GitHub releases, checked like goose
# (but GitHub has no attestation for it), not by its installer, which
# installs whatever's newest into ~/.local/bin, where agents could change it.
agy_dir=/usr/local/lib/agy
if wanted install-agy "$agy_dir" "the Antigravity CLI (agy)"; then
  agy_have="$(cat "$agy_dir/.bulkhead-version" 2> /dev/null)" || agy_have=""
  agy_file="agy_cli_linux_$agy_arch.tar.gz"
  if agy_tag="$(pick_release google-antigravity/antigravity-cli '^[0-9]+\.[0-9]+\.[0-9]+$' "$AGY_MIN" "$AGY_PIN" "$agy_file")"; then
    :
  elif [ -n "$agy_have" ]; then
    echo "WARNING: can't choose an agy release (is GitHub reachable?); keeping what's installed." >&2
    agy_tag=""
  else
    die "can't choose an agy release (is GitHub reachable?)."
  fi
  if ! keep_release agy "$agy_have" "$agy_tag" "$AGY_PIN"; then
    echo "Downloading (about 120 MB), checking, and installing agy $agy_tag${agy_have:+ (replacing $agy_have)}..."
    fetch_asset google-antigravity/antigravity-cli "$agy_tag" "$agy_file" ||
      die "couldn't get a good $agy_file for agy $agy_tag."
    unpack "$agy_file" antigravity
    mv "$release_tmp/unpack/antigravity" "$release_tmp/unpack/agy"
    install_unpacked "$agy_file" "$agy_dir" agy "$agy_tag"
    sudo ln -sfn ../lib/agy/agy /usr/local/bin/agy
    echo "Installed agy $agy_tag${agy_have:+ (was $agy_have)}."
  fi
fi

# install_antigravity_gui WHAT NAME LIST URL DIR EXE: keep the
# Antigravity GUI WHAT current in DIR, with program EXE, if you want it
# (see wanted, which asks as NAME). LIST is the URL of its releases (newest first), and URL
# its file's, with @VERSION@, @ID@, and @ARCH@ for a release's. Google
# publishes no checksums or dates for these, so we rely on HTTPS, and
# take a file's Last-Modified date as its release date: the newest
# release at least INFER_COOLING_DAYS old (a replaced file waits again).
install_antigravity_gui() {
  wanted "$2" "$5" "$1" || return 0
  ag_have="$(cat "$5/.bulkhead-version" 2> /dev/null)" || ag_have=""
  ag_tag="" ag_url=""
  if curl -fsSL "$3" > "$release_tmp/releases.json"; then
    for ag_release in $(jq -r '.[:10][] | "\(.version)/\(.execution_id)"' "$release_tmp/releases.json"); do
      ag_try="$(printf '%s\n' "$4" | sed "s|@VERSION@|${ag_release%/*}|; s|@ID@|${ag_release#*/}|; s|@ARCH@|$ag_arch|")"
      ag_modified="$(curl -fsSI "$ag_try" | tr -d '\r' |
        awk 'tolower($1) == "last-modified:" { sub(/^[^:]*: */, ""); print }')" || continue
      ag_date="$(date -u -d "$ag_modified" +%Y-%m-%dT%H:%M:%SZ 2> /dev/null)" || continue
      # At or before the cutoff (same format, so they sort as text).
      if [ "$(printf '%s\n' "$ag_date" "$cooling_cutoff" | sort | head -n 1)" = "$ag_date" ]; then
        ag_tag="${ag_release%/*}" ag_url="$ag_try"
        break
      fi
    done
  fi
  [ -n "$ag_tag" ] || [ -n "$ag_have" ] ||
    die "can't choose a release of $1 (is $3 reachable?)."
  if ! keep_release "$1" "$ag_have" "$ag_tag" ""; then
    echo "Downloading (about 200 MB) and installing $1 $ag_tag${ag_have:+ (replacing $ag_have)}..."
    # The Last-Modified we get must be the one we checked, or the file
    # changed since.
    ag_got="$(curl -fsSL -o "$release_tmp/gui.tar.gz" -w '%header{last-modified}' "$ag_url")" ||
      die "couldn't download $ag_url."
    [ "$ag_got" = "$ag_modified" ] || die "$ag_url changed while we downloaded it; try again later."
    unpack gui.tar.gz
    install_unpacked "$1" "$5" "$6" "$ag_tag"
    echo "Installed $1 $ag_tag${ag_have:+ (was $ag_have)}."
  fi
  # On your PATH, where compart agy-gui and agy-ide look for it.
  if [ "$(readlink "/usr/local/bin/$6" 2> /dev/null)" != "../lib/${5##*/}/$6" ]; then
    sudo ln -sfn "../lib/${5##*/}/$6" "/usr/local/bin/$6"
    echo "Linked /usr/local/bin/$6 to $5/$6."
  fi
}
install_antigravity_gui "the Antigravity App" install-antigravity-app \
  https://antigravity-hub-auto-updater-974169037036.us-central1.run.app/releases \
  'https://storage.googleapis.com/antigravity-public/antigravity-hub/@VERSION@-@ID@/@ARCH@/Antigravity.tar.gz' \
  /usr/local/lib/antigravity-app antigravity-app
install_antigravity_gui "the Antigravity IDE" install-antigravity-ide \
  https://antigravity-ide-auto-updater-974169037036.us-central1.run.app/releases \
  'https://edgedl.me.gvt1.com/edgedl/release2/j0qc3/antigravity/stable/@VERSION@-@ID@/@ARCH@/Antigravity%20IDE.tar.gz' \
  /usr/local/lib/antigravity-ide antigravity-ide
rm -rf "${release_tmp:?}"

echo "== vm-setup.sh done =="
