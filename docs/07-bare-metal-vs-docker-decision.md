# Bare-Metal vs Docker — Decision Rationale for CuBox

## TL;DR

**Use bare-metal with apt-installed Jellyfin. No Docker.**

> **The decision stands; its subject does not. Update 2026-09-25.** There is still no
> Docker on the CuBoxes and this document's reasoning is why — but there is no Jellyfin
> on them either. The bare-metal server was removed, the nodes are offline batch
> transcode appliances running `configs/transcode/worker.sh`, and the containerized
> Jellyfin on Storage-NAS (`.53`) serves the result. Read everything below as the record
> of why the fleet was built bare-metal; where it says "Jellyfin", it now means the
> worker for every purpose except the NFS data-directory argument, which has no subject
> left. **The VPU FFmpeg at `/usr/lib/jellyfin-ffmpeg-v4l2/` stays** — it is the reason
> the fleet exists and the worker is now its only caller.

## Context

Is Docker justified on a CuBox i4Pro (2GB RAM, ARM, network-booted)?

## Findings

### Resource constraints are real

CuBox i4Pro specs:
- 2GB RAM (only ~1.8GB available to userland after kernel/userspace reservation)
- 4× ARM Cortex-A9 @ 1GHz
- No local storage (rootfs on NFS)
- Network is the only I/O path

### Resource comparison

| Component | Docker | Bare-metal |
|---|---|---|
| RAM idle | ~250MB (dockerd + containerd + iptables) | ~30MB (systemd + jellyfin) |
| Disk (rootfs + image) | 700MB rootfs + 600MB image = 1.3GB | 850MB rootfs only |
| Boot to "Jellyfin ready" | 60-90s (estimated) | **30.1s / 32.5s measured** (cubox-1 / cubox-2) |
| Extra processes | dockerd, containerd, runc | systemd, jellyfin |
| Complexity | compose + Dockerfile + image registry | shell scripts + systemd units |

For a 2GB device, the 200MB savings is **~10% of total memory** — meaningful headroom for Jellyfin's transcode buffers.

### Jellyfin's NFS restriction is fundamental

From Jellyfin's `install-debuntu.sh`:
```
if [[ " nfs ceph " =~ " ${DATA_FSTYPE} " ]]; then
    echo "ERROR: Data directory target is on network storage. This configuration is NOT SUPPORTED."
    exit 1
fi
```

This is a **hard requirement** that applies regardless of container vs bare-metal. Reasons:
- SQLite WAL files require atomic rename — NFS v3 lacks atomic operations
- File locking semantics differ between local POSIX and NFS
- Network latency causes `ENOSPC` during concurrent writes

**Docker does NOT solve this.** Whether `/var/lib/jellyfin` is inside a Docker volume mounted on NFS, or directly on the host filesystem that's on NFS — same problem.

So `/var/lib/jellyfin` MUST be on tmpfs (or local disk). In bare-metal, this is trivial:
```bash
# /etc/fstab on CuBox
tmpfs /var/lib/jellyfin tmpfs defaults,nosuid,nodev,size=512M 0 0
```

In Docker, same thing:
```yaml
volumes:
  - tmpfs:/var/lib/jellyfin
```

Net: same solution required in both architectures.

> **Retired 2026-09-25.** The restriction is upstream's and unchanged; it simply has no
> subject here any more, since nothing on the CuBoxes has a data directory. It is kept as
> the argument that decided bare-metal, and as the first constraint anyone proposing to put
> Jellyfin back on an armhf CuBox will hit.

### FFmpeg + VPU is the same problem either way

The `jellyfin-ffmpeg7` package from Jellyfin's repo does NOT include `--enable-v4l2-m2m`. This is true for:
- `apt install jellyfin-ffmpeg7` on CuBox
- `lscr.io/linuxserver/jellyfin:latest-arm32v7` Docker image

In both cases, we need a custom FFmpeg build with i.MX6 VPU patches.

**Bare-metal:** install `build-essential`, clone FFmpeg, build, set Jellyfin's FFmpeg path.
**Docker:** build a custom image with multi-stage Dockerfile that does the same thing.

