# PVR Project — Multi-CuBox i4Pro Deployment Plan

> **Paths are as-of-their-writing and are deliberately not rewritten.** The fleet moved to
> mainline FFmpeg 9 at the packaging locations on 2026-10-09 (was: the fork's 7.1.4 under
> `/usr/lib/jellyfin-ffmpeg-v4l2`) — see `docs/11-os-ffmpeg-upgrade.md`. Transcripts below
> record commands run against the old tree, including its prefix.
> `scripts/06-build-jellyfin.sh` was renamed `scripts/06-extend-rootfs-ffmpeg.sh` on
> 2026-10-09; the `06` number it is cited by is unchanged.

**Date:** 2026-09-17 (revision 2) · status revised 2026-09-24
**Note:** this document was the repository's `README.md` until 2026-10-07. It is
kept as the plan's own record; the current front door is `../README.md`.
**Status:** **Built and deployed.** Both CuBoxes are online and verified
(`./scripts/05-verify-boot.sh`). **The gate's size is no longer the same on both boxes, and the
old flat claim — "41 checks per box, 82 fleet-wide, so naming one box reports 41 — there are no
fleet-only checks" — is withdrawn.** The offline-transcode block is gated on whether a box is
enrolled, so it contributes **4** checks on an enrolled box, **3** within the first 15 minutes
of a boot (the start-time arm legitimately has no verdict yet), and **0** on a box with no
worker. **41 per box is the figure measured before that block existed**; the resulting
45 / 41 / 86 is **now measured, not derived** — the full post-fix gate run recorded 2026-09-24
reports **86/86, exit 0**, split 45 on cubox-1 and 41 on cubox-2, with **zero `[FAIL]` and zero
`[????]`**. That is the first complete run of the three-valued gate, and it is the one the count
claim was owed: `docs/07` carries the same correction. docs/08-forensic-lessons.md item 62 carries the arm-by-arm
census the derivation rested on, including which arms emit a check and which emit only `info`,
and the derivation matched the measurement arm for arm. The `41/41` and `82/82` figures predate
the gate being made three-valued; the one complete live run in between reports **40/41** on
cubox-1, and its single `[FAIL]` was the clock check being wrong about a box whose clock was
correct to within 1 s — that defect is fixed, see docs/08-forensic-lessons.md item 47. Everything
from "Historical design record" down is retained as the original plan, not as a description
of what was built.

> **The bare-metal Jellyfin server was retired on 2026-09-25.** Transcoded content is
> served by the **containerized Jellyfin on Storage-NAS** — an x86 Docker container on
> macvlan `192.0.2.53`. The two CuBox i4Pro nodes are now **offline batch transcode
> appliances and nothing else**: `configs/transcode/worker.sh` is what they run.
> Why: live transcoding on these boards is not viable — measured, the VPU transcodes
> exactly **one** 1080p stream, at **0.30× realtime** with the `yadif` deinterlace that
> this library's 1080i sources force (**58% of the cost**), and copying the video
> instead runs at **1.36×**. Two nodes could not serve a household as Jellyfin servers.
>
> **What did NOT go: the VPU FFmpeg at `/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg`** and
> its `ffprobe`. It is named after Jellyfin, but the transcode worker is now its only
> caller and it is the fleet's whole reason for existing. It is built by
> `configs/rootfs/build-ffmpeg.sh`. Never describe it as removed, and never delete it.
> Gone with the server: `/var/lib/jellyfin`, `/var/cache/jellyfin`, `/var/log/jellyfin`
> and their three tmpfs `fstab` lines, and `/etc/jellyfin` as state. `configs/rootfs/install-jellyfin.sh`
> is retired but kept in the repo as the record of item 30's trap.

> **A note on that gate.** It is now three-valued, because a transient ssh failure used to be
> reported as a content failure *of the box* — `[FAIL] /var/lib/jellyfin is not tmpfs` against
> a mount that was active and correct throughout. A check that could not be run now reports
> `[????]` and makes the run exit non-zero as INCOMPLETE — never as a pass, never as a FAIL.
> So: **`[FAIL]` is real; `[????]` means re-run.** See docs/08-forensic-lessons.md item 46.
>
> **The shared-layer block (T2) is gated on `/mnt/shared` existing, so it contributes ZERO
> checks on the pre-migration image — the 45 / 41 figures above are unaffected by it.** It is
> gated deliberately rather than for tidiness: an unconditional block here would fire
> identically on a correctly configured pre-migration box and a broken one, and a check that
> says the same thing either way trains the operator to walk past it. Once the image carries
> `/mnt/shared` it adds up to six checks per box (the live-fstab line, the mount, the unit
> result, applied-vs-current, the T2/T3 disjointness assertion, and `worker.sh` against the
> repo). **Those six have not been counted on a live box yet** — do not fold them into the
> totals until a run has measured them.
>
> **And run it caffeinated if the Mac is on battery.** A separate stall — a run that stopped
> advancing and never returned — was written up as an ssh fault and then traced to this Mac
> going through ~90 minutes of Sleep/DarkWake cycles on 16% battery. `sleep 600` timers from
> that window were still alive and reporting `01:46:34` elapsed, which is the cheap tell: **a
> short `sleep` showing a long `etime` means the machine slept, and every elapsed time is then
> unreliable.** A machine sleep is not something the gate's own deadline can bound, so long
> fleet operations belong inside `caffeinate`. Item 46 has the measurement.

**Target engineer:** Claude (swe-bench)

> **These boxes cannot live-transcode their own recordings, and that is measured, not
> suspected.** Measured 2026-09-22 against a real 1080i recording: Jellyfin's transcode runs
> at **0.30× realtime on 348 CPU-seconds per 30 s of video** — the "CPU above 300%" the
> operator saw. **58% of that is the software deinterlace (`yadif`)**, which is present on
> every playback because the entire library is DVB 1080i (`field_order=tt`). The VPU is
> working and only does the final encode. Even with the deinterlace removed it is 0.73× —
> still below realtime. **Copying the video and transcoding only the audio runs at 1.36× on
> 24 CPU-seconds, a 15× reduction** — so the answer is to stop transcoding, not to speed it
> up. Direct play is cheap and is what these boxes are for. A second concurrent transcode
> also fails outright at setup (`VIDIOC_STREAMON failed`, ENOMEM against the CMA pool).
> Details in the Risk Assessment, `docs/04-jellyfin-arm-config.md` Tests 4–5, and CLAUDE.md
> items 39 and 41.

> **So the fleet's forward role is the offline batch transcode cluster** — pre-deinterlace
> the library once, in batch, and let Jellyfin direct-play it from then on. The identical
> pipeline runs at **~0.33× realtime** when it is not under a per-playback deadline, so ~3×
> the material's duration buys a permanent 15× CPU reduction on every viewing. That is what
> offloads the Storage-NAS Celeron. Originals are never touched; the output lands in a
> separate tree and repointing Jellyfin is the operator's manual step. Live transcode is
> retired as a goal. Build plan and measurements: docs/08-forensic-lessons.md items 49 and 52. For
> current status read the note at the top of this file, NOT the Success Criteria checklist
> below it — that checklist sits inside the historical record and is annotated in place.

---

## Executive Summary

Deploy **two SolidRun CuBox i4Pro** nodes as dedicated Jellyfin servers using i.MX6 VPU H.264 hardware acceleration. Replace software-based transcoding currently running on the Intel Celeron J1900 (Storage .52).

> **What was built is not this.** As of 2026-09-25 the nodes are **offline batch transcode appliances** running `configs/transcode/worker.sh`; the Jellyfin server was removed and the containerized Jellyfin on Storage-NAS (`.53`) serves the transcoded tree. The VPU FFmpeg stays. See the retirement note at the top.

**Boot strategy — four tiers: boot card, shared image, shared dynamic layer, per-device state.**
The purpose of naming them is that **every new fact has one obvious home, and the cost of
changing it is decided by which home that is** — so a change that should be cheap is never
made expensive by landing in the wrong tier.

