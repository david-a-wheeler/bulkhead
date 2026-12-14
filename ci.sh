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

[ -f "$SCRIPT_DIR/compart/tests/report.sh" ] ||
  { echo "ci.sh: no compart/; clone it there (see COMPART_URL in config.sh)." >&2; exit 1; }
# shellcheck source=compart/tests/report.sh
. "$SCRIPT_DIR/compart/tests/report.sh"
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
PLAIN_SCRIPTS="config.sh common.sh host-backend.sh host-models.sh host-install.sh host-setup.sh infer-check.sh infer-doctor.sh infer-start.sh manage-models.sh install-models.sh vm-setup.sh install-nono-deb.sh vm-piper-install.sh vm-speech-setup.sh speechd-piper claude-unsandboxed noclaude nopi bulkhead-migrate my-gen-image host-secrets.sh infer-access.sh rotate-github-pat.sh rotate-heroku-key.sh heroku-session gh-session vm-git-helper check-prose-style.sh git-commit-msg tests/sleep-test.sh tests/stand-in-curl.sh bulkhead-copy-claude-history"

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
for f in "$tmp/secrets-client" "$tmp/secrets-server.py" extract-chat-template.py tests/check_llama_swap_config.py tests/make_tar_fixtures.py; do
  python3 -m py_compile "$f" || failed "$f (py_compile)"
done
# Inside a compartment (or nono), secrets-client refuses at once, saying
# so, and ~/.bash_aliases makes no session.
out="$(env COMPART_KEY=projects-x python3 "$tmp/secrets-client" --get GH_TOKEN 2>&1)" &&
  failed "secrets-client ran inside a compartment"
case "$out" in *"inside compartment projects-x"*) ;; *) failed "secrets-client's compartment refusal: $out" ;; esac
env -u COMPART_KEY NONO_CAP_FILE=x python3 "$tmp/secrets-client" --get GH_TOKEN 2>&1 |
  grep -q 'inside a nono sandbox' || failed "secrets-client's nono refusal"
[ -z "$(env COMPART_KEY=projects-x BULKHEAD_AUTH_SESSION=session_1 bash -c '. ./vm-bash-aliases-block.sh; printf %s "${BULKHEAD_AUTH_SESSION-}"')" ] ||
  failed "vm-bash-aliases-block.sh kept a session inside a compartment"
[ -n "$(env -u COMPART_KEY -u NONO_CAP_FILE -u BULKHEAD_AUTH_SESSION bash -c '. ./vm-bash-aliases-block.sh; printf %s "${BULKHEAD_AUTH_SESSION-}"')" ] ||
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

step "compart (compart/ci.sh)"
compart/ci.sh || failed "$step_name"

step "bulkhead's additions to compart (compart-site, bulkhead-migrate, and more)"
# A fake HOME with a workspace. It can't be in TMPDIR when that's in a
# dossier or /tmp, since workspace-forbidden refuses both (see
# compart/ci.sh).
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
mkdir -p "$fh/projects/p1" "$fh/.claude" "$wst/site"
fhp="$(cd "$fh" && pwd -P)"
wsenv() {
  env -u CLAUDE_CONFIG_DIR -u COMPART_KEY -u NONO_CAP_FILE -u XDG_STATE_HOME -u XDG_CONFIG_HOME \
    -u NONO_LOG_FILE -u WAYLAND_DISPLAY HOME="$fh" PATH="$SCRIPT_DIR/compart/bin:$PATH" "$@"
}

