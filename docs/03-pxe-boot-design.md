# PXE / Network Boot Design for CuBox

> **This document is stale in three structural ways, and none is a detail.**
> It describes boot files delivered over **HTTP via thttpd**, a CuBox that runs
> **Docker**, and a Jellyfin server on that CuBox. None is current:
>
> - **TFTP, not HTTP.** The deployed `boot.scr` fetches `zImage`,
>   `imx6q-cubox-i.dtb` and `initrd.img` over TFTP from Backup-NAS, by bare
>   filename. The only thttpd on that box is bound to `127.0.0.1`. See
>   `configs/cubox-boot.cmd`, which is the authoritative boot script.
> - **No Docker on the CuBox.** Jellyfin was bare-metal. See
>   `docs/07-bare-metal-vs-docker-decision.md`, and the next bullet.
> - **No Jellyfin on the CuBox at all, since 2026-09-25.** The bare-metal server was
>   removed; the nodes are offline batch transcode appliances running
>   `configs/transcode/worker.sh`, and the containerized Jellyfin on Storage-NAS (`.53`)
>   serves the result. The boot path below is unaffected — it never depended on what ran
>   on top — but every "Jellyfin" in this document now means "the worker", and the VPU
>   FFmpeg it calls is still on the shared rootfs.
>
> It also predates the removal of overlayfs from the boot path. The current
> initramfs **never moves the root**: it mounts the NFS root read-only and places
> tmpfs over the writable paths. The runtime hook is
> `configs/initramfs/scripts/nfs-bottom/cubox-overlay`, and docs/08-forensic-lessons.md items 12,
> 14-16 and 24 are the record of how that boot path actually behaves — including
> several traps (klibc's mount dialect, the mandatory `imx2_wdt`/`fec`/`at803x`
> modules, the watchdog clock) that this document does not know about.
>
> The sequence below is kept as the original design record. For what is deployed,
> read `configs/cubox-boot.cmd` and the hook.

## Boot Sequence

```
┌────────────────────────────────────────────────────────────────────┐
│                  CuBox Power-On                                    │
└──────────────────────────┬─────────────────────────────────────────┘
                           │
                           ▼
┌────────────────────────────────────────────────────────────────────┐
│  Phase 1: SPL (Secondary Program Loader)                            │
│  - Reads SPL from SD card (offset 1KB)                              │
│  - Initializes DDR RAM                                              │
│  - Loads u-boot.img from SD card (offset 69KB)                      │
│  - Hands off to uBoot                                               │
└──────────────────────────┬─────────────────────────────────────────┘
                           │
                           ▼
┌────────────────────────────────────────────────────────────────────┐
│  Phase 2: uBoot (main bootloader)                                   │
│  - Reads boot-<cubox-id>.scr from the SD card's FAT partition       │
│  - Configures environment: serverip=192.0.2.60, ipaddr=192.0.2.66│
│  - TFTPs zImage, imx6q-cubox-i.dtb, initrd.img (BARE filenames)     │
│  - bootz with the per-device cmdline                                │
└──────────────────────────┬─────────────────────────────────────────┘
                           │
                           ▼
┌────────────────────────────────────────────────────────────────────┐
│  Phase 3: Linux Kernel boots                                        │
│  - Reads /proc/cmdline params from uBoot                             │
│  - Rootfs: root=/dev/nfs RO nfsroot=192.0.2.60:/cubpxe/nfsroot    │
│  - klibc's nfsmount mounts the NFS root read-only                   │
│  - The nfs-bottom hook seeds the tmpfs /etc, mounts the scratch     │
│    tmpfs layers, and nfsmounts state/cubox-N at /mnt/state          │
│  - run-init switches root; systemd starts                           │
└──────────────────────────┬─────────────────────────────────────────┘
                           │
                           ▼
┌────────────────────────────────────────────────────────────────────┐
│  Phase 4: systemd init (bare metal -- there is no Docker here)      │
│  - cubox-state-restore.service rsyncs /mnt/state into the live fs   │
│  - cubox-shared-apply.service applies the shared dynamic layer      │
│    from /mnt/shared into the tmpfs /etc, then daemon-reloads        │
│  - cubox-transcode.service starts                                   │
└────────────────────────────────────────────────────────────────────┘
```

