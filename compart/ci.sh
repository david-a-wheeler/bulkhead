#!/bin/sh
# ci.sh: compart's checks: shellcheck, syntax checks, and tests of each
# command (with stand-ins for bwrap, pasta, and nono where they'd run).
# tests/compartment-test.sh, run by hand outside any sandbox, checks a
# real compartment.
#
# It needs shellcheck, dash, jq, git, python3, and flock (gawk
# optional).
#
# Usage: ./ci.sh
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

# Your own git safety settings (lib/make-git-safety-env) would beat the
# scratch git configs the tests below make.
unset GIT_CONFIG_COUNT

# shellcheck source=tests/report.sh
. "$SCRIPT_DIR/tests/report.sh"
report_begin ci "$SCRIPT_DIR"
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
# awk. The --source rules come first, so gawk parses the program but
# runs none of it.
if command -v gawk > /dev/null; then
  for f in lib/*.awk; do
    if ! out="$(gawk --posix --lint --source 'BEGIN { exit } END { exit }' -f "$f" < /dev/null 2>&1)" || [ -n "$out" ]; then
      printf '%s\n' "$out" >&2
      failed "awk lint of $f (above)"
    fi
  done
else
  echo "Skipping the awk lint check: gawk isn't installed."
fi

# Every shell script here. The harnesses are POSIX sh fragments that
# compart sources.
SCRIPTS="install.sh uninstall.sh update-broad-profile.sh bin/compart bin/compart-enter bin/compart-workspace bin/compart-git-check bin/compart-snapshot bin/compart-grant-check bin/compart-display bin/compart-display-copy lib/git-hook-passthrough lib/make-git-safety-env tests/compartment-test.sh tests/agent-network-test.sh tests/test_git_safety_env.sh harnesses/sh harnesses/claude harnesses/pi harnesses/goose"

step "shellcheck"
# shellcheck disable=SC2086
shellcheck -x -s sh $SCRIPTS || failed "$step_name"

step "dash -n"
for f in $SCRIPTS; do
  dash -n "$f" || failed "$f"
done

step "python"
for f in lib/new-session-keyring lib/snapshot-feed.py tests/compartment-sweep.py tests/net-probe.py; do
  python3 -m py_compile "$f" || failed "$f (py_compile)"
done
# new-session-keyring runs its command, and passes on its exit status.
status=0
lib/new-session-keyring sh -c 'exit 5' || status=$?
[ "$status" = 5 ] || failed "new-session-keyring's exit status ($status)"

step "nono's shared profile (profiles/default.json)"
# Every network entry is a host, or a host with endpoint rules that each
# name a method and a path (nono default-denies anything else on it).
jq -e '.network.allow_domain | length > 0 and all(
    (type == "string") or
    (type == "object" and (.domain | type == "string") and
      (.endpoints | length > 0) and
      all(.endpoints[]; (.method | type == "string") and (.path | startswith("/")))))' \
  profiles/default.json > /dev/null || failed profiles/default.json
jq -e '.network.deny_domain | length > 0 and all(type == "string")' \
  profiles/default.json > /dev/null || failed "profiles/default.json deny_domain"
# The broad profile is many GET- and HEAD-only "*.<tld>" entries.
jq -e '.meta.name == "compart-broad" and (.network.allow_domain | length > 1000 and all(
    (.domain | test("^[*][.][a-z0-9-]+$")) and
    ([.endpoints[].method] | sort == ["GET", "HEAD"])))' \
  profiles/compart-broad.json > /dev/null || failed profiles/compart-broad.json
# compart-loopback opens only port 0 (for listening) and one range,
# the same range compart keeps forwarded ports out of.
eph="$(sed -n 's/^eph_[lh][oi]=\([0-9]*\)$/\1/p' bin/compart | tr '\n' ' ')"
jq -e --arg eph "$eph" '.meta.name == "compart-loopback" and
    (keys == ["meta", "network"]) and (.network | keys == ["listen_port", "open_port_range"]) and
    .network.listen_port == [0] and
    ((.network.open_port_range | length) == 1) and
    ("\(.network.open_port_range[0][0]) \(.network.open_port_range[0][1]) " == $eph)' \
  profiles/compart-loopback.json > /dev/null || failed "profiles/compart-loopback.json (or compart's eph_lo and eph_hi)"
jq -e '.extends == "nolabs-ai/claude" and (.network.allow_domain | length > 0)' \
  profiles/compart-claude.json > /dev/null || failed profiles/compart-claude.json
# Claude's login: nono captures the real tokens (oauth_capture), and the
# shared credentials file, which Claude may write, holds the phantoms.
jq -e '.filesystem.allow[0] as $creds | .credential_providers.claude_code.type == "oauth_capture" and
    (.credential_providers.claude_code.credential_store.path | startswith($creds + "/")) and
    (.credential_routes[0].provider == "claude_code")' \
  profiles/compart-claude.json > /dev/null || failed "profiles/compart-claude.json oauth_capture"
# nono swaps phantoms only on the route it picks for a request, and
# picks the first matching route by name, so the oauth route must sort
# before nono's "_ep_HOST" routes from allow_domain (see compartments.md,
# "Claude's login").
jq -e '.credential_routes | all(.name < "_ep_")' profiles/compart-claude.json > /dev/null ||
  failed "profiles/compart-claude.json credential route name sorts after nono's _ep_ routes"
# No profile of ours grants nono's state (which holds the real tokens),
# apt's credentials (auth.conf and auth.conf.d, so we grant /etc/apt's
# other parts one by one), or anything above them.
for p in $(jq -r '.filesystem // {} | to_entries[] | select(.key != "deny" and .key != "bypass_protection") | .value[]' profiles/*.json); do
  # Literal "$HOME", as the profiles write it.
  # shellcheck disable=SC2016
  for secret in '$HOME/.local/state/nono' \
    /etc/apt/auth.conf /etc/apt/auth.conf.d; do
    case "$secret/" in
      "${p%/}"/*) failed "a nono profile grants $p, which holds $secret" ;;
    esac
  done
done
# nono doesn't mediate connecting to a Unix socket by path on Linux
# unless a profile says so, and every profile compart uses must.
for f in profiles/default.json profiles/compart-sh.json; do
  jq -e '.linux.af_unix_mediation == "pathname"' "$f" > /dev/null ||
    failed "$f doesn't turn on nono's socket mediation"
done
# nono itself can check the packs' grants too, where it and the packs
# are installed (not in GitHub's CI).
if command -v nono > /dev/null && nono profile list 2> /dev/null > "$tmp/nono-profiles" && grep -q 'nolabs-ai/pi' "$tmp/nono-profiles"; then
  for prof in ./profiles/compart-claude.json ./profiles/compart-sh.json nolabs-ai/pi; do
    for secret in "$HOME/.local/state/nono"; do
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
  profiles/compart-sh.json > /dev/null || failed profiles/compart-sh.json
step "workspaces (compart-workspace, compart-enter --dry-run, compart)"
# A fake HOME with projects/, sensitive/, and directories outside both,
# without needing bwrap. Its workspaces can't be in TMPDIR when that's
# in a dossier or /tmp, since workspace-forbidden refuses both. So
# outside a sandbox, it's in ~/.local/state/compart/ci.sh (which no
# agent can write, either); with no dossier, in the repo's .tmp/ci.sh
# (e.g., in GitHub's CI, where no agent runs).
case "$TMPDIR" in
  *.dossier/* | /tmp/*)
    if [ -z "${COMPART_KEY:-}${NONO_CAP_FILE:-}" ] && [ "${TMPDIR#/tmp/}" = "$TMPDIR" ]; then
      wsbase="$HOME/.local/state/compart/ci.sh"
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
  env -u CLAUDE_CONFIG_DIR -u COMPART_KEY -u XDG_STATE_HOME -u XDG_CONFIG_HOME -u NONO_LOG_FILE HOME="$fh" XDG_RUNTIME_DIR=/run/user/9 \
    COMPART_VIEW=full COMPART_SITE_DIR="$wst/site" "$@"
}
# A copy of compart whose compart-enter runs stub-enter, from PATH, as
# each test gives it: e.g., a stand-in that prints its arguments.
mkdir -p "$wst/site" "$wst/c"
cp -R bin lib harnesses "$wst/c/"
printf '#!/bin/sh\nexec stub-enter "$@"\n' > "$wst/c/bin/compart-enter"
cbin="$wst/c/bin"
# run_ws DIR COMMAND [ARG...]: run one of this repo's scripts in DIR.
run_ws() {
  (cd "$1" && shift && wsenv "$SCRIPT_DIR/bin/$@")
}
cinfo() { wsenv bin/compart-workspace "$@"; }
compart_dry() { run_ws "$1" compart-enter --dry-run cmd 'a b'; }
prep() { run_ws "$1" compart-workspace prepare --yes > /dev/null; }
central="$fhp/.local/state/compart/dossiers"

# Keys, roots, and where the dossier goes.
[ "$(cinfo key "$fh/projects/p1/sub")" = projects-p1 ] || failed "workspace key under ~/projects"
[ "$(cinfo key "$fh/sensitive/s1")" = sensitive-s1 ] || failed "workspace key under ~/sensitive"
[ "$(cinfo key "$fh/other")" = "dir$(printf '%s' "$fhp/other" | tr '/' '%')" ] ||
  failed "workspace key elsewhere"
[ "$(cinfo dossier "$fh/projects/p1/sub")" = "$fhp/projects/p1.dossier" ] ||
  failed "workspace dossier beside it"
[ "$(cinfo dossier "$fh/other")" = "$central/dir$(printf '%s' "$fhp/other" | tr '/' '%')" ] ||
  failed "workspace dossier elsewhere is central"
cinfo bogus "$fh/other" 2> /dev/null && failed "compart-workspace accepted a bad command"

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
[ "$(run_ws "$fh/projects/p1/sub" compart-workspace prepare 2> /dev/null)" = "$fhp/projects/p1.dossier" ] ||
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
(cd "$fh/other" && wsenv setsid -w "$SCRIPT_DIR/bin/compart-workspace" prepare > /dev/null 2>&1) &&
  failed "prepare made a central dossier without asking"
[ ! -e "$central/dir$(printf '%s' "$fhp/other" | tr '/' '%')" ] ||
  failed "prepare refused but made the dossier anyway"
(cd "$fh/projects/p1" && wsenv setsid -w "$SCRIPT_DIR/bin/compart-workspace" prepare > /dev/null 2>&1) ||
  failed "prepare asked under ~/projects"

# A dossier that isn't a directory you own (here, a symlink) is refused.
mkdir -p "$fh/projects/p3" "$wst/elsewhere"
ln -s "$wst/elsewhere" "$fh/projects/p3.dossier"
prep "$fh/projects/p3" 2> /dev/null && failed "prepare used a symlinked .dossier"

# The dry run binds the private ~/.claude from the dossier's state.
out="$(compart_dry "$fh/projects/p1/sub")"
[ "$(printf '%s\n' "$out" | head -n 1)" = "key: projects-p1" ] || failed "compartment key"
printf '%s\n' "$out" | tail -n 4 | tr '\n' '|' | grep -qx -- "--|$SCRIPT_DIR/lib/new-session-keyring|cmd|a b|" ||
  failed "compartment command passthrough"
# Its hostname is "c-" and at most 8 characters of the workspace's name,
# with no character a hostname can't have, and no trailing hyphen.
printf '%s\n' "$out" | tr '\n' '|' | grep -qF -- "|--unshare-uts|--hostname|c-p1|" || failed "compartment hostname"
mkdir -p "$fh/projects/,My_Long.Project"
compart_dry "$fh/projects/,My_Long.Project" | tr '\n' '|' | grep -qF -- "|--hostname|c-My-Long|" ||
  failed "compartment hostname of a long name"
# /tmp is the compartment's own, in its dossier, and so is TMPDIR,
# whatever TMPDIR was; nothing in the workspace (which its agent
# controls, e.g., a .tmp that's a symlink) is mounted at /tmp.
ln -s "$fh/projects/p1.dossier/policy" "$fh/projects/p1/sub/.tmp"
(cd "$fh/projects/p1/sub" && TMPDIR="$fh" wsenv "$SCRIPT_DIR/bin/compart-enter" --dry-run cmd) |
  tr '\n' '|' > "$tmp/dry"
grep -qF -- "|--setenv|TMPDIR|/tmp|" "$tmp/dry" || failed "compartment TMPDIR is /tmp"
grep -qF -- "|--bind|$fhp/projects/p1.dossier/state/tmp|/tmp|" "$tmp/dry" || failed "compartment /tmp is in the dossier"
grep -qF -- ".tmp|" "$tmp/dry" && failed "compartment mounts something from a .tmp"
rm "$fh/projects/p1/sub/.tmp"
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
(cd "$fh/projects/p1" && wsenv env XDG_RUNTIME_DIR="$fh/run" "$SCRIPT_DIR/bin/compart-enter" --tidy) ||
  failed "compart-enter --tidy"
[ "$(cd "$piagent" && ls -A | tr '\n' ' ')" = "settings.json themes " ] ||
  failed "compart-enter --tidy left: $(ls -A "$piagent" | tr '\n' ' ')"
rm -r "$fh/.pi" "$fh/run"
# Its own /dev, /run, and keyring, and no list of our keys.
dry="$(printf '%s\n' "$out" | tr '\n' '|')"
for want in "|--dev|/dev|--tmpfs|/dev/shm|" "|--tmpfs|/run|" "|--perms|0700|--dir|/run/user/9|" \
  "|--ro-bind|$fhp/projects/p1.dossier/state/no-listener.sock|/run/nscd/socket|" \
  "|--ro-bind|$fhp/projects/p1.dossier/state/no-listener.sock|/run/dbus/system_bus_socket|" "|--dev-bind|/dev/null|/proc/keys|" "|--dev-bind|/dev/null|/proc/key-users|" \
  "|--|$SCRIPT_DIR/lib/new-session-keyring|cmd|a b|"; do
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
npdry() { (cd "$fh/projects/p1" && wsenv PATH="$wst/np-bin:$PATH" "$SCRIPT_DIR/bin/compart-enter" --dry-run --nono-profile "$1" cmd 2>&1) | tr '\n' '|'; }
npout="$(npdry good)"
newtool="$fhp/projects/p1.dossier/state/$(printf '%s' "${fh#/}/.newtool" | tr '/' '%')"
case "$npout" in *"|--bind|$newtool|$fh/.newtool|"*) ;; *) failed "an uncovered writable directory isn't private: $npout" ;; esac
[ "$(printf '%s' "$npout" | grep -o "|$fh/.cache|" | wc -l)" -eq 1 ] || failed "a covered writable directory was mounted twice: $npout"
case "$npout" in *"|$fh/.readonly|"*) failed "a read-only grant was made private: $npout" ;; esac
npdry holdsws | grep -q "holds the workspace" || failed "a grant holding the workspace didn't stop the launch"
npdry missing | grep -q "not starting" || failed "a profile nono can't show didn't stop the launch"
npdry nogrants | grep -q "not starting" || failed "a profile with no grant list didn't stop the launch"
# The allowlist view (COMPART_VIEW=allowlist) starts empty and binds
# in only the grants: read-only ones read-only, an uncovered writable
# directory as a private copy (as before), and the workspace after
# them. It needs the profile, and refuses an unknown view.
avout="$( (cd "$fh/projects/p1" && wsenv COMPART_VIEW=allowlist PATH="$wst/np-bin:$PATH" \
  "$SCRIPT_DIR/bin/compart-enter" --dry-run --nono-profile good cmd 2>&1) | tr '\n' '|')"
case "$avout" in *"|--dev-bind|/|/|"*) failed "the allowlist view binds the whole filesystem: $avout" ;; esac
case "$avout" in *"|--unshare-pid|--proc|/proc|"*) ;; *) failed "the allowlist view lacks its own /proc: $avout" ;; esac
case "$avout" in *"|--ro-bind-try|$fh/.readonly|$fh/.readonly|"*) ;; *) failed "the allowlist view doesn't bind a read grant read-only: $avout" ;; esac
case "$avout" in *"|--bind|$newtool|$fh/.newtool|"*) ;; *) failed "the allowlist view doesn't make a writable directory private: $avout" ;; esac
case "$avout" in *"|$fh/.readonly|"*"|--bind|$fhp/projects/p1|$fhp/projects/p1|"*) ;; *) failed "the allowlist view binds the workspace before the grants: $avout" ;; esac
case "$avout" in *"|--bind-try|$fh/.local/state/compart/claude-credentials|"*) ;; *) failed "the allowlist view doesn't bind what's shared on purpose: $avout" ;; esac
case "$avout" in *"-bind-try|/run|"*) failed "the allowlist view binds back the VM's /run: $avout" ;; esac
# SSSD's socket gets the stand-in too, but only where / is ours.
case "$avout" in *"|--ro-bind|$fhp/projects/p1.dossier/state/no-listener.sock|/var/lib/sss/pipes/nss|"*) ;; *) failed "the allowlist view lacks SSSD's stand-in socket: $avout" ;; esac
case "$dry" in *"|/var/lib/sss/pipes/nss|"*) failed "the full view binds SSSD's stand-in socket into the VM's /var/lib" ;; esac
# glibc reaches nscd through /var/run, so its symlink must be there
# (where we can list /var, as compart-enter can outside a sandbox).
if [ -L /var/run ] && ls /var > /dev/null 2>&1; then
  case "$avout" in *"|--symlink|$(readlink /var/run)|/var/run|"*) ;; *) failed "the allowlist view lacks the /var/run symlink: $avout" ;; esac
fi
(cd "$fh/projects/p1" && wsenv COMPART_VIEW=allowlist "$SCRIPT_DIR/bin/compart-enter" --dry-run cmd 2>&1) |
  grep -q "needs --nono-profile" || failed "the allowlist view started without a profile"
# The allowlist view is the default; --tidy builds no view, so it needs
# no profile.
(cd "$fh/projects/p1" && wsenv env -u COMPART_VIEW "$SCRIPT_DIR/bin/compart-enter" --dry-run cmd 2>&1) |
  grep -q "needs --nono-profile" || failed "the allowlist view isn't the default"
(cd "$fh/projects/p1" && wsenv env -u COMPART_VIEW XDG_RUNTIME_DIR="$fh/run" "$SCRIPT_DIR/bin/compart-enter" --tidy) ||
  failed "compart-enter --tidy needed a profile"
(cd "$fh/projects/p1" && wsenv COMPART_VIEW=nope "$SCRIPT_DIR/bin/compart-enter" --dry-run cmd > /dev/null 2>&1) &&
  failed "compart-enter accepted COMPART_VIEW=nope"
rm -r "$fh/.newtool"
# The network namespace: pasta forwards nothing, unless asked.
printf '%s\n' "$out" | sed -n 2p | grep -qx pasta || failed "compartment runs under pasta"
for opt in --tcp-ports --udp-ports --udp-ns --tcp-ns --map-host-loopback --map-guest-addr; do
  printf '%s\n' "$out" | tr '\n' '|' | grep -qF -- "|$opt|none|" || failed "compartment pasta $opt none"
done
(cd "$fh/projects/p1/sub" && wsenv "$SCRIPT_DIR/bin/compart-enter" --dry-run \
  --forward-port 8089 --forward-port 8090 cmd) | tr '\n' '|' |
  grep -qF -- "|--tcp-ns|8089,8090|" || failed "compartment forwards ports"
(cd "$fh/projects/p1/sub" && wsenv "$SCRIPT_DIR/bin/compart-enter" --dry-run \
  --forward-port 80x cmd) > /dev/null 2>&1 && failed "compartment forwarded a bad port"
(cd "$fh/projects/p1/sub" && wsenv "$SCRIPT_DIR/bin/compart-enter" --dry-run \
  --expose-port 3000 --expose-port 4000 cmd) | tr '\n' '|' |
  grep -qF -- "|--tcp-ports|127.0.0.1/3000,4000|--host-lo-to-ns-lo|" || failed "compartment exposes ports"
for bad in 80x 010 ''; do
  (cd "$fh/projects/p1/sub" && wsenv "$SCRIPT_DIR/bin/compart-enter" --dry-run \
    --expose-port "$bad" cmd) > /dev/null 2>&1 && failed "compartment exposed the port '$bad'"
done
# The display's socket directory is bound read-only; only absolute.
(cd "$fh/projects/p1/sub" && wsenv "$SCRIPT_DIR/bin/compart-enter" --dry-run \
  --display-dir /run/user/9/d/socket cmd) | tr '\n' '|' |
  grep -qF -- "|--ro-bind|/run/user/9/d/socket|/run/user/9/d/socket|" ||
  failed "compartment binds the display directory read-only"
(cd "$fh/projects/p1/sub" && wsenv "$SCRIPT_DIR/bin/compart-enter" --dry-run \
  --display-dir d/socket cmd) > /dev/null 2>&1 && failed "compartment took a relative display directory"

# compart's command line, with a stand-in stub-enter that prints its
# arguments: nono's options for the workspace (the inbox read-only, the
# outbox read-write, and local ports), and compart-enter's.
d1="$fhp/projects/p1.dossier"
[ -d "$d1/inbox" ] && [ -d "$d1/outbox" ] || failed "prepare made inbox and outbox"
for f in local-ports expose-ports forward-ports env; do
  grep -q '^#' "$d1/policy/$f" && ! grep -q '^[^#]' "$d1/policy/$f" ||
    failed "prepare made a commented $f"
done
mkdir -p "$wst/bin"
printf '#!/bin/sh\nprintf "%%s|" "$@"\n' > "$wst/bin/stub-enter"
chmod 755 "$wst/bin/stub-enter"
# cargs DIR [CLAUDE-ARG...]: print compart claude's command line.
cargs() {
  d="$1"
  shift
  (cd "$d" && wsenv PATH="$wst/bin:$PATH" "$cbin/compart" claude "$@" 2> /dev/null)
}
nono_head="nono|run|--profile|compart-claude|--allow-cwd|--extends|compart-loopback"
inout="--log-file|$d1/logs/nono.log|--read|$d1/inbox|--read|$d1/outbox|--write|$d1/outbox"
[ "$(cargs "$fh/projects/p1" x)" = "--nono-profile|compart-claude|$nono_head|--extends|compart-broad|$inout|--|claude|x|" ] ||
  failed "compart: nono options: $(cargs "$fh/projects/p1" x)"
# compart sh runs a command, or your $SHELL, under compart-sh.
(cd "$fh/projects/p1" && wsenv PATH="$wst/bin:$PATH" "$cbin/compart" sh ls -l 2> /dev/null) |
  grep -qF -- "nono|run|--profile|compart-sh|--allow-cwd|--extends|compart-loopback|" || failed "compart sh: profile"
(cd "$fh/projects/p1" && wsenv PATH="$wst/bin:$PATH" "$cbin/compart" sh ls -l 2> /dev/null) |
  grep -q -- '|--|ls|-l|$' || failed "compart sh: command"
(cd "$fh/projects/p1" && wsenv PATH="$wst/bin:$PATH" SHELL=/bin/myshell "$cbin/compart" sh 2> /dev/null) |
  grep -q -- '|--|/bin/myshell|$' || failed "compart sh: \$SHELL"
case "$(cargs "$fh/sensitive/s1")" in
  *compart-broad*) failed "compart used compart-broad under ~/sensitive" ;;
  *"|--extends|compart-loopback|"*) ;;
  *) failed "compart didn't use compart-loopback under ~/sensitive" ;;
esac
cp "$d1/policy/local-ports" "$wst/local-ports"
cp "$d1/policy/expose-ports" "$wst/expose-ports"
printf '8089\n\n# a dev server\n3000' >> "$d1/policy/local-ports"
echo 4000 >> "$d1/policy/expose-ports"
[ "$(cargs "$fh/projects/p1")" = "--nono-profile|compart-claude|--expose-port|4000|$nono_head|--extends|compart-broad|$inout|--open-port|8089|--open-port|3000|--open-port|4000|--|claude|" ] ||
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
[ "$(cargs "$fh/projects/p1")" = "--nono-profile|compart-claude|--forward-port|5432|$nono_head|--extends|compart-broad|$inout|--open-port|5432|--|claude|" ] ||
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
printf '#!/bin/sh\nprintf "%%s|" "P=${PGHOST-unset}" "F=${FOO-unset}"\n' > "$wst/ebin/stub-enter"
chmod 755 "$wst/ebin/stub-enter"
eargs() { (cd "$fh/projects/p1" && wsenv PATH="$wst/ebin:$PATH" "$cbin/compart" claude 2> /dev/null); }
printf 'PGHOST=127.0.0.1\n# a comment\nFOO=a b=c $HOME\n' >> "$d1/policy/env"
[ "$(eargs)" = 'P=127.0.0.1|F=a b=c $HOME|' ] || failed "compart: env: $(eargs)"
for bad in NONO_PROFILE=x COMPART_VIEW=full 1A=b A-B=c noequals =x; do
  cp "$wst/env" "$d1/policy/env"
  printf '%s\n' "$bad" >> "$d1/policy/env"
  [ -z "$(eargs)" ] || failed "compart accepted '$bad' in env"
done
cp "$wst/env" "$d1/policy/env"
# Your credentials don't reach the session; your site's env.sh runs
# after they're removed, and may set and remove more; and the session's
# caches are the directory's own.
mkdir -p "$wst/sbin"
printf '#!/bin/sh\nprintf "%%s|" "S=${SSH_AUTH_SOCK-unset}" "G=${GH_TOKEN-unset}" "M=${MINE-unset}" "X=${SITE_X-unset}" "C=$XDG_CACHE_HOME"\n' > "$wst/sbin/stub-enter"
chmod 755 "$wst/sbin/stub-enter"
sargs() { (cd "$fh/projects/p1" && wsenv PATH="$wst/sbin:$PATH" SSH_AUTH_SOCK=/s GH_TOKEN=g MINE=m "$cbin/compart" claude 2> /dev/null); }
[ "$(sargs)" = "S=unset|G=unset|M=m|X=unset|C=$fh/projects/p1/.cache|" ] ||
  failed "compart: credentials and site env: $(sargs)"
printf 'SITE_X=x\nexport SITE_X\nunset MINE\n' > "$wst/site/env.sh"
[ "$(sargs)" = "S=unset|G=unset|M=unset|X=x|C=$fh/projects/p1/.cache|" ] ||
  failed "compart: site env.sh: $(sargs)"
rm "$wst/site/env.sh"
# A site's harness replaces compart's, or adds one; a name can't reach
# outside the harness directories.
mkdir -p "$wst/site/harnesses"
printf 'profile=site-claude\n[ "$harness_mode" = run ] || return 0\nset -- -- site-claude "$@"\n' > "$wst/site/harnesses/claude"
case "$(cargs "$fh/projects/p1" x)" in
  *"|--profile|site-claude|"*"|--|site-claude|x|") ;;
  *) failed "compart: a site's harness: $(cargs "$fh/projects/p1" x)" ;;
esac
(cd "$fh/projects/p1" && wsenv "$cbin/compart" --help) | grep -q 'one of: claude goose pi sh $' ||
  failed "compart --help lists the harnesses"
rm -r "$wst/site/harnesses"
for bad in ../bin/compart-workspace README .hidden ''; do
  (cd "$fh/projects/p1" && wsenv PATH="$wst/bin:$PATH" "$cbin/compart" "$bad" > /dev/null 2>&1) &&
    failed "compart ran the harness '$bad'"
done
# approvals: prepare's says ask; none turns off Claude's prompts (and
# its one-time question), but not under ~/sensitive.
[ "$(grep -v '^#' "$d1/policy/approvals")" = ask ] || failed "prepare made approvals ask"
sed 's/^ask$/none/' "$wst/approvals" > "$d1/policy/approvals"
skip_prompt='{"skipDangerousMode''PermissionPrompt":true}'
[ "$(cargs "$fh/projects/p1" x)" = "--nono-profile|compart-claude|$nono_head|--extends|compart-broad|$inout|--|claude|--dangerously-skip-permissions|--settings|$skip_prompt|x|" ] ||
  failed "compart: approvals none: $(cargs "$fh/projects/p1" x)"
[ "$(cargs "$fh/projects/p1" --continue)" = "--nono-profile|compart-claude|$nono_head|--extends|compart-broad|$inout|--|claude|--dangerously-skip-permissions|--settings|$skip_prompt|--continue|" ] ||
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
out="$(cd "$fh/projects/p1" && wsenv PATH="$wst/bin:$wst/nbin:$PATH" "$cbin/compart" claude 2> /dev/null)"
[ "$out" = "--nono-extra|$nx|--nono-profile|compart-claude|nono|run|--profile|$nx|--extends|compart-claude|--allow-cwd|--extends|compart-loopback|--extends|compart-broad|$inout|--|claude|" ] ||
  failed "compart: nono-profile.json: $out"
printf '#!/bin/sh\nexit 1\n' > "$wst/nbin/nono"
[ -z "$(cd "$fh/projects/p1" && wsenv PATH="$wst/bin:$wst/nbin:$PATH" "$cbin/compart" claude 2> /dev/null)" ] ||
  failed "compart used a nono-profile.json nono can't read"
rm "$nx"
printf '#!/bin/sh\necho %s\n' "'{\"filesystem\":{\"grants\":[]}}'" > "$wst/nbin/nono"
(cd "$fh/projects/p1/sub" && wsenv PATH="$wst/nbin:$PATH" "$SCRIPT_DIR/bin/compart-enter" --dry-run \
  --nono-profile compart-claude --nono-extra /x/policy/nono-profile.json cmd) | tr '\n' '|' |
  grep -qF -- "|--ro-bind|/x/policy/nono-profile.json|/x/policy/nono-profile.json|" ||
  failed "compartment binds nono-profile.json read-only"
(cd "$fh/projects/p1/sub" && wsenv "$SCRIPT_DIR/bin/compart-enter" --dry-run \
  --nono-extra x.json cmd) > /dev/null 2>&1 && failed "compartment took a relative --nono-extra"
# compart policy: show, add, remove, and set, each saying what it did.
pol() { (cd "$fh/projects/p1" && wsenv "$cbin/compart" policy "$@"); }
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

# compart's display (compart-display). The title names the workspace,
# with only plain characters, since it goes into weston.ini.
[ "$(run_ws "$fh/projects/p1" compart-display title)" = "Weston Compositor - WL Compartment p1" ] ||
  failed "display: title"
mkdir -p "$fh/projects/a\$(x);b"
[ "$(run_ws "$fh/projects/a\$(x);b" compart-display title)" = "Weston Compositor - WL Compartment a__x__b" ] ||
  failed "display: title kept odd characters"
# Without a desktop's socket, there's no display, and no WAYLAND_DISPLAY
# or DISPLAY in the compartment.
mkdir -p "$wst/dbin"
printf '#!/bin/sh\nprintf "%%s|" "$@" "W=${WAYLAND_DISPLAY-unset}" "D=${DISPLAY-unset}" "G=${GDK_BACKEND-unset}" "S=${GSETTINGS_BACKEND-unset}" "I=${GTK_IM_MODULE-unset}" "Q=${QT_IM_MODULE-unset}"\n' > "$wst/dbin/stub-enter"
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
    -u QT_IM_MODULE -u QT_IM_MODULES -u XMODIFIERS XDG_RUNTIME_DIR="$dr" DISPLAY=:0 PATH="$wst/dbin:$PATH" "$@" "$cbin/compart" claude 2> /dev/null)
}
case "$(dcompart env WAYLAND_DISPLAY=wayland-0)" in
  *--display-dir* | *--allow-unix-socket-dir*) failed "display: given with no desktop" ;;
  *"|W=unset|D=unset|G=unset|S=unset|I=unset|Q=unset|") ;;
  *) failed "display: variables with no desktop: $(dcompart env WAYLAND_DISPLAY=wayland-0)" ;;
esac
# With one, each launch gets the compartment's own socket directory,
# read-only (compart-enter) and for nono to connect in, and the
# Wayland variables. The last session stops the display's launcher;
# another session (here, holding the lock around compart) keeps it.
dsock="$dr/compart-display/$(printf '%s' projects-p1 | sha256sum | cut -c 1-16)/socket"
if ! command -v systemd-socket-activate > /dev/null || [ "${#dsock}" -gt 96 ]; then
  echo "SKIPPED: compart's display (no systemd-socket-activate, or $dsock is too long for a socket)."
else
  python3 -I -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$dr/wayland-0"
  # compart's own commands run no code in the compartment, so no display.
  for c in check dossier; do
    (cd "$fh/projects/p1" && wsenv XDG_RUNTIME_DIR="$dr" WAYLAND_DISPLAY=wayland-0 PATH="$wst/dbin:$PATH" \
      "$cbin/compart" "$c" > /dev/null 2>&1) || :
  done
  [ ! -e "$dr/compart-display" ] || failed "display: given to compart check or dossier"
  out="$(dcompart env WAYLAND_DISPLAY=wayland-0 QT_IM_MODULE=ibus)"
  case "$out" in *"|--display-dir|$dsock|"*) ;; *) failed "display: compartment option: $out" ;; esac
  case "$out" in *"|--allow-unix-socket-dir|$dsock|"*) ;; *) failed "display: nono option: $out" ;; esac
  case "$out" in *"|W=$dsock/wayland-0|D=unset|G=wayland|S=memory|I=simple|Q=unset|") ;; *) failed "display: variables: $out" ;; esac
  grep -q "waiting for a program" "$d1/logs/display.log" 2> /dev/null || failed "display: never started"
  [ ! -e "$dsock/wayland-0" ] || failed "display: the last session didn't stop it"
  dcompart flock -s "$d1/logs/sessions.lock" env WAYLAND_DISPLAY=wayland-0 > /dev/null
  [ -S "$dsock/wayland-0" ] || failed "display: stopped while another session ran"
  (cd "$fh/projects/p1" && wsenv XDG_RUNTIME_DIR="$dr" WAYLAND_DISPLAY=wayland-0 PATH="$wst/dbin:$PATH" \
    "$SCRIPT_DIR/bin/compart-display" stop) || failed "display: stop"
  [ ! -e "$dsock/wayland-0" ] || failed "display: stop left the socket"
  flock -n "${dsock%/socket}/run.lock" true || failed "display: stop left the launcher running"
fi

# compart-git-check: the first run records a workspace's repositories'
# settings; then any change (here, run with no terminal) makes it
# refuse, explaining what it can do, until you approve it. setsid
# drops the terminal, so it can't ask.
[ -d "$d1/git" ] || failed "prepare made git/"
gfail="$fail"
TAB="$(printf '\t')"
g="$fh/projects/g1"
mkdir -p "$g"
git init -q "$g"
gcheck() { (cd "$g" && wsenv setsid -w "$SCRIPT_DIR/bin/compart-git-check" "$@" 2>&1); }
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
# A repository below a .tmp is searched for too (a compartment's /tmp
# isn't there anymore, and an agent could hide a repository there).
git init -q "$g/sub/.tmp/scratch"
git -C "$g/sub/.tmp/scratch" config alias.st '!true'
out="$(gcheck)" && failed "git check: missed a risky repository in .tmp"
gcheck --yes > /dev/null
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
ccheck() { (cd "$g" && wsenv PATH="$wst/bin:$PATH" setsid -w "$@" "$cbin/compart" check 2>&1); }
mkdir -p "$fh/.config/environment.d"
: > "$fh/.config/environment.d/50-compart-git-safety.conf"
out="$(ccheck env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hookspath GIT_CONFIG_VALUE_0=/nonexistent)" ||
  failed "compart check: $out"
ccheck env -u GIT_CONFIG_COUNT > /dev/null && failed "compart check passed without git's safety settings"
# compart won't start a session on an unapproved change.
git -C "$g" config remote.origin.url https://example.org/x
[ -z "$( (cd "$g" && wsenv PATH="$wst/bin:$PATH" setsid -w "$cbin/compart" claude 2> /dev/null))" ] ||
  failed "compart started with an unapproved git change"
ccheck env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hookspath GIT_CONFIG_VALUE_0=/nonexistent > /dev/null &&
  failed "compart check passed with an unapproved git change"
# compart dossier prints the same dossier compart-workspace does.
[ "$(cd "$g" && wsenv "$cbin/compart" dossier)" = "$(cd "$g" && wsenv "$SCRIPT_DIR/bin/compart-workspace" dossier)" ] ||
  failed "compart dossier"
[ "$(cd "$g" && wsenv "$cbin/compart" dossier)" = "$fhp/projects/g1.dossier" ] || failed "compart dossier: printed g1's"
# When a session ends, compart runs all of compart check's checks; on
# a risky change the session made, it warns you not to run git, and
# keeps the session's exit status. Here a stand-in session plants one.
gcheck --yes > /dev/null
mkdir -p "$wst/plant-bin"
printf '#!/bin/sh\ngit config remote.y.mirror true\nexit 3\n' > "$wst/plant-bin/stub-enter"
chmod 755 "$wst/plant-bin/stub-enter"
status=0
out="$(cd "$g" && wsenv PATH="$wst/plant-bin:$PATH" setsid -w env -u GIT_CONFIG_COUNT "$cbin/compart" sh true 2>&1)" ||
  status=$?
[ "$status" = 3 ] || failed "compart sh: kept the session's exit status ($status): $out"
printf '%s\n' "$out" | grep -q "WARNING: don't run git" || failed "compart: warned about git after a session: $out"
printf '%s\n' "$out" | grep -q "aren't in your environment" || failed "compart: ran the other checks after a session: $out"
printf '%s\n' "$out" | grep -q "not starting" && failed "compart: said it won't start after a session: $out"
printf '%s\n' "$out" | grep -q "run 'compart check' here any time" || failed "compart: reminded you of compart check: $out"
git -C "$g" config --unset remote.y.mirror
# compart's own messages go to stderr, so stdout is the command's alone.
printf '#!/bin/sh\necho hi\n' > "$wst/plant-bin/stub-enter"
out="$(cd "$g" && wsenv PATH="$wst/plant-bin:$PATH" setsid -w "$cbin/compart" sh true 2> /dev/null)"
[ "$out" = hi ] || failed "compart sh: stdout holds only the command's output: $out"
# g1's settings are risky on purpose, so if a later step fails, a kept
# g1 would just set off your own git checks; keep it only if it failed.
[ "$fail" -ne "$gfail" ] || rm -rf "$g" "$g.dossier"

# compart-snapshot: saves tracked files' exact bytes (no repository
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
snap() { (cd "$sw" && wsenv setsid -w "$SCRIPT_DIR/bin/compart-snapshot" "$@" 2>&1); }
nsnaps() { snap list | wc -l; }
sstore="$fhp/projects/snap.dossier/snapshots"
prep "$sw" 2> /dev/null
snap list | grep -q 'no snapshots' || failed "snapshot: list with none"
printf '#!/bin/sh\n' > "$wst/plant-bin/stub-enter"
(cd "$sw" && wsenv PATH="$wst/plant-bin:$PATH" setsid -w env -u GIT_CONFIG_COUNT "$cbin/compart" sh true > /dev/null 2>&1) || :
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
(cd "$sw/d" && wsenv setsid -w "$SCRIPT_DIR/bin/compart-snapshot" restore "$first" b > /dev/null 2>&1) ||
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
fcreds="$fh/.local/state/compart/claude-credentials"
mkdir -p "$fcreds"
echo '{"claudeAiOauth": {"accessToken": "sk-ant-oat01-x", "refreshToken": "sk-ant-ort01-x"}}' > "$fcreds/.credentials.json"
[ -z "$(cargs "$fh/projects/p1")" ] || failed "compart claude accepted a real login"
(cd "$fh/projects/p1" && wsenv PATH="$wst/bin:$PATH" "$cbin/compart" claude 2>&1) |
  grep -q 'holds a real Claude login' || failed "compart claude explained a real login"
echo '{"claudeAiOauth": {"accessToken": "sk-ant-oat01-x", "refreshToken": "nono_0123"}}' > "$fcreds/.credentials.json"
[ -n "$(cargs "$fh/projects/p1")" ] || failed "compart claude refused nono's phantom tokens"
rm "$fcreds/.credentials.json"
# It refuses one in the compartment's own ~/.claude too (where Claude
# kept its login before compart set CLAUDE_SECURESTORAGE_CONFIG_DIR),
# or, with no compartment, in yours.
# compart-enter makes that private copy when the agent starts,
# which these runs don't reach, so we make it here.
pclaude="$d1/state/$(printf '%s' "${fh#/}/.claude" | tr '/' '%')"
mkdir -p "$pclaude"
for f in "$pclaude/.credentials.json" "$fh/.claude/.credentials.json"; do
  echo '{"claudeAiOauth": {"accessToken": "sk-ant-oat01-x", "refreshToken": "sk-ant-ort01-x"}}' > "$f"
done
[ -z "$(cargs "$fh/projects/p1")" ] || failed "compart claude accepted a real login in the compartment"
rm "$pclaude/.credentials.json"
[ -n "$(cargs "$fh/projects/p1")" ] || failed "compart claude refused your own login in a compartment"
[ -z "$( (cd "$fh/projects/p1" && wsenv COMPART_DISABLE=1 PATH="$wst/bin:$PATH" "$cbin/compart" claude 2> /dev/null))" ] ||
  failed "compart claude accepted a real login with no compartment"
rm "$fh/.claude/.credentials.json"
# nono sets CLAUDE_SECURESTORAGE_CONFIG_DIR to "" for Claude, overriding
# set_vars, unless it inherits the variable, so compart must set it,
# even over a value you set.
mkdir -p "$wst/env-bin"
printf '#!/bin/sh\nprintf "%%s" "$CLAUDE_SECURESTORAGE_CONFIG_DIR"\n' > "$wst/env-bin/stub-enter"
chmod 755 "$wst/env-bin/stub-enter"
out="$( (cd "$fh/projects/p1" && wsenv CLAUDE_SECURESTORAGE_CONFIG_DIR=/elsewhere PATH="$wst/env-bin:$PATH" "$cbin/compart" claude 2> /dev/null))"
[ "$out" = "$fcreds" ] || failed "compart claude set CLAUDE_SECURESTORAGE_CONFIG_DIR to '$out'"
jq -e '.environment.set_vars | has("CLAUDE_SECURESTORAGE_CONFIG_DIR") | not' profiles/compart-claude.json > /dev/null ||
  failed "profiles/compart-claude.json sets CLAUDE_SECURESTORAGE_CONFIG_DIR, which nono ignores"
# Moving a workspace with its dossier updates the record.
mv "$fh/projects/p1" "$fh/projects/p1b"
mv "$fh/projects/p1.dossier" "$fh/projects/p1b.dossier"
run_ws "$fh/projects/p1b" compart-workspace orphans | grep -q . &&
  failed "orphans listed a moved-together workspace"
out="$(prep "$fh/projects/p1b" 2>&1)" || failed "prepare after a move"
case "$out" in *"it's now for"*) ;; *) failed "prepare noticed the move" ;; esac
[ "$(cat "$fh/projects/p1b.dossier/workspace")" = "$fhp/projects/p1b" ] ||
  failed "prepare updated the record after a move"
# Moving a workspace without its dossier leaves an orphan.
prep "$fh/sensitive/s1" 2> /dev/null
mv "$fh/sensitive/s1" "$fh/sensitive/s1b"
[ "$(run_ws "$fh/other" compart-workspace orphans)" = "$fhp/sensitive/s1.dossier" ] ||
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
run_ws "$fh/other" compart-workspace orphans | grep -qx "$central/dir$(printf '%s' "$fhp/junk/sub" | tr '/' '%')" ||
  failed "orphans listed a central dossier left behind"
mv "$fh/junk/sub2" "$fh/junk/sub"

step "compart-grant-check (files every compartment would share)"
# A stand-in nono shows one profile, "p", that grants paths to write. A
# directory nothing covers (/h/.newdir) needn't be warned about, since
# compart-enter makes it private; an uncovered file must be.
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
printf '%s\n' '# a comment' 'private ~/.cache' 'shared ~/shared' 'private ~/.pi/agent/sessions' 'private ~/.private-parent/x' > "$gc/compartment-paths"
grantcheck() { (cd "$gc/ws" && HOME=/h PATH="$gc/bin:$PATH" COMPART_LIB_DIR="$gc" "$SCRIPT_DIR/bin/compart-grant-check" "$@" 2>&1); }
out="$(grantcheck p missing)" && failed "compart-grant-check passed uncovered paths"
[ "$(printf '%s\n' "$out" | sed 1d)" = "  p: /h/.pi
  p: /h/.private-parent" ] || failed "compart-grant-check warned about: $out"
printf 'ro ~/.pi\nro ~/.private-parent\n' >> "$gc/compartment-paths"
out="$(grantcheck p)" || failed "compart-grant-check warned about covered paths: $out"
# Each harness's file sets its profile, and in "profile" mode does
# nothing else (compart check reads them all that way).
for h in harnesses/*; do
  [ "${h##*/}" != README ] || continue
  out="$(harness_mode=profile; profile=""; . "$h" < /dev/null; printf '%s' "$profile")"
  case "$out" in '' | *[!a-z0-9/-]*) failed "$h: profile mode gave '$out'" ;; esac
