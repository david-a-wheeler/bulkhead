# shellcheck shell=sh disable=SC2154 # host-setup.sh sets the variables.
# host-parts/secrets.sh: the secrets server, which gives a VM a secret
# from Keychain once you approve. host-setup.sh sources it, if PARTS
# lists secrets.

echo "== Installing secrets-server.py =="
mkdir -p "$HOME/bin"
render_template "$SCRIPT_DIR/secrets-server.template.py" "$HOME/bin/secrets-server.py.new" \
  "SECRETS_SERVER_PORT=$SECRETS_SERVER_PORT" "KEYCHAIN_PREFIX=$KEYCHAIN_PREFIX" "UTMCTL=$UTMCTL"
chmod 755 "$HOME/bin/secrets-server.py.new"
secrets_changed=false
if install_if_changed "$HOME/bin/secrets-server.py.new" "$HOME/bin/secrets-server.py"; then
  secrets_changed=true
fi

echo "== Installing the secrets-server LaunchAgent =="
mkdir -p "$HOME/Library/LaunchAgents"
secrets_plist="$HOME/Library/LaunchAgents/com.user.secretsserver.plist"
render_template "$SCRIPT_DIR/com.user.secretsserver.template.plist" "$secrets_plist.new" "HOME=$HOME"
if install_if_changed "$secrets_plist.new" "$secrets_plist"; then
  secrets_changed=true
fi
if load_agent com.user.secretsserver "$secrets_plist" "$secrets_changed"; then
  echo "Started com.user.secretsserver."
fi