| Tier | Where | Change costs |
|---|---|---|
| **T0** SD card | uBoot + `boot-<id>.scr` only: server/device IP, `cubox.id`, `nfsroot=`, `cma=256M` | reflash that card |
| **T1** shared image | `/cubpxe/nfsroot`, NFS **ro** — kernel, modules, firmware, base OS, the initramfs **and the `/etc` seed**, FFmpeg, mountpoint dirs, the applier | rebuild → `02 --deploy` → `02` → reboot |
| **T2** shared dynamic | `/cubpxe/shared`, NFS **rw** at `/mnt/shared` — fleet-identical units, drop-ins, scripts, config, app trees | author + activate. **No rebuild, no reboot** |
| **T3** per-device | `/cubpxe/state/cubox-N` at `/mnt/state` — identity, ssh host keys, `/etc/fstab`, transcode config and ledger | edit on the NAS + restore, or reboot |

Ask three questions in order; the first `yes` decides:

1. **Does it change what happens before `/etc` exists, or the machinery by which anything
   else arrives?** → **T1** (or **T0** if it is only a boot parameter).
2. **Is it identical on every box?** → **T2**.
3. **Is it different per box, or written by a box?** → **T3**.

`no` to all three means it is not fleet content — it belongs in `scripts/` as a diagnostic.

- Writability comes from **tmpfs mounts placed by the boot hook** over `/etc` (seeded from a
  cpio archive the rootfs carries), `/tmp`, `/var/tmp`, `/var/log` and `/build`
- **T2 and T3 are disjoint by contract** — they may never name the same relative path, and
  `cubox-shared-apply` refuses a generation that collides with `/mnt/state/etc/`. Precedence
  between two mounts that cannot be ordered is not makeable-reliable; disjointness is
  (docs/08-forensic-lessons.md item 78)
- Updating one rootfs updates all CuBoxes; so does activating one T2 generation. Per-device
  state stays isolated

Full model, the five rules and the three traps: **docs/06-multi-cubox-architecture.md**.

**There is no overlayfs, and adding one back is a regression.** An overlay over an NFSv3
lower makes *every* non-root read fail with `EOPNOTSUPP` (95) — Jellyfin could not read its
own binary and `apt` could not use its `_apt` sandbox. docs/08-forensic-lessons.md item 22 has the measurements.

**Architecture decision — bare-metal, NOT Docker:**
- Jellyfin installed natively on the CuBox via apt, systemd-managed, no Docker daemon
- **Pinned to 10.10.7** — upstream dropped 32-bit ARM for `jellyfin-server` at 10.10.7, and
  the CuBox i4Pro is a 32-bit Cortex-A9 that cannot execute arm64. This is a hardware
  ceiling, not a build problem; the metapackage, server and web packages must be pinned
  together or apt silently installs a mismatched server/web pair. docs/08-forensic-lessons.md item 30.
- Saves ~150MB RAM (critical on 2GB device), ~500MB disk, ~5s boot time
- Jellyfin forbids an NFS data directory regardless (Docker or not), so tmpfs is required
  either way — Docker would buy nothing while costing RAM

> **Retired 2026-09-25 — there is no Jellyfin server on the CuBox any more.** The
> reasoning above is kept because the fleet is still bare-metal and still has no Docker
> daemon; what changed is that the only thing running on it is the transcode worker. The
> NFS data-directory restriction it names is upstream's and is still real, but it has no
> subject here any more.

**Network target (chosen to avoid collision with existing LAN):**

Allocated IP range in the environment:
```
192.0.2.10 tailscale              192.0.2.55 (other host, reserved)
192.0.2.20 mediamtx               192.0.2.56 ollama
192.0.2.49 storage (docker svcs)  192.0.2.57 openclaw
192.0.2.50 storage (ssh/smb)      192.0.2.58 nginx (reserved)
192.0.2.52 tvheadend              192.0.2.59 nginx-proxy-manager
192.0.2.53 jellyfin               192.0.2.60 backup (QNAP)
192.0.2.54 (other host)          192.0.2.61 scrypted
192.0.2.64 NOT AVAILABLE (macvlan DHCP pool start: 192.0.2.64/27)
                                    192.0.2.70 tvhproxy
                                    192.0.2.62 bedrock-connect
                                    192.0.2.63 homeassistant
```

Macvlan DHCP pool is `192.0.2.64/27` (covers .64-.95). Anything ≥.64 can be auto-assigned to future containers.

**Chosen CuBox IPs:**
- **CuBox-1: 192.0.2.66** (below scrypted/bedrock-connect, above DHCP pool)
- **CuBox-2: 192.0.2.67** (sequential for clarity)

Both are **inside** the macvlan pool's address range but are reserved statically with manual
NFS exports, so Docker must not auto-assign them. (An earlier revision of this document said
they were outside the pool; they are not — `IPRange=192.0.2.64/27` covers `.64-.95`.)

**Topology:**
```
┌─────────────────────────────────────────────────────────────────┐
│  Backup-NAS .60 (TFTP + NFS host)                              │
│                                                                 │
│  /share/HDA_DATA/cubpxe/          ← the NFS export              │
│  ├── nfsroot/                  ← shared, RO Debian rootfs       │
│  ├── nfsroot.old/               ← rollback target, from a swap  │
│  ├── state/                                                   │
│  │   ├── cubox-1/               ← per-device persistence (RW)   │
│  │   └── cubox-2/               ← per-device persistence (RW)   │
│  └── images/                   ← backups                        │
│                                                                 │
│  /share/HDA_DATA/Public/cubpxe-boot/   ← TFTP root              │
│  ├── zImage   ├── initrd.img   └── imx6q-cubox-i.dtb            │
└──────────────────────────┬──────────────────────────────────────┘
                           │ TFTP (boot) + NFS (root, state)
                           │
        ┌──────────────────┴──────────────────┐
        ▼                                     ▼
   ┌─────────────────────────┐    ┌─────────────────────────┐
   │  CuBox-1 (.66)          │    │  CuBox-2 (.67)          │
   │  ┌──────────────────┐   │    │  ┌──────────────────┐   │
   │  │ SD: SPL+uBoot+.scr│  │    │  │ SD: SPL+uBoot+.scr│  │
   │  │ /: NFS rootfs RO  │   │    │  │ /: NFS rootfs RO  │   │
   │  │ /etc,/tmp,...tmpfs│   │    │  │ /etc,/tmp,...tmpfs│   │
   │  │ /mnt/state NFS RW │   │    │  │ /mnt/state NFS RW │   │
   │  │ transcode worker  │   │    │  │ transcode worker  │   │
   │  │ VPU ffmpeg (v4l2) │   │    │  │ VPU ffmpeg (v4l2) │   │
   │  └──────────────────┘   │    │  └──────────────────┘   │
   └──────────┬──────────────┘    └──────────┬──────────────┘
              │                                 │
              │ recordings ro  /  transcoded rw │
              └────────────────┬────────────────┘
                               │
                               ▼
                      ┌─────────────────────┐
                      │  Storage-NAS .50    │
                      │  TVH + recordings   │
                      │  Celeron J1900      │
                      └─────────────────────┘
```

---

## Where to start (current)

**The scripts in `scripts/` are authoritative. The phase walkthroughs below are
the original design record and in places describe approaches that were
abandoned** — HTTP boot via thttpd, Docker on the CuBox, per-device overlay
trees, and uBoot from the SolidRun tree. None of those are current. Where this
document and the scripts disagree, the scripts are right.

The actual flow, in order:

