# shellcheck shell=sh
# common.sh: functions host-setup.sh (macOS) and vm-setup.sh (Ubuntu)
# share, so it's POSIX sh. Source it after config.sh. The Mac's own
# (Keychain and utmctl) are in host-backend.sh.

# macos_only NAME, linux_only NAME: stop, naming script NAME, unless
# this is that kind of machine.
macos_only() {
  [ "$(uname -s)" = "Darwin" ] ||
    die "$1 is for the macOS host only (this machine reports '$(uname -s)')."
}

linux_only() {
  [ "$(uname -s)" = "Linux" ] ||
    die "$1 is for the Ubuntu VMs only (this machine reports '$(uname -s)')."
}

# die MESSAGE: print "ERROR: MESSAGE" and exit.
die() {
  echo "ERROR: $1" >&2
  exit 1
}

# retry SECONDS COMMAND...: run COMMAND once a second until it
# succeeds, failing after SECONDS more tries.
retry() {
  n="$1"
  shift
  until "$@"; do
    [ "$n" -gt 0 ] || return 1
    sleep 1
    n=$((n - 1))
  done
}

# render_template TEMPLATE DEST NAME=VALUE...: write TEMPLATE to DEST
# with each "@@NAME@@" replaced by VALUE.
render_template() {
  template="$1"
  dest="$2"
  shift 2
  sed_script=""
  for pair in "$@"; do
    # Escape backslash, our '|' delimiter, and '&' (special in sed replacements).
    escaped=$(printf '%s' "${pair#*=}" | sed -e 's/[\&|]/\\&/g')
    sed_script="${sed_script}s|@@${pair%%=*}@@|${escaped}|g
"
  done
  sed -e "$sed_script" "$template" > "$dest"
}

# install_managed_block BLOCK FILE: put the contents of file BLOCK in
# FILE between our markers, replacing what's there, and leaving the rest
# of FILE alone.
install_managed_block() {
  block_file="$1"
  target="$2"
  begin_marker="# >>> bulkhead >>>"
  end_marker="# <<< bulkhead <<<"
  touch "$target"
  tmp="$(mktemp)"
  awk -v begin="$begin_marker" -v end="$end_marker" '
    $0 == begin { skip = 1; next }
    $0 == end   { skip = 0; next }
    !skip       { print }
  ' "$target" > "$tmp"
  {
    cat "$tmp"
    echo "$begin_marker"
    cat "$block_file"
    echo "$end_marker"
  } > "$tmp.new"
  # Leave the file alone when nothing changes.
  cmp -s "$tmp.new" "$target" || cat "$tmp.new" > "$target"
  rm -f "$tmp" "$tmp.new"
}

# _mtime FILE: FILE's modification time, in seconds (GNU or BSD stat).
_mtime() {
  stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"
}

# install_unless_locally_newer SRC DEST: copy SRC to DEST, unless DEST
# differs and is newer (you edited the installed copy): then say how to
# copy it back into the repo instead.
install_unless_locally_newer() {
  src="$1"
  dest="$2"
  if [ -f "$dest" ] && ! cmp -s "$src" "$dest"; then
    if [ "$(_mtime "$dest")" -gt "$(_mtime "$src")" ]; then
      echo "WARNING: $dest is newer than $src and differs; leaving it alone." >&2
      echo "  To pull those changes back into the repo, run:" >&2
      echo "  cp \"$dest\" \"$src\"" >&2
      return 0
    fi
  fi
  cp "$src" "$dest"
}

# Answers kept in confirmations/ (one file per NAME, ignored by git),
# so each machine asks its own questions once.

# confirmation_done NAME: whether NAME, a manual step we can't check
# (e.g., a System Settings switch), was confirmed done.
confirmation_done() {
  [ -f "$SCRIPT_DIR/confirmations/$1" ]
}

