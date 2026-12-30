#!/bin/sh
# test_manage_models.sh: run manage-models.sh (the wrapper) and
# manage_models.py end to end, without the network. It works on copies of
# the scripts, each with its own MODELS_DIR, a small initial-models.yaml,
# and a stand-in curl that answers like Hugging Face's API and serves
# small local files. One copy starts as a new host: it syncs, adds,
# updates, removes, restores, and prunes, and checks that bad requests
# change nothing. Run by ci.sh; SHOW=1 also shows each bad request's
# error.
# shellcheck disable=SC2016 # the cmd strings hold literal ${llama-server} etc.
set -eu
# shellcheck source=SCRIPTDIR/../compart/tests/report.sh
. "$(dirname "$0")/../compart/tests/report.sh"
report_begin test_manage_models.sh "$(dirname "$0")/.."

TESTS="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$TESTS/.." && pwd)"
mkdir -p "$REPO/.tmp"
work="$(mktemp -d)"
trap 'report_on_exit; report_clean "${work:?}"' EXIT

fail=0
failed() {
  echo "FAILED: $1" >&2
  fail=$((fail + 1))
}

# The files the stand-in Hugging Face serves, by name: a GGUF starts with
# "GGUF", and a safetensors with an 8-byte header length, then "{".
F="$work/files"
mkdir "$F"
printf 'GGUF initial' > "$F/i.gguf"
printf 'GGUF generalist' > "$F/g.gguf"
printf 'GGUF diffusion' > "$F/d.gguf"
printf '\002\000\000\000\000\000\000\000{}' > "$F/v.safetensors"
printf 'GGUF changed in transit' > "$F/corrupt.gguf.served"
printf 'GGUF published' > "$F/corrupt.gguf"
printf 'GGUF another' > "$F/n.gguf"
printf 'GGUF old' > "$F/o.gguf"
printf 'GGUF sees' > "$F/w.gguf"
printf 'GGUF projector' > "$F/m.gguf"
printf 'GGUF sees more' > "$F/x.gguf"
printf 'GGUF sees less' > "$F/y.gguf"
printf 'GGUF text encoder' > "$F/t.gguf"
printf 'GGUF changed in transit' > "$F/t.gguf.served"
printf 'GGUF F16 projector' > "$F/mmproj-F16.gguf"
for i in 1 2 3; do printf 'GGUF part %s' "$i" > "$F/p-0000$i-of-00003.gguf"; done
sha() { sha256sum "$1" | cut -d ' ' -f 1; }

# The stand-in curl (stand-in-curl.sh): paths-info gives a file's
# SHA-256, size, and date; a repository's info says it's not gated, and
# its license and context length; a download link writes the file. It
# serves NAME.served instead of NAME, if that exists, to fake a bad
# download, and logs each download to curl.log.
mkdir "$work/bin"
cat > "$work/bin/curl" <<EOF
#!/bin/sh
F="$F" LOG="$work/curl.log" exec "$TESTS/stand-in-curl.sh" "\$@"
EOF
chmod +x "$work/bin/curl"
: > "$work/curl.log"

HF=https://huggingface.co
# new_repo DIR: a copy of the scripts DIR needs, with its own
# MODELS_DIR and an initial-models.yaml naming one generalist, i1, the
# default.
new_repo() {
  mkdir "$1"
  for f in manage-models.sh manage_models.py config.sh; do
    cp "$REPO/$f" "$1/"
  done
  printf 'MODELS_DIR="%s/models"\n' "$1" > "$1/config.local.sh"
  cat > "$1/initial-models.yaml" <<EOF
models:
  i1:
    name: "I1"
    cmd: \${llama-server} --model \${models-dir}/i.gguf --ctx-size 8192
    proxy: \${proxy}
    capabilities:
      context: 8192
    metadata:
      max_tokens: 4096
      default: true
    files:
      - path: i.gguf
        sha256: $(sha "$F/i.gguf")
        license: apache-2.0
        url: $HF/o/i/resolve/main/i.gguf
EOF
}
# mm DIR ARG...: run DIR's manage-models.sh, with its output in out.
mm() {
  mm_dir="$1"
  shift
  PATH="$work/bin:$PATH" sh "$mm_dir/manage-models.sh" "$@" > "$work/out" 2>&1 < /dev/null
}
# downloads: how many downloads there have been.
downloads() { wc -l < "$work/curl.log" | tr -d ' '; }
# model_json LIST MODEL: the model's settings as JSON, so the test can
# check them with jq without depending on the YAML's exact formatting.
model_json() {
  python3 -c 'import sys, yaml, json
d = yaml.safe_load(open(sys.argv[1]))
print(json.dumps(d["models"].get(sys.argv[2], {})))' "$1" "$2"
}

