# OS + FFmpeg upgrade — Debian 13 trixie, kernel 6.12, built FFmpeg 9

Status: **DELIVERED 2026-10-09.** The versions, the acceptance gate and the bench verdict are
in "Delivered" at the end of this document. The design above is left as written, because the
design is the thing the delivery is measured against — a design rewritten to match its own
result cannot be measured against anything.
Supersedes the "PARKED" note in the version inventory; the park was on *payoff*,
and this upgrade is justified on a different axis (patch coverage and support
runway), so the park does not apply.

**Amendment 2026-10-09 (post-approval, second):** decisions 1 and 2 reverse a
second time. FFmpeg is **built from mainline source at the `n9.0.2` tag**,
installed at the **packaging locations** (`/usr/bin/ffmpeg`,
`/usr/lib/arm-linux-gnueabihf/`). An earlier amendment to this document had
switched to Debian's `ffmpeg` package on the grounds that a hand-built binary
gets no security updates; that reasoning is sound and is now a **cost knowingly
accepted** rather than a reason to decline — see "Why a custom build" below,
which states what is given up and what compensates for it.

## Goal

Move the fleet from Debian 12/bookworm + kernel 6.1.176 + a hand-built
jellyfin-ffmpeg `v7.1.4-3` to **Debian 13/trixie + kernel 6.12.74 + a hand-built
mainline FFmpeg 9 at the packaging locations**, and in the same change retire the
obsolete Jellyfin naming from the live system.

## Non-goals

- **Not a performance change.** No upgrade on this hardware buys VPU speed: the
  coda driver's last functional commit is 2022 and no 32-bit-ARM NEON yadif
  exists. Transcode numbers are expected to be **flat**, and none may be quoted as
  a perf claim.
- This upgrade **cannot fix or unfix the item-52 deadlock** — that is
  `-max_interleave_delta 1` (T2 0007), orthogonal and already shipped (item 98).
  It *can* invalidate that workaround, since item 98 proved the option necessary
  for the **7.1** encoder path only; see the acceptance gate.
- **u-boot is out of scope** — it is T0 (SD-card reflash).

## Why a custom build, and why mainline

The custom build exists to deliver exactly one thing: the **`h264_v4l2m2m`**
encoder. That was established by reading what the worker actually invokes
(`configs/transcode/worker.sh:963-990`):

| The worker uses | Source |
|---|---|
| `-c:v h264_v4l2m2m` | VPU mem2mem encoder |
| `-c:a aac` | FFmpeg native encoder |
| `-vf yadif=0:-1:0` | FFmpeg native filter |
| `-c:v copy`, mp4 muxer, `+faststart`, `-max_interleave_delta` | core |

**None** of the libraries the current build enables — libx264, libx265, libvpx,
libmp3lame, libopus, libvorbis, libbluray, libass, libfreetype, libfontconfig,
libxml2, libgnutls — is called by the worker. They were for the retired Jellyfin
*server* (live transcode, subtitle burn-in). They are dead weight, and this change
drops them, along with the `--enable-gpl --enable-version3` that only licensed
them. Each one costs a build-dependency package and minutes on a 1 GHz Cortex-A9.

**Why build rather than take trixie's package.** trixie ships
`ffmpeg 7:7.1.5-0+deb13u1` — the `+deb13u1` suffix is Debian's security-update
marker, and it bundles `ffmpeg` and `ffprobe`. That is a genuinely good option and
it was this document's decision for part of 2026-10-09. It was declined on
runway: Debian patches the 7.1 branch **only for trixie's support lifetime**,
whereas upstream's `n9.0.x` **release branch** keeps taking point releases. Two
majors of headroom is the runway this upgrade was asked for.

**What that costs, stated plainly.** A hand-built binary in a read-only image
receives **no Debian security updates and has no automatic delivery path at all** —
an FFmpeg CVE reaches these boxes only when an operator rebuilds against a newer
`n9.0.x` tag and runs `02 --deploy`. Upstream point releases are the compensating
control, and collecting them is a *manual, periodic* act. The plan records the tag
and commit hash that were built so the next rebuild starts from a diff rather than
a rediscovery, and that is the whole of the mitigation.

