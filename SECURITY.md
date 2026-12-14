# Security policy

## Reporting a vulnerability

Please report a vulnerability privately, through GitHub: on
<https://github.com/david-a-wheeler/bulkhead/security>, choose "Report
a vulnerability". Don't open a public issue for it.

Tell me what an attacker (e.g., an AI agent in a VM, or a model the
local engine loads) can do that it shouldn't, and how. A command or
script that shows it helps most.

bulkhead is maintained by one person, and it's mostly my own setup, so
I can't promise a response time, but I'll take any credible report
seriously, and I'll credit you when I fix it unless you'd rather I
didn't.

## What counts

The latest commit on `main` is the only supported version.

A vulnerability is a way around what `README.md` and
`architecture.md` say bulkhead protects (e.g., getting a secret
without my approval, or a VM reaching what it shouldn't). For a
problem with compartments themselves, report it to compart instead:
<https://github.com/david-a-wheeler/compart/security>.