# A new host: sync starts the list and downloads its files; a second
# sync downloads nothing.
T="$work/new"
L="$T/models.local.yaml"
new_repo "$T"
mm "$T" sync || { cat "$work/out" >&2; failed "the first sync"; }
[ -f "$L" ] || failed "sync didn't start models.local.yaml"
head -n 1 "$L" | grep -q '^# models.local.yaml: ' || failed "models.local.yaml's header comment"
[ "$(cat "$T/models/i.gguf")" = "GGUF initial" ] || failed "sync didn't download i.gguf"
grep -qx "$(sha "$F/i.gguf")  i.gguf" "$T/models/SHA256SUMS" || failed "SHA256SUMS doesn't list i.gguf"
n="$(downloads)"
mm "$T" sync || { cat "$work/out" >&2; failed "the second sync"; }
[ "$(downloads)" = "$n" ] || failed "the second sync downloaded something"
mm "$T" check || { cat "$work/out" >&2; failed "check"; }
mm "$T" default || { cat "$work/out" >&2; failed "default"; }
[ "$(cat "$work/out")" = i1 ] || failed "default printed $(cat "$work/out"), not i1"

# render produces a config llama-swap's own checker accepts (the check
# install-models.sh runs is llama-swap; this stands in for it).
mm "$T" render --api-key sk-test --llama-server /llama-server \
  --sd-server /sd-server --generalist-port 8999 --specialist-port 8998 \
  --out "$T/llama-swap.yaml" || { cat "$work/out" >&2; failed "render"; }
python3 -I "$TESTS/check_llama_swap_config.py" "$T/llama-swap.yaml" ||
  failed "the rendered config (from initial-models.yaml)"
# The prompt cache is on by default (config.sh's INFER_CACHE_RAM), and
# INFER_CACHE_RAM=0 turns it off; config.local.sh wins, so that's how a
# host disables it.
cache_ram() {
  python3 -c 'import re, sys, yaml
m = yaml.safe_load(open(sys.argv[1]))["macros"]["llama-server"]
g = re.search(r"--cache-ram ([0-9]+)", m)
print(g.group(1) if g else "absent")' "$1"
}
def_ram="$(cache_ram "$T/llama-swap.yaml")"
[ "$def_ram" != 0 ] && [ "$def_ram" != absent ] ||
  failed "the prompt cache isn't on by default: $def_ram"
cl="$(cat "$T/config.local.sh")"
printf '%s\nINFER_CACHE_RAM=0\n' "$cl" > "$T/config.local.sh"
mm "$T" render --api-key sk-test --llama-server /llama-server \
  --sd-server /sd-server --generalist-port 8999 --specialist-port 8998 \
  --out "$T/llama-swap.yaml" ||
  { cat "$work/out" >&2; failed "render with the prompt cache off"; }
[ "$(cache_ram "$T/llama-swap.yaml")" = 0 ] ||
  failed "INFER_CACHE_RAM=0 didn't turn the prompt cache off"
printf '%s\n' "$cl" > "$T/config.local.sh"

# A generalist.
mm "$T" add g1 "$HF/o/g/blob/main/g.gguf" || { cat "$work/out" >&2; failed "adding a generalist"; }
[ "$(model_json "$L" g1 | jq -r .cmd)" = \
  '${llama-server} --model ${models-dir}/g.gguf --ctx-size 8192' ] ||
  failed "the generalist's cmd: $(model_json "$L" g1 | jq -r .cmd)"
mm "$T" files
grep -qx "g.gguf $(sha "$F/g.gguf") apache-2.0 $HF/o/g/resolve/main/g.gguf" "$work/out" ||
  failed "the generalist's file entry"
[ -f "$T/models/g.gguf" ] || failed "the generalist's file wasn't downloaded"

# A specialist, with two files from two repositories.
args="--diffusion-model $HF/o/d/blob/main/d.gguf --vae $HF/o/v/resolve/main/vae/v.safetensors --cfg-scale 1.0 --steps 4"
mm "$T" add s1 --sd-args "$args" || { cat "$work/out" >&2; failed "adding a specialist"; }
[ "$(model_json "$L" s1 | jq -r .cmd)" = \
  '${sd-server} --diffusion-model ${models-dir}/s1/d.gguf --vae ${models-dir}/s1/v.safetensors --cfg-scale 1.0 --steps 4' ] ||
  failed "the specialist's cmd: $(model_json "$L" s1 | jq -r .cmd)"
