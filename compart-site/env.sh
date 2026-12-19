# env.sh: bulkhead's additions to every compart session's environment
# (see compart's harnesses/README.md). vm-setup.sh installs it in
# /usr/local/etc/compart. compart sources it after removing the usual
# credentials (e.g., GH_TOKEN), just before the session starts.
# shellcheck shell=sh disable=SC2154 # compart sets harness before sourcing this file.

# gh refuses to run without a token, even for public data
# (https://github.com/cli/cli/issues/13307). So instead of your token,
# we give it GH_PUBLIC_TOKEN, a "Public Repositories (read-only)"
# fine-grained PAT that the Mac releases without asking (its name in
# the Keychain ends in "!"; see rotate-github-pat.sh), since leaking it
# does no more harm than having no token. We fetch it here, while we
# still have BULKHEAD_AUTH_SESSION. If that fails, gh treats the empty
# token as none, so gh just doesn't work. GH_CONFIG_DIR is in the
# compartment's own /tmp, so gh sees none of your config; gh makes it
# there.
GH_TOKEN="$(secrets-client --context "compart $harness" --get GH_PUBLIC_TOKEN 2> /dev/null)" || GH_TOKEN=""
GITHUB_TOKEN="$GH_TOKEN"
GH_CONFIG_DIR=/tmp/gh-config
export GH_TOKEN GITHUB_TOKEN GH_CONFIG_DIR

# The secrets-server session (see vm-bash-aliases-block.sh) and the
# Heroku key (see heroku-session).
unset BULKHEAD_AUTH_SESSION HEROKU_API_KEY
