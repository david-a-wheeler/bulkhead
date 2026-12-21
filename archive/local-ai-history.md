# Local AI plan: history (to October 2026)

What `local-ai-plan.md` recorded about its state, what was implemented,
what we measured, and the work that remained, as of late October 2026.
It's kept for the record; `local-ai-plan.md` has the design, and the
code is the current truth. Section names it mentions (e.g., "Kill on
sleep") are in `local-ai-plan.md`.

## Current state (2026-10-25)

Since 2026-10-19, the Mac moved to the new model management (see
"Managing models on the host"), flux2-klein-4b runs beside the chat
model (see "Image generation"), and the Mac and every VM have rerun
their setup scripts; the notes below are from 2026-10-19.

Working, for **non-sensitive use only**: there's no secure VM yet (mytux
is a normal VM with full network access), and the sleep watcher has
passed only one forced sleep, so keep running `./infer-access.sh off`
on the Mac before closing the lid until step 8 is done. UTM crashed
during that sleep; if that's common, avoid sleeping the Mac while VMs
run anyway.

* On the Mac, `host-setup.sh` installs llama.cpp and llama-swap under
  `/opt` and runs llama-swap as the `local.infer` launchd daemon, as
  `_infer`, under the sandbox profile in "Host sandbox". Models are in
  `/Users/Shared/models`. The API key is in
  `~/.config/bulkhead/infer-api-key` on the Mac and on mytux. A second
  run said the engine was up to date.
* `./infer-access.sh shared` opened the tunnel from mytux (a launchd
  agent), replacing the hand-started one.
* On mytux, `vm-setup.sh` installed pi, `nopi`, and the `infer-logs`
  user services. `nopi --print 'Say hello in five words.'` answered
  through the tunnel, using `qwen3.8-27b`, and llama-swap's and
  llama-server's logs reached the journal.
* The macOS log showed no sandbox denials for llama-swap or
  llama-server. It did show llama-swap's performance monitor running
  `ioreg` every 5 seconds, denied reading `/etc/passwd`; the config now
  turns that monitor off (`performance: disabled: true`). After a rerun
  of `host-setup.sh` restarted the engine, those denials stopped.
* On 2026-10-19 a forced sleep (`Software Sleep`, lid open; this setup's
  AppleClamshellCausesSleep is No, so a lid close wouldn't sleep) ran
  the sleep hook: infer-watch unloaded the model 4 seconds before the
  sleep, and on wake it restarted the tunnel's agent. UTM crashed at
  that wake and took mytux down (it booted again at 20:38:53), so that
  ssh couldn't connect at first, but it reconnected once mytux was
  back: from mytux, the engine answered through the tunnel (HTTP 401
  without the key, since the AI's sandbox can't read it). A request on
  the Mac after wake got HTTP 200 and reloaded llama-server. The sleepimage's
  modification time didn't change (still Aug 20). After a DarkWake the
  Mac went back to sleep citing "Thermal Emergency Sleep", but
  `pmset -g thermlog` recorded no thermal or performance warnings, and
  the log said "Ignored DarkWake thermal emergency signal"; I believe
  it's spurious.
* I deleted the trial's files from `/Users/Shared` (including the RAM
  disk prototype's scripts; its daemon was already gone). Only `models`
  and macOS's own items remain there.
* The trial's scripts are in `,infer-test/` in this repo (not
  committed), kept for reference; their results are in "Test results".

## Implemented

* `host-setup.sh` creates the `_infer` role account, warns about
  unexpected groups, and sets up `/Users/Shared/models` with the model
  downloads. The old standard-user `_infer` from System Settings was
  deleted on 2026-10-18, with no leftover group memberships or FileVault
  entries.
* `vm-setup.sh` installs `check-prose-style --text` as a global
  commit-msg git hook.
