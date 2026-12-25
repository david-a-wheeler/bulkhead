#!/bin/sh
# host-setup.sh: idempotent setup for the macOS host. POSIX sh throughout
# (no bash-only features), same as vm-setup.sh: what /bin/sh actually is
# on macOS isn't worth relying on either way.
#
# What every Mac gets, then each part in host-parts/ that config.sh's
# PARTS lists.
#
# Run this after every "git pull" of this repo to converge the host to the
# repo's current config. Safe to re-run any time. Some steps have no
# reliable non-interactive equivalent (GUI-only System Settings toggles);
# those print exact instructions and wait for you to confirm, rather than
# guessing at a scriptable equivalent that might silently do the wrong
# thing (e.g. create an admin account, or toggle the wrong power setting).
#
# Does not touch secrets; see host-secrets.sh for that (run it once after
# the first host-setup.sh, and again whenever a token needs rotating).
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/config.sh"
. "$SCRIPT_DIR/common.sh"
. "$SCRIPT_DIR/host-backend.sh"
. "$SCRIPT_DIR/host-models.sh"
. "$SCRIPT_DIR/host-install.sh"

# This script is macOS-only for now. Real incident: this got run on an
# Ubuntu VM by mistake, and its Mac-specific checks further down produced
# misleading results (no /Users, no _infer account, neither of which
# means anything on Linux) instead of just saying "wrong machine." Might
# loosen this later (e.g. a Linux host), but that's not supported today.
macos_only "host-setup.sh"

# --restart-engine restarts the engine, applying any update to it, even
# if a model is loaded; that interrupts whoever is using it. Without it,
# an update waits until nothing's loaded.
restart_engine=false
# shellcheck disable=SC2034 # host-parts/engine.sh reads it.
case "${1:-}" in
  "") ;;
  --restart-engine) restart_engine=true ;;
  *) die "usage: $0 [--restart-engine]" ;;
esac

echo "== Locking down home directory (macOS grants 'staff' group read by default) =="
chmod go-rwx "$HOME"

uid="$(id -u)"
agent_loaded() {
  launchctl print "gui/$uid/$1" >/dev/null 2>&1
}
agent_unloaded() {
  ! agent_loaded "$1"
}
# load_agent LABEL PLIST CHANGED: (re)load your launchd agent LABEL from
# PLIST, but only if CHANGED is true or it isn't loaded, so a rerun
# doesn't interrupt it; once loaded, launchd restarts it whenever it
# exits (KeepAlive). True if it (re)loaded it.
load_agent() {
  if [ "$3" = false ] && agent_loaded "$1"; then
    echo "$1 is running and up to date."
    return 1
  fi
  launchctl bootout "gui/$uid/$1" 2>/dev/null || true
  retry 10 agent_unloaded "$1" || die "$1 is still loaded after 10 seconds."
  launchctl bootstrap "gui/$uid" "$2"
}

echo "== Generating an SSH key for host->VM access (if missing) =="
# Plain ed25519, no hardware key: this is just for host-initiated
# convenience logins (ssh/scp into a VM by name), not for anything
# security-critical; VMs never get host secrets this way. The private key
# never leaves the host. The public half is pushed straight to each VM
# below via ssh-copy-id, rather than committed into this repo: a public key
# isn't a secret, but it *is* machine-generated, person-specific data, so
# tracking it here would mean anyone else reusing this repo either inherits
# this key or fights constant diff noise replacing it with their own,
# same category of problem config.local.sh already solves for config.sh.
mkdir -p "$HOME/.ssh"
chmod 700 "$HOME/.ssh"
if [ ! -f "$HOME/.ssh/id_ed25519" ]; then
  ssh-keygen -t ed25519 -N "" -f "$HOME/.ssh/id_ed25519" -C "bulkhead host->VM access"
fi

echo "== Configuring SSH access to guests (~/.ssh/config + authorized_keys) =="
# enumerate_guests (host-backend.sh) asks the hypervisor which guests are
# running and what IP each one currently has, rather than maintaining a
# manual name->IP list: nothing to update here as guests are added,
# removed, renamed, or just get a new DHCP lease.
#
# ssh-copy-id installs the key from above on each guest using its normal
# login password (typed interactively): standard, boring, and it needs
# nothing from this repo or from vm-setup.sh. It's also already
# idempotent: once a guest has the key, ssh-copy-id authenticates with it
# directly and skips re-adding it, no password needed on later runs.
# accept-new avoids an unexpected host-key prompt on a guest's first-ever
# connection; a rejected or unreachable guest only warns, so one bad guest
# can't stop the others or the rest of this script.
if guests_output="$(enumerate_guests)"; then
  ssh_config_block="$(mktemp)"
  printf '%s\n' "$guests_output" \
    | while IFS=' ' read -r vm_name vm_ip; do
        [ -n "$vm_name" ] || continue
        cat <<HOSTBLOCK >> "$ssh_config_block"
Host $vm_name
    HostName $vm_ip
    User $VM_USER
    IdentityFile ~/.ssh/id_ed25519
    IdentitiesOnly yes

HOSTBLOCK
        if ! ssh-copy-id -i "$HOME/.ssh/id_ed25519.pub" \
             -o StrictHostKeyChecking=accept-new "$VM_USER@$vm_ip"; then
          echo "WARNING: couldn't copy the host's SSH key to $vm_name ($vm_ip); 'ssh $vm_name' will need a password until this succeeds." >&2
        fi
      done
  install_managed_block "$ssh_config_block" "$HOME/.ssh/config"
  chmod 600 "$HOME/.ssh/config"
  rm -f "$ssh_config_block"
else
  echo "WARNING: couldn't enumerate guests (utmctl missing, or 'utmctl list' failed); skipping ~/.ssh/config setup. Check UTMCTL in config.sh." >&2
fi

if ! confirmation_done battery; then
  cat <<EOF

== Power settings (System Settings > Battery) ==

These are GUI-only toggles with no reliable scriptable equivalent, so set
them by hand if you haven't already:

  1. Options > enable "Prevent automatic sleeping on power adapter when the
     display is off".
  2. Charging > (i) > ensure "Optimized Battery Charging" is enabled.
  3. Energy Mode > On power adapter > switch to "High power".
  4. System Settings > General > Software Update > (i) next to Automatic
     Updates > toggle OFF "Install macOS updates" (you still want the other
     automatic-update options on; this just avoids an update rebooting you
     mid-work).

Also: keep the case open, and the back of the laptop raised if practical,
for airflow.

EOF
  confirm_once battery
fi

echo "== Configuring git niceties =="
configure_git_niceties

echo "== Building the Python venv (manage-models.py needs PyYAML) =="
# Idempotent: skip when the venv already imports yaml. Stock macOS
# python3 has no PyYAML, so the first run needs a network for pip.
if ! "$MODELS_PY" -c 'import yaml' >/dev/null 2>&1; then
  if ! python3 -m venv "$SCRIPT_DIR/.venv" ||
    ! "$MODELS_PY" -m pip install --quiet --disable-pip-version-check 'pyyaml>=6'; then
    die "couldn't build the Python venv at $SCRIPT_DIR/.venv (needs python3 and a network for pip)."
  fi
fi

for part in secrets engine; do
  if has_part "$part"; then
    # shellcheck source=/dev/null # ci.sh checks each part on its own.
    . "$SCRIPT_DIR/host-parts/$part.sh"
  fi
done

echo "== host-setup.sh done =="