**Phase 4 is where the four tiers meet, and the ordering is deliberate.** The
T3 restore runs first, then the T2 apply — late enough that `remote-fs.target` has
mounted `/mnt/shared` (an `x-systemd.automount` attaches to
`remote-fs.target.requires`, which is reached *after* sysinit). That order is
safe only because the two layers are **disjoint by contract**; see
docs/06-multi-cubox-architecture.md and docs/08-forensic-lessons.md item 78.

## Service Responsibilities

| Service | Host | Port | Purpose |
|---------|------|------|---------|
| uBoot bootloader | CuBox MicroSD | — | Load kernel + initrd over TFTP |
| opentftpd (QTS) | Backup-NAS .60 | 69 | Serve kernel + initrd + DTB |
| NFS server (QTS) | Backup-NAS .60 | 2049 | Serve `nfsroot` **ro**, `shared` **rw**, `state/cubox-N` **rw** |
| DHCP | Router (192.0.2.1) | 67/68 | Provide IP to CuBox + DNS |
| DNS | Router | 53 | Resolve names |

## Why TFTP, not HTTP

> **This section said "Use HTTP (thttpd on Backup-NAS)" and that was wrong on
> three counts, all measured.** Ports 80/8080/8081 on Backup-NAS are QTS Apache
> (the admin UI), and the only `thttpd` on the box listens on `127.0.0.1:58080`.
> uBoot's `load http` is **not a real command** — `tftp` is, and it is built in.
> And opentftpd is already there and already running under QTS.
>
> The transport is **TFTP**, served by QTS's own opentftpd, and the boot files are
> **bare filenames** because opentftpd's root *is* the `cubpxe-boot` share. See
> `configs/cubox-boot.cmd`, which carries the measurement in its header, and
> scripts/02-prepare-pxe.sh for the QTS constraint that the opentftpd "Root
> Folder" must name an SMB *share* rather than a plain directory.

## uBoot Script: boot.scr

The SD card holds a `boot-<cubox-id>.scr` compiled from a `boot.cmd` text file.
`configs/cubox-boot.cmd` is the checked-in template (`@PLACEHOLDER@` substitution
happens in `04-flash-cubox.sh`, which is what makes the server IP, the device IP
and `cubox.id` **T0** content).

```bash
# boot.cmd -- shape, not the literal file; see configs/cubox-boot.cmd
setenv serverip 192.0.2.60
setenv ipaddr 192.0.2.66
setenv netmask 255.255.255.0
setenv gatewayip 192.0.2.1

# Static IP for uBoot (DHCP is also possible but static is more reliable for debugging)
setenv loadaddr 0x10800000
setenv fdtaddr 0x18000000
setenv initrdaddr 0x20000000

# TFTP fetch -- BARE FILENAMES ONLY; opentftpd's root IS the boot share
if tftp ${loadaddr} zImage; then ... fi
if tftp ${fdtaddr} imx6q-cubox-i.dtb; then ... fi
if tftp ${initrdaddr} initrd.img; then ... fi

# Kernel cmdline -- RO, and the SHORT export path form
setenv bootargs "console=ttymxc0,115200 root=/dev/nfs ro nfsroot=${serverip}:/cubpxe/nfsroot,nfsvers=3,nolock,rsize=32768,wsize=32768 ip=${ipaddr}:${serverip}:${gatewayip}:${netmask}::eth0:off cma=256M cubox.id=cubox-1"

# Boot
bootz ${loadaddr} ${initrdaddr}:${filesize} ${fdtaddr}
```

Compile to `boot-<cubox-id>.scr`:
```bash
mkimage -A arm -O linux -T script -C none -n "CuBox network boot" \
  -d boot.cmd boot-<cubox-id>.scr
```

Three things in the snippet above are load-bearing and each fails silently if
changed: the **bare filenames** (a path makes opentftpd miss the file), the
**short export path form** `/cubpxe/nfsroot` rather than
`/share/<BACKUP_VOLUME>/cubpxe/nfsroot` (the real form resolves only under NFSv2, so
under `vers=3` it mounts the export *root* — docs/08 item 20), and **`ro`**
because writability comes from tmpfs, never from the root mount.

## Kernel Command Line Parameters

