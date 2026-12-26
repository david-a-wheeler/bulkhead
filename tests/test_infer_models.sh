#!/bin/sh
# test_infer_models.sh: check the VM side of the model list: that
# infer-models turns llama-swap's /v1/models listing into the normalized
# form its clients use, and that pi-models.jq and goose-llama-swap.jq
# turn that into each harness's provider config, refusing bad listings.
# The list's own rules and the config rendering are checked in
# tests/test_models.py. Run by ci.sh.
# shellcheck disable=SC2016 # the expected values hold literal ${...} etc.
set -eu
# shellcheck source=SCRIPTDIR/../compart/tests/report.sh
. "$(dirname "$0")/../compart/tests/report.sh"
report_begin test_infer_models.sh "$(dirname "$0")/.."

TESTS="$(cd "$(dirname "$0")" && pwd)"
SCRIPT_DIR="$(cd "$TESTS/.." && pwd)"
cd "$SCRIPT_DIR"
mkdir -p .tmp
tmp="$(mktemp -d)"
trap 'report_on_exit; report_clean "${tmp:?}"' EXIT
. ./config.sh
. ./common.sh

fail=0
failed() {
  echo "FAILED: $1" >&2
  fail=$((fail + 1))
}

# infer-models, with its filter from the repo, not where vm-setup.sh
# installs it.
render_template infer-models.template.sh "$tmp/infer-models.installed" "INFER_PORT=$INFER_PORT"
sed "s|^FILTER=.*|FILTER=\"$SCRIPT_DIR/infer-models.jq\"|" "$tmp/infer-models.installed" > "$tmp/infer-models"

# llama-swap v265's real listing for initial-models.yaml, trimmed to the
# fields we use. A variant (type "alias") repeats its model's metadata
# and comes first here, so picking it as the default would show. The
# image model, and qwen3.8-27b's capabilities.in (which its alias
# shares), are added as llama-swap's api.go would list them: the image
# model must not reach pi, and pi must learn which models take images.
listing='{"data": [{"id": "flux2-klein-4b", "name": "FLUX.2-klein 4B Q8_0 (images)", "architecture": {"input_modalities": ["text"], "output_modalities": ["image"], "modality": "text->image"}, "meta": {"llamaswap": {"type": "model"}}}, {"id": "qwen3.8-27b:instruct", "name": "Qwen3.8-27B Q8_0", "architecture": {"input_modalities": ["text", "image"], "output_modalities": ["text"], "modality": "text+image->text"}, "context_length": 262144, "meta": {"llamaswap": {"default": true, "max_tokens": 16384, "modelID": "qwen3.8-27b", "type": "alias"}, "n_ctx": 262144}}, {"id": "qwen3-0.6b", "name": "Qwen3-0.6B Q4_0 (tests)", "context_length": 32768, "meta": {"llamaswap": {"max_tokens": 4096, "type": "model"}, "n_ctx": 32768}}, {"id": "qwen3.8-27b", "name": "Qwen3.8-27B Q8_0", "architecture": {"input_modalities": ["text", "image"], "output_modalities": ["text"], "modality": "text+image->text"}, "context_length": 262144, "meta": {"llamaswap": {"aliases": ["qwen3.8-27b:instruct"], "default": true, "max_tokens": 16384, "type": "model"}, "n_ctx": 262144}}]}'
infer_models_stdin() {
  sh "$tmp/infer-models" --stdin
}
got="$(printf '%s' "$listing" | infer_models_stdin |
  jq -c '[.url, .default, [.models[] | [.id, .variant_of, .context, .max_tokens, .input, .output]]]')"
want='["http://127.0.0.1:'"$INFER_PORT"'/v1","qwen3.8-27b",[["flux2-klein-4b",null,null,null,["text"],["image"]],["qwen3.8-27b:instruct","qwen3.8-27b",262144,16384,["text","image"],["text"]],["qwen3-0.6b",null,32768,4096,["text"],["text"]],["qwen3.8-27b",null,262144,16384,["text","image"],["text"]]]]'
[ "$got" = "$want" ] || failed "infer-models gave $got, not $want"
got="$(printf '%s' "$listing" | infer_models_stdin | jq -f pi-models.jq |
  jq -c '[.providers["mac-local"].models[] | [.id, .name, .contextWindow, .maxTokens, .input]]')"
want='[["qwen3.8-27b:instruct","Qwen3.8-27B Q8_0 (qwen3.8-27b:instruct)",262144,16384,["text","image"]],["qwen3-0.6b","Qwen3-0.6B Q4_0 (tests)",32768,4096,["text"]],["qwen3.8-27b","Qwen3.8-27B Q8_0",262144,16384,["text","image"]]]'
[ "$got" = "$want" ] || failed "pi-models.jq gave $got, not $want"
got="$(printf '%s' "$listing" | infer_models_stdin | jq -f pi-models.jq | jq -c '.providers["mac-local"] |
  [.baseUrl, .apiKey, .compat, ([.models[].reasoning] | unique)]')"
want='["http://127.0.0.1:'"$INFER_PORT"'/v1","${INFER_API_KEY}",{"maxTokensField":"max_tokens"},[false]]'
[ "$got" = "$want" ] || failed "pi-models.jq's provider settings are $got, not $want"
got="$(printf '%s' "$listing" | infer_models_stdin | jq -c -f goose-llama-swap.jq |
  jq -c '[.name, .engine, .api_key_env, .base_url, [.models[] | [.name, .context_limit, .max_tokens]]]')"
want='["llama_swap","openai","LLAMA_SWAP_API_KEY","${LLAMA_SWAP_HOST}/v1/chat/completions",[["qwen3.8-27b:instruct",262144,16384],["qwen3-0.6b",32768,4096],["qwen3.8-27b",262144,16384]]]'
[ "$got" = "$want" ] || failed "goose-llama-swap.jq gave $got, not $want"
got="$(printf '%s' '{"data": [{"id": "a", "context_length": 1, "meta": {"llamaswap": {"max_tokens": 1}}}]}' |
  infer_models_stdin | jq -c .default)"
[ "$got" = null ] || failed "infer-models gave a default ($got) for a listing with none"
for bad in '{"data": [{"id": "a b", "context_length": 1, "meta": {"llamaswap": {"max_tokens": 1}}}]}' \
  '{"data": [{"id": "a", "context_length": 1}]}' \
  '{"data": [{"id": "a", "context_length": "1", "meta": {"llamaswap": {"max_tokens": 1}}}]}' \
  '{"data": [{"id": "a", "context_length": 1, "meta": {"llamaswap": {"max_tokens": 1, "type": "alias", "modelID": "b c"}}}]}' \
  '{"data": [{"id": "a", "architecture": {"input_modalities": "text"}, "context_length": 1, "meta": {"llamaswap": {"max_tokens": 1}}}]}' \
  '{"data": [{"id": "a", "context_length": 1, "meta": {"llamaswap": {"max_tokens": 1, "default": true}}}, {"id": "b", "context_length": 1, "meta": {"llamaswap": {"max_tokens": 1, "default": true}}}]}' \
  'not JSON'; do
  printf '%s' "$bad" | infer_models_stdin >/dev/null 2>&1 && failed "infer-models accepted $bad"
done

report_end "$fail"