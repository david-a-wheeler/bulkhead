#!/bin/sh
# infer-start.sh: start the local AI engine, after stopping any backend
# an earlier run of it left behind. The engine's launchd daemon
# (infer.template.plist) runs this as _infer, outside the sandbox, with
# the command that starts llama-swap in its sandbox as its arguments;
# host-setup.sh installs it root-owned.
#
# llama-swap starts each backend (llama-server or sd-server) in its own
# process group. So if launchd kills llama-swap before llama-swap stops
# its backend (e.g., it's slow to stop, or it's killed outright), launchd
# doesn't kill the backend, which keeps running as an orphan (its parent
# becomes launchd, PID 1). It still holds the model's memory and its
# port, so the next llama-swap can't start that backend. Before
# llama-swap starts, no backend of ours should be running, so any orphan
# is left over. Each one gets SIGTERM and some time to exit (freeing a
# big model's memory can take a while), then SIGKILL.
#
# What it stopped goes to the system log, e.g.:
#   log show --last 1d --predicate 'eventMessage CONTAINS "infer-start"'
#
# Usage: infer-start.sh COMMAND...
set -u

uid="$(id -u)"
# leftovers: print the PID of each orphaned backend running as us.
leftovers() {
  pgrep -P 1 -U "$uid" -x llama-server
  pgrep -P 1 -U "$uid" -x sd-server
}
# wait_for_none SECONDS: wait until no orphaned backend remains, up to
# SECONDS; false if one still does.
wait_for_none() {
  n="$1"
  while [ -n "$(leftovers)" ]; do
    [ "$n" -gt 0 ] || return 1
    sleep 1
    n=$((n - 1))
  done
}

pids="$(leftovers | tr '\n' ' ')"
if [ -n "$pids" ]; then
  logger -t infer-start "stopping backends left over from an earlier engine: $pids"
  # shellcheck disable=SC2086
  kill $pids 2>/dev/null
  if ! wait_for_none 20; then
    pids="$(leftovers | tr '\n' ' ')"
    logger -t infer-start "killing backends that didn't stop in 20 seconds: $pids"
    # shellcheck disable=SC2086
    kill -9 $pids 2>/dev/null
    wait_for_none 10 ||
      logger -t infer-start "backends still running; starting the engine anyway: $(leftovers | tr '\n' ' ')"
  fi
fi
exec "$@"