```bash
# One-time, before anything else: tell the scripts where your network is.
# Every address and NAS path is a parameter of a deployment, not part of the
# design, so nothing in the tree carries one and there are no defaults -- a
# default would have to name *some* host, and a box that netboots the wrong
# server does not come up at all. Each script stops and says which key is
# missing rather than guessing.
cp .env.example .env
$EDITOR .env

# One-time, on Backup-NAS
./scripts/02-prepare-pxe.sh

# Bootstrap rootfs, built on the Mac under qemu. Needed once, to get a CuBox
# far enough up to build its own.
./scripts/01-build-rootfs.sh
./scripts/02-prepare-pxe.sh --deploy
./scripts/04-flash-cubox.sh cubox-1 --builder
# ... insert the card, netboot cubox-1 ...
./scripts/05-verify-boot.sh cubox-1

# Everything after that is built NATIVELY on the device, which is far faster
# and has none of qemu's silent failure modes.
./scripts/07-build-native.sh cubox-1
./scripts/08-publish-rootfs.sh cubox-1
./scripts/05-verify-boot.sh cubox-1
```

`06-build-jellyfin.sh` does the same job as `07` but emulated on the Mac. It is
the fallback for when no CuBox is up, not the normal route. **Its filename is historical**
— what it adds is the VPU FFmpeg, not Jellyfin, since the server was dropped on
2026-09-25; the name is kept because it is cited across the repo.

See `CLAUDE.md` for the build-path comparison and the three silent qemu traps
that the emulated path has to work around.

---

## Hardware Inventory

| Device | IP | Role | Specs |
|--------|----|----|-------|
| CuBox-1 i4Pro | 192.0.2.66 | Offline batch transcode (VPU) | i.MX6 Quad 4×1GHz, 2GB RAM, VPU H.264 HW |
| CuBox-2 i4Pro | 192.0.2.67 | Offline batch transcode (VPU) | Same hardware |
| Storage-NAS (Celeron J1900) | 192.0.2.50 | SSH/coordination | Intel Celeron, Docker host |
| Storage-NAS (Celeron J1900) | 192.0.2.52 | TVH + postproc | Intel Celeron J1900, Docker host |
| Storage-NAS (Celeron J1900) | 192.0.2.53 | **Jellyfin (containerized, x86)** — serves the transcoded tree | macvlan container on the .52 host |
| Backup-NAS (QNAP TS-119P II) | 192.0.2.60 | PXE/NFS host | ARM, 108GB free, no Docker |
| Mac (operator) | 192.0.2.164 | Build host, SSH | macOS |

**SSH access:** All NASes share the same admin key as Storage (.50).

---

## Historical design record — Phases 0-8 below

> **Everything from here to the end of the document is the ORIGINAL PLAN, kept as
> a record of how the design was reasoned about. It is not a description of what
> was built.** Several of its central choices were later abandoned after
> measurement, and its code blocks must not be copied.
>
> Specifically, the walkthroughs below describe: **overlayfs over NFS** (removed —
> it broke every non-root read, docs/08-forensic-lessons.md item 22), **HTTP boot via thttpd**
> (abandoned; TFTP is used, and the only thttpd on Backup-NAS is bound to
> localhost), **per-device NFS overlay directories** (replaced by the state
> export), **`mount --move` and `switch_root` in the initramfs** (removed; the
> root is never moved), and **script names that do not exist** — there is no
> `03-build-overlay.sh` and no `06-build-ffmpeg-v4l2.sh`.
>
> **The authoritative sources are the scripts themselves, plus CLAUDE.md.** For
> the current architecture read `docs/02-storage-nfs-design.md` and
> `docs/06-multi-cubox-architecture.md`; both have been rewritten to match what is
> deployed. Where this record and the scripts disagree, **the scripts are right.**

---

## Phase 0: Documentation Map

*(As originally written. The current file inventory is in CLAUDE.md under
"Repository Structure", which lists the scripts that actually exist.)*

Documents Claude needs as input:

- `docs/00-network-baseline.md` — current NAS state (output of `ip a`, `df -h`).
  **NOT IN THE PUBLISHED TREE** — it is an inventory of one particular network, so
  it is untracked and gitignored (see `.gitignore`). It still exists in a working
  copy, which is where the operator reads and updates it.
- `docs/01-target-cubox-specs.md` — CuBox i.MX6 hardware reference
- `docs/02-storage-nfs-design.md` — NFS layout *(now rewritten: shared rootfs +
  tmpfs writable layers + per-device state)*
- `docs/03-pxe-boot-design.md` — DHCP/TFTP/HTTP/NFS boot flow
- `docs/04-jellyfin-arm-config.md` — bare-metal systemd service + FFmpeg build
- `docs/05-troubleshooting.md` — failure modes and recovery
- `docs/06-multi-cubox-architecture.md` — multi-node architecture *(now rewritten)*
- `docs/07-bare-metal-vs-docker-decision.md` — decision rationale

Configs:
- `configs/exports` — NFS export reference (documentation, not installed)
- `configs/cubox-boot.cmd` — uBoot boot script template (`@PLACEHOLDER@` form)
- `configs/initramfs/` — initramfs config: the boot hook and module list
- `configs/rootfs/` — chroot provisioning scripts
- `configs/state/` — the per-device persistence machinery

Scripts:
- `scripts/01-build-rootfs.sh` — build the shared rootfs (Docker + qemu, fallback)
- `scripts/02-prepare-pxe.sh` — configure Backup-NAS NFS/TFTP (`--deploy`, `--status`)
- `scripts/03-build-state.sh` — build the per-device state export
- `scripts/04-flash-cubox.sh` — flash the MicroSD with uBoot + boot.scr
- `scripts/05-verify-boot.sh` — verify a CuBox booted correctly
- `scripts/06-build-jellyfin.sh` — add Jellyfin + VPU FFmpeg (emulated, fallback)
- `scripts/07-build-native.sh` — build the rootfs natively on a CuBox (preferred)
- `scripts/08-publish-rootfs.sh` — publish the native build to Backup-NAS
- `scripts/09-vpu-bench.sh` — **diagnostic, runs on a CuBox** — re-measure VPU transcode
  throughput and concurrency. Not part of the deployment flow; it exists because the numbers
  that decide this fleet's usefulness were taken with a harness in `/tmp`, which is tmpfs and
  did not survive a reboot. See `docs/04` Test 4.

---

## Phase 1: Prepare Backup-NAS as PXE/NFS Host

### 1.1 Enable NFS

QNAP uses `setcfg` to toggle services.

```bash
ssh admin@192.0.2.60
setcfg NFS Enable TRUE
setcfg NFS Enable_V4 TRUE
/etc/init.d/nfs start
showmount -e localhost
```

### 1.2 Create directory structure

```bash
ssh admin@192.0.2.60
mkdir -p /share/HDA_DATA/cubpxe/{nfsroot,tftp/cubox,overlays/cubox-1,overlays/cubox-2,images}
```

### 1.3 Write /etc/exports

```
# Shared, read-only rootfs
/share/HDA_DATA/cubpxe/nfsroot       192.0.2.0/24(ro,sync,no_subtree_check,no_root_squash)

# Per-device read-write overlays (one per CuBox)
/share/HDA_DATA/cubpxe/overlays/cubox-1 → 192.0.2.66(rw,sync,no_subtree_check,no_root_squash,anonuid=0,anongid=0)
/share/HDA_DATA/cubpxe/overlays/cubox-2 (192.0.2.67)(rw,sync,no_subtree_check,no_root_squash,anonuid=0,anongid=0)

# Backups
/share/HDA_DATA/cubpxe/images        192.0.2.0/24(rw,sync,no_subtree_check,no_root_squash)
```

Reload:
```bash
exportfs -arv
showmount -e localhost
```

### 1.4 TFTP boot (opentftpd) — RETIRED STEP

