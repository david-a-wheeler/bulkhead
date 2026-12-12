#!/bin/sh
# ci.sh: runs every check this repo has (shellcheck, syntax checks, a
# couple of logic tests). Run it locally before committing; .github/
# workflows/ci.yml just calls this same script, so local and CI runs are
# always identical, never two checklists that can drift apart.
#
# Usage: ./ci.sh
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

# Your own git safety settings (make-git-safety-env) would beat the
# scratch git configs the tests below make.
unset GIT_CONFIG_COUNT

# shellcheck source=tests/report.sh
. "$SCRIPT_DIR/tests/report.sh"
report_begin ci.sh "$SCRIPT_DIR"
tmp="$(mktemp -d)"
# A failed run keeps its scratch files for you to examine.
trap 'report_on_exit; report_clean "${tmp:?}"' EXIT
fail=0
failed() {
  echo "FAILED: $1" >&2
  fail=$((fail + 1))
}
step_name=""
step() {
  step_name="$1"
  echo
  echo "== $1 =="
}

step "awk lint (gawk --posix --lint)"
# Each .awk program must parse, with no lint warnings, using only POSIX
# awk (macOS's awk runs them). A problem here stops ci.sh at once, since
# every later test that runs the program would fail less clearly. The
# --source rules come first, so gawk parses the program but runs none of
# it: BEGIN's exit skips input and the program's own BEGIN rules, and
# END's exit stops before the program's own END rules. (Not -o, which
# also parses without running: before 5.3, gawk crashes on --lint with
# -o for any program using "+".)
if command -v gawk > /dev/null; then
  for f in *.awk tests/*.awk; do
    [ -f "$f" ] || continue
    if ! out="$(gawk --posix --lint --source 'BEGIN { exit } END { exit }' -f "$f" < /dev/null 2>&1)" || [ -n "$out" ]; then
      printf '%s\n' "$out" >&2
      echo "FAILED: awk lint of $f (above); stopping." >&2
      exit 1
    fi
  done
else
  echo "Skipping the awk lint check: gawk isn't installed."
fi

# Plain scripts: no @@VAR@@ templating, safe to check as-is.
PLAIN_SCRIPTS="config.sh common.sh host-backend.sh host-models.sh host-install.sh host-setup.sh infer-check.sh infer-doctor.sh infer-start.sh manage-models.sh install-models.sh vm-setup.sh install-nono-deb.sh vm-piper-install.sh vm-speech-setup.sh speechd-piper compart claude-unsandboxed noclaude nopi my-gen-image host-secrets.sh infer-access.sh rotate-github-pat.sh rotate-heroku-key.sh anon-access heroku-session gh-session vm-git-helper check-prose-style.sh git-commit-msg git-hook-passthrough make-git-safety-env tests/test_git_safety_env.sh tests/sleep-test.sh tests/stand-in-curl.sh tests/agent-network-test.sh update-broad-profile.sh bulkhead-compartment bulkhead-workspace bulkhead-git-check bulkhead-snapshot bulkhead-grant-check bulkhead-copy-claude-history bulkhead-display bulkhead-display-copy tests/compartment-test.sh"

step "shellcheck (plain scripts)"
# shellcheck disable=SC2086
shellcheck -x $PLAIN_SCRIPTS || failed "$step_name"

step "dash -n (plain scripts)"
for f in $PLAIN_SCRIPTS; do
  dash -n "$f" || failed "$f"
done

step "rendering and checking templates"
. "$SCRIPT_DIR/config.sh"
. "$SCRIPT_DIR/common.sh"

# No shebang (sourced into ~/.bash_aliases, never run directly), so it
# needs an explicit "shellcheck -s bash" rather than joining
# PLAIN_SCRIPTS above, which relies on each file's own shebang for shell
# detection. (No comment line may start with the word "shellcheck", or
# that tool parses the line as a directive.)
dash -n vm-bash-aliases-block.sh || failed "vm-bash-aliases-block.sh (dash -n)"
bash -n vm-bash-aliases-block.sh || failed "vm-bash-aliases-block.sh (bash -n)"
shellcheck -x -s bash vm-bash-aliases-block.sh || failed "$step_name"

render_template secrets-client.template.py "$tmp/secrets-client" SECRETS_SERVER_PORT
render_template secrets-server.template.py "$tmp/secrets-server.py" \
  SECRETS_SERVER_PORT KEYCHAIN_PREFIX UTMCTL
for f in "$tmp/secrets-client" "$tmp/secrets-server.py" new-session-keyring tests/compartment-sweep.py extract-chat-template.py tests/check_llama_swap_config.py tests/make_tar_fixtures.py tests/net-probe.py snapshot-feed.py; do
  python3 -m py_compile "$f" || failed "$f (py_compile)"
done
# Inside a compartment (or nono), secrets-client refuses at once, saying
# so, and ~/.bash_aliases makes no session.
out="$(env BULKHEAD_COMPARTMENT=projects-x python3 "$tmp/secrets-client" --get GH_TOKEN 2>&1)" &&
  failed "secrets-client ran inside a compartment"
case "$out" in *"inside compartment projects-x"*) ;; *) failed "secrets-client's compartment refusal: $out" ;; esac
env -u BULKHEAD_COMPARTMENT NONO_CAP_FILE=x python3 "$tmp/secrets-client" --get GH_TOKEN 2>&1 |
  grep -q 'inside a nono sandbox' || failed "secrets-client's nono refusal"
[ -z "$(env BULKHEAD_COMPARTMENT=projects-x BULKHEAD_AUTH_SESSION=session_1 bash -c '. ./vm-bash-aliases-block.sh; printf %s "${BULKHEAD_AUTH_SESSION-}"')" ] ||
  failed "vm-bash-aliases-block.sh kept a session inside a compartment"
[ -n "$(env -u BULKHEAD_COMPARTMENT -u NONO_CAP_FILE -u BULKHEAD_AUTH_SESSION bash -c '. ./vm-bash-aliases-block.sh; printf %s "${BULKHEAD_AUTH_SESSION-}"')" ] ||
  failed "vm-bash-aliases-block.sh made no session outside a compartment"

render_template infer-models.template.sh "$tmp/infer-models" INFER_PORT
render_template infer-logs.template.sh "$tmp/infer-logs" INFER_PORT
render_template infer-watch-hook.template.sh "$tmp/infer-watch-hook" \
  INFER_PORT INFER_KEY_FILE INFER_LABEL INFER_LOW_POWER_BELOW INFER_LOW_POWER_UNTIL
for f in infer-models infer-logs infer-watch-hook; do
  { dash -n "$tmp/$f" && shellcheck "$tmp/$f"; } || failed "$f"
done
# An empty filter (e.g., after a crash during setup) says so.
: > "$tmp/empty"
sed "s|^FILTER=.*|FILTER=\"$tmp/empty\"|" "$tmp/infer-models" > "$tmp/infer-models-e"
echo '{"data": []}' | sh "$tmp/infer-models-e" --stdin 2>&1 | grep -q "infer-models.*empty; run ./vm-setup.sh" ||
  failed "infer-models with an empty filter"
INFER_LABEL=test.label MACOS_INFER_USER=_infer INFER_START=/s INFER_PROFILE=/p SWAP_BIN=/b INFER_CONFIG=/c
render_template infer.template.plist "$tmp/infer.plist" \
  INFER_LABEL MACOS_INFER_USER INFER_START INFER_PROFILE SWAP_BIN INFER_CONFIG INFER_PORT
INFER_TUNNEL_LABEL=test.tunnel INFER_TUNNEL_VM=testvm
render_template infer-tunnel.template.plist "$tmp/infer-tunnel.plist" \
  INFER_TUNNEL_LABEL INFER_TUNNEL_VM INFER_PORT
render_template infer-watch.template.plist "$tmp/infer-watch.plist" INFER_WATCH_LABEL HOME
for f in infer.plist infer-tunnel.plist infer-watch.plist; do
  { python3 -c 'import plistlib, sys; plistlib.load(open(sys.argv[1], "rb"))' "$tmp/$f" &&
    ! grep -q '@@' "$tmp/$f"; } || failed "$f"
done
# Only macOS can load the sandbox profile (host-setup.sh checks it
# there), so just check that host-setup.sh's variables fill it in.
INFER_GENERALIST_PORT=8999 INFER_SPECIALIST_PORT=8998 METAL_CACHE=/m MODELS_DIR=/d
render_template infer.template.sb "$tmp/infer.sb" \
  INFER_PORT INFER_GENERALIST_PORT INFER_SPECIALIST_PORT METAL_CACHE MODELS_DIR
! grep -q '@@' "$tmp/infer.sb" || failed infer.sb

step "nono's shared profile (nono-default-profile.json)"
# Every network entry is a host, or a host with endpoint rules that each
# name a method and a path (nono default-denies anything else on it).
jq -e '.network.allow_domain | length > 0 and all(
    (type == "string") or
    (type == "object" and (.domain | type == "string") and
      (.endpoints | length > 0) and
      all(.endpoints[]; (.method | type == "string") and (.path | startswith("/")))))' \
  nono-default-profile.json > /dev/null || failed nono-default-profile.json
jq -e '.network.deny_domain | length > 0 and all(type == "string")' \
  nono-default-profile.json > /dev/null || failed "nono-default-profile.json deny_domain"
# The broad profile is many GET- and HEAD-only "*.<tld>" entries.
jq -e '.meta.name == "bulkhead-broad" and (.network.allow_domain | length > 1000 and all(
    (.domain | test("^[*][.][a-z0-9-]+$")) and
    ([.endpoints[].method] | sort == ["GET", "HEAD"])))' \
  nono-broad-profile.json > /dev/null || failed nono-broad-profile.json
# bulkhead-loopback opens only port 0 (for listening) and one range,
# the same range compart keeps forwarded ports out of.
eph="$(sed -n 's/^eph_[lh][oi]=\([0-9]*\)$/\1/p' compart | tr '\n' ' ')"
jq -e --arg eph "$eph" '.meta.name == "bulkhead-loopback" and
    (keys == ["meta", "network"]) and (.network | keys == ["listen_port", "open_port_range"]) and
    .network.listen_port == [0] and
    ((.network.open_port_range | length) == 1) and
    ("\(.network.open_port_range[0][0]) \(.network.open_port_range[0][1]) " == $eph)' \
  nono-loopback-profile.json > /dev/null || failed "nono-loopback-profile.json (or compart's eph_lo and eph_hi)"
jq -e '.extends == "nolabs-ai/claude" and (.network.allow_domain | length > 0)' \
  nono-claude-profile.json > /dev/null || failed nono-claude-profile.json
# Claude's login: nono captures the real tokens (oauth_capture), and the
# shared credentials file, which Claude may write, holds the phantoms.
jq -e '.filesystem.allow[0] as $creds | .credential_providers.claude_code.type == "oauth_capture" and
    (.credential_providers.claude_code.credential_store.path | startswith($creds + "/")) and
    (.credential_routes[0].provider == "claude_code")' \
  nono-claude-profile.json > /dev/null || failed "nono-claude-profile.json oauth_capture"
# nono swaps phantoms only on the route it picks for a request, and
# picks the first matching route by name, so the oauth route must sort
# before nono's "_ep_HOST" routes from allow_domain (see compartments.md,
# "Claude's login").
jq -e '.credential_routes | all(.name < "_ep_")' nono-claude-profile.json > /dev/null ||
  failed "nono-claude-profile.json credential route name sorts after nono's _ep_ routes"
# No profile of ours grants claude-unsandboxed's directory, nono's
# state (which holds the real tokens), apt's credentials (auth.conf and
# auth.conf.d, so we grant /etc/apt's other parts one by one), or
# anything above them.
for p in $(jq -r '.filesystem // {} | to_entries[] | select(.key != "deny" and .key != "bypass_protection") | .value[]' nono-*-profile.json); do
  # Literal "$HOME", as the profiles write it.
  # shellcheck disable=SC2016
  for secret in '$HOME/.local/state/bulkhead/claude-unsandboxed' '$HOME/.local/state/nono' \
    /etc/apt/auth.conf /etc/apt/auth.conf.d; do
    case "$secret/" in
      "${p%/}"/*) failed "a nono profile grants $p, which holds $secret" ;;
    esac
  done
done
# nono doesn't mediate connecting to a Unix socket by path on Linux
# unless a profile says so, and every profile compart uses must.
for f in nono-default-profile.json nono-sh-profile.json; do
  jq -e '.linux.af_unix_mediation == "pathname"' "$f" > /dev/null ||
    failed "$f doesn't turn on nono's socket mediation"
done
# nono itself can check the packs' grants too, where it and the packs
# are installed (not in GitHub's CI).
if command -v nono > /dev/null && nono profile list 2> /dev/null > "$tmp/nono-profiles" && grep -q 'nolabs-ai/pi' "$tmp/nono-profiles"; then
  for prof in ./nono-claude-profile.json ./nono-sh-profile.json nolabs-ai/pi; do
    for secret in "$HOME/.local/state/bulkhead/claude-unsandboxed" "$HOME/.local/state/nono"; do
      # Captured first: nono aborts if its reader closes the pipe early.
      why="$(nono why --profile "$prof" --path "$secret" --op read 2> /dev/null || :)"
      printf '%s\n' "$why" | head -n 1 | grep -qx DENIED ||
        failed "nono profile $prof grants $secret"
    done
  done
else
  echo "Skipping nono's own check of the profiles' grants: nono or its packs aren't installed."
fi
jq -e '.extends == "linux-host-compat" and .workdir.access == "readwrite" and
    ((.filesystem.bypass_protection // []) - .filesystem.read_file == []) and
    ([.filesystem.read_file[] | select(test("bash_history"))] == [])' \
  nono-sh-profile.json > /dev/null || failed nono-sh-profile.json
step "workspaces (bulkhead-workspace, bulkhead-compartment --dry-run, compart)"
# A fake HOME with projects/, sensitive/, and directories outside both,
# without needing bwrap. Its workspaces can't be in TMPDIR when that's
# in a dossier or /tmp, since workspace-forbidden refuses both. So
# outside a sandbox, it's in ~/.local/state/bulkhead/ci.sh (which no
# agent can write, either); with no dossier, in the repo's .tmp/ci.sh
# (e.g., in GitHub's CI, where no agent runs).
case "$TMPDIR" in
  *.dossier/* | /tmp/*)
    if [ -z "${BULKHEAD_COMPARTMENT:-}${NONO_CAP_FILE:-}" ] && [ "${TMPDIR#/tmp/}" = "$TMPDIR" ]; then
      wsbase="$HOME/.local/state/bulkhead/ci.sh"
    else
      wsbase="$SCRIPT_DIR/.tmp/ci.sh"
    fi
    mkdir -p "$wsbase"
    wst="$(mktemp -d "$wsbase/XXXXXX")"
    report_track "$wst"
    ;;
  *)
    wst="$TMPDIR/ws"
    mkdir "$wst"
    ;;
esac
trap 'report_on_exit; report_clean "${tmp:?}" "${wst:?}"' EXIT
fh="$wst/home"
mkdir -p "$fh/projects/p1/sub" "$fh/sensitive/s1" "$fh/other" "$fh/junk/sub" "$fh/.claude" "$fh/.ssh"
: > "$fh/.claude/CLAUDE.md"
fhp="$(cd "$fh" && pwd -P)"
# These tests check what the two views share, in the full view, which
# needs no nono profile; the allowlist view's own tests set it
# (TRANSITIONAL: when the full view goes, they all use a stand-in nono).
wsenv() {
  env -u CLAUDE_CONFIG_DIR -u BULKHEAD_COMPARTMENT -u XDG_STATE_HOME -u XDG_CONFIG_HOME -u NONO_LOG_FILE HOME="$fh" XDG_RUNTIME_DIR=/run/user/9 \
    BULKHEAD_VIEW=full \
    BULKHEAD_COMPARTMENT_PATHS="$SCRIPT_DIR/compartment-paths" BULKHEAD_LIB_DIR="$SCRIPT_DIR" \
    BULKHEAD_NETNS_RESOLV="$SCRIPT_DIR/netns-resolv.conf" \
    BULKHEAD_WORKSPACE_FORBIDDEN="$SCRIPT_DIR/workspace-forbidden" "$@"
}
# run_ws DIR COMMAND [ARG...]: run one of this repo's scripts in DIR.
run_ws() {
  (cd "$1" && shift && wsenv "$SCRIPT_DIR/$@")
}
cinfo() { wsenv ./bulkhead-workspace "$@"; }
compart_dry() { run_ws "$1" bulkhead-compartment --dry-run cmd 'a b'; }
prep() { run_ws "$1" bulkhead-workspace prepare --yes > /dev/null; }
central="$fhp/.local/state/bulkhead/dossiers"

# Keys, roots, and where the dossier goes.
[ "$(cinfo key "$fh/projects/p1/sub")" = projects-p1 ] || failed "workspace key under ~/projects"
[ "$(cinfo key "$fh/sensitive/s1")" = sensitive-s1 ] || failed "workspace key under ~/sensitive"
[ "$(cinfo key "$fh/other")" = "dir$(printf '%s' "$fhp/other" | tr '/' '%')" ] ||
  failed "workspace key elsewhere"
[ "$(cinfo dossier "$fh/projects/p1/sub")" = "$fhp/projects/p1.dossier" ] ||
  failed "workspace dossier beside it"
[ "$(cinfo dossier "$fh/other")" = "$central/dir$(printf '%s' "$fhp/other" | tr '/' '%')" ] ||
  failed "workspace dossier elsewhere is central"
cinfo bogus "$fh/other" 2> /dev/null && failed "bulkhead-workspace accepted a bad command"

# Refusals: ~ and above it, the forbidden patterns, and an unwritable
# workspace (the last only when not root, who can write anything).
mkdir -p "$fh/projects/x.dossier" "$fh/projects/p1/y.dossier"
for d in "$fh" "$fh/.." / "$fh/projects" "$fh/sensitive" "$fh/.ssh" "$fh/.claude" \
  "$fh/projects/x.dossier" "$fh/projects/p1/y.dossier"; do
  cinfo root "$d" > /dev/null 2>&1 && failed "workspace allowed in $d"
  prep "$d" 2> /dev/null && failed "prepare allowed $d"
done
rmdir "$fh/projects/x.dossier"
cinfo root "$fh/junk" > /dev/null || failed "workspace refused in ~/junk"
mkdir -p "$fh/ro"
chmod 555 "$fh/ro"
if [ "$(id -u)" -ne 0 ]; then
  prep "$fh/ro" 2> /dev/null && failed "prepare allowed an unwritable workspace"
fi
chmod 755 "$fh/ro"

# prepare: makes the dossier, records the workspace, and says so only
# the first time.
[ "$(run_ws "$fh/projects/p1/sub" bulkhead-workspace prepare 2> /dev/null)" = "$fhp/projects/p1.dossier" ] ||
  failed "prepare printed the dossier"
rm -rf "$fh/projects/p1.dossier"
out="$(prep "$fh/projects/p1/sub" 2>&1)" || failed "prepare ran"
case "$out" in *created*) ;; *) failed "prepare said it created the dossier" ;; esac
for d in state logs policy; do
  [ -d "$fh/projects/p1.dossier/$d" ] || failed "prepare made .dossier/$d"
done
[ "$(stat -c %a "$fh/projects/p1.dossier")" = 700 ] || failed "prepare made .dossier mode 700"
[ "$(cat "$fh/projects/p1.dossier/workspace")" = "$fhp/projects/p1" ] ||
  failed "prepare recorded the workspace"
[ -z "$(prep "$fh/projects/p1" 2>&1)" ] || failed "prepare was quiet the second time"
# Outside ~/projects and ~/sensitive, prepare asks first, and with no
# terminal to ask on, it refuses. setsid gives it no terminal.
(cd "$fh/other" && wsenv setsid -w "$SCRIPT_DIR/bulkhead-workspace" prepare > /dev/null 2>&1) &&
  failed "prepare made a central dossier without asking"
[ ! -e "$central/dir$(printf '%s' "$fhp/other" | tr '/' '%')" ] ||
  failed "prepare refused but made the dossier anyway"
(cd "$fh/projects/p1" && wsenv setsid -w "$SCRIPT_DIR/bulkhead-workspace" prepare > /dev/null 2>&1) ||
  failed "prepare asked under ~/projects"

# A dossier that isn't a directory you own (here, a symlink) is refused.
mkdir -p "$fh/projects/p3" "$wst/elsewhere"
ln -s "$wst/elsewhere" "$fh/projects/p3.dossier"
prep "$fh/projects/p3" 2> /dev/null && failed "prepare used a symlinked .dossier"

# The dry run binds the private ~/.claude from the dossier's state.
out="$(compart_dry "$fh/projects/p1/sub")"
[ "$(printf '%s\n' "$out" | head -n 1)" = "key: projects-p1" ] || failed "compartment key"
printf '%s\n' "$out" | tail -n 4 | tr '\n' '|' | grep -qx -- "--|$SCRIPT_DIR/new-session-keyring|cmd|a b|" ||
  failed "compartment command passthrough"
# Its hostname is "c-" and at most 8 characters of the workspace's name,
# with no character a hostname can't have, and no trailing hyphen.
printf '%s\n' "$out" | tr '\n' '|' | grep -qF -- "|--unshare-uts|--hostname|c-p1|" || failed "compartment hostname"
mkdir -p "$fh/projects/,My_Long.Project"
compart_dry "$fh/projects/,My_Long.Project" | tr '\n' '|' | grep -qF -- "|--hostname|c-My-Long|" ||
  failed "compartment hostname of a long name"
# /tmp and TMPDIR are the directory's .tmp, whatever TMPDIR was.
(cd "$fh/projects/p1/sub" && TMPDIR="$fh" wsenv "$SCRIPT_DIR/bulkhead-compartment" --dry-run cmd) |
  tr '\n' '|' > "$tmp/dry"
grep -qF -- "|--setenv|TMPDIR|$fhp/projects/p1/sub/.tmp|" "$tmp/dry" || failed "compartment TMPDIR is .tmp"
grep -qF -- "|--bind|$fhp/projects/p1/sub/.tmp|/tmp|" "$tmp/dry" || failed "compartment /tmp is .tmp"
printf '%s\n' "$out" | grep -qx "$fhp/projects/p1.dossier/state/.*%.claude" ||
  failed "compartment private ~/.claude"
printf '%s\n' "$out" | grep -qx -- '--ro-bind' || failed "compartment read-only CLAUDE.md"
# Paths nono's packs grant read-write but no compartment may write for
# another: read-only if they exist, and skipped (so nono can't grant
# them) if they don't.
mkdir -p "$fh/.config/nono/profile-drafts"
: > "$fh/.claude.json.lock"
compart_dry "$fh/projects/p1" | tr '\n' '|' > "$tmp/dry"
for f in .config/nono/profile-drafts .claude.json.lock; do
  grep -qF -- "|--ro-bind|$fh/$f|$fh/$f|" "$tmp/dry" || failed "compartment read-only ~/$f"
done
grep -qF -- "$fh/.claude.lock" "$tmp/dry" && failed "compartment bound a missing ~/.claude.lock"
rm -r "$fh/.config/nono" "$fh/.claude.json.lock"
# Before binding a shared path inside a private one, a launch (or
# --tidy) removes what the compartment's copy shouldn't keep there: an
# empty placeholder for a path that's gone, or of the wrong kind, and
# any symlink. The compartment's own files stay.
mkdir -p "$fh/.pi/agent" "$fh/run"
echo '{}' > "$fh/.pi/agent/settings.json"
piagent="$fhp/projects/p1.dossier/state/$(printf '%s' "${fh#/}/.pi/agent" | tr '/' '%')"
mkdir -p "$piagent/extensions"
: > "$piagent/settings.json"
: > "$piagent/models.json"
echo mine > "$piagent/themes"
ln -s /etc/passwd "$piagent/skills"
(cd "$fh/projects/p1" && wsenv env XDG_RUNTIME_DIR="$fh/run" "$SCRIPT_DIR/bulkhead-compartment" --tidy) ||
  failed "bulkhead-compartment --tidy"
[ "$(cd "$piagent" && ls -A | tr '\n' ' ')" = "settings.json themes " ] ||
  failed "bulkhead-compartment --tidy left: $(ls -A "$piagent" | tr '\n' ' ')"
rm -r "$fh/.pi" "$fh/run"
# Its own /dev, /run, and keyring, and no list of our keys.
dry="$(printf '%s\n' "$out" | tr '\n' '|')"
for want in "|--dev|/dev|--tmpfs|/dev/shm|" "|--tmpfs|/run|" "|--perms|0700|--dir|/run/user/9|" \
  "|--ro-bind|$fhp/projects/p1.dossier/state/no-listener.sock|/run/nscd/socket|" \
  "|--ro-bind|$fhp/projects/p1.dossier/state/no-listener.sock|/run/dbus/system_bus_socket|" "|--dev-bind|/dev/null|/proc/keys|" "|--dev-bind|/dev/null|/proc/key-users|" \
  "|--|$SCRIPT_DIR/new-session-keyring|cmd|a b|"; do
  case "$dry" in *"$want"*) ;; *) failed "compartment arguments lack $want" ;; esac
done
# Other workspaces are hidden: ~/projects is empty but for this
# workspace and its dossier's inbox and outbox.
case "$dry" in
  *"|--tmpfs|$fhp/projects|"*"|--bind|$fhp/projects/p1|$fhp/projects/p1|--bind|$fhp/projects/p1.dossier/inbox|$fhp/projects/p1.dossier/inbox|--bind|$fhp/projects/p1.dossier/outbox|$fhp/projects/p1.dossier/outbox|--bind|$fhp/projects/p1.dossier/logs|$fhp/projects/p1.dossier/logs|"*) ;;
  *) failed "compartment doesn't hide other workspaces: $dry" ;;
esac
# /run is empty but for what compartment-paths lists, after the tmpfs.
case "$dry" in *"|--tmpfs|/run|"*"|--bind|"*"run%user%9%cc-socks|/run/user/9/cc-socks|"*) ;;
  *) failed "compartment binds cc-socks after its own /run" ;; esac
# new-session-keyring runs its command, and passes on its exit status.
status=0
./new-session-keyring sh -c 'exit 5' || status=$?
[ "$status" = 5 ] || failed "new-session-keyring's exit status ($status)"
# Each directory the harness's profile lets agents write is private by
# default, unless compartment-paths covers it; a grant holding the
# workspace, or a profile nono can't show, stops the launch. A stand-in
# nono shows profiles "good" and "holdsws".
mkdir -p "$wst/np-bin" "$fh/.newtool"
{
  printf '#!/bin/sh\ncase "$3" in\n'
  printf '  good) echo %s ;;\n' "'{\"filesystem\": {\"grants\": [{\"access\": \"readwrite\", \"type\": \"directory\", \"path\": \"$fh/.newtool\"}, {\"access\": \"readwrite\", \"type\": \"directory\", \"path\": \"$fh/.cache\"}, {\"access\": \"readwrite\", \"type\": \"directory\", \"path\": \"$fhp/projects/p1\"}, {\"access\": \"readwrite\", \"type\": \"directory\", \"path\": \"/dev/shm\"}, {\"access\": \"read\", \"type\": \"directory\", \"path\": \"$fh/.readonly\"}, {\"access\": \"read\", \"type\": \"directory\", \"path\": \"/run\"}]}}'"
  printf '  holdsws) echo %s ;;\n' "'{\"filesystem\": {\"grants\": [{\"access\": \"readwrite\", \"type\": \"directory\", \"path\": \"$fhp/projects\"}]}}'"
  printf "  nogrants) echo '{}' ;;\n"
  printf '  *) exit 1 ;;\nesac\n'
} > "$wst/np-bin/nono"
chmod 755 "$wst/np-bin/nono"
npdry() { (cd "$fh/projects/p1" && wsenv PATH="$wst/np-bin:$PATH" "$SCRIPT_DIR/bulkhead-compartment" --dry-run --nono-profile "$1" cmd 2>&1) | tr '\n' '|'; }
npout="$(npdry good)"
newtool="$fhp/projects/p1.dossier/state/$(printf '%s' "${fh#/}/.newtool" | tr '/' '%')"
case "$npout" in *"|--bind|$newtool|$fh/.newtool|"*) ;; *) failed "an uncovered writable directory isn't private: $npout" ;; esac
[ "$(printf '%s' "$npout" | grep -o "|$fh/.cache|" | wc -l)" -eq 1 ] || failed "a covered writable directory was mounted twice: $npout"
case "$npout" in *"|$fh/.readonly|"*) failed "a read-only grant was made private: $npout" ;; esac
npdry holdsws | grep -q "holds the workspace" || failed "a grant holding the workspace didn't stop the launch"
npdry missing | grep -q "not starting" || failed "a profile nono can't show didn't stop the launch"
npdry nogrants | grep -q "not starting" || failed "a profile with no grant list didn't stop the launch"
# The allowlist view (BULKHEAD_VIEW=allowlist) starts empty and binds
# in only the grants: read-only ones read-only, an uncovered writable
# directory as a private copy (as before), and the workspace after
# them. It needs the profile, and refuses an unknown view.
avout="$( (cd "$fh/projects/p1" && wsenv BULKHEAD_VIEW=allowlist PATH="$wst/np-bin:$PATH" \
  "$SCRIPT_DIR/bulkhead-compartment" --dry-run --nono-profile good cmd 2>&1) | tr '\n' '|')"
case "$avout" in *"|--dev-bind|/|/|"*) failed "the allowlist view binds the whole filesystem: $avout" ;; esac
case "$avout" in *"|--unshare-pid|--proc|/proc|"*) ;; *) failed "the allowlist view lacks its own /proc: $avout" ;; esac
case "$avout" in *"|--ro-bind-try|$fh/.readonly|$fh/.readonly|"*) ;; *) failed "the allowlist view doesn't bind a read grant read-only: $avout" ;; esac
case "$avout" in *"|--bind|$newtool|$fh/.newtool|"*) ;; *) failed "the allowlist view doesn't make a writable directory private: $avout" ;; esac
case "$avout" in *"|$fh/.readonly|"*"|--bind|$fhp/projects/p1|$fhp/projects/p1|"*) ;; *) failed "the allowlist view binds the workspace before the grants: $avout" ;; esac
case "$avout" in *"|--bind-try|$fh/.local/state/bulkhead/claude-credentials|"*) ;; *) failed "the allowlist view doesn't bind what's shared on purpose: $avout" ;; esac
case "$avout" in *"-bind-try|/run|"*) failed "the allowlist view binds back the VM's /run: $avout" ;; esac
# SSSD's socket gets the stand-in too, but only where / is ours.
case "$avout" in *"|--ro-bind|$fhp/projects/p1.dossier/state/no-listener.sock|/var/lib/sss/pipes/nss|"*) ;; *) failed "the allowlist view lacks SSSD's stand-in socket: $avout" ;; esac
case "$dry" in *"|/var/lib/sss/pipes/nss|"*) failed "the full view binds SSSD's stand-in socket into the VM's /var/lib" ;; esac
# glibc reaches nscd through /var/run, so its symlink must be there
# (where we can list /var, as bulkhead-compartment can outside a sandbox).
if [ -L /var/run ] && ls /var > /dev/null 2>&1; then
  case "$avout" in *"|--symlink|$(readlink /var/run)|/var/run|"*) ;; *) failed "the allowlist view lacks the /var/run symlink: $avout" ;; esac
fi
(cd "$fh/projects/p1" && wsenv BULKHEAD_VIEW=allowlist "$SCRIPT_DIR/bulkhead-compartment" --dry-run cmd 2>&1) |
  grep -q "needs --nono-profile" || failed "the allowlist view started without a profile"
# The allowlist view is the default; --tidy builds no view, so it needs
# no profile.
(cd "$fh/projects/p1" && wsenv env -u BULKHEAD_VIEW "$SCRIPT_DIR/bulkhead-compartment" --dry-run cmd 2>&1) |
  grep -q "needs --nono-profile" || failed "the allowlist view isn't the default"
(cd "$fh/projects/p1" && wsenv env -u BULKHEAD_VIEW XDG_RUNTIME_DIR="$fh/run" "$SCRIPT_DIR/bulkhead-compartment" --tidy) ||
  failed "bulkhead-compartment --tidy needed a profile"
(cd "$fh/projects/p1" && wsenv BULKHEAD_VIEW=nope "$SCRIPT_DIR/bulkhead-compartment" --dry-run cmd > /dev/null 2>&1) &&
  failed "bulkhead-compartment accepted BULKHEAD_VIEW=nope"
rm -r "$fh/.newtool"
# The network namespace: pasta forwards nothing, unless asked.
printf '%s\n' "$out" | sed -n 2p | grep -qx pasta || failed "compartment runs under pasta"
for opt in --tcp-ports --udp-ports --udp-ns --tcp-ns --map-host-loopback --map-guest-addr; do
  printf '%s\n' "$out" | tr '\n' '|' | grep -qF -- "|$opt|none|" || failed "compartment pasta $opt none"
done
(cd "$fh/projects/p1/sub" && wsenv "$SCRIPT_DIR/bulkhead-compartment" --dry-run \
  --forward-port 8089 --forward-port 8090 cmd) | tr '\n' '|' |
  grep -qF -- "|--tcp-ns|8089,8090|" || failed "compartment forwards ports"
(cd "$fh/projects/p1/sub" && wsenv "$SCRIPT_DIR/bulkhead-compartment" --dry-run \
  --forward-port 80x cmd) > /dev/null 2>&1 && failed "compartment forwarded a bad port"
(cd "$fh/projects/p1/sub" && wsenv "$SCRIPT_DIR/bulkhead-compartment" --dry-run \
  --expose-port 3000 --expose-port 4000 cmd) | tr '\n' '|' |
  grep -qF -- "|--tcp-ports|127.0.0.1/3000,4000|--host-lo-to-ns-lo|" || failed "compartment exposes ports"
for bad in 80x 010 ''; do
  (cd "$fh/projects/p1/sub" && wsenv "$SCRIPT_DIR/bulkhead-compartment" --dry-run \
    --expose-port "$bad" cmd) > /dev/null 2>&1 && failed "compartment exposed the port '$bad'"
done
# The display's socket directory is bound read-only; only absolute.
(cd "$fh/projects/p1/sub" && wsenv "$SCRIPT_DIR/bulkhead-compartment" --dry-run \
  --display-dir /run/user/9/d/socket cmd) | tr '\n' '|' |
  grep -qF -- "|--ro-bind|/run/user/9/d/socket|/run/user/9/d/socket|" ||
  failed "compartment binds the display directory read-only"
(cd "$fh/projects/p1/sub" && wsenv "$SCRIPT_DIR/bulkhead-compartment" --dry-run \
  --display-dir d/socket cmd) > /dev/null 2>&1 && failed "compartment took a relative display directory"

# compart's command line, with a stand-in anon-access that prints its
# arguments: nono's options for the workspace (the inbox read-only, the
# outbox read-write, and local ports), and bulkhead-compartment's.
d1="$fhp/projects/p1.dossier"
[ -d "$d1/inbox" ] && [ -d "$d1/outbox" ] || failed "prepare made inbox and outbox"
for f in local-ports expose-ports forward-ports env; do
  grep -q '^#' "$d1/policy/$f" && ! grep -q '^[^#]' "$d1/policy/$f" ||
    failed "prepare made a commented $f"
done
mkdir -p "$wst/bin"
printf '#!/bin/sh\nprintf "%%s|" "$@"\n' > "$wst/bin/anon-access"
chmod 755 "$wst/bin/anon-access"
# cargs DIR [CLAUDE-ARG...]: print compart claude's command line.
cargs() {
  d="$1"
  shift
  (cd "$d" && wsenv PATH="$wst/bin:$PATH" "$SCRIPT_DIR/compart" claude "$@" 2> /dev/null)
}
nono_head="nono|run|--profile|bulkhead-claude|--allow-cwd|--extends|bulkhead-loopback"
inout="--log-file|$d1/logs/nono.log|--read|$d1/inbox|--read|$d1/outbox|--write|$d1/outbox"
[ "$(cargs "$fh/projects/p1" x)" = "--nono-profile|bulkhead-claude|$nono_head|--extends|bulkhead-broad|$inout|--|claude|x|" ] ||
  failed "compart: nono options: $(cargs "$fh/projects/p1" x)"
# compart sh runs a command, or your $SHELL, under bulkhead-sh.
(cd "$fh/projects/p1" && wsenv PATH="$wst/bin:$PATH" "$SCRIPT_DIR/compart" sh ls -l 2> /dev/null) |
  grep -qF -- "nono|run|--profile|bulkhead-sh|--allow-cwd|--extends|bulkhead-loopback|" || failed "compart sh: profile"
(cd "$fh/projects/p1" && wsenv PATH="$wst/bin:$PATH" "$SCRIPT_DIR/compart" sh ls -l 2> /dev/null) |
  grep -q -- '|--|ls|-l|$' || failed "compart sh: command"
(cd "$fh/projects/p1" && wsenv PATH="$wst/bin:$PATH" SHELL=/bin/myshell "$SCRIPT_DIR/compart" sh 2> /dev/null) |
  grep -q -- '|--|/bin/myshell|$' || failed "compart sh: \$SHELL"
case "$(cargs "$fh/sensitive/s1")" in
  *bulkhead-broad*) failed "compart used bulkhead-broad under ~/sensitive" ;;
  *"|--extends|bulkhead-loopback|"*) ;;
  *) failed "compart didn't use bulkhead-loopback under ~/sensitive" ;;
esac
cp "$d1/policy/local-ports" "$wst/local-ports"
cp "$d1/policy/expose-ports" "$wst/expose-ports"
printf '8089\n\n# a dev server\n3000' >> "$d1/policy/local-ports"
echo 4000 >> "$d1/policy/expose-ports"
[ "$(cargs "$fh/projects/p1")" = "--nono-profile|bulkhead-claude|--expose-port|4000|$nono_head|--extends|bulkhead-broad|$inout|--open-port|8089|--open-port|3000|--open-port|4000|--|claude|" ] ||
  failed "compart: ports: $(cargs "$fh/projects/p1")"
cp "$wst/expose-ports" "$d1/policy/expose-ports"
for bad in 80x 0 010 65536 3000-3002 ' 8089' '8089 # web'; do
  for f in local-ports expose-ports; do
    cp "$wst/$f" "$d1/policy/$f"
    printf '%s\n' "$bad" >> "$d1/policy/$f"
    [ -z "$(cargs "$fh/projects/p1")" ] || failed "compart accepted '$bad' in $f"
  done
done
cp "$wst/local-ports" "$d1/policy/local-ports"
cp "$wst/expose-ports" "$d1/policy/expose-ports"

# The rest of the workspace policy (see compartments.md, "Workspace
# policy"). forward-ports: pasta forwards each VM port in, and nono
# opens it; not in the ephemeral range, nor a port the agent serves on.
for f in forward-ports env approvals; do
  cp "$d1/policy/$f" "$wst/$f"
done
echo 5432 >> "$d1/policy/forward-ports"
[ "$(cargs "$fh/projects/p1")" = "--nono-profile|bulkhead-claude|--forward-port|5432|$nono_head|--extends|bulkhead-broad|$inout|--open-port|5432|--|claude|" ] ||
  failed "compart: forward-ports: $(cargs "$fh/projects/p1")"
for bad in 80x 40000; do
  cp "$wst/forward-ports" "$d1/policy/forward-ports"
  echo "$bad" >> "$d1/policy/forward-ports"
  [ -z "$(cargs "$fh/projects/p1")" ] || failed "compart accepted '$bad' in forward-ports"
done
cp "$wst/forward-ports" "$d1/policy/forward-ports"
echo 5432 >> "$d1/policy/forward-ports"
echo 5432 >> "$d1/policy/local-ports"
[ -z "$(cargs "$fh/projects/p1")" ] || failed "compart accepted a port in both forward-ports and local-ports"
cp "$wst/forward-ports" "$d1/policy/forward-ports"
cp "$wst/local-ports" "$d1/policy/local-ports"
# env: each NAME=VALUE, as is, in the session's environment.
mkdir -p "$wst/ebin"
printf '#!/bin/sh\nprintf "%%s|" "P=${PGHOST-unset}" "F=${FOO-unset}"\n' > "$wst/ebin/anon-access"
chmod 755 "$wst/ebin/anon-access"
eargs() { (cd "$fh/projects/p1" && wsenv PATH="$wst/ebin:$PATH" "$SCRIPT_DIR/compart" claude 2> /dev/null); }
printf 'PGHOST=127.0.0.1\n# a comment\nFOO=a b=c $HOME\n' >> "$d1/policy/env"
[ "$(eargs)" = 'P=127.0.0.1|F=a b=c $HOME|' ] || failed "compart: env: $(eargs)"
for bad in NONO_PROFILE=x BULKHEAD_VIEW=full 1A=b A-B=c noequals =x; do
  cp "$wst/env" "$d1/policy/env"
  printf '%s\n' "$bad" >> "$d1/policy/env"
  [ -z "$(eargs)" ] || failed "compart accepted '$bad' in env"
done
cp "$wst/env" "$d1/policy/env"
# approvals: prepare's says ask; none turns off Claude's prompts (and
# its one-time question), but not under ~/sensitive.
[ "$(grep -v '^#' "$d1/policy/approvals")" = ask ] || failed "prepare made approvals ask"
sed 's/^ask$/none/' "$wst/approvals" > "$d1/policy/approvals"
skip_prompt='{"skipDangerousMode''PermissionPrompt":true}'
[ "$(cargs "$fh/projects/p1" x)" = "--nono-profile|bulkhead-claude|$nono_head|--extends|bulkhead-broad|$inout|--|claude|--dangerously-skip-permissions|--settings|$skip_prompt|x|" ] ||
  failed "compart: approvals none: $(cargs "$fh/projects/p1" x)"
[ "$(cargs "$fh/projects/p1" --continue)" = "--nono-profile|bulkhead-claude|$nono_head|--extends|bulkhead-broad|$inout|--|claude|--dangerously-skip-permissions|--settings|$skip_prompt|--continue|" ] ||
  failed "compart: approvals none with --continue: $(cargs "$fh/projects/p1" --continue)"
for bad in yes 'none
ask'; do
  printf '%s\n' "$bad" > "$d1/policy/approvals"
  [ -z "$(cargs "$fh/projects/p1")" ] || failed "compart accepted approvals '$bad'"
done
cp "$wst/approvals" "$d1/policy/approvals"
ds1="$fhp/sensitive/s1.dossier"
mkdir -p "$ds1/policy"
echo none > "$ds1/policy/approvals"
[ -z "$(cargs "$fh/sensitive/s1")" ] || failed "compart accepted approvals none under ~/sensitive"
rm "$ds1/policy/approvals"
# nono-profile.json: nono's profile is that file, extending the
# harness's, and the compartment sees it; nono must be able to read it.
mkdir -p "$wst/nbin"
printf '#!/bin/sh\nexit 0\n' > "$wst/nbin/nono"
chmod 755 "$wst/nbin/nono"
echo '{}' > "$d1/policy/nono-profile.json"
nx="$d1/policy/nono-profile.json"
out="$(cd "$fh/projects/p1" && wsenv PATH="$wst/bin:$wst/nbin:$PATH" "$SCRIPT_DIR/compart" claude 2> /dev/null)"
[ "$out" = "--nono-extra|$nx|--nono-profile|bulkhead-claude|nono|run|--profile|$nx|--extends|bulkhead-claude|--allow-cwd|--extends|bulkhead-loopback|--extends|bulkhead-broad|$inout|--|claude|" ] ||
  failed "compart: nono-profile.json: $out"
printf '#!/bin/sh\nexit 1\n' > "$wst/nbin/nono"
[ -z "$(cd "$fh/projects/p1" && wsenv PATH="$wst/bin:$wst/nbin:$PATH" "$SCRIPT_DIR/compart" claude 2> /dev/null)" ] ||
  failed "compart used a nono-profile.json nono can't read"
rm "$nx"
printf '#!/bin/sh\necho %s\n' "'{\"filesystem\":{\"grants\":[]}}'" > "$wst/nbin/nono"
(cd "$fh/projects/p1/sub" && wsenv PATH="$wst/nbin:$PATH" "$SCRIPT_DIR/bulkhead-compartment" --dry-run \
  --nono-profile bulkhead-claude --nono-extra /x/policy/nono-profile.json cmd) | tr '\n' '|' |
  grep -qF -- "|--ro-bind|/x/policy/nono-profile.json|/x/policy/nono-profile.json|" ||
  failed "compartment binds nono-profile.json read-only"
(cd "$fh/projects/p1/sub" && wsenv "$SCRIPT_DIR/bulkhead-compartment" --dry-run \
  --nono-extra x.json cmd) > /dev/null 2>&1 && failed "compartment took a relative --nono-extra"
# compart policy: show, add, remove, and set, each saying what it did.
pol() { (cd "$fh/projects/p1" && wsenv "$SCRIPT_DIR/compart" policy "$@"); }
pol add forward-ports 5432 2>&1 | grep -q "added 5432 to forward-ports" || failed "compart policy add"
[ "$(grep -c '^5432$' "$d1/policy/forward-ports")" = 1 ] || failed "compart policy add: file"
pol add forward-ports 5432 2>&1 | grep -q "nothing to do" || failed "compart policy add, again"
[ "$(grep -c '^5432$' "$d1/policy/forward-ports")" = 1 ] || failed "compart policy add, again: file"
pol add local-ports 5432 > /dev/null 2>&1 && failed "compart policy added a forwarded port to local-ports"
pol add forward-ports 40000 > /dev/null 2>&1 && failed "compart policy forwarded an ephemeral port"
pol add forward-ports 80x > /dev/null 2>&1 && failed "compart policy added a bad port"
pol add env PGHOST=localhost 2> /dev/null && pol add env PGHOST=127.0.0.1 2> /dev/null ||
  failed "compart policy add env"
[ "$(grep -v '^#' "$d1/policy/env")" = PGHOST=127.0.0.1 ] || failed "compart policy add env: a name's new value replaces its old"
pol add env NONO_X=1 > /dev/null 2>&1 && failed "compart policy added NONO_X to env"
pol add nono-profile.json x > /dev/null 2>&1 && failed "compart policy added to nono-profile.json"
pol set approvals none 2>&1 | grep -q "without asking" || failed "compart policy set approvals none"
[ "$(grep -v '^#' "$d1/policy/approvals")" = none ] || failed "compart policy set approvals: file"
pol set approvals maybe > /dev/null 2>&1 && failed "compart policy set approvals maybe"
out="$(pol 2> /dev/null)"
for want in "approvals          none" "forward-ports      5432" "env                PGHOST=127.0.0.1" "nono-profile.json  (none)"; do
  printf '%s\n' "$out" | grep -qF -- "$want" || failed "compart policy: shows '$want': $out"
done
pol remove forward-ports 5432 2>&1 | grep -q "removed 5432" || failed "compart policy remove"
pol remove forward-ports 5432 2>&1 | grep -q "nothing to do" || failed "compart policy remove, again"
pol remove env PGHOST 2> /dev/null || failed "compart policy remove env"
for f in forward-ports env approvals; do
  grep -q '^#' "$d1/policy/$f" || failed "compart policy kept $f's comments"
  cp "$wst/$f" "$d1/policy/$f"
done

# compart's display (bulkhead-display). The title names the workspace,
# with only plain characters, since it goes into weston.ini.
[ "$(run_ws "$fh/projects/p1" bulkhead-display title)" = "Weston Compositor - WL Compartment p1" ] ||
  failed "display: title"
mkdir -p "$fh/projects/a\$(x);b"
[ "$(run_ws "$fh/projects/a\$(x);b" bulkhead-display title)" = "Weston Compositor - WL Compartment a__x__b" ] ||
  failed "display: title kept odd characters"
# Without a desktop's socket, there's no display, and no WAYLAND_DISPLAY
# or DISPLAY in the compartment.
mkdir -p "$wst/dbin"
printf '#!/bin/sh\nprintf "%%s|" "$@" "W=${WAYLAND_DISPLAY-unset}" "D=${DISPLAY-unset}" "G=${GDK_BACKEND-unset}" "S=${GSETTINGS_BACKEND-unset}" "I=${GTK_IM_MODULE-unset}" "Q=${QT_IM_MODULE-unset}"\n' > "$wst/dbin/anon-access"
# Stand-ins: they'd run only when a program connects, which none does.
for c in weston bwrap; do
  printf '#!/bin/sh\nexit 1\n' > "$wst/dbin/$c"
done
chmod 755 "$wst/dbin/"*
# A socket's path is at most 108 bytes, so a short runtime directory:
# in TMPDIR, unless that's in a (long-named) dossier.
case "$TMPDIR" in
  *.dossier/*) dr="$wst/dr" ;;
  *) dr="$TMPDIR/dr" ;;
esac
mkdir "$dr"
trap 'report_on_exit; report_clean "${tmp:?}" "${wst:?}" "${dr:?}"' EXIT
# It drops the display settings compart gives a session, so it works
# when run in one.
dcompart() {
  (cd "$fh/projects/p1" && wsenv env -u XDG_SESSION_TYPE -u GDK_BACKEND -u QT_QPA_PLATFORM -u SDL_VIDEODRIVER \
    -u MOZ_ENABLE_WAYLAND -u ELECTRON_OZONE_PLATFORM_HINT -u GSETTINGS_BACKEND -u GTK_IM_MODULE \
    -u QT_IM_MODULE -u QT_IM_MODULES -u XMODIFIERS XDG_RUNTIME_DIR="$dr" DISPLAY=:0 PATH="$wst/dbin:$PATH" "$@" "$SCRIPT_DIR/compart" claude 2> /dev/null)
}
case "$(dcompart env WAYLAND_DISPLAY=wayland-0)" in
  *--display-dir* | *--allow-unix-socket-dir*) failed "display: given with no desktop" ;;
  *"|W=unset|D=unset|G=unset|S=unset|I=unset|Q=unset|") ;;
  *) failed "display: variables with no desktop: $(dcompart env WAYLAND_DISPLAY=wayland-0)" ;;
esac
# With one, each launch gets the compartment's own socket directory,
# read-only (bulkhead-compartment) and for nono to connect in, and the
# Wayland variables. The last session stops the display's launcher;
# another session (here, holding the lock around compart) keeps it.
dsock="$dr/bulkhead-display/$(printf '%s' projects-p1 | sha256sum | cut -c 1-16)/socket"
if ! command -v systemd-socket-activate > /dev/null || [ "${#dsock}" -gt 96 ]; then
  echo "SKIPPED: compart's display (no systemd-socket-activate, or $dsock is too long for a socket)."
else
  python3 -I -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$dr/wayland-0"
  # compart's own commands run no code in the compartment, so no display.
  for c in check dossier; do
    (cd "$fh/projects/p1" && wsenv XDG_RUNTIME_DIR="$dr" WAYLAND_DISPLAY=wayland-0 PATH="$wst/dbin:$PATH" \
      "$SCRIPT_DIR/compart" "$c" > /dev/null 2>&1) || :
  done
  [ ! -e "$dr/bulkhead-display" ] || failed "display: given to compart check or dossier"
  out="$(dcompart env WAYLAND_DISPLAY=wayland-0 QT_IM_MODULE=ibus)"
  case "$out" in *"|--display-dir|$dsock|"*) ;; *) failed "display: compartment option: $out" ;; esac
  case "$out" in *"|--allow-unix-socket-dir|$dsock|"*) ;; *) failed "display: nono option: $out" ;; esac
  case "$out" in *"|W=$dsock/wayland-0|D=unset|G=wayland|S=memory|I=simple|Q=unset|") ;; *) failed "display: variables: $out" ;; esac
  grep -q "waiting for a program" "$d1/logs/display.log" 2> /dev/null || failed "display: never started"
  [ ! -e "$dsock/wayland-0" ] || failed "display: the last session didn't stop it"
  dcompart flock -s "$d1/logs/sessions.lock" env WAYLAND_DISPLAY=wayland-0 > /dev/null
  [ -S "$dsock/wayland-0" ] || failed "display: stopped while another session ran"
  (cd "$fh/projects/p1" && wsenv XDG_RUNTIME_DIR="$dr" WAYLAND_DISPLAY=wayland-0 PATH="$wst/dbin:$PATH" \
    "$SCRIPT_DIR/bulkhead-display" stop) || failed "display: stop"
  [ ! -e "$dsock/wayland-0" ] || failed "display: stop left the socket"
  flock -n "${dsock%/socket}/run.lock" true || failed "display: stop left the launcher running"
fi

# bulkhead-git-check: the first run records a workspace's repositories'
# settings; then any change (here, run with no terminal) makes it
# refuse, explaining what it can do, until you approve it. setsid
# drops the terminal, so it can't ask.
[ -d "$d1/git" ] || failed "prepare made git/"
gfail="$fail"
TAB="$(printf '\t')"
g="$fh/projects/g1"
mkdir -p "$g"
git init -q "$g"
gcheck() { (cd "$g" && wsenv setsid -w "$SCRIPT_DIR/bulkhead-git-check" "$@" 2>&1); }
gapproved="$fhp/projects/g1.dossier/git/approved"
prep "$g" 2> /dev/null
gcheck > /dev/null || failed "git check: first run"
grep -qx ".${TAB}repo${TAB}." "$gapproved" || failed "git check: recorded the repository"
grep -q "${TAB}config${TAB}core\\.bare=" "$gapproved" && failed "git check: recorded git init's boilerplate"
gcheck > /dev/null || failed "git check: no change"
git -C "$g" config filter.x.smudge "$(printf 'evil\nlocal\tfake')"
out="$(gcheck)" && failed "git check: accepted a new filter"
printf '%s\n' "$out" | grep -qF 'RISKY:     . config filter.x.smudge=evil\nlocal\tfake' ||
  failed "git check: showed the escaped filter: $out"
printf '%s\n' "$out" | grep -q 'a filter driver: runs a command' || failed "git check: explained the filter"
gcheck --after > /dev/null && failed "git check --after: accepted a new filter"
gcheck --yes > /dev/null || failed "git check --yes"
gcheck > /dev/null || failed "git check: after approval"
# A new remote shows nothing until a branch pushes to it; then it
# shows where.
git -C "$g" -c user.name=t -c user.email=t@example.org commit -q --allow-empty -m x
git -C "$g" remote add other https://example.org/other.git
gcheck > /dev/null || failed "git check: reported an unused remote"
git -C "$g" config "branch.$(git -C "$g" branch --show-current).pushremote" other
gcheck | grep -qF 'RISKY:     . push-to https://example.org/other.git' ||
  failed "git check: missed a branch pushing to a new remote"
gcheck --yes > /dev/null
# A nested repository and a planted hook aren't risky
# (git-hook-passthrough gates hooks), so they're recorded without a
# word; a mirroring remote asks.
git init -q "$g/sub/inner"
printf '#!/bin/sh\n' > "$g/.git/hooks/pre-commit"
out="$(gcheck)" && [ -z "$out" ] || failed "git check: spoke of a new repository and hook: $out"
# A repository below a .tmp (a compartment's /tmp) isn't searched for,
# however risky: you'd have to go into it to run git there.
git init -q "$g/sub/.tmp/scratch"
git -C "$g/sub/.tmp/scratch" config alias.st '!true'
out="$(gcheck)" && [ -z "$out" ] || failed "git check: spoke of a repository in .tmp: $out"
grep -q scratch "$gapproved" && failed "git check: recorded a repository in .tmp"
git -C "$g" config remote.other.mirror true
out="$(gcheck)" && failed "git check: accepted a mirroring remote"
printf '%s\n' "$out" | grep -qF 'RISKY:     . config remote.other.mirror=true' || failed "git check: showed a mirroring remote"
git -C "$g" config --unset remote.other.mirror
git -C "$g" config include.path inc
printf '[x]\n\ty = 1\n' > "$g/.git/inc"
gcheck --yes > /dev/null
printf '[x]\n\ty = 2\n' > "$g/.git/inc"
# x.y isn't risky, so it's recorded without a word.
out="$(gcheck)" && [ -z "$out" ] || failed "git check: spoke of a harmless change: $out"
# A risky key in an included file asks.
printf '[x]\n\ty = 2\n[alias]\n\tst = !true\n' > "$g/.git/inc"
out="$(gcheck)" && failed "git check: accepted an alias in an included file"
printf '%s\n' "$out" | grep -qF 'RISKY:     . config alias.st=!true' || failed "git check: showed an alias in an included file: $out"
gcheck --yes > /dev/null
# A planted commondir, and a .git file git can't use.
git init -q --bare "$fh/projects/evil.git"
echo ../../evil.git > "$g/.git/commondir"
# It isn't risky (we judge the settings it points to), so it's recorded
# without a word; undoing it brings back where a push goes, which asks.
out="$(gcheck)" && [ -z "$out" ] || failed "git check: spoke of a planted commondir: $out"
rm "$g/.git/commondir"
out="$(gcheck)" && failed "git check: didn't ask about the returning push destination"
printf '%s\n' "$out" | grep -qF 'RISKY:     . push-to https://example.org/other.git' ||
  failed "git check: showed the returning push destination: $out"
gcheck --yes > /dev/null
echo 'gitdir: /nonexistent' > "$g/sub/.git"
gcheck | grep -qF 'RISKY:     sub error ' || failed "git check: saw an unusable .git"
rm "$g/sub/.git"
# compart check: passes here, and fails without git's safety settings.
ccheck() { (cd "$g" && wsenv PATH="$wst/bin:$PATH" setsid -w "$@" "$SCRIPT_DIR/compart" check 2>&1); }
mkdir -p "$fh/.config/environment.d"
: > "$fh/.config/environment.d/50-bulkhead-git-safety.conf"
out="$(ccheck env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hookspath GIT_CONFIG_VALUE_0=/nonexistent)" ||
  failed "compart check: $out"
ccheck env -u GIT_CONFIG_COUNT > /dev/null && failed "compart check passed without git's safety settings"
# compart won't start a session on an unapproved change.
git -C "$g" config remote.origin.url https://example.org/x
[ -z "$( (cd "$g" && wsenv PATH="$wst/bin:$PATH" setsid -w "$SCRIPT_DIR/compart" claude 2> /dev/null))" ] ||
  failed "compart started with an unapproved git change"
ccheck env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hookspath GIT_CONFIG_VALUE_0=/nonexistent > /dev/null &&
  failed "compart check passed with an unapproved git change"
# compart dossier prints the same dossier bulkhead-workspace does.
[ "$(cd "$g" && wsenv "$SCRIPT_DIR/compart" dossier)" = "$(cd "$g" && wsenv "$SCRIPT_DIR/bulkhead-workspace" dossier)" ] ||
  failed "compart dossier"
[ "$(cd "$g" && wsenv "$SCRIPT_DIR/compart" dossier)" = "$fhp/projects/g1.dossier" ] || failed "compart dossier: printed g1's"
# When a session ends, compart runs all of compart check's checks; on
# a risky change the session made, it warns you not to run git, and
# keeps the session's exit status. Here a stand-in session plants one.
gcheck --yes > /dev/null
mkdir -p "$wst/plant-bin"
printf '#!/bin/sh\ngit config remote.y.mirror true\nexit 3\n' > "$wst/plant-bin/anon-access"
chmod 755 "$wst/plant-bin/anon-access"
status=0
out="$(cd "$g" && wsenv PATH="$wst/plant-bin:$PATH" setsid -w env -u GIT_CONFIG_COUNT "$SCRIPT_DIR/compart" sh true 2>&1)" ||
  status=$?
[ "$status" = 3 ] || failed "compart sh: kept the session's exit status ($status): $out"
printf '%s\n' "$out" | grep -q "WARNING: don't run git" || failed "compart: warned about git after a session: $out"
printf '%s\n' "$out" | grep -q "aren't in your environment" || failed "compart: ran the other checks after a session: $out"
printf '%s\n' "$out" | grep -q "not starting" && failed "compart: said it won't start after a session: $out"
printf '%s\n' "$out" | grep -q "run 'compart check' here any time" || failed "compart: reminded you of compart check: $out"
git -C "$g" config --unset remote.y.mirror
# compart's own messages go to stderr, so stdout is the command's alone.
printf '#!/bin/sh\necho hi\n' > "$wst/plant-bin/anon-access"
out="$(cd "$g" && wsenv PATH="$wst/plant-bin:$PATH" setsid -w "$SCRIPT_DIR/compart" sh true 2> /dev/null)"
[ "$out" = hi ] || failed "compart sh: stdout holds only the command's output: $out"
# g1's settings are risky on purpose, so if a later step fails, a kept
# g1 would just set off your own git checks; keep it only if it failed.
[ "$fail" -ne "$gfail" ] || rm -rf "$g" "$g.dossier"

# bulkhead-snapshot: saves tracked files' exact bytes (no repository
# attributes apply), skips a snapshot when nothing changed, writes no
# loose objects, restores (undoably), and refuses to write below a
# planted symlink or while a session runs. compart takes one at launch.
sw="$fh/projects/snap"
mkdir -p "$sw/d"
git init -q "$sw"
printf 'a\n' > "$sw/a"
printf 'b\n' > "$sw/d/b"
printf '* text eol=crlf\n' > "$sw/.gitattributes"
git -C "$sw" add -A 2> /dev/null
git -C "$sw" -c user.name=t -c user.email=t@example.org commit -q -m x
snap() { (cd "$sw" && wsenv setsid -w "$SCRIPT_DIR/bulkhead-snapshot" "$@" 2>&1); }
nsnaps() { snap list | wc -l; }
sstore="$fhp/projects/snap.dossier/snapshots"
prep "$sw" 2> /dev/null
snap list | grep -q 'no snapshots' || failed "snapshot: list with none"
printf '#!/bin/sh\n' > "$wst/plant-bin/anon-access"
(cd "$sw" && wsenv PATH="$wst/plant-bin:$PATH" setsid -w env -u GIT_CONFIG_COUNT "$SCRIPT_DIR/compart" sh true > /dev/null 2>&1) || :
[ "$(nsnaps)" = 1 ] || failed "snapshot: compart took one at launch"
snap take > /dev/null || failed "snapshot: take"
touch "$sw/a"
snap take > /dev/null || failed "snapshot: take after touch"
[ "$(nsnaps)" = 1 ] || failed "snapshot: took one with nothing changed"
first="$(snap list | awk '{ print $1 }')"
[ "$(GIT_DIR="$sstore" git cat-file -p "refs/snapshots/$first:a")" = a ] ||
  failed "snapshot: saved a's bytes as they are"
[ -z "$(find "$sstore/objects" -path '*/objects/??/*' -type f)" ] ||
  failed "snapshot: wrote loose objects"
snap refs | grep -q ' refs/heads/' || failed "snapshot: recorded the refs"
printf 'bad\n' > "$sw/a"
rm "$sw/d/b"
out="$(snap diff)"
printf '%s\n' "$out" | grep -qx '+bad' || failed "snapshot: diff showed the change: $out"
out="$(snap restore)" || failed "snapshot: restore: $out"
[ "$(cat "$sw/a")" = a ] && [ "$(cat "$sw/d/b")" = b ] || failed "snapshot: restored the files"
[ "$(nsnaps)" = 2 ] || failed "snapshot: took one before restoring"
# Only the paths you name, relative to the current directory.
printf 'bad\n' > "$sw/a"
printf 'bad\n' > "$sw/d/b"
(cd "$sw/d" && wsenv setsid -w "$SCRIPT_DIR/bulkhead-snapshot" restore "$first" b > /dev/null 2>&1) ||
  failed "snapshot: restore one path"
[ "$(cat "$sw/d/b")" = b ] && [ "$(cat "$sw/a")" = bad ] || failed "snapshot: restored only d/b"
rm -r "$sw/d"
mkdir "$wst/target"
ln -s "$wst/target" "$sw/d"
snap restore "$first" > /dev/null && failed "snapshot: restored below a symlink"
[ -z "$(ls "$wst/target")" ] || failed "snapshot: wrote through a symlink"
rm "$sw/d"
mkdir "$sw/d"
exec 9> "$fhp/projects/snap.dossier/logs/sessions.lock"
flock -s 9
snap restore > /dev/null && failed "snapshot: restored during a session"
exec 9>&-
snap restore 'HEAD;x' > /dev/null && failed "snapshot: accepted a bad name"
# Pruning keeps the newest 3, and drops older ones past 30 days.
for i in 1 2 3; do
  d="@$(($(date +%s) - (40 + i) * 86400)) +0000"
  c="$(GIT_DIR="$sstore" GIT_COMMITTER_DATE="$d" GIT_AUTHOR_DATE="$d" git -c user.name=o -c user.email=o commit-tree -m old "$(GIT_DIR="$sstore" git mktree < /dev/null)")"
  GIT_DIR="$sstore" git update-ref "refs/snapshots/2000010${i}T000000Z" "$c"
done
printf 'new\n' > "$sw/a"
snap take > /dev/null || failed "snapshot: take with old ones"
snap list | grep -q '^20000101' && failed "snapshot: kept one past 30 days"
[ "$(nsnaps)" -ge 3 ] || failed "snapshot: kept at least 3"

# compart claude refuses a shared login holding real tokens, since
# agents could read them; nono's phantoms (nono_...) are fine.
fcreds="$fh/.local/state/bulkhead/claude-credentials"
mkdir -p "$fcreds"
echo '{"claudeAiOauth": {"accessToken": "sk-ant-oat01-x", "refreshToken": "sk-ant-ort01-x"}}' > "$fcreds/.credentials.json"
[ -z "$(cargs "$fh/projects/p1")" ] || failed "compart claude accepted a real login"
(cd "$fh/projects/p1" && wsenv PATH="$wst/bin:$PATH" "$SCRIPT_DIR/compart" claude 2>&1) |
  grep -q 'holds a real Claude login' || failed "compart claude explained a real login"
echo '{"claudeAiOauth": {"accessToken": "sk-ant-oat01-x", "refreshToken": "nono_0123"}}' > "$fcreds/.credentials.json"
[ -n "$(cargs "$fh/projects/p1")" ] || failed "compart claude refused nono's phantom tokens"
rm "$fcreds/.credentials.json"
# It refuses one in the compartment's own ~/.claude too (where Claude
# kept its login before compart set CLAUDE_SECURESTORAGE_CONFIG_DIR),
# or, with no compartment, in yours.
# bulkhead-compartment makes that private copy when the agent starts,
# which these runs don't reach, so we make it here.
pclaude="$d1/state/$(printf '%s' "${fh#/}/.claude" | tr '/' '%')"
mkdir -p "$pclaude"
for f in "$pclaude/.credentials.json" "$fh/.claude/.credentials.json"; do
  echo '{"claudeAiOauth": {"accessToken": "sk-ant-oat01-x", "refreshToken": "sk-ant-ort01-x"}}' > "$f"
done
[ -z "$(cargs "$fh/projects/p1")" ] || failed "compart claude accepted a real login in the compartment"
rm "$pclaude/.credentials.json"
[ -n "$(cargs "$fh/projects/p1")" ] || failed "compart claude refused your own login in a compartment"
[ -z "$( (cd "$fh/projects/p1" && wsenv BULKHEAD_NO_COMPARTMENT=1 PATH="$wst/bin:$PATH" "$SCRIPT_DIR/compart" claude 2> /dev/null))" ] ||
  failed "compart claude accepted a real login with no compartment"
rm "$fh/.claude/.credentials.json"
# nono sets CLAUDE_SECURESTORAGE_CONFIG_DIR to "" for Claude, overriding
# set_vars, unless it inherits the variable, so compart must set it,
# even over a value you set.
mkdir -p "$wst/env-bin"
printf '#!/bin/sh\nprintf "%%s" "$CLAUDE_SECURESTORAGE_CONFIG_DIR"\n' > "$wst/env-bin/anon-access"
chmod 755 "$wst/env-bin/anon-access"
out="$( (cd "$fh/projects/p1" && wsenv CLAUDE_SECURESTORAGE_CONFIG_DIR=/elsewhere PATH="$wst/env-bin:$PATH" "$SCRIPT_DIR/compart" claude 2> /dev/null))"
[ "$out" = "$fcreds" ] || failed "compart claude set CLAUDE_SECURESTORAGE_CONFIG_DIR to '$out'"
jq -e '.environment.set_vars | has("CLAUDE_SECURESTORAGE_CONFIG_DIR") | not' nono-claude-profile.json > /dev/null ||
  failed "nono-claude-profile.json sets CLAUDE_SECURESTORAGE_CONFIG_DIR, which nono ignores"
# claude-unsandboxed refuses inside a sandbox, before running claude.
wsenv BULKHEAD_COMPARTMENT=projects-p1 PATH="$wst/bin:$PATH" ./claude-unsandboxed 2>&1 |
  grep -q 'refused: you.re inside' || failed "claude-unsandboxed ran inside a compartment"

# Moving a workspace with its dossier updates the record.
mv "$fh/projects/p1" "$fh/projects/p1b"
mv "$fh/projects/p1.dossier" "$fh/projects/p1b.dossier"
run_ws "$fh/projects/p1b" bulkhead-workspace orphans | grep -q . &&
  failed "orphans listed a moved-together workspace"
out="$(prep "$fh/projects/p1b" 2>&1)" || failed "prepare after a move"
case "$out" in *"it's now for"*) ;; *) failed "prepare noticed the move" ;; esac
[ "$(cat "$fh/projects/p1b.dossier/workspace")" = "$fhp/projects/p1b" ] ||
  failed "prepare updated the record after a move"
# Moving a workspace without its dossier leaves an orphan.
prep "$fh/sensitive/s1" 2> /dev/null
mv "$fh/sensitive/s1" "$fh/sensitive/s1b"
[ "$(run_ws "$fh/other" bulkhead-workspace orphans)" = "$fhp/sensitive/s1.dossier" ] ||
  failed "orphans listed a dossier left behind"

# Outside ~/projects and ~/sensitive, each directory is its own
# workspace, with a central dossier, so nesting puts no dossier in
# another workspace.
prep "$fh/junk" 2> /dev/null || failed "prepare in ~/junk"
prep "$fh/junk/sub" 2> /dev/null || failed "prepare in ~/junk/sub"
[ "$(cinfo root "$fh/junk/sub")" = "$fhp/junk/sub" ] || failed "a subdirectory elsewhere is its own workspace"
[ -d "$central/dir$(printf '%s' "$fhp/junk" | tr '/' '%')/state" ] || failed "prepare made a central dossier"
[ "$(stat -c %a "$central")" = 700 ] || failed "prepare made the central directory mode 700"
[ ! -e "$fh/junk.dossier" ] && [ ! -e "$fh/junk/sub.dossier" ] || failed "prepare put a dossier beside ~/junk"
# A central dossier whose workspace is gone is an orphan.
mv "$fh/junk/sub" "$fh/junk/sub2"
run_ws "$fh/other" bulkhead-workspace orphans | grep -qx "$central/dir$(printf '%s' "$fhp/junk/sub" | tr '/' '%')" ||
  failed "orphans listed a central dossier left behind"
mv "$fh/junk/sub2" "$fh/junk/sub"

# TRANSITIONAL (remove with the registry move): a registered
# workspace's old dossier beside it moves to the central directory,
# whichever directory you start in, and the registry goes.
mkdir -p "$fh/old/sub.dossier/state"
echo "$fhp/old/sub" > "$fh/old/sub.dossier/workspace"
mkdir -p "$fh/old/sub"
printf '%s\n' "$fhp/projects/p1b" "$fhp/old/sub" > "$fhp/.local/state/bulkhead/workspaces"
cinfo key "$fh/other" > /dev/null 2> /dev/null
[ -d "$central/dir$(printf '%s' "$fhp/old/sub" | tr '/' '%')/state" ] && [ ! -e "$fh/old/sub.dossier" ] ||
  failed "an old dossier moved to the central directory"
[ ! -e "$fhp/.local/state/bulkhead/workspaces" ] || failed "the registry went away"
[ -d "$fh/projects/p1b.dossier" ] || failed "a project's dossier stayed beside it"

# TRANSITIONAL (remove with prepare's migration code): an old
# .bulkhead we made moves into the dossier, as do old logs; one we
# didn't make (or that git tracks) stays, with a warning.
mkdir -p "$fh/projects/p4/.bulkhead/home%x%.claude" "$fhp/.local/state/bulkhead/logs/projects-p4"
echo '*' > "$fh/projects/p4/.bulkhead/.gitignore"
echo t > "$fh/projects/p4/.bulkhead/home%x%.claude/t"
echo l > "$fhp/.local/state/bulkhead/logs/projects-p4/nono.log"
prep "$fh/projects/p4" 2> /dev/null || failed "prepare migrating"
[ "$(cat "$fh/projects/p4.dossier/state/home%x%.claude/t" 2> /dev/null)" = t ] ||
  failed "prepare moved .bulkhead into the dossier"
[ ! -e "$fh/projects/p4/.bulkhead" ] || failed "prepare removed the old .bulkhead"
[ "$(cat "$fh/projects/p4.dossier/logs/nono.log" 2> /dev/null)" = l ] ||
  failed "prepare moved the old logs"
mkdir -p "$fh/projects/p5/.bulkhead"
echo '*' > "$fh/projects/p5/.bulkhead/.gitignore"
: > "$fh/projects/p5/.bulkhead/x"
git -C "$fh/projects/p5" init -q && git -C "$fh/projects/p5" add -f .bulkhead/x
out="$(prep "$fh/projects/p5" 2>&1)"
[ -z "$(ls -A "$fh/projects/p5.dossier/state")" ] || failed "prepare moved a tracked .bulkhead"
case "$out" in *WARNING*) ;; *) failed "prepare warned about a tracked .bulkhead" ;; esac

# TRANSITIONAL (remove with it): bulkhead-copy-claude-history copies
# a project's history in, without overwriting, into the private
# ~/.claude that the dry run names.
mkdir -p "$fh/projects/p6"
hist="$fh/.claude/projects/$(printf '%s' "$fhp/projects/p6" | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$hist/memory"
echo old > "$hist/s1.jsonl"
echo mem > "$hist/memory/MEMORY.md"
copyhist() {
  (cd "$fh/projects/p6" && wsenv PATH="$SCRIPT_DIR:$PATH" "$SCRIPT_DIR/bulkhead-copy-claude-history")
}
copyhist > /dev/null 2>&1 || failed "bulkhead-copy-claude-history ran"
claude_src="$(compart_dry "$fh/projects/p6" | grep -x "$fhp/projects/p6.dossier/state/.*%.claude")"
[ "$(cat "$claude_src/projects/${hist##*/}/memory/MEMORY.md" 2> /dev/null)" = mem ] ||
  failed "bulkhead-copy-claude-history copied memory"
