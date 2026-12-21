# shellcheck shell=sh disable=SC2154 # vm-setup.sh sets the variables.
# vm-parts/secrets.sh: the clients of the Mac's secrets server, which
# git and gh use. vm-setup.sh sources it, if PARTS lists secrets.

echo "== Installing the secrets server's clients =="
# secrets-client asks the Mac's secrets server for a secret (see
# secrets-client.template.py); vm-git-helper, heroku-session, and
# gh-session use it.
install_rendered secrets-client.template.py /usr/local/bin/secrets-client 755 "SECRETS_SERVER_PORT=$SECRETS_SERVER_PORT"
sudo install -m 755 "$SCRIPT_DIR/vm-git-helper" "$SCRIPT_DIR/heroku-session" "$SCRIPT_DIR/gh-session" /usr/local/bin/
# git's credential helper for each GIT_SECRETS host: git picks the one
# for a remote by its URL. An absolute path, since git takes a bare name
# to mean git-credential-NAME.
for pair in $GIT_SECRETS; do
  git_config_set "credential.https://${pair%%:*}.helper" "/usr/local/bin/vm-git-helper ${pair#*:}"
done