> **This was "HTTP boot (thttpd)" and the mechanism it described does not exist
> on Backup-NAS.** Ports 80/8080/8081 are QTS Apache; the only `thttpd` is bound
> to loopback. The boot transport is **TFTP**, served by QTS's own opentftpd,
> which `./scripts/02-prepare-pxe.sh` configures through QTS's own mechanism
> (opentftpd's "Root Folder" must name an SMB *share*, not a directory).
>
> There is nothing to do by hand here — this is what `02` does. It is kept as a
> numbered step because the plan is read in order and a missing step reads as an
> oversight.

### 1.5 Verify from Mac

```bash
./scripts/02-prepare-pxe.sh          # reports opentftpd state and what is served
ssh admin@192.0.2.60 'ps 2>/dev/null | grep -i opentftpd | grep -v grep'
ssh admin@192.0.2.50 'showmount -e 192.0.2.60'
```

**Do not use `curl` to measure TFTP here.** curl's TFTP client understates this
server by roughly 12×; reading the boot's cost off it inflated an 11-second boot
to 74 seconds and nearly caused a needless reflash (docs/08-forensic-lessons.md
item 48).

---

## Phase 2: Build Shared Rootfs (one-time)

### 2.1 debootstrap Debian 12 armhf on Mac via Docker

```bash
docker run --rm --privileged \
  -v ~/cubpxe-build:/build \
  debian:bookworm \
  bash -c '
    apt update && apt install -y debootstrap qemu-user-static binfmt-support
    debootstrap --arch armhf --foreign bookworm /build/rootfs http://deb.debian.org/debian
    cp /usr/bin/qemu-arm-static /build/rootfs/usr/bin/
    chroot /build/rootfs /usr/bin/qemu-arm-static /debootstrap/debootstrap --second-stage
  '
```

### 2.2 Customize rootfs (shared, no per-device state)

```bash
docker run --rm --privileged \
  -v ~/cubpxe-build:/build \
  -v ~/.ssh/id_rsa.pub:/build/mac_id_rsa.pub:ro \
  debian:bookworm \
  bash -c "
    mount --bind /dev /build/rootfs/dev
    mount --bind /proc /build/rootfs/proc
    mount --bind /sys /build/rootfs/sys
    chroot /build/rootfs /usr/bin/qemu-arm-static /bin/bash <<'CHROOT'
set -e
apt update
apt install -y --no-install-recommends \
    linux-image-armmp \
    initramfs-tools \
    nfs-common \
    net-tools \
    iproute2 \
    openssh-server \
    ca-certificates \
    curl \
    wget \
    unattended-upgrades \
    dbus \
    kmod \
    systemd-sysv \
    nfs-utils \
    overlayroot

# Note: NO docker, NO jellyfin here — both installed per-device in overlay

# SSH key (shared across all devices)
mkdir -p /root/.ssh
cp /build/mac_id_rsa.pub /root/.ssh/authorized_keys
chmod 600 /root/.ssh/authorized_keys
chmod 700 /root/.ssh

sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config
sed -i 's/^#*PermitRootLogin.*/PermitRootLogin prohibit-password/' /etc/ssh/sshd_config

# VPU modules autoload
mkdir -p /etc/modules-load.d
cat > /etc/modules-load.d/cubox-vpu.conf <<EOF
v4l2_mem2mem
imx_vpu
galcore
EOF

# Serial console
mkdir -p /etc/systemd/system/getty@ttymxc0.service.d
cat > /etc/systemd/system/getty@ttymxc0.service.d/override.conf <<EOF
[Service]
ExecStart=
ExecStart=-/sbin/agetty -L 115200 ttymxc0 \$TERM
EOF
systemctl enable getty@ttymxc0.service

# initramfs will regenerate in next phase
CHROOT
"
```

### 2.3 Configure initramfs for NFS + overlay root

The initramfs must:
1. Bring up network (DHCP or static)
2. Mount shared rootfs via NFS
3. Mount per-device overlay on top
4. switch_root into the union

```bash
cat > /build/rootfs/etc/initramfs-tools/initramfs.conf <<EOF
MODULES=netboot
BOOT=nfs
NFSROOT=auto
DEVICE=
FSTYPE=auto
ROOT=/dev/nfs
ROOTFLAGS=
EOF

cat >> /build/rootfs/etc/initramfs-tools/modules <<EOF
nfs
nfsv3
sunrpc
af_packet
EOF

# Custom init script for overlay-over-NFS
cat > /build/rootfs/etc/initramfs-tools/hooks/cubox-overlay <<'HOOK'
#!/bin/sh
set -e
PREREQ=""
prereqs() { echo "$PREREQ"; }
case "$1" in
    prereqs) prereqs; exit 0 ;;
esac

. /usr/share/initramfs-tools/hook-functions

# Embed overlay helper into initramfs
copy_exec /bin/mount /bin/mount
copy_exec /sbin/ifup /sbin/ifup
copy_exec /sbin/ip /sbin/ip
copy_exec /sbin/dhclient /sbin/dhclient 2>/dev/null || true
copy_exec /usr/sbin/ethtool /usr/sbin/ethtool 2>/dev/null || true
HOOK
chmod +x /build/rootfs/etc/initramfs-tools/hooks/cubox-overlay
```

Replace `/usr/share/initramfs-tools/scripts/nfs-top` with custom logic (or use a bootscript):

```bash
cat > /build/rootfs/etc/initramfs-tools/scripts/local-bottom/cubox-overlay <<'BOTTOM'
#!/bin/sh
PREREQ=""
prereqs() { echo "$PREREQ"; }
case "$1" in prereqs) prereqs; exit 0 ;; esac

# Determine which CuBox we are by IP (or MAC passed via cmdline)
# Kernel cmdline includes: cubox.id=cubox-1
for x in $(cat /proc/cmdline); do
    case "$x" in
        cubox.id=*) CUBOX_ID="${x#cubox.id=}" ;;
    esac
done

if [ -z "$CUBOX_ID" ]; then
    echo "ERROR: cubox.id not in kernel cmdline"; exit 1
fi

OVERLAY_NFS="${NFS_SERVER}:/share/HDA_DATA/cubpxe/overlays/${CUBOX_ID}"

mkdir -p /overlay/upper /overlay/work /overlay/merged
mount -t nfs -o vers=3,tcp "${OVERLAY_NFS}" /overlay/upper

mount -t tmpfs tmpfs /overlay/work
mount -t overlay overlay \
    -o lowerdir=/rootfs,upperdir=/overlay/upper,workdir=/overlay/work \
    /overlay/merged

# Move mounts into merged root
mount --move /dev     /overlay/merged/dev
mount --move /proc    /overlay/merged/proc
mount --move /sys     /overlay/merged/sys
mount --move /overlay /overlay/merged/overlay

# Switch root
exec switch_root /overlay/merged /sbin/init
BOTTOM
chmod +x /build/rootfs/etc/initramfs-tools/scripts/local-bottom/cubox-overlay
```

### 2.4 Regenerate initramfs

`/bin/sh` is named explicitly and the mode is `-c`, not `-u`. Both matter: under
qemu + binfmt a script shebang cannot exec its interpreter from inside the
chroot and fails with no output at all, and `-u -k all` walks the initramfs
files that already exist — so on an empty `/boot` it prints nothing, exits 0 and
creates nothing. `-c` creates.

```bash
docker run --rm --privileged \
  -v ~/cubpxe-build:/build \
  debian:bookworm \
  bash -c "
    chroot /build/rootfs /usr/bin/qemu-arm-static \
      /bin/sh /usr/sbin/update-initramfs -c -k all
  "
```

### 2.5 Package and transfer

```bash
cd ~/cubpxe-build
tar czf cubox-rootfs-bookworm-armhf.tar.gz -C rootfs .
scp cubox-rootfs-bookworm-armhf.tar.gz admin@192.0.2.60:/share/HDA_DATA/cubpxe/

ssh admin@192.0.2.60 "
  cd /share/HDA_DATA/cubpxe
  tar xzf cubox-rootfs-bookworm-armhf.tar.gz -C nfsroot/
  # Copy kernel + initrd + DTB to tftp dir
  cp nfsroot/boot/vmlinuz-* tftp/cubox/zImage
  cp nfsroot/boot/initrd.img-* tftp/cubox/initrd.img
  cp \$(find nfsroot/boot/dtb* -name 'imx6q-cubox-i*.dtb' | head -1) tftp/cubox/
  ls -la tftp/cubox/
"
```

---

## Phase 3: Build Per-Device State — RETIRED NAME, RETIRED MECHANISM

> **There is no overlay, and adding one back is a regression.** Overlayfs over an
> NFSv3 lower makes *every* non-root read fail with `EOPNOTSUPP` (95) — item 22
> has the measurement matrix. What this phase builds is the **per-device state
> export** (T3), and it is built by `./scripts/03-build-state.sh cubox-N <IP>`.
>
> **Every bullet below is also wrong about its tier**, which is the reason this
> banner is long. `/etc/fstab` is T3 and is delivered *whole* — so editing the
> image's copy is a silent no-op (item 79). The identity files are T3. The
> worker's unit and script are **not** T3 any more: they are T2, fleet-owned, and
> `03-build-state.sh` now deletes them from the export rather than writing them
> (item 69 — "stop delivering" is not "is not present"). And there is no
> `jellyfin.service` to override: the bare-metal server was retired 2026-09-25.
>
> The four tiers and the three questions that place a change are in
> docs/06-multi-cubox-architecture.md.

The state export holds:
- `/etc/hostname`, `/etc/hosts` — T3, must differ
- `/etc/network/interfaces` — T3, must differ
- `/etc/fstab` — **T3, delivered whole**; wins over the image every boot
- SSH host keys, `authorized_keys.d/` — T3; the *mechanism* is T1
- transcode `config`, ledger, shard, queue position — T3

### 3.1 Bootstrap overlay for cubox-1

```bash
ssh admin@192.0.2.60 "
  set -e
  OV=/share/HDA_DATA/cubpxe/overlays/cubox-1
  mkdir -p \$OV/{etc,var/lib,root,opt,home}
  
  # Hostname
  echo cubox-1 > \$OV/etc/hostname
  
  # Static network (with DHCP fallback)
  cat > \$OV/etc/network/interfaces <<EOF
auto lo
iface lo inet loopback

allow-hotplug eth0
iface eth0 inet static
    address 192.0.2.66
    netmask 255.255.255.0
    gateway 192.0.2.1
    dns-nameservers 192.0.2.1 8.8.8.8
EOF
  
  # Recordings mount
  cat > \$OV/etc/fstab <<EOF
# Recordings from Storage-NAS (.52)
192.0.2.52:/share/Container/data/media/recordings /mnt/recordings nfs vers=3,tcp,ro,nolock,x-systemd.automount,x-systemd.requires=network-online.target 0 0

# Persistent Jellyfin state (on tmpfs is OK; nfs is forbidden by Jellyfin)
tmpfs /var/lib/jellyfin tmpfs defaults,nosuid,nodev,size=512M,x-systemd.requires=local-fs.target 0 0
tmpfs /var/log/jellyfin tmpfs defaults,nosuid,nodev,size=64M 0 0
EOF
"
```

### 3.2 Bootstrap overlay for cubox-2

Same as 3.1 but:
- hostname: `cubox-2`
- IP: `192.0.2.67`

### 3.3 Install Jellyfin on each overlay

**Critical:** Jellyfin cannot install in read-only rootfs. We install it in shared rootfs (read-only) but allow per-device overrides.

Actually, simpler approach: install jellyfin once into the shared rootfs (which makes them identical), then per-device state lives in overlay:

```bash
# On shared rootfs (one-time)
ssh admin@192.0.2.60
chroot /share/HDA_DATA/cubpxe/nfsroot /bin/bash <<'EOF'
apt update
# Install Jellyfin repo
curl -fsSL https://repo.jellyfin.org/jellyfin_team.gpg.key | gpg --dearmor -o /etc/apt/keyrings/jellyfin.gpg
cat > /etc/apt/sources.list.d/jellyfin.sources <<EOF
Types: deb
URIs: https://repo.jellyfin.org/debian
Suites: bookworm
Components: main
Architectures: armhf
Signed-By: /etc/apt/keyrings/jellyfin.gpg
EOF
apt update
apt install -y jellyfin jellyfin-ffmpeg7

# Verify
which jellyfin ffmpeg
ffmpeg -version | head -1
EOF
```

### 3.4 Per-device systemd overrides

Each overlay gets its own systemd service override:

```bash
ssh admin@192.0.2.60 "
  OV=/share/HDA_DATA/cubpxe/overlays/cubox-1
  mkdir -p \$OV/etc/systemd/system/jellyfin.service.d
  
  cat > \$OV/etc/systemd/system/jellyfin.service.d/override.conf <<'EOF'
[Service]
Environment=\"JELLYFIN_DATA_DIR=/var/lib/jellyfin/cubox-1\"
Environment=\"JELLYFIN_CACHE_DIR=/var/cache/jellyfin/cubox-1\"
Environment=\"JELLYFIN_CONFIG_DIR=/etc/jellyfin/cubox-1\"
Environment=\"JELLYFIN_LOG_DIR=/var/log/jellyfin\"
EOF
"
```

---

## Phase 4: Build FFmpeg with i.MX6 VPU Support

The shipped `jellyfin-ffmpeg7` package does NOT include `--enable-v4l2-m2m`. We need a custom build.

### 4.1 Install build dependencies (in shared rootfs)

```bash
chroot /share/HDA_DATA/cubpxe/nfsroot /bin/bash <<'EOF'
apt install -y --no-install-recommends \
    build-essential cmake yasm nasm pkg-config \
    libx264-dev libx265-dev libvpx-dev libfdk-aac-dev \
    libmp3lame-dev libopus-dev libvorbis-dev \
    libssl-dev libxml2-dev libbluray-dev libass-dev \
    libfreetype6-dev libfontconfig1-dev \
    libgnutls28-dev libdrm-dev \
    libv4l-dev libv4l2-dev v4l-utils \
    libpulse-dev libsdl2-dev \
    python3-docutils pandoc \
    git
EOF
```

### 4.2 Clone and patch FFmpeg

```bash
chroot /share/HDA_DATA/cubpxe/nfsroot /bin/bash <<'EOF'
cd /usr/src
# Use nyanmisaka's fork which has i.MX6 patches merged
git clone https://github.com/nyanmisaka/jellyfin-ffmpeg-dev.git
cd jellyfin-ffmpeg-dev
git checkout release/7.1  # or latest release tag

# Apply i.MX6 VPU patches if not already present
# (Check the fork's branch list for 'i.MX6' or 'cubox' branches)

./configure \
    --prefix=/usr/lib/jellyfin-ffmpeg-v4l2 \
    --enable-v4l2-m2m \
    --enable-v4l2-request \
    --enable-libdrm \
    --enable-rkmpp \
    --enable-version3 \
    --enable-gpl \
    --enable-nonfree \
    --disable-doc \
    --enable-shared \
    --enable-libx264 \
    --enable-libx265 \
    --enable-libfdk-aac \
    --enable-libmp3lame \
    --enable-libopus \
    --enable-libvpx \
    --enable-libbluray \
    --enable-libass \
    --enable-libfreetype \
    --enable-libfontconfig \
    --enable-libxml2 \
    --enable-gnutls

make -j$(nproc)
make install

# Verify
ls /usr/lib/jellyfin-ffmpeg-v4l2/lib/libavcodec.so*
/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg -encoders 2>&1 | grep -i v4l2
# Expected: h264_v4l2m2m
EOF
```

### 4.3 Wire custom FFmpeg into Jellyfin

Jellyfin uses FFmpeg path from `/etc/jellyfin/system.xml` or via Web UI:
- Web UI: Dashboard → Playback → Transcoding → FFmpeg path
- File: `/etc/jellyfin/system.xml` → `<FFmpegPath>`

Per-device in overlay:
```bash
ssh admin@192.0.2.60 "
  echo '<FFmpegPath>/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg</FFmpegPath>' \\
    >> /share/HDA_DATA/cubpxe/overlays/cubox-1/etc/jellyfin/system.xml
"
```

---

## Phase 5: Flash CuBox SD Cards

### 5.1 Compile per-device boot.cmd

> **This section showed an HTTP boot script with the real filesystem path in
> `nfsroot=`; both are wrong and both fail silently.** `load http` is not a uBoot
> command, and the real path form resolves only under NFSv2, so under `vers=3` it
> mounts the export **root** with `rc=0`. The authoritative script is
> `configs/cubox-boot.cmd`, with the measurement in its header; `04-flash-cubox.sh`
> substitutes the placeholders and compiles it.

This is **T0** content — the only thing on the SD card besides uBoot. There is no
per-device `boot.cmd` checked in; each device's `.scr` is generated:

```bash
# What it does, not what to run by hand:
#   configs/cubox-boot.cmd  (@PLACEHOLDER@ substituted per device)
#     serverip 192.0.2.60 / ipaddr 192.0.2.66 / cubox.id cubox-1
#     tftp ${loadaddr} zImage                    <- BARE filenames
#     tftp ${fdtaddr} imx6q-cubox-i.dtb
#     tftp ${initrdaddr} initrd.img
#     bootargs: console=ttymxc0,115200 root=/dev/nfs RO
#               nfsroot=${serverip}:/cubpxe/nfsroot,nfsvers=3,nolock,...
#               cubox.id=${cubox_id} cma=256M
#     bootz ${loadaddr} ${initrdaddr}:${filesize} ${fdtaddr}

# Compile (what 04 does internally):
mkimage -A arm -O linux -T script -C none -n "CuBox network boot" \
  -d cubox-N-boot.cmd boot-cubox-N.scr
```

### 5.2 Flash each SD card

```bash
# For cubox-1:
./scripts/04-flash-cubox.sh cubox-1

# For cubox-2:
./scripts/04-flash-cubox.sh cubox-2
```

The script compiles and places `boot-cubox-N.scr` on the card's FAT partition.
Changing a boot parameter means reflashing that card — it is the one tier that
cannot be changed any other way.

---

## Phase 6: Physical Deployment

For each CuBox:
1. Insert MicroSD
2. Connect Ethernet
3. Power on
4. LEDs: solid green when kernel loaded
5. Wait 60-90s for NFS + overlay mount
6. SSH from Mac: `ssh root@cubox-1` or `ssh root@cubox-2`

---

## Phase 7: Configure Jellyfin on Each Device — RETIRED 2026-09-25

> **The fleet does not run a Jellyfin server and must not be given one back.**
> Live transcoding on a CuBox measured **0.30× realtime**, so a server here could
> never serve a stream — the VPU only pays off in batch, where the wall clock
> does not matter. Content is served by the containerized Jellyfin on
> **Storage-NAS (192.0.2.53)**, which was already doing the serving. What the
> CuBoxes do instead is batch-transcode into `/mnt/transcoded`
> (`cubox-transcode.service` → `/etc/cubox-transcode/worker.sh`).
>
> The VPU FFmpeg at `/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg` **stays** — it is
> the worker's dependency, built with `--enable-v4l2-m2m` (the stock
> `jellyfin-ffmpeg7` package does not have it and is purged by provisioning).
>
> Do not confuse this with a *client*: nothing here is a reason not to point a
> Jellyfin client at 192.0.2.53.