[ "$(model_json "$L" s1 | jq -r .ttl)" = 600 ] || failed "the specialist's ttl"
[ "$(model_json "$L" s1 | jq -r '.capabilities.out | join(",")')" = image ] ||
  failed "the specialist's capabilities.out"
for f in s1/d.gguf s1/v.safetensors; do
  [ -f "$T/models/$f" ] || failed "the specialist's $f wasn't downloaded"
done

# Another generalist sharing g1's file, as the new default: nothing to
# download, and the file keeps the license it already had (not --license).
n="$(downloads)"
mm "$T" add g2 --default --license mit "$HF/o/g/resolve/main/g.gguf" ||
  { cat "$work/out" >&2; failed "adding a model that shares a file"; }
[ "$(downloads)" = "$n" ] || failed "adding a model that shares a file downloaded it again"
mm "$T" files
grep -qx "g.gguf $(sha "$F/g.gguf") apache-2.0 $HF/o/g/resolve/main/g.gguf" "$work/out" ||
  failed "a shared file didn't keep the license it already had"
mm "$T" default || { cat "$work/out" >&2; failed "default after add --default"; }
[ "$(cat "$work/out")" = g2 ] || failed "default after add --default printed $(cat "$work/out"), not g2"
mm "$T" check || { cat "$work/out" >&2; failed "the list's rules refused what was added"; }
# list shows each model, its role, the default marker, and a summary
# (context, modality, origin, and the model's ram: total). Match the
# shape with grep instead of one exact string, so the summary's wording
# and width can change without breaking this; tests/test_models.py
# checks the summary's content directly.
mm "$T" list || { cat "$work/out" >&2; failed "list"; }
list_line() {  # $1: a regex that a line of list must match
  grep -Eq "$1" "$work/out" ||
    failed "list has no line like '$1'; it printed: $(tr '\n' ';' < "$work/out")"
}
list_line "^i1 generalist +.+"
list_line "^g1 generalist +.+"
list_line "^s1 specialist +.+"
list_line "^g2 generalist \(default\) +.+"
if grep -q "not local" "$work/out"; then
  failed "list said 'not local' about a downloaded model: $(tr '\n' ';' < "$work/out")"
fi
mm "$T" default i1 || { cat "$work/out" >&2; failed "default i1"; }
[ "$(mm "$T" default; cat "$work/out")" = i1 ] || failed "default i1 didn't make i1 the only default"

# A generalist with vision: both files go in its own directory, and it
# says it takes images.
mm "$T" add w1 --mmproj "$HF/o/w/resolve/main/m.gguf" "$HF/o/w/resolve/main/w.gguf" ||
  { cat "$work/out" >&2; failed "adding a model with --mmproj"; }
[ "$(model_json "$L" w1 | jq -r .cmd)" = \
  '${llama-server} --model ${models-dir}/w1/w.gguf --mmproj ${models-dir}/w1/m.gguf --ctx-size 8192' ] ||
  failed "--mmproj didn't put the projector in w1's cmd: $(model_json "$L" w1 | jq -r .cmd)"
[ "$(model_json "$L" w1 | jq -r '.capabilities.in | join(",")')" = text,image ] ||
  failed "--mmproj didn't say w1 takes images"
for f in w1/w.gguf w1/m.gguf; do
  [ -f "$T/models/$f" ] || failed "--mmproj didn't download $f"
done
mm "$T" remove w1 || { cat "$work/out" >&2; failed "removing w1"; }
for f in w1/w.gguf w1/m.gguf; do
  mm "$T" prune --delete "$f" || { cat "$work/out" >&2; failed "pruning $f"; }
done

# A repository with vision projectors: add uses the F16 one without
# being asked, and a second model from it reuses that copy.
mm "$T" add x1 "$HF/o/vis/resolve/main/x.gguf" || { cat "$work/out" >&2; failed "adding x1"; }
[ "$(model_json "$L" x1 | jq -r .cmd)" = \
  '${llama-server} --model ${models-dir}/x1/x.gguf --mmproj ${models-dir}/x1/mmproj-F16.gguf --ctx-size 8192' ] ||
  failed "add didn't use the repository's F16 vision projector: $(model_json "$L" x1 | jq -r .cmd)"
n="$(downloads)"
mm "$T" add x2 "$HF/o/vis/resolve/main/y.gguf" || { cat "$work/out" >&2; failed "adding x2"; }
[ "$(model_json "$L" x2 | jq -r .cmd)" = \
  '${llama-server} --model ${models-dir}/x2/y.gguf --mmproj ${models-dir}/x1/mmproj-F16.gguf --ctx-size 8192' ] ||
  failed "x2 didn't reuse x1's vision projector: $(model_json "$L" x2 | jq -r .cmd)"
