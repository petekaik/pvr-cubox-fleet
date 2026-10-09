# OS + FFmpeg upgrade — Debian 13 trixie, kernel 6.12, distro FFmpeg

Status: **DESIGN — approved, not yet scheduled.**
Supersedes the "PARKED" note in the version inventory; the park was on *payoff*,
and this upgrade is justified on a different axis (patch coverage and support
runway), so the park does not apply.

**Amendment 2026-10-09 (post-approval):** decisions 1 and 2 changed. FFmpeg is
**installed from Debian's repository, not built**, and therefore lands at the
packaging location `/usr/bin/ffmpeg`. The evidence for this is in
"Why the build is not needed" below; the original plan built mainline FFmpeg into
a custom prefix, and that is now withdrawn.

## Goal

Move the fleet from Debian 12/bookworm + kernel 6.1.176 + a hand-built
jellyfin-ffmpeg `v7.1.4-3` to **Debian 13/trixie + kernel 6.12.74 + Debian's own
`ffmpeg` package**, and in the same change retire the obsolete Jellyfin naming
from the live system.

## Non-goals

- **Not a performance change.** No upgrade on this hardware buys VPU speed: the
  coda driver's last functional commit is 2022 and no 32-bit-ARM NEON yadif
  exists. Transcode numbers are expected to be **flat**, and none may be quoted as
  a perf claim.
- This upgrade **cannot fix or unfix the item-52 deadlock** — that is
  `-max_interleave_delta 1` (T2 0007), orthogonal and already shipped (item 98).
- **u-boot is out of scope** — it is T0 (SD-card reflash).

## Why the build is not needed

The custom build exists to deliver exactly one thing: the **`h264_v4l2m2m`**
encoder. That was established by reading what the worker actually invokes
(`configs/transcode/worker.sh:963-990`):

| The worker uses | Source |
|---|---|
| `-c:v h264_v4l2m2m` | VPU mem2mem encoder |
| `-c:a aac` | FFmpeg native encoder |
| `-vf yadif=0:-1:0` | FFmpeg native filter |
| `-c:v copy`, mp4 muxer, `+faststart`, `-max_interleave_delta` | core |

**None** of the libraries the custom build enables — libx264, libx265, libvpx,
libmp3lame, libopus, libvorbis, libbluray, libass, libfreetype, libfontconfig,
libxml2, libgnutls — is called by the worker. They were for the retired Jellyfin
*server* (live transcode, subtitle burn-in). They are dead weight.

And Debian's ffmpeg does ship the one encoder that matters:

- `v4l2_m2m` is an **`[autodetect]`** configure option — on by default whenever the
  kernel headers expose the M2M API, and `h264_v4l2m2m` follows automatically. The
  only user-facing switch is `--disable-v4l2-m2m`.
- **Debian's `debian/rules` does not pass `--disable-v4l2-m2m`** (it appears only in
  downstream forks, e.g. Rockchip's, which want their own `rkmpp` path instead).
- trixie ships **`ffmpeg 7:7.1.5-0+deb13u1`** — the `+deb13u1` suffix is Debian's
  stable **security-update** marker, and it bundles `ffmpeg` and `ffprobe`
  together.

So `apt install ffmpeg` gives a **security-maintained** binary on **the 7.1 branch
the fleet already runs** (7.1.5 vs the current 7.1.4), at `/usr/bin/ffmpeg` — the
packaging location. For an upgrade whose stated purpose is patches and support,
this is strictly better than self-built mainline: a hand-built n9.0 in a
read-only image receives **no security updates at all**.