echo new > "$claude_src/projects/${hist##*/}/s1.jsonl"
copyhist > /dev/null 2>&1
[ "$(cat "$claude_src/projects/${hist##*/}/s1.jsonl")" = new ] ||
  failed "bulkhead-copy-claude-history overwrote a file"

# compart pi and compart goose open the engine's port from what infer-models --url prints.
[ "$(sh "$tmp/infer-models" --url)" = "http://127.0.0.1:$INFER_PORT/v1" ] ||
  failed "infer-models --url"
# With nothing on the port (curl's status 7), it says this VM has no tunnel.
mkdir -p "$tmp/im-bin" "$tmp/im-home/.config/bulkhead"
printf '#!/bin/sh\nexit 7\n' > "$tmp/im-bin/curl"
chmod +x "$tmp/im-bin/curl"
echo k > "$tmp/im-home/.config/bulkhead/infer-api-key"
out="$(HOME="$tmp/im-home" PATH="$tmp/im-bin:$PATH" sh "$tmp/infer-models" 2>&1)" &&
  failed "infer-models succeeded with no tunnel"
case "$out" in
  *"has no tunnel"*"infer-access.sh shared"*) ;;
  *) failed "infer-models with no tunnel said: $out" ;;
esac

step "bulkhead-grant-check (files every compartment would share)"
# A stand-in nono shows one profile, "p", that grants paths to write. A
# directory nothing covers (/h/.newdir) needn't be warned about, since
# bulkhead-compartment makes it private; an uncovered file must be.
gc="$tmp/grant-check"
mkdir -p "$gc/bin" "$gc/ws"
gcws="$(cd "$gc/ws" && pwd -P)"
{
  printf '#!/bin/sh\n[ "$3" = p ] || exit 1\ncat << '"'JSON'"'\n'
  printf '{"filesystem": {"grants": [\n'
  printf '  {"access": "readwrite", "type": "file", "path": "/dev/null"},\n'
  printf '  {"access": "readwrite", "type": "directory", "path": "/proc/1/fd"},\n'
  printf '  {"access": "readwrite", "type": "directory", "path": "%s"},\n' "$gcws"
  printf '  {"access": "read", "type": "file", "path": "/h/readonly"},\n'
  printf '  {"access": "readwrite", "type": "file", "path": "/h/.cache/x"},\n'
  printf '  {"access": "write", "type": "file", "path": "/h/shared"},\n'
  printf '  {"access": "readwrite", "type": "directory", "path": "/h/.newdir"},\n'
  printf '  {"access": "readwrite", "type": "file", "path": "/h/.pi"},\n'
  printf '  {"access": "readwrite", "type": "file", "path": "/h/.private-parent"}]}}\n'
  printf 'JSON\n'
} > "$gc/bin/nono"
chmod 755 "$gc/bin/nono"
printf '%s\n' '# a comment' 'private ~/.cache' 'shared ~/shared' 'private ~/.pi/agent/sessions' 'private ~/.private-parent/x' > "$gc/paths"
grantcheck() { (cd "$gc/ws" && HOME=/h PATH="$gc/bin:$PATH" BULKHEAD_COMPARTMENT_PATHS="$gc/paths" "$SCRIPT_DIR/bulkhead-grant-check" "$@" 2>&1); }
out="$(grantcheck p missing)" && failed "bulkhead-grant-check passed uncovered paths"
[ "$(printf '%s\n' "$out" | sed 1d)" = "  p: /h/.pi
  p: /h/.private-parent" ] || failed "bulkhead-grant-check warned about: $out"
printf 'ro ~/.pi\nro ~/.private-parent\n' >> "$gc/paths"
out="$(grantcheck p)" || failed "bulkhead-grant-check warned about covered paths: $out"
# compart checks every profile it uses.
for prof in $(sed -n 's/^ *profile=//p' compart); do
  grep 'bulkhead-grant-check"' compart | grep -qF -- " $prof" || failed "compart doesn't check $prof's grants"
done
# The real profiles, where nono and its packs are installed.
if command -v nono > /dev/null && nono profile list 2> /dev/null > "$tmp/nono-profiles" && grep -q 'nolabs-ai/pi' "$tmp/nono-profiles"; then
  BULKHEAD_COMPARTMENT_PATHS=compartment-paths ./bulkhead-grant-check bulkhead-sh bulkhead-claude nolabs-ai/pi ||
    failed "compartment-paths doesn't cover the profiles' grants"
  for prof in bulkhead-sh bulkhead-claude nolabs-ai/pi; do
    shown="$(nono profile show "$prof" --json 2> /dev/null || :)"
    printf '%s' "$shown" | jq -e '.linux.af_unix_mediation == "pathname"' > /dev/null ||
      failed "nono profile $prof doesn't mediate Unix sockets (run vm-setup.sh?)"
  done
fi

step "tests/report.sh (how test scripts end)"
# A failed or stopped test keeps its scratch files for you to examine,
# says where they are, and keeps its failing status; a pass removes
# them.
for how in "report_end 1 2" false; do
  mkdir -p "$tmp/report-kept"
  status=0
  out="$(sh -c 'set -e; . ./tests/report.sh; report_begin demo; trap "report_on_exit; report_clean \"$1\"" EXIT; '"$how" sh "$tmp/report-kept" 2>&1)" || status=$?
  [ "$status" -eq 1 ] || failed "tests/report.sh: '$how' exited with $status, not 1"
  [ -e "$tmp/report-kept" ] || failed "tests/report.sh: '$how' removed its files"
  case "$out" in *"Kept $tmp/report-kept for you to examine"*) ;; *) failed "tests/report.sh: '$how' didn't say what it kept: $out" ;; esac
  rm -rf "$tmp/report-kept"
