# engine.sh: what bulkhead's harnesses that use the Mac's local AI
# engine (see local-ai-plan.md) share. They source it (see compart's
# harnesses/README.md); vm-setup.sh installs it in /usr/local/etc/compart.
# shellcheck shell=sh disable=SC2154 # compart sets harness and yolo before its harness sources this file.

bulkhead_lib="${BULKHEAD_LIB_DIR:-/usr/local/libexec/bulkhead}"

# engine_need_file FILE...: stop if FILE, which vm-setup.sh installs, is
# missing or empty (e.g., after a crash while it ran), rather than fail
# later with an error that doesn't say why.
engine_need_file() {
  for nf in "$@"; do
    [ -s "$nf" ] || die "$nf is missing or empty; run ./vm-setup.sh to reinstall it."
  done
}

# engine_setup: reach the engine through this VM's SSH tunnel. Sets
# $engine_models to what the engine serves now (infer-models' answer,
# also exported as INFER_MODELS, for tools the harness runs that need
# it), $engine_default to the model the Mac's list marks "default:
# true", $engine_url to its URL, $engine_port to its port on 127.0.0.1
# (where the tunnel ends), and compart's $forward, so that port reaches
# the compartment. The shared allowlist has no model providers; these
# harnesses need only the engine, a VM service. The API key comes from
# a file only you can read (host-setup.sh on the Mac copies it here),
# and reaches the harness only through its environment, as
# INFER_API_KEY. If the engine doesn't answer, the harness can't work,
# so we stop; infer-models says why.
engine_setup() {
  engine_need_file /usr/local/bin/infer-models "$bulkhead_lib/infer-models.jq"
  engine_key_file="$HOME/.config/bulkhead/infer-api-key"
  [ -s "$engine_key_file" ] ||
    die "there's no $engine_key_file; run ./host-setup.sh on the Mac to copy it here."
  engine_models="$(/usr/local/bin/infer-models)" || die "can't reach the engine (see above)."
  # infer-models checks the engine's answer, so this fails only if
  # infer-models itself is wrong; e.g., an empty one prints nothing.
  printf '%s' "$engine_models" | jq -e '.models | type == "array"' > /dev/null 2>&1 ||
    die "infer-models gave no list of models; if /usr/local/bin/infer-models is damaged, run ./vm-setup.sh to reinstall it."
  engine_default="$(printf '%s' "$engine_models" | jq -r '.default // empty')"
  [ -n "$engine_default" ] ||
    echo "compart $harness: WARNING: the engine has no default model (see ./manage-models.sh default on the Mac)." >&2
  engine_url="$(/usr/local/bin/infer-models --url)"
  engine_port="${engine_url#http://127.0.0.1:}"
  engine_port="${engine_port%%/*}"
  case "$engine_url" in
    http://127.0.0.1:*/*) ;;
    *) engine_port="" ;;
  esac
  case "$engine_port" in
    '' | *[!0-9]*) die "infer-models gave no engine URL; if /usr/local/bin/infer-models is damaged, run ./vm-setup.sh to reinstall it." ;;
  esac
  # shellcheck disable=SC2034 # compart reads forward (see its harnesses/README.md).
  forward="$engine_port"
  INFER_API_KEY="$(cat "$engine_key_file")"
  INFER_MODELS="$engine_models"
  export INFER_API_KEY INFER_MODELS
}

# engine_write FILE JQFILE: rewrite FILE from $engine_models with
# JQFILE, if that changes it, keeping the old one as FILE.bak. So a
# change on the Mac (see manage-models.sh there) reaches the harness the
# next time you start it.
engine_write() {
  mkdir -p "$(dirname "$1")"
  ew_new="$(mktemp "$1.XXXXXX")"
  printf '%s' "$engine_models" | jq -f "$2" > "$ew_new" || { rm -f "$ew_new"; exit 1; }
  if cmp -s "$ew_new" "$1"; then
    rm -f "$ew_new"
    return
  fi
  [ ! -f "$1" ] || cp "$1" "$1.bak"
  chmod 644 "$ew_new"
  mv "$ew_new" "$1"
}

# engine_note MODEL: if the engine hasn't loaded MODEL yet (for a
# variant, the model it's a variant of), say so, since then the first
# reply waits while the Mac loads it. Says nothing if the engine doesn't
# answer, so a session still starts.
engine_note() {
  en_id="$(printf '%s' "$engine_models" |
    jq -r --arg m "$1" 'first(.models[] | select(.id == $m) | .variant_of // .id) // $m')"
  en_running="$(printf 'Authorization: Bearer %s\n' "$INFER_API_KEY" |
    curl -s -m 2 -H @- "${engine_url%/v1}/running")" || return 0
  en_state="$(printf '%s' "$en_running" |
    jq -r --arg m "$en_id" 'first(.running[] | select(.model == $m) | .state) // "none"' 2> /dev/null)" ||
    return 0
  [ "$en_state" = ready ] ||
    echo "compart: the local engine hasn't loaded $1 yet, so its first reply may take a minute or more." >&2
}