Bare-metal is simpler because:
- No image rebuild on every FFmpeg update
- No container layer caching issues
- Direct file path for the caller to use (`/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg`)
- No image registry to manage

**This section is the one that did not change on 2026-09-25.** The server went; the custom
VPU build stayed, at the same path, and the transcode worker is now the only thing that
calls it. The build is `configs/rootfs/build-ffmpeg.sh`, and it never depended on the
Jellyfin server package.

### Update flow

**Bare-metal:**
1. Update packages in shared rootfs (one rebuild)
2. `tar` and SCP to Backup-NAS
3. Atomic swap: `mv nfsroot nfsroot.old && mv nfsroot.new nfsroot`
4. Reboot CuBoxes (both pick up same update)

**Docker:**
1. Edit Dockerfile (or rebuild base)
2. Rebuild image on Mac
3. Push image to registry (or SCP)
4. Pull on each CuBox
5. `docker compose up -d` on each CuBox

Bare-metal is faster and simpler — same rootfs for all devices, atomic swap, no registry.

### NFS storage driver issues with Docker

Docker on NFS requires `vfs` storage driver (overlay2 doesn't work over NFS). Performance impact:
- Layer extraction: 3-5× slower than native overlay2
- Image size on disk: 2-3× larger (no dedup via hardlinks)
- Pull time: significantly longer

This is the wrong trade-off for a 2GB device pulling Jellyfin images.

### Recovery scenarios

| Scenario | Docker | Bare-metal |
|---|---|---|
| Jellyfin crash | Container auto-restart via compose | systemd auto-restart |
| Config corruption | Delete container, re-create | Re-run `03-build-state.sh` (wipes per-device state) |
| VPU driver broken | Reset container | Reboot device |
| Jellyfin DB corruption | Restore from volume backup | Restore from the per-device state export |

In bare-metal mode there is no container and no image to remove: per-device state lives in
`state/cubox-N/` on Backup-NAS and is rebuilt with `./scripts/03-build-state.sh cubox-N <IP>`
followed by a reboot. Note the trap — re-running that script against a box that is currently
**up** invalidates its `/mnt/state` mount silently, and every `cubox-state` unit then stops
running without reporting anything (CLAUDE.md Key Constraint 3). Reboot the box, or cycle the mount.

## VPU specifics

The i.MX6 VPU is a **V4L2 mem2mem** device driven by mainline `coda-vpu` (module name
`coda_vpu`), and it surfaces as `/dev/video0`–`/dev/video3` — **not** as `/dev/vpu`. There
is no `/dev/vpu`, no `/dev/v4l2_mem2mem` and no `/dev/galcore` on this board: the first two
are not mainline, and `galcore` is the Vivante GPU, unrelated to video transcoding. The
codec envelope is in `CLAUDE.md`'s hardware table, the firmware the VPU needs (and that
provisioning refuses to ship a rootfs without) is `configs/firmware/`, and why
`ffmpeg -encoders` is not evidence of anything is docs/08-forensic-lessons.md item 35.

Docker would have needed the nodes passed in explicitly:

```yaml
devices:
  - /dev/video2:/dev/video2   # coda-video-encoder
  - /dev/video3:/dev/video3   # coda-video-decoder
```

which bakes in a device-numbering assumption that is not guaranteed stable across boots —
the i.MX6 IPU capture subsystem also claims `/dev/video*`, and the *order* the two
subsystems register in is a probe-order detail, not a contract. Bare-metal avoids the
problem entirely: `SupplementaryGroups=video` in the systemd override keyed on the group
rather than the node, so a renumbered VPU kept working. (That override went with the
Jellyfin unit on 2026-09-25; the argument about device numbering is unaffected.)

Bare-metal also avoids:
- Cgroup device whitelist issues
- Privileged mode risks
- A device-numbering assumption frozen into a compose file

## What Docker would give us

If we did use Docker:
- ✅ Familiar workflow for someone used to containers
- ✅ Easier to ship to multiple devices (one image)
- ❌ All the resource costs above
- ❌ VPU passthrough complexity
- ❌ Still need to deal with NFS data dir somehow