# mark_confirmed NAME: record that NAME is done.
mark_confirmed() {
  mkdir -p "$SCRIPT_DIR/confirmations"
  touch "$SCRIPT_DIR/confirmations/$1"
}

# answered_yes QUESTION: ask QUESTION [y/N]; true only for yes.
answered_yes() {
  printf '%s [y/N] ' "$1"
  read -r ay_answer
  case "$ay_answer" in y | Y | yes | YES) return 0 ;; esac
  return 1
}

# confirm_once NAME: after you've been told how to do NAME, ask whether
# it's done, and if so, mark it (so we stop asking).
confirm_once() {
  if answered_yes "Confirmed these are set, so stop asking?"; then
    mark_confirmed "$1"
  fi
}

# ask_once NAME QUESTION: ask QUESTION once ever, remembering the answer
# (yes or no) as NAME; true if it's yes. Delete confirmations/NAME to be
# asked again.
ask_once() {
  ao_flag="$SCRIPT_DIR/confirmations/$1"
  if [ ! -f "$ao_flag" ]; then
    mkdir -p "$SCRIPT_DIR/confirmations"
    ao_answer=no
    ! answered_yes "$2" || ao_answer=yes
    echo "$ao_answer" > "$ao_flag"
  fi
  [ "$(cat "$ao_flag")" = yes ]
}

# Usage: cooling_cutoff
# Prints the time INFER_COOLING_DAYS ago (UTC) as YYYY-MM-DDTHH:MM:SSZ,
# or dies if INFER_COOLING_DAYS isn't a number of days. Releases and
# model updates newer than this are too new to install. Works with
# macOS's date and GNU date. Run it as x="$(cooling_cutoff)" under set
# -e, so its death stops the caller too.
cooling_cutoff() {
  case "$INFER_COOLING_DAYS" in
    "" | *[!0-9]*) die "config.sh's INFER_COOLING_DAYS isn't a number of days." ;;
  esac
  date -u -v-"${INFER_COOLING_DAYS}"d +%Y-%m-%dT%H:%M:%SZ 2>/dev/null ||
    date -u -d "$INFER_COOLING_DAYS days ago" +%Y-%m-%dT%H:%M:%SZ
}

# sha256_file FILE: print FILE's SHA-256. sha256sum where it exists
# (Linux), shasum otherwise (macOS, whose shasum ships with perl).
sha256_file() {
  if command -v sha256sum > /dev/null 2>&1; then
    sha256sum "$1" | cut -d ' ' -f 1
  else
    shasum -a 256 "$1" | cut -d ' ' -f 1
  fi
}

