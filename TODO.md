# TODO

- Review SAFE-MCP, a threat catalog for agentic systems. Then compare what we do with it, so we can consider improvements and clarify what we do/don't do
- Similarly, Review OWASP agentic/generative AI materials
- compart: Add nono's network approval ("ask" mode) for sensitive (~/sensitive) workspaces, so a host outside the narrow allowlist can be approved on demand instead of hard-denied. The review found it's not a fit for the default: broad reads leave nothing outside the allowlist to ask about, and it wouldn't close the GET-exfiltration gap. Still to work out: how the user interacts with a request; the UI would need to show the compartment involved and the domain/URL/request being requested.