done
mkdir -p "$tmp/report-kept"
out="$(sh -c 'set -e; . ./tests/report.sh; report_begin demo; trap "report_on_exit; report_clean \"$1\"" EXIT; report_end 0 3' sh "$tmp/report-kept")"
[ "$out" = "PASSED: demo: all 3 checks passed." ] || failed "tests/report.sh: a pass said: $out"
[ ! -e "$tmp/report-kept" ] || failed "tests/report.sh: a pass kept its files"
# A pass also removes what earlier runs kept, and what they tracked,
# except runs still going (holding their lock) and paths it wouldn't
# track itself.
if command -v flock > /dev/null; then
  sb="$tmp/sweep"
  mkdir -p "$sb/demo/old" "$sb/demo/live" "$sb/demo/nolock" "$sb/out/old" "$sb/other/old"
  : > "$sb/demo/old/.report-lock"
  printf '%s\n' "$sb/out/old" "$sb/other/old" "$sb/out/.." > "$sb/demo/old/.report-paths"
  : > "$sb/demo/live/.report-lock"
  flock "$sb/demo/live/.report-lock" env -u BULKHEAD_TEST_TMPDIR TMPDIR="$sb" sh -c 'set -e; . ./tests/report.sh; report_begin demo "$1"
    o="$1/out/new"; mkdir "$o"; report_track "$o"; trap "report_on_exit; report_clean \"\$o\"" EXIT; report_end 0 1' sh "$sb" > /dev/null
  left="$(cd "$sb" && echo demo/* out/* other/*)"
  [ "$left" = "demo/live demo/nolock out/* other/old" ] || failed "tests/report.sh: a pass left $left"