done
# The real profiles, where nono, its packs, and ours are installed.
if command -v nono > /dev/null && nono profile list 2> /dev/null > "$tmp/nono-profiles" &&
  grep -q 'nolabs-ai/goose' "$tmp/nono-profiles" && grep -q 'compart-sh' "$tmp/nono-profiles"; then
  bin/compart-grant-check compart-sh compart-claude nolabs-ai/pi nolabs-ai/goose ||
    failed "compartment-paths doesn't cover the profiles' grants"
  for prof in compart-sh compart-claude nolabs-ai/pi; do
    shown="$(nono profile show "$prof" --json 2> /dev/null || :)"
    printf '%s' "$shown" | jq -e '.linux.af_unix_mediation == "pathname"' > /dev/null ||
      failed "nono profile $prof doesn't mediate Unix sockets (run install.sh?)"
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
  flock "$sb/demo/live/.report-lock" env -u REPORT_TMPDIR TMPDIR="$sb" sh -c 'set -e; . ./tests/report.sh; report_begin demo "$1"
    o="$1/out/new"; mkdir "$o"; report_track "$o"; trap "report_on_exit; report_clean \"\$o\"" EXIT; report_end 0 1' sh "$sb" > /dev/null
  left="$(cd "$sb" && echo demo/* out/* other/*)"
  [ "$left" = "demo/live demo/nolock out/* other/old" ] || failed "tests/report.sh: a pass left $left"
