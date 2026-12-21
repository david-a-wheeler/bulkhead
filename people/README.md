# people/

Each person's own bulkhead settings, tracked so they're the same on
every machine, in `people/NAME/`:

- `config.sh`: settings that override `config.sh`'s defaults (e.g.,
  your git identity, and `yes` for the personal choices you want).
- `AGENTS.md`: your global instructions for every harness, if you want
  your own; point `AGENTS_MD` at it. Start from `agents-AGENTS.md`,
  which describes the environment, and add your preferences.

To use yours, put this line in `config.local.sh` (gitignored) on the
Mac and on each VM:

```
. "$SCRIPT_DIR/people/NAME/config.sh"
```

Anything after that line in `config.local.sh` overrides it for that
machine alone.