# engine_goose: (after engine_need_file "$bulkhead_lib/goose-llama-swap.jq")
# set up goose (the CLI, or with "gui", the desktop app) for
# the engine, through goose's own llama_swap provider (which speaks
# llama-swap's OpenAI-compatible API), not its openai one, which would
# show the engine as "OpenAI". Sets $engine_goose_model to the model
# that will be used, if we know it. Set GOOSE_MODEL to use a model other
# than the engine's default. The key is in goose's environment, so it
# needs no keyring (a compartment has none).
engine_goose() {
  engine_setup
  # goose's model picker lists what the engine serves. That directory
  # is your shared goose setup, which compartments see read-only.
  engine_write "$HOME/.config/goose/custom_providers/llama_swap.json" "$bulkhead_lib/goose-llama-swap.jq"
  engine_goose_user_model="${GOOSE_MODEL:-}"
  GOOSE_MODEL="${GOOSE_MODEL:-$engine_default}"
  [ -n "$GOOSE_MODEL" ] ||
    die "there's no default model to use (see the warning above); set GOOSE_MODEL, or set a default on the Mac with ./manage-models.sh default."
  GOOSE_CONTEXT_LIMIT="$(printf '%s' "$engine_models" |
    jq -r --arg m "$GOOSE_MODEL" '.models[] | select(.id == $m) | .context // empty')"
  [ -n "$GOOSE_CONTEXT_LIMIT" ] ||
    die "the engine serves no text model $GOOSE_MODEL (see infer-models)."
  # Its host is the engine's URL without /v1. These set up only that
  # provider.
  LLAMA_SWAP_HOST="${engine_url%/v1}"
  LLAMA_SWAP_API_KEY="$INFER_API_KEY"
  GOOSE_DISABLE_KEYRING=1
  export LLAMA_SWAP_HOST LLAMA_SWAP_API_KEY GOOSE_DISABLE_KEYRING
  # With approvals none, goose's auto mode, which asks nothing. Its
  # environment beats its config.yaml, so the app's setting can't
  # change it.
  if "$yolo"; then
    GOOSE_MODE=auto
    export GOOSE_MODE
  fi
  # goose takes settings from its environment before its config.yaml,
  # so a provider or model set here can't be changed in the app (it
  # saves your choice, then goes on using ours). So the CLI gets them
  # here; the app gets a model only if you set GOOSE_MODEL, and
  # otherwise uses what you choose in it, starting with llama_swap and
  # the engine's default (see config.yaml below). goose gets a model's
  # context size from llama-swap.
  GOOSE_PROVIDER=llama_swap
  # shellcheck disable=SC2034 # harnesses/goose-gui reads engine_goose_model.
  if [ "${1:-}" != gui ] || [ -n "$engine_goose_user_model" ]; then
    export GOOSE_PROVIDER GOOSE_MODEL GOOSE_CONTEXT_LIMIT
    engine_goose_model="$GOOSE_MODEL"
  else
    engine_goose_model=""
  fi
  # Without a config.yaml, plain goose runs its whole first-time setup,
  # provider and all; with one that names the provider and model (the
  # rest is in its environment), it asks only what's left, e.g., about
  # telemetry. So we give the compartment's own ~/.config/goose one
  # unless it has one. The model is a JSON string, which is also YAML,
  # since model names can hold colons. The agent can write this
  # directory, and we run outside every sandbox, so we never follow or
  # replace anything there: set -C (with O_EXCL) refuses an existing
  # name, even a symlink.
  engine_goose_dir="$(state_path "$HOME/.config/goose")"
  if [ ! -e "$engine_goose_dir/config.yaml" ] && [ ! -L "$engine_goose_dir/config.yaml" ]; then
    [ -d "$engine_goose_dir" ] || mkdir -m 700 "$engine_goose_dir"
    (set -C && printf '%s\n' "# Written by compart goose, which sets the rest in goose's environment." \
      "GOOSE_PROVIDER: llama_swap" "GOOSE_MODEL: $(jq -n --arg m "$GOOSE_MODEL" '$m')" > "$engine_goose_dir/config.yaml") || :
  fi
}
