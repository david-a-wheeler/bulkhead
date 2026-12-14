# Other AI agent sandboxes

I searched on 2026-11-29 for sandboxes for AI agents other than nono
and OpenShell, concentrating on open source
software. There are a lot: two community lists, one
[gist](https://gist.github.com/wincent/2752d8d97727577050c043e4ff9e386e)
(2026-05, with later comments) and
[awesome-agent-sandbox](https://github.com/fishman/awesome-agent-sandbox),
together name about 100. Most are small wrappers around Docker,
bubblewrap, Seatbelt, or a VM. Below I summarize the ones I think
matter most to us, from each project's own README unless I say
otherwise. I didn't install or test any of them.

## Summary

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

## Process sandboxes

### Anthropic sandbox-runtime (srt)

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

### Greywall and Fence

<https://github.com/GreyhavenHQ/greywall> (Apache-2.0, Go);
docs at <https://docs.greywall.io/greywall>

* A fork of Fence (from Tusk AI), "inspired by" `srt`. Linux uses
  bubblewrap, seccomp, Land&#108;ock, and eBPF, drops all network access,
  then restores it through a SOCKS5 proxy (greyproxy) and a DNS bridge.
  macOS uses Seatbelt profiles.
* Ships profiles for many harnesses, including Claude Code, Codex, and
  goose. I didn't find Fence's own repo.

### landrun

<https://github.com/zouuup/landrun> (Go)

* Puts any Linux process under Land&#108;ock, with no root, config file,
  or daemon: you list the paths and TCP ports it may use on the command
  line. It's a much smaller tool than nono.
* Gaps it documents: UDP isn't restricted, and Land&#108;ock can't
  restrict Multipath TCP (which Go 1.24's `net.Listen` uses by
  default). There's no domain-level filtering, only TCP ports.

### Codex CLI built-in sandbox

<https://github.com/openai/codex/blob/main/codex-rs/linux-sandbox/README.md>

* OpenAI's Codex CLI sandboxes the commands it runs: Seatbelt on macOS;
  on Linux, bubblewrap (read-only root, writable roots bound on top)
  plus seccomp, with the old Land&#108;ock path kept only as an opt-in
  fallback. It re-binds `.git`, the resolved gitdir, and `.codex`
  read-only inside writable roots, which is the protection our "protect
  agent config and hooks" lesson above asks for.
* It's part of one harness, so I think it's mostly useful as a design
  to copy, not a shared layer for every harness.

## Local microVM sandboxes

### Gondolin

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

### microsandbox

<https://github.com/superradcompany/microsandbox> (Apache-2.0)

* A libkrun microVM runtime and library with no daemon, on Linux (KVM),
  Apple Silicon macOS, and Windows (WHP); SDKs in several languages,
  plus an MCP server so agents can create sandboxes.
* Allowed hosts and ports, and per-host secrets that "never enter the
  VM". The README says it's "still beta software" with "breaking
  changes, missing features, and rough edges."

### smolvm

<https://github.com/smol-machines/smolvm> (Apache-2.0)

* libkrun VMs from OCI images without a Docker daemon, on Apple Silicon
  macOS, Linux with KVM, and Windows. Host folders mount with `-v`.
* Network is off unless you pass `--net`; then `--allow-host`,
  `--allow-host-pattern`, and `--allow-cidr` limit it, changeable on a
  running machine. `--credential` gives the workload a placeholder.

### Matchlock

<https://github.com/jingkaihe/matchlock> (MIT)

* Throwaway microVMs on Linux (KVM) and Apple Silicon macOS, with
  host-based allowlists and per-host secret substitution in a host
  MITM proxy. Private address ranges are blocked by default.
* It never shares host directories: you copy files in and out. The
  README says it's "Experimental."

### Docker Sandboxes (sbx)

<https://docs.docker.com/ai/sandboxes/>; third-party write-up:
<https://andrewlock.net/running-ai-agents-safely-in-a-microvm-using-docker-sandbox/>

* A separate `sbx` binary that runs Claude Code, Codex, and other
  harnesses in a microVM with its own kernel and Docker daemon, mounting
  only the workspace, with a credential proxy on the host. Unlike
  OpenShell, it accepts a Claude subscription, per the search results I
  read (unchecked against Docker's docs).
* It needs a Docker account, and I found no source saying it's open
  source.

## Container wrappers

### Leash

<https://github.com/strongdm/leash> (Apache-2.0)

* Runs a harness in an unprivileged container with the current
  directory bind-mounted, beside a privileged Leash container that
  watches system calls and enforces Cedar policies on files, network
  connections, and MCP tool calls, with a web UI. Works with Docker,
  Podman, or OrbStack; macOS native mode is experimental.
* The README doesn't describe domain, method, or path rules, and by
  default it forwards common API keys (e.g., `ANTHROPIC_API_KEY`) into
  the agent's container, so the agent sees real secrets.

### container-use

<https://github.com/dagger/container-use> (Apache-2.0)

* An MCP server that gives each agent a fresh container on its own git
  branch, so you review its work with `git checkout`. It's about
  parallel work and review, not containment: the README mentions no
  network controls, and it calls itself "Experimental."

## Server and cluster platforms

### E2B

<https://github.com/e2b-dev/infra> (Apache-2.0)

* The backend of E2B's hosted service: Firecracker microVMs restored
  from snapshots, each with its own nftables egress firewall. It
  self-hosts on one Linux host with KVM via Docker Compose, or on
  GCP, AWS, or Azure via Terraform, and needs PostgreSQL, Redis,
  ClickHouse, and object storage.

### CubeSandbox

<https://github.com/TencentCloud/CubeSandbox> (Apache-2.0, with some
third-party parts under other licenses)

* Tencent's KVM microVM service (RustVMM), meant as a drop-in for the
  E2B SDK. Its own tracking issue
  ([#1819](https://github.com/TencentCloud/CubeSandbox/issues/1819))
  says that compatibility is still being patched as E2B changes.

### OpenSandbox

<https://github.com/alibaba/OpenSandbox> (Apache-2.0)

* Alibaba's sandbox platform with a common API and SDKs, running on
  Docker or Kubernetes, with runc, gVisor, Kata, or Firecracker
  underneath. Its description lists coding agents and GUI desktops
  (VNC) among its uses. I didn't check its network or credential controls.

### Kubernetes agent-sandbox

<https://github.com/kubernetes-sigs/agent-sandbox>;
docs at <https://agent-sandbox.sigs.k8s.io/>

* A Kubernetes SIG Apps API (custom resources) for long-lived,
  single-instance sandbox pods. It doesn't isolate anything itself:
  you pick gVisor or Kata through the pod's `runtimeClassName`.

## Building blocks

These aren't agent sandboxes, but most of the above are built from
them: [gVisor](https://github.com/google/gvisor) (a user-space kernel),
[Kata Containers](https://github.com/kata-containers/kata-containers)
(a VM per container),
[Firecracker](https://github.com/firecracker-microvm/firecracker) and
[libkrun](https://github.com/containers/libkrun) (small VMMs), and
[bubblewrap](https://github.com/containers/bubblewrap) (unprivileged
namespaces).