> **The one assumption to verify, not infer** (the project's own rule): that
> trixie's binary really carries `h264_v4l2m2m`. The evidence above is strong, not
> measured. The build must gate on
> `ffmpeg -hide_banner -encoders | grep v4l2m2m` inside the chroot before anything
> downstream is trusted. If absent, the fallback is the old path — build, to
> packaging locations — and this design is wrong.

## Decisions taken

| # | Decision | Choice |
|---|---|---|
| 1 | FFmpeg source | **Debian trixie's `ffmpeg` package (apt)** — *was: build mainline* |
| 2 | Location | **`/usr/bin/ffmpeg`** (packaging location) — *was: `/usr/local`* |
| 3 | Sequencing | **Both changes in one rebuild** |
| 4 | Naming strip | **Live system + delete dead files; keep the as-run transcripts** |
| 5 | Acceptance | `05-verify-boot` 92/92 → one real transcode → `09-vpu-bench` per box |

## Version moves

| Component | From | To |
|---|---|---|
| Suite | bookworm 12.15 | **trixie 13.x** |
| Kernel | 6.1.176-1 | **6.12.74-2** (`linux-image-armmp`; armhf confirmed present in trixie) |
| FFmpeg | hand-built jellyfin-ffmpeg `v7.1.4-3` at `/usr/lib/jellyfin-ffmpeg-v4l2` | **Debian's `ffmpeg` 7.1.5 at `/usr/bin/ffmpeg`** |

## The naming strip

### The one distinction that governs the whole sweep

There are **two** Jellyfins, and only one is obsolete:

- **The retired CuBox Jellyfin *server*** — the bare-metal design (`docs/04`), its
  installer, the `jellyfin-ffmpeg7` dependency, the `-v4l2` prefix name, the
  custom FFmpeg build. **Strip this.**
- **The containerized Jellyfin on Storage-NAS** (`.53`), which *serves* the
  transcoded output and is the reason the fleet exists. **Keep every reference** —
  `CLAUDE.md`'s IP row, `README.md`'s "the x86 Jellyfin that serves it", `docs/07`'s
  rationale. A blind `s/jellyfin//` would delete the fleet's own consumer from its
  documentation.

### Deleted (dead artifacts)

| Path | Why dead | Consequence to repair |
|---|---|---|
| `docs/04-jellyfin-arm-config.md` | the bare-metal server design, retired 2026-09-25 | `README.md` / `CLAUDE.md` structure tables drop the row |
| `configs/rootfs/install-jellyfin.sh` | RETIRED; kept only as the item-30 record | **`docs/08` item 30 cites it by filename** — inline the fact so no citation dangles |
| `configs/jellyfin-docker-compose.yml` | reference-only, never used | structure tables drop the row |
| **`scripts/06-build-jellyfin.sh`** | its only real work was **building FFmpeg**; with apt there is nothing left to add (step 1 removes a server no trixie tree ever had) | `README.md`, `CLAUDE.md`, `docs/05`–`07` citations; **resolves the earlier "rename the filename?" question by deletion** |
| **`configs/rootfs/build-ffmpeg.sh`** | no build | cited by `06`, `07`, `native-build-worker.sh`, `CLAUDE.md` |

The repo's invariant is that **every `item N` citation still resolves**, so each
deletion is complete only once its citing text stands on its own.

### Renamed (live)

- **`/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg` → `/usr/bin/ffmpeg`** (and
  `ffprobe`). In `configs/transcode/worker.sh:268-269` — the *only* place the path
  is configured; there is no `FF=` in any config, so this is **T2** (no rebuild).
- `provision-rootfs.sh`: add `ffmpeg` to the apt install list; **remove** the
  jellyfin-ffmpeg7 purge block and its custom-prefix allow-list, whose entire
  "one letter away" reasoning is void once the custom prefix is gone.
- `05-verify-boot.sh`'s FFmpeg/VPU checks, `verify-built-rootfs.sh`, and the
  diagnostics (`09`–`17`) that default the path.
- Tarball name `cubox-rootfs-bookworm-armhf.tar.gz` → `…-trixie-armhf…`
  (**6 scripts**: `01`, `02`, `06`→gone, `08`, `verify-built-rootfs.sh`).

### Not renamed — deliberately

- **`docs/08` and `docs/09`.** Transcripts of commands actually run; a rewritten
  path makes them false, the same rule that exempts them from the site-value
  sweep. They get a one-line forward-note instead.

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
   `provision-rootfs.sh` (+`ffmpeg`, −jellyfin machinery), tarball names.
   `07`/`08` if the native path is kept.
3. **`02 --deploy`** (rootfs atomic swap) **and `02`** (boot files) — both, then
   reboot. `--deploy` alone pairs the new rootfs with the old initramfs.
4. **Verify** — the acceptance gate below.
5. **T2 activation #2** — strip the fallback from `worker.sh`. No rebuild.

## Silent-failure checklist

A suite bump is exactly where this project's silent traps live. Check, do not assume:

- [ ] **`ffmpeg -encoders | grep v4l2m2m` inside the chroot** — the gate that makes
      this whole design valid.
- [ ] `coda-vpu` still loads and `/dev/video*` appears (coda moved to
      `chips-media/` at 6.8).
- [ ] `imx6q_cpufreq` blacklist: fixed in 6.12? If so the blacklist is a lie
      (separate follow-up).
- [ ] initramfs module list (`fec`, `at803x`, `imx2_wdt`, `nfs`) still resolves and
      `modules.dep` is regenerated (item 17).
- [ ] `/etc/kernel/postinst.d/initramfs-tools` silencing still works on trixie.
- [ ] Nothing else on the image provides a second `ffmpeg` on `PATH`.

## Acceptance gate

1. `05-verify-boot.sh` **92/92** on both boxes.
2. **One real full-length transcode** published and graded (`11-transcode-verify`).
3. **`09-vpu-bench.sh`** on each box — throughput and concurrency, ~15 min each.

The gate proves *no regression*; it does not chase a number.

## Rollback

`02 --deploy` creates `nfsroot.old`; a reboot reverts the rootfs. **But the TFTP
kernel/initrd/DTB are overwritten in place with no backup**, so rolling back the
*kernel* needs the old boot artifacts, which nothing preserves today.

**This plan must add a step:** before `02`, copy the current TFTP boot files
(`vmlinuz`, `initrd.img`, `imx6q-cubox-i.dtb`) aside on Backup-NAS, so rollback is
"swap `nfsroot.old` back + restore the saved boot files + reboot".

## Out of scope / deferred

- u-boot (T0).
- **The native build path (`07`/`08`) and the builder SD card.** Its whole
  justification was building FFmpeg on the device in tens of minutes instead of
  hours under emulation. With no FFmpeg build, the emulated path is one
  `debootstrap` and the native path may have no remaining purpose. Correct to
  retire, but it removes a *fallback* and belongs in its own change.
- Removing the now-dead item-69/71 **server-removal code** in provisioning: after
  this upgrade no reusable tree can carry the server, so it can never fire.