What we already have with the shared read-only rootfs:
- ✅ One image (rootfs) ships to multiple devices
- ✅ Familiar systemd workflow for service management
- ✅ Lower resource use
- ✅ Direct device access

**Net: Docker would add complexity without solving the actual problems.**

## Decision

Bare-metal Jellyfin on CuBox. Implementation:

> **Superseded 2026-09-25 — this is the description of a retired configuration.** Items 1,
> 2, 3 and 5 below are gone; item 4 survives and is now the whole point. What is on the
> boxes today is `configs/transcode/worker.sh` and its unit. The list is kept because item
> 4's RPATH note and item 1's pin note are the two facts that cost the most to re-learn.
>
> **And the two files this list names were deleted 2026-10-09** — the installer and the
> server with it. Item 1's pin fact is docs/08-forensic-lessons.md item 30; item 4's RPATH
> note is history too, since the fleet's own FFmpeg now lives at the packaging locations,
> where the loader finds its libraries with no RPATH at all (docs/11).

1. Jellyfin installed into the shared rootfs by `configs/rootfs/install-jellyfin.sh`,
   which both build paths share. **All three packages are pinned to 10.10.7** — upstream
   dropped 32-bit ARM for `jellyfin-server` at that version and the CuBox is a 32-bit
   Cortex-A9. Pinning only the metapackage silently installs a 12.1 web UI against a
   10.10.7 server. See docs/08-forensic-lessons.md item 30.
2. systemd unit `jellyfin.service` (managed by the package)
3. Per-device systemd override, delivered by the state export:
   ```
   /etc/systemd/system/jellyfin.service.d/override.conf
   ```
   Written by `scripts/03-build-state.sh`, restored at boot by `cubox-state-restore.service`.
   Because systemd caches unit configuration, `restore_etc()` ends with a `daemon-reload` —
   without it the file lands on disk and nothing ever reads it (docs/08-forensic-lessons.md item 27).
4. Custom FFmpeg built once, installed in the shared rootfs at
   `/usr/lib/jellyfin-ffmpeg-v4l2/`. It carries an RPATH, because nothing puts its `lib/`
   on the loader path and an `/etc/ld.so.conf.d` entry cannot work here (docs/08-forensic-lessons.md item 33).
5. Per-device config via `/etc/jellyfin/system.xml`, also delivered by the state export.
   That file and `/var/lib/jellyfin` are one artifact split across two restore paths and
   must ship together, or Jellyfin crash-loops on every boot (docs/08-forensic-lessons.md item 34).

## When Docker WOULD make sense

We're choosing bare-metal for THIS deployment. But Docker is the right call when:
- You need isolation between multiple services on the same host (e.g., Jellyfin + Plex + Sonarr)
- You're already running other containers
- You want image-based updates regardless of underlying OS
- You have a fleet with mixed hosts (x86, ARM, RPi)

For 2 dedicated CuBoxes running Jellyfin only, bare-metal wins. (As of 2026-09-25 they run
only the transcode worker; the bare-metal conclusion is unchanged.)

## Implementation simplification — settled against

An earlier revision proposed *not* installing Jellyfin in the shared rootfs, and putting it
in each per-device layer instead, so the two devices could run different Jellyfin versions.

**Rejected, and the reason is upstream rather than preference.** Jellyfin server is frozen
at **10.10.7** on this hardware: upstream dropped 32-bit ARM for `jellyfin-server` at that
version, and the CuBox i4Pro is an i.MX6 Quad — Cortex-A9, ARMv7, which cannot execute
arm64. Per-device versions would therefore buy nothing, today or later. Jellyfin is
identical across both boxes, so it belongs in the shared rootfs; only *state* is per-device.
See docs/08-forensic-lessons.md item 30.

## Package list — what actually ships

