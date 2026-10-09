# CLAUDE.md — CuBox Multi-Node Deployment Project

This file describes the project structure, conventions, and constraints for the
CuBox i4Pro fleet deployment. Claude instances working on this repository
should read this file first.

## Project Summary

Deploy **two SolidRun CuBox i4Pro** nodes as **offline batch transcode
appliances** with i.MX6 VPU H.264 hardware acceleration, sharing one queue of
recordings between them and writing transcoded output back to Storage-NAS.

**The fleet no longer runs a Jellyfin server.** That was retired 2026-09-25:
transcoded content is served by the **containerized Jellyfin on Storage-NAS**
(192.0.2.53), which was already doing the serving. Live transcoding on these
boxes was measured at 0.30× realtime, so a Jellyfin on a CuBox was never going
to serve a stream — the hardware only pays off in batch, where the wall clock
does not matter. The `jellyfin` *server* package is out of the image
(the installer for it was deleted 2026-10-09); the **VPU FFmpeg stays**, now as
the fleet's own mainline build at `/usr/bin/ffmpeg`, and is the transcode
worker's dependency. Treat any remaining "install/verify Jellyfin on the CuBox" work as
obsolete — see `docs/07-bare-metal-vs-docker-decision.md` for the original
reasoning, which is now history rather than a live decision.

**Boot architecture:** uBoot over TFTP (kernel/initrd/DTB) → read-only shared
Debian rootfs over NFS → explicit **tmpfs** mounts over the paths that need to
be writable. Updated by rebuilding the shared rootfs and redeploying via atomic
swap.

**There is no overlayfs any more, and adding one back is a regression.** An
overlay over an NFSv3 lower makes *every* non-root read fail with `EOPNOTSUPP`
(95) — the old Jellyfin server could not read its own binary, `apt` could not use
its `_apt` sandbox, and every `User=` unit on the fleet failed. Item 22 has the
measurement matrix. Writability now comes from tmpfs mounted by the boot hook
over `/etc` (seeded from a cpio archive), `/tmp`, `/var/tmp`, `/var/log` and
`/build`.

The two NFS data mounts come from `/etc/fstab`: `/mnt/recordings` (`ro`, the
worker's source root) and **`/mnt/transcoded`** (`rw`, its output root, on
Storage-NAS at `$TRANSCODED_PATH`). Both carry `x-systemd.automount`, so they are
mounted on first access rather than at boot — an unreachable NAS must not be able
to stop the box coming up. The mountpoint *directories* are baked into the rootfs
by `provision-rootfs.sh`; the fstab lines travel with the image. The three
`/var/{lib,cache,log}/jellyfin` tmpfs mounts that used to be listed here went away
with the server.

Per-device state is **not** an overlay layer. It lives in a per-device directory
(`state/cubox-N/`, RW), mounted at `/mnt/state`, restored into the live
filesystem at boot by `cubox-state-restore.service` and saved back by a
15-minute timer plus a shutdown unit.

That directory is **not** IP-locked, despite what earlier revisions of this file
claimed. QTS's per-host NFS ACL cannot express two hosts on one export (see the
KNOWN LIMITATION section of `configs/exports`), so both CuBoxes are separated by
path convention and by each being pointed at its own `state/cubox-N`, not by the
server. The shared rootfs is likewise `ro` only because the client mounts it that
way, not because the export forbids writes.

Two constraints force this shape and are not negotiable:

- The shared rootfs is exported and mounted **read-only**, so a CuBox cannot
  install packages into itself. Everything a CuBox needs — including the tooling
  the *native* build path uses (`debootstrap`, `e2fsprogs`, `util-linux`,
  `fdisk`) — is baked in at build time by `provision-rootfs.sh` and redeployed
  by the atomic swap. Making `/var/lib/dpkg` writable would not change this: the
  package *files* still have nowhere to land in a read-only `/usr`.
- The writable paths are **tmpfs, so they are RAM and they do not survive a
  reboot**. Anything that must persist is copied to the per-device state export.

**Runtime architecture:** one bare-metal **systemd unit + a shell worker**
(`cubox-transcode` → `/etc/cubox-transcode/worker.sh`), NOT Docker. The original
reasoning (2GB RAM constraint, Jellyfin's hard NFS data-dir restriction, and
equivalent per-device isolation already achieved by the shared read-only rootfs
plus per-device state) applies unchanged to the worker — which is now the only
thing the fleet runs besides sshd.

### Where a change belongs — four tiers, three questions

Everything on this fleet lives in exactly one of four tiers. The test for a new
fact is three questions, **in this order**; the first `yes` decides it.

| Tier | Where | Change costs | Holds |
|---|---|---|---|
| **T0** SD card | `boot.scr`, per device | reflash | uBoot + boot params (server/device IP, `cubox.id`, `nfsroot=`, `cma=256M`). **Already at its floor** |
| **T1** shared image | `nfsroot`, NFS `ro` | rebuild → `02 --deploy` → `02` → reboot | kernel, modules, firmware, base OS, the initramfs **and the `/etc` seed**, FFmpeg, mountpoint dirs, the applier and its units, `AuthorizedKeysFile`, build toolchain |
| **T2** shared dynamic | `shared`, NFS `rw` → `/mnt/shared` | author + activate, **no rebuild, no reboot** | fleet-identical units, drop-ins, scripts, config, app trees; immutable `generations/<n>` + `current` + md5 manifest |
| **T3** per-device | `state/cubox-N` → `/mnt/state` | edit on NAS + restore, or reboot | identity, ssh host keys, `/etc/fstab`, transcode `config`, ledger/claim/queue state, the `applied` record |

1. **Does it change what happens before `/etc` exists, or the machinery by which
   anything else arrives?** (kernel, initramfs, `/etc` seed, a mountpoint
   directory, the applier itself, anything that must be *built*) → **T1**. If it
   only changes *boot parameters* → **T0**.
2. **Is it identical on every box?** → **T2**.
3. **Is it different per box, or written by a box?** → **T3**.

`no` to all three means it is not fleet content — it belongs in `scripts/` as a
diagnostic.

Five rules override the procedure. The first is the one that matters:

1. **One path, one tier.** T2 and T3 must never name the same relative path, and
   `cubox-shared-apply` refuses a generation that collides with `/mnt/state/etc/`.
   *Precedence is fragile, disjointness is not* — and disjointness is what makes
   the ordering problem disappear rather than get solved (item 78). It is also
   the only check that catches the T2→T3 promotion in item 77.
2. **Text is copied, bulk is executed in place.** Units/config/scripts are copied
   into the tmpfs `/etc` (keeping every absolute path working); binaries and libs
   live in `/mnt/shared/apps/<name>/` and run in place with RPATH — the only thing
   that survives a tmpfs `/etc`.
3. **T2 is fleet-owned — never hand-edit it on a box.** `cubox-app activate`
   refuses unless the box is the designated author, and refuses to reuse a
   generation number (two boxes running different code under one number reads
   green on the drift check).
4. **The applier is bootstrap, so it lives in T1.** Which is also why the `/etc`
   seed stays in the initramfs: *the fallback must not depend on the thing it is a
   fallback for.*
5. **"Stop delivering" is not "is not present"** (item 69). Removing T2 content
   requires **deleting** it there — otherwise it reverts to the T1 snapshot on the
   next boot. For units the deletion mechanism is a **mask** (`ln -sf /dev/null`).

Full reasoning, the cost table and the traps are in
`docs/06-multi-cubox-architecture.md`; this section is the decision procedure.

### Build paths: native (preferred) and emulated (fallback)

The rootfs can be built two ways. **Prefer the native path.**

| | Emulated — `01` + `06` | Native — `07` + `08` |
|---|---|---|
| Runs on | this Mac, inside Docker + qemu | cubox-1 itself |
| Scratch space | Docker volume `cubox-rootfs` | ext4 on the CuBox's own SD card |
| FFmpeg build | hours | tens of minutes |
| Failure modes | the three silent qemu traps below | ordinary build errors |

The native path needs a CuBox that is already netbooting, so the first rootfs
must come from the emulated path. After that, `07`/`08` are the normal route and
`01`/`06` are the recovery route when no CuBox is up.