[ "$(downloads)" = "$((n + 1))" ] || failed "x2 downloaded the vision projector again"
for m in x1 x2; do mm "$T" remove "$m" || { cat "$work/out" >&2; failed "removing $m"; }; done
mm "$T" sync || { cat "$work/out" >&2; failed "sync after removing x1 and x2"; }

# A GGUF split into parts: given the first part's URL, add lists and
# downloads every part, in the model's own directory, and the cmd names
# the first.
mm "$T" add p1 --no-mmproj "$HF/o/p/resolve/main/UD/p-00001-of-00003.gguf?download=true" ||
  { cat "$work/out" >&2; failed "adding a split GGUF"; }
[ "$(model_json "$L" p1 | jq -r .cmd)" = \
  '${llama-server} --model ${models-dir}/p1/p-00001-of-00003.gguf --ctx-size 8192' ] ||
  failed "the split GGUF's cmd: $(model_json "$L" p1 | jq -r .cmd)"
[ "$(model_json "$L" p1 | jq -r '.files | length')" = 3 ] ||
  failed "the split GGUF didn't list all three parts"
[ "$(model_json "$L" p1 | jq -r .name)" = p ] || failed "the split GGUF's default description"
for i in 1 2 3; do
  [ -f "$T/models/p1/p-0000$i-of-00003.gguf" ] || failed "add didn't download part $i"
done
mm "$T" check || { cat "$work/out" >&2; failed "check after adding the split GGUF"; }
mm "$T" remove p1 || { cat "$work/out" >&2; failed "removing the split GGUF"; }

# Bad requests: each must fail and change nothing.
snapshot() {
  (cd "$T" && cat models.local.yaml models/SHA256SUMS; find models -type f | sort)
}
before="$(snapshot)"
for bad in \
  "add s2 --sd-args|--diffusion-model $HF/o/d/blob/main/d.gguf -l 0.0.0.0" \
  "add s2 --sd-args|--diffusion-model https://example.com/d.gguf" \
  "add s2 --sd-args|--diffusion-model $HF/o/d/blob/main/d.gguf --vae \$x" \
  "add s2 --sd-args|--cfg-scale 1.0" \
  "add s2 --ttl 7200 --sd-args|--diffusion-model $HF/o/d/blob/main/d.gguf" \
  "add s2 --ttl 0 --sd-args|--diffusion-model $HF/o/d/blob/main/d.gguf" \
  "add s2 --ctx 4096 --sd-args|--diffusion-model $HF/o/d/blob/main/d.gguf" \
  "add s2 --default --sd-args|--diffusion-model $HF/o/d/blob/main/d.gguf" \
  "add s2 --sd-args|--diffusion-model $HF/o/d/blob/main/d.gguf --vae $HF/o/d/blob/main/d.gguf" \
  "add s1 --sd-args|--diffusion-model $HF/o/d/blob/main/n.gguf" \
  "add s2 --sd-args|--diffusion-model $HF/o/d/blob/main/missing.gguf" \
  "add s2 --sd-args|--diffusion-model $HF/o/d/blob/main/corrupt.gguf" \
  "add g3 --ttl 60|$HF/o/g/blob/main/n.gguf" \
  "add g3|$HF/o/g/blob/main/n.gguf $HF/o/g/blob/main/o.gguf" \
  "add p2|$HF/o/p/resolve/main/UD/p-00002-of-00003.gguf" \
  "add p2 --sha256 $(sha "$F/p-00001-of-00003.gguf")|$HF/o/p/resolve/main/UD/p-00001-of-00003.gguf" \
  "remove|nosuch" \
  "default|s1" \
  "default|nosuch" \
  "update|nosuch.gguf" \
  "list|i1" \
  "prune --yes|" \
  "prune|s1/d.gguf" \
  "prune --delete|i.gguf" \
  "prune --delete|../models/i.gguf" \
  "prune --delete|nosuch.gguf" \
  "prune --delete s1/d.gguf|i.gguf" \
  "add w2 --mmproj $HF/o/w/resolve/main/w.gguf|$HF/o/w/resolve/main/w.gguf" \
  "add w2 --no-mmproj --mmproj $HF/o/w/resolve/main/m.gguf|$HF/o/w/resolve/main/w.gguf" \
  "add w2 --mmproj $HF/o/w/resolve/main/m.gguf --sd-args|--diffusion-model $HF/o/d/blob/main/d.gguf"; do
  opts="${bad%%|*}" last="${bad#*|}"
  # shellcheck disable=SC2086 # opts is plain words
  if [ -n "$last" ]; then
    mm "$T" $opts "$last" && failed "manage-models accepted: $opts \"$last\""
  else
    mm "$T" $opts && failed "manage-models accepted: $opts"
  fi
  [ -z "${SHOW:-}" ] || { echo "== $opts \"$last\""; tail -n 2 "$work/out"; }
  [ "$(snapshot)" = "$before" ] || failed "manage-models $opts \"$last\" changed something before failing"
  # A failed download may leave its .partial to resume; clear it.
  find "${T:?}/models" -name '*.partial' -exec rm -f {} +
