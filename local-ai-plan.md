# Local AI plan

This is the design for running local AI models on my Mac for work on
sensitive data: its goals, and the design we've settled on. What was
implemented when, what we measured, and the work that remained as of
October 2026 are in `archive/local-ai-history.md`. See
`architecture.md` for the overall bulkhead design this builds on.

## Background and goals

I normally use Claude, but sometimes I work on sensitive information
that must never leave my machine, so it can never be sent to Claude. I
want a local environment for that work. I'll keep using Claude when I
can, so nothing here may interfere with running Claude in my other VMs.

The host is macOS on an M5 Max laptop with 128 GB of RAM, running Linux
guest VMs under UTM. A model run inside a VM would be slower, so models
run natively on macOS, under a completely separate account.

I don't fully trust the models or the inference engine: a model might
be malicious and try to send my sensitive data out. So:

* The engine runs as an account that can't see my files or VMs.
* I reach it only over a simulated local network that machines outside
  the Mac can't reach. (I might make exceptions later for other
  machines I control.)
* Everything the engine processes (prompts, outputs, the KV cache) is
  ephemeral: it stays in RAM, disappears when the Mac turns off, and is
  never written to the SSD. That's for confidentiality, and also so I
  don't wear out the SSD.
* The sensitive data itself lives in a new Linux VM with full disk
  encryption, so it stays secret while that VM isn't running. Harness
  logs and session state stay there too, protected by that encryption;
  "ephemeral" applies only to the inference host.
* I can switch among several models (one loaded at a time) through one
  standard interface.

## Design

### Secure VM

* A new Ubuntu VM with full disk encryption (LUKS) holds the sensitive
  data and runs the harnesses. I'll try both goose and pi.
* It needs Internet access. nono inside the VM limits each harness's
  file and network access. A misbehaving model can direct the harness
  to send data anywhere it can reach, so this VM's nono network policy
  is an allowlist of specific hosts, not the general 80/443 access of my
  other VMs. That allowlist is security policy. nono 0.78's
  `--allow-domain` (a filtering proxy with a domain allowlist) looks
  like the mechanism.
* It refuses inbound connections from the other VMs on the UTM network.
* Sensitive data moves in and out on encrypted USB sticks, passed
  through by UTM directly to the VM. A LUKS stick can't be read by
  macOS, so it won't auto-mount on the host.
* goose and pi have no equivalent of Claude Code's PreToolUse hooks, but
  `vm-setup.sh`'s global commit-msg hook checks their commit messages,
  and `check-prose-style --text` can check any other text they produce.
* A nono grant binds to a file's inode when the sandbox starts, so a
  file replaced afterward stays denied until the sandbox restarts
  (`nono why` reports `stale_file_grant`). For example,
  `git config --global` replaces `~/.gitconfig`, so restart a harness's
  sandbox after running it or `vm-setup.sh`.

### Inference engine