# The site's files are POSIX sh fragments.
for f in compart-site/env.sh compart-site/engine.sh compart-site/harnesses/*; do
  { dash -n "$f" && shellcheck -x -s sh "$f"; } || failed "$f"
done
# Each stops a launch, naming the file, if what vm-setup.sh installs
# for it is missing or empty.
mkdir -p "$tmp/elib"
cp pi-next-steps.js pi-prose-style.js "$tmp/elib/"
: > "$tmp/elib/pi-models.jq"
(cd "$fh/projects/p1" && wsenv COMPART_SITE_DIR="$SCRIPT_DIR/compart-site" BULKHEAD_LIB_DIR="$tmp/elib" compart pi 2>&1) |
  grep -q "pi-models.jq is missing or empty; run ./vm-setup.sh" || failed "compart pi with an empty pi-models.jq"
(cd "$fh/projects/p1" && wsenv COMPART_SITE_DIR="$SCRIPT_DIR/compart-site" BULKHEAD_LIB_DIR="$tmp/elib" compart goose 2>&1) |
  grep -q "goose-llama-swap.jq is missing or empty" || failed "compart goose without goose-llama-swap.jq"

# claude-unsandboxed refuses inside a sandbox, before running claude,
# and no nono profile we use grants its directory.
env COMPART_KEY=projects-p1 ./claude-unsandboxed 2>&1 |
  grep -q 'refused: you.re inside' || failed "claude-unsandboxed ran inside a compartment"
for p in $(jq -r '.filesystem // {} | to_entries[] | select(.key != "deny" and .key != "bypass_protection") | .value[]' compart/profiles/*.json nono-*-profile.json); do
  # Literal "$HOME", as the profiles write it.
  # shellcheck disable=SC2016
  case '$HOME/.local/state/bulkhead/claude-unsandboxed/' in
    "${p%/}"/*) failed "a nono profile grants $p, which holds claude-unsandboxed's login" ;;
  esac
done

# TRANSITIONAL (remove with it): bulkhead-copy-claude-history copies
# a project's history in, without overwriting, into the compartment's
# private ~/.claude.
mkdir -p "$fh/projects/p6"
hist="$fh/.claude/projects/$(printf '%s' "$fhp/projects/p6" | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "$hist/memory"
echo old > "$hist/s1.jsonl"
echo mem > "$hist/memory/MEMORY.md"
copyhist() {
  (cd "$fh/projects/p6" && wsenv "$SCRIPT_DIR/bulkhead-copy-claude-history")
}
copyhist > /dev/null 2>&1 || failed "bulkhead-copy-claude-history ran"
claude_src="$fhp/projects/p6.dossier/state/$(printf '%s' "${fh#/}/.claude" | tr '/' '%')"
[ "$(cat "$claude_src/projects/${hist##*/}/memory/MEMORY.md" 2> /dev/null)" = mem ] ||
  failed "bulkhead-copy-claude-history copied memory"