| Parameter | Purpose |
|-----------|---------|
| `console=ttymxc0,115200` | Serial console on i.MX6 UART0 |
| `root=/dev/nfs` | NFS as root filesystem |
| `ro` | Mount the NFS root **read-only**. This is the whole mechanism preventing a node from mutating the shared image, and it is why a CuBox cannot `apt install` into itself. (An earlier revision of this document said `rw`) |
| `nfsroot=serverip:path,nfsvers=3,nolock,...` | NFS path and options. Parsed by **klibc's `nfsmount`**, whose whole vocabulary is `hard nfsvers noac nocto nointr nolock retrans rsize soft timeo wsize`. `vers=` is a bad option and `tcp` is unsupported (klibc is UDP-only) — either one aborts the mount instantly and silently, with no packet sent |
| `ip=client:server:gw:mask::iface:off` | Static IP in uBoot environment |
| `cma=256M` | Reserved memory for VPU/GPU drivers |

## SD Card Layout (uBoot + boot.scr only)

```
/dev/sdX (MBR):
├── Offset 0:        MBR (auto-generated by macOS diskutil)
├── Offset 1KB:      SPL (Secondary Program Loader)
├── Offset 69KB:     u-boot.img (main bootloader)
└── Partition 1:     FAT32, label CUBOXBOOT, ~16MB
    ├── boot.scr     (compiled boot script)
    └── README.txt   (recovery instructions)
```

**Recommended card:** SanDisk Ultra 8GB or smaller. Speed class doesn't matter (only uBoot reads from it).

## DHCP Configuration

**CuBox needs static IP for NFS root.** Two approaches:

**Approach A (recommended): Router DHCP reservation**
1. Log into router (192.0.2.1)
2. Find DHCP reservation table
3. Add entry: MAC of CuBox → 192.0.2.66 (or .67 for cubox-2), hostname "cubox-1"

**Approach B: CuBox uses static IP via uBoot**
- Set `ipaddr=192.0.2.66` in boot.scr (already done above)
- Router DHCP still works for other devices

Either approach works. Approach A is preferred because:
- SSH clients can find the device by hostname
- Other services (DHCP option 66/67 if router supports) can be set up later

## TFTP Server (opentftpd) Configuration

> **Replaces an earlier "HTTP Server (thttpd)" section.** There is no HTTP boot
> path on this fleet, and there never was: `load http` is not a uBoot command,
> and Backup-NAS's thttpd is bound to loopback behind QTS Apache. The section is
> kept as a stub rather than deleted so the next person who goes looking for it
> finds the correction instead of a blank.

opentftpd is QTS's own service. `scripts/02-prepare-pxe.sh` drives it, and the
**QTS constraint** is what shapes the whole thing: opentftpd's "Root Folder" must
name an SMB **share**, not a plain directory, and it must be configured through
QTS's own mechanism rather than by starting a daemon behind QTS's back — the
latter does not survive a QTS restart.

```bash
# Where the boot files land, and why the names in boot.scr are bare:
#   /share/<BACKUP_VOLUME>/Public/cubpxe-boot/   <- the TFTP share
#   ├── zImage
#   ├── initrd.img
#   └── imx6q-cubox-i.dtb

# State of the server
ssh admin@192.0.2.60 'ps 2>/dev/null | grep -i opentftpd | grep -v grep'

# What is actually being served, against what the tree holds
./scripts/02-prepare-pxe.sh
```

**Do not measure the TFTP phase with `curl`.** curl's TFTP client understates this
server by roughly **12×**, and reading the boot's cost off it inflated an 11-second
boot to 74 seconds and nearly caused a needless reflash.
docs/08-forensic-lessons.md item 48.

## Fallback: Manual SD Card Boot

If network boot fails entirely, prepare a fully bootable SD card as fallback:

