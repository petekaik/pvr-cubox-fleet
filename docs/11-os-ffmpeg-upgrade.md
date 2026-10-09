# OS + FFmpeg upgrade — Debian 13 trixie, kernel 6.12, mainline FFmpeg

Status: **DESIGN — not yet scheduled.** Supersedes the "PARKED" note in the
version inventory; the park was on *payoff*, and this upgrade is justified on a
different axis (patch coverage and support runway), so the park does not apply.

## Goal

Move the fleet from Debian 12/bookworm + kernel 6.1.176 + jellyfin-ffmpeg
`v7.1.4-3` to **Debian 13/trixie + kernel 6.12.74 + mainline FFmpeg**, and in the
same change retire the obsolete Jellyfin naming from the live system.

## Non-goals

- **Not a performance change.** No upgrade on this hardware buys VPU speed: the
  coda driver's last functional commit is 2022 and no 32-bit-ARM NEON yadif
  exists. Transcode numbers are expected to be **flat**, and none may be quoted
  as a perf claim (see the fleet's own memory on that).
- This upgrade **cannot fix or unfix the item-52 deadlock** — that is
  `-max_interleave_delta 1` (T2 0007), orthogonal and already shipped. Mainline's
  `v4l2_m2m_*.c` is byte-identical to the fork's 7.1.4 and the kernel's `coda`
  carries only treewide refactors (item 98).
- **u-boot is out of scope** — it is T0 (SD-card reflash), not part of this.

## Decisions taken

| # | Decision | Choice |
|---|---|---|
| 1 | FFmpeg source | **Mainline FFmpeg** (`git.ffmpeg.org`), fork retired |
| 2 | Install prefix | **`/usr/local`** — plain `ffmpeg`/`ffprobe`, no custom prefix name |
| 3 | Sequencing | **Both changes in one rebuild** |
| 4 | Naming strip | **Live system + delete dead files; keep the as-run transcripts** |
| 5 | Acceptance | `05-verify-boot` 92/92 → one real transcode → `09-vpu-bench` per box |

## Version moves

| Component | From | To |
|---|---|---|
| Suite | bookworm 12.15 | **trixie 13.x** |
| Kernel | 6.1.176-1 | **6.12.74-2** (`linux-image-armmp`, armhf confirmed present in trixie) |
| FFmpeg | jellyfin-ffmpeg `v7.1.4-3` | **mainline n9.0** |
| FFmpeg prefix | `/usr/lib/jellyfin-ffmpeg-v4l2` | **`/usr/local`** |

## The naming strip

### The one distinction that governs the whole sweep

There are **two** Jellyfins, and only one of them is obsolete:

- **The retired CuBox Jellyfin *server*** (the bare-metal design in `docs/04`,
  the `install-jellyfin.sh` installer, the `jellyfin-ffmpeg7` dependency, the
  `-v4l2` prefix name). **Strip this.**
- **The containerized Jellyfin on Storage-NAS** (`.53`), which *serves* the
  transcoded output and is the reason the fleet exists. **Keep every reference**
  — e.g. `CLAUDE.md`'s IP table row, `README.md`'s "the x86 Jellyfin that serves
  it can direct-play", `docs/07`'s rationale. A blind `s/jellyfin//` would delete
  the fleet's own consumer from its documentation.

### Deleted (dead artifacts)

| Path | Why dead | Consequence to repair |
|---|---|---|
| `docs/04-jellyfin-arm-config.md` | the bare-metal server design, retired 2026-09-25 | `README.md` and `CLAUDE.md` structure tables drop the row |
| `configs/rootfs/install-jellyfin.sh` | RETIRED; kept only as the item-30 record | **`docs/08` item 30 cites it by filename** — rewrite the citation to state the fact inline (upstream dropped 32-bit ARM for the server at 10.10.7) so no citation dangles |
| `configs/jellyfin-docker-compose.yml` | reference-only, never used | `CLAUDE.md` structure table drops the row |

The repo's standing invariant is that **every `item N` citation still resolves**.
Deleting these three files is therefore only complete once their citing text
(`docs/08` item 30, 69, 71; `CLAUDE.md`) is edited to stand on its own.

### Renamed (live)

- **`/usr/lib/jellyfin-ffmpeg-v4l2` → `/usr/local`**, binary and probe at
  `/usr/local/bin/{ffmpeg,ffprobe}`.
- **`configs/transcode/worker.sh:268-269`** — the `FF`/`FFPROBE` defaults. This is
  the *only* place the path is configured; there is no `FF=` in any config file,
  so this is **T2** (no rebuild).
- The `FFMPEG_PREFIX` in `build-ffmpeg.sh` and `native-build-worker.sh`.
- The item-69 purge block in `provision-rootfs.sh`, whose entire "the stock prefix
  is one letter away" argument and its exact-literal non-glob guard must be
  **rewritten**, not re-typed: at `/usr/local` the custom build is nowhere near
  `/usr/lib/jellyfin-ffmpeg`, which makes the purge simpler and the guard
  different.
- The tarball name `cubox-rootfs-bookworm-armhf.tar.gz` → `…-trixie-armhf…`
  (**6 scripts**: `01`, `02`, `06`, `08`, `verify-built-rootfs.sh`).
- `05-verify-boot.sh`'s FFmpeg/VPU checks, `verify-built-rootfs.sh`'s allow-list,
  and the diagnostics (`09`–`17`) that default the path.

### Not renamed — deliberately

- **`06-build-jellyfin.sh`'s filename.** Renaming it to `06-build-ffmpeg.sh`
  churns every citation in `README.md`, `CLAUDE.md` and `docs/05`–`07`, for a file
  whose number is load-bearing ("died at worker step 8", item 30). **Open for
  review** — it is the one place a naming strip and the citation invariant pull
  against each other.
- **`docs/08` and `docs/09`.** They are transcripts of commands actually run; a
  rewritten path makes them false, the same rule that exempts them from the
  site-value sweep. They get a one-line forward-note instead.

## Delivery sequence

The trap this sequence exists to avoid: the path lives in the **image** (T1) but
the default that reads it lives in the **worker** (T2), and the two deploy on
different clocks. Rename the image and the *old* worker breaks the instant the box
reboots, until the T2 timer converges (~6–15 min per boot).

Resolved with a **one-release candidate fallback in `worker.sh`**, so ordering
never matters and the image never carries the old name:

1. **T2 activation #1** — `worker.sh` resolves the binary as a candidate list:
   `/usr/local/bin/ffmpeg`, **falling back to** the old path. On the *old* image
   the new path is absent, so the fallback is used and nothing breaks; on the
   *new* image the first candidate wins. No rebuild.
2. **Rebuild (T1)** — edit `01` (container base → `trixie`, `debootstrap trixie`),
   `provision-rootfs.sh`, `build-ffmpeg.sh` (repo/tag/prefix), tarball names.
   `06`/`07` → `verify-built-rootfs.sh` → `08` publish.
3. **`02 --deploy`** (rootfs atomic swap) **and `02`** (boot files) — both, then
   reboot. `--deploy` alone pairs the new rootfs with the old initramfs.
4. **Verify** — the acceptance gate below.
5. **T2 activation #2** — strip the fallback from `worker.sh`. No rebuild.

## Silent-failure checklist

A suite bump is exactly where this project's silent traps live. Check, do not
assume:

- [ ] `coda-vpu` still loads and `/dev/video*` appears (coda moved to
      `chips-media/` at 6.8; confirm the name and path on 6.12).
- [ ] Firmware paths `vpu/vpu_fw_imx6q.bin`, `imx/sdma/sdma-imx6q.bin` — this path
      **changed once already** between kernels; re-verify.
- [ ] `imx6q_cpufreq` blacklist: is the i.MX6Q wedging bug fixed in 6.12? If so the
      blacklist is a lie and should go (separate, follow-up).
- [ ] initramfs module list (`fec`, `at803x`, `imx2_wdt`, `nfs`) still resolves, and
      `modules.dep` is regenerated (item 17).
- [ ] `/etc/kernel/postinst.d/initramfs-tools` silencing still works on trixie's
      initramfs-tools.
- [ ] `--enable-v4l2-m2m` still configures on mainline `n9.0` and still yields
      `h264_v4l2m2m` (the build's own foot-of-script verification catches this).
- [ ] `/usr/local` exists in the debootstrap tree and the RPATH resolves (it must
      still be RPATH, not `ld.so.conf.d` — `/etc` is tmpfs seeded from cpio,
      item 24).
- [ ] Nothing in trixie pulls a **distro `ffmpeg`** onto `PATH` that a bare
      `command -v ffmpeg` could resolve instead of ours.

## Acceptance gate

1. `05-verify-boot.sh` **92/92** on both boxes.
2. **One real full-length transcode** published and graded (`11-transcode-verify`).
3. **`09-vpu-bench.sh`** on each box — throughput and concurrency, ~15 min each.

The gate exists to prove *no regression*, not to chase a number.

## Rollback

`02 --deploy` creates `nfsroot.old`; a reboot reverts the rootfs. **But the TFTP
kernel/initrd/DTB are overwritten in place with no backup** — so rolling back to
the *old kernel* requires the old boot artifacts, which nothing preserves today.

**This plan must add a step:** before `02`, copy the current TFTP boot files
(`vmlinuz`, `initrd.img`, `imx6q-cubox-i.dtb`) aside on Backup-NAS, so the
rollback is "swap `nfsroot.old` back + restore the saved boot files + reboot"
rather than an unrecoverable state.

## Out of scope / deferred

- u-boot (T0).
- Removing the now-dead item-69/71 **removal code** in `provision-rootfs.sh` and
  `06`'s step 1: after this upgrade every reusable tree is a trixie tree that
  never carried the server, so the removal can never fire again. Correct to delete,
  but it is a *behavioural* change to live defensive code and belongs in its own
  change with its own test, not bundled here.
- Whether to rename `06-build-jellyfin.sh` (see above).
