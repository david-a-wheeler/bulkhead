# pi-models.jq: pi's ~/.pi/agent/models.json, from infer-models' output:
# one "mac-local" provider, reached through the VM's tunnel, with every
# model and variant the engine serves that outputs text (pi can only
# chat). compart pi runs it each time pi starts; vm-setup.sh installs it in
# /usr/local/libexec/bulkhead.
# pi reads the literal ${INFER_API_KEY} from its environment (compart pi sets
# it), so the key never goes in the file. pi sends images only to a model
# that says it takes them.
# reasoning is false, so pi sends no reasoning effort of its own (it
# still shows the model's thinking): each model's chat template picks its
# default effort, and you pick another by choosing a variant (e.g.,
# NAME:low or NAME:off; see initial-models.yaml). pi's thinking levels
# don't match every model's (Qwen4 fails on "medium"), and the variants
# work the same way in every harness.
# maxTokensField: llama-server reads max_tokens, not pi's default
# max_completion_tokens.
{
  "$schema": "https://pi.dev/schemas/models.schema.json",
  providers: {"mac-local": {
    baseUrl: .url,
    api: "openai-completions",
    apiKey: "${INFER_API_KEY}",
    compat: {maxTokensField: "max_tokens"},
    models: [.models[] | select(.output | any(. == "text")) | {
      id: .id,
      name: (.name + (if .variant_of != null then " (\(.id))" else "" end)),
      input: (if .input | any(. == "image") then ["text", "image"] else ["text"] end),
      reasoning: false,
      contextWindow: .context,
      maxTokens: .max_tokens
    }]
  }}
}
