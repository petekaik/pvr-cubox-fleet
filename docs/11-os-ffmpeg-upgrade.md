# OS + FFmpeg upgrade — Debian 13 trixie, kernel 6.12, built FFmpeg 9

Status: **DESIGN — approved, not yet scheduled.**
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
both keep their jobs. `06` keeps its filename too, because every doc and script
cites it by number and `CLAUDE.md` already sanctions that.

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

### Not renamed — deliberately

- **`docs/08` and `docs/09`.** Transcripts of commands actually run; a rewritten
  path makes them false, the same rule that exempts them from the site-value
  sweep. They get a one-line forward-note instead.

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

- [ ] **`ffmpeg -encoders | grep v4l2m2m` on the built tree** — the gate that makes
      this whole design valid. The encoder the worker calls, by name.
- [ ] **`ldd /usr/bin/ffmpeg` resolves everything with no RPATH** — the packaging
      location's whole benefit, and item 33's trap with the check that catches it.
- [ ] `command -v ffmpeg` is `/usr/bin/ffmpeg` — nothing else on the image provides
      a second `ffmpeg` earlier on `PATH`.
- [ ] `coda-vpu` still loads and `/dev/video*` appears (coda moved to
      `chips-media/` at 6.8).
- [ ] `imx6q_cpufreq` blacklist: fixed in 6.12? If so the blacklist is a lie
      (separate follow-up).
- [ ] initramfs module list (`fec`, `at803x`, `imx2_wdt`, `nfs`) still resolves and
      `modules.dep` is regenerated (item 17).
- [ ] `/etc/kernel/postinst.d/initramfs-tools` silencing still works on trixie.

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