* Written 2026-10-19, passed one forced sleep (see "Current state"): the sleep
  watcher (see "Kill on sleep" and "Power and cooling").
  `host-setup.sh` builds `infer-watch.c` into `~/bin/infer-watch` if
  there's a compiler (`xcode-select -p`), rebuilding only when the
  source differs from the copy it keeps as `~/bin/infer-watch.c`, and
  otherwise warns. It renders `infer-watch-hook.template.sh` into
  `~/bin/infer-watch-hook` and loads the `local.infer-watch` agent,
  which logs to `~/Library/Logs/infer-watch.log`. The sudoers file
  adds the seven `pmset` rules, checked with `sudo -n -k -l`.
  `config.sh` has `INFER_LOW_POWER_BELOW` (30) and
  `INFER_LOW_POWER_UNTIL` (40). If I change a mode by hand while it's
  Low, the hook leaves the modes alone until the battery is back to 40%,
  so it doesn't immediately undo my choice. Tested on mytux with fake
  `pmset`, `sudo`, `launchctl`, `pgrep`, and `curl`. On mytux,
  `tests/test_infer_watch.sh` (run by `ci.sh`) compiles the C against
  stand-ins for Apple's headers with strict gcc warnings and
  `-fanalyzer`, then runs it under ASan and UBSan with fake power
  events and working, failing, hanging, and missing hooks; it passes.
  It hasn't been compiled on the Mac yet.