# The release helpers below (github_api through fetch_asset) choose and
# download a GitHub project's release the way config.sh's
# INFER_COOLING_DAYS, *_MIN, and *_PIN settings describe. Before using
# them, set release_tmp (a scratch directory they may fill) and
# cooling_cutoff="$(cooling_cutoff)".
# github_api PATH: get PATH under a repository from GitHub's REST API.
# Unauthenticated, which allows 60 requests an hour; this makes a few.
github_api() {
  curl -fsSL -H 'Accept: application/vnd.github+json' "https://api.github.com/repos/$1"
}
# version_older A B: true if release tag A (vX.Y.Z or vN) is older than B.
version_older() {
  jq -en --arg a "$1" --arg b "$2" \
    'def v: ltrimstr("v") | split(".") | map(tonumber); ($a | v) < ($b | v)' >/dev/null
}
# cooled_release REPO TAG_REGEX [FILE...]: print the tag of the newest
# release (not a draft or prerelease) whose tag matches TAG_REGEX (which
# starts with ^v if the tags do), that's at least INFER_COOLING_DAYS old, and that
# has each release file FILE unreplaced (see asset_replaced); or nothing
# if none of the 20 newest matching tags is. In a FILE, @VERSION@ stands
# for the tag without its "v". It says which releases it skips for their
# files, since then it picks an older release than you might expect. It
# lists the tags, then gets their releases one at a time, newest first.
# Listing releases instead is far slower: llama.cpp publishes a
# prerelease for nearly every commit, so each page of 100 releases is
# about 8 MB and took 2 minutes (2026-10-19).
# shellcheck disable=SC2154 # Callers set release_tmp and cooling_cutoff.
cooled_release() {
  cr_repo="$1"
  cr_regex="$2"
  shift 2
  # List only the tags starting with "v" when those are all we want.
  case "$cr_regex" in '^v'*) cr_prefix=v ;; *) cr_prefix="" ;; esac
  github_api "$cr_repo/git/matching-refs/tags/$cr_prefix" > "$release_tmp/tags.json" || return 1
  tags="$(jq -r --arg re "$cr_regex" '
    [.[].ref | ltrimstr("refs/tags/") | select(test($re))]
    | sort_by(ltrimstr("v") | split(".") | map(tonumber)) | reverse | .[:20][]' \
    "$release_tmp/tags.json")" || return 1
  for tag in $tags; do
    code="$(curl -sSL -o "$release_tmp/release.json" -w '%{http_code}' \
      -H 'Accept: application/vnd.github+json' \
      "https://api.github.com/repos/$cr_repo/releases/tags/$tag")" || return 1
    case "$code" in
      200) ;;
      404) continue ;; # A tag without a release.
      *) return 1 ;;
    esac
    jq -e --arg cutoff "$cooling_cutoff" \
      '((.draft or .prerelease) | not) and .published_at <= $cutoff' \
      "$release_tmp/release.json" >/dev/null || continue
    cr_usable=yes
    for cr_file in "$@"; do
      cr_file="$(printf '%s\n' "$cr_file" | sed "s/@VERSION@/${tag#v}/g")"
      if ! jq -e --arg n "$cr_file" 'any(.assets[]; .name == $n)' \
          "$release_tmp/release.json" >/dev/null; then
        echo "Skipping $cr_repo $tag: it has no $cr_file." >&2
        cr_usable=no
        break
      fi
      cr_replaced="$(asset_replaced "$release_tmp/release.json" "$cr_file")"
      if [ -n "$cr_replaced" ]; then
        echo "Skipping $cr_repo $tag: its $cr_file was replaced at $cr_replaced, after the release was published; we'll accept it once it's gone unchanged for $INFER_COOLING_DAYS days." >&2
        cr_usable=no
        break
      fi
    done
    if [ "$cr_usable" = yes ]; then
      echo "$tag"
      return 0
    fi
  done
}
# pick_release REPO TAG_REGEX MIN PIN [FILE...]: print the release tag to
# install: the newest one that's old enough and has each FILE unreplaced
# (see cooled_release), but not one older than MIN; or PIN, if set.
pick_release() {
  pr_repo="$1"
  pr_regex="$2"
  pr_min="$3"
  pr_pin="$4"
  shift 4
  if cooled="$(cooled_release "$pr_repo" "$pr_regex" "$@")"; then
    if [ -z "$cooled" ] || { [ -n "$pr_min" ] && version_older "$cooled" "$pr_min"; }; then
      cooled="$pr_min"
    fi
  else
    # Can't reach GitHub; a pin needs it only to install.
    [ -n "$pr_pin" ] || return 1
    cooled=""
  fi
  if [ -n "$pr_pin" ]; then
    echo "WARNING: $pr_repo is pinned to $pr_pin${cooled:+ (without it, the choice would be $cooled)}. Clear the pin in config.sh when you can." >&2
    echo "$pr_pin"
  else
    [ -n "$cooled" ] || return 1
    echo "$cooled"
  fi
}
# asset_replaced RELEASE_JSON NAME: print when release file NAME, in the
# release GitHub describes in file RELEASE_JSON, was last changed, if
# that's too recent to trust; otherwise print nothing. Anyone with write
# access to the repository (or a stolen token) can replace a release's
# files at any time, and GitHub computes its published SHA-256 from
# whatever file is there now. So an old release doesn't mean an old
# file, and the cooling period alone wouldn't stop a file swapped in
# yesterday. We trust a file only if it was last changed within an hour
# of its release's publication (the normal upload), or hasn't changed
# for the whole cooling period. A rerun of a project's release workflow
# also replaces files (e.g., goose v1.62.0's, 3 days after release), so
# this mostly skips harmless rebuilds, but we can't tell those apart.
asset_replaced() {
  jq -r --arg n "$2" --arg cutoff "$cooling_cutoff" '
    (.published_at | fromdateiso8601 + 3600 | todateiso8601) as $upload_window
    | .assets[] | select(.name == $n) | .updated_at
    | if . <= $upload_window or . <= $cutoff then empty else . end' "$1"
}
# fetch_asset REPO TAG NAME: download release TAG's file NAME into
# $release_tmp, checked against the SHA-256 GitHub publishes for it.
fetch_asset() {
  github_api "$1/releases/tags/$2" > "$release_tmp/release.json" || return 1
  sha256="$(jq -r --arg n "$3" '.assets[] | select(.name == $n) | .digest // empty' "$release_tmp/release.json")"
  case "$sha256" in
    sha256:*) sha256="${sha256#sha256:}" ;;
    *)
      echo "ERROR: GitHub lists no SHA-256 for $3 in $1 $2." >&2
      return 1
      ;;
  esac
  # Check again, even if cooled_release did: a pin or MIN skips that
  # check, and the file can change in between (see asset_replaced).
  replaced="$(asset_replaced "$release_tmp/release.json" "$3")"
  if [ -n "$replaced" ]; then
    echo "ERROR: $3 in $1 $2 was replaced at $replaced, after its release was published; not using it." >&2
    return 1
  fi
  curl -fsSL -o "$release_tmp/$3" "https://github.com/$1/releases/download/$2/$3" || return 1
  if [ "$(sha256_file "$release_tmp/$3")" != "$sha256" ]; then
    rm -f "${release_tmp:?}/${3:?}"
    echo "ERROR: $3 from $1 $2 doesn't match its SHA-256." >&2
    return 1
  fi
}
# install_root_tree SRC DEST: copy directory SRC to DEST, owned by
# root and group 0 (Linux's root, macOS's wheel), writable only by root, with no setuid or setgid bits, so no
# agent can change it. It's copied beside the old one, then swapped in,
# so a failure leaves the old one working.
install_root_tree() {
  sudo rm -rf "${2:?}.new"
  sudo cp -R "$1" "$2.new"
  sudo chown -R root:0 "$2.new"
  sudo chmod -R go-w,u-s,g-s "$2.new"
  sudo rm -rf "$2"
  sudo mv "$2.new" "$2"
}
# Usage: archive_names_ok < NAMES
# Fails, naming each one, if any archive member name on stdin (e.g.,
# from "tar tzf") is absolute or has a ".." component, so it could unpack
# outside its directory. tar and unzip strip or refuse such names
# themselves; this keeps us from depending on which tar or unzip it is.
archive_names_ok() {
  awk '/^\// || /(^|\/)\.\.(\/|$)/ {
      print "  unsafe name: " $0 > "/dev/stderr"
      bad = 1
    }
    END { exit bad }'
}