The steps below are the historical record of a UI that no longer exists on this
fleet:

1. Open web UI: `http://192.0.2.66:8096` or `http://192.0.2.67:8096`
2. Setup wizard
3. Library: add `/mnt/recordings`
4. Transcoding settings:
   - Hardware acceleration: VAAPI or custom
   - H264 encoder: `h264_v4l2m2m`
   - H264 decoder: `h264_v4l2m2m`
5. Verify: `ffmpeg -encoders | grep h264_v4l2`

---

## Phase 8: Inter-Machine Bus (RabbitMQ) — NOT BUILT

Planned, never implemented, and not on the critical path. Nothing publishes to or consumes
from `pvr.events.health.cubox-N`: there is no RabbitMQ client in the rootfs and no broker
on Storage-NAS. Treat this section as a proposal, not a description.

What actually answers "is the fleet healthy" today:

| Question | What answers it |
|---|---|
| Is a box up and correctly booted? | `./scripts/05-verify-boot.sh` — non-zero exit on failure or on any `[????]`. The check count is per box and is **no longer equal across the fleet** (the transcode block is gated on enrolment): see the status note at the top. |
| Does per-device state persist? | `cubox-state-save.timer` (15 min) plus a shutdown save |
| Is the VPU working? | the same verify script, reading `dmesg` — see `docs/04` for why nothing else counts |
| How many streams can one box carry? | **One transcode, and on this library even that does not keep up** — 0.30× realtime on real 1080i content, measured 2026-09-22, `docs/04` Tests 4–5. Direct play is not limited this way. |

