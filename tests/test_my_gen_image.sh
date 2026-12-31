#!/bin/sh
# test_my_gen_image.sh: check the requests my-gen-image sends: that
# each image file name reaches curl's -F the way curl's -F wants (a
# name holding ',' or ';' is a separator unless it is quoted, and '"'
# and '\' in a name need escaping), that the model and prompt fields
# go with it, and that a failed request says what failed instead of
# blaming the engine for every curl failure. A stand-in curl records
# the arguments and answers like the engine, so no engine is needed.
# Run by ci.sh.
set -eu
# shellcheck source=SCRIPTDIR/../compart/tests/report.sh
. "$(dirname "$0")/../compart/tests/report.sh"
report_begin test_my_gen_image.sh "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'report_on_exit; report_clean "${tmp:?}"' EXIT

MGI="$(cd "$(dirname "$0")/.." && pwd)/my-gen-image"

fail=0
failed() {
  echo "FAILED: $1" >&2
  fail=$((fail + 1))
}

models='{"url":"http://127.0.0.1:1/v1","models":[{"id":"testimg","output":["image"]}]}'

# The stand-in curl: it logs each argument on its own line to
# MGI_ARGS, copies MGI_REPLY to the -o file, prints MGI_CODE (the
# %{http_code} my-gen-image asks for), prints MGI_ERR on stderr, and
# exits MGI_STATUS, so each case can shape any curl answer.
mkdir -p "$tmp/bin"
cat > "$tmp/bin/curl" <<'STANDIN'
#!/bin/sh
: "${MGI_ARGS:?}" "${MGI_REPLY:?}"
printf '%s\n' "$@" > "$MGI_ARGS"
out=""
while [ $# -gt 0 ]; do
  case $1 in
    -o) shift; out=${1:-} ;;
  esac
  shift
done
[ -n "$out" ] && cp "$MGI_REPLY" "$out"
[ -z "${MGI_ERR:-}" ] || printf '%s\n' "$MGI_ERR" >&2
printf '%s\n' "${MGI_CODE:-200}"
exit "${MGI_STATUS:-0}"
STANDIN
chmod +x "$tmp/bin/curl"

# A 1x1 PNG, so file(1) calls it an image like the real ones; and the
# engine's answer: one image whose bytes are "hello world".
printf '%s' 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==' |
  base64 -d > "$tmp/fixture.png"
printf '%s' '{"data":[{"b64_json":"aGVsbG8gd29ybGQ="}]}' > "$tmp/reply"

# Edit: names holding ',' ';' and '"' must reach curl's -F quoted (with
# what it wants escaped), the fields carry model and prompt, and the
# answer is saved and printed.
for n in 'a,b.png' 'c;d.png' 'e"f.png' 'plain name.png'; do
  cp "$tmp/fixture.png" "$tmp/$n"
done
rc=0
out="$(cd "$tmp" &&
  PATH="$tmp/bin:$PATH" MGI_ARGS="$tmp/args" MGI_REPLY="$tmp/reply" \
    INFER_MODELS="$models" INFER_API_KEY=dummy \
    "$MGI" --out out.png "a prompt" \
    "a,b.png" "c;d.png" 'e"f.png' "plain name.png")" || rc=$?
[ "$rc" = 0 ] || failed "the edit exited $rc"
[ "$out" = "out.png" ] || failed "the edit printed $out, not out.png"
[ "$(cat "$tmp/out.png")" = "hello world" ] || failed "the edit saved the wrong bytes"
for want in \
  'image[]=@"a,b.png";type=image/png' \
  'image[]=@"c;d.png";type=image/png' \
  'image[]=@"e\"f.png";type=image/png' \
  'image[]=@"plain name.png";type=image/png' \
  'model=testimg' \
  'prompt=a prompt' \
  'http://127.0.0.1:1/v1/images/edits'
do
  grep -Fxq -- "$want" "$tmp/args" || failed "curl did not get the argument: $want"
done
# The form that broke on a real comma-named image: the name unquoted.
grep -Fxq -- 'image[]=@a,b.png;type=image/png' "$tmp/args" &&
  failed "an unquoted name reached curl"
nimg="$(grep -c '^image\[\]=' "$tmp/args" || true)"
[ "$nimg" = 4 ] || failed "curl got $nimg image fields, not 4"

# A request that failed on its own must say so, with curl's exit
# status, and not blame the engine.
rc=0
err="$(cd "$tmp" &&
  PATH="$tmp/bin:$PATH" MGI_ARGS="$tmp/args" MGI_REPLY="$tmp/reply" \
    MGI_STATUS=26 MGI_CODE=000 \
    MGI_ERR='curl: (26) Failed to open/read local data from file/application' \
    INFER_MODELS="$models" INFER_API_KEY=dummy \
    "$MGI" --out out.png "a prompt" "a,b.png" 2>&1)" || rc=$?
[ "$rc" != 0 ] || failed "a failed request exited 0"
case "$err" in
  *"the request to the engine at http://127.0.0.1:1/v1 failed"*"exit status was 26"*) ;;
  *) failed "the failed request said: $err" ;;
esac
case "$err" in
  *"couldn't reach"*) failed "a failed request still blamed the engine" ;;
esac

# A connection failure (curl's 7) still says the engine is unreachable.
rc=0
err="$(cd "$tmp" &&
  PATH="$tmp/bin:$PATH" MGI_ARGS="$tmp/args" MGI_REPLY="$tmp/reply" \
    MGI_STATUS=7 MGI_CODE=000 \
    MGI_ERR='curl: (7) Failed to connect to 127.0.0.1 port 1 after 0 ms: Could not connect to server' \
    INFER_MODELS="$models" INFER_API_KEY=dummy \
    "$MGI" --out out.png "a prompt" "a,b.png" 2>&1)" || rc=$?
[ "$rc" != 0 ] || failed "an unreachable engine exited 0"
case "$err" in
  *"couldn't reach the engine at http://127.0.0.1:1/v1"*"exit status was 7"*) ;;
  *) failed "the unreachable case said: $err" ;;
esac

# Generation: a JSON request to /images/generations, no form fields.
rc=0
out="$(cd "$tmp" &&
  PATH="$tmp/bin:$PATH" MGI_ARGS="$tmp/args" MGI_REPLY="$tmp/reply" \
    INFER_MODELS="$models" INFER_API_KEY=dummy \
    "$MGI" --out gen.png "a prompt")" || rc=$?
[ "$rc" = 0 ] || failed "generation exited $rc"
[ "$(cat "$tmp/gen.png")" = "hello world" ] || failed "generation saved the wrong bytes"
grep -Fxq -- 'http://127.0.0.1:1/v1/images/generations' "$tmp/args" ||
  failed "generation did not ask /images/generations"
grep -Fxq -- '{"model":"testimg","prompt":"a prompt"}' "$tmp/args" ||
  failed "generation's body was not what jq should build"
grep -Fxq -- 'Content-Type: application/json' "$tmp/args" ||
  failed "generation sent no Content-Type"
grep -q '^image\[\]=' "$tmp/args" && failed "generation carried image fields"

report_end "$fail"