The native path's bootstrap is deliberately minimal: `01` builds base system +
SSH + VPU modules + the netboot initramfs and **nothing else**. The VPU FFmpeg is
built natively on the device, where a compiler failure is a compiler failure
instead of an emulation artefact. (The Jellyfin server was the other thing built
there; it was retired 2026-09-25, and `06`'s step 1 — kept numbered so that "died
at worker step 8" still resolves, item 30 — now does the opposite of installing:
it strips the retired server out of a stale volume, using the same allow-list as
`06`'s own step-3 gate. Item 71.)

Both paths run the *same* provisioning definition —
`configs/rootfs/provision-rootfs.sh` — and they cannot drift, because there is
only one copy of it: `01` copies that checked-in file into its build directory
rather than generating its own. It used to carry a heredoc duplicate, held
together by a byte-comparison assertion; that was replaced by the copy. To
change provisioning, edit the checked-in file — see `docs/08-forensic-lessons.md`
item 7 for why there must be exactly one copy of it. (That citation used to read
"Important Notes, item 7", which points at a list with five entries; the number
was always docs/08's.)

**The SD card has two roles, and they are different cards-in-time.** A *builder*
card (`04-flash-cubox.sh --builder`) has a small FAT p1 and the rest
unallocated, so the CuBox can create and format its own ext4 scratch partition
on it. A *boot* card has the whole card as FAT and stores nothing but `boot.scr`.
macOS cannot create ext4, which is why the free space is left unallocated rather
than pre-formatted.

## Target Environment

### Hardware
- **CuBox i4Pro** (×2): NXP i.MX6 Quad, 4× ARM Cortex-A9 @ 1GHz, 2GB DDR3,
  Vivante GC2000 GPU, i.MX6 VPU (H.264 BP/MP/HP up to 1080p60 decode +
  1080p30 encode), 1 Gbit Ethernet, fanless

### Network (192.0.2.0/24)
| IP | Host | Type |
|----|------|------|
| .10 | tailscale | macvlan |
| .20 | mediamtx | macvlan |
| .49 | storage docker | macvlan |
| .50 | storage ssh/smb | host |
| .52 | tvheadend | macvlan |
| .53 | jellyfin (x86) | macvlan |
| .54 | (other host) | macvlan |
| .55 | (other host, reserved) | planned |
| .56 | ollama | macvlan |
| .57 | openclaw | macvlan |
| .58 | nginx (reserved) | planned |
| .59 | nginx-proxy-manager | macvlan |
| .60 | backup QNAP TS-119P II | host (PXE/NFS) |
| .61 | scrypted | macvlan |
| .62 | bedrock-connect | macvlan |
| .63 | homeassistant | macvlan |
| .64 | NOT AVAILABLE | macvlan DHCP pool start (.64/27) |
| **.66** | **cubox-1** | **target (this plan)** |
| **.67** | **cubox-2** | **target (this plan)** |
| .70 | tvhproxy | macvlan |
| .164 | mac (operator) | host |

### Critical: macvlan DHCP pool
Docker `eth1` network on Storage-NAS uses `IPRange=192.0.2.64/27` (.64-.95).
CuBox IPs (.66, .67) are inside this pool but reserved statically with manual
NFS exports — must not be auto-assigned by Docker.

## Repository Structure

```
pvr-cubox-fleet/
├── README.md                          # Main deployment plan (8 phases)
├── CLAUDE.md                          # This file
├── prompt-deploy-cubox.txt            # Drop-in prompt for Claude Code/SWE-bench
├── docs/
│   ├── 00-network-baseline.md         # Current NAS state, IP inventory
│   ├── 01-target-cubox-specs.md       # CuBox i.MX6 hardware reference
│   ├── 02-storage-nfs-design.md       # NFS exports, /etc and tmpfs layout
│   ├── 03-pxe-boot-design.md          # DHCP/TFTP/HTTP/NFS boot flow
│   ├── 05-troubleshooting.md          # Failure modes and recovery
│   ├── 06-multi-cubox-architecture.md # Shared rootfs + per-device state layering
│   ├── 07-bare-metal-vs-docker-decision.md  # Why no Docker (decision rationale)
│   └── 08-forensic-lessons.md         # items 6-96 -- read on demand, never end to end
├── configs/
│   ├── exports                        # NFS exports REFERENCE — documentation, not
│   │                                  #   installed by anything (its own line 3 says so);
│   │                                  #   02 writes the real config via setcfg on the NAS
│   ├── cubox-boot.cmd                 # uBoot boot script TEMPLATE (@PLACEHOLDER@)
│   ├── initramfs/                     # initramfs config: tmpfs writable layers over NFS root
│   │   ├── initramfs.conf             # MODULES=netboot, BOOT=nfs, ROOT=/dev/nfs
│   │   ├── modules                    # nfs nfsv3 sunrpc af_packet fec at803x imx2_wdt
│   │   ├── hooks/cubox-overlay        # build-time: stages klibc tools + builds the /etc seed archive
│   │   └── scripts/nfs-bottom/cubox-overlay  # runtime: mounts the tmpfs layers and the state export
│   ├── rootfs/                        # chroot scripts
│   │   ├── provision-rootfs.sh        # fleet provisioning -- SHARED by 01 and the native path
│   │   ├── build-ffmpeg.sh
│   │   ├── native-build-worker.sh     # runs ON a CuBox; drives 07's remote build
│   │   └── monitor_id.pub             # the monitor's ssh key (PUBLIC half); installed
│   │                                  #   alongside mac_id.pub by provision-rootfs.sh.
│   │                                  #   T1 content: the monitor lives at
│   │                                  #   <MONITOR_REPO>, but the FLEET owns what
│   │                                  #   it authorises, so the key stays here
│   ├── state/                         # per-device persistence machinery (baked into rootfs)
│   │   ├── cubox-state
│   │   ├── cubox-state-restore.service
│   │   ├── cubox-state-save.service
│   │   ├── cubox-state-save.timer
│   │   └── cubox-state-save-shutdown.service
│   ├── firmware/                      # VPU firmware blobs shipped into the rootfs (imx/, vpu/)
│   ├── transcode/                     # offline batch transcode worker (items 49-68)
│   │   ├── worker.sh                  # the pass loop: --status, --dry-run, --showconf
│   │   ├── cubox-transcode.service    # the unit; TimeoutStopSec=20s (item 61)
│   │   ├── cubox-state-save.service.d/transcode-start.conf  # the /run start gate (item 54)
│   │   ├── config.default             # tunables; CAPTURE_BUFFERS=64 and FREE_FACTOR=3 are load-bearing (16 deadlocks at EOF, item 52)
│   │   └── transcode-ctl              # control surface (deliberately has no start/stop; use systemctl)
│   └── shared/                        # the shared DYNAMIC layer (T2, /mnt/shared) — item 77-79
│   │   ├── cubox-shared-apply         # applier: validates a generation, copies into the tmpfs /etc
│   │   ├── cubox-shared-apply.service # DefaultDependencies=no, After=cubox-state-restore, Before=basic
│   │   ├── cubox-shared-apply.timer   # OnBootSec=6min, OnUnitActiveSec=15min — the convergence guarantee
│   │   ├── cubox-app                  # authoring surface: stage / activate / rollback / status
│   │   └── transcode-ctl-shim         # /usr/local/sbin shim (38 lines, not "4-line");
│   │                                  #   it execs the real body, which is T2 content
└── scripts/
    ├── 01-build-rootfs.sh             # Build Debian trixie armhf rootfs via Docker+qemu
    ├── 02-prepare-pxe.sh              # Configure Backup-NAS NFS/TFTP (--deploy, --status)
    ├── 03-build-state.sh              # Build per-device state export (cubox-1|cubox-2 IP)
    ├── 04-flash-cubox.sh              # Flash MicroSD with uBoot + boot.scr (cubox-1|cubox-2)
    ├── 05-verify-boot.sh              # Verify a CuBox booted correctly (non-zero on failure)
    ├── 06-extend-rootfs-ffmpeg.sh     # Extend rootfs with the VPU FFmpeg (emulated; fallback)
    ├── 07-build-native.sh             # Build the rootfs NATIVELY on a CuBox (preferred)
    ├── 08-publish-rootfs.sh           # Publish the native build to Backup-NAS
    ├── 09-vpu-bench.sh                # DIAGNOSTIC, runs ON a CuBox: VPU throughput + concurrency
    ├── 10-probe-offline-transcode.sh  # DIAGNOSTIC: probe a recording without transcoding it
    ├── 11-transcode-verify.sh         # Grade a pass record against the conservation identity (item 67)
    ├── 12-buffer-experiment.sh        # DIAGNOSTIC: the CAPTURE_BUFFERS sweep (item 70)
    ├── 13-corruption-survey.sh        # DIAGNOSTIC: classify the library's damaged sources
    ├── 14-fulllength-experiment.sh    # DIAGNOSTIC: the item-52 deadlock comparison (16/64)
    ├── 16-fleet-rollout.sh            # T2 operator surface: --status, --diff (the
    │                                  #   fleet-wide T2/T3 disjointness gate), --author,
    │                                  #   --stage, --activate, --rollback, --apply
    ├── 17-stall-probe.sh              # DIAGNOSTIC, runs ON a CuBox: reproduce the item-52
    │                                  #   encoder deadlock and dump the KERNEL state of
    │                                  #   every ffmpeg thread while it stands. ONE ARM PER
    │                                  #   BOX -- two in the same second share /dev/video2
    │                                  #   and measure each other, so both "wedge" (item 98)
    ├── 18-probe-ffmpeg9.sh            # DIAGNOSTIC (2026-10-09): does mainline FFmpeg at the
    │                                  #   pinned tag build for armhf with v4l2_m2m? Runs in
    │                                  #   debian:trixie under qemu; answers before a rebuild
    ├── verify-built-rootfs.sh         # Inspect a built rootfs tree before publishing it
    ├── dtb-dump.py                    # Decompile a DTB back to source
    ├── test-worker.sh                 # Offline tests: config, state, skiplist, --limit handling
    ├── test-state-build.sh            # Offline behavioural test for 03, against a stubbed NAS
    │                                  #   (items 80/81 — the stub must reproduce ssh's argv flattening)
    ├── test-fleet-rollout.sh          # Offline tests for 16, against a stubbed NAS + 2 boxes.
    │                                  #   Proves --activate cannot reach cubox-app when the
    │                                  #   disjointness gate fails
    ├── test-shared-apply.sh           # Tests cubox-shared-apply + cubox-app. Runs ON a
    │                                  #   CuBox (it says so and exits if not)
    ├── test-flash-postmortem.sh       # 04's failure classifier, extracted from the
    │                                  #   script rather than retyped (items 58/84)
    ├── test-verify-transcode.sh
    ├── test-transcode-verify.sh
    ├── test-transcode-verify.py
    ├── test-vpu-bench.sh              # 09's frames(): extracted + driven, with the
    │                                  #   reverted guard shown to crash $(( ))
    └── test-secretscan-allow.sh
```

**The monitoring platform is NOT in this repo.** As of 2026-10-06 it lives at
`<MONITOR_REPO>` — its own project, its own git repo, its own host. It had
already outgrown this one: four targets (`cubox` 11 checks, `storage` 7, `backup`
3, `fleet` 2), deployed by its own script onto Storage-NAS, with its own test
suite — none of this repo's four tiers, and its roadmap covers Unifi gear and home
automation next. It moved whole rather than being rewritten; the seams are
recorded in that repo's `CLAUDE.md`.

What stays here is what the FLEET owns: the monitor's **public** key
(`configs/rootfs/monitor_id.pub`, T1 content installed into every box's
`authorized_keys`) and every reference to the monitor in `docs/08`'s items, which
are history and still resolve. Cross-repo coupling is deliberate and one-way —
`sentinel/deploy.sh` reads this repo's `monitor_id.pub` (via `FLEET_REPO=`) and
fails loudly if it cannot, because a monitor whose key no longer matches the fleet
reports every box as UNKNOWN and looks like an outage. **The fleet must never
depend on the monitor repo** (item 90).

## Key Constraints

1. **No Docker on CuBox.** Decision documented in `docs/07-bare-metal-vs-docker-decision.md`.
   The 2GB RAM constraint and the read-only NFS root both still hold; the
   decision outlived the Jellyfin server that prompted it.

2. **Bare-metal FFmpeg with VPU requires a custom build.** Not because Debian's
   package is broken — that was never measured, and `--enable-v4l2-m2m` is an
   `[autodetect]` option trixie's build may well carry — but for runway: the
   fleet would rather build from an upstream release branch it can follow than
   from the distribution's patched one. Build mainline FFmpeg from
   **`https://git.ffmpeg.org/ffmpeg.git`** at the tag pinned in
   `configs/rootfs/build-ffmpeg.sh` (`FFMPEG_TAG`). Result lives at
   `/usr/bin/ffmpeg` with its libraries in `/usr/lib/arm-linux-gnueabihf/` —
   **the packaging locations**, so the loader finds them with no RPATH and
   anything expecting the stock layout works. See `docs/11-os-ffmpeg-upgrade.md`.

   **Nothing on the fleet is jellyfin-named any more.** It used to be: the retired
   Jellyfin server dragged in the stock `jellyfin-ffmpeg7` package (prefix
   `/usr/lib/jellyfin-ffmpeg`, no `v4l2`), and the fleet's own build lived at
   `/usr/lib/jellyfin-ffmpeg-v4l2` — the one jellyfin-named path the image kept,
   with every remnant scan in the build and publish gates built as an allow-list
   on that exception (item 69). As of 2026-10-09 the build moved to the
   packaging locations and the exception was removed with it: cleaner and
   checker are again two uses of ONE criterion, a total jellyfin-name scan
   (item 71). Installing the stock package on a running box is not possible
   (read-only rootfs) and not needed.

3. **Per-device state isolation.** The shared rootfs is read-only and the
   writable paths are tmpfs, so anything that must survive a reboot lives in
   `/share/<BACKUP_VOLUME>/cubpxe/state/cubox-N/`, restored at boot and saved back
   periodically by `configs/state/cubox-state`. That covers `/etc` identity,
   SSH host keys, `/etc/fstab`, and the transcode worker's own state (its strike
   ledger, pass record and queue position). `/var/lib/jellyfin` used to be the
   worked example here; it went with the server on 2026-09-25.

   **`/etc/fstab` IS in the state export, so a mount-point change really is
   edit-plus-reboot — but the edit is to the box's LIVE `/etc/fstab`, never to
   the export on the NAS** — measured 2026-09-25, not assumed. The export's copy
   is a *snapshot of the live file*, refreshed by the shutdown save on every
   reboot, so a NAS-side edit is overwritten before the reboot finishes; and
   because `/etc` is tmpfs the live file is durable only by that same round
   trip. Item 83 has the two-branch trap underneath this (a `03` re-run breaks
   the save, and a false `ConditionPathIsMountPoint` is not a failure) and why
   both copies must carry the line. This file asserted the
   opposite for a while, and the reasoning was wrong for *these* mounts: the
   restore does run `After=local-fs.target`, but `/mnt/recordings` and
   `/mnt/transcoded` both carry `noauto,x-systemd.automount`, so they are not
   part of `local-fs.target` at all — nothing mounts them until something reads
   the path. The restore is `Before=sysinit.target`, and `remote-fs.target` is
   `WantedBy=multi-user.target`, i.e. reached after it, so the restore's
   `daemon-reload` regenerates the units before `remote-fs.target` starts and the
   new automount comes up with it (one measured boot: restore 14:06:55Z,
   `remote-fs.target` active 14:07:00Z). The delivered file is the WHOLE of
   `/etc/fstab`, so an edit that drops a line drops that mount; the image's copy
   is the default a first boot uses. This would **not** work for a boot-time
   mount — a local filesystem with no `noauto` belongs to `local-fs.target`,
   which the restore runs after, and those stay baked into the image. Before
   touching this area read the MEASURED note above `save_etc()` in
   `configs/state/cubox-state`; it also records the one measurement that looks
   like a failure and is not (on an already-booted box `daemon-reload` creates
   the unit but leaves it `inactive dead` — nothing re-starts an active target;
   that is not the delivery path, and it has been misread as a defect once).

4. **IP allocation is fixed.** Do not change .66/.67 without updating all
   references. .64 is reserved by Docker macvlan DHCP pool and CANNOT be used.

5. **Backward compatibility.** Existing services on Storage-NAS, Backup-NAS,
   and other nodes MUST NOT be disrupted. New NFS exports, Docker operations,
   and router changes must be non-destructive.

## Coding Conventions

### Bash scripts (`scripts/*.sh`)
- `set -euo pipefail` at top
- Use `${VAR:-default}` for environment-overridable defaults
- Mac-vars and remote-vars: prefix remote `\$` to escape in heredocs
- All scripts accept env-overrides: `BACKUP_IP`, `BACKUP_USER`, `BACKUP_CUBOX_DIR`
- Per-device scripts (`03-`, `04-`) accept `cubox-id` and IP as positional args
- Use associative arrays (`declare -A`) for ID→IP mapping
- `bash -n` syntax validation in pre-commit (run before committing)

### Config files
- `configs/exports`: standard NFS exports syntax, comments justify each line
- `configs/cubox-boot.cmd`: uBoot script syntax (compiled via mkimage)
- YAML: docker-compose reference only (not used in production)

### Documentation
- Use markdown headings: `# Document`, `## Section`, `### Subsection`
- Tables for structured data (IPs, hardware, file paths)
- Code blocks with language hints: `bash`, `ini`, `xml`, `text`
- Inline file paths use absolute paths (no `~/`)
- Reference docs by filename, not section number

## Build / Test Commands

```bash
# Validate shell script syntax
for f in scripts/*.sh; do bash -n "$f" || echo "FAIL: $f"; done

# Offline suites. None touches the fleet. Run ALL EIGHT before publishing anything.
# This list named four until 2026-10-06, and the two it omitted were the gates on the
# verification tooling itself -- a pre-publish ritual that skips the mutation proof of
# a gate is items 45/56's shape. (It named seven until 2026-10-09, when 09's frames()
# fix turned out to have shipped with no gate at all; the eighth is that gate.)
./scripts/test-worker.sh           # worker.sh: config, state, skiplist, --limit
./scripts/test-state-build.sh      # 03, against a stubbed NAS
./scripts/test-fleet-rollout.sh    # 16, against a stubbed NAS + two boxes
./scripts/test-flash-postmortem.sh # 04's failure classifier (no card, no flasher)
./scripts/test-verify-transcode.sh --mutate
                                   # 05's transcode decision block -- the fleet's gate.
                                   #   --mutate is named here on purpose: the default
                                   #   run exercises the cases, and only the mutation
                                   #   half shows the harness CAN fail (item 44). A
                                   #   ritual that runs the flagless form ships a gate
                                   #   whose bad answer nobody has seen.
./scripts/test-transcode-verify.sh # 11's conservation identity (also .py)
./scripts/test-vpu-bench.sh        # 09's frames() -- the empty-output crash it must
                                   #   never re-ship (item 56); mutant half included
./scripts/test-secretscan-allow.sh # the .secretscan-allow entries; skips if the
                                   #   scanner is not installed (SECRETSCAN= to point)
# test-shared-apply.sh is CuBox-only: scp it to a box and run it there. The monitor's
# suite went with the monitor: <MONITOR_REPO>/test.sh

# Fleet rollout (T2). --status and --diff read only; --diff is the gate that
# --activate runs first, and it is the only check that spans BOTH boxes' state.
./scripts/16-fleet-rollout.sh --status
./scripts/16-fleet-rollout.sh --diff            # the layer's current generation
./scripts/16-fleet-rollout.sh --diff <name>     # a staged candidate, before activating it

# Build the minimal rootfs (Mac, requires Docker). The unpacked tree lives in
# the Docker volume "cubox-rootfs", never on the Mac -- a bind-mounted macOS
# directory is nodev and debootstrap refuses to install into one.
#
# Helper images are built for the HOST architecture. Do NOT pin them to
# linux/amd64: this Mac is Apple Silicon, and an amd64 helper image means
# debootstrap runs amd64-on-arm64 with qemu-arm-static emulating armhf inside
# that. The nested emulation dies partway through debootstrap's second stage
# with no error message at all.
./scripts/01-build-rootfs.sh
./scripts/01-build-rootfs.sh --fresh     # discard the volume and start over

# Configure Backup-NAS: tree, NFS export, TFTP, and publish kernel/initrd/DTB
# into the TFTP root. Non-destructive.
./scripts/02-prepare-pxe.sh

# Deploy the rootfs via atomic swap (uploads the tarball itself). The previous
# tree becomes nfsroot.old -- that, plus the TFTP files the line above just
# overwrote, is the rollback. Both lines are needed; --deploy alone leaves the
# new rootfs paired with the old initramfs.
./scripts/02-prepare-pxe.sh --deploy

# Create the per-device state export
./scripts/03-build-state.sh cubox-1 192.0.2.66

# Flash MicroSD
./scripts/04-flash-cubox.sh cubox-1
./scripts/04-flash-cubox.sh cubox-1 --builder   # small FAT p1 + free space to build in

# PREFERRED, once cubox-1 netboots: build the rootfs natively on the device,
# onto ext4 scratch space on its own SD card, then publish the result.
./scripts/07-build-native.sh cubox-1
./scripts/07-build-native.sh cubox-1 --status   # follow a detached build
./scripts/08-publish-rootfs.sh cubox-1          # tar -> Mac -> NAS, atomic swap

# Verify (exits non-zero on any failed check)
./scripts/05-verify-boot.sh cubox-1

# Re-measure VPU throughput/concurrency (diagnostic; runs ON the box, not on the
# Mac). ~15 min. A reboot is NOT a confound -- the second-transcode failure
# reproduces on a clean boot, and CMA was measured recovering to 99% on its own.
# The confounds are CAP and the start position; item 49 showed the failure is
# NOT seek-specific. See items 39 and 49.
scp scripts/09-vpu-bench.sh cubox-1:/build/
ssh cubox-1 'chmod +x /build/09-vpu-bench.sh && /build/09-vpu-bench.sh'

# LATER, only after the VPU is confirmed working — hours under emulation.
# Extends the same volume in place, then repackages the tarball.
./scripts/06-extend-rootfs-ffmpeg.sh
./scripts/06-extend-rootfs-ffmpeg.sh --status   # show what the volume holds
./scripts/02-prepare-pxe.sh --deploy
./scripts/02-prepare-pxe.sh               # boot files; see the note above
```

## External Services and Credentials

Site values — LAN addresses, NAS export paths, account names, local checkout
locations — are **parameters of a deployment, not part of the design**, and this
repository is published. They live in a gitignored `.env`; `.env.example` holds
the generic form of every key. **If you find yourself editing an address into a
script, the `.env` mechanism has failed — say so rather than working around it**
(README.md, "Notes for a reader deploying this elsewhere"). These docs use the
same placeholders: `192.0.2.x`, `/share/<BACKUP_VOLUME>`, `<MONITOR_REPO>`,
`<GITHUB_USER>`.

Two of those placeholders cannot appear in shell code — `<` and `>` are
redirection operators — so the two executable fixtures use synthetic volume
names instead. The pre-commit scanner (`~/.local/bin/check-secrets.sh`, the
operator's global tooling, installed as a hook in `.git/hooks/pre-commit`) cannot
tell those, or the fleet's own fixed mount points, from a real one, so the repo
declares its own design paths in a committed `.secretscan-allow`: one ERE per
line, matched against the SOFT half of the scan only. HARD findings and the
ENVFILE/KEYFILE checks are never allowlisted, and
`scripts/test-secretscan-allow.sh` proves it. Never put a credential in that
list, and never an entry broader than one mount point or one file.

- Backup-NAS admin SSH key: the site's standard admin key, shared with Storage-NAS
- VPU FFmpeg source: **`https://git.ffmpeg.org/ffmpeg.git`** (mainline,
  `FFMPEG_REPO` in `configs/rootfs/build-ffmpeg.sh`) at the pinned `FFMPEG_TAG`.
  The fork `jellyfin/jellyfin-ffmpeg` it replaced is no longer referenced
  anywhere — see item 2 under Key Constraints and `docs/11-os-ffmpeg-upgrade.md`.
- Jellyfin repo GPG key: retired with the server. The key
  (`https://repo.jellyfin.org/jellyfin_team.gpg.key`) lived only inside the
  installer that was deleted 2026-10-09; nothing on the fleet installs from that
  repo any more. The armhf trap it recorded is docs/08 item 30.
- uBoot source: mainline `https://source.denx.de/u-boot/u-boot`, tag
  `v2024.10`, `mx6cuboxi_defconfig`. The SolidRun tree has no
  `v2024.01-cubox-i` tag — its newest is `v2017.09-rc2` and it predates working
  TFTP distro boot here.

## Related Projects

- **sentinel**: the fleet monitor (`<MONITOR_REPO>/`) — health checks,
  the drift store and the dashboard. It watches this fleet and holds the
  private half of the keypair whose public half is `configs/rootfs/monitor_id.pub`.
  The dependency runs one way: the monitor may depend on the fleet, the fleet
  must not depend on the monitor (item 90).
- **qnap-pvr**: Existing TVH/postproc Docker stack on Storage-NAS.
  The CuBox plan READS from Storage recordings via NFS, does not modify.
- **local-rag**: n8n + Qdrant + Ollama stack, separately managed.
- **qnap-driver-builder**: NAS-side build tooling — the DVB kernel modules QTS's
  stock kernel omits.

## Important Notes for Future Modifications

When extending this plan:

1. **Adding a third CuBox** (e.g. cubox-3):
   - Pick IP outside existing reservations (next free: .65, .68, .69, .71+)
   - Add to `DEVICES` in `scripts/02-prepare-pxe.sh`
   - Add to the `ip_for()` case in `scripts/04-flash-cubox.sh` and
     `scripts/05-verify-boot.sh` (these use `case`, not `declare -A`, because
     macOS `/bin/bash` is 3.2 and has no associative arrays)
   - Add the device to the default target list in `05-verify-boot.sh`
   - Re-run `./scripts/02-prepare-pxe.sh` to write the new export line, then
     `./scripts/03-build-state.sh cubox-3 <IP>`
   - Update `docs/00-network-baseline.md` inventory table

2. **Rebuilding shared rootfs**:
   - Minimal rebuild: `./scripts/01-build-rootfs.sh` on the Mac. It wipes the
     `cubox-rootfs` volume and rebuilds from debootstrap, so this also discards
     the VPU FFmpeg layer added by `06-extend-rootfs-ffmpeg.sh`; re-run `06`
     afterwards. (`06` no longer installs a Jellyfin server — since 2026-09-25
     its step 1 REMOVES the retired one from a stale volume instead, so a volume
     that predates the retirement is cleaned rather than refused after the
     emulated FFmpeg build has been spent, item 71 — but it still builds FFmpeg,
     and it kept its `06` number when it dropped the misleading `-jellyfin` tail
     on 2026-10-09, because the number is what the docs and forensic items cite.)
   - With FFmpeg: `./scripts/06-extend-rootfs-ffmpeg.sh` extends the same volume in
     place and repackages the tarball. `--ffmpeg-only` is now the only real mode.
   - `./scripts/02-prepare-pxe.sh --deploy` uploads the tarball and swaps it in
     (atomic swap: `nfsroot.new` → `nfsroot`; never overwrite a live rootfs).
     This moves the previous tree to `nfsroot.old`, which is what makes a
     rollback possible — the swap *creates* it, so `nfsroot.old` is empty until
     the first deploy and must not be relied on before one.
   - `./scripts/02-prepare-pxe.sh` (the `setup` mode) re-extracts kernel, initrd
     and DTB into the TFTP root. **`--deploy` does not do this** — it only swaps
     the rootfs tree. Both modes are required, and the reboot must come after
     both: a new rootfs paired with the *old* initramfs boots the overlay path
     (item 22), and the old TFTP files are overwritten in place with no backup,
     so they are unrecoverable from the NAS once `setup` has run.
   - Reboot the CuBoxes; per-device state survives in `state/cubox-N/`

3. **Resetting a single CuBox**:
   - `rm -rf /share/<BACKUP_VOLUME>/cubpxe/state/cubox-N`
   - `./scripts/03-build-state.sh cubox-N <IP>`
   - Reboot device
   - What is lost is per-device identity (`/etc/hostname`, `/etc/network`, the
     SSH host keys) and the transcode worker's state — its strike ledger, its
     pass record, and its queue position. The worker re-derives all of that from
     the recordings tree and the config on the next pass.
   - To reset only configuration and keep the stored worker state, re-run
     `03-build-state.sh` without `--force`.
   - **Re-running `03-build-state.sh` against a box that is currently up
     invalidates that box's `/mnt/state` mount, and every failure is silent.**
     The script does `rm -rf "$STATE_DIR"` and recreates the tree, so the file
     handles the client cached now point at deleted inodes. Measured on cubox-1
     (2026-09-18): the next access returns

         cp: cannot stat '/mnt/state/...': Stale file handle

     Nothing warns you, and the damage is worse than one failed `cp`: every
     `cubox-state` unit is gated on `ConditionPathIsMountPoint=/mnt/state`, and a
     condition that is false is **not** a failure — so the 15-minute save timer
     and the shutdown save both stop running and report nothing. The box looks
     healthy while quietly persisting nothing.

     Either reboot the box (the boot hook mounts `/mnt/state` fresh) or cycle the
     mount in place:

         umount /mnt/state || umount -l /mnt/state
         mount -t nfs -o nolock,nfsvers=3 192.0.2.60:/cubpxe/state/cubox-N /mnt/state

     Note the asymmetry with `02-prepare-pxe.sh --deploy`, which renames
     `nfsroot` under a mounted client the same way — that one has not been
     observed to break anything, and this one has.

4. **Updating the image (the VPU FFmpeg, or anything else baked in)**:
   - Edit the shared rootfs only (no per-device changes needed)
   - `./scripts/06-extend-rootfs-ffmpeg.sh` re-runs the chroot build; `--ffmpeg-only`
     is now the only meaningful mode. Its step 1 no longer installs Jellyfin —
     it removes the retired server from a stale volume (item 71)
   - Then `02-prepare-pxe.sh --deploy` (rootfs) **and** `02-prepare-pxe.sh`
     (boot files), then reboot. See item 2 above.
   - The CuBox cannot `apt upgrade` itself: its rootfs is read-only over NFS

5. **VPU driver changes**:
   - Kernel modules are in shared rootfs `/etc/modules-load.d/cubox-vpu.conf`
   - The mainline i.MX6 VPU driver module is **`coda-vpu`** (V4L2 mem2mem; it
     appears as `coda_vpu` in `lsmod` and lives in
     `kernel/drivers/media/platform/chips-media/`). Its OF aliases include
     `fsl,imx6q-vpu` and `fsl,imx6dl-vpu`, so it binds the CuBox i4Pro's i.MX6Q.
     Note that plain `coda` is a **different, unrelated module** — the Coda
     distributed *filesystem* (`kernel/fs/coda/`) — so naming it loads the wrong
     thing or nothing at all. `/dev/vpu` and `/dev/galcore` are not mainline and
     should not be expected; the VPU surfaces as `/dev/video*`
   - Rebuild kernel + initrd if changing the module list, then redeploy
   - Test VPU via: `/usr/bin/ffmpeg -encoders | grep v4l2`


## Forensic lessons — items 6–96

Items 6–68 of "Important Notes" are **no longer in this file**. They moved
verbatim, numbering intact, to **`docs/08-forensic-lessons.md`** — ~515 KB, 96% of
what this file used to be. This file is injected into every session's context on
every turn, so carrying them here left no working headroom, and autocompact fired
every 45–100 seconds until the session died. Items 69+ were appended after the
move; new items go straight into that file. Item 98 is the newest.

**Paths inside those items are as-of-their-writing.** The monitor left this repo
on 2026-10-06, so an item naming `configs/monitor/…`, `scripts/15-deploy-monitor.sh`
or `scripts/test-monitor.sh` is describing history: those are now `app/…`,
`deploy.sh` and `test.sh` under `<MONITOR_REPO>`.

**They are not deleted and they are not optional.** Every `item N` citation in
the repo, in `README.md` and in this file still resolves:

```bash
grep -n '^22\. ' docs/08-forensic-lessons.md     # read item 22
```

Read the matching item **before** touching the area it covers — the index below
covers items 6 to 96, one row each, with 97 and 98 appended below the table. Do not read the file end to end.

A few are hard rules rather than history, because they describe mistakes that
have already been made twice on this project: **25, 45, 50, 51, 56, 57, 58, 64, 69, 72, 87, 93, 96**.

| Item | What it covers |
|---|---|
| 6 | Adding a chroot step to the rootfs build — three traps, all of which fail silently or with a misleading error. Read this before touching |
| 7 | The provisioning definition has one home — configs/rootfs/provision-rootfs.sh — and 01 copies it rather than generating its own. This was a duplicated |
| 8 | The QTS boxes run BusyBox userland, not GNU. Anything in 02-prepare-pxe.sh or 03-build-state.sh executes on Backup-NAS under QTS's BusyBox, and the two |
| 9 | configs/initramfs/initramfs.conf REPLACES Debian's stock file. It is sourced instead of it, not merged with it, so every variable mkinitramfs |
| 10 | Never build in a bind-mounted macOS directory. macOS APFS is case-insensitive by default. Two separate builds have now failed on this |
| 11 | Laying out a builder SD card (04-flash-cubox.sh --builder) — four traps, all measured on this Mac, each of which produces a card that looks plausible |
| 12 | The initramfs is klibc, NOT BusyBox — and that decides how you may patch it. initrd.img is built by mkinitramfs with MODULES=netboot, and its |
| 13 | A short ping window cannot tell uBoot from Linux — and neither can TTL. Two traps, both of which produced confident wrong answers here |
| 14 | The i.MX6 watchdog is the clock the whole netboot runs against. WDOG1 is enabled from power-on with the SoC default timeout of roughly 128s, and |
| 15 | fec is the CuBox's ethernet driver, it is a module, and nothing loads it by default. CONFIG_FEC=m, and the kernel is built without |
| 16 | The CuBox's PHY is an Atheros AR8035 and at803x is a third module nothing loads — this is what leaves eth0 up but mute. The driver is not |
| 17 | klibc's modprobe is driven by modules.dep; copying a .ko into a built initramfs is not enough. This is the trap that made the first |
| 18 | Getting eyes on a boot: there IS a serial console, and netconsole is the fallback when the adapter is not attached. Read the serial section first — |
| 19 | imx6q_cpufreq produces two different failures, and only one of them needs hands. They are easy to conflate because both present as "the box stopped |
| 20 | A QTS NFS export must be named the way showmount -e advertises it, and the wrong form fails only under NFSv3 — which is why it looked like a |
| 21 | net.ifnames=0 is not needed on this board, and it silently arms ifup@eth0.service against the kernel's ip= parameter. Two independent |
| 22 | A non-root user cannot read any file that lives on the NFS lower of the overlay — every such access fails with EOPNOTSUPP (Error 95). The same |
| 23 | The clock is months wrong at every boot, and it is a hard gate on the native build. There is no NTP client in the rootfs and no working RTC, so |
| 24 | Writability without overlayfs: /etc is a tmpfs seeded from a cpio archive the rootfs carries, and klibc's cpio can only extract. This is what |
| 25 | Inside scripts/01-build-rootfs.sh, the container body is a SINGLE-QUOTED string — one stray apostrophe ends the script. The body is passed as |
| 26 | Under set -o pipefail, producer \| grep -q pattern returns 141 even when grep MATCHED — and it reads as "the artifact is wrong". This aborted the |
| 27 | Two units run ifdown on eth0 during shutdown, and either one hangs the box forever — because / is NFS and ifdown flushes the address that carries it |
| 28 | pgrep -f PATTERN run over ssh host 'CMD' matches the shell running it, so the check reports "running" when nothing is. This is item 8's rule inverted |
| 29 | The native build path had never actually been run, and its first two steps failed on assumptions that only held under overlayfs. 07/08/native-build-worker.sh |
| 30 | Upstream dropped 32-bit ARM for the Jellyfin server at 10.10.7, and the repo still advertises armhf — so apt-get install jellyfin fails, and pinning only the |
| 31 | The native build path's first re-run exposed a family of idempotency bugs that a single run cannot reveal — and each one's error message named the wrong culprit |
| 32 | 07 reported a healthy FFmpeg build as dead, because ! remote CMD collapses "the answer is no" with "I could not ask". This is item 28's family — a check that cannot |
| 33 | The VPU FFmpeg build was correct and unreachable: nothing put $FFMPEG_PREFIX/lib on the loader path, and the verification that should have said so blamed the encoder |
| 34 | Jellyfin crash-looped every boot for two unrelated reasons, and both are consequences of the data directory being tmpfs. Neither is visible until the service |
| 35 | The VPU does not work, and every surface check on the fleet says it does. This is the fleet's entire purpose, so it is worth being blunt about the evidence |
| 36 | Six units fail on every boot, and all six are one fault: a path that needs to be writable is on the read-only NFS root. Nothing reports it, because a failed unit is |
| 37 | Jellyfin takes ~110 seconds from unit start to bind :8096, so any check that runs straight after a reboot reports a healthy box as broken. This is the fifth |
| 38 | The native worker's bind unmount is guarded with \|\| true, so a silent failure there ships a rootfs containing the build host's /proc and /sys. The worker tears down |
| 39 | The VPU transcodes exactly ONE 1080p stream, it runs at 0.35× realtime, and the harness that had been reporting on this was measuring nothing at all. This is the... |
| 40 | dmesg -c in a diagnostic destroys the evidence 05-verify-boot.sh grades on, and an apostrophe inside ${var:+word} ends the string even though it is double-quoted |
| 41 | A real recording transcodes at 0.30× realtime, the deinterlace is 58% of that cost — and the finding that matters is not the number, it is that Jellyfin is... |
| 42 | idet gives a different verdict for byte-identical frames depending on where they sit in its input, so a probe anchored at a seek offset measures the anchor as... |
| 43 | The initramfs was being generated three times per build, the guard against it had never executed once, and the two facts are coupled: silencing the extra... |
| 44 | The deploy path now gates itself, and writing that gate produced two more instances of the project's own oldest lesson — one of them a wrong path that failed... |
| 45 | Three hardening gates now stand between a bad change and a bad fleet, and all three were built because the checks that existed could only be run after the... |
| 46 | 05-verify-boot.sh reports false FAILURES, because every check is a bare if remote ... — so "the answer is no" and "I could not ask" share a branch. This is item... |
| 47 | 05-verify-boot.sh reported [FAIL] clock is out by 0h against a box whose clock was correct to within one second. Two clocks sampled at instants up to an hour... |
| 48 | curl's TFTP client understates this server by roughly 12x, and reading the TFTP phase off it inflated the boot's cost from 11 seconds to 74 and nearly reflashed... |
| 49 | The offline (batch) transcode pipeline works on real library content at 0.327x, and VPU decode is unusable for it — but not for any of the three reasons the docs... |
| 50 | The offline worker's probe ran the WHOLE FILE because its duration argument sized the watchdog and not the content — and the duration window it was then graded... |
| 51 | A find -printf '%s %P' record split by DEFAULT-FS awk silently truncates every path containing a space — and the truncation is a data corruption, not a display... |
| 52 | Every full-length batch transcode died at the END of the source, after ~92 minutes of work, and produced no artifact — because v4l2_m2m's drain path calls poll()... |
| 53 | mawk on armhf silently switches to scientific notation above 2^31, and the free-space guard read that string as a number — so the guard was disabled entirely on... |
| 54 | systemctl stop on the transcode worker was not durable: the Phase A activation drop-in resurrected it every ~15 minutes, and it did so mid-experiment. The fix is... |
| 55 | --dry-run wrote the record that --status reads, so the one mode whose whole contract is "claims nothing" caused the box to report a completed pass it had never... |
| 56 | A regression guard went stale when the fix it guarded changed, and its failure message named the ARTIFACT rather than itself -- so the repair it invited was to... |
| 57 | Every --help in this repo printed its own header by a LINE COUNT, and six of the eight were wrong -- five of them withholding or leaking real content, one of... |
| 58 | A verification grep is a RETYPING of the code it searches for, so item 45's rule governs it too -- and this one missed by a single backslash, reporting "the fix... |
| 59 | ENV_FAILURES was documented and reported as a per-PASS figure and was stored per-PROCESS, so two transient NAS failures latched a count of 2 that truncated every... |
| 60 | job() had six exits and exactly one of them was invisible to BOTH of the worker's escape hatches -- it burned no attempt and raised no environment failure -- so... |
| 61 | The transcode unit had no TimeoutStopSec, so every stop of an in-flight job was a guaranteed 90-second SIGKILL -- and the first reading of it was "an unexplained... |
| 62 | The transcode decision block in 05-verify-boot.sh had a third copy of item 46's collapse -- an empty SYNTAX read as "the file does not parse" -- and it was one... |
| 63 | systemctl show -p <Name> exits 0 and prints NOTHING for a property name that does not exist, so "this property is unset" and "I have never heard of that... |
| 64 | The per-device state export's copy of an artifact is byte-identical to the live box's BY CONSTRUCTION, so comparing the box against the NAS proves the delivery... |
| 65 | A log file in the worker's failed/ directory is written at JOB START and removed only on success, so its presence reads as "this file failed" on every job that... |
| 66 | status()'s "last pass:" line is structurally stale on this fleet, and it can describe a DIFFERENT source root than the box is working on. Two independent... |
| 67 | The plan's own Phase A acceptance gate — "one full pass with all counters non-zero" — is UNSATISFIABLE, and it was found by reading the counter code before... |
| 68 | worker.sh --status blocks for up to an hour on the pass lock, so the one command that reports what the box has done cannot answer while the box is doing it.... |
| 69 | The Jellyfin retirement was implemented as "stop installing", and the native path REUSES its tree — so the image would have booted the server every source file called retired. |
| 70 | The VPU deadlock's fix was documented as settled by inference, and the first controlled comparison falsified it: 16 deadlocks and 64 completes on the same source. The CMA capacity argument that would have cancelled the test was wrong, the operator's garbled-recording hypothesis was confirmed real and irrelevant, and the harness reporting on the encoder had been measuring the wrapper. |
| 71 | The emulated path's gate could only REFUSE a stale volume, and it refused after the hours-long emulated FFmpeg build had been spent — on a tree holding three EMPTY directories. `06`'s step 1 now removes the retired server using the same allow-list as the gate, and a name-scan that must not touch the bind-mounted `/build` needs `-xdev`. Also: `01 --fresh` is not the only thing that clears the volume — line 260 does it unconditionally, which corrected a wrong inference. |
| 72 | The Phase A fleet-coverage gate printed `Coverage is complete` and exit 0 while reporting `done 0` and `orphan 18` on a fleet with twelve published artifacts — and it had FIVE independent faults, each hiding the next. The done test joined two disjoint key spaces (`.ts` source rels against an `.mp4`-keyed map), so `done` was structurally 0 and every output was orphaned; the test fixture wrote its outputs from the SOURCE rels, so the "independent model" was the same rule typed twice and agreed with the bug for its whole life; `remote_run` accepted a stdin file it never used, so the audio rel list never reached the box; the stride filter `NR % s == 1` selects NOTHING at s == 1, which is the only value a 12-file library can reach; and an empty result was reported as "every sampled pair kept its audio stream count". Once those were fixed the comparison ran and FAILED all twelve on `stream=index`, which a four-program DVB multiplex duplicates once per program — ffmpeg's `-map 0:a` writing one track is the proof nothing was lost. A permanent false FAIL is worse than no check. Also found 2.14 GB of the buffer experiment's own output inside the Jellyfin-served tree, indexed by the media server. |
| 73 | Never unbind a DVB driver while a consumer holds the frontend open — and a container whose PID 1 cannot exit cannot be recovered without a reboot. Two oopses at the same instruction, and the unkillable-container state that followed. |
| 74 | `05-verify-boot.sh` took 30+ minutes per box because a watchdog written to bound a hung command added a flat 30 s to every call it wrapped: the watchdog subshell inherited the command substitution's pipe, and its orphaned `sleep` held the write end open. One redirect fixed it — 30+ min → 26 s, 40/40 checks still passing. Three theories falsified by measurement first, and the first reproduction missed it by omitting the caller's pipe. |
| 75 | A monitor check that reported one subject on its bad path and another on its good path opened an incident that could NEVER resolve: the key is `(target, check_id, subject)` and `sync_incident` matches on it, so cubox-1 showed five consecutive `ok` observations and a row still `open` with `resolved_at` NULL. A subject is part of the check's contract, not a message — and the property must be tested across EVERY path, since reverting only the unknown route kept the fail→ok round-trip test green. |
| 76 | `ConditionResult=no` is also systemd's default for a condition that was NEVER EVALUATED, so reading it without `ConditionTimestamp` made the fleet's known silent-persistence failure a permanent false FAIL on every box for the first ten minutes of every boot. What decided it was a stronger independent probe on the same box (`mountpoint`/`findmnt` both 0, and the sentinel check confirming the mount live) — when a field's "off" value is also its "never asked" value, it cannot be graded alone. |
| 77 | The per-device state save rsyncs `systemd/system` recursively out of the tmpfs `/etc`, so every unit the shared layer (T2) copies in is promoted into per-device state (T3) within 15 minutes and stops tracking the fleet — silently, and self-reinforcingly, because T3 wins on restore. A save that walks a tree cannot tell content that originated there from content copied into it; the layer that writes must declare its paths (`applied.files`) and the layer that persists must honour it. |
| 78 | "Apply shared, then per-device, both before sysinit" is unachievable: an `x-systemd.automount` attaches to `remote-fs.target.requires` (reached after sysinit, measured +5s), so a pre-sysinit reader finds the empty baked directory and **exits 0**. Running after sysinit instead inverts the precedence. Fixed by making the layers **disjoint rather than ordered** — precedence depends on a schedule you do not control, disjointness is a property of the content. |
| 79 | `/etc/fstab` is delivered WHOLE by the state export and wins over the image every boot, so adding a mount line to the image is a silent no-op on any box that has saved one (`fstab_md5 == state_fstab_md5`). Whether it works at all depends on `noauto`: those mounts are not in `local-fs.target`, so the restore's `daemon-reload` regenerates them before `remote-fs.target`. 03 now probes and warns (`--add-shared-mount`); the hard assertion belongs in `05-verify-boot.sh`. |
| 80 | A removal block that could never execute under an unconditional `rm -rf` — 12 mutation tests all went red because every one mutated a line the guard read; none asked whether the line could be **reached**. The fixture passed for the wrong reason too (the wipe, not the removal, deleted the planted paths). Rewritten to prove the wipe is total by planting a file no removal list mentions. An unreachable safety net reads as a guarantee and is why nobody writes the test that finds the real problem. |
| 81 | A test stub kinder than the real thing cannot fail: the ssh stub passed argv faithfully, and real ssh joins argv with spaces for the remote shell to re-split (so a multi-line argument arrives as four, and a trailing empty one vanishes). Fixing it exposed a defect hidden behind another defect, and proved the embedded-single-quote passing of the fstab line is load-bearing rather than decorative. A stub must reproduce the failure modes, not just the interface. |
| 82 | Modern `scp` (SFTP) canonicalizes the destination with `realpath` before transferring, and QTS's sftp-server (OpenSSH 7.6p1) returns ENOENT for a directory that does not exist yet — so it cannot upload a directory to the one path that matters, a new one, and says `path canonicalization failed`. The deeper defect was `02`'s step 1 never creating `shared/`; the seed step ran after seven correct steps and read as "the whole run is broken". Fixed with a protocol-independent pre-create (`scp -O` works and was rejected — deprecated, so it rots). The `shared` reachability gate belongs in step 4 because a missing layer makes the box record "unavailable" and **exit 0** (item 76). |
| 83 | Item 79's other half. Editing `/etc/fstab` in the **state export** is also a silent no-op, for the opposite reason: `save_etc()` copies the box's LIVE file over the export unconditionally and the shutdown save runs on every reboot, so a NAS-side edit is overwritten before the reboot finishes. Neither the image nor the export is where a mount change is written — the live file is, and the round trip is the delivery. But `03`'s `rm -rf` then breaks that save (ESTALE, and a false `ConditionPathIsMountPoint` is not a failure), so neither half is reliable alone: **write both, then reboot.** |
| 84 | Item 77's fix was deployed to both boxes, byte-identical to the repo, and removed nothing — it joined `"$STATE_DIR/etc/$rel"` on a relpath that already began `etc/`, so `_removed` stayed 0 and its log line never printed. The monitor's companion check had the same rule right (`/mnt/state/$rel`): two retypings of one rule, and the one that deletes was the wrong one. A verification that re-runs the code it checks agrees with any bug in that code. |
| 85 | The shared layer was a **one-shot** delivery: `applied` lives in persistent `/mnt/state` while its content lives in tmpfs `/etc`, so the `applied == current` skip fired on every boot after the first and re-delivered nothing — with the plan's PRIMARY check green and both boxes agreeing. Fixed by recording `boot_id`; **a record that outlives the thing it describes must record which boot it belongs to.** |
| 86 | `save_etc()`'s recursive `systemd/system` rsync promotes the WHOLE tree, not just the layer's files — distro masks, `getty.target.wants/`, every `cubox-state-*` unit, the applier's own units. So an edit to any **baked** unit has no effect on a box that has ever saved; the image is the fallback for a box that never has. `systemd/system` is currently both tiers at once — rule 1 violated inside one path; needs a split, not a deletion. |
| 87 | `cubox-shared-apply`'s pass gate was permanently true, because `worker.sh` held the pass lock for the LIFETIME OF THE PROCESS — so the T2 rollout delivered files the fleet never ran (92 deferrals in 23 hours against 262 passes on the same box). A belief already measured and documented in `boxfacts.sh`, re-stepped by the newest artifact. Fixed per-pass in `worker.sh`; the fix cannot deliver itself, so the first activation needs one manual restart per box. |
| 88 | The item-87 fix re-stepped the exact stderr trap its own file documents, one function below the paragraph warning about it — `exec 9>&- 2>/dev/null` mutes the shell permanently. A silent logger and a dead worker produce identical evidence; only a side-channel (a counter, a rate) can tell them apart. |
| 89 | `test-worker.sh`'s macOS shims SHADOW the real tools when the harness is run on the box: GNU `stat -f %m` broke `stall_watch`'s mtime half so the deadlock case spun two hours, and the `timeout` shim discards the duration, making every in-file bound vacuous. Neither host runs the whole file — 153 checks on the Mac, 136 on the box, and the two sets are disjoint at the gates. **"Green" names a host.** |
| 90 | `worker_drift` compared each box against a snapshot it CALLED "the repo" — `$MONITOR_DIR/expected/worker.sh`, written only by `15-deploy-monitor.sh` — so after the T2 migration (which changes `worker.sh` through `cubox-app activate`, a path that never goes past it) a correct check reported both boxes as the deviant for thirteen hours while the reference was the stale side. The first fix reported the reference's age with every verdict; the settled one (2026-10-06) deleted the reference outright and took BOTH digests from the box's own applied generation, because an age an operator has to interpret is still a second authority. The tempting alternative — having `16 --activate` refresh the snapshot — was rejected because it would make a rollout depend on the monitor. **A check may depend on the fleet; the fleet must not depend on the check.** |
| 91 | The two `claim = NOT YET IMPLEMENTED` notes in `checks.conf` prescribed a mechanism the work did not need — a store handle in `Context` for a two-sample comparison — and reading them as settled is what kept the checks deferred. Measurement replaced it: the worker deletes its temp on **every** path that ends a job (rename on success `worker.sh:967`, `rm` on failure `:989`), so a `.part` with **no pass in flight** is decisive on one sample; and `pass_lock` only became usable on 2026-10-01, when item 87 moved the lock from per-process to per-pass — the claim was written against a fleet that no longer existed, and nothing marks that. `lock_take()`'s truncate redirect also gives the pass start for free as the lock's mtime, which is the gate that keeps a never-cleared `run/<host>.job` from grading the *previous* pass. The 2026-09-26 capture already carried that false RED (heartbeat 4 h 58 m older than the pass that had just ended). **A note that says what must be built is a hypothesis, not a specification — re-derive the requirement from the code it describes.** |

| 97 | The fleet's "bit-corruption" was a decoder message read as damage: `non-existing SPS/PPS 0` means the decoder has not been handed a parameter set YET, which is what a recording that starts mid-GOP looks like — confined to the first ~0.9 s, universal across the library (a PUBLISHED file carries more of them than the failing one), and 0 `corrupt decoded frame` in all four files fully decoded. Transport is intact (0 continuity errors over 349 MB, against a control that reports 9 for 40 duplicated packets), the NFS bytes are md5-identical to the NAS's own, and the job died of item 52's drain deadlock at frame 13953 of ~14900 — at 64 AND 128 buffers. Both tuners are one WinTV-dualHD on the USB2 root hub with no reset in `dmesg` since boot. Three of the four questions were settled by asking whether a KNOWN-GOOD artifact produces the same message. |
| 98 | The item-52 encoder deadlock is **not** an EOF drain and **not** the capture pool: it stops at source ~558.5 s with ~34 s of *both* streams still to come, and 64 and 128 freeze at the same frame. The control that had "proved" the fix does not work was two arms launched in the same second on one box — a control that cannot fail proves nothing. Fixed by one output option, `-max_interleave_delta 1` (default 10 s), measured as a matched pair: the default wedges at frame 977 in `ppoll(-1)`, the option completes at frame 1852 rc=0 — and the **full source from the start** then runs to the end (frame 14828, rc=0, 595 s artifact) where the default never passes 13953. Mainline FFmpeg and the kernel are byte-identical here, so neither upgrade helps. Guarded by a presence-*and*-placement range check in `test-worker.sh`. |

### Keeping sessions alive — what costs context on every turn

Two things are re-injected into context on **every single turn**, and both are
under our control:

- **This file.** Anything long is reference material: put it in `docs/` and leave
  a path here. Never use an `@path` import — imports are expanded into context
  eagerly, which defeats the point. A plain `docs/08-forensic-lessons.md`
  pointer costs nothing; the model reads it only when it needs it.
- **The task list.** Every task's **full description** is re-sent every turn, not
  just its title. Keep the list to ~10 open tasks and each description to one or
  two lines. A 50-task list with paragraph descriptions costs ~15k tokens *per
  turn* — roughly a tenth of the window, spent before any work starts. Close or
  delete tasks that are done rather than leaving them to accumulate.

Long output belongs in a file, not in the transcript: redirect to
`/tmp/...` (or a repo path) and read back the lines that matter.
| 92 | A docstring said "severity is capped", the code never capped it, and the board carried a red nobody could clear: `storage\|tvh_response_ms\|tvh-http`, red, `unknown`, `resolved_at` NULL, 38 observations, on a TVH answering 401 in 3–5 ms. `sync_incident` has exactly one exit — a positive observation — and UNKNOWN deliberately freezes rather than resolves (asserted, so nobody "fixes" it), so a check that can no longer grade had no exit at all. Three faults each hiding the next: the unimplemented cap (a frozen red outranks every live red, since both readers sort `severity = 'red' DESC`); a row that failed again staying labelled `unknown`; and no operator exit whatsoever. `dismissed` is not `resolved` — `resolved_at` stays NULL, because "a human decided" is not "a measurement proved it". And a fix that does not reach the row it was written for is not a fix: the cap must re-assert on the already-frozen branch, not only on the open→unknown transition, or the live row stays red *with the fix deployed*. **Item 91 was a note about work not done; this is a note about behaviour not there. Both read as settled, and a claim about behaviour is a hypothesis until an assertion sits under it.** |
| 93 | The T1/T3 promotion is a **two-way loop**: the boot restore writes the export's copy over the live `/etc`, and the 15-minute save writes the live tree back — so an export promoted before item 86's fix landed re-promotes itself forever, and a hand-prune of a running box is undone inside one tick (measured: 57 entries → 0 → 57 in about a minute on cubox-1, while cubox-2 stayed empty). The discriminator I used to tell "re-promoted" from "the delete silently failed" was itself an instance of the hypothesis: I assumed the live `/etc` equals the image, which is exactly what the restore overwrites — one `cat` of the live file settled what no reasoning about the NAS could. And **four measuring tools agreed with the bug, each printing a specific wrong number**: BusyBox `find` has no `-mindepth`/`-maxdepth`, so the loop body never ran and reported `0 to delete` for 57 promoted paths (item 80's shape); `cmp` follows symlinks, and the `.wants` entries point at absolute `/lib/...` paths that resolve against the NAS's own filesystem, so 24 healthy paths read as drifted; and the prune counter incremented per candidate rather than per success, printing `pruned 57` for 56 items — the extra being the directory, deleted because the guard's glob required a leading component. **None was caught by re-reading its own output; each fell only to a second measurement through a different mechanism.** On a fleet whose tools are BusyBox, a foreign filesystem and a clock stuck at epoch, "measure it twice, differently" is not caution, it is the only method that has worked here. **FIXED and MEASURED 2026-10-04**: the item-86 split is live on both boxes, and both exports de-promoted themselves — 57 → 1, `de-promoted 56 image/layer-owned path(s)` — about ten minutes after boot, with nothing done by hand. All 57 were T1-owned; zero were T3. |
| 94 | A control is only a control if it differs from the treatment in exactly the variable under test. A self-inflicted regression in `cubox-shared-apply` — a dropped `\|\| true` on a `head`-into-`awk` pipeline that, under `set -o pipefail`, killed the applier **after** dropping paths and **before** writing the ownership record, i.e. it produced a HALF-APPLIED generation rather than any error naming `AUTHOR` — was reported as pre-existing, because the "pristine" isolation run reverted the fixture while still using the already-modified applier. Both arms carried the variable under test. Settled by a genuine three-way control (A original+pristine 94/0 = the true baseline, B fixed+fixed 94/0, C original+fixed 93/1 reproducing the live `box-a  2026-10-03T00:46:37Z` byte-for-byte) plus an `xtrace` wrapper that printed `+ author=` and then nothing. **When a test goes red after your own edit, the prior probability is you** — and note the delivery asymmetry: the display fix is live, while the applier's own fix is T1 and lands only at the next rebuild → `02 --deploy` → `02` → reboot. **A fix that has landed and a fix that has shipped are different states, and only one is visible in the repo.** |
| 95 | A diagnostic that runs through the same broken thing it is diagnosing cannot be believed — and this one asserted the opposite cause, confidently. `04-flash-cubox.sh` writes with `sudo dd`; when that failed its post-mortem dumped `lsof` (**also** under `sudo`), got nothing, read the silence as "no userland process holds the device", blamed the kernel, and told the operator to **eject the card and re-attach it**. Nothing had ever held the card; the real message — `sudo: a terminal is required to read the password` — had been printed once per retry and was never looked at. Three faults stacked: the retry loop **discarded stderr**, the only direct evidence; it retried a *permission* failure five times as though it were *contention*; and the `else` **asserted one cause** where "lsof names nothing" is equally consistent with "lsof never ran" (items 46/62, in the one place the collapsed branches need opposite remedies). Structural rather than careless: every step before the write runs unprivileged, so sudo's first real use is *after* the card is erased and partitioned. Step 4b now settles the privilege before the first write, the remedy follows the classified cause, and `scripts/test-flash-postmortem.sh` extracts `dd_failure_cause()` rather than retyping it (item 84). |
| 96 | `open(p, "w").write(open(p).read())` is a DELETION, not a no-op: Python truncates before it evaluates the argument, so the read returns `""`. A stray line of that shape, left at the end of a scratch script doing twelve legitimate edits, zeroed 60 KB of `docs/09-monitoring-system.md` two minutes after the move — and the next step then reported all thirteen of its replacement targets "not found" plus `no stale paths left`, because searching an empty file and searching a correct file for a string it lacks give the same answer. Recovery came from Claude Code's `~/.claude/file-history/<session>/<hash>@vN` (Time Machine had it too, but needs sudo), and was accepted only after md5 AND the sixteen `grep -n` anchors taken from the live file before the move agreed — the anchors were load-bearing, since the first transcript candidate was a 634-line revision from weeks earlier that would have passed a naive "it's back" check while reverting four days of edits. Two further lessons: the reasoning about the cause was WRONG (the line was believed to name the old path; reading the command back from the transcript settled it — a belief about your own past action is a hypothesis), and the repo had **no VCS**, which is why this was dangerous rather than annoying — `git init` shipped in the same change. Same change, second silent side-effect: `deploy.sh`'s `rsync --delete` never excluded `ssh/`, which was harmless only while the key lived in the source tree; moving the key out silently widened the blast radius. **A `--delete` is scoped by what exists on the source side.** |