fi

step "missing or empty installed files (e.g., after a crash during setup)"
# Each stops the launch, naming the file, before anything obscure fails.
: > "$tmp/empty"
mkdir -p "$tmp/elib" "$fh/projects/p9"
for v in BULKHEAD_COMPARTMENT_PATHS="$tmp/empty" BULKHEAD_NETNS_RESOLV="$tmp/empty" BULKHEAD_LIB_DIR="$tmp/elib"; do
  (cd "$fh/projects/p9" && wsenv "$v" "$SCRIPT_DIR/bulkhead-compartment" --dry-run cmd 2>&1) |
    grep -q "missing or empty, so not starting; run ./vm-setup.sh" || failed "bulkhead-compartment with $v"
done
(cd "$fh/projects/p9" && wsenv BULKHEAD_WORKSPACE_FORBIDDEN="$tmp/empty" "$SCRIPT_DIR/bulkhead-workspace" key 2>&1) |
  grep -q "missing, empty, or unreadable" || failed "bulkhead-workspace with an empty workspace-forbidden"
cp pi-next-steps.js pi-prose-style.js "$tmp/elib/"
: > "$tmp/elib/pi-models.jq"
(cd "$fh/projects/p9" && wsenv BULKHEAD_LIB_DIR="$tmp/elib" "$SCRIPT_DIR/compart" pi 2>&1) |
  grep -q "pi-models.jq is missing or empty; run ./vm-setup.sh" || failed "compart pi with an empty pi-models.jq"
