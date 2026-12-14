#!/bin/sh
# uninstall.sh: undo what install.sh did, for you. Run it outside every
# sandbox, as yourself; it uses sudo for the system part. Other users'
# own parts (their nono profiles and git settings) stay; each runs this
# too, or compart's commands are gone but their git still points at
# compart's hooks.
#
# It removes compart's files (/usr/local/lib/compart, and its commands
# in /usr/local/bin); compart's nono profiles, if unchanged, putting
# back any of yours that install.sh replaced (NAME.json.before-compart);
# git's global core.hooksPath, if it's compart's; and git's safety
# settings. It leaves your data and your site's files, and says where
# they are, for you to keep or delete.
#
# Usage: ./uninstall.sh
set -eu

src="$(cd "$(dirname "$0")" && pwd -P)"
dest=/usr/local/lib/compart

# nono's profiles: remove each that's still the same as compart's (this
# copy's, or the installed one's), then put back yours.
profiles="$HOME/.config/nono/profiles"
for f in "$src"/profiles/*.json; do
  to="$profiles/${f##*/}"
  if [ -f "$to" ]; then
    if cmp -s "$to" "$f" || cmp -s "$to" "$dest/profiles/${f##*/}"; then
      rm -f "$to"
    else
      echo "uninstall.sh: WARNING: $to differs from compart's; leaving it alone." >&2
      continue
    fi
  fi
  if [ -f "$to.before-compart" ]; then
    mv "$to.before-compart" "$to"
    echo "uninstall.sh: put back your $to." >&2
  fi
done

hooks="$(git config --global --get core.hooksPath || :)"
[ "$hooks" != "$dest/git-hooks" ] || git config --global --unset core.hooksPath
rm -f "${XDG_CONFIG_HOME:-$HOME/.config}/environment.d/50-compart-git-safety.conf"

for l in /usr/local/bin/*; do
  [ -L "$l" ] || continue
  case "$(readlink "$l")" in "$dest"/bin/*) sudo rm -f "$l" ;; esac
done
sudo rm -rf "$dest" "$dest.new" "$dest.old"

cat >&2 << EOF
uninstall.sh: compart is uninstalled. Log in again, so git's safety
  settings leave your environment. These are yours to keep or delete:
  - each workspace's dossier (~/projects/*.dossier, ~/sensitive/*.dossier,
    and ~/.local/state/compart/dossiers), with its logs, snapshots, and
    harnesses' state (e.g., Claude's transcripts);
  - ~/.local/state/compart (also Claude's shared login) and
    ~/.config/compart (the git hooks you approved);
  - your site's files, in /usr/local/etc/compart;
  - the line in ~/.profile that reads git's safety settings, if you
    added it;
  - nono's packs (see nono pull).
EOF