fi

step "missing or empty installed files (e.g., after a crash during setup)"
# Each stops the launch, naming the file, before anything obscure fails.
mkdir -p "$fh/projects/p9"
for f in compartment-paths netns-resolv.conf new-session-keyring workspace-forbidden; do
  rm -rf "$tmp/elib"
  cp -R lib "$tmp/elib"
  : > "$tmp/elib/$f"
  case "$f" in
    workspace-forbidden)
      (cd "$fh/projects/p9" && wsenv COMPART_LIB_DIR="$tmp/elib" "$SCRIPT_DIR/bin/compart-workspace" key 2>&1) |
        grep -q "missing, empty, or unreadable" || failed "compart-workspace with an empty $f"
      ;;
    *)
      (cd "$fh/projects/p9" && wsenv COMPART_LIB_DIR="$tmp/elib" "$SCRIPT_DIR/bin/compart-enter" --dry-run cmd 2>&1) |
        grep -q "$f is missing or empty, so not starting; reinstall compart" || failed "compart-enter with an empty $f"
      ;;
  esac
done

step "compart (usage and unknown harnesses)"
for h in --help -h help; do
  bin/compart "$h" | grep -q '^Usage: compart HARNESS' || failed "compart $h"
done
for h in --help -h help; do
  bin/compart policy "$h" | grep -q '^Usage: compart policy' || failed "compart policy $h"
