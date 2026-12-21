# shellcheck shell=sh disable=SC2034 # This file only sets variables, for the scripts that source it.
# people/dwheeler/config.sh: David A. Wheeler's settings. To use them,
# on the Mac and on each VM: ln -s people/dwheeler/config.sh config.local.sh

GIT_USER_NAME="David A. Wheeler"
# Make email weird to counter naive spammers
GIT_USER_EMAIL="dwheeler"'@'"dwheeler.com"
VM_USER="dwheeler"
HEROKU_API_KEY_VM="lftux"
AGENTS_MD="$SCRIPT_DIR/people/dwheeler/AGENTS.md"
PARTS="$PARTS goose-gui prose-style speech"
