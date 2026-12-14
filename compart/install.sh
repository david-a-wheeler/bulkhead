#!/bin/sh
# install.sh: install compart, or update it, for you. Safe to re-run.
# Run it outside every sandbox, as yourself; it uses sudo for the
# system part.
#
# compart's own files go in /usr/local/lib/compart, owned by root, since
# no agent may change the code that confines it, with its commands
# linked from /usr/local/bin. Your site's own harnesses and env.sh go in
# /usr/local/etc/compart (see harnesses/README); this doesn't touch
# them. Then, as you, it installs compart's nono profiles (in
# ~/.config/nono/profiles; "default" is the one every nono pack
# extends), points git's global core.hooksPath at compart's hooks, and
# writes git's safety settings
# (~/.config/environment.d/50-compart-git-safety.conf; see
# lib/make-git-safety-env), which take effect at your next login.
# README.md, "What install changes", says why; uninstall.sh undoes it.
#
# It needs nono, bwrap (bubblewrap), pasta (passt), jq, git, python3,
# and flock; and weston, for GUI programs. It warns about any missing.
#
# Usage: ./install.sh
set -eu

src="$(cd "$(dirname "$0")" && pwd -P)"
dest=/usr/local/lib/compart

for c in nono bwrap pasta jq git python3 flock weston; do
  command -v "$c" > /dev/null || echo "install.sh: WARNING: no $c; compart needs it (see README.md)." >&2
done
# compart relies on details of nono that change (see README.md).
nono_version="$(nono --version 2> /dev/null | awk '{ print $2 }')" || :
[ -z "$nono_version" ] || [ "$(printf '0.83\n%s\n' "$nono_version" | sort -V | head -n 1)" = 0.83 ] ||
  echo "install.sh: WARNING: compart needs nono 0.83 or later, not $nono_version." >&2

# nono's profiles. A profile you've changed since (it's newer, and
# differs) stays, with a warning. The first time we replace one of
# yours (e.g., your own nono "default"), we keep it as
# NAME.json.before-compart, which uninstall.sh puts back.
mkdir -p "$HOME/.config/nono/profiles"
for f in "$src"/profiles/*.json; do
  to="$HOME/.config/nono/profiles/${f##*/}"
  cmp -s "$f" "$to" && continue
  if [ -f "$to" ] && [ "$to" -nt "$f" ]; then
    echo "install.sh: WARNING: $to is newer than $f and differs; leaving it alone." >&2
    continue
  fi
  if [ -f "$to" ] && [ ! -e "$to.before-compart" ] && ! cmp -s "$to" "$dest/profiles/${f##*/}"; then
    # Not compart's older copy, which $dest (not yet updated) holds.
    cp -p "$to" "$to.before-compart"
    echo "install.sh: replaced your $to, keeping it as $to.before-compart." >&2
  fi
  cp "$f" "$to"
done

# compart's files, replaced as a whole, so nothing old lingers.
new="$dest.new"
sudo rm -rf "$new"
sudo install -d -m 755 "$new" "$new/bin" "$new/lib" "$new/harnesses" "$new/profiles" "$new/git-hooks"
sudo install -m 755 "$src"/bin/* "$new/bin/"
sudo install -m 755 "$src/lib/new-session-keyring" "$src/lib/git-hook-passthrough" \
  "$src/lib/make-git-safety-env" "$new/lib/"
sudo install -m 644 "$src/lib/compartment-paths" "$src/lib/workspace-forbidden" \
  "$src/lib/netns-resolv.conf" "$src/lib/git-config-entries.awk" \
  "$src/lib/git-config-risks" "$src/lib/snapshot-feed.py" "$new/lib/"
sudo install -m 644 "$src"/harnesses/* "$new/harnesses/"
sudo install -m 644 "$src"/profiles/*.json "$new/profiles/"
# Each client-side hook name runs the passthrough (see
# lib/git-hook-passthrough). reference-transaction is left out, since
# a hook there would run on every ref update.
for hook in applypatch-msg pre-applypatch post-applypatch pre-commit \
  pre-merge-commit prepare-commit-msg commit-msg post-commit pre-rebase \
  post-checkout post-merge pre-push post-rewrite pre-auto-gc \
  sendemail-validate; do
  sudo ln -s ../lib/git-hook-passthrough "$new/git-hooks/$hook"
done
sudo rm -rf "$dest.old"
[ ! -e "$dest" ] || sudo mv "$dest" "$dest.old"
sudo mv "$new" "$dest"
sudo rm -rf "$dest.old"
for f in "$dest"/bin/*; do
  sudo ln -sfn "$f" "/usr/local/bin/${f##*/}"
done

# git's hooks: a global core.hooksPath disables every repository's own
# .git/hooks, so a planted one can't run (see lib/git-hook-passthrough).
hooks="$(git config --global --get core.hooksPath || :)"
if [ -z "$hooks" ]; then
  git config --global core.hooksPath "$dest/git-hooks"
elif [ "$hooks" != "$dest/git-hooks" ]; then
  echo "install.sh: WARNING: git's global core.hooksPath is already $hooks; leaving it, so a repository's hooks still run without your approval." >&2
fi

# git's safety settings, from your settings now (so re-run this after
# you change them).
envd="${XDG_CONFIG_HOME:-$HOME/.config}/environment.d"
mkdir -p "$envd"
safety="$envd/50-compart-git-safety.conf"
"$dest/lib/make-git-safety-env" > "$safety.new"
if cmp -s "$safety.new" "$safety"; then
  rm -f "$safety.new"
else
  mv "$safety.new" "$safety"
  echo "install.sh: updated $safety; log in again to use it everywhere (and have ~/.profile read it, for ssh logins; see README.md)."
fi

orphans="$("$dest/bin/compart-workspace" orphans)"
if [ -n "$orphans" ]; then
  cat >&2 << EOF
install.sh: WARNING: these dossiers' workspaces are gone:
$orphans
  Each holds a workspace's logs and harness state (e.g., Claude's
  transcripts and memory). If you moved the workspace, move its dossier
  with mv (see compartments.md, "Moving a workspace"); if you deleted
  it, delete the dossier.
EOF
fi
echo "install.sh: compart is installed in $dest."