done
for args in "policy bogus" "policy add env" "policy show x"; do
  # shellcheck disable=SC2086 # $args is meant to split.
  st=0
  bin/compart $args > /dev/null 2>&1 || st=$?
  [ "$st" -eq 2 ] || failed "compart $args exited $st, not 2"
done
for h in --help "policy --help"; do
  # shellcheck disable=SC2086 # "policy --help" is meant to split.
  bin/compart $h | awk 'length > 80 { bad = 1 } END { exit bad }' || failed "compart $h has lines over 80 columns"
done
for args in "" nope -x; do
  # shellcheck disable=SC2086 # "" is meant to give no arguments.
  bin/compart $args > /dev/null 2>&1 && failed "compart ran with arguments '$args'"
done


step "git hooks (lib/git-hook-passthrough)"
# Builds the hooks directory install.sh installs, in a scratch repo
# with its own global config, and checks that the site's hook runs for
# every repository (and can stop a commit), and the repository's own
# hooks run only once you've approved them.
(
  set -e
  mkdir -p "$tmp/hooks" "$tmp/site/git-hooks"
  for h in pre-commit commit-msg; do
    ln -s "$SCRIPT_DIR/lib/git-hook-passthrough" "$tmp/hooks/$h"
  done
  printf '#!/bin/sh\n! grep -q bad "$1"\n' > "$tmp/site/git-hooks/commit-msg"
  chmod 755 "$tmp/site/git-hooks/commit-msg"
  GIT_CONFIG_GLOBAL="$tmp/gitconfig"
  GIT_CONFIG_NOSYSTEM=1
  COMPART_SITE_DIR="$tmp/site"
  XDG_CONFIG_HOME="$tmp/xdg"
  export GIT_CONFIG_GLOBAL GIT_CONFIG_NOSYSTEM COMPART_SITE_DIR XDG_CONFIG_HOME
  git config --global user.name Test
  git config --global user.email test@example.com
  git config --global core.hooksPath "$tmp/hooks"
  git init -q "$tmp/repo"
  cd "$tmp/repo"
  echo a > f
  git add f
  if git commit -q -m 'A bad message.' 2> /dev/null; then
    echo "FAILED: the site's commit-msg hook didn't stop a commit" >&2
    exit 1
  fi
  git commit -q -m 'Add f.'
  printf '#!/bin/sh\ntouch ran-pre-commit\n' > .git/hooks/pre-commit
  printf '#!/bin/sh\ntouch ran-commit-msg\n' > .git/hooks/commit-msg
  chmod +x .git/hooks/pre-commit .git/hooks/commit-msg
  # Unapproved, the repository's own hooks don't run.
  echo b >> f
  git commit -q -am 'Change f.' 2> "$tmp/hook-err"
  if [ -e ran-pre-commit ] || [ -e ran-commit-msg ]; then
    echo "FAILED: the repository's unapproved hooks ran" >&2
    exit 1
  fi
  grep -q "haven't approved it" "$tmp/hook-err" ||
    { echo "FAILED: no notice of a skipped hook" >&2; exit 1; }
  # Approved, they do.
  mkdir -p "$XDG_CONFIG_HOME/compart"
  sha256sum "$(pwd -P)/.git/hooks/pre-commit" "$(pwd -P)/.git/hooks/commit-msg" \
    > "$XDG_CONFIG_HOME/compart/approved-git-hooks"
  echo c >> f
  git commit -q -am 'Change f again.'
  if [ ! -e ran-pre-commit ] || [ ! -e ran-commit-msg ]; then
    echo "FAILED: the repository's approved hooks didn't run" >&2
    exit 1
  fi
  # Changed, a hook needs a new approval.
  rm ran-pre-commit
  printf '#!/bin/sh\ntouch ran-pre-commit\n# changed\n' > .git/hooks/pre-commit
  echo d >> f
  git commit -q -am 'Change f once more.' 2> /dev/null
  if [ -e ran-pre-commit ]; then
    echo "FAILED: a changed hook ran without a new approval" >&2
    exit 1
  fi
) || failed "$step_name"