**Why the packaging locations specifically.** `--prefix=/usr
--libdir=/usr/lib/arm-linux-gnueabihf` is where Debian's own package puts these
files. Installing there is not cosmetic: it **retires a whole class of bug**,
because the multiarch libdir is already on the dynamic loader's default search
path. The old install needed `-Wl,-rpath,…` and produced item 33's trap — a
correct build that nothing could reach. There is no RPATH now, and a loader that
resolves everything is a direct assertion rather than an inference.

Two facts that make mainline safe here, and are *not* true of the fork:

- `--enable-v4l2-m2m` is **mainline's own option** (it is also `[autodetect]`, so
  `--disable-v4l2-m2m` is the only user-facing switch; Debian's `debian/rules`
  does not pass it). Nothing in the fleet's configure line is fork-specific.
- **The fork abandoned 32-bit ARM** (PR #571, 2025-05-08; its build script now
  rejects armhf as "Invalid architecture"). The fleet runs `./configure` directly
  and so is not blocked — but the fork's armhf path is untrodden from v8 on, and
  mainline still supports it. Moving to mainline retires the fork, the private
  name, and the abandonment in one change.

> **The one assumption to verify, not infer** (the project's own rule): that
> mainline FFmpeg 9 still configures for **armhf** with `v4l2_m2m` **enabled**,
> from the fleet's own configure line. armhf support and the option set have both
> moved under this project before, and the configure line was already caught once
> by an unpinned clone silently resolving to FFmpeg 8.1.2 against 7.x flags. The
> build must gate on this **before** anything downstream is built. If it fails,
> the fallback is Debian's package at the same location — and the naming and
> location parts of this design still stand.

**MEASURED 2026-10-09** (`scripts/18-probe-ffmpeg9.sh`, `debian:trixie` under
`--platform linux/arm/v7`, qemu): mainline FFmpeg **n9.0.2** at commit
`946fcce07b6dcd0331c8cc609192aeff5e1924f8` configures for **`arm-linux-gnueabihf`** on
armhf, from the fleet's own configure line, and reports

```
CONFIG_V4L2_M2M=yes
CONFIG_H264_V4L2M2M_DECODER=yes
CONFIG_H264_V4L2M2M_ENCODER=yes
```

So all three assumptions hold: armhf is a mainline architecture (the fork's
abandonment was the fork's), the option set is the one the configure line was
written against, and the encoder the worker calls by name is compiled in — not
merely the mem2m API it sits on. The probe configures rather than builds (a full
armv7 build under qemu is hours), so the object code is still proven by the real
build's gate and by a real transcode; what it settles is that the option set has
not moved. The tag is confirmed the newest `n9.0.x` and is pinned.

## Decisions taken

| # | Decision | Choice |
|---|---|---|
| 1 | FFmpeg source | **mainline, pinned `n9.0.2`** — *was, for part of 2026-10-09: Debian's `ffmpeg` package* |
| 2 | Location | **the packaging locations** (`/usr/bin/ffmpeg`, `/usr/lib/arm-linux-gnueabihf/`) — unchanged through both reversals |
| 3 | Sequencing | **Both changes in one rebuild** |
| 4 | Naming strip | **Live system + delete dead files; keep the as-run transcripts** |
| 5 | Acceptance | `05-verify-boot` 92/92 → one real transcode → `09-vpu-bench` per box |

## Version moves

| Component | From | To |
|---|---|---|
| Suite | bookworm 12.15 | **trixie 13.x** |
| Kernel | 6.1.176-1 | **6.12.74-2** (`linux-image-armmp`; armhf confirmed present in trixie) |
| FFmpeg | fork `v7.1.4-3`, hand-built, at `/usr/lib/jellyfin-ffmpeg-v4l2` | **mainline `n9.0.2`, hand-built, at the packaging locations** |

## The naming strip

### The one distinction that governs the whole sweep

There are **two** Jellyfins, and only one is obsolete:

- **The retired CuBox Jellyfin *server*** — the bare-metal design (`docs/04`), its
  installer, the `jellyfin-ffmpeg7` dependency, the `-v4l2` prefix name, the
  *fork*. **Strip this.**
- **The containerized Jellyfin on Storage-NAS** (`.53`), which *serves* the
  transcoded output and is the reason the fleet exists. **Keep every reference** —
  `CLAUDE.md`'s IP row, `README.md`'s "the x86 Jellyfin that serves it", `docs/07`'s
  rationale. A blind `s/jellyfin//` would delete the fleet's own consumer from its
  documentation.

Note that **FFmpeg is now built, so the build scripts are not part of the strip.**
An earlier draft of this document deleted `scripts/06-build-jellyfin.sh` and
`configs/rootfs/build-ffmpeg.sh` on the grounds that nothing was left to build;
both keep their jobs.

**One correction, made 2026-10-09 after the strip had shipped.** This section
first said `06` keeps its filename too. It does not — it is now
`scripts/06-extend-rootfs-ffmpeg.sh`. The argument for keeping the name was that
every doc and script cites it; but what they cite is the **number** (`01` + `06`,
"`06`'s step 1", item 71's row), and the number is unchanged. The tail was the
part that was wrong: `-jellyfin` named a server the script has not installed
since 2026-09-25, and item 71 turned its step 1 into the thing that *removes*
that server — a name saying the opposite of what the code does is not a citation
handle, it is a trap. Renaming the tail costs nothing precisely because the
number is what carries: `docs/08`'s items, `docs/09` and `docs/12`'s plan text
keep the old name exactly as written, and every `06` reference in them still
resolves.

`-extend-rootfs-` rather than `-build-`, because `01-build-rootfs.sh` already
owns "build a rootfs" and this step cannot run without `01`'s volume.

The rename is repo-only: nothing invokes `06` (every citation is a comment, a
usage string or a doc), and it is Mac-side operator tooling — not T1, T2 or T3
content — so no rebuild, no generation and no reboot follow from it.

### Deleted (dead artifacts)

| Path | Why dead | Consequence to repair |
|---|---|---|
| `docs/04-jellyfin-arm-config.md` | the bare-metal server design, retired 2026-09-25 | `README.md` / `CLAUDE.md` structure tables drop the row |
| `configs/rootfs/install-jellyfin.sh` | RETIRED; kept only as the item-30 record | **`docs/08` item 30 cites it by filename** — inline the fact so no citation dangles |
| `configs/jellyfin-docker-compose.yml` | reference-only, never used | structure tables drop the row |

The repo's invariant is that **every `item N` citation still resolves**, so each
deletion is complete only once its citing text stands on its own.

### Renamed (live)

- **`/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg` → `/usr/bin/ffmpeg`** (and
  `ffprobe`). In `configs/transcode/worker.sh:268-269` — the *only* place the path
  is configured; there is no `FF=` in any config, so this is **T2** (no rebuild).
- `provision-rootfs.sh`: the jellyfin-ffmpeg7 purge block and its custom-prefix
  allow-list go. With FFmpeg at the packaging locations **no jellyfin-named path
  exists at all**, so the scan becomes **total** — the exception that said "one of
  these may live here" was what made the assertion weak (item 69).
- The FFmpeg **build** itself: `build-ffmpeg.sh` repointed to mainline `n9.0.2`
  with `--prefix=/usr --libdir=/usr/lib/arm-linux-gnueabihf` and **without**
  `-Wl,-rpath`; `06` and the native path (`07`/`08` +
  `native-build-worker.sh`) follow it.
- `05-verify-boot.sh`'s FFmpeg/VPU checks, `verify-built-rootfs.sh`, and the
  diagnostics (`09`–`17`) that default the path.
- Tarball name `cubox-rootfs-bookworm-armhf.tar.gz` → `…-trixie-armhf…`
  (**5 scripts**: `01`, `02`, `06`, `08`, `verify-built-rootfs.sh`).
- `scripts/06-build-jellyfin.sh` → **`scripts/06-extend-rootfs-ffmpeg.sh`**
  (2026-10-09). The number is unchanged; only the misleading tail moved.

### Not renamed — deliberately

- **`docs/08` and `docs/09`.** Transcripts of commands actually run; a rewritten
  path makes them false, the same rule that exempts them from the site-value
  sweep. Each gets a one-line forward-note in its existing "paths are
  as-of-their-writing" banner.
- **`docs/12`'s plan text**, on the same grounds — it is the record of what the
  plan said, and Task 5's "keep `06` and its filename" is what it said. The
  reversal is recorded here, plus a `Superseded` note on that step.

## Build paths

**Both stay, and the native path is preferred** — `CLAUDE.md` says so, and its
whole justification (build FFmpeg on the device in tens of minutes instead of
hours under emulation) is intact precisely *because* there is a build again. An
earlier draft put the native path out of scope on the assumption that a packaged
FFmpeg left it nothing to do.

## Delivery sequence

The trap this sequence exists to avoid: the path lives in the **image** (T1) but
the default that reads it lives in the **worker** (T2), and they deploy on
different clocks. Rename the image and the *old* worker breaks the instant the box
reboots, until the T2 timer converges (~6–15 min per boot).

Resolved with a **one-release candidate fallback in `worker.sh`**, so ordering
never matters and the image never carries the old name:

1. **T2 activation #1** — `worker.sh` resolves `/usr/bin/ffmpeg`, **falling back
   to** the old path. On the *old* image the new path is absent, so the fallback is
   used and nothing breaks; on the *new* image the first candidate wins. No rebuild.
2. **Rebuild (T1)** — `01` (container base → `trixie`, `debootstrap trixie`),
   `build-ffmpeg.sh` (mainline `n9.0.2`, packaging locations, no RPATH),
   `provision-rootfs.sh` (total jellyfin scan), tarball names. Native (`07`/`08`)
   preferred, emulated (`01`/`06`) as the fallback when no CuBox is up.
3. **`02 --deploy`** (rootfs atomic swap) **and** `02` (boot files) — both, then
   reboot. `--deploy` alone pairs the new rootfs with the old initramfs.
4. **Verify** — the acceptance gate below, including the deadlock re-check.
5. **T2 activation #2** — strip the fallback from `worker.sh`. No rebuild.

## Silent-failure checklist

A suite bump is exactly where this project's silent traps live. Check, do not assume:

> **Checked 2026-10-09, on both boxes, after the reboot** — every item below is now ticked
> from a measurement rather than a plan. Sources: `05-verify-boot.sh`'s FFmpeg block, direct
> probes, and the boot itself.
>
> One item is deliberately **left open**, and one looked like a failure and is not.
>
> - **Open — the `imx6q_cpufreq` question.** The blacklist is present and the module is not
>   loaded (`lsmod | grep -c imx6q_cpufreq` → 0), so the blacklist is doing what it says on
>   this kernel. Whether it is *still needed* at 6.12 is a different question, and answering
>   it means loading a module that item 19 records producing failures where one of them needs
>   hands on the box. Not worth the risk to the fleet for a follow-up, which is what the item
>   already says.
> - **Not a failure — the initramfs hook is executable in the shipped image, and
>   `update_initramfs=yes`.** `provision-rootfs.sh` silences both at the top (`:96-106`) and
>   then **deliberately re-arms both** (`:1019-1045`) so that the build's own explicit
>   `update-initramfs` call — the one whose initramfs actually ships — is not a silent no-op;
>   each re-arm carries its own `FATAL` guard, so a failure there is loud. The silencing is a
>   **build-time** measure, not a property of the finished image, and `nfsroot.old` (bookworm,
>   `-rwxr-xr-x`, `update_initramfs=yes`) is byte-for-byte the same shape. Read as a
>   regression for a moment; it is the documented design, unchanged by the upgrade.

- [x] **`ffmpeg -encoders | grep v4l2m2m` on the built tree** — the gate that makes
      this whole design valid. The encoder the worker calls, by name.
      → `h264_v4l2m2m` present on both boxes (plus h263/hevc/mpeg4/vp8 `_m2m`).
- [x] **`ldd /usr/bin/ffmpeg` resolves everything with no RPATH** — the packaging
      location's whole benefit, and item 33's trap with the check that catches it.
      → both boxes: every library resolves; `readelf -d` reports 0 `RPATH`/`RUNPATH`.
- [x] `command -v ffmpeg` is `/usr/bin/ffmpeg` — nothing else on the image provides
      a second `ffmpeg` earlier on `PATH`. → both boxes.
- [x] `coda-vpu` still loads and `/dev/video*` appears (coda moved to
      `chips-media/` at 6.8). → `coda_vpu` loaded, `/dev/video0`–`/dev/video12`, and
      `coda 2040000.vpu: coda-video-encoder registered as video2`.
- [ ] `imx6q_cpufreq` blacklist: fixed in 6.12? If so the blacklist is a lie
      (separate follow-up). → **left open on purpose**; see above.
- [x] initramfs module list (`fec`, `at803x`, `imx2_wdt`, `nfs`) still resolves and
      `modules.dep` is regenerated (item 17). → proved by the boot itself: both boxes
      came up netbooted, on the network, watchdog armed and `/mnt/recordings` readable
      — item 17's failure mode is precisely "eth0 up but mute", and neither is.
- [x] `/etc/kernel/postinst.d/initramfs-tools` silencing still works on trixie.
      → yes, in the build: re-armed as designed and the build's guarded
      `update-initramfs` call produced the initramfs both boxes boot from.

## Acceptance gate

1. `05-verify-boot.sh` **92/92** on both boxes.
2. **One real full-length transcode** published and graded (`11-transcode-verify`),
   run **specifically on a source the 7.1 binary deadlocked on**. `-max_interleave_delta
   1` is a workaround for the 7.1 encoder's drain path, and item 98's byte-identity
   of `v4l2_m2m_*.c` against mainline holds for **7.1 only** — FFmpeg 9 is a
   different path with a different history, so the workaround must be re-proved
   rather than assumed to carry across a major version.
3. **`09-vpu-bench.sh`** on each box — throughput and concurrency, ~15 min each,
   **one arm per box** (two in the same second share `/dev/video2` and measure each
   other; item 98).

The gate proves *no regression*; it does not chase a number.

## Rollback

`02 --deploy` creates `nfsroot.old`; a reboot reverts the rootfs. **But the TFTP
kernel/initrd/DTB are overwritten in place with no backup**, so rolling back the
*kernel* needs the old boot artifacts, which nothing preserves today.

**This plan must add a step:** before `02`, copy the current TFTP boot files
(`zImage`, `initrd.img`, `imx6q-cubox-i.dtb`) aside on Backup-NAS, so rollback is
"swap `nfsroot.old` back + restore the saved boot files + reboot". Created once and
never refreshed — refreshing would overwrite the originals with an already-updated
set, which is exactly the state a rollback needs to leave.

## Out of scope / deferred

- u-boot (T0).
- Removing the now-dead item-69/71 **server-removal code** in provisioning: `06`'s
  step 1 and the purge block still guard against a *stale* volume carrying the
  retired server, which remains possible for any tree built before 2026-09-25. Once
  no reusable tree can carry it, that code can never fire and belongs in its own
  change.

## Delivered — 2026-10-09

Every value below is a command's output, read off the boxes after the reboot, not a
restatement of the design above.

| | Delivered |
|---|---|
| Suite | `Debian GNU/Linux 13 (trixie)` |
| Kernel | `6.12.107+deb13-armmp` |
| FFmpeg | `n9.0.2`, built from mainline commit `946fcce07b6dcd0331c8cc609192aeff5e1924f8` |
| Location | `/usr/bin/ffmpeg` and `/usr/lib/arm-linux-gnueabihf/`, **no RPATH** |
| `ffmpeg` md5 | `78312248a202d26a63ecf40347c5679a` — identical on both boxes |
| T2 layer | generation **0009**, `current` on both boxes |

The kernel line is the one to read carefully: the version table above names `6.12.74-2`,
which is what trixie's `linux-image-armmp` was when the design was written. By build time it
was `6.12.107+deb13-armmp`. **The version that was built is the version recorded** — a target
in a design is a target, and this line is evidence.

**This is what makes the next rebuild a diff rather than a rediscovery.** `build-ffmpeg.sh`
carries the tag and the verified commit; a newer `n9.0.x` tag, a rebuild, `02 --deploy`, `02`
and a reboot is the whole update path — and it is **manual by design**. That is the cost stated
under "Why a custom build" above, and it is the whole of the compensation for a self-built
binary in a read-only image.

### 1. `05-verify-boot.sh` — **92/92** on both boxes

### 2. One real full-length transcode, on a source the 7.1 binary deadlocked on

`rc=0`, a full-length **595.120 s** artifact (449893906 B), **frame 14828** — the same
completion item 98 recorded for 7.1 on the same source. Run without the option on a scratch
copy, that source wedged again: the encoder thread parked in `do_sys_poll`, every consumer
futex-blocked, the frame counter frozen for 2334 of 2376 ticks.

**So `-max_interleave_delta 1` is still required on FFmpeg 9.** Item 98's byte-identity
argument holds for 7.1 only, so this was re-proved rather than carried across a major version,
and the option must not be removed on the strength of a different FFmpeg.

One thing the gate could **not** close, stated plainly: the source's *published* artifact is
dated `Oct 9 12:04`, before the deploy, so it was produced by the 7.1 binary and cannot stand
as evidence for FFmpeg 9. Clearing it so the worker would redo it was declined as an
unauthorised change to the served library. The worker's publish path on the new binary is
proven independently — cubox-2, a real 1800 s source, `verify: ok … duration 1000/1000 of
source`, 5499 s wall.

**That gap does not close by itself, and an earlier revision of this section said it would.**
It claimed the source "sits at 2 of `MAX_ATTEMPTS=3`, so the next normal pass that selects it
settles it". Both halves are wrong, measured read-only on both boxes 2026-10-09T19:18Z:

- **No skiplist carries a Dinofarmi entry.** Both read exactly as they have since 2026-09-25,
  so the source is at **0** attempts — there was never a 2 to advance off, and nothing to
  "advance off the skiplist" once it publishes.
- **Attempts are moot regardless.** `is_done()` (`worker.sh:1144`) is tested at `:1335`,
  *before* the attempts gate at `:1339`, and its `.mp4` (`449645845 B`, mtime `Oct 9 12:04`) is
  present in the shared output root and far above the 1 MiB `MIN_BYTES` floor. The source is
  `done`, so neither box will ever offer it again.

So the gate's published half closes only by clearing that artifact, which is still declined.
The expectation was an inference about code the code does not implement — the same shape as
`docs/08` item 91: *a note that says what must be built is a hypothesis, not a specification.*

**Second full-length publish, 2026-10-09T19:05:06Z.** cubox-2,
`Futurama_-_Tohtori-Zoidberg-syö.ts` (844 MiB, 1800 s): `verify: ok -- 1023.8 MiB, duration
1000/1000 of source, audio=1`, **5545 s wall** = 0.325×, against the 0.327× `docs/08` item 49
measured on 7.1. The whole job ran on `n9.0.2` — the box booted 17:32:19–17:32:49Z and the job
started 17:32:42Z — and `/etc/cubox-transcode/worker.sh` on that box is T2 generation **0010**,
md5 `7ec458cb…`, carrying `-max_interleave_delta 1` as an output option at `:979`.

This source is the better specimen of the two, and the reason is worth writing down: the three
`sweeping stale temp` lines for it are **operator reboots, not job failures**. The parts
(542113840 B at 15:32:39Z, 18612272 B at 17:29:11Z, 22806576 B at 17:32:37Z) were swept by the
next pass start after this session's own `systemctl reboot`/`stop` at 15:31:24, 17:06:05 and
17:31:25Z — and the strike ledger was never touched (`skiplist` mtime still 2026-09-25 22:00),
so nothing failed and nothing was ever graded. The run that published is the first
*undisturbed* one. A `sweeping stale temp` with no `FAILED` line above it is a killed job, not
a failed one; only the ledger and the `failed/` directory separate the two, and after a reboot
the volatile journal cannot help at all.

### 3. `09-vpu-bench.sh` — **flat**

Not a performance claim, and **not a like-for-like number**: item 41 measured a different
recording, so a cross-run comparison is formally void. The like-for-like reading is *within*
this run, one arm per box (item 98: two arms in the same second share `/dev/video2` and
measure each other):

| row | cubox-2 | cubox-1 |
|---|---|---|
| A exact Jellyfin chain | 93.4 s (0.32×) | 92.9 s (0.32×) |
| B no yadif | 39.7 s | 37.4 s |
| C no scale | 92.5 s | 93.2 s |
| D no yadif, no scale | 37.7 s | 37.9 s |
| E VPU decode + filters | rc=137, frames=0 | rc=137, frames=0 |
| F VPU decode, no filters | rc=137, frames=0 | rc=137, frames=0 |
| G video copy + aac | 14.1 s (2.13×) | 14.1 s (2.13×) |

- **yadif is still ~58% of the pass** (B against A: 57.5% and 59.7%) — where item 41 left it.
  No 32-bit-ARM NEON deinterlace exists in FFmpeg 9 either, so nothing was expected to move
  and nothing did.
- **C ≈ A**, so Jellyfin's scale filter is still a no-op at 1920×1080; item 41's correction to
  item 39 stands.
- **Item 49 is unchanged.** Both VPU-decode rows still hang at the 200 s cap with `frames=0`
  and ~0 CPU-seconds burned — the coda decode hang is a property of this content and this
  hardware, not of the FFmpeg version. VPU *decode* remains unusable on library content; the
  worker's software-decode path is unaffected.

The verdict is flat. The figures are here so the next reader can compare like with like, and
**none of them may be quoted as a performance result** — this upgrade is justified on patch
coverage and support runway, and on nothing else.

### What the tools did not survive — and one thing the gate was saying wrongly

- **`09-vpu-bench.sh` could not run as its own header instructs.** Both baked-in default
  sources are gone from the library, and the matrix block died with
  `ftot + : syntax error: operand expected` on the **first killed stream** — i.e. on the exact
  outcome item 49 says to expect, because `frames()` printed nothing for a log with no frame
  count and `par()` sums it inside `$(( ))`. `frames()` now prints `0`; the defaults are left
  stale on purpose, since the alternative is hardcoding another library path that rots again,
  and both blocks already fail self-explainably (a guarded `exit 2`, and a `SKIP` naming
  `DSRC=`). Detail and the verification are in `docs/12` task 7 step 6.
- **The VPU check in `05` reported a false FAIL after the bench, and the red was about
  evidence, not the VPU.** That check grades the kernel log, and cubox-1's CODA960
  "Initialized" line had been evicted from *both* sources it reads — the live dmesg ring
  (oldest entry then 6902 s) and the journal, which is `Storage=volatile` and therefore a
  size-capped tmpfs journal that 28 254 coda lines from the decode-hang arms pushed the
  boot-time lines out of (cubox-2, with half as many, kept its own). A reboot restored it and
  the check went green. The blind spot is real and is **left as-is deliberately**: turning that
  branch into `unknown` would weaken the one verdict that has to stand when the firmware is
  genuinely broken, and item 92's rule is that a check may not be softened to make a board
  green. It belongs in its own change, with a durable log-independent VPU assertion behind it.
- **The VPU check's green came with a sentence that was false, and the reboot had nothing to do
  with it.** Chasing the FAIL above meant reading the surrounding verdicts properly, and the one
  under the `ok` is appended by `${from_journal:+…}` — a gate that tests for unset-or-empty,
  against a variable initialised `local from_journal=0`. `0` is a non-empty string, so the
  suffix printed **on every run, on every box**: "recovered from the journal of this boot; the
  live dmesg buffer no longer holds it", asserted while `dmesg`, asked directly, returned the
  init line in 544 ms. Four runs out of four, `bash -x` showing `from_journal=0` throughout.
  The verdict was never wrong — the branch is chosen by the greps, not by this variable — so no
  census could see it, and it is the reading that sent this session looking for a log-eviction
  mechanism that did not exist. **This one is fixed rather than recorded** (`local
  from_journal=""`), because unlike the two above it is a defect rather than a limitation: both
  directions are now driven by `scripts/test-verify-transcode.sh`, on the span extracted from
  `05` rather than retyped, with a `--mutate` row that restores the original bug and goes red.
  `docs/08` item 40 drew a conclusion from this suffix and is corrected there.

### What the branch review found (2026-10-09, one fresh reviewer over `main...HEAD`)

Six findings; four confirmed, and three of them defects in this branch's own additions:

- **The guard on `05`'s new loader check was vacuous — the check it guarded could be deleted
  green.** The FFmpeg block's branch test asked whether each token appeared *anywhere* in a
  60-line window, and the token it used for the ldd gate (`could not ask`) also appears in the
  encoder arm above it, so deleting the gate's `255)` arm left the suite **28/28 green** with
  the branch gone. That is item 56 exactly, in the place whose whole job is catching the
  item-46/62 collapse. The gate is now asserted by **shape**, on its own extracted span and
  anchored to each arm, with `--mutate` rows for both directions (the delete, and `unknown`→
  `info`, which is the lenient one).
- **The loader check itself collapsed two answers into one, one level down.** `ldd $ff
  2>/dev/null | grep -q 'not found'` returns **grep's** status, so "ldd answered and nothing is
  unresolved" and "ldd never produced an answer" both arrived as `rc=1` — a false PASS in the
  direction that reads as green. It now captures the output, keeps stderr, and shape-tests it
  (a real run prints a `=>` table); anything else is `unknown`. The reviewer graded this
  PLAUSIBLE rather than confirmed, because the failing input could not be constructed without a
  box — reachability is what made it plausible, and reachability is not a guarantee.
- **`09`'s `frames()` fix shipped with no gate at all.** The commit message said it was verified
  "by extracting the real function and driving it", and nothing committed did so; no suite named
  `09`. `scripts/test-vpu-bench.sh` is that gate: it extracts `frames()`, drives it on five
  logs including the killed-stream shape that broke the matrix block, and asserts the **reverted**
  guard prints nothing and kills `$(( ))` — the mutant half, without which "green" proves nothing
  (item 44). It is the eighth entry in CLAUDE.md's pre-publish ritual, and that ritual now also
  names `--mutate` on `test-verify-transcode.sh`: running the flagless form ships the half of the
  harness that can only ever show it passing.
- **Two live docs asserted a fallback that this branch deleted.** `provision-rootfs.sh`'s purge
  comment described `worker.sh` as resolving FFmpeg "with a one-release fallback [that] names the
  old `-v4l2` prefix"; `worker.sh` itself says the opposite, and task 8 deleted it. And
  `worker.sh`'s pipeline header cited **`docs/04` Test 5**, a file `6024e81` deleted — the last
  dead citation left by that deletion, repointed to `docs/08` item 41 (which carries the same
  variant-A figures, and which the same line already cited). `docs/09`'s own `docs/04` reference
  stands: that file is the as-run transcript and its paths are deliberately not rewritten.
