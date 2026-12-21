# shellcheck shell=sh disable=SC2154 # vm-setup.sh sets the variables.
# vm-parts/goose.sh: goose, and (if PARTS lists goose-gui) its
# desktop app. Checking a release needs the secrets part. vm-setup.sh
# sources it, if PARTS lists goose.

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
# The .tar.gz, not the .tar.bz2: same binary, also attested, and it
# unpacks in about 1 second instead of 9 (measured 2026-11-24).
goose_file="goose-$(uname -m)-unknown-linux-gnu.tar.gz"
# The desktop app's file (below), with @VERSION@ for the release's.
desktop_pattern="goose_@VERSION@_$(dpkg --print-architecture).deb"
goose_have="$(/usr/local/bin/goose --version 2> /dev/null | tr -d ' ')" || goose_have=""
goose_have="${goose_have:+v$goose_have}"
# TRANSITION(2026-12-20): GOOSE_DESKTOP, then GOOSE_GUI, is now
# PARTS's goose-gui; honor a config.local.sh that still sets either.
if [ "${GOOSE_GUI:-${GOOSE_DESKTOP:-}}" = yes ]; then
  echo "NOTE: config.local.sh sets GOOSE_GUI (or GOOSE_DESKTOP); add goose-gui to PARTS instead." >&2
  PARTS="$PARTS goose-gui"
fi
if has_part goose-gui; then
  set -- "$goose_file" "$desktop_pattern"
else
  set -- "$goose_file"
fi
goose_tag="$(release_or_keep goose "$goose_have" aaif-goose/goose '^v[0-9]+\.[0-9]+\.[0-9]+$' "$GOOSE_MIN" "$GOOSE_PIN" "$@")"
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
if ! has_part goose-gui; then
  if [ -e "$desktop_dir" ]; then
    echo "Removing goose's desktop app (PARTS doesn't list goose-gui)..."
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
! has_part goose-gui ||
  echo "Or, from a terminal on your desktop, in a workspace: compart goose-gui"
