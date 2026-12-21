#!/bin/sh
# vm-setup.sh: idempotent setup for an Ubuntu VM: what every VM gets,
# then each part in vm-parts/ that config.sh's PARTS lists.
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

# The newest release we install is at least INFER_COOLING_DAYS old.
cooling_cutoff="$(cooling_cutoff)"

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

# release_or_keep WHAT HAVE PICK-RELEASE-ARGUMENT...: print the release
# of WHAT that pick_release chooses. If it can't choose one, print
# nothing, with a warning, if HAVE (the installed version) isn't empty;
# otherwise stop.
release_or_keep() {
  rk_what="$1" rk_have="$2"
  shift 2
  pick_release "$@" && return 0
  [ -n "$rk_have" ] || die "can't choose a $rk_what release (is GitHub reachable?)."
  echo "WARNING: can't choose a $rk_what release (is GitHub reachable?); keeping what's installed." >&2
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
# pandoc and poppler-utils (pages and PDFs as text, for agents), and
# nodejs and npm (pi and Gemini CLI; Claude Code doesn't need them).
apt_get update
apt_get install -y openssh-server nftables curl cups \
  qemu-guest-agent git shellcheck make build-essential vim python3 jq \
  ripgrep wl-clipboard speech-dispatcher alsa-utils python3-venv bubblewrap passt wamerican \
  gawk weston wayland-utils xwayland xclip python3-xlib pandoc poppler-utils nodejs npm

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

if has_part speech; then
  echo "== Speech: Piper as speech-dispatcher's default voice =="
  # A local neural voice for spd-say and everything else that uses
  # speech-dispatcher, including agents under nono (compart/profiles/compart.json
  # grants its socket). Both run as you, without sudo; see each script.
  "$SCRIPT_DIR/vm-piper-install.sh"
  "$SCRIPT_DIR/vm-speech-setup.sh"
fi

echo "== Installing bulkhead's commands =="
# claude-unsandboxed is the last resort when nono won't run.
sudo install -m 755 "$SCRIPT_DIR/claude-unsandboxed" /usr/local/bin/
sudo install -m 755 "$SCRIPT_DIR/check-prose-style.sh" /usr/local/bin/check-prose-style

echo "== Configuring git niceties =="
configure_git_niceties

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
if [ "$want_claude" = true ] && has_part prose-style; then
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

for part in secrets compart engine goose more-agents; do
  if has_part "$part"; then
    # shellcheck source=/dev/null # ci.sh checks each part on its own.
    . "$SCRIPT_DIR/vm-parts/$part.sh"
  fi
done

echo "== vm-setup.sh done =="