# Usage: unpacked_tree_ok DIR
# Fails, naming each one, unless everything in DIR (an unpacked release)
# is a directory, a regular file with one link, or a symlink to a name
# in its own directory (e.g., llama.cpp's "libllama.dylib ->
# libllama.0.dylib"). So no link in DIR reaches outside it, and copying
# DIR into a root-owned place with "cp -R" (which copies symlinks as
# they are) can't leave a link to a file you could change.
unpacked_tree_ok() {
  bad="$(
    find "$1" \( -type f -links +1 \) -print -o \( ! -type f ! -type d ! -type l \) -print &&
      find "$1" -type l -exec sh -c '
        for l do
          case "$(readlink "$l")" in "" | . | .. | */*) echo "$l" ;; esac
        done' sh {} +
  )" || return 1
  [ -z "$bad" ] && return 0
  printf '%s\n' "$bad" | sed 's/^/  unsafe file: /' >&2
  return 1
}

# unpack_checked ARCHIVE DIR [TAR-OPTION...]: unpack ARCHIVE (a zip, or
# a tarball tar can read) into DIR, which mustn't exist yet, passing
# TAR-OPTIONs to tar (e.g., a member to unpack). Fails, saying why, if
# ARCHIVE has a name that could unpack outside DIR (archive_names_ok) or
# contents that could reach outside it (unpacked_tree_ok).
unpack_checked() {
  uc_archive="$1" uc_dir="$2"
  shift 2
  case "$uc_archive" in
    *.zip) unzip -Z1 "$uc_archive" ;;
    *) tar tf "$uc_archive" ;;
  esac > "$uc_dir.names" || { echo "ERROR: can't list $uc_archive." >&2; return 1; }
  uc_ok=true
  archive_names_ok < "$uc_dir.names" || uc_ok=false
  rm -f "$uc_dir.names"
  "$uc_ok" ||
    { echo "ERROR: $uc_archive has names that could unpack outside its directory." >&2; return 1; }
  mkdir "$uc_dir"
  case "$uc_archive" in
    *.zip) unzip -q "$uc_archive" -d "$uc_dir" ;;
    *) tar xf "$uc_archive" -C "$uc_dir" "$@" ;;
  esac || { echo "ERROR: can't unpack $uc_archive." >&2; return 1; }
  unpacked_tree_ok "$uc_dir" ||
    { echo "ERROR: $uc_archive has links or special files that could reach outside it." >&2; return 1; }
}

# Usage: infer_engine_answers <api-key>
# True if the local AI engine (llama-swap) answers on INFER_PORT with
# <api-key>. On a VM, that's through its tunnel. The key reaches curl
# on its stdin, not its command line, which any process here can read.
infer_engine_answers() {
  printf 'Authorization: Bearer %s\n' "$1" |
    curl -sf -m 2 -H @- "http://127.0.0.1:$INFER_PORT/v1/models" >/dev/null
}

# git_config_set KEY VALUE: set a global git config value only if it
# differs, since every "git config --global" write replaces ~/.gitconfig
# (a new inode), which breaks sandboxes that granted the old file.
git_config_set() {
  [ "$(git config --global --get "$1" || true)" = "$2" ] ||
    git config --global "$1" "$2"
}

# install_if_changed NEW DEST: replace DEST with NEW, unless they're the
# same (then just remove NEW); true if DEST changed.
install_if_changed() {
  if [ -f "$2" ] && cmp -s "$1" "$2"; then
    rm -f "$1"
    return 1
  fi
  mv "$1" "$2"
}

# has_part NAME: whether config.sh's PARTS lists NAME.
has_part() {
  case " $PARTS " in
    *" $1 "*) ;;
    *) return 1 ;;
  esac
}

# Sets the git config values that make git pleasant to use day-to-day.
# GIT_USER_NAME/GIT_USER_EMAIL come from config.sh (if set); the rest are fixed
# defaults worth having everywhere (fsck on transfer/fetch catches repo
# corruption early, autosetupremote saves a step on first push of a branch).
configure_git_niceties() {
  [ -z "$GIT_USER_NAME" ] || git_config_set user.name "$GIT_USER_NAME"
  [ -z "$GIT_USER_EMAIL" ] || git_config_set user.email "$GIT_USER_EMAIL"
  git_config_set init.defaultbranch main
  git_config_set push.autosetupremote true
  git_config_set transfer.fsckobjects true
  git_config_set fetch.fsckobjects true
}