echo new > "$claude_src/projects/${hist##*/}/s1.jsonl"
copyhist > /dev/null 2>&1
[ "$(cat "$claude_src/projects/${hist##*/}/s1.jsonl")" = new ] ||
  failed "bulkhead-copy-claude-history overwrote a file"

# TRANSITIONAL (remove with it): bulkhead-migrate moves the older
# layouts, and then has nothing left to do.
mh="$wst/mhome"
ms="$mh/.local/state/bulkhead"
mkdir -p "$ms/dossiers/dir%x/state" "$ms/claude-credentials" "$mh/.config/bulkhead" \
  "$mh/.config/nono/profiles" "$mh/.config/environment.d"
mhp="$(cd "$mh" && pwd -P)"
: > "$mh/.config/bulkhead/approved-git-hooks"
: > "$mh/.config/nono/profiles/bulkhead-sh.json"
: > "$mh/.config/nono/profiles/bulkhead-goose-desktop.json"
: > "$mh/.config/environment.d/50-bulkhead-git-safety.conf"
# A registered workspace's old dossier beside it.
mkdir -p "$mh/old/sub.dossier/state" "$mh/old/sub"
echo "$mhp/old/sub" > "$mh/old/sub.dossier/workspace"
printf '%s\n' "$mhp/old/sub" > "$ms/workspaces"
# An old .bulkhead we made, and old logs; and one git tracks.
mkdir -p "$mh/projects/p4/.bulkhead/home%x%.claude" "$mh/projects/p4.dossier/state" "$mh/projects/p4.dossier/logs" "$ms/logs/projects-p4"
echo "$mhp/projects/p4" > "$mh/projects/p4.dossier/workspace"
echo '*' > "$mh/projects/p4/.bulkhead/.gitignore"
echo t > "$mh/projects/p4/.bulkhead/home%x%.claude/t"
echo l > "$ms/logs/projects-p4/nono.log"
mkdir -p "$mh/projects/p5/.bulkhead" "$mh/projects/p5.dossier/state"
echo "$mhp/projects/p5" > "$mh/projects/p5.dossier/workspace"
echo '*' > "$mh/projects/p5/.bulkhead/.gitignore"
: > "$mh/projects/p5/.bulkhead/x"
git -C "$mh/projects/p5" init -q && git -C "$mh/projects/p5" add -f .bulkhead/x
migrate() { env -u COMPART_KEY -u NONO_CAP_FILE -u XDG_CONFIG_HOME HOME="$mh" ./bulkhead-migrate 2>&1; }
out="$(migrate)" || failed "bulkhead-migrate: $out"
mc="$mhp/.local/state/compart"
[ -d "$mc/dossiers/dir%x/state" ] && [ -d "$mc/claude-credentials" ] && [ ! -e "$ms/dossiers" ] ||
  failed "bulkhead-migrate moved the dossiers and Claude's login"
[ -f "$mh/.config/compart/approved-git-hooks" ] || failed "bulkhead-migrate moved the approved hooks"
[ ! -e "$mh/.config/nono/profiles/bulkhead-sh.json" ] && [ -e "$mh/.config/nono/profiles/bulkhead-goose-desktop.json" ] ||
  failed "bulkhead-migrate removed only the old profiles"
[ ! -e "$mh/.config/environment.d/50-bulkhead-git-safety.conf" ] || failed "bulkhead-migrate removed the old git safety settings"
[ -d "$mc/dossiers/dir$(printf '%s' "$mhp/old/sub" | tr '/' '%')/state" ] && [ ! -e "$mh/old/sub.dossier" ] &&
  [ ! -e "$ms/workspaces" ] || failed "bulkhead-migrate moved a registered workspace's dossier"
[ "$(cat "$mh/projects/p4.dossier/state/home%x%.claude/t" 2> /dev/null)" = t ] && [ ! -e "$mh/projects/p4/.bulkhead" ] ||
  failed "bulkhead-migrate moved .bulkhead into the dossier"
[ "$(cat "$mh/projects/p4.dossier/logs/nono.log" 2> /dev/null)" = l ] || failed "bulkhead-migrate moved the old logs"
[ -z "$(ls -A "$mh/projects/p5.dossier/state")" ] || failed "bulkhead-migrate moved a tracked .bulkhead"
case "$out" in *"WARNING: $mhp/projects/p5/.bulkhead"*) ;; *) failed "bulkhead-migrate warned about a tracked .bulkhead: $out" ;; esac
rm -rf "$mh/projects/p5/.bulkhead"
out="$(migrate)" && [ -z "$out" ] || failed "bulkhead-migrate, again, said: $out"

step "infer-models (compart pi and compart goose use it)"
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
# Builds the hooks vm-setup.sh installs (compart's passthrough, with
# git-commit-msg as the site's commit-msg hook), in a scratch repo with
# its own global config, and checks that the hook rejects a bad
# message, accepts a good one, and ignores a "git commit -v" diff.
(
  set -e
  mkdir -p "$tmp/bin" "$tmp/hooks" "$tmp/site/git-hooks"
  ln -s "$SCRIPT_DIR/check-prose-style.sh" "$tmp/bin/check-prose-style"
  ln -s "$SCRIPT_DIR/compart/lib/git-hook-passthrough" "$tmp/hooks/commit-msg"
  cp git-commit-msg "$tmp/site/git-hooks/commit-msg"
  PATH="$tmp/bin:$PATH"
  GIT_CONFIG_GLOBAL="$tmp/gitconfig"
  GIT_CONFIG_NOSYSTEM=1
  COMPART_SITE_DIR="$tmp/site"
  XDG_CONFIG_HOME="$tmp/xdg"
  export PATH GIT_CONFIG_GLOBAL GIT_CONFIG_NOSYSTEM COMPART_SITE_DIR XDG_CONFIG_HOME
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
  # The diff "git commit -v" shows isn't checked.
  echo 'We leverage this.' >> f
  git add f
  GIT_EDITOR='sed -i 1s/^/Change.f./' git commit -q -v
) || failed "$step_name"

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

