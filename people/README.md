# people/

Each person's own bulkhead settings, in `people/NAME/`, checked into
git so a `git pull` brings them to the Mac and every VM. For example,
`people/dwheeler/` is David A. Wheeler's.

- `config.sh`: settings that override `config.sh`'s defaults (e.g.,
  your git identity, and `yes` for the personal choices you want).
- `AGENTS.md` (optional): your global instructions for every harness.

## Setting up your own

1. Fork bulkhead (or clone it and work on a branch of your own), so you
   can commit your directory and still pull upstream's changes.
2. Make your directory, starting from the defaults:

   ```
   mkdir people/NAME
   cp default-AGENTS.md people/NAME/AGENTS.md
   ```

   Then add your preferences to `people/NAME/AGENTS.md` (e.g., how you
   want agents to write, or how you like to work); skip this step if
   the default is enough.
3. Create `people/NAME/config.sh` with what you want to change from
   `config.sh`'s defaults; see `config.sh` for what each one does. For
   example:

   ```
   # shellcheck shell=sh disable=SC2034 # This file only sets variables.
   GIT_USER_NAME="Your Name"
   GIT_USER_EMAIL="you@example.com"
   VM_USER="yourname"
   AGENTS_MD="$SCRIPT_DIR/people/NAME/AGENTS.md"
   PARTS="$PARTS prose-style"
   ```

4. Commit both files, and push them to your fork.
5. On the Mac and on each VM, after you pull, link `config.local.sh`
   (git ignores it) to your settings, in the repository's top directory:

   ```
   ln -s people/NAME/config.sh config.local.sh
   ```

   The setup scripts stop if there's no `config.local.sh`, so they
   never quietly use settings that aren't yours. If one machine needs
   something different, replace the link with a file that sources yours
   (`. "$SCRIPT_DIR/people/NAME/config.sh"`) and then sets what differs.
   Then run `./host-setup.sh` (on the Mac) or
   `./vm-setup.sh` (on a VM) as usual; see [INSTALL.md](../INSTALL.md).

Don't put secrets here: this directory is in git, and its files are
copied to every VM. Secrets go in the Mac's Keychain (see
`host-secrets.sh`).

If you'd rather not keep your settings in git at all, skip
`people/`: copy `config.local.sh.example` to `config.local.sh` on each
machine, and set them there.
