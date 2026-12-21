# shellcheck shell=sh disable=SC2154 # vm-setup.sh sets the variables.
# vm-parts/more-agents.sh: Gemini CLI and Antigravity, each if you
# want it (we ask once). vm-setup.sh sources it, if PARTS lists
# more-agents.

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
  agy_tag="$(release_or_keep agy "$agy_have" google-antigravity/antigravity-cli '^[0-9]+\.[0-9]+\.[0-9]+$' "$AGY_MIN" "$AGY_PIN" "$agy_file")"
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