> **Retired 2026-09-25 — the Jellyfin packages below no longer ship.** The block is kept
> because it is the only written account of item 30's trap: on armhf, Jellyfin's repo still
> advertises the architecture while the server package has been dropped from it, so a plain
> `apt-get install jellyfin` fails outright and pinning only the metapackage silently pairs
> a 10.10.7 server with a 12.1 web UI. **The installer that pinned it was deleted
> 2026-10-09** — docs/08-forensic-lessons.md item 30 now states the finding itself rather
> than citing the file — and `06`'s sanity check asserts that *no* jellyfin-named path is
> present at all. The VPU FFmpeg is unaffected and still ships.

The shared rootfs is debootstrapped from `main` only, then Jellyfin was installed from the
Jellyfin repo by `configs/rootfs/install-jellyfin.sh`, which **both** build paths shared:

```bash
apt-get install -y --no-install-recommends \
    "jellyfin=${JELLYFIN_VERSION}" \
    "jellyfin-server=${JELLYFIN_VERSION}" \
    "jellyfin-web=${JELLYFIN_VERSION}"
```

**All three are pinned, and the pin is exact**, with `JELLYFIN_VERSION=10.10.7+deb12`. The
metapackage's dependency on `jellyfin-web` carries **no version**, so pinning the
metapackage alone installs a 12.1 web UI against a 10.10.7 server — cleanly, with
`apt-get install -s` exiting 0, and the mismatch only surfacing at runtime. The pin is
exact rather than `>=` deliberately: when upstream prunes 10.10.7, the build must **fail at
this line** rather than resolve to whatever is newest and ship another broken mix.

`jellyfin 10.10.7` depends on `jellyfin-ffmpeg7`, which *is* built for armhf, so the stock
FFmpeg arrives as a dependency rather than being installed separately. It is not what
Jellyfin runs — the VPU build is — so `install-jellyfin.sh` asserts its presence instead of
attempting to install it.

Provisioning additionally handles three things that are not packages:

- `systemd-timesyncd` — installed *and* enabled, but the clock only actually syncs because
  provisioning also creates `/var/lib/systemd` as a tmpfs mountpoint. The unit declares
  `StateDirectory=systemd/timesync`, and without a writable one it dies with
  `238/STATE_DIRECTORY` and the clock never leaves the clock-epoch floor.
- The i.MX6 VPU firmware blobs from `configs/firmware/`, at both paths the driver asks for.
- Masks (symlinks to `/dev/null`) for `logrotate`, `dpkg-db-backup` and `apt-daily-upgrade`.
  All three are Debian housekeeping that cannot work on a read-only root: there is nothing
  to rotate in a tmpfs `/var/log` discarded at reboot, nothing to back up in a dpkg database
  that can never change, and nothing to upgrade in a rootfs updated by rebuilding it.

## Verification

```bash
./scripts/05-verify-boot.sh          # both boxes
./scripts/05-verify-boot.sh cubox-1  # one
```

The count is per box and is **no longer equal across the fleet**: the offline-transcode block
is gated on whether a box is enrolled, so it contributes **4** checks on an enrolled box,
**3** within the first 15 minutes of a boot (the start-time arm legitimately has no verdict
yet), and **0** on a box with no worker. 41 is the measured base from before that block
existed, and the resulting **45 / 41 / 86** totals are now **measured rather than derived**:
the complete run of 2026-09-24 reports

```
Summary: 86/86 checks passed
  cubox-1 (192.0.2.66): UP
  cubox-2 (192.0.2.67): UP
```

exit 0, split 45 on cubox-1 (enrolled) and 41 on cubox-2 (not enrolled, so its transcode block
emits two `[info]` lines and no checks), with **zero `[FAIL]` and zero `[????]`**. That run is
the first complete one through the three-valued gate, and the arm-by-arm census in CLAUDE.md
item 62 matched it arm for arm. Non-zero exit on any failure **or on any
unanswerable check** — an `[????]` is not a pass (item 46/47).

Prefer it to ad-hoc checks: several of the obvious
manual checks pass on a broken box, and docs/08-forensic-lessons.md item 35 is the list of
the ones that do — a VPU that transcode nothing while `ffmpeg -encoders` reports the encoder.