If event publishing is wanted later, the cheapest route is a systemd timer posting to
whatever notification agent the site already runs. Do **not** put a broker on Backup-NAS: it
has 515 MB RAM and is already carrying the NFS root for both boxes.

**Clustering and load balancing across the two nodes is deferred and unanswered** — see
Open Questions 3.

---

## Risk Assessment

Rewritten after deployment, so this lists what actually happened rather than what was
anticipated. Two of the original risks were not mitigated — they were designed away.

| Risk | Status | Reality |
|---|---|---|
| Overlay corruption breaks boot | **Eliminated** | There is no overlay. |
| Non-root processes cannot read the root | **Eliminated** | The overlay removal *was* the fix for this. Every non-root read on the NFS lower returned `EOPNOTSUPP` (95); Jellyfin could not exec its own binary. |
| VPU firmware missing | **Fixed** | Was live and invisible — `ffmpeg -encoders`, `lsmod` and `ls /dev/video*` all passed on a box with no firmware. Blobs now vendored and size-guarded at three points. |
| Clock wrong at every boot | **Fixed** | Needed a tmpfs over `/var/lib/systemd`, not an NTP client. Syncs ~4 s after boot. |
| Shutdown hangs forever | **Fixed** | `ifdown -a` was flushing the eth0 address that carries the NFS root. Fixed by deleting the eth0 stanza. |
| Jellyfin crash-loops on boot | **Fixed, then retired** | The config/data split — `IsStartupWizardCompleted` must ship with a populated data directory. Retired with the server on 2026-09-25. |
| Recording NFS path wrong | **Fixed** | Live and `ro`; `noauto` + automount, so an unreachable Storage-NAS costs the library rather than the boot. |
| NFS disconnect = both CuBoxes down | **Accepted** | Both netboot from Backup-NAS (.60) and there is no local-boot fallback. A ~2009 QNAP with 515 MB RAM running both boxes' root filesystems is the least reliable component here. |
| VPU decode fails on some sources | **Accepted** | Seek-position dependent, and it fails *silently* — zero frames, zero errors. See `docs/04` Test 3. Software decode covers it. |
| **Transcoding capacity is one stream, and on this library it does not keep up** | **Accepted, and it bounds the project** | A 1080p→720p transcode runs at **0.35× realtime** on ~320% CPU, and a **second concurrent VPU transcode fails outright** — `VIDIOC_STREAMON` / ENOMEM against the CMA pool, at session setup rather than by running slow. Reproduced identically on a clean boot, so it is not a worn-box artefact and rebooting is not a workaround. The VPU is still ~2× faster than software x264, so the hardware is doing its job; the ceiling is the SoC's CMA pool at four VPU contexts. **Measured against the real library the picture is worse and simpler**: the recordings are all DVB **1080i**, so Jellyfin adds a software `yadif` deinterlace that is **58% of the total cost** — 348 CPU-seconds per 30 s of video, 0.30× realtime. Removing the deinterlace gives 0.73×, still below realtime. **Copying the video and transcoding only the audio gives 1.36× on 24 CPU-seconds** — a 15× reduction — so the lever is to remove the reason Jellyfin transcodes (the interlacing), not to make the transcode faster. **Direct play is unaffected** — plan the fleet for direct play, and treat live transcoding of this library as out of reach rather than a best-effort fallback. Measurements in `docs/04` Tests 4–5 and docs/08-forensic-lessons.md item 41. |
| Jellyfin frozen at 10.10.7 | **Accepted, hard** | Upstream dropped 32-bit ARM for `jellyfin-server` at that version and the CuBox is a Cortex-A9. Not a build problem. Any upgrade is a hardware question. **Moot since 2026-09-25** — the server went; the pin survives only in the retired `install-jellyfin.sh`, kept as item 30's record. |
| No thermal monitoring or throttling | **Open** | This board has no thermal zone at all and, with no cpufreq driver, nothing throttles *and* nothing shuts the box down if it runs hot. |
| FFmpeg VPU build fails | **Did not materialise** | It built; the two failures were a missing loader path and a firmware blob, both fixed. |
| Macvlan promisc mode issue | **Did not materialise** | CuBoxes run plain static IPs; no macvlan involvement. |
| Jellyfin install-script NFS check | **Not applicable, and now moot** | Jellyfin is installed into the rootfs at build time inside a chroot, so the check has nothing to object to. The *runtime* restriction is real — it is why `/var/lib/jellyfin` was tmpfs. Both the check and its subject are gone as of 2026-09-25. |