done

# If one file of several fails, nothing is recorded, and a rerun once
# it's fixed skips the file already downloaded.
args="--diffusion-model $HF/o/d/blob/main/n.gguf --llm $HF/o/t/blob/main/t.gguf"
before="$(snapshot)"
mm "$T" add s3 --sd-args "$args" && failed "manage-models accepted a bad download"
[ -f "$T/models/s3/n.gguf" ] || failed "the good file before a bad one wasn't kept"
[ "$(snapshot | grep -v 's3/n.gguf$')" = "$before" ] || failed "a failed download changed the list"
rm -f "${F:?}/t.gguf.served" "${T:?}/models/s3/t.gguf.partial"
mm "$T" add s3 --sd-args "$args" || { cat "$work/out" >&2; failed "rerunning after a bad download"; }
grep -q '^Downloading s3/n.gguf' "$work/out" && failed "the rerun downloaded n.gguf again"
mm "$T" check || { cat "$work/out" >&2; failed "check after the rerun"; }

# The publisher changes g.gguf: outdated says so, and update changes it.
printf 'GGUF generalist, improved' > "$F/g.gguf"
mm "$T" outdated || { cat "$work/out" >&2; failed "outdated"; }
grep -q '^g.gguf: UPDATE AVAILABLE' "$work/out" || failed "outdated didn't see g.gguf's update"
grep -q '^i.gguf: up to date' "$work/out" || failed "outdated didn't say i.gguf is up to date"
mm "$T" outdated --quiet || { cat "$work/out" >&2; failed "outdated --quiet"; }
grep -q '^g.gguf: UPDATE AVAILABLE' "$work/out" || failed "outdated --quiet didn't see g.gguf's update"
grep -q 'up to date' "$work/out" && failed "outdated --quiet listed an up-to-date file"
grep -q '^Checked [0-9]* model files on Hugging Face; 1 to act on\.$' "$work/out" ||
  failed "outdated --quiet didn't give its count"
mm "$T" update g.gguf || { cat "$work/out" >&2; failed "update"; }
[ "$(cat "$T/models/g.gguf")" = "GGUF generalist, improved" ] || failed "update didn't replace g.gguf"
mm "$T" check || { cat "$work/out" >&2; failed "check after update"; }

# remove archives the model, and restore brings it back.
mm "$T" remove s1 || { cat "$work/out" >&2; failed "removing the specialist"; }
mm "$T" list
grep -q '^s1 ' "$work/out" && failed "removing s1 left it in the list"
[ -f "$T/models/s1/d.gguf" ] || failed "removing s1 deleted its files"
mm "$T" restore s1 || { cat "$work/out" >&2; failed "restoring s1"; }
[ "$(model_json "$L" s1 | jq -r .ttl)" = 600 ] || failed "restoring s1 didn't bring its entry back"
mm "$T" remove s1 || { cat "$work/out" >&2; failed "removing s1 again"; }

# prune lists what no model uses, and --delete removes it.
mm "$T" prune || { cat "$work/out" >&2; failed "prune"; }
grep -q 's1/d.gguf' "$work/out" || failed "prune didn't list s1's files"
mm "$T" prune --delete s1/d.gguf || { cat "$work/out" >&2; failed "prune --delete FILE"; }
[ ! -e "$T/models/s1/d.gguf" ] || failed "prune --delete FILE didn't delete it"
mm "$T" prune --delete || { cat "$work/out" >&2; failed "prune --delete"; }

# A MODELS_DIR that could reach outside itself is refused, before any
# command runs.
cp "$T/config.local.sh" "$T/config.local.sh.good"
for bad in "" / "$T/models/" "$T/models/../models" "$T//models" models; do
  { cat "$T/config.local.sh.good"; echo "MODELS_DIR=\"$bad\""; } > "$T/config.local.sh"
  mm "$T" prune && failed "manage-models accepted MODELS_DIR=\"$bad\""
  grep -q '^ERROR: MODELS_DIR' "$work/out" || failed "MODELS_DIR=\"$bad\" wasn't refused for itself"
done
mv "$T/config.local.sh.good" "$T/config.local.sh"

report_end "$fail"