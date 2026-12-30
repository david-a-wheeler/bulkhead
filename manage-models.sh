#!/bin/sh
# manage-models.sh: manage this host's local AI model list. The work is
# in manage_models.py; this runs it under the venv host-setup.sh builds
# (stock macOS python3 has no PyYAML), falling back to a system python3
# that already has it (the Linux hosts and ci.sh do). Run it with no
# arguments for the commands, or ./manage-models.sh COMMAND --help.
#
# Usage:
#   ./manage-models.sh COMMAND [ARG...]
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/config.sh"

PY="$MODELS_PY"
if [ ! -x "$PY" ]; then
  PY="$(command -v python3 || true)"
  # No venv yet (run ./host-setup.sh); the system python3 may lack PyYAML.
  if [ -z "$PY" ] || ! "$PY" -c 'import yaml' >/dev/null 2>&1; then
    echo "ERROR: no Python with PyYAML found; run ./host-setup.sh first (it builds the venv)." >&2
    exit 1
  fi
fi
# manage_models.py reads these from the environment; config.sh set them.
export MODELS_DIR INFER_COOLING_DAYS INFER_CACHE_RAM
exec "$PY" "$SCRIPT_DIR/manage_models.py" "$@"