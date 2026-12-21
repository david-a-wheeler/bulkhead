# shellcheck shell=sh disable=SC2154 # vm-setup.sh sets the variables.
# vm-parts/compart.sh: Compart, which runs each agent in its
# workspace's compartment, and bulkhead's site files for it. After the
# secrets part, since Compart pins git's settings as they are then.
# vm-setup.sh sources it, if PARTS lists compart.

echo "== Installing compart (runs AI harnesses in compartments; see compart/README.md) =="
# compart is its own project, cloned into compart/ (see COMPART_URL in
# config.sh).
[ -d "$SCRIPT_DIR/compart/.git" ] || git clone "$COMPART_URL" "$SCRIPT_DIR/compart"
# After configure_git_niceties and the credential helpers above, since
# compart's git safety settings pin their values as they are now.
"$SCRIPT_DIR/compart/install.sh"
# ~/.profile reads compart's git safety settings too, so login shells
# that aren't part of the desktop session (e.g., over ssh) get them.
install_managed_block "$SCRIPT_DIR/vm-profile-block.sh" "$HOME/.profile"
# bulkhead's site files for compart (see compart/harnesses/README.md),
# root-owned like compart: the harnesses for the Mac's engine, env.sh
# (gh's public token; our secrets removed), decoy secrets that fit a
# bulkhead VM, and (if PARTS lists prose-style) git-commit-msg, which
# checks every commit message in every repository with
# check-prose-style. That's a style check, not a security control, so
# "git commit --no-verify" may skip it.
site_new=/usr/local/etc/compart.new
sudo rm -rf "$site_new"
sudo install -d -m 755 "$site_new" "$site_new/harnesses" "$site_new/git-hooks" "$site_new/decoys"
sudo install -m 644 "$SCRIPT_DIR/compart-site/env.sh" "$SCRIPT_DIR/compart-site/engine.sh" "$site_new/"
sudo install -m 644 "$SCRIPT_DIR"/compart-site/harnesses/* "$site_new/harnesses/"
sudo install -m 644 "$SCRIPT_DIR"/compart-site/decoys/* "$site_new/decoys/"
! has_part prose-style ||
  sudo install -m 755 "$SCRIPT_DIR/git-commit-msg" "$site_new/git-hooks/commit-msg"
sudo rm -rf /usr/local/etc/compart.old
[ ! -e /usr/local/etc/compart ] || sudo mv /usr/local/etc/compart /usr/local/etc/compart.old
sudo mv "$site_new" /usr/local/etc/compart
sudo rm -rf /usr/local/etc/compart.old