(cd "$fh/projects/p9" && wsenv BULKHEAD_LIB_DIR="$tmp/elib" "$SCRIPT_DIR/compart" goose 2>&1) |
  grep -q "goose-llama-swap.jq is missing or empty" || failed "compart goose without goose-llama-swap.jq"

step "compart (usage and unknown harnesses)"
for h in --help -h help; do
  ./compart "$h" | grep -q '^Usage: compart HARNESS' || failed "compart $h"
done
for h in --help -h help; do
  ./compart policy "$h" | grep -q '^Usage: compart policy' || failed "compart policy $h"
done
for args in "policy bogus" "policy add env" "policy show x"; do
  # shellcheck disable=SC2086 # $args is meant to split.
  st=0
  ./compart $args > /dev/null 2>&1 || st=$?
  [ "$st" -eq 2 ] || failed "compart $args exited $st, not 2"
done
for h in --help "policy --help"; do
  # shellcheck disable=SC2086 # "policy --help" is meant to split.
  ./compart $h | awk 'length > 80 { bad = 1 } END { exit bad }' || failed "compart $h has lines over 80 columns"
done
for args in "" nope -x; do
  # shellcheck disable=SC2086 # "" is meant to give no arguments.
  ./compart $args > /dev/null 2>&1 && failed "compart ran with arguments '$args'"