* llama.cpp's upstream prebuilt macOS binary (`llama-server`). No
  Python, Homebrew, or compiler on the host. Use upstream builds:
  they use the M5's Metal 4 tensor API (GPU neural accelerators), which
  makes prompt processing 2.6x faster here; LM Studio's bundled
  llama.cpp reportedly doesn't enable it
  (https://github.com/lmstudio-ai/lmstudio-bug-tracker/issues/2040).
* llama-swap (https://github.com/mostlygeek/llama-swap) in front of a
  single llama-server. Its config file maps each model name to that
  model's `llama-server` command line (with per-model settings), so
  harnesses see a stable list of model names on one port. It loads
  the requested model on demand, one at a time, and can unload it after
  a timeout. I set that to 24 hours (decided 2026-10-22): unloading
  discards the KV cache, so the next turn reprocesses the whole
  conversation, at roughly 400-600 tokens/s on the 27B model, i.e.,
  minutes for a long agent session. The Mac rarely sleeps, so with a
  day an overnight break doesn't cost that; the cost is that the
  weights and KV cache (about 43 GB, wired) stay allocated while idle.
  llama-swap listens on 127.0.0.1 on the tunneled port; each
  backend listens on its role's fixed localhost port (8999 for a
  generalist, 8998 for a specialist; see "Image generation"), set by
  our macros instead of llama-swap's default dynamic `${PORT}`. Turn on its API key.
  See "Alternatives considered" for why not llama-server's own router
  mode.
* Releases (decided 2026-10-19): rather than pinning llama.cpp and
  llama-swap forever, which would miss improvements and security
  fixes, `host-setup.sh` installs the newest release of each that's at
  least `INFER_COOLING_DAYS` (4) old, so others have had time to notice
  a bad or malicious release (7 days until 2026-12-08; I shortened it
  to 4, as many projects use, to get new models' support sooner). For
  llama.cpp, that's the newest stable
  `vX.Y.Z` release, then the build (`bNNNNN`) its `nightly-tag.txt`
  names; llama.cpp also publishes a build for nearly every commit, as
  prereleases. Each download is checked against the SHA-256 GitHub
  publishes for it. GitHub release files can be replaced later (these
  repositories don't use immutable releases), and that SHA-256 is of
  the current file, so a file is accepted only if it was last changed
  within an hour of its release's publication, or not for the whole
  cooling period. For llama-swap and goose, we choose the newest
  release whose files pass that check, so a replaced file makes us
  install an older release for a while instead of failing. (goose
  v1.62.0's files were replaced 3 days after release, by a rerun of its
  release workflow, and that stopped `vm-setup.sh` until we made this
  change.) `vm-setup.sh` also keeps an installed goose that's newer
  than the one it'd choose, unless pinned. A floor (`LLAMA_CPP_MIN`,
  `LLAMA_SWAP_MIN`: the releases we last tested) keeps it from going back to an older
  release, and stops mattering once a newer one is old enough. A pin
  (`*_PIN`) holds back from a release that breaks something, and
  `host-setup.sh` warns while one is set. Going back from the tested
  b11721 to v0.6.0 (b11429) would have been a small loss: all our
  flags and Qwen3.8-27B's architecture (`qwen35`) are in both, but
  v0.7.0 (b11669) has Metal fixes and a stack-overflow fix, so the
  floor is v0.7.0.
* Locations (decided 2026-10-19), conventional rather than under a
  "bulkhead" name, since others might use these tools too: each
  release in its own root-owned directory, `/opt/llama.cpp/BUILD` and
  `/opt/llama-swap/VERSION`, which the daemon's files name (so a new
  release changes them and restarts the engine), with a `current`
  symlink recording what's installed; the commands linked through it
  into `/usr/local/bin`; the service's
  own config in `/usr/local/etc/infer` (`llama-swap.yaml`, `infer.sb`);
  the daemon `local.infer`; and the sudoers rule
  `/etc/sudoers.d/infer`. `host-setup.sh` refuses to install unless
  every directory the daemon depends on is root-owned and writable
  only by root, since otherwise a process running as me could swap in
  its own engine and see the secure VM's prompts.
* Settings:
  * Q8_0 models by default (nearly lossless; see `archive/local-ai-history.md`, "Test results");
  * `-fa on` and the default physical batch size (`-ub` 512);
  * `--api-key`, sent by the harnesses, and restricted CORS if
    llama-server allows it. Without them, any web page open in a browser
    on the Mac could send requests to the engine on 127.0.0.1 and read
    the replies, since the browser itself is local;
  * `--parallel 1`, instead of the default 4 slots sharing one KV cache;
  * `/slots` turned off (check the exact flag);
  * the prompt cache off for now (`--cache-ram 0`; the default is 8192
    MiB). It keeps copies of earlier prompts' KV state in ordinary,
    swappable memory (see "Keeping data off the SSD"). With one agent
    it barely helps: the slot's own KV cache already gets reused when
    each turn extends the previous one. It helps a lot with several
    agents taking turns on fewer slots, since each switch otherwise
    reprocesses the whole context. If we run several agents at once,
    turn it on, or use more slots (`--parallel N --kv-unified`, so they
    share one context pool; without `--kv-unified` each slot gets only
    `--ctx-size`/N). Choose `--parallel`, `--kv-unified`, and
    `--cache-ram` together, as one per-model setting in `config.sh`.
    Either way, a mode switch restarts the engine to discard all of it;
  * no features that persist state to disk (e.g., `--slot-save-path`),
    and logging at the default level, kept in llama-swap's memory and
    collected in the VM (see "Keeping data off the SSD");
  * never `--tools` or `--mcp-servers-*`: llama-server's built-in agent
    tools can read and write files and run shell commands, and its docs
    say "do not enable in untrusted environments" (both are off by
    default);
  * an explicit `--ctx-size` (the context window), chosen per model:
    being able to process a lot of data when needed matters more than
    speed, since compaction degrades results. For Qwen3.8-27B, use its
    native maximum, 262,144 tokens. It's a hybrid model: only 16 of its
    64 layers are full attention (the other 48 use linear attention,
    with a small fixed-size state), so its KV cache is 64 KiB per token
    at f16 (2 x 16 layers x 4 KV heads x 256 x 2 bytes), i.e., 16 GiB
    at 262,144 tokens, about 43 GB with the weights. llama-server
    reserves the whole KV cache when it loads the model, whether or not
    it's used. Speed only drops when a conversation actually gets long
    (in Phase C, generation went from 18.4 tokens/s at an empty context
    to 13.5 at 32k). Set it explicitly anyway: this build otherwise
    sizes itself to nearly all memory Metal can use, which squeezes the
    VMs and macOS toward swap;
  * define each model once, in the host's `models.local.yaml` (which
    starts as a copy of `initial-models.yaml`; see "Managing models on
    the host"), in
    llama-swap's own format: its name, file, context window (both
    `--ctx-size` and `capabilities.context`), maximum reply length
    (`metadata.max_tokens`), and sampling defaults. `host-setup.sh`
    puts our settings in front (the API key, and macros holding the
    flags every model needs) and checks the file's rules
    (`manage_models.py`'s `check`). Each time `nopi` starts,
    it builds pi's `models.json` (`contextWindow`, `maxTokens`, `input`)
    and picks the default (`metadata.default`) from the engine's
    `/v1/models` through the tunnel (see "Clients learn the models from
    the engine"), so they can't disagree, and the VMs need no copy of
    my local file. (Until 2026-10-20 this was `config.sh`'s
    `INFER_MODELS`.)
  * sampling defaults (2026-10-20): llama-server uses a GGUF's
    `general.sampling.*` metadata as its defaults. Qwen3.8-27B's files
    set temperature 1.0, top_p 0.95, and top_k 20 (the card's thinking
    mode), but not min_p, so llama-server would use 0.05, not the
    card's 0. So `initial-models.yaml` sets each model card's values
    through llama-swap's `setParams`/`setParamsByID` with `?` keys,
    which apply only when a request doesn't set them, so clients can
    still choose. `qwen3.8-27b:instruct` is a variant (a llama-swap
    alias) with the card's non-thinking settings, sharing the loaded
    model. Tested on Linux with llama-swap v265 and a stand-in for
    llama-server that echoes requests: defaults apply, a client's own
    values win, and the variant gets its settings plus
    `enable_thinking: false`.
  * reasoning effort (2026-12-08): each harness has its own effort
    control, and their levels don't match the models' (pi's "medium" is
    an error for Qwen4's template, which takes xhigh, high, low, and
    off), and goose sends effort only to OpenAI's models. So pi's
    `models.json` now says `reasoning: false` (pi then sends no effort,
    but still shows the thinking; tested with a stand-in server), and
    you pick an effort by picking a variant, e.g., `qwen3.8-27b:low` or
    `qwen3.8-27b:off` (which replaces `:instruct`), whose
    `setParamsByID` sets `reasoning_effort`. The model alone gets its
    template's default effort. Switching variants doesn't reload the
    model, and every harness lists them, with no per-harness code. The
    shared sampling defaults moved to `setParams`, which llama-swap
    applies to every variant (checked in its source). llama-server
    validates `reasoning_effort` against the template's levels, and
    treats "none" as thinking off. pi also now sends `max_tokens`:
    llama-server ignores pi's default `max_completion_tokens`, so
    `metadata.max_tokens` never applied to pi.
* To try in real use: speculative decoding with Qwen3.8-27B's MTP heads
  (`--spec-type draft-mtp`; Unsloth publishes them as
  `MTP/mtp-Qwen3.8-27B-Q4_0.gguf`, 1.4 GB), and the n-gram methods,
  which help when output repeats existing text (e.g., code edits).
* Never configure a llama-swap model whose `proxy` points off the Mac.
  llama-swap can forward requests to remote services (its example
  config forwards to OpenRouter and a Tailscale address), and one such
  line would send prompts out. The sandbox's outbound block is a second
  layer, not the plan.
* Power and cooling: for sustained use, charge the Mac over MagSafe
  with its own adapter, not from the monitor's USB-C. The monitor gave
  65 W, and under a long load the battery drained even while plugged
  in. The 14-inch M5 Max's 96 W adapter gives 94 W, and Apple doesn't
  say the 14-inch draws more, so a bigger adapter wouldn't help. Plug
  in MagSafe alongside the monitor; the Mac takes the stronger source.
  (`system_profiler SPPowerDataType` shows the negotiated wattage.)
  Keep the Mac on a stand, not a soft surface, so air reaches its
  underside: the 14-inch case's cooling limits sustained speed too.
  Measurements may miss the worst cases, so the watcher (see "Kill on
  sleep") also switches to Low Power Mode when the battery runs low. I
  expect Low Power Mode to cost prefill more than generation, since
  generation is mostly limited by memory bandwidth; measure it with
  llama-server's tokens/s after a long run.
* Energy Mode is set per power source, and this Mac already has
  `powermode 2` (High) on AC and `0` (Automatic) on battery
  (`pmset -g custom`), so unplugging leaves High Power Mode without
  any help. The watcher handles only a low battery, on either source:
  * Below 30%: remember both sources' `powermode`, then set Low on both
    (`pmset -a powermode 1`).
  * At 40% or more and plugged in: if the watcher set Low and both are
    still Low, restore the remembered values; if I changed either by
    hand meanwhile, forget them and change nothing. It only undoes its
    own changes.
  * The 10-point gap keeps it from flapping. 40% is low enough to let
    a task finish at full speed once charging catches up.
  * `pmset` needs root, so this uses sudoers rules for exact commands of
    Apple's tool, no root code of ours: `pmset -a powermode 1` and the
    six restores (`-b` or `-c`, each with 0, 1, or 2). I believe 1 is
    Low and 0 Automatic; check before relying on it.
  * The watcher reads the battery level, charging state, and adapter
    through IOKit's power-source notifications, which don't need root.
  * Not built: if Low Power Mode isn't enough, pause `llama-server` at a
    critical level (e.g., 10% and still draining) with SIGSTOP and
    resume with SIGCONT (e.g., at 20%). It keeps the model, KV cache,
    and request in memory. It's about 20 lines plus sudoers rules
    running `pkill -STOP -x llama-server` and `-CONT` as `_infer` (not
    root), but needs testing: the sleep handler must send SIGCONT
    before unloading, a `llama-server` started during a pause isn't
    stopped, and pi, llama-swap, and the tunnel must survive a long
    pause without timing out.

### Image generation

* Image models run under stable-diffusion.cpp's server, as llama-swap
  entries like any other model (e.g., `flux2-dev`, `flux2-klein`, each
  with its own command line). stable-diffusion.cpp is MIT-licensed C++
  from the same ggml family as llama.cpp, publishes a prebuilt macOS
  arm64 build (36 MB), and supports FLUX.2-dev and FLUX.2-klein, so it
  needs no Python and runs as `_infer` under the same sandbox. Its
  macOS zip (checked 2026-10-21) is flat and includes `sd-server`,
  `sd-cli`, and `libstable-diffusion.dylib`.
* Written 2026-10-21, working on the Mac 2026-10-22: `host-setup.sh` installs
  it under `/opt/stable-diffusion.cpp` like the other engines (the
  newest `master-N-HASH` release older than the cooling period, or
  `SD_CPP_PIN`), and `initial-models.yaml` serves FLUX.2-klein 4B through
  the `${sd-server}` macro (`--listen-ip 127.0.0.1` and the backend
  port). sd-server has no `/health`, so the entry checks `/v1/models`
  (sd-server loads its model before it listens, so that answers only
  once it's ready), and its `capabilities.out: [image]` keeps it out of
  pi's list. `host-setup.sh` runs each program's `--version` as
  `_infer`, so a binary that can't start stops it. `infer-check.sh`
  asks each model for a little output, and on a failure shows the
  model's log and the sandbox denials. On 2026-10-22 it passed on the
  Mac for all four models: sd-server ran in the sandbox, accepted
  klein's diffusers VAE, and made a good image of the prompt (a red
  apple on a table, at 512x512). The only sandbox denials were
  sd-server and llama-server reading `/private/etc/passwd`, which the
  profile denies on purpose; both worked anyway. `qwen3.8-27b` and its
  `:instruct` variant ran in one llama-server, as intended.
* sd-server has no API key and allows any CORS origin, so while it's
  loaded, any process or web page on the Mac can use it directly on the
  backend port, bypassing llama-swap's key (checked in
  master-964-1d0a58a's source, 2026-10-21). That also exposes other
  callers' images: `/sdapi/v1/progress` returns a live preview of any
  running `/sdapi/v1/txt2img` or `img2img` request, and
  `/sdcpp/v1/jobs/ID` returns an `/sdcpp/v1/img_gen` job's results for
  10 minutes, with IDs that are a timestamp and a counter. No prompt
  text is exposed. `/v1/images/generations` and `/v1/images/edits` run
  synchronously and keep no preview or job. llama-server has the same
  lack of a key on the backend port, but `--cors-origins` keeps web
  pages out and `/slots` is off.
* Accepted for now (decided 2026-10-21): seeing my images takes a
  hostile process or web page on the Mac while I'm generating them, or
  within 10 minutes of an `/sdcpp` job, and an `infer-access.sh` mode
  change restarts the engine, clearing them. For an image I want
  private, I use the OpenAI routes, which leave nothing behind. I know
  of no way, short of patching, to let only llama-swap connect to the
  backend port: the sandbox can't tell who's connecting; llama-swap
  v265 reaches backends only over TCP, so a Unix socket would need
  changes to both programs, which I don't want unless they'd go
  upstream; and pf can't filter loopback here (see "Host sandbox").
  Still to check: what browsers already block (I believe recent Chrome
  asks before a public site reaches localhost; Safari's behavior and
  DNS rebinding are open, and sd-server doesn't check `Host`). If they
  don't block it, consider asking upstream for an sd-server API key
  (read from the environment or a file, since `ps` shows command lines
  to every local process) or an origin check.
* llama-swap routes the OpenAI-style image endpoints
  (`/v1/images/generations`, `/v1/images/edits`) and stable-diffusion.cpp's
  own (`/sdapi/v1/txt2img`, `/sdapi/v1/img2img`) by model name, the same
  way as text.
* I can keep many image models and switch among them, one loaded at a
  time, just as with LLMs.
* First image model: FLUX.2-klein 4B, for personal, non-commercial
  play (I'd use LF's Gemini license for LF work). It's the only
  candidate with an open source license (Apache-2.0), about 9 GB at
  Q8_0, fast (designed for 4 steps), and well known (out since January
  2026). Its files, in the `flux2-klein-4b` subdirectory: the image
  model (`flux-2-klein-4b-Q8_0.gguf`, leejet), the Qwen3-4B text encoder
  (`Qwen3-4B-Q8_0.gguf`, unsloth), and the VAE from its own repository
  (`vae/diffusion_pytorch_model.safetensors`, Black Forest Labs, in the
  diffusers layout). stable-diffusion.cpp's docs point to FLUX.2-dev's
  `ae.safetensors` instead, which needs a Hugging Face login and is
  under FLUX.2-dev's non-commercial license. I believe
  stable-diffusion.cpp's diffusers VAE converter
  (`convert_diffusers_vae_to_original_sd1`) handles klein's file, but
  that's less certain than it looks: klein's `vae/config.json` says
  `AutoencoderKLFlux2`, a FLUX.2-specific variant of the diffusers VAE,
  while that converter is the generic Stable Diffusion one, so it may
  not map FLUX.2-specific parts. It did load, and gave a good image
  (2026-10-22), so klein's own VAE is enough.
* Other candidates, checked 2026-10-18 (all open-weight; sizes at
  Q8_0 including the text encoder and VAE): FLUX.3 Image Klein (about
  11 GB; FLUX Kommunity license; vendor claims lead open-weight models,
  but early reception is mostly skeptical, e.g., anatomy problems),
  Qwen-Image 2.1 (about 18 GB; Qwen research license; 20th on Artificial
  Analysis's text-to-image leaderboard), and FLUX.2-dev (about 60 GB, or
  35 GB at 4-bit; non-commercial; the strongest earlier, but large and
  slow). No source compared them all; revisit FLUX.3 Image Klein once
  independent reviews arrive.
* Turning typed text into an image needs only the image model: it has
  its own text encoder, which stable-diffusion.cpp loads as part of it.
  (FLUX.2-dev's encoder is large; I believe it's a roughly
  24B-parameter language model, so the whole model needs more than the
  19-27 GB of its quantized image part, but still fits on its own.)
* By default llama-swap swaps: requesting an image model would unload
  the LLM, and the next text request would reload it, losing its
  cache, so a long conversation would be processed again (minutes for
  a long one). Decided 2026-10-22: each model has one of two roles,
  derived from its `cmd`, so the model files need nothing that isn't
  llama-swap's own. A **generalist** (a `${llama-server}` model) can
  chat; usually one stays loaded, for up to a day without requests. A
  **specialist** (an `${sd-server}` model, e.g., flux) loads beside it
  only when needed, and sets its own short `ttl` (at most an hour;
  flux's is 10 minutes), since it also uses memory and is reachable
  without the key while loaded. At most one of each runs at a time.
  `manage_models.py`'s `render_config` writes one llama-swap group per role, each
  with `swap: true` (it runs one of its models at a time) and
  `exclusive: false` (it leaves the other group alone). I confirmed
  that in llama-swap v265's source and with stand-in backends: flux ran
  beside `qwen3.8-27b`, `qwen3-0.6b` swapped out only `qwen3.8-27b`,
  and flux's `ttl` unloaded flux alone. On the Mac (2026-10-22),
  `infer-check.sh` passed for all four models and ended with flux and
  `qwen3.8-27b` both loaded, so the two-port sandbox rule works too.
  The only sandbox denials were the `/private/etc/passwd` reads we deny
  on purpose.
  Memory allows the pair (Q8_0
  at 27 GB, plus its KV cache, plus an image model, within the roughly
  107 GB Metal can use). To make room for a larger specialist, request
  a small generalist or unload the generalist
  (`POST /api/models/unload/MODEL`); either loses its KV cache.
* Each role's backend uses its own fixed localhost port, since at most
  one of each runs at a time, so the sandbox needs two outbound
  allowances.
* Image clients: goose and pi are text agents, so call the image
  endpoint through the tunnel with a client in the secure VM, from
  `curl` up to a web UI. An A1111-style client (`/sdapi`) can't use
  llama-swap's own routes, which pick the model from a JSON `model`
  field and don't include paths like `/sdapi/v1/sd-models`; instead
  point it at `/upstream/flux2-klein-4b`, which passes every path
  through, with the API key as an HTTP Basic password (llama-swap
  accepts that). Not yet tried with a real client.

### The `_infer` account

* A hidden role account, created by `host-setup.sh` with `dscl`: its own
  `_infer` group, the lowest free ID from 400 to 499 for both (everything
  else refers to it by name), `/usr/bin/false` as its shell,
  `/var/empty` as its home, a disabled password, `IsHidden`, and no
  Secure Token. It isn't in `staff`, so `staff`-readable files aren't
  readable by it.
* Every account, `_infer` included, is in the File Sharing groups
  (`com.apple.sharepoint.group.N`, which nest `everyone`) and
  `_lpoperator` (which nests `localaccounts`). `host-setup.sh` warns
  only about groups `nobody` isn't in.
* It never logs in. A GUI session would bring Spotlight indexing, saved
  application state, crash reports, a keychain, and more RAM use.

### Engine control

* llama-swap (and the `llama-server` it starts) runs as a launchd
  daemon (`/Library/LaunchDaemons`, `UserName=_infer`) under the host
  sandbox below.
* No code of ours runs as root (decided 2026-10-19; I don't want a lot
  of root-privileged code). launchd, which is Apple's, starts the daemon
  as `_infer` from a root-owned plist; installation needs `sudo` once.
  Existing tools cover each job:
  * switching models: request a model by name (llama-swap);
  * unloading a model (freeing it, its KV cache, and its prompt cache by
    stopping llama-server): llama-swap's `POST /api/models/unload`, with
    the API key, no root needed;
  * restarting llama-swap, for `infer-access`: `launchctl kickstart -k
    system/<label>`, allowed without a password by one sudoers rule for
    exactly that command (one fixed Apple command, not code of ours).
    A restart also clears llama-swap's in-memory log; unloading doesn't;
  * stopping leftover backends: I first assumed launchd's stopping the
    job also stops the backend, but it doesn't always. launchd kills
    what's left in the job's process group, and llama-swap starts each
    backend in its own group (`Setpgid` in its
    `internal/process/runtime_unix.go`), so it can signal the backend's
    whole tree. llama-swap stops its backend when it gets SIGTERM, but
    its shutdown can take up to 35 seconds, and if launchd kills it
    first, the backend keeps running, orphaned. On 2026-12-08 one had
    held a 27B model's memory and port 8999 for two days, so every
    request failed with "upstream command exited prematurely" (the new
    backend couldn't bind its port). So the daemon now runs
    `infer-start.sh` (root-owned, as `_infer`, before `sandbox-exec`),
    which stops any orphaned `_infer` backend before llama-swap starts;
    `ExitTimeOut` (60 seconds) gives llama-swap time to stop its backend
    itself; and `KeepAlive` restarts the engine whenever it exits, which
    also runs that cleanup. `infer-start.sh` runs unsandboxed, but only
    finds and signals `_infer`'s own processes, and takes no input but
    its arguments from the root-owned plist. The lesson: a supervisor's
    "stop" covers only the processes it knows how to find, so check
    what a child does with process groups before relying on it;
  * status: `curl` to `/health` and llama-swap's `/running`, no root
    needed.
  * updating the engine: `host-setup.sh` applies an update (and
    restarts the engine) only when no model is loaded, so it never
    interrupts work; `./host-setup.sh --restart-engine` restarts it
    now, applying any update, e.g., to get a model a new llama.cpp
    supports. llama-swap stops its backend as it exits.

### Reaching the engine and switching access

The engine listens only on the Mac's 127.0.0.1, and VMs reach it only
through SSH reverse tunnels my host account opens
(`ssh -N -R <port>:127.0.0.1:<port> <vm-name>`, using the
`~/.ssh/config` that `host-setup.sh` builds). So "who can reach it" is
just "which VMs have a tunnel"; switching never changes the engine's
listen address or a firewall rule. Machines outside the Mac can never
reach it, and a tunnel's port binds only to its VM's own loopback.

* One host command, `infer-access.sh` in this repo (like
  `host-secrets.sh`), run as me:

  ```
  ./infer-access.sh secure    # only the secure VM
  ./infer-access.sh shared    # every other running VM, but NOT the secure VM
  ./infer-access.sh off       # no VM
  ./infer-access.sh status    # recorded mode and tunnels
  ./infer-access.sh missing   # VMs the mode says need a tunnel, but lack one
  ```

* Each mode change closes every tunnel, resets the engine
  (`launchctl kickstart -k`, discarding the KV cache, prompt cache,
  slots, in-flight requests, and llama-swap's in-memory log, which
  holds metadata such as which model ran, when, and token counts), opens tunnels for the new mode, and records
  the mode in a state file so `status`, reboots, and wake agree. The
  reset always happens, between closing and opening, so nothing from
  the secure VM is left in the engine when other VMs gain access.
* Modes are exclusive. Sharing one engine between the secure VM and
  other VMs at the same time would put the secure VM's prompts in the
  process they query (the `/slots` and prefix-cache timing concerns). A
  mode including both would be a deliberate fourth mode, added only if
  needed.
* "shared" gets its VM list from `host-backend.sh`'s `enumerate_guests()`,
  minus the secure VM, when it runs: a VM started later gets no tunnel
  until I rerun `infer-access.sh shared` (decided 2026-10-19, rather
  than a watcher running all the time). Since 2026-11-23, rerunning it
  when the mode is already shared only opens the missing tunnels,
  without a reset: the shared VMs already share the engine, so adding
  one crosses no line, and a reset would kill any job in progress, a
  reason to put off rerunning it. That bit me: a VM ran for 9 hours
  with no tunnel, and pi's errors didn't say why. So now
  `infer-doctor.sh` warns about each VM that should have a tunnel but
  doesn't, and `infer-models` says when nothing listens on the port
  (no tunnel to this VM). Each tunnel is a per-user
  launchd agent (`local.infer-tunnel.VM`) running `ssh -N -R`, with
  `KeepAlive`, `ExitOnForwardFailure`, and `ServerAlive*`, so it
  reconnects after a VM reboot or the Mac's sleep, and comes back after
  the Mac reboots.
* Before resetting the engine, it waits until no ssh forwards the
  engine's port, including one started by hand, and refuses to go on if
  one does; if the reset fails while the engine is running, it opens no
  tunnels.
* `config.sh` settings: `INFER_SECURE_VM` (empty until the secure VM
  exists; "secure" refuses to run until it's set) and `INFER_PORT`,
  replacing the `ENABLE_INFERENCE_SSH_TUNNEL` placeholder.
* In a VM with a tunnel, any process that can reach that loopback port
  can use the model, including a sandboxed agent if its nono policy
  allows that port.

### Host sandbox (built-in macOS only)

The engine should have almost no permissions, using only what macOS
provides, so the host gets no extra software.

**Current decision (2026-10-18): stop at Phase B1 for now.** Use the B1
profile (allow by default; deny outbound IP network, writes outside
allowed directories, and reads under `/Users` except the model and
engine directories) plus the three allowances below (the Metal shader
cache, `/dev/dtracehelper`, and outbound to the two backend ports only), as
the trial does. It covers the main goals (no outbound network, no
reading my files, no writes outside allowed places) in about 35 lines
I understand. It also limits what a compromised engine can learn about
other accounts and processes:

* it can't read `/private/etc/passwd`, `/private/etc/group`, or the
  login record `/private/var/run/utmpx` (what `who` reads);
* `(deny process-info*)`, allowing only `(target self)` and
  `(target same-sandbox)`, blocks detailed queries about other
  processes;
* the sandbox refuses to run setuid programs such as `/bin/ps`.

Accepted leftovers: it can still list every process's name, PID, and
owner (that comes through `sysctl`, not `process-info`; blocking
`kern.proc` could break llama-swap's tracking of its child), and look
up other accounts through the directory service (what `dscl` and `id`
use, revealing e.g. my account name and full name), which I left open
because libraries look up the current user. Neither matters much while
the engine can't send anything out. In normal use the model can't do
any of this anyway: it only produces text, and its tool calls are run
by the harness in the VM; these limits are for a compromised engine
(e.g., a crafted model file or request exploiting a parser bug, or a
tampered binary). A strict `(deny default)` profile, described next, is
deferred. If I want one, the leading option is nono's prebuilt macOS
binary (`nono-v0.80.0-aarch64-apple-darwin.tar.gz`, no Homebrew
needed) rather than hand-building one: its `(deny default)` profiles are
maintained against macOS changes, and its `--allow-gpu` grants Metal
through `(allow iokit-open (iokit-user-client-class
"AGXDeviceUserClient"))` plus `(allow iokit-get-properties)`. A web
search (2026-10-18) found no published, tested `(deny default)`
profile for llama.cpp or other Metal inference servers.

**Phase B2 (2026-10-25; running on the Mac).** Some models
come from sources I don't know, and a crafted one might take over a
backend. Its replies reach the VMs, so whatever it learns on the Mac
can leave through a VM, and the trial showed DNS lookups still worked
under B1 (the sandboxed curl got as far as connecting). So
`infer.template.sb` now also denies:

* all network use except listening on 127.0.0.1 on llama-swap's and
  the backends' ports and llama-swap's connections to its backends.
  That denies DNS (mDNSResponder's socket and Mach service), every
  other Unix-domain socket, and listening on the UTM network, where a
  VM could reach a backend directly instead of through a tunnel to
  llama-swap;
* reads of `/Volumes`, the shared temporary directories, logs, and
  `/Library/Preferences` (e.g., the computer name and the last user to
  log in);
* the directory service (account names and real names), configd (the
  computer name), cfprefsd, `kern.hostname`, and IOKit's serial number
  and platform UUID.

I left program execution alone: I don't know what the backends run,
and with these services denied, running `dscl` or `scutil` learns
nothing. `check_profile` in `host-setup.sh` now also checks that DNS
lookups, `id -un`, `dscl`'s RealName, and `scutil --get ComputerName`
fail under the profile. If B2 breaks the engine, revert
`infer.template.sb` and rerun `host-setup.sh`.

It works, with no measurable cost (2026-10-25). Qwen3.8-27B Q8_0 with
its MTP draft model and vision projector loaded in about 4 s, and a
first turn of 3,659 prompt tokens and 26 output tokens took 6.6 s:
prefill 618 tokens/s (about B1's 756; without the tensor API it'd be
about 2.6x slower) and generation 36.6 tokens/s (draft acceptance 59%).
The only sandbox denials were llama-server reading
`.GlobalPreferences.plist`, `diagnosticd`'s filter, and `/etc/passwd`,
and asking the directory service, i.e., the rules doing their job.
(`scutil --get` exits with 0 even when it can't get the name, so
`check_profile` compares output for it and for `id`.)

Running it turned up a leak: `infer-logs` passed the key on curl's
command line, which any process in the VM can read, including one under
nono. Every script now sends it on curl's stdin (`-H @-`), as
`infer-models` already did. `INSTALL.md` explains how to rotate the key
after a leak like this.

The strict profile, if built:

* Seatbelt via `/usr/bin/sandbox-exec -f infer.sb ...` around llama-swap,
  with a root-owned SBPL profile starting from `(deny default)` and
  allowing only:
  * reading the model directory, the llama.cpp and llama-swap
    directories, and the system libraries and frameworks they need;
  * writing only to `_infer`'s own Metal shader cache
    (`.../C/com.apple.metal` under its `/var/folders` directory:
    compiled GPU code, not prompt data; denying it costs about 3 s per
    model start), and `/dev/dtracehelper` (the dynamic linker
    registering DTrace probes; harmless, and denying it fills the
    denial log with noise), plus `/dev/null`;
  * listening on 127.0.0.1 on the two ports (llama-swap's and the
    backend's);
  * outbound only to 127.0.0.1 on the two backend ports, for llama-swap.

  Child processes (the backends) inherit it, so a backend could also
  connect to those two ports, i.e., itself or the other backend, but
  nothing else. Rules later in a profile override earlier ones
  (confirmed in Phase B1). `sandbox-exec` is deprecated and SBPL is
  undocumented, but it still works and is widely used (Chrome, Bazel,
  several AI coding tools); nono's macOS backend uses the same kernel
  mechanism.
* Deny-by-default also enforces the SSD goal for the engine itself: an
  unexpected write fails instead of landing on the SSD. The remaining
  gaps are system services outside the sandbox: Metal's shader compiler
  cache (compiled kernels, not prompt data), crash reports (I believe
  backtraces and registers, not memory), and unified logging (llama.cpp
  doesn't use it).
* SBPL can allow localhost to one port or to all ports, not a range, and
  allowing all would let the engine reach every localhost service (e.g.,
  CUPS on 631, maybe the secrets server). That's why each role's
  backend uses one fixed port.
* launchd plist keys: `UserName`/`GroupName`; `WorkingDirectory`,
  `HOME`, and `TMPDIR` of `/var/empty` (not writable);
  `StandardOutPath` and `StandardErrorPath` of `/dev/null`; `Umask` 077;
  and
  `HardResourceLimits` with `Core` 0, so a core dump (process memory,
  including the KV cache) can never be written.
* TCC adds a layer: a daemon with no privacy grants can't read protected
  folders (Documents, Desktop, ...).
* pf as a second network layer doesn't work here (tested 2026-10-21):
  pf skips `lo0` (`pfctl -v -s Interfaces` shows `lo0 (skip)`), so it
  never sees loopback traffic. That's a global setting, I believe from
  `pfd` (which holds pf's only enable reference), and removing it would
  apply every system anchor (AirDrop, the Application Firewall) to
  loopback, so I won't. pf being on didn't disturb UTM or the tunnels.
* Fallback, if `(deny default)` turns into an endless list of Metal
  allowances: allow by default but deny outbound network, writes
  outside the allowed places, and reads of `/Users` and other sensitive
  paths. That's weaker, but still covers the goals that matter most.

### Zero data retention (ZDR)

The engine is designed for zero data retention (ZDR): it doesn't keep
what you send it (prompts, files in them, and its replies). Remote
providers that offer ZDR offer it as a policy you have to trust; here
the design enforces it, and the next section ("Keeping data off the
SSD") says how. In short:

* The engine can't write files: its sandbox denies every write except
  the Metal shader cache, `/dev/dtracehelper`, and `/dev/null`, and
  llama-swap's output goes to `/dev/null`.
* Nothing that persists state is on: no `--slot-save-path`, `/slots`
  off, and llama-swap's captures of requests and replies off
  (`captureBuffer: 0`, checked by `tests/check_llama_swap_config.py`).
* The KV cache (a processed form of the whole context) is in wired
  memory, which can't be swapped, and it's discarded when the model
  unloads: on sleep, on a mode switch (which restarts the engine), on
  a switch to another model, or after a day without requests.

What ZDR here doesn't mean:

* "Zero" means nothing on disk and nothing kept after the model
  unloads; while a model is loaded, its KV cache stays in RAM so the
  next turn is fast. The prompt cache (`--cache-ram`) is off for now;
  if we turn it on, it's swappable memory (encrypted swap).
* llama-swap's logs (metadata such as token counts and timing, no
  prompt text) stay in its memory, and the VM collects them into its
  journal.
* Image generation's `/sdapi/v1/*` and `/sdcpp/v1/img_gen` endpoints
  keep previews or results in memory for a while (see "Image
  generation"); `/v1/images/*` keep neither.
* It covers only the engine. The harness in the VM (e.g., pi) keeps
  its own transcripts and session state there, on purpose, protected
  by that VM's disk encryption.

### Keeping data off the SSD

* The model weights and KV cache are in wired memory, which can't be
  swapped (see `archive/local-ai-history.md`, "Test results"). Size things so macOS never needs swap.
* **Where conversation data can end up**, mainly the KV cache (which
  holds a processed form of everything in the context):
  * While the engine runs, only root and the engine can read it. A
    malicious root on the Mac is out of scope: we've lost anyway. GPU
    isolation bugs are possible (LeftoverLocals, CVE-2023-4969, leaked
    GPU local memory between processes on Apple GPUs; patched). No API
    endpoint dumps the cache (`/slots` is off, no `--slot-save-path`),
    but with a prompt cache or several slots, a client with the API key
    could tell by timing whether someone recently sent a given prefix;
    in secure mode only the secure VM can reach the engine.
  * After it stops, the kernel zero-fills the freed pages before giving
    them to any other process.
  * The prompt cache (off for now) is ordinary memory, so it can go to
    swap, which is encrypted and deleted at boot. That would be an
    acceptable risk if we turn it on for several agents.
  * Wired memory still goes into the sleep image, which is why we
    unload the model before sleep. If some leaks in anyway (e.g., the
    watcher fails), overwriting won't reliably remove it, since an SSD
    writes new versions to fresh blocks and erases old ones whenever it
    gets around to it. What protects it is encryption: on Apple Silicon
    the storage controller encrypts everything on the internal SSD with
    keys the Secure Enclave protects, and FileVault ties them to my
    password, so stale blocks are ciphertext to anyone without the
    password. The remaining risk is someone with the Mac *and* my
    password reading free space as root before it's TRIMmed or reused,
    which is close to the out-of-scope malicious root. Crypto-erase
    ("Erase All Content and Settings") removes it for certain. I don't
    know whether macOS on Apple Silicon also encrypts the hibernation
    image with its own discarded key, as Intel Macs did. Apple's
    Platform Security guide (August 2026) doesn't say: it never
    mentions hibernation or the sleep image. The [CIS macOS
    benchmark](https://www.tenable.com/audits/items/CIS_Apple_macOS_13.0_Ventura_v1.0.0_L2.audit:e3d006acc8b6949a426988efebc29fb0)
    says hibernation "writes the keys to disk and requires FileVault to
    be unlocked prior to the OS being available", which suggests
    FileVault is what protects it. So we don't rely on the image's
    encryption: unloading the model before sleep keeps the KV cache out
    of the image, and FileVault covers anything that leaks in anyway.
    `pmset`'s `destroyfvkeyonstandby 1` with `hibernatemode 25` would
    discard FileVault's key at standby, but CIS says it disables Apple
    Silicon's always-on behavior and Power Nap; I don't think that's
    worth it here.
* Swap is acceptable for confidentiality if it's encrypted and a reboot
  makes it unreadable. Apple's Platform Security guide (August 2026,
  "Role of Apple File System") says the VM volume "is unencrypted and is
  used by macOS for storing encrypted swap files", and
  `sysctl vm.swapusage` here shows `(encrypted)`. I couldn't find an
  authoritative source saying the key changes at each boot; I believe it
  does, since swap is never read back after a reboot. We still avoid
  swap, to avoid SSD writes. What could be swapped: the engine's
  ordinary CPU memory (requests, tokens, output) and the VMs' RAM.
* The engine writes nothing to disk (decided 2026-10-19, replacing a
  RAM disk). The tests showed it writes only the Metal shader cache and
  `/dev/dtracehelper`, so instead of giving it a RAM disk, give it
  nowhere to write: the sandbox denies all writes except those two and
  `/dev/null`; `HOME` and `TMPDIR` are `/var/empty` (not writable); and
  llama-swap's output goes to `/dev/null`, which launchd can safely open
  directly. If a component ever needs to write a file, the sandbox
  denies it and the denial log shows it; then reconsider.
* **There are still logs, just in the guest, not the host.** llama-swap
  keeps recent logs in memory and streams them as two streams:
  `/logs/stream/proxy` (its own lines, e.g., model loads and unloads;
  in v265 plain `/logs/stream` is only this one) and
  `/logs/stream/upstream` (llama-server's output, e.g., load details
  and each request's token counts and timing, with no prompt text). In
  the VM, the `infer-logs@proxy` and `infer-logs@upstream` systemd user
  services read them through the tunnel
  (`curl -N .../logs/stream/STREAM?no-history`, so a reconnect doesn't
  record lines twice), drop slot bookkeeping and unused-tensor warnings
  (keeping three timing lines per request: prefill, generation, and
  total), and write the rest to the journal, on the VM's
  encrypted disk next to the harness's own logs; read them with
  `journalctl --user -u 'infer-logs@*'`. Lines from while they're
  disconnected stay only in llama-swap's memory, readable with
  `curl .../logs` (proxy only) or `.../logs/stream/upstream` until
  llama-swap restarts. In the secure VM, only the secure VM collects
  them, since only it has the tunnel in secure mode.
* The RAM disk prototype worked (see `archive/local-ai-history.md`, "Test results") and stays
  documented there, in case a component needs to write files later. It
  needed a root daemon at every boot, which the no-write design avoids.
* Kill on sleep (lid-close sleep and hibernation), without root: a small
  launchd agent running as me registers with IOKit's
  `IORegisterForSystemPower` (which doesn't need root). On
  `kIOMessageSystemWillSleep` it calls llama-swap's
  `POST /api/models/unload` with the API key, which stops llama-server
  (freeing the model, its KV cache, and its prompt cache), waits for
  that to finish, then calls `IOAllowPowerChange` (macOS waits up to
  about 30 seconds). llama-swap itself keeps running, holding no
  conversation data, only its in-memory log (metadata), since its
  captures of requests and replies are off (`captureBuffer: 0`; by
  default it keeps 5 MB of them, found 2026-10-21). AppKit's sleep
  notification doesn't delay sleep, so it would race with the sleep
  image. Built (2026-10-19) as `infer-watch.c`, a C program of about
  200 lines that only runs a shell hook (`infer-watch-hook`) and waits
  for it; the decisions are all in the hook. `host-setup.sh` builds it
  with Apple's Command Line Tools, since I don't know of a trusted,
  maintained prebuilt tool
  for Apple Silicon that waits for its script before acknowledging
  sleep. Before sleep, the hook:
  * first closes the tunnels (`launchctl bootout`, keeping
    `infer-access.sh`'s plists), so no VM can load the model again
    between the unload and the sleep;
  * unloads the models and waits until no `llama-server` or
    `sd-server` runs (before 2026-10-22 it checked only `llama-server`,
    so a loaded sd-server could have gone unnoticed);
  * if it's still running after 8 seconds, restarts the engine with the
    existing `kickstart` sudoers rule.

  After waking, it reopens the tunnels whose plists are there, so the
  mode stays what `infer-access.sh` last set; the next request loads
  the model again. infer-watch gives the sleep hook 25 seconds and
  every other hook 10, since hooks run one at a time and a slow one
  could delay the sleep hook. It waits 2 minutes after it starts
  before doing anything, so if it misbehaves I have time to stop it
  (`launchctl bootout gui/$(id -u)/local.infer-watch`; killing it isn't
  enough, since launchd restarts it). Each restart waits again, which
  also slows any crash loop. A sleep during that wait gets no hook.
* FileVault stays on as the backstop. Accepted, and to be documented:
  the secure VM's RAM, including its LUKS master key and decrypted data,
  ends up in the host's sleep image; FileVault is what protects that.

### Models

* `/Users/Shared/models`: owned by my account, mode 755, model files
  read-only (444), excluded from Time Machine. Readable by `_infer` but
  not writable by it, and downloaded only once.
* Each host's list of models is `models.local.yaml` (gitignored), which
  starts as a copy of `initial-models.yaml`; each entry names its files
  (path, the publisher's SHA-256, license, and URL). See "Managing
  models on the host".
* `manage-models.sh sync` (run by `host-setup.sh`) downloads each file
  that's missing or whose SHA-256 changed: to `FILE.partial` first,
  deleting it and stopping on a SHA-256 mismatch. `SHA256SUMS` (check
  with `shasum -a 256 -c SHA256SUMS`) records every checked file in
  `MODELS_DIR`. Each file's source URL and license live in the list's
  `files` entry for it.
* `manage-models.sh add` (first as `add-model.sh`, 2026-10-20) adds a
  model from its Hugging Face link: it gets the SHA-256, license, and
  context length from Hugging Face's API (recording `NOASSERTION` when
  no license is published), refuses gated repos, and downloads with the
  same checks. With `--sd-args ARGS` (2026-10-22), it adds a
  specialist: ARGS are sd-server's arguments with each model file
  written as its Hugging Face link, so it needs no list of sd-server's
  file flags. URLs stay on `main`; the SHA-256 is the pin. `outdated`
  lists files whose publishers changed them, and `update FILE` installs
  the new version (refusing changes newer than `INFER_COOLING_DAYS`
  without `--force`), replacing the old file only after the new one
  passes every check. Nothing in it is macOS-specific (it skips the
  Time Machine exclusion where there's no `tmutil`).
  `tests/test_manage_models.sh` runs it end to end in CI, against a
  stand-in for Hugging Face. The Hugging Face code ran against the real
  site on 2026-10-20 (on Linux); it hasn't run on the Mac.
* Layout: single-file models directly in it, each multi-file model
  (multi-shard, or with an `mmproj` file) in its own subdirectory, the
  convention llama-server's `--models-dir` uses. An image model is
  usually several files (image model, text encoder, VAE), so each gets
  its own subdirectory.
* Initial models: Qwen3.8-27B as Q8_0 (default) from unsloth,
  Qwen3-0.6B Q4_0 from ggml-org for quick tests, and FLUX.2-klein 4B for
  images; all Apache-2.0. The Mac also has Qwen3.8-27B as UD-Q4_K_M,
  which nothing served; it's no longer in the initial list, so
  `manage-models.sh prune` lists it (add it with `manage-models.sh add`
  to serve it, or prune it).
* Vision (2026-10-22): Qwen3.8-27B reads images (Hugging Face lists
  the base model as `image-text-to-text`), but only with its vision
  projector, a separate GGUF that llama-server loads with `--mmproj`.
  We'd served it without one, so it was text-only. Its entry now loads
  `qwen3.8-27b/mmproj-F16.gguf` (0.93 GB, from the same unsloth repo;
  in its own directory, since many models' projectors have that name)
  and sets `capabilities.in: [text, image]`. llama-swap v265 lists
  that as `architecture.input_modalities`, for the model and its
  aliases (`internal/server/api.go`); without it, llama-swap learns a
  llama-server model's modalities only once it's loaded.
  `infer_pi_models_json` turns it into pi's `input: ["text", "image"]`,
  without which pi won't send images. `manage-models.sh add` adds a
  repository's projector by itself (the F16 one if there's a choice,
  since every llama.cpp backend handles it; `--no-mmproj` skips it, and
  `--mmproj URL` names another), and it doesn't download a file again
  if `MODELS_DIR` already has it under another path: one the list
  names with that SHA-256 (e.g., two quantizations from one repo share
  a projector), or one with the same name elsewhere in `MODELS_DIR`
  (e.g., the unused UD-Q4_K_M file).
* Making images from a client (2026-10-22): I tried a pi extension
  (`infer-images.js`, in 771d5dd) that registered the image models for
  pi's `codemode` tool, but the chat model then had to write JavaScript
  for each image, and it only worked for pi. I removed it in favor of a
  CLI any client with a shell can run, `my-gen-image`, with an Agent
  Skills skill (`agents/skills/my-gen-image/SKILL.md`) that tells the
  model how to use it. `vm-setup.sh` installs the CLI in
  `/usr/local/bin` and copies `agents/` into `~/.agents`, and nono's
  default profile lets every sandboxed client read `~/.agents`. It sends a prompt to llama-swap's
  `/v1/images/generations`, or with input images, a form to
  `/v1/images/edits` with each image as `image[]` (sd-server's field;
  checked in its master's `api.md`, not in the Mac's release). It reads
  the engine's URL and image models from `INFER_MODELS` and the key from
  `INFER_API_KEY`, which `nopi` exports. pi, and I believe Codex, find
  skills in `~/.agents/skills`.
* Safety against malicious models:
  * GGUF or safetensors only, never pickle formats (`.bin`, `.pt`,
    `.ckpt`), which run code on load. `host-setup.sh` enforces this: it
    refuses URLs ending in `.bin`, `.pt`, `.pth`, `.ckpt`, `.pkl`, or
    `.pickle` before downloading, and deletes any download whose first
    bytes aren't GGUF (`GGUF`) or safetensors (an 8-byte header length,
    then `{`). As of 2026-10-18, all six model files pass (checked by
    their first bytes, not their names; the VAE's name
    `diffusion_pytorch_model.safetensors` is just diffusers' naming
    convention). Safe formats still need parsing, and a crafted file can
    exploit a parser bug, which is what `_infer` and the host sandbox
    contain;
  * never `trust_remote_code` (model-supplied Python) on the host; do any
    conversion (e.g., `convert_hf_to_gguf.py`) in a disposable VM and
    copy only the resulting weights;
  * a crafted GGUF can exploit engine parser bugs (llama.cpp has had
    some), which `_infer` and the host sandbox contain;
  * prefer well-known quantizers (ggml-org, unsloth, bartowski,
    mlx-community), and be more wary of "uncensored" derivatives from
    unfamiliar organizations;
  * a backdoored model steering the harness is handled by the secure
    VM's network allowlist, not by the engine.
* Memory budget: of 128 GB, a 16 GB secure VM, maybe one other 8 GB VM,
  and about 12-16 GB for macOS leave about 85-90 GB for weights plus KV
  cache. Metal's `recommendedMaxWorkingSetSize` here is 115448.73 MB
  (about 107 GiB), so the GPU memory limit doesn't need raising.

### Managing models on the host (2026-10-22)

The repo's models (`infer-models.yaml` and `config.sh`'s
`MODEL_DOWNLOADS`) were a floor: you could add models on the host, but
not remove or change the repo's, so you couldn't replace them with
something better without editing the repo. Now each host owns its whole
list, and the repo provides only the list a new host starts with.
Implemented and tested in CI on 2026-10-22; the Mac migrated to it
by 2026-10-25.

**Files.**

* `initial-models.yaml` (in the repo) replaced `infer-models.yaml` and
  `MODEL_DOWNLOADS`. It's read only when a host has no list yet, and by
  CI as test data. The name says that it's used only at the start:
  editing it later changes no host's models. Its opening comment has
  the list's rules.
* `models.local.yaml` (gitignored, beside `config.local.sh`) is the
  host's list, and the only one the engine uses. You can edit it by
  hand, e.g., to use a llama-swap option our scripts don't know;
  `manage-models.sh check` then tells you whether it still follows the
  rules, and MODELS_DIR has its files.
* Both use llama-swap's `models:` section, plus fields of our own that
  llama-swap ignores and never serves, so the list holds no secret and
  nothing here leaves the host. Each model lists the files its `cmd`
  downloads, as `files` entries:
  ```yaml
    flux2-klein-4b:
      cmd: ${sd-server} --diffusion-model ${models-dir}/flux2-klein-4b/...
      files:
        - path: flux2-klein-4b/flux-2-klein-4b-Q8_0.gguf
          sha256: SHA256
          license: LICENSE
          url: URL
  ```
  Each entry is the path in `MODELS_DIR` (the URL's file name, maybe in
  one subdirectory), the publisher's SHA-256, the license, and the URL.
  A file that two models share is listed in both entries, and they must
  agree. Each entry must list exactly the files its `cmd` uses. A model
  also has a `notes` field for prose about it: a field, not a comment,
  because `manage-models.sh` rewrites the file and removes comments.
  Removing a model archives its entry under the list's `archive:`
  section, so `restore` brings it back.
* In `MODELS_DIR`, `SHA256SUMS` records the SHA-256 of every file
  that's been checked, whether or not a model uses it, so each file is
  hashed once: when it's downloaded, or first found without a record.
  A line changes only when its file is replaced or deleted. (At first,
  each `sync` rewrote it from the list, which dropped the records of
  unused files, so reusing one meant hashing it again, twice; changed
  2026-10-22.) I kept one `SHA256SUMS` rather than a `FILE.sha256`
  beside each file: it's the convention for a directory of files (e.g.,
  Debian's), one `shasum -c` checks everything, and the Mac's already
  has every record. (Each file's source URL and license live in the
  list's `files` entries, and a removed model's in its `archive:`
  entry, so there's no separate log.)

**Scripts.** Each has one job, and only `install-models.sh` and
`host-setup.sh` use sudo. Neither gets a passwordless sudoers rule,
since that would let any process running as me change what `_infer`
runs.

* `manage-models.sh` (renamed from `add-model.sh`; no sudo) manages the
  list and the files in `MODELS_DIR`. Every command first runs `init`
  if there's no list yet.
  * `init`: start `models.local.yaml` from `initial-models.yaml`.
  * `list`: print each model's name and role, marking the default.
  * `add NAME URL` (a generalist) and `add NAME --sd-args ARGS` (a
    specialist): one entry, with its `files` entries. `--default` makes
    a new generalist the default, and a repository's vision projector
    comes along unless `--no-mmproj` (see "Vision"). It downloads every
    file before it changes the list, and never a file `MODELS_DIR`
    already has, even under another path. A file another model lists
    is shared, and keeps the entry it has.
  * `remove NAME`: archive NAME's entry under the list's `archive:`
    section, for any model, including the initial ones; `restore NAME`
    brings it back. Removing the default or the last model asks first,
    since afterward `nopi` picks no model until you set a default, or
    `install-models.sh` has nothing to install. Without a terminal to
    ask on, it refuses unless you add `--yes`. The files stay until you
    prune them.
  * `default`: print the default model's name, for me on the host. VMs
    can't run this; each learns the default from the engine.
    `default NAME` makes NAME, a generalist, the default: the model
    `nopi` uses unless you give `--model`. The default is the one entry
    with `metadata.default: true`, so this sets that on NAME and removes
    it from the rest. Once the engine serves the change, each client
    learns it the next time it starts (see "Clients learn the models
    from the engine").
  * `check`: the list's rules (`manage_models.py`'s `check`): that each
    model's `cmd` and `proxy` fit its role, that its `files` match what
    its `cmd` uses, and that at most one model is the default, and it's
    a generalist (before, nothing on the host checked that, and
    `vm-setup.sh` silently took the first). `render` and `sync` also
    check that `MODELS_DIR` has each file, in that version. No default
    is only a warning, since you may be between models.
  * `sync`: make `MODELS_DIR` match the list: download each missing
    file, and each file whose line's SHA-256 differs from the one
    `SHA256SUMS` records for it (to `FILE.partial`, replacing the old
    file only once the new one passes every check), in order of their
    paths. A file that `SHA256SUMS` doesn't list (e.g., one copied in
    by hand) is hashed (and recorded), and downloaded only if it doesn't
    match. It forgets the records of files that are gone. It doesn't rehash files whose SHA-256 hasn't
    changed, so a run with nothing to do is quick; `shasum -a 256 -c
    SHA256SUMS` still checks them all when you want that.
  * `outdated`: list the files whose publishers have changed them.
  * `update [--force] FILE`: download FILE's new version (still waiting
    `INFER_COOLING_DAYS` unless `--force`), and only then write its new
    SHA-256 into each of its lines in the list.
  * `prune [--delete [FILE]]`: list the files in `MODELS_DIR` that no
    entry names, each with its size and the `add` command that would
    serve it. It deletes them only with `--delete` (all of them, or just
    FILE), so a typo in the list can't cost a 40 GB download.

  It refuses a `MODELS_DIR` that isn't a plain absolute path below `/`
  (e.g., an empty one in `config.local.sh`), since `prune --delete`
  deletes files under it. After a change, it says to run
  `./install-models.sh`, and offers to.
* `install-models.sh [--no-restart]` (sudo, with your password): check
  the list, refuse if a file it names is missing or unverified (it
  never downloads; that's `sync`'s job), render llama-swap's config, have
  llama-swap check it, install it root-owned and readable only by
  `_infer`, and restart the engine (with the existing
  `launchctl kickstart` rule) if the config changed. It takes the
  binaries' paths from the targets of host-setup.sh's
  `/opt/.../current` links, so the config names the installed release.
  `--no-restart` installs without restarting, so the engine uses it
  from its next restart.
* `host-install.sh` holds what `host-setup.sh` and `install-models.sh`
  share: where the engine's files go, `stage()` (moved from
  `host-setup.sh`), `check_config`, and `render_engine_config`.
  `manage-models.sh` doesn't source it.
* `host-setup.sh` runs `manage-models.sh sync` (which starts the list
  the first time), then installs the engine, rendering the config with
  `render_engine_config` and staging it with the engine's other files
  as before, so it still restarts the engine at most once. This differs
  from the plan, which had it run `install-models.sh --no-restart`:
  calling the shared function directly keeps all four files checked
  before any is put in place, and needs no way to report back whether
  the config changed.

**Removed code.** Merging the repo's list with the local one
(`with_infer_models`, the rule against reusing a repo model's name, and
`--remove`'s refusal of repo models), host-setup.sh's download loop
(now `sync`), the `MODEL_DOWNLOADS` edits, `remove_model_records`, and
`--remove`'s per-file bookkeeping.

**Migration.** It never deletes, moves, or downloads again a model you
have. The Mac's files are already where the new list says, and their
SHA-256s match `SHA256SUMS`, so the first `sync` downloads nothing.
The Mac has `infer-models.local.yaml` (only the models it added) and
add-model.sh's download lines in `config.local.sh`. If
`models.local.yaml` doesn't exist, `init` writes it from
`initial-models.yaml` plus those added entries, each with file lines
from `MODELS_DIR`'s `SHA256SUMS` and `SOURCES.tsv`. Then it renames the
old file to `infer-models.local.yaml.old` and removes add-model.sh's
download lines (keeping a copy as `config.local.sh.old`). The new name
means no host can mistake an old file of additions for a whole list.
The Mac has migrated, so we deleted the migration code on 2026-10-25.
If you need it again, it's in git history before that.

**Testing.** `tests/test_manage_models.sh` covers `init`, `list`,
`add` (including a shared file), `default`, `remove`, `check`, `sync`,
`outdated`, `update`, `prune`, refusing a bad `MODELS_DIR`, and 27 bad
requests that must each fail and change nothing. Seven deliberate bugs
in `manage-models.sh` each made it fail.
ci.sh checks `render_engine_config` and the new rules. The installing
(sudo, `/opt`, launchd) can only be tested on the Mac; CI runs
shellcheck on it.

**Open question.** `models.local.yaml` lives in the checkout, like
`config.local.sh`, so a second checkout on the same Mac would have its
own list. I think that's fine for one checkout per host.

### Alternatives considered

* Engines: MLX (faster on small and mixture-of-experts models, but a
  Python stack), Ollama (now bundles MLX; more code to trust, its own
  model registry, cloud features), and LM Studio (closed source, hard to
  confine). Revisit MLX if I move to a mixture-of-experts model.
  llama-swap can also front other backends (e.g., an image engine).
* Model switching, besides llama-swap:
  * llama-server's own router mode: built in, so no extra software, but
    it starts each model's child server on a port the OS picks
    (`common_http_get_free_port()` in `tools/server/server-models.cpp`)
    and forwards requests to `127.0.0.1:<that port>`. So the sandbox
    would have to let the engine (a large C++ program parsing untrusted
    model files and requests) connect to any localhost port, letting a
    compromised engine reach every localhost service.
  * A single llama-server with no switcher: the tightest (no outbound
    network at all, no extra software), but switching models means
    editing the daemon's arguments and restarting it, i.e., writing and
    maintaining our own control script (the `infer-ctl` an earlier
    draft had), and harnesses can't switch by name.
* About llama-swap (checked 2026-10-18): MIT-licensed Go, written almost
  entirely by Benson Wong (GitHub `mostlygeek`, account since 2009,
  works at Tailscale); about 6,000 stars, about 80 contributors, very
  active (v265 on 2026-10-14), prebuilt macOS arm64 binary (22 MB).
  Reassuring: no published advisories or CVEs found; releases built by
  GoReleaser in GitHub Actions with actions pinned to commit hashes,
  plus a checksums file; memory-safe language. Concerns: one maintainer;
  no `SECURITY.md` and no OpenSSF Scorecard results; no signing or build
  attestations; about 158 Go modules (including Kubernetes client
  libraries, SQLite, and a pre-release Tailscale library); AI-assisted
  development. Acceptable because it runs inside the same sandbox as
  the engine: a compromised llama-swap could see prompts, as the engine
  can, but couldn't send them anywhere.
* Image engines besides stable-diffusion.cpp: mflux (MLX, so Python),
  Draw Things (an app), and ComfyUI (PyTorch, the heaviest).
* No Internet for the secure VM (rejected: it needs Internet; nono's
  allowlist limits it instead).
* nono on the host: first rejected because its recommended installation
  uses Homebrew, but it publishes a prebuilt macOS binary, so it's the
  leading option for a strict profile later (see "Host sandbox").
* Logging in to `_infer` via fast user switching, SSH to
  `_infer@localhost` with a forced command (turns on Remote Login, new
  LAN attack surface), and a launchd agent (needs a login session).
* Binding the engine to UTM's bridge interface with pf filtering by VM
  address (one misconfiguration exposes it on the LAN; VM addresses
  change).
* `hibernatemode 0` with standby off (loses everything if the battery
  dies, and I want hibernation), and relying only on FileVault (breaks
  the SSD goal).