---

## Success Criteria

Status as of 2026-09-24. `./scripts/05-verify-boot.sh` runs a per-box count that **is not the
same on both boxes** — 41 is the measured base, and the offline-transcode block adds 4 on an
enrolled box (3 in the first 15 minutes of a boot) and 0 on one without a worker. The
**45 / 41 / 86** totals are now **measured, not derived**: the complete run of 2026-09-24 reports
`Summary: 86/86 checks passed`, **exit 0**, split 45 on cubox-1 and 41 on cubox-2, with zero
`[FAIL]` and zero `[????]`. See the status note at the top and docs/08-forensic-lessons.md item 62. The `41/41`
figure was measured before the gate was made three-valued; the
complete run recorded in between reports **40/41 on cubox-1**, whose one `[FAIL]` was the clock check
being wrong about a correct clock (docs/08-forensic-lessons.md item 47 — fixed). The 2026-09-24
run above is the full post-fix run that was owed for that fix.

- [x] Both CuBoxes boot to multi-user.target in < 90s — **30.1 s / 32.5 s** measured
- [x] SSH access from Mac to both CuBoxes (key-based)
- [x] Jellyfin running natively on both (no Docker), as `User=jellyfin` — **met, then
      retired 2026-09-25.** The containerized Jellyfin on Storage-NAS serves transcoded
      content instead; these boxes are transcoding appliances. The VPU FFmpeg stays.
- [x] VPU h264_v4l2m2m encoder visible in custom FFmpeg
- [x] 1080p H.264 → 720p transcoding works on each — **at 0.35× realtime**, see below
- [ ] **Live transcoding of the recordings library** — **FAILED on real content, and it is not
      recoverable by tuning.** The 0.35× above was measured on a *synthetic progressive*
      source. Against an actual 1080i recording Jellyfin's transcode runs at **0.30× on 348
      CPU-seconds per 30 s** — of which **58% is the software `yadif` deinterlace**, and that
      deinterlace is on every playback because the whole library is DVB 1080i. Even with it
      removed it is 0.73×, still below realtime. **Copying the video and transcoding only the
      audio runs at 1.36× on 24 CPU-seconds**, so the fix is to stop transcoding, not to speed
      it up. See `docs/04` Test 5 and docs/08-forensic-lessons.md item 41.

      **Superseded, not abandoned — see the next criterion.** The same pipeline, run *once,
      in batch*, is affordable, and that is now the fleet's forward role. Live transcode is
      retired as a goal: plan for direct play, which is what these boxes are good at.
- [ ] **Offline batch transcode cluster — the fleet's forward role.** Pre-deinterlace the
      library once, in batch, so Jellyfin direct-plays it forever. Built and measured on real
      content: software decode + `yadif=0:-1:0` + VPU `h264_v4l2m2m` encode runs at **~0.33×
      realtime** and produces a genuinely progressive, direct-playable artifact — pay ~3× the
      duration once, then serve it at **1.36× on 24 CPU-s** (item 41 variant G), a **15× CPU
      reduction** and the whole point of the exercise. Originals are never modified; the
      output goes to a separate tree and repointing Jellyfin is the operator's manual step.

      **Status: the mechanism that killed every full-length run is diagnosed, fixed, and now
      proven at scale on real content.** docs/08-forensic-lessons.md item 52 — `v4l2_m2m`'s drain path `poll()`s
      with a `-1` timeout, so the encoder blocks forever at source EOF; the knob is
      `-num_capture_buffers`, whose default of 4 is also its floor. A whole-file transcode of a
      real 30-minute 1080i episode, from t=0 with no seek, completed at **0.3264× realtime**
      (92 min wall, `rc=0`) and produced a **1030476135 B** artifact probing
      `h264 / 1920x1080 / field_order=progressive / duration=1800.360000` against a source of
      1800.334066 s — with `capbuf=0` against the failing case's 75, and a final frame
      corroborated identically by an independent run on the other box.

      **Deployed, and it has now published on real content.** As of 2026-09-24 the live `ffmpeg`
      argv on cubox-1 carries `-num_capture_buffers 16`, and a whole episode completed under it
      and was renamed into the library — `verify: ok -- 955.9 MiB, duration 1000/1000 of source,
      audio=1`, then `published /build/out/Futurama/Futurama_2026-09-23_16-55.mp4 (5324s wall)`,
      then `copied .edl alongside`. That is 5324 s of wall clock for a ~30-minute episode, i.e.
      the same ~0.33× this pipeline runs at, and it is the item-52 fix doing the work rather than
      a manual test. Item 61's `TimeoutStopUSec=20s` is live on the unit as well.

      **That published artifact has since been verified independently of the worker**, which is
      the part that makes it evidence — the worker's own `verify_artifact` is the code that chose
      to publish it, so it cannot also be the proof that publishing was right. Read on the box
      with the VPU build's own `ffprobe`:

          duration=1800.600000   size=1002299960   bit_rate=4453182
          video: codec_name=h264  width=1920  height=1080  field_order=progressive
          audio: codec_name=aac

      and both ends decode clean under `-f null` with **zero bytes of stderr** — `-t 120` from the
      head and `-sseof -120` from the tail, `rc=0` on each. **The tail is the half that matters:**
      item 52's failing case died at the drain/EOF and left a 37 MB file that `ffprobe` rejected
      with `moov atom not found`, so a complete `duration` together with a clean tail decode is
      exactly the evidence that case could not produce.

      Note what that is **not**: it is not a full-file decode. A first attempt at one was killed
      by its own 600 s cap — `rc=137`, and, worth keeping, `stderr_bytes=0`, i.e. zero decode
      errors before the kill. A whole-file software decode of 1800 s of 1080i on a box already
      transcoding at ~80% of four cores needs far longer than 600 s, and a cap that bounds the
      watchdog rather than the content is docs/08-forensic-lessons.md item 50's rule exactly. The box was left to
      its production job rather than having half an hour of CPU spent on a decode that the head,
      the tail and the full duration already cover.

      What remains is **the acceptance gate — corrected, because as first written it was
      unsatisfiable.** "One full pass with all counters non-zero" cannot be met by any pass:
      `would` and `jobs` are disjoint by construction (the `--dry-run` branch `continue`s before
      `job()`), `deferred` is zero whenever `--limit` is absent — which it is under the unit — and
      `notmine` is zero at `TOTAL=1`. `failed>0` would demand a *failed job* as the evidence of
      success. docs/08-forensic-lessons.md item 67 has the proof, the line numbers and the four structurally-zero
      counters.

      The corrected gate is a **conservation identity plus no `GAP`**, checkable on every pass
      forever rather than once:

      ```
      sources = mine + notmine
      mine    = done + skipped + deferred + jobs + failed     # live pass
      mine    = done + skipped + deferred + would             # dry run
      ```

      and one artifact played end-to-end **in a player** — the operator's manual step, not
      something this repo can assert. The peer box is **already verified** untouched (cubox-2 has
      no worker unit, no output mount, and no state directory). An **aborted** pass (`envfail>0`)
      is neither pass nor fail and must not be graded by the identity — it did not run to
      completion, so its counters cannot be read. See the plan's Verification section.

      **`no GAP` is not merely a line `11` prints — it is a checked claim, and that check is the
      gate's other half.** Before printing any verdict, `11` asserts that its own buckets sum to
      the source count and exits **2** if they do not, because the *absence* of a GAP means
      nothing unless every source is provably in exactly one bucket: a classifier that silently
      dropped one prints no GAP and reads perfectly healthy. That assertion is deliberately
      **not** the same equation as the identity above — the universes, the thresholds and the
      questions all differ — and the three differences are documented in
      `scripts/11-transcode-verify.sh` itself rather than restated here (docs/08-forensic-lessons.md item 67).