done

step "host models (tests/test_host_models.sh)"
# initial-models.yaml and the list's rules, llama-swap's config from it,
# and infer-models and pi-models.jq on llama-swap's real listing.
{ shellcheck -x tests/test_host_models.sh && tests/test_host_models.sh; } || failed "$step_name"

step "release archive checks (archive_names_ok, unpacked_tree_ok)"
# install_release in host-setup.sh lists each release's archive with
# "tar tzf" and checks the names, then unpacks it and checks the tree.
printf '%s\n' llama-b1/ llama-b1/libllama.dylib ./x a..b/c..d | archive_names_ok ||
  failed "archive_names_ok refused good names"
for bad in /etc/x ../x a/../../x a/.. ..; do
  printf '%s\n' good "$bad" | archive_names_ok 2>/dev/null &&
    failed "archive_names_ok accepted $bad"
done
# Tarballs: one like llama.cpp's, then one per thing unpacked_tree_ok
# must refuse (tests/make_tar_fixtures.py).
python3 -I tests/make_tar_fixtures.py "$tmp/tars"
for t in "$tmp"/tars/*.tar.gz; do
  name="$(basename "$t" .tar.gz)"
  rm -rf "${tmp:?}/unpack"
  mkdir "$tmp/unpack"
  tar xzf "$t" -C "$tmp/unpack"
  tar tzf "$t" | archive_names_ok || failed "archive_names_ok refused $name's names"
  case "$name" in
    good) unpacked_tree_ok "$tmp/unpack" ||
      failed "unpacked_tree_ok refused $name" ;;
    *) ! unpacked_tree_ok "$tmp/unpack" 2>/dev/null ||
      failed "unpacked_tree_ok accepted $name" ;;
  esac
done
# stable-diffusion.cpp's release is a zip, listed with "unzip -Z1": one
# with a ".." name, and one with a symlink out.
python3 -I - "$tmp" <<'EOF'
import os, stat, sys, zipfile
def z(name, path, data, mode):
    with zipfile.ZipFile(os.path.join(sys.argv[1], name + ".zip"), "w") as f:
        i = zipfile.ZipInfo(path)
        i.create_system = 3
        i.external_attr = mode << 16
        f.writestr(i, data)
z("up", "../x", "x", stat.S_IFREG | 0o644)
z("link", "sd-server", "/bin/sh", stat.S_IFLNK | 0o777)
EOF
unzip -Z1 "$tmp/up.zip" | archive_names_ok 2>/dev/null &&
  failed "archive_names_ok accepted a zip's ../x"
rm -rf "${tmp:?}/unpack"
unzip -q "$tmp/link.zip" -d "$tmp/unpack"
unpacked_tree_ok "$tmp/unpack" 2>/dev/null &&
  failed "unpacked_tree_ok accepted a zip's symlink to /bin/sh"

step "python unit tests (tests/)"
# tests/render_helper.py renders a template in memory and imports it as a
# real module, so these exercise the actual logic (not a reimplementation
# of it) without needing a macOS host, Keychain, or network. Add new test
# files under tests/ named test_*.py and this picks them up automatically.
python3 -m unittest discover -s "$SCRIPT_DIR/tests" -v || failed "$step_name"

step "infer-watch.c (tests/test_infer_watch.sh)"
# Builds the sleep watcher against stand-ins for Apple's headers, with
# strict gcc warnings and -fanalyzer, then runs it under the sanitizers.
{ shellcheck -x tests/test_infer_watch.sh && tests/test_infer_watch.sh; } || failed "$step_name"

step "infer-doctor.sh's awk programs (tests/test_infer_doctor.sh)"
# Its flag and request summaries, on a sample command line and real
# llama-server log lines; infer-doctor.sh itself needs macOS.
{ shellcheck -x tests/test_infer_doctor.sh && tests/test_infer_doctor.sh; } || failed "$step_name"

step "speechd-piper (tests/test_speechd_piper.sh)"
# How it maps speech-dispatcher's rate and volume to Piper's, and that it
# refuses bad voice names and numbers.
{ shellcheck -x tests/test_speechd_piper.sh && tests/test_speechd_piper.sh; } || failed "$step_name"

step "manage-models.sh (tests/test_manage_models.sh)"
# Starts a list, adds and removes a generalist and a
# specialist, and updates, syncs, and prunes, on a copy of the repo with
# a stand-in for Hugging Face; and checks that bad requests change
# nothing.
{ shellcheck -x tests/test_manage_models.sh && tests/test_manage_models.sh; } || failed "$step_name"

step "tests/sleep-test.sh runs"
# It only runs on the Mac, so run both phases here with stand-ins for
# the Mac's commands. This catches mistakes that static checks can't
# see, such as a variable config.sh needs that's never set.
# (The shell ignores set -e in a subshell followed by ||, so each step
# here checks for failure itself.)
(
  mkdir -p "$tmp/sleep/bin" "$tmp/sleep/home/.config/bulkhead" \
    "$tmp/sleep/home/Library/Logs" || exit 1
  for cmd in launchctl pmset curl ioreg; do
    { printf '#!/bin/sh\necho "fake %s $*"\n' "$cmd" > "$tmp/sleep/bin/$cmd" &&
      chmod +x "$tmp/sleep/bin/$cmd"; } || exit 1
  done
  # Except that the engine lists one default model.
  printf '#!/bin/sh\ncase "$*" in\n  */v1/models) echo %s ;;\n  *) echo "fake curl $*" ;;\nesac\n' \
    "'{\"data\": [{\"id\": \"m\", \"meta\": {\"llamaswap\": {\"default\": true}}}]}'" \
    > "$tmp/sleep/bin/curl" || exit 1
  echo sk-test > "$tmp/sleep/home/.config/bulkhead/infer-api-key" || exit 1
  echo "x infer-watch: watching for sleep, wake, and power changes" \
    > "$tmp/sleep/home/Library/Logs/infer-watch.log" || exit 1
  for phase in before after; do
    if ! HOME="$tmp/sleep/home" PATH="$tmp/sleep/bin:$PATH" \
        SLEEP_TEST_OUT="$tmp/sleep/out" tests/sleep-test.sh "$phase" \
        > "$tmp/sleep/stdout" 2>&1; then
      cat "$tmp/sleep/stdout" >&2
      echo "FAILED: tests/sleep-test.sh $phase" >&2
      exit 1
    fi
  done
  if grep -E 'unbound variable|parameter not set|not found|WARNING' "$tmp/sleep/out" >&2 ||
      [ "$(grep -c '^===== ' "$tmp/sleep/out")" != 2 ]; then
    echo "FAILED: tests/sleep-test.sh's output (above, if any)" >&2
    exit 1
  fi
) || failed "$step_name"

