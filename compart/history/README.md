# compart's design history

compart began as part of bulkhead, one person's setup for running AI
agents in Linux VMs on a Mac, whose secrets stay on the Mac. These are
that project's design notes and plans for what became compart, kept as
they were written, so you can see why things are as they are. So they
name older commands (e.g., `anon-access`, which `compart` now does
itself), and parts of that setup compart doesn't have (e.g., the Mac's
secrets server and local AI engine). For what compart does now, see
`../compartments.md`; for the decisions that stand, `../design.md`.

- `threat-model.md`: what compartments protect, and from whom.
- `workspace-dossier-plan.md`: workspaces and their dossiers.
- `agent-network-plan.md`: the network policy (nono's proxy, and
  broad access outside `~/sensitive`).
- `snapshot-plan.md`: snapshots of a workspace before each session.
- `gui-plan.md`: GUI programs in compartments (each gets its own
  nested display).