- [ ] **At least 2 simultaneous streams per CuBox without CPU > 60%** — **FAILED, and worth
      stating plainly.** One transcode already uses ~320% of one core (80% of all four), so
      the CPU half fails on the first stream. A *second concurrent VPU transcode* does not
      merely exceed the CPU budget — it fails outright with `VIDIOC_STREAMON` / ENOMEM
      against the CMA pool. This criterion was written before the hardware was measured and
      it is not achievable on an i.MX6 Quad. Direct play is unaffected. See `docs/04` Test 4.
- [ ] Storage Celeron CPU drops below 20% during streaming — **not measured.** It depends
      entirely on whether clients direct-play, which is a property of the clients rather
      than of this fleet: with direct play the Celeron only serves files. Transcoding moves
      the work *off* Storage-NAS either way, so the direction of the change is right.
- [x] Per-device state (e.g., hostname) survives reboot — via `state/cubox-N/`; there is no
      overlay any more (docs/08-forensic-lessons.md item 22)
- [x] Shared rootfs update propagates to both CuBoxes on reboot — `08-publish-rootfs.sh` does
      an atomic swap and both boxes netboot the same tree
- [ ] Both CuBoxes appear separately in TVH/Jellyfin discovery — **operator's step**, done in
      the Jellyfin web UI on first run. **Moot since 2026-09-25** — there is no Jellyfin on
      the CuBoxes to discover.

**The criteria that are not met are a hardware and a content ceiling, not defects in this
build.** The VPU works — it decodes at 1.52× realtime and roughly doubles the speed of a full
transcode versus software x264, and against a real recording it is the only part of the
pipeline that is not on the CPU. It is simply one CODA960 on a 2013 SoC, and a **1080i**
H.264 transcode does not fit in it at realtime — nor would it without the deinterlace, which
is what actually dominates the cost. Plan for direct play, which is cheap (1.36× realtime,
24 CPU-seconds) and is what these boxes are good at.

**And the one lever that does exist is now the fleet's job: make the source progressive.**
An earlier revision of this file called that a content-side fix belonging upstream of this
fleet. It is not — it is a batch job this fleet runs, once per recording, offline. Doing it
live per playback costs 0.30× and does not fit; doing it once costs ~3× the duration and
removes the reason Jellyfin transcodes at all. Live transcode was never going to be the
answer; direct play is, and the batch cluster is how the library gets there.

---

## Open Questions — resolved

The original list is kept with its answers, because four of the six are now settled and two
of the answers override the question.

1. **Single or shared SSH key for both CuBoxes?** — **Shared `authorized_keys`, distinct
   host keys.** Baked in at build time from `mac_id.pub`; each box generates its own host
   keys on first boot.
2. **Jellyfin library strategy** — **Answered by the operator: both boxes scan the whole
   recordings tree**, for both movies and series. Not split by type. The two servers remain
   independent (separate databases, separate watch state); only the *content* is shared.
   **Moot since 2026-09-25** — the CuBoxes run no server; the containerized Jellyfin on
   Storage-NAS does the scanning and serving.
3. **Failover / load balancing** — **Deferred, unanswered, and harder than it looks.**
   Jellyfin has no clustering support, and a shared database is structurally impossible
   here: Jellyfin refuses an NFS data directory, `/var/lib/jellyfin` is tmpfs on each box,
   and it is SQLite — two nodes over one file would corrupt it. So the two boxes will
   diverge on users, resume points and metadata; there is no supported way to make them one
   logical server. What *is* achievable: a reverse proxy in front of `:8096` on both, if the
   goal is one URL rather than one server. Note most clients **direct-play**, which costs no
   VPU at all — that is the larger win and it is already available.
   **Superseded 2026-09-25**: the question was resolved by removing the servers rather than
   by federating them — one containerized Jellyfin on Storage-NAS serves everything, and the
   CuBoxes feed it transcoded files.
4. **RabbitMQ host?** — **Not built.** See Phase 8 above.
5. **FFmpeg build time** — **Answered by doing it: build natively on the CuBox.**
   `scripts/07-build-native.sh` + `08-publish-rootfs.sh` replaced the emulated path as the
   normal route. Tens of minutes instead of hours, and a compiler failure there is a real
   compiler failure rather than a qemu artefact.
6. **NFS v4 vs v3** — **v3, settled.** Not for simplicity: the root must be v3 because the
   initramfs's klibc `nfsmount` has no v4 vocabulary at all, and the export path must be
   spelled the way `showmount -e` advertises it or QTS silently serves the export root
   (which is how the fleet ended up on NFSv2 by accident for its early life).

---

## Deliverables Checklist

- [x] Shared rootfs built and on Backup-NAS
- [x] Two bootable SD cards (one per CuBox) — 8 GB builder card in cubox-1, 2 GB boot card in cubox-2
- [x] Both CuBoxes boot, SSH accessible, Jellyfin running — **Jellyfin retired 2026-09-25**;
      the boxes now run the transcode worker
- [x] Custom FFmpeg with VPU support built and installed
- [x] VPU firmware vendored and `coda` proven initialised on both
- [x] Per-device state exports, restored at boot and saved on a timer
- [x] `05-verify-boot.sh` as the gate — per-box count, not equal across the fleet (see the status
      note at the top), non-zero exit on failure or on any unanswerable check
- [x] Runbook for rebuild / new-device addition — `CLAUDE.md` + `docs/05-troubleshooting.md`
- [x] Capacity under real concurrent load — **measured 2026-09-22, and the answer is one
      stream — and on the real library, not even one.** Single transcode 0.35× realtime at
      ~320% CPU on progressive synthetic source, **0.30× on a real 1080i recording** where the
      deinterlace alone is 58% of the cost; a second concurrent VPU
      transcode fails at setup with ENOMEM against the CMA pool; software ×2 is worse still,
      with neither stream completing inside a 200 s cap. Reproduced on a clean boot, so
      rebooting is not a workaround. The bound is four VPU contexts rather than two streams:
      two decode-only or two software-decode+VPU-encode sessions each ran clean. Detail in
      `docs/04` Test 4 and the Risk Assessment row. This is a hardware ceiling.
- [ ] Clustering / load balancing — deferred by the operator
- [ ] **Fleet role has changed and the docs above lag it.** Taken 2026-09-22: serving
      library media through Jellyfin is **no longer this fleet's purpose**, and Jellyfin is
      dropped from further investigation. The reason is the capacity row above read together
      with the interlacing finding — Jellyfin transcodes every one of these recordings because
      it reads them as interlaced, so the deinterlace is unavoidable and 0.30× is the floor,
      while the same file with the video stream-copied runs at **1.36× on 24 CPU-seconds**. The
      boxes are being repurposed as **distributed FFmpeg post-processing nodes**. The PXE/NFS
      boot path, the VPU, the state persistence and the verify gate all carry over unchanged —
      what changes is what runs on top. No post-processing design has been agreed yet, so
      nothing below should be read as one.

      **Resolved 2026-09-25.** The design is `configs/transcode/worker.sh` (Phase 6 of
      `docs/05-troubleshooting.md`), and the retirement is complete: the bare-metal Jellyfin
      server is **removed**, its three tmpfs mounts are gone from `fstab`, and `/etc/jellyfin`
      is no longer state-managed. The VPU FFmpeg is untouched and the worker is now its only
      caller.
