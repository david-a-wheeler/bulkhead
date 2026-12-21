# shellcheck shell=sh disable=SC2034 # This file only sets variables, for the scripts that source it.
# people/dwheeler/config.sh: David A. Wheeler's settings. To use them,
# put this line in config.local.sh (on the Mac and on each VM):
#   . "$SCRIPT_DIR/people/dwheeler/config.sh"

GIT_USER_NAME="David A. Wheeler"
# Make email weird to counter naive spammers
GIT_USER_EMAIL="dwheeler"'@'"dwheeler.com"
VM_USER="dwheeler"
HEROKU_API_KEY_VM="lftux"
AGENTS_MD="$SCRIPT_DIR/people/dwheeler/AGENTS.md"
PROSE_STYLE="yes"
SPEECH="yes"
GOOSE_GUI="yes"