* Written 2026-10-19, not yet run: the trial, moved into the repo.
  * `host-setup.sh` installs llama.cpp and llama-swap (see "Releases"
    and "Locations" under "Inference engine"); generates the API key
    (if missing) and llama-swap's config (then from `infer-models.yaml`, now from `models.local.yaml`); renders
    `infer.template.sb` and `infer.template.plist`; and installs them,
    root-owned, as `/usr/local/etc/infer/llama-swap.yaml` (readable
    only by `_infer`), `/usr/local/etc/infer/infer.sb`, and
    `/Library/LaunchDaemons/local.infer.plist`, plus the sudoers rule
    `/etc/sudoers.d/infer`. It stages each file as `FILE.new` and
    checks it on every run (llama-swap's `-validate`; the profile blocks
    outbound HTTPS, reading my home directory, and writes; `plutil
    -lint`; `visudo -c`), puts them in place only if all pass, and
    restarts the daemon only when one of its files changed. After a restart it checks for HTTP 401 without the key, and
    checks the sudoers rule by restarting again with `sudo -n -k`
    (which ignores, but keeps, sudo's cached password). It removes the trial's `local.infer-trial` daemon.
  * `vm-setup.sh`, on a VM with `~/.config/bulkhead/infer-api-key`,
    installs Node.js and pi (root-owned where `npm install -g` would
    put it, `/usr/local/lib/node_modules`, linked from
    `/usr/local/bin/pi`; npm runs as me, never as root). pi follows the
    same cooling rule, with `PI_MIN` (1.3.0) and `PI_PIN`, through
    npm's `--before`, which also limits its dependencies; for a floor
    or pin, `--before` is an hour after that release, since pi's
    sibling packages come out moments after it. It also installs
    `nopi` and `infer-logs` in `/usr/local/bin`,
    `infer-logs@.service` in `/etc/systemd/user`, and removes the
    trial's copies in my home directory. A VM without the key skips
    all of it. (Since 2026-11-22, every VM gets all of it, and
    `host-setup.sh` copies the key to each running VM; see INSTALL.md's
    "The local AI engine's API key".)

### Clients learn the models from the engine (2026-10-22)

Until now, `vm-setup.sh` wrote pi's `models.json` and baked the default
into `nopi`, so every change on the Mac meant rerunning it on every VM,
and each new client (e.g., goose) would need its own copy of that.
Now there's one generic query, and a thin adapter per client:

* `infer-models` (from `infer-models.template.sh`, installed in
  `/usr/local/bin`) asks the engine for `/v1/models` through the tunnel
  and prints a client-neutral list: the URL, the default, and each
  model's name, the model it's a variant of, its context window and
  maximum reply, and its input and output modalities. It's the only
  code that knows llama-swap's listing. Anything on the VM could answer
  on the port while the tunnel's down, so it rejects names that
  aren't plain, missing or non-numeric limits, bad modalities, and more
  than one default. The key
  reaches curl on its stdin, not its command line. `--stdin` reads a
  listing instead, for tests.
* `nopi` runs it each time pi starts, turns its answer into pi's
  `models.json` with `pi-models.jq` (in `/usr/local/libexec/bulkhead`),
  replacing the file only if it changed (keeping a `.bak`), and starts
  pi with `--model` set to the default; a later `--model` still wins.
  If the engine doesn't answer, it warns and pi uses its last list
  (since 2026-11-23, `compart pi` stops instead, since pi can't work
  without the engine, and `infer-models` says when the VM has no
  tunnel). A
  goose wrapper would do the same with its own jq file, or skip it if
  goose can read `/v1/models` itself (not checked).
* `vm-setup.sh` only installs these. A running pi keeps the list it
  started with.
* Tested in CI (`infer-models --stdin` and `pi-models.jq` on the real
  listing, and seven bad listings), and `nopi` against stand-ins for
  the engine and `anon-access` on 2026-10-22: a first run, an
  unchanged list, a model removed, the engine down, and no default. Not
  yet run against the real engine.

## Test results (2026-10-18 and 2026-10-19)

Run on the Mac with llama.cpp b11721. The scripts are throwaway, in
`,infer-test/`.

* **Metal works from a launchd daemon running as `_infer`, with no GUI
  session.** The daemon found `MTL0: Apple M5 Max` in about 3 seconds
  and was ready in about 1. With verbose logging (`-lv 4`), the log
  showed `offloaded 29/29 layers to GPU` and the KV cache in a Metal
  buffer; a CPU-only run decoded at 208 tokens/s versus 421 on the GPU
  (Qwen3-0.6B). Verbose logging didn't record the request text.
* **Speed** (Qwen3.8-27B, `-fa on`, `-ub` 512, tokens/s; no thermal or
  performance warnings during the run):

  | | Q8_0 (27 GiB) | UD-Q4_K_M (15.3 GiB) |
  | :---- | :---- | :---- |
  | Generation, depth 0 / 16k / 32k | 18.4 / 15.0 / 13.5 | 27.0 / 21.1 / 19.5 |
  | Prefill 2048, depth 0 / 16k / 32k | 615 / 489 / 408 | 660 / 475 / 400 |

  * The tensor API (`has tensor = true`) speeds prefill 2.6x: Q8_0
    prefill was 235 tokens/s with `GGML_METAL_TENSOR_DISABLE=1`.
  * Q8_0 generates at about 68-70% of Q4's speed, with nearly the same
    prefill, so Q8_0 is the default.
  * Physical batch sizes 1024 and 2048 were within noise of 512 at depth
    0 and slower at 16k and 32k.
  * Generation is near the hardware limit for a dense model (if memory
    bandwidth is about 550-620 GB/s, Q8_0's ceiling is about 20-23
    tokens/s), so another engine could gain at most roughly 10-25%.
    Prefill is compute-bound, so another engine might do better there;
    that's unmeasured, and matters less with the prompt cache.
  * In practice: a fresh 32k context takes about 70-80 s to process, a
    2k-token agent turn with the prompt cache about 4-5 s, and a
    500-token reply about 30-35 s.
* **Memory:** wired memory rose from about 3 GB to 29-33 GB whenever
  Q8_0 was loaded and fell back afterward, so the weights and KV cache
  are wired. Swap stayed at 0, the compressor under 300 MB, and the
  system-wide free percentage at 73% or more. `ioreg`'s
  `"In use system memory"` (class `AGXAccelerator`) reports GPU memory.
* **Account:** the new `_infer` has UID and GID 401, no Secure Token, and
  isn't a FileVault user.
* **File Sharing:** my Public folder is shared over SMB with guest
  access. If File Sharing is on, a local process (e.g., a compromised
  engine) could connect as a guest; the sandbox blocks outbound network,
  but I should turn File Sharing off if I don't use it, or at least turn
  off guest access. It turned out to be off (see "Remaining work",
  step 6).
* **Sandbox, Phase B1** (`,infer-test/phase-b1.sh`): a permissive
  profile (allow by default; deny outbound IP network, writes outside
  one directory, and reads under `/Users` except the model and test
  directories) passed all 12 self-tests, each checked both ways against
  an unsandboxed baseline. The macOS log confirmed the network denials
  (`network-outbound remote:*:443`, and `*:9` over IPv4 and IPv6); curl
  itself only says "Couldn't connect to server" either way. Under the
  sandbox, Metal and the tensor API worked at full speed
  (`has tensor = true`; Qwen3-0.6B prefill 26,254 versus 26,227
  tokens/s unsandboxed, generation 479 versus 481), and the `_infer`
  server daemon served a request at 448 tokens/s with no errors. The
  only denials that matter for the engine were writes to `_infer`'s
  Metal shader cache (Metal kept working without it, but startup took
  about 4 s instead of 1) and to `/dev/dtracehelper`; both are now
  allowed in the design.
* **First trial** (`,infer-test/trial.sh` on the Mac,
  `,infer-test/vm-pi-trial.sh` and `pi-local` on mytux), for
  non-sensitive use only, worked end to end:
  * llama-swap v265 ran as an `_infer` launchd daemon under the B1
    profile plus the three allowances, with `Core` 0 and `Umask` 077.
    All six self-tests passed, including outbound to the backend port
    allowed and to the port next to it denied. A request without the
    API key got HTTP 401. The macOS log showed no sandbox denials for
    llama-swap or llama-server.
  * Through the SSH tunnel from mytux, Qwen3-0.6B ran at 289-411
    tokens/s, and Qwen3.8-27B (Q8_0) answered correctly at 18.5
    tokens/s, 11 s including loading.
  * pi 1.3.0 (installed with `npm --ignore-scripts`, pinned) worked
    against llama-swap through `~/.pi/agent/models.json` as an
    `openai-completions` provider. pi's own llama.cpp provider expects
    llama-server's router mode, not llama-swap. `pi-local` runs it
    under nono's `nolabs-ai/pi` profile through `anon-access`, with
    `PI_OFFLINE=1`, `PI_SKIP_VERSION_CHECK=1`, and `PI_TELEMETRY=0`. It
    then works with the full 262,144-token context.
  * pi warns that `fd` and `ripgrep` are missing (offline mode stops it
    downloading them). `vm-setup.sh` now installs `ripgrep`. `fd` is
    skipped for now, since Ubuntu installs it as `fdfind` (another
    package uses the name `fd`) and pi runs without it.
  * Problems found and fixed in the trial script: the self-test's
    listener left the backend port briefly in TIME_WAIT, so llama-server
    couldn't bind it (now it waits); `launchctl bootstrap` right after
    `bootout` failed with "Bootstrap failed: 5: Input/output error"
    (now it waits until the label is unloaded); and the backend
    llama-server had no API key and allowed all CORS origins, so any
    web page in a browser on the Mac could have queried it directly
    (now `--cors-origins http://cors.invalid`, an origin no page can
    have).
  * The account and process hardening (see "Host sandbox") passed its
    self-tests: inside the sandbox, `/etc/passwd`, `/etc/group`, and
    `who` were blocked, and `/bin/ps` (setuid) wouldn't run, each
    checked against an unsandboxed baseline. A sandboxed `pgrep` still
    listed root processes (e.g., `logd`, `configd`), so the process
    list stays visible, as accepted. The first version of these tests
    was misleading: `ps` couldn't run at all, and `pgrep -x launchd`
    finds nothing even unsandboxed, so "can't see launchd" proved
    nothing; the tests now use `configd`, and report the visible
    process list as a known, accepted result. With the hardening,
    llama-swap and llama-server still ran with no sandbox denials.
  * A RAM disk prototype (later replaced by the no-write design; see
    "Keeping data off the SSD") worked: `infer-ramdisk`, run as root at
    boot by a `local.infer-ramdisk` launchd daemon, created a 256 MB RAM
    disk on `/private/var/infer-ram` (`hdiutil attach -nomount
    ram://...`, `newfs_hfs`), mounted `nodev, nosuid, noatime,
    nobrowse`, owned by `_infer` (mode 700), with a root-owned mount
    point underneath; `infer-ramdisk --check` (a mounted disk image
    whose image path is `ram://...`) accepted it and rejected a plain
    directory; and `infer-start`, run by the engine's daemon as
    `_infer`, refused to start without it, then started llama-swap with
    its log, `HOME`, and `TMPDIR` there, with no sandbox denials. Lessons
    if it's ever needed again: don't use launchd's `StandardOutPath` for
    a file on the RAM disk (launchd opens it before any check, so with
    the RAM disk missing it lands on the SSD); keep any script root runs
    root-owned; and check that the volume honors ownership. Spotlight hasn't indexed it:
    `mdutil -s` says "unknown indexing state" (no index), there's no
    `.Spotlight-V100` directory, and `mdfind -onlyin` finds nothing.
    `mdutil -s` must run as root, since only `_infer` can enter the
    directory.

* **No-write trial** (2026-10-19, `,infer-test/trial.sh`): with the
  profile allowing writes only to the Metal shader cache,
  `/dev/dtracehelper`, and `/dev/null`, and `HOME`, `TMPDIR`, and the
  working directory set to `/var/empty`, all self-tests passed (writes
  to `/Users/Shared/infer-test` and `/private/var/tmp` denied, to
  `/dev/null` allowed), llama-swap was ready in about 1 s, and the
  chat ran at 297 tokens/s. Unloading through the API left no model
  loaded and stopped llama-server; `launchctl kickstart -k` restarted
  llama-swap and cleared the earlier session from its in-memory log.
  The only sandbox denials were llama-swap reading
  `/private/etc/passwd` (blocked by the hardening); I believe that's
  Go's standard user lookup, and llama-swap worked fine without it.
  Removing the RAM disk prototype needed `umount` before
  `hdiutil detach` (it was mounted with `mount(8)`, not Disk
  Arbitration, so `hdiutil detach` alone said "Resource busy"); nothing
  had it open, and stopping the daemon had stopped llama-server too.

* **An abliterated model broke tool calls** (2026-10-24, llama.cpp
  b11669). In pi, `qwen3.8-27b-obliterated` (an "OBLITERATED" Q8_0
  fine-tune of Qwen3.8-27B) wrote tool calls as text instead of making
  them. I sent the same one-tool request ("compute 55 * 43 with
  python3") straight to the engine, with every sampling setting given
  explicitly, so neither pi nor llama-swap's filters were involved. The
  base model returned a proper `tool_calls` entry. With the same
  settings, the fine-tune wrote malformed tool-call markup as plain text
  (`<tool_call>\nfunction=bash\n<tool_call>...`, missing the `<` on
  `<function=`), so the server's parser couldn't recognize it; with its
  own model card's settings, it just wrote a bash code block. So the
  fine-tune's weights were at fault, not pi, the sampling, or the
  server. Lesson: test tool calls directly before trusting a
  fine-tune (especially an abliterated one) as a generalist.

## Remaining work

In order. Steps marked (sudo) need me, since the AI doesn't run sudo
here.

Next (2026-10-22): flux runs beside the chat model on the Mac (see
"Image generation"). Still to check: a forced sleep with both loaded,
which should unload both (see step 8).

The new model management runs on the Mac (migrated by 2026-10-25;
see "Managing models on the host").

Then: vision and images (see "Models"). The Mac has its projector (a
one-time script added it, 2026-10-22), and every VM has run
`./vm-setup.sh` since (it installs `infer-models`, `my-gen-image`, and
the new `nopi`; see "Clients learn the models from the engine").
Still to check: ask `nopi` to describe an image file, and to make an image with
flux2-klein-4b and say what's in it. Check the sandbox log for
denials. After that, changing models on the Mac should need nothing
done on a VM: check that by setting another default and restarting
`nopi`.

1. **Run and check the moved trial** (sudo; see "Implemented"; done
   2026-10-19): on the
   Mac, `./host-setup.sh` (then delete `/Users/Shared/infer-test` and
   `/Users/Shared/trial.sh`); on mytux, `./vm-setup.sh`, then
   `nopi --print 'Say hello in five words.'` through the tunnel,
   `journalctl --user -u 'infer-logs@*'`, and the macOS log for sandbox
   denials (`log show --last 10m --predicate 'sender == "Sandbox"'`).
   A second `./host-setup.sh` should say the engine is up to date.
2. **Sleep watcher** (sudo; partly done 2026-10-19): a forced sleep
   unloaded the model, the tunnel's agent restarted on wake, and the model
   reloaded on the next request (see "Current state"). We've put off
   the rest to step 8, since the other steps matter more now.
3. **Tunnels and `infer-access`**: written 2026-10-19; `shared` works.
   After step 1, stop the hand-started tunnel, run
   `./infer-access.sh shared`, and check `./infer-access.sh status`,
   `nopi` on mytux, and that a tunnel comes back after mytux
   reboots. Done 2026-10-19, in effect: after UTM's crash took mytux
   down at a wake, the tunnel reconnected once mytux was back (see
   "Current state").
4. **Secure VM**: create it with LUKS, run `vm-setup.sh`, set up goose
   and pi against the engine, write the nono allowlist (which hosts do
   they need?), and refuse inbound connections from other VMs.
5. **End-to-end checks**: nothing from `_infer` reaches the SSD (e.g.,
   `fs_usage` during a session), swap stays at 0 after a heavy session,
   and usability in real use, including MTP speculative decoding.
   Check that agent turns stay about as fast with `--cache-ram 0`
   (the earlier 4-5 s for a 2k-token turn was measured with the
   prompt cache on), using the timing lines in the VM's journal. With
   it off, a first turn of 2,004 prompt tokens and 55 output tokens
   took 5.6 s (prompt 756 tokens/s, output 18.45 tokens/s), but the
   cache can't help a first turn; check later turns in a long session.
6. **File Sharing**: done 2026-10-25; it's off, and has never been on.
   Nothing listens on SMB's port (`netstat -anp tcp | grep '\.445 '`
   prints nothing), and `sudo launchctl print-disabled system` has no
   `com.apple.smbd` entry. The `~/Public` share still allows guest
   access, which matters only if I turn File Sharing on, so turning
   that off is optional insurance (my action). Also checked:
   `/Users/Shared/models` is `drwxr-xr-x` and mine, and nothing in it
   is group- or world-writable or owned by anyone else, so only my
   account and root can change a model.
7. **Documentation**: move the lasting parts into `architecture.md` and
   `README.md`.
8. **More sleep tests** (sudo), put off from step 2. I expect them to
   pass, and FileVault encrypts the sleep image anyway, but they
   haven't run:
   * The low-battery power modes (see "Power and cooling"). This is our
     own untested shell logic, so it's the likeliest to have a bug,
     but a bug would only leave the wrong power mode, and it's cheap to
     test: change the thresholds temporarily in `config.local.sh`
     rather than draining the battery. With both at 101, rerunning
     `host-setup.sh` should switch to Low; then with
     `INFER_LOW_POWER_UNTIL=0` (plugged in) it should restore the
     modes. Also check that 1 really is Low (`pmset -g custom`, and
     System Settings > Battery > Energy Mode).
   * A real lid close (on battery, or with the external display
     unplugged, since on this setup AppleClamshellCausesSleep is No).
     It sends the same `kIOMessageSystemWillSleep` as the forced
     sleep, so just check `infer-watch.log` after one happens in normal
     use. `tests/sleep-test.sh` covers it.
   * Forced sleep at critically low battery, the case where macOS
     hibernates and writes `/private/var/vm/sleepimage`. I believe it
     still sends the notification, but I don't know that it waits the
     full 25 seconds for the hook. Testing means draining the battery,
     so check the log if it happens in normal use. Also whether freed
     pages stay out of the sleep image (I believe macOS writes only
     in-use pages).
   * Whether UTM crashes on most sleeps. It crashed once, on
     2026-10-19, at the wake (UTM 4.7.5, macOS 26.6.2), and took mytux
     with it. The crash was in UTM's own process, on the main thread,
     while Core Animation drew the VM's display: a memmove read past
     the end of a 4 MB buffer while copying what looks like a
     1920x1080 frame (8,294,400 bytes). I think it's a race between
     redrawing the display and the display changing at wake, not
     anything in the VM. If it happens on most sleeps, a sleep loses
     the VMs anyway, so the simpler answer is to avoid sleeping the
     Mac while VMs run. A VM without a UTM display (headless, used
     over ssh) might avoid that code entirely; the secure VM may not
     need a display.
   * The hook didn't run for the sleep after a DarkWake, nor for the
     DarkWake itself. I believe macOS doesn't send apps these for a
     DarkWake; that's fine, since the tunnels stay closed until a full
     wake.
9. **Maybe, later: a strict host sandbox**, most likely with nono's
    prebuilt binary (see "Host sandbox"). Check `has tensor = true`
    under it, since llama.cpp compiles a test kernel at startup and
    silently disables the tensor API if that fails, which would cost
    2.6x on prefill; also check whether pf honors `user` rules.