step "jq revoke-filter logic (rotate-heroku-key.sh's auto-revoke query)"
# This is the trickiest logic in the repo, and it had a real bug once
# (matching by description instead of created_at silently revoked
# nothing on any routine same-VM rotation, since the old and new
# authorizations share an identical description). This fixture
# reproduces exactly that: two entries with the same description, one
# older, plus an unrelated third entry that must never be touched.
cat > "$tmp/fake_authorizations.json" <<'EOF'
[
  {"id": "OLD-1111-1111-1111-111111111111", "description": "bulkhead: lftux", "created_at": "2026-01-15T10:00:00-00:00"},
  {"id": "NEW-2222-2222-2222-222222222222", "description": "bulkhead: lftux", "created_at": "2026-08-28T14:30:00-00:00"},
  {"id": "OTHER-333-333-333-333333333333", "description": "Heroku Dashboard", "created_at": "2026-08-28T14:31:00-00:00"}
]
EOF
result="$(jq -r '
  [.[] | select(.description | startswith("bulkhead"))] |
  sort_by(.created_at) | reverse | .[1:] | .[] | .id
' "$tmp/fake_authorizations.json")"
[ "$result" = "OLD-1111-1111-1111-111111111111" ] ||
  failed "expected only the old entry's ID, got: $result"

