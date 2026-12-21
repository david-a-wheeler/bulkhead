# shellcheck shell=sh disable=SC2154 # vm-setup.sh sets the variables.
# vm-parts/engine.sh: what uses the Mac's local AI engine: pi,
# infer-models, my-gen-image, and infer-logs. vm-setup.sh sources it, if
# PARTS lists engine.

echo "== Local AI: pi, compart pi, and infer-logs =="
# See local-ai-plan.md. Only a VM with the engine's API key can use the
# Mac's engine. host-setup.sh copies the key into ~/.config/bulkhead on
# each running VM that has that directory, so we create it here (no
# nono profile grants it). We install everything else either way, so
# the order of the two runs doesn't matter; compart pi and infer-logs
# wait for the key.
key_dir="$(dirname "$INFER_KEY_FILE")"
[ -d "$key_dir" ] || { mkdir -p "$(dirname "$key_dir")" && mkdir -m 700 "$key_dir"; }
[ ! -f "$INFER_KEY_FILE" ] || chmod 600 "$INFER_KEY_FILE"
pi_package=@earendil-works/pi-coding-agent
install_npm_tool pi PI "$pi_package" "$PI_MIN" "$PI_PIN"

# infer-models (what the engine serves now, for any client, checked by
# infer-models.jq), and compart pi,
# which runs it each time pi starts and writes pi's models.json with
# pi-models.jq. So changing the models on the Mac needs nothing done
# here. An old models.json stays until compart pi first reaches the engine.
install_rendered infer-models.template.sh /usr/local/bin/infer-models 755 "INFER_PORT=$INFER_PORT"
# pi reads global instructions from ~/.pi/agent/AGENTS.md, so point
# that at the shared ones, unless you've put your own file there.
pi_agents="$HOME/.pi/agent/AGENTS.md"
if [ ! -e "$pi_agents" ] && [ ! -L "$pi_agents" ]; then
  mkdir -p "$(dirname "$pi_agents")"
  ln -s "$HOME/.agents/AGENTS.md" "$pi_agents"
elif [ "$(readlink "$pi_agents" 2> /dev/null)" != "$HOME/.agents/AGENTS.md" ]; then
  echo "WARNING: $pi_agents isn't a link to ~/.agents/AGENTS.md, so pi doesn't get the shared instructions." >&2
fi
sudo install -d -m 755 /usr/local/libexec/bulkhead
# The engine's harnesses' jq programs, and our pi extensions:
# pi-prose-style.js makes pi check what it writes with
# check-prose-style, as Claude Code's hook does, and pi-next-steps.js
# has pi act on NEXT-STEPS.md once it's done. Root-owned, so no
# sandboxed agent can change them.
sudo install -m 644 "$SCRIPT_DIR/infer-models.jq" "$SCRIPT_DIR/pi-models.jq" "$SCRIPT_DIR/goose-llama-swap.jq" \
  "$SCRIPT_DIR/pi-prose-style.js" "$SCRIPT_DIR/pi-next-steps.js" /usr/local/libexec/bulkhead/
# pi's thinking defaults, unless you've set your own (pi saves the
# level you pick): think at "high", with 32768 tokens for it instead of
# pi's 16384. Qwen evaluated Qwen3.8-27B's coding with up to 32768
# tokens per turn. pi treats "xhigh" as "high", so this budget is
# pi's most. And our extensions (above). Other settings stay.
mkdir -p "$HOME/.pi/agent"
pi_extensions=pi-next-steps.js
! has_part prose-style || pi_extensions="pi-prose-style.js $pi_extensions"
# shellcheck disable=SC2016,SC2086 # jq's own variables; split the list.
jq_update "$HOME/.pi/agent/settings.json" '.defaultThinkingLevel //= "high" | .thinkingBudgets.high //= 32768
    | reduce ($ARGS.positional[] | "/usr/local/libexec/bulkhead/" + .) as $ext
        (.; .extensions |= (. // [] | if any(. == $ext) then . else . + [$ext] end))' \
  --args $pi_extensions
# my-gen-image makes and edits images with the engine's image models,
# from any client with a shell. agents/ holds what clients look for in
# ~/.agents, e.g., its skill (agents/skills/my-gen-image), where Agent
# Skills clients (e.g., pi) find it. Other files there are kept.
sudo install -m 755 "$SCRIPT_DIR/my-gen-image" /usr/local/bin/
mkdir -p "$HOME/.agents"
cp -R "$SCRIPT_DIR/agents/." "$HOME/.agents/"
if [ ! -s "$INFER_KEY_FILE" ]; then
  echo "WARNING: no $INFER_KEY_FILE yet, so compart pi and infer-logs can't use the" >&2
  echo "local AI engine; run ./host-setup.sh on the Mac to copy it here." >&2
elif /usr/local/bin/infer-models > /dev/null; then
  echo "The engine answers; compart pi asks it for its models each time pi starts."
else
  echo "WARNING: the local AI engine didn't answer through the tunnel; compart pi needs" >&2
  echo "it (on the Mac, see ./infer-access.sh)." >&2
fi
install_rendered infer-logs.template.sh /usr/local/bin/infer-logs 755 "INFER_PORT=$INFER_PORT"
# A systemd user unit, but root-owned in /etc/systemd/user.
sudo mkdir -p /etc/systemd/user
sudo install -m 644 "$SCRIPT_DIR/infer-logs@.service" /etc/systemd/user/
systemctl --user daemon-reload
systemctl --user enable infer-logs@proxy.service infer-logs@upstream.service
# Restart, not just start, to pick up a new infer-logs.
systemctl --user restart infer-logs@proxy.service infer-logs@upstream.service
echo "Once the Mac gives this VM access (./infer-access.sh shared), try: compart pi --print 'Say hello in five words.'"
echo "Engine logs: journalctl --user -u 'infer-logs@*'"