```bash
# On Mac
diskutil eraseDisk FAT32 CUBOXBOOT MBR /dev/diskN

# Write uBoot
sudo dd if=SPL of=/dev/rdiskN bs=1024 seek=1 conv=fsync
sudo dd if=u-boot.img of=/dev/rdiskN bs=1024 seek=69 conv=fsync

# Mount and add kernel, initrd, DTB
mount /dev/diskN /Volumes/CUBOXBOOT
cp zImage /Volumes/CUBOXBOOT/zImage
cp imx6q-cubox-i.dtb /Volumes/CUBOXBOOT/
cp initrd.img /Volumes/CUBOXBOOT/initrd.img

# boot.scr with local-boot script
cat > /tmp/boot.cmd <<'EOF'
setenv bootargs "console=ttymxc0,115200 root=/dev/mmcblk1p1 rw ip=dhcp cma=256M"
load mmc 1:1 ${loadaddr} /zImage
load mmc 1:1 ${fdtaddr} /imx6q-cubox-i.dtb
load mmc 1:1 ${initrdaddr} /initrd.img
bootz ${loadaddr} ${initrdaddr}:${filesize} ${fdtaddr}
EOF

mkimage -A arm -O linux -T script -C none -n "CuBox local boot" \
  -d /tmp/boot.cmd /Volumes/CUBOXBOOT/boot.scr

umount /Volumes/CUBOXBOOT
```

This works without any network — useful for field recovery.

**The card is index 1, in both numbering schemes, and neither is an off-by-one.**
The i.MX6Q exposes four SDHC controllers. The mainline `mx6cuboxi` DT keeps the
stock aliases — `mmc0 = usdhc1` (muxed to the eMMC this board does not populate),
`mmc1 = usdhc2` (the microSD) — and the kernel numbers `mmcblkN` by that same host
index. Host 0 is therefore claimed by an enabled-but-empty controller, uBoot's
`mmc 0` is that same empty controller, and the SD is 1 in both. Measured on
cubox-1, netbooted: `/dev/mmcblk1` exists, `/dev/mmcblk0` does not, while
`/sys/class/mmc_host/mmc0` and `mmc1` both do. This recipe said `mmcblk0p1` /
`mmc 0:1` for a long time and would have failed at the first `load` — in a
recovery procedure, which is where a wrong device name costs the most.

`p1` is right for both SD roles: a boot card is one whole-card FAT partition, and
a builder card's FAT is also p1 (the scratch ext4 the CuBox carves for itself is
p2).

## Verification

After boot, verify from Mac:
```bash
# SSH to CuBox
ssh root@192.0.2.66 'uname -a; findmnt -o TARGET,SOURCE,FSTYPE,OPTIONS | grep -E "nfs|tmpfs"; ip a'

# Or, in one go and with three-valued verdicts
./scripts/05-verify-boot.sh cubox-1
```

Expected:
- `uname -a` → Linux cubox ... armv7l
- `/` from `192.0.2.60:/cubpxe/nfsroot`, **`ro`**
- `/etc` tmpfs, seeded and **non-empty**
- `/mnt/shared` from `192.0.2.60:/cubpxe/shared`, `rw`
- `/mnt/state` from `192.0.2.60:/cubpxe/state/cubox-1`, `rw`
- `ip a` → 192.0.2.66 on eth0

`05-verify-boot.sh`'s verdicts are **three-valued**: `[ ok ]`, `[FAIL]` for a check
that ran and failed, and `[????]` for one that could not be run at all. Both
non-ok verdicts exit non-zero but mean different things — **`[FAIL]` is a real
fault on the box; `[????]` means re-run** (docs/08 item 46).

## Common Failure Modes

| Symptom | Cause | Fix |
|---------|-------|-----|
| uBoot stuck at "Loading kernel" | TFTP unreachable | `ps \| grep opentftpd` on Backup-NAS; `02-prepare-pxe.sh` reports what is actually served |
| "TFTP error: file not found" | A **path** in boot.scr, or the file is not in the TFTP share | Filenames must be bare; `02-prepare-pxe.sh` compares the tree against what is served |
| "NFS Mount failed" | NFS server not serving, or the export path form | `showmount -e 192.0.2.60`; the mount path must be the **short** form (item 20) |
| Kernel panic "VFS: Unable to mount root" | Wrong nfsroot cmdline | Same as above — a wrong path form under `vers=3` silently serves the export **root** |
| "No init found" | initramfs missing | Re-create initrd in the rootfs build, then redeploy — **both** `02 --deploy` and `02` |
| CuBox gets wrong IP | Boot param | Set the static IP in `boot-<cubox-id>.scr` — this is **T0**, a reflash, not a rebuild |
| Box boots but is a generation behind | `/mnt/shared` did not mount | `cat /mnt/state/fleet/shared-unavailable`; this is non-fatal by design |