step "commit-msg git hook"
# Builds the hooks directory vm-setup.sh installs, in a scratch repo
# with its own global config, and checks that the hook rejects a bad
# message, accepts a good one, ignores a "git commit -v" diff, and runs
# the repository's own hooks only once you've approved them.
(
  set -e
  mkdir -p "$tmp/bin" "$tmp/hooks"
  ln -s "$SCRIPT_DIR/check-prose-style.sh" "$tmp/bin/check-prose-style"
  cp git-commit-msg "$tmp/hooks/commit-msg"
  cp git-hook-passthrough "$tmp/hooks/passthrough"
  ln -s passthrough "$tmp/hooks/pre-commit"
  PATH="$tmp/bin:$PATH"
  GIT_CONFIG_GLOBAL="$tmp/gitconfig"
  GIT_CONFIG_NOSYSTEM=1
  export PATH GIT_CONFIG_GLOBAL GIT_CONFIG_NOSYSTEM
  git config --global user.name Test
  git config --global user.email test@example.com
  git config --global core.hooksPath "$tmp/hooks"
  # git_config_set leaves ~/.gitconfig alone (same inode) unless a value
  # changes.
  before="$(ls -i "$GIT_CONFIG_GLOBAL")"
  git_config_set user.name Test
  [ "$(ls -i "$GIT_CONFIG_GLOBAL")" = "$before" ] ||
    { echo "FAILED: git_config_set rewrote an unchanged ~/.gitconfig" >&2; exit 1; }
  git_config_set init.defaultbranch main
  [ "$(git config --global --get init.defaultbranch)" = main ] ||
    { echo "FAILED: git_config_set didn't set a new value" >&2; exit 1; }
  git init -q "$tmp/repo"
  cd "$tmp/repo"
  echo a > f
  git add f
  if git commit -q -m 'We leverage this.' 2>/dev/null; then
    echo "FAILED: commit-msg accepted a banned phrase" >&2
    exit 1
  fi
  git commit -q -m 'Add f.'
  printf '#!/bin/sh\ntouch ran-pre-commit\n' > .git/hooks/pre-commit
  printf '#!/bin/sh\ntouch ran-commit-msg\n' > .git/hooks/commit-msg
  chmod +x .git/hooks/pre-commit .git/hooks/commit-msg
  # Unapproved, the repository's own hooks don't run.
  XDG_CONFIG_HOME="$tmp/xdg"
  export XDG_CONFIG_HOME
  echo b >> f
  git commit -q -am 'Change f.' 2> "$tmp/hook-err"
  if [ -e ran-pre-commit ] || [ -e ran-commit-msg ]; then
    echo "FAILED: the repository's unapproved hooks ran" >&2
    exit 1
  fi
  grep -q "haven't approved it" "$tmp/hook-err" ||
    { echo "FAILED: no notice of a skipped hook" >&2; exit 1; }
  # Approved, they do.
  mkdir -p "$XDG_CONFIG_HOME/bulkhead"
  sha256sum "$(pwd -P)/.git/hooks/pre-commit" "$(pwd -P)/.git/hooks/commit-msg" \
    > "$XDG_CONFIG_HOME/bulkhead/approved-git-hooks"
  echo 'We leverage this.' >> f
  git add f
  GIT_EDITOR='sed -i 1s/^/Change.f./' git commit -q -v
  if [ ! -e ran-pre-commit ] || [ ! -e ran-commit-msg ]; then
    echo "FAILED: the repository's approved hooks didn't run" >&2
    exit 1
  fi
  # Changed, a hook needs a new approval.
  rm ran-pre-commit
  printf '#!/bin/sh\ntouch ran-pre-commit\n# changed\n' > .git/hooks/pre-commit
  echo c >> f
  git commit -q -am 'Change f again.' 2> /dev/null
  if [ -e ran-pre-commit ]; then
    echo "FAILED: a changed hook ran without a new approval" >&2
    exit 1
  fi
) || failed "$step_name"

step "git safety settings (tests/test_git_safety_env.sh)"
tests/test_git_safety_env.sh || failed "$step_name"

step "pi-prose-style.js"
# Checks the pi extension against the checker, with a stand-in for pi.
(
  set -e
  mkdir -p "$tmp/bin"
  ln -sf "$SCRIPT_DIR/check-prose-style.sh" "$tmp/bin/check-prose-style"
  PATH="$tmp/bin:$PATH" node tests/test_pi_prose_style.mjs
) || failed "$step_name"

step "pi-next-steps.js"
mkdir "$tmp/next-steps"
node tests/test_pi_next_steps.mjs "$tmp/next-steps" || failed "$step_name"

step "check-prose-style.sh self-test"
# Runs sample hook inputs through check-prose-style.sh and checks that
# each is allowed or denied as expected (see test-check-prose-style.sh).
bash -n test-check-prose-style.sh || failed "test-check-prose-style.sh (bash -n)"
shellcheck -x test-check-prose-style.sh || failed "$step_name"
./test-check-prose-style.sh || failed "$step_name"

step "no false alarms for nono's Claude Code hook"
# nono's plugin (nono-hook-bash.sh) tells the agent its command hit a
# sandbox block whenever a command's output matches this pattern, even
# when the match is just text in a file it printed. So we break these
# words up: in Markdown, with an entity (e.g., "Land&#108;ock"), which
# renders as the word; elsewhere, by rewording. The pattern is split
# here too, so printing this file doesn't match it.
hook_words='operation not permit''ted|permission den''ied|EP''ERM|EAC''CES|sand''box.*den''ied|land''lock'
if git grep -n -I -i -E "$hook_words" > "$tmp/hook-words"; then
  sed 's/^\([^:]*:[0-9]*\):.*/\1/' "$tmp/hook-words" >&2
  failed "these lines would set off nono's hook; break the word up (see ci.sh)"
fi

echo
report_end "$fail"
