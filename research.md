# Research related to running local AI securely

These are background research results related to running local AI securely.

Most of this research was done by Claude and at most lightly edited.
Don't treat this dcoument as truth, it's more a source of ideas to consider.

## Sources

### llama.cpp's own security policy

<https://github.com/ggml-org/llama.cpp/security> (ggml-org; the
SECURITY.md text is undated, and the advisories are dated individually)

This is the most authoritative source here, since it's the engine we run.

* It says there's no reliable way to detect a malicious model, so you
  should run untrusted models in an isolated environment (a container
  or VM). It also says a model's trustworthiness isn't binary.
* For untrusted inputs, it recommends sandboxing, prompt-injection
  testing, keeping llama.cpp updated, and sanitizing input.
* For untrusted networks, it says not to expose the RPC backend
  (`rpc-server`) or llama-server at all, to check artifact hashes
  against known-good values, and to encrypt data in transit. (The
  note about RPC and the server was added in April 2025, commit
  ab47dec, PR #13061.)
* For multi-tenant use, it mentions network separation, rate limits,
  and GPU side channels.
* It says none of the topics under "Using llama.cpp securely" count as
  vulnerabilities. They're operator guidance, not reportable bugs.
* **The private disclosure program is disabled.** Reporters are asked
  to submit fixes as public PRs. So a security fix can be public, and
  visible to attackers, before it's in a release.
* Recent advisories it lists include:
  * GHSA-j8rj-fmpv-wcxw (2026-03-26, Critical): unauthenticated remote
    code execution through the RPC backend (a `GRAPH_COMPUTE`
    buffer=0 bypass).
  * GHSA-96jg-mvhq-q7q7 (2026-03-18, High): GGUF tensor parsing
    overflow.
  * GHSA-3p4r-fq3f-q74v (2026-03-12, High): a bypass of the
    CVE-2025-53630 fix (integer overflow in GGUF parsing).
  * GHSA-8947-pfff-2f3c (2026-01-05, Low): llama-server out-of-bounds
    write.
* Older GGUF parser bugs found in searches: CVE-2025-49847
  (GHSA-8wwf-w4qm-gpqr, a buffer overflow in vocabulary loading,
  fixed in b5662), CVE-2025-53630 (integer overflow in GGUF parsing),
  CVE-2024-21825 (heap overflow, possible code execution when you load
  a crafted `.gguf`), and CVE-2026-52131 (a reachable assertion in the
  GGUF reader, i.e., denial of service). See
  <https://osv.dev/vulnerability/CVE-2025-49847> and
  <https://access.redhat.com/security/cve/CVE-2026-52131>.

### DEF CON 34: 10 vulnerabilities in llama.cpp

<https://www.esecurityplanet.com/threats/def-con-34-10-vulnerabilities-put-local-ai-at-risk/>
(Ken Underhill, eSecurity Planet, 2026-08-10; summarizing Cyera's
research)

* Cyera presented 10 llama.cpp bugs (use-after-free, integer overflow,
  out-of-bounds access) in the Android JNI bindings, llama-server's
  HTTP request lifecycle, and GGUF metadata processing. VulnCheck
  assigned CVE-2026-43622 through CVE-2026-43632 (skipping 43625).
* As of a June 2026 assessment of build b9445, five were unpatched,
  including two llama-server use-after-free bugs, CVE-2026-43631 and
  CVE-2026-43632, each CVSS 9.2.
* Mitigations: don't use `--sleep-idle-seconds` on a server that takes
  untrusted traffic; don't bind to 0.0.0.0 without an authenticating
  reverse proxy; move Android JNI users past b7446; validate input
  before `llama_batch_init`; and don't restore state or KV cache from
  untrusted sources.
* I didn't read Cyera's own report, and I don't know which of the
  five are fixed in the builds we run (b11669 and later).

### "Bleeding Llama": a malicious GGUF leaks Ollama's memory

<https://pasqualepillitteri.it/en/news/2343/bleeding-llama-malicious-gguf-local-llm-memory-leak>
(Pasquale Pillitteri, 2026-05-11)

* Describes CVE-2026-7482 in Ollama's Go GGUF code: an out-of-bounds
  heap read when a GGUF declares tensor dimensions bigger than its real
  data. Three unauthenticated API calls (`POST /api/blobs/sha256:HASH`,
  `/api/create`, `/api/push`) can leak process memory, including other
  users' chats, system prompts, and API keys. The article reports it's
  fixed in Ollama 0.17.1.
* It also mentions CVE-2026-33298 (integer overflow in llama.cpp's
  `ggml_nbytes`, fixed in b7824) and an SGLang GGUF remote code
  execution bug (CVE-2026-5760, CVSS 9.8).
* Mitigations: bind to 127.0.0.1 behind an authenticating reverse
  proxy, check where GGUF files come from, sandbox the runtime (e.g.,
  Docker `--read-only`, Firejail, gVisor, `sandbox-exec`), rotate any
  secrets in the engine's environment, and firewall the port.
* The key point for us: a memory-safe language didn't prevent this, and
  "safe" formats like GGUF still need parsers that can have bugs. A
  memory leak exposes whatever the engine process holds.

### Exposed Ollama servers (Cisco Talos, and others)

<https://blogs.cisco.com/security/detecting-exposed-llm-servers-shodan-case-study-on-ollama>
(Giannis Tziakouris and Elio Biasiotto, Cisco Talos, 2025-09-01)

* Using Shodan banners and ports (Ollama on 11434; llama.cpp on 8000
  and 8080; also vLLM, LM Studio, and others), they found 1,139
  exposed Ollama servers; about 214 (18.8%) were serving models with no
  authentication.
* Mitigations: require an API key or OAuth2, put endpoints behind a
  firewall, VPN, or IP-restricted reverse proxy, rate-limit, change
  default ports, suppress identifying banners, check uploaded models by
  hash or signature, and scan yourself for exposure regularly.

Related reports, which I read only through search summaries:

* SentinelLABS with Censys counted 175,108 unique exposed Ollama hosts
  in 130 countries, and described operators who scan for them and add
  them to a pool of stolen compute (Pillar Security's "Operation
  Bizarre Bazaar" is the best-documented case).
  <https://www.sentinelone.com/labs/silent-brothers-ollama-hosts-form-anonymous-ai-network-beyond-platform-guardrails/>
  (it returned HTTP 429 when we tried to read it, so this is
  unverified).
* The Register's coverage of the Cisco study:
  <https://www.theregister.com/2025/09/02/exposed_ollama_servers_insecure_research/>.
* A Cloud Security Alliance research note (May 2026) says 31% of the
  Ollama servers it queried answered unauthenticated prompts. The
  document says it was produced with AI help and hasn't had official
  CSA review.
  <https://labs.cloudsecurityalliance.org/research/csa-research-note-exposed-ai-infrastructure-selfhosted-secur/>

The common cause is configuration: binding to 0.0.0.0, or permissive
cloud firewall rules. Neither Ollama nor llama-server requires
authentication by default.

### How to secure local LLM inference: sandbox plus egress

<https://www.kunalganglani.com/blog/secure-local-llm-inference>
(Kunal Ganglani, 2026-09-20, updated 2026-10-29)

* Two zones: a "download station" with allowlisted access to model
  registries, and an inference enclave with no Internet access at all.
* Egress controls: Docker `--network none`, host firewall rules scoped
  to a dedicated UID (nftables/iptables owner matching), or Kubernetes
  default-deny egress. Plan for DNS explicitly.
* Run as non-root, drop capabilities (no `SYS_ADMIN`, no
  `--privileged`, no host PID or IPC namespaces), and use a read-only
  root filesystem.
* Pin model hashes in git; prefer safetensors over pickle; scan
  downloads (antivirus or YARA).
* Put the agent's tools (shell, git, browser) in their own sandboxes,
  separate from the engine.
* Log denied egress and DNS queries, and keep the logs about 30 days.
* His ranking of isolation layers (container, VM, gVisor) is opinion,
  not measurement.

### Sandboxing local models on macOS

<https://engineered.at/articles/sandboxing-local-models-on-macos>
(Universal Bits, via Engineered.at, 2026-03-12; the page is short, and
this summary rests mostly on its "AI Summary" block)

* Runs llama-server under macOS `sandbox-exec` with a profile that
  blocks outbound network and limits reads and writes, serving an
  OpenAI-compatible API on port 8080.
* A wrapper downloads missing GGUF files with curl *before* the sandbox
  starts, since the sandbox forbids network.
* Mentions QEMU VMs with SLiRP user networking (reaching the host at
  10.0.2.2:8080) as a heavier option.
* This is the closest match to our design that I found, and it's much
  less detailed than ours. A web search on 2026-10-18 (recorded in
  `local-ai-plan.md`) found no published, tested `(deny default)`
  profile for Metal inference, and I didn't find one now either.

### NVIDIA: sandboxing agentic workflows

<https://developer.nvidia.com/blog/practical-security-guidance-for-sandboxing-agentic-workflows-and-managing-execution-risk>
(Rich Harang, NVIDIA AI Red Team, 2026-01-30)

About coding agents, not inference engines, but it's the most concrete
guidance I found for the harness side.

* The main threat is indirect prompt injection: attacker text arriving
  through repos, pull requests, git history, agent config files
  (`.cursorrules`, `CLAUDE.md`), or MCP responses.
* Mandatory controls:
  * default-deny network egress, with allowlists enforced by an HTTP
    proxy or IP/port rules, and **DNS limited to trusted resolvers**,
    to block DNS exfiltration;
  * no file writes outside the workspace;
  * **no writes to agent config files, hooks, or extensions, even
    inside the workspace.**
* Recommended controls:
  * sandbox the whole IDE and every process it spawns;
  * prefer VM or microVM isolation over shared-kernel sandboxes;
  * per-action approval, not "allow once, run many";
  * inject secrets through a broker rather than environment variables;
  * give sandboxes a lifecycle: ephemeral, or rebuilt periodically, so
    anything an attacker planted doesn't persist.

### The lethal trifecta

<https://simonwillison.net/2025/Jun/16/the-lethal-trifecta/>
(Simon Willison, 2025-06-16)

* An agent that has all three of (1) access to private data,
  (2) exposure to untrusted content, and (3) a way to communicate
  externally can be tricked into sending your data out.
* Guardrail products don't fix it: 95% detection is a failing grade in
  application security.
* For users, the only dependable defense is to never combine all three
  in one agent. For developers, he points to CaMeL and the "Design
  Patterns for Securing LLM Agents against Prompt Injections" paper.
* Vendors usually "fix" each reported attack by closing that one
  exfiltration path, which leaves the others.
* This applies to local models exactly as to cloud ones: running the
  model locally doesn't change what the harness can do.

### Weight-level backdoors ("Lazarus")

<https://www.csoonline.com/article/4247354/rewriting-less-than-10-neurons-in-an-llm-can-turn-it-into-a-sleeper-backdoor.html>
(Gyana Swain, CSO Online, 2026-11-11; reporting Microsoft Research and
Microsoft Threat Intelligence)

* Rewriting a handful of rarely used neurons in a model's final
  feed-forward layer, with no retraining, makes it emit attacker
  commands when it sees a trigger. On Nemotron-Terminal-8B, changing 7
  of over 12,000 neurons gave malicious output in at least 98.8% of
  held-out trigger cases, with similar results on **Qwen 3.6-27B** and
  Gemma-4-31B-IT. The changed models pass standard evaluations.
* It needs write access to the checkpoint, i.e., whoever publishes
  the file you download (including a quantizer or fine-tuner).
* Scanners caught 91.4% of altered checkpoints, with a 9.7% false
  positive rate.
* Recommendations: compare weights against the declared base model,
  verify publishers and hashes, keep approved models in a private
  registry rather than letting tools download directly, restrict agent
  permissions, isolate agent-generated code, control egress, and
  require human approval for high-impact actions.
* Microsoft says it hasn't seen attackers use this yet.
* Related: Anthropic's 2024 "Sleeper Agents" paper showed models that
  write secure code normally but insert vulnerabilities on a trigger,
  surviving safety training (<https://arxiv.org/abs/2401.05566>), and
  "Sleeper Cell" studies time-triggered backdoors in tool-using agents
  (<https://arxiv.org/abs/2603.03371>). I didn't read either paper for
  this summary.

## What we already do

Comparing against `local-ai-plan.md`, we already follow most of this
advice:

* The engine listens only on 127.0.0.1, VMs reach it through SSH
  tunnels, it requires an API key, and CORS is restricted.
* No `--tools`, MCP, RPC backend, `/slots`, `--slot-save-path`, or
  `--sleep-idle-seconds`; no restoring KV state from anywhere.
* Downloads happen outside the engine's sandbox (our `manage-models.sh`
  is the "download station"), each checked against the publisher's
  SHA-256, and only GGUF or safetensors, checked by their first bytes.
* The engine runs as its own hidden account under a macOS sandbox with
  no outbound network (including DNS, as of Phase B2) and almost no
  writes, which is what llama.cpp's policy asks for.
* Harnesses run in VMs under nono, with no long-lived credentials;
  secrets come from a broker that needs a human click.
* We noted GPU side channels (LeftoverLocals) in "Keeping data off the
  SSD".

### Lind

The [Lind project](https://lind-project.github.io/) exists to
execute "untrusted POSIX applications as mutually isolated compartments
inside a single unprivileged host process" with "no kernel modifications,
no elevated privileges... while keeping the isolation mechanism pluggable
and the system-call policy layer uniform".

## Some lessons we aren't using (yet)

In rough order of importance.

1. **Protect agent config and hooks from the agent.** nono lets a
   harness write anywhere under the current directory, which includes
   `.git/config`, `.git/hooks/`, `AGENTS.md`, `CLAUDE.md`, and any
   per-project harness settings. I believe that's a real path out of
   the sandbox: a harness could set `core.hooksPath` or add a hook in a
   repo's `.git/config`, and the next time *I* run `git commit` or
   `git push` outside the sandbox, the hook runs as me, with my
   `BULKHEAD_AUTH_SESSION`. NVIDIA calls blocking these writes
   mandatory. I haven't tested whether a repo-local `core.hooksPath`
   overrides our global one (git's normal precedence says it does).
   This applies to every VM, not just the local AI.

   A plain nono profile can't do this on Linux: Land&#108;ock is allow-only,
   so it can't deny a subdirectory of an allowed one, and nono refuses
   to start with an overlapping `deny` rather than ignore it. nono's
   supervised mode (seccomp-notify checks of each open against a deny
   list) is the documented Linux workaround; I haven't tried it. From
   outside the sandbox, `git -c core.hooksPath=...` in the human-side
   wrapper beats repo-local config, but it only covers hooks: other
   repo-local settings (e.g., `core.fsmonitor`, `core.sshCommand`,
   filter drivers) also run commands. So a fuller fix would check a
   sandbox-touched repo's `.git/config` and `.git/hooks` before I run
   git in it, or run my git commands in a sandbox too.

2. **Design the secure VM around the lethal trifecta.** It'll have
   private data by definition, and probably untrusted content (web
   pages, documents). The planned domain allowlist narrows the third
   leg but doesn't remove it: any allowed host that accepts data (a
   code host, a paste site, a search engine's query string) is an
   exfiltration channel. I think the safest design is that a session
   with the sensitive data has *no* external communication, and
   anything needing the Internet happens in a separate session or VM,
   with me moving data between them.

3. **Restrict DNS in the VMs.** `nftables.template.conf` allows DNS
   (port 53) to any server, so data can leave in DNS queries even when
   HTTP is allowlisted. We closed this on the host (Phase B2), not in
   the VMs. For the secure VM, allow DNS only to the one resolver, and
   check whether nono's `--allow-domain` proxy also stops DNS lookups
   by commands the harness runs.

4. **Treat a matching SHA-256 as provenance, not safety.** It proves we
   got the file the publisher posted; Lazarus shows a publisher (or
   anyone who can change their repo) can backdoor weights invisibly,
   and it was demonstrated on a Qwen 27B model. We already prefer
   well-known quantizers; I'd go further: prefer files from the
   original lab or ggml-org, treat fine-tunes and "abliterated" models
   as untrusted (we already found one that broke tool calls), and keep
   reviewing what the model writes and runs as I would a stranger's
   pull request. Weight comparison against a base model isn't
   practical for quantized files today.

5. **Watch llama.cpp's advisories, and don't let the cooling period
   delay security fixes.** llama.cpp has no private disclosure, so
   fixes appear as public PRs before releases, and the DEF CON work
   left critical server bugs unpatched for months. Our 4-day cooling
   period is good against malicious releases, but it also delays fixes.
   We already have the lever (raising `LLAMA_CPP_MIN` installs a newer
   release); what's missing is a habit or a script that checks the
   advisory list and says when to use it. Our exposure is lower than
   most, since only the VMs can reach the engine and only with the key.

6. **Rebuild the secure VM periodically, or use snapshots.** NVIDIA
   recommends ephemeral or periodically rebuilt sandboxes, so anything
   planted (in dotfiles, caches, or project files) doesn't persist. Our
   VMs are long-lived. `vm-setup.sh` is idempotent, which makes
   rebuilding from scratch practical; a UTM snapshot taken after setup
   would make it quick.

7. **Review sandbox denials routinely.** Both Ganglani and NVIDIA
   recommend logging denied egress. We check the macOS sandbox log by
   hand after changes; a periodic check (perhaps in `infer-doctor.sh`)
   would catch a compromised or misbehaving engine probing for a way
   out.

Things considered and don't think we need: changing default ports and
hiding banners (the engine isn't reachable from any network), rate
limiting (single user), antivirus or YARA scans of GGUF files (unlikely
to catch a parser exploit or a weight backdoor), and an mTLS reverse
proxy (SSH tunnels already authenticate and encrypt the path).

## Other AI agent sandboxes

I searched on 2026-11-29 for sandboxes for AI agents other than nono
and OpenShell (see `openshell.md`), concentrating on open source
software. There are a lot: two community lists, one
[gist](https://gist.github.com/wincent/2752d8d97727577050c043e4ff9e386e)
(2026-05, with later comments) and
[awesome-agent-sandbox](https://github.com/fishman/awesome-agent-sandbox),
together name about 100. Most are small wrappers around Docker,
bubblewrap, Seatbelt, or a VM. Below I summarize the ones I think
matter most to us, from each project's own README unless I say
otherwise. I didn't install or test any of them.

### Summary

* **Process sandboxes like nono** (no container or VM; they confine a
  process on your real files): Anthropic's
  [sandbox-runtime](#anthropic-sandbox-runtime-srt) (`srt`, which is
  what Claude Code's own sandbox uses), [Greywall](#greywall-and-fence)
  (a fork of Fence), [landrun](#landrun), and the sandbox built into
  [Codex CLI](#codex-cli-built-in-sandbox). `srt` is the closest
  competitor to nono, and I think it's the one worth a closer look.
* **Local microVM sandboxes** (each agent gets its own kernel, like
  OpenShell's microVM driver): [Gondolin](#gondolin),
  [microsandbox](#microsandbox), [smolvm](#smolvm), and
  [Matchlock](#matchlock). Docker's [`sbx`](#docker-sandboxes-sbx) does
  the same, but I found no source saying it's open source. Inside our
  UTM VMs, all of these need nested virtualization, the same open
  question as OpenShell's microVM driver.
* **Container wrappers**: StrongDM's [Leash](#leash) (Cedar policies,
  MCP inspection) and Dagger's [container-use](#container-use) (a
  container and git branch per agent, no network controls).
* **Server and cluster platforms** for running many sandboxes:
  [E2B's infrastructure](#e2b), Tencent's
  [CubeSandbox](#cubesandbox), Alibaba's [OpenSandbox](#opensandbox),
  and Kubernetes's [agent-sandbox](#kubernetes-agent-sandbox). These
  are built for services that create sandboxes on demand; I think
  they're overkill for one person's VMs, for the same reason a
  Kubernetes-only OpenShell would be.
* **Building blocks** the above use: gVisor, Kata Containers,
  Firecracker, libkrun, and bubblewrap.

Some patterns I noticed:

* A host-side proxy that intercepts TLS and swaps a placeholder for the
  real secret, only for the right host, is now common: `srt`, Gondolin,
  microsandbox, smolvm, Matchlock, and Docker `sbx` all do it, as do
  nono (its phantom tokens) and OpenShell.
* Nearly all of these are young and call themselves beta, experimental,
  or a research preview, so expect breaking changes. Gondolin says it
  "has been built with the support of coding agents", and the
  awesome-agent-sandbox list flags one tool (isol8) as suspicious
  because its commits look mostly AI-generated with no clear human
  review. Code provenance matters more than usual for a security tool.
* Daytona, often listed as the open source choice, archived its public
  repo in June 2026 and moved development to a private codebase
  ([repo](https://github.com/daytonaio/daytona)), so I don't count it
  as open source anymore.

My judgment (not tested): nothing here replaces nono plus the UTM VM
for us. `srt` is the most plausible alternative for the in-VM layer,
since it works the same way nono does and Anthropic maintains it for
Claude Code; it'd be worth comparing feature by feature, especially
its masked credentials. If nested virtualization works in UTM, a local
microVM tool (Gondolin or microsandbox) could give each compartment its
own kernel, but each one moves files differently (Matchlock never
shares host directories), so each would need checking against our
in-place `~/projects/NAME` model.

### Process sandboxes

#### Anthropic sandbox-runtime (srt)

<https://github.com/anthropics/sandbox-runtime> (Apache-2.0; npm
`@anthropic-ai/sandbox-runtime`)

* A CLI and library that limits files and network for any process,
  without a container. The README calls it a "Beta Research Preview"
  built for Claude Code and says "APIs and configuration formats may
  evolve."
* macOS: generated Seatbelt profiles for `sandbox-exec`. Linux:
  bubblewrap bind mounts, no network namespace (traffic goes through
  host-side HTTP and SOCKS5 proxies over bind-mounted Unix sockets),
  and seccomp to block new Unix sockets. Windows support is alpha (a
  separate user account plus Windows Filtering Platform rules).
* Network: default deny; `allowedDomains` takes names, `*.example.com`
  wildcards, and optional ports, and the deny list wins. Before
  connecting, the proxy resolves the name and refuses loopback,
  link-local, and metadata addresses. I didn't see an "allow all"
  setting, and I saw no method or path rules in the config; a library
  hook (`filterRequest`) can decide per request. I read only the first
  half of the long README.
* Credentials: `mask` mode puts a sentinel value in the sandbox, and
  the proxy substitutes the real value only for listed hosts, which
  needs its (experimental) TLS termination.
* Caveats it lists: on Linux, mandatory deny paths only cover files
  that already exist (per a search summary of the README); without seccomp,
  Unix sockets are unrestricted; Ubuntu 24.04's AppArmor limit on
  unprivileged user namespaces has to be worked around; certificate
  pinning breaks TLS termination.

#### Greywall and Fence

<https://github.com/GreyhavenHQ/greywall> (Apache-2.0, Go);
docs at <https://docs.greywall.io/greywall>

* A fork of Fence (from Tusk AI), "inspired by" `srt`. Linux uses
  bubblewrap, seccomp, Land&#108;ock, and eBPF, drops all network access,
  then restores it through a SOCKS5 proxy (greyproxy) and a DNS bridge.
  macOS uses Seatbelt profiles.
* Ships profiles for many harnesses, including Claude Code, Codex, and
  goose. I didn't find Fence's own repo.

#### landrun

<https://github.com/zouuup/landrun> (Go)

* Puts any Linux process under Land&#108;ock, with no root, config file,
  or daemon: you list the paths and TCP ports it may use on the command
  line. It's a much smaller tool than nono.
* Gaps it documents: UDP isn't restricted, and Land&#108;ock can't
  restrict Multipath TCP (which Go 1.24's `net.Listen` uses by
  default). There's no domain-level filtering, only TCP ports.

#### Codex CLI built-in sandbox

<https://github.com/openai/codex/blob/main/codex-rs/linux-sandbox/README.md>

* OpenAI's Codex CLI sandboxes the commands it runs: Seatbelt on macOS;
  on Linux, bubblewrap (read-only root, writable roots bound on top)
  plus seccomp, with the old Land&#108;ock path kept only as an opt-in
  fallback. It re-binds `.git`, the resolved gitdir, and `.codex`
  read-only inside writable roots, which is the protection our "protect
  agent config and hooks" lesson above asks for.
* It's part of one harness, so I think it's mostly useful as a design
  to copy, not a shared layer for every harness.

### Local microVM sandboxes

#### Gondolin

<https://github.com/earendil-works/gondolin> (Apache-2.0)

* "Experimental Linux microvm setup with a TypeScript Control Plane as
  Agent Sandbox." Uses libkrun on Apple Silicon and on Linux with KVM,
  QEMU otherwise.
* All network traffic passes a userspace network stack on the host,
  which decrypts HTTP over TLS and runs it through policy you write in
  JavaScript (allowlists and request/response hooks). It re-resolves
  DNS itself to stop rebinding, has DNS modes (synthetic, trusted,
  open), and can proxy SSH to allowed hosts. The guest sees only
  placeholder secrets.
* Files: programmable VFS mounts (e.g., a project at `/workspace`).

#### microsandbox

<https://github.com/superradcompany/microsandbox> (Apache-2.0)

* A libkrun microVM runtime and library with no daemon, on Linux (KVM),
  Apple Silicon macOS, and Windows (WHP); SDKs in several languages,
  plus an MCP server so agents can create sandboxes.
* Allowed hosts and ports, and per-host secrets that "never enter the
  VM". The README says it's "still beta software" with "breaking
  changes, missing features, and rough edges."

#### smolvm

<https://github.com/smol-machines/smolvm> (Apache-2.0)

* libkrun VMs from OCI images without a Docker daemon, on Apple Silicon
  macOS, Linux with KVM, and Windows. Host folders mount with `-v`.
* Network is off unless you pass `--net`; then `--allow-host`,
  `--allow-host-pattern`, and `--allow-cidr` limit it, changeable on a
  running machine. `--credential` gives the workload a placeholder.

#### Matchlock

<https://github.com/jingkaihe/matchlock> (MIT)

* Throwaway microVMs on Linux (KVM) and Apple Silicon macOS, with
  host-based allowlists and per-host secret substitution in a host
  MITM proxy. Private address ranges are blocked by default.
* It never shares host directories: you copy files in and out. The
  README says it's "Experimental."

#### Docker Sandboxes (sbx)

<https://docs.docker.com/ai/sandboxes/>; third-party write-up:
<https://andrewlock.net/running-ai-agents-safely-in-a-microvm-using-docker-sandbox/>

* A separate `sbx` binary that runs Claude Code, Codex, and other
  harnesses in a microVM with its own kernel and Docker daemon, mounting
  only the workspace, with a credential proxy on the host. Unlike
  OpenShell, it accepts a Claude subscription, per the search results I
  read (unchecked against Docker's docs).
* It needs a Docker account, and I found no source saying it's open
  source.

### Container wrappers

#### Leash

<https://github.com/strongdm/leash> (Apache-2.0)

* Runs a harness in an unprivileged container with the current
  directory bind-mounted, beside a privileged Leash container that
  watches system calls and enforces Cedar policies on files, network
  connections, and MCP tool calls, with a web UI. Works with Docker,
  Podman, or OrbStack; macOS native mode is experimental.
* The README doesn't describe domain, method, or path rules, and by
  default it forwards common API keys (e.g., `ANTHROPIC_API_KEY`) into
  the agent's container, so the agent sees real secrets.

#### container-use

<https://github.com/dagger/container-use> (Apache-2.0)

* An MCP server that gives each agent a fresh container on its own git
  branch, so you review its work with `git checkout`. It's about
  parallel work and review, not containment: the README mentions no
  network controls, and it calls itself "Experimental."

### Server and cluster platforms

#### E2B

<https://github.com/e2b-dev/infra> (Apache-2.0)

* The backend of E2B's hosted service: Firecracker microVMs restored
  from snapshots, each with its own nftables egress firewall. It
  self-hosts on one Linux host with KVM via Docker Compose, or on
  GCP, AWS, or Azure via Terraform, and needs PostgreSQL, Redis,
  ClickHouse, and object storage.

#### CubeSandbox

<https://github.com/TencentCloud/CubeSandbox> (Apache-2.0, with some
third-party parts under other licenses)

* Tencent's KVM microVM service (RustVMM), meant as a drop-in for the
  E2B SDK. Its own tracking issue
  ([#1819](https://github.com/TencentCloud/CubeSandbox/issues/1819))
  says that compatibility is still being patched as E2B changes.

#### OpenSandbox

<https://github.com/alibaba/OpenSandbox> (Apache-2.0)

* Alibaba's sandbox platform with a common API and SDKs, running on
  Docker or Kubernetes, with runc, gVisor, Kata, or Firecracker
  underneath. Its description lists coding agents and GUI desktops
  (VNC) among its uses. I didn't check its network or credential controls.

#### Kubernetes agent-sandbox

<https://github.com/kubernetes-sigs/agent-sandbox>;
docs at <https://agent-sandbox.sigs.k8s.io/>

* A Kubernetes SIG Apps API (custom resources) for long-lived,
  single-instance sandbox pods. It doesn't isolate anything itself:
  you pick gVisor or Kata through the pod's `runtimeClassName`.

### Building blocks

These aren't agent sandboxes, but most of the above are built from
them: [gVisor](https://github.com/google/gvisor) (a user-space kernel),
[Kata Containers](https://github.com/kata-containers/kata-containers)
(a VM per container),
[Firecracker](https://github.com/firecracker-microvm/firecracker) and
[libkrun](https://github.com/containers/libkrun) (small VMMs), and
[bubblewrap](https://github.com/containers/bubblewrap) (unprivileged
namespaces).