step "git safety settings (tests/test_git_safety_env.sh)"
tests/test_git_safety_env.sh || failed "$step_name"

step "compart stands on its own"
# compart is for anyone, so nothing here may depend on (or mention) the
# project it came from, or one site's setup; that goes in a site's
# files (see harnesses/README). history/ is exempt: it's the design
# notes from when compart was part of that project, as written.
# The pattern is split, so it doesn't match itself.
if grep -r -n -I --exclude-dir=history -E 'bulk''head|BULK''HEAD|vm''-setup|secrets''-client|infer''-|the M''ac\b|host''-setup|config''\.sh|anon''-access|goose''-desktop|vm''-speech|goose''\.md\b' . > "$tmp/outside"; then
  cat "$tmp/outside" >&2
  failed "these lines are about one site, not compart"
fi

step "no false alarms for nono's Claude Code hook"
# nono's plugin (nono-hook-bash.sh) tells the agent its command hit a
# sandbox block whenever a command's output matches this pattern, even
# when the match is just text in a file it printed. So we break these
# words up: in Markdown, with an entity (e.g., "Land&#108;ock"), which
# renders as the word; elsewhere, by rewording. The pattern is split
# here too, so printing this file doesn't match it.
hook_words='operation not permit''ted|permission den''ied|EP''ERM|EAC''CES|sand''box.*den''ied|land''lock'
if git grep -n -I -i -E "$hook_words" -- . > "$tmp/hook-words"; then
  sed 's/^\([^:]*:[0-9]*\):.*/\1/' "$tmp/hook-words" >&2
  failed "these lines would set off nono's hook; break the word up (see ci.sh)"
fi

echo
report_end "$fail"
