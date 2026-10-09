# Multi-CuBox Architecture — Four Tiers: Boot Card, Image, Shared Dynamic, Per-Device

## Why This Pattern

A single shared rootfs plus per-device state is the standard approach for
fleet-managed Linux nodes (CoreOS, Flatcar, RancherOS, most Kubernetes node
images). The insight is that **most of an OS install is identical across
devices** — kernel, libraries, package set — and only a tiny fraction needs to
differ: hostname, network config, service state. Separating the two lets you:

1. Update one rootfs and roll it out to N devices with a reboot
2. Keep per-device state isolated, with no cross-contamination
3. Store one Debian install (~1 GB) instead of N
4. Recover a device by resetting its state directory — destructive, but the
   state is reproducible from `scripts/03-build-state.sh`

There is a fourth tier now, and it exists because **the first point above is
also the problem**. "Update one rootfs and roll it out with a reboot" is the right
answer for a kernel or a library and the wrong answer for a shell script: it makes
every change to a unit or a config file cost a full rebuild, a redeploy and a
reboot of both boxes, which in practice means such changes stop being made. The
shared *dynamic* layer (T2, `/cubpxe/shared`) carries the things that are
identical across the fleet but change often — units, drop-ins, config, app trees —
and delivers them at apply speed with no rebuild and no reboot. What is left in the
image (T1) is what genuinely cannot arrive that way. The rule for deciding which
is which is the three questions under *Where a change belongs*.

> **This document previously described a per-device overlayfs.** That design is
> gone and must not come back: overlayfs over an NFSv3 lower makes every non-root
> read fail with `EOPNOTSUPP` (95), which broke `jellyfin.service` and `apt`.
> docs/08-forensic-lessons.md item 22 has the measurement matrix. Writability now comes from tmpfs;
> persistence comes from a state export that is rsynced in and out. See
> `docs/02-storage-nfs-design.md` for the concrete layout.

## Layering

Four tiers. The point of naming them is that **every new fact has one obvious
home, and the cost of changing it is decided by which home that is** — so a
change that should be cheap never gets made expensive by landing in the wrong
tier, and a change that must be baked in never gets mistaken for a runtime knob.

```
┌─────────────────────────────────────────────────────────────────┐
│  T0  SD card, per device          uBoot + boot.scr ONLY          │
│      server IP, cubox.id, nfsroot=, cma=       (reflash to change)│
└──────────────────────────┬──────────────────────────────────────┘
                           ▼
   ┌──────────────────────────┐      T1  read-only, shared by all nodes
   │  192.0.2.60:           │
   │    /cubpxe/nfsroot       │      /usr /lib /bin, kernel, modules,
   │        mounted at /      │      firmware, the initramfs AND the /etc
   └────────────┬─────────────┘      seed, the applier and its units
                │  the boot hook mounts tmpfs over these, in RAM:
                ▼
   ┌──────────────────────────┐      tmpfs -- RAM, does not survive a reboot
   │  /etc (seeded) /tmp      │      this is where T2 and T3 are DELIVERED to
   │  /var/tmp /var/log /build│
   └────────────┬─────────────┘
                │  two independent, DISJOINT sources feed the tmpfs /etc:
                ▼
   ┌──────────────────────────┐  ┌──────────────────────────┐
   │  192.0.2.60:           │  │  192.0.2.60:           │
   │    /cubpxe/shared        │  │    /cubpxe/state/cubox-N │
   │      mounted /mnt/shared │  │      mounted /mnt/state  │
   │                          │  │                          │
   │  T2  shared dynamic, rw  │  │  T3  per-device, rw      │
   │  fleet-identical units,  │  │  identity, ssh host keys,│
   │  drop-ins, config, apps  │  │  fstab, transcode state  │
   │  author + activate       │  │  restored + saved 15 min │
   └──────────────────────────┘  └──────────────────────────┘
```

**The bottom two tiers are the only ones that survive a reboot**; T1 is
overwritten wholesale by the next deploy, and T0 is a card you reflash. Anything
that must persist has to be written into T2 or T3.

T2 is what makes the fleet cheap to change: a unit, a drop-in, a config file or a
whole app tree published there reaches **both** boxes with no rebuild and no
reboot, applied by the 15-minute timer on a box nobody logged into. T1 keeps only
what cannot arrive that way — the kernel, the mountpoints, and the applier itself.

## Where a change belongs — three questions

Ask in this order; the first `yes` decides it.

1. **Does it change what happens before `/etc` exists, or the machinery by which
   anything else arrives?** Kernel, initramfs, the `/etc` seed, a mountpoint
   directory, the applier itself, anything that must be *built* (a package, a
   compiled binary) → **T1**. If it only changes *boot parameters* → **T0**.
2. **Is it identical on every box?** → **T2**.
3. **Is it different per box, or written by a box?** → **T3**.

`no` to all three means it is not fleet content — it belongs in `scripts/` as a
diagnostic.

### Five rules that override the procedure

1. **One path, one tier.** T2 and T3 must never name the same relative path, and
   `cubox-shared-apply` refuses a generation that collides with
   `/mnt/state/etc/`. *Precedence is fragile, disjointness is not.* This also
   removes the ordering problem entirely rather than solving it — see trap 2 below
   — and it is the only check that catches the T2→T3 promotion in trap 1.
2. **Text is copied, bulk is executed in place.** Units, drop-ins, config and
   scripts are copied into the tmpfs `/etc`, which keeps them immune to a NAS blip
   and keeps every existing absolute path
   (`ExecStart=/bin/bash /etc/cubox-transcode/worker.sh`) working untouched.
   Binaries and libraries live in `/mnt/shared/apps/<name>/` and execute in place
   with RPATH — the only mechanism that survives a tmpfs `/etc`. An app chosen for
   T2 must tolerate the image's `/usr`, `/etc` and locale trees; that is the price
   of not rebuilding.
3. **T2 is fleet-owned — never hand-edit it on a box.** `cubox-app activate`
   refuses unless the box is the designated author (`/mnt/state/fleet/author`), and
   refuses to reuse a generation number: editing an activated generation makes two
   boxes run different code under one number, and the drift check reads green.
4. **The applier is bootstrap, so it lives in T1.** It, its units, the
   `/mnt/shared` mountpoint and the fstab line are the mechanism by which
   everything else arrives. That is also why the `/etc` seed stays in the
   initramfs: *the fallback must not depend on the thing it is a fallback for.*
5. **"Stop delivering" is not "is not present."** Removing content from T2/T3
   requires **deleting** it there — item 69, where the Jellyfin retirement booted
   the retired server anyway. A file removed from T2 reverts to the T1 snapshot on
   the next boot unless it is **masked** (`ln -sf /dev/null` in the tmpfs `/etc`),
   which is the deletion mechanism for units.

### What it costs, stated rather than discovered

| Operation | Rebuild? | Reboot? | Blast radius |
|---|---|---|---|
| Fleet config or unit | no | no | both boxes, at apply speed |
| Add or update a fleet app | no | no | both boxes |
| Per-device parameter | no | no | one box |
| Rotate an ssh key | no | no | one box, or both |
| Change a mount | no | **yes** | one box |
| Add a mountpoint directory | **yes** | yes | both boxes |
| Kernel module / firmware / FFmpeg | **yes** | yes | both boxes |
| Boot parameters or IP | reflash | yes | one box |

### Three traps this shape exists to avoid

Each would have shipped a silent failure. All three are in
`docs/08-forensic-lessons.md` — items 77, 78 and 79.

1. **`save_etc()` promotes T2 into T3.** `configs/state/cubox-state` rsyncs
   `systemd/system` *recursively* out of the tmpfs `/etc`, so every unit the
   applier places there is copied into the per-device export within 15 minutes,
   becomes per-device, and stops tracking the shared layer — silently, and
   self-reinforcingly, because T3 beats T2 on restore. Fixed by removing the
   recorded `applied.files` from the state tree after the save.
2. **"Apply shared, then per-device, both before sysinit" is not achievable.** An
   `x-systemd.automount` unit attaches to `remote-fs.target.requires`, and
   `remote-fs.target` is reached *after* sysinit (measured +5 s). A pre-sysinit
   unit reading `/mnt/shared` hits the empty baked mountpoint directory, reads
   nothing, and **exits 0**. Running after sysinit instead *inverts* the
   precedence. Rule 1 is the fix: disjointness makes the ordering unnecessary, so
   the applier can run where it is safe.
3. **A new fstab line is a silent no-op on both boxes.** `/etc/fstab` is delivered
   *whole* by the state export and wins over the image, and `03-build-state.sh`
   preserves an existing state fstab and never writes one. Adding the line to the
   image changes nothing on a box that has already saved an fstab. It must be
   added to `state/cubox-N/etc/fstab` on the NAS — which is what
   `03-build-state.sh --add-shared-mount` exists to do, and what its warning is
   for when the flag is not given.

## What Lands Where

| Path | Tier | Why |
|---|---|---|
| the VPU FFmpeg (`/usr/bin/ffmpeg`, libs in `/usr/lib/arm-linux-gnueabihf/`) | T1 | identical on every node; the transcode worker is its only caller. It is also T1's build-time snapshot of what now lives in T2 and is edited on a box |
| `cubox-shared-apply`, `cubox-app`, their units and the timer | T1 | bootstrap — the mechanism by which T2 arrives cannot itself arrive via T2 |
| `/mnt/shared` (the mountpoint **directory**) | T1 | a read-only root cannot create it and a `.mount` unit cannot either; `_mount_tmpfs` refuses to create a missing directory |
| `/etc/hostname`, `/etc/hosts` | T3 | must differ |
| `/etc/network/interfaces` | T3 | must differ — see the warning below |
| `/etc/fstab` | **T3** | delivered *whole*; wins over the image every boot (trap 3) |
| SSH host keys, `authorized_keys.d/` | T3 | must be stable per device; the *mechanism* (`AuthorizedKeysFile` with two paths) is T1 |
| `/etc/cubox-transcode/worker.sh`, its unit, `transcode-ctl` | **T2** | fleet-identical, and the whole point of the layer: a worker change must not cost a rebuild. T1 still carries a copy as a box-with-no-state fallback (rule 4) |
| `/mnt/state/transcode/` | T3 | the worker's durable state: shard, skip list, logs, pass records |
| `/mnt/state/fleet/applied`, `applied.files` | T3 | what this box last applied, and which paths are the applier's to own |
| `/etc/modprobe.d/cubox-cpufreq.conf` | T1 **and** boot hook | a failed `/etc` seed must not reintroduce the item-19 CPU wedge |
| `/var/lib/systemd/` | tmpfs (RAM) | not state — nothing in it needs to survive a reboot. It exists because `linger`, `rfkill`, `backlight`, `pstore` and `timesync` are all `StateDirectory=` users and the root is read-only (docs/08-forensic-lessons.md item 36) |
| masked units (`/etc/systemd/system/*` → `/dev/null`) | T1 | `logrotate`, `dpkg-db-backup`, `apt-daily` and `apt-daily-upgrade`, each with its timer — seven symlinks. They are Debian housekeeping that cannot work on a read-only root: there is nothing to rotate in a tmpfs `/var/log`, nothing to back up in a dpkg database that can never change, and nothing to upgrade in a rootfs updated by rebuilding it. Masked, not given storage |

> **Rows removed 2026-09-25, with the bare-metal Jellyfin server:** `/usr/bin/jellyfin`,
> `/etc/jellyfin/` (state), `/var/lib/jellyfin/` (tmpfs + state), `/var/log/jellyfin/`
> (tmpfs). The VPU FFmpeg row above stays — it is the one artifact from that
> configuration the fleet still depends on.
>
> An earlier revision of this note claimed `scripts/03-build-state.sh` still writes a
> `jellyfin.service.d/override.conf` into the export and that it should be deleted.
> **That was wrong, and it was wrong in the direction that costs work:** the script
> writes exactly two drop-ins, `ifup@eth0.service.d/override.conf` and
> `networking.service.d/override.conf`, and both are the live item-27 shutdown-hang
> fix — deleting either would hang every reboot. There was never a Jellyfin override
> to remove. The claim was made by pattern-matching the word `override.conf` rather
> than reading the two paths, which is docs/08-forensic-lessons.md item 58's family:
> an assertion about code that is a guess about the code instead of a reading of it.

**There is no whiteout mechanism, so a file cannot be "deleted per device" the
way an overlay allowed.** This has a real consequence: the state restore
(`restore_etc()` in `configs/state/cubox-state`) rsyncs *without* `--delete`, and
neither does the boot hook's `/etc` seed. A file written into `/etc` by the hook
or by provisioning is therefore **not removed** by emptying it out of the state
export on a box that has already booted with it. Removing something from `/etc`
means changing the thing that writes it, not just the state directory. See
docs/08-forensic-lessons.md item 27.

## Boot Process

```
1. CuBox power-on
2. i.MX6 boot ROM loads SPL from the SD card; SPL loads u-boot.img
3. uBoot runs boot-<cubox-id>.scr, which TFTPs zImage, imx6q-cubox-i.dtb and
   initrd.img from Backup-NAS -- bare filenames, no paths
4. bootz with the cmdline, which carries everything per-device:
       root=/dev/nfs ro
       nfsroot=192.0.2.60:/cubpxe/nfsroot,nfsvers=3,nolock,...
       ip=<addr>:<server>:<gw>:<mask>::eth0:off:<dns>
       cma=256M  cubox.id=cubox-N
5. initramfs: klibc's nfsmount mounts the NFS root read-only
6. /scripts/nfs-bottom/cubox-overlay runs (registered by the ORDER file that
   mkinitramfs generates at build time):
     a. mounts a tmpfs over /etc (64M) and extracts the cpio seed into it
     b. mounts the scratch tmpfs layers:  /tmp (128M, 1777)
                                         /var/tmp (64M, 1777)
                                         /var/log (64M)
                                         /build (64M)
                                         /var/lib/systemd (16M)
     c. writes the cpufreq mask into the seeded /etc
     d. nfsmounts state/cubox-N at /mnt/state -- non-fatal if absent

   The sizes are CUBOX_*_SIZE env overrides with those defaults. `/var/lib/systemd`
   is the one that is easy to lose: it is not scratch space, it is the set of
   `StateDirectory=` paths that four units need in order to start at all, and
   without it `systemd-logind` and `systemd-timesyncd` fail with
   `status=238/STATE_DIRECTORY` while the box otherwise looks healthy. See
   docs/08-forensic-lessons.md item 36.

   /mnt/shared is DELIBERATELY NOT mounted here. The hook's design principle is
   that the worst case is a box that boots with one path read-only; a second
   blocking NFS mount in /init trades that away for nothing, and cubox-shared-
   apply mounts it later, under timeout 20, and records a failure rather than
   failing the boot. See the comment at the mount list in
   configs/initramfs/scripts/nfs-bottom/cubox-overlay.
7. run-init -> systemd starts on the read-only root with tmpfs over it
8. cubox-state-restore.service rsyncs /mnt/state into the live filesystem and
   reloads systemd (files it delivers into /etc/systemd/system would otherwise
   sit unread -- docs/08-forensic-lessons.md item 27)

   The T3 restore and the T2 apply are ORDERED but not dependent: cubox-shared-
   apply runs After=cubox-state-restore.service, Before=basic.target. The order
   is what puts it late enough for remote-fs.target to have mounted /mnt/shared
   (trap 2); it is safe to order them only because the two layers are disjoint
   by contract, so neither can overwrite the other.
9. cubox-shared-apply.service applies the current T2 generation into the tmpfs
   /etc, then daemon-reloads
10. cubox-transcode.service starts (jellyfin.service did until 2026-09-25)
11. cubox-state-save.timer saves back every 15 minutes; the shutdown unit does
    the same at poweroff, and cubox-shared-apply.timer re-converges T2 at
    OnBootSec=6min and every 15 minutes after
```

The address, netmask, gateway and DNS all arrive on the kernel command line, not
from `/etc/network/interfaces`. That matters for shutdown — see the eth0 warning
under Operational Considerations.

## What This Looks Like at Runtime

```bash
ssh root@cubox-1

findmnt -o TARGET,SOURCE,FSTYPE,OPTIONS | grep -E 'nfs|tmpfs'
# /                192.0.2.60:/cubpxe/nfsroot        nfs    ro     (T1)
# /etc             tmpfs                               tmpfs  (seeded)
# /tmp /var/tmp /var/log /build                       tmpfs
# /mnt/shared      192.0.2.60:/cubpxe/shared         nfs    rw     (T2)
# /mnt/state       192.0.2.60:/cubpxe/state/cubox-1  nfs    rw     (T3)
# /mnt/recordings /mnt/transcoded                      nfs    (from Storage-NAS)

# Per-device:
hostname                                    # cubox-1
cat /etc/hostname

# Shared, from the image:
ls /usr/bin/ffmpeg                         # from the NFS root

# Shared, dynamic:
cat /mnt/state/fleet/applied                # the generation this box applied
cat /mnt/shared/current                     # the generation the fleet is on
ls /mnt/shared/generations/                 # immutable snapshots; never reuse a number
md5sum /etc/cubox-transcode/worker.sh       # delivered by T2, not by the image
```

The `ro` on `/` is **client-side**. The export itself is `rw`; the mount is what
makes it read-only. That is the whole mechanism preventing a node from mutating
the shared image, and it is why a node cannot `apt install` anything into itself.

`/mnt/shared` and `/mnt/state` are the two **disjoint** writable sources. If you
find yourself comparing `applied` against `/mnt/shared/current` and they agree,
that is not evidence the rollout worked — that is the box reporting on itself.
The comparison that can fail is the box against the **repo**
(docs/08-forensic-lessons.md item 64).

## Adding a Third CuBox

1. **Pick an IP outside the existing reservations.** Next free: `.65`, `.68`,
   `.69`, `.71+`. `.64` is the start of Docker's macvlan DHCP pool and **cannot**
   be used. (An earlier revision of this document suggested `.63` — that is
   homeassistant.)
2. Add the device to `DEVICES` in `scripts/02-prepare-pxe.sh` and re-run it. It
   creates `state/<id>` and writes the export.
3. Add the device ID to the `case` statements in `scripts/04-flash-cubox.sh` and
   `scripts/05-verify-boot.sh` — these use `case`, not `declare -A`, because
   macOS `/bin/bash` is 3.2 and has no associative arrays. Also add it to the
   default target list in `05-verify-boot.sh`.
4. `./scripts/03-build-state.sh cubox-3 192.0.2.68`
5. `./scripts/04-flash-cubox.sh cubox-3`
6. Boot and `./scripts/05-verify-boot.sh cubox-3`

No rootfs rebuild required. CLAUDE.md "Important Notes" item 1 is the checklist
of record if these ever disagree.

**A third box needs no T2 work at all.** The shared layer is fleet-wide: it is
already on the NAS and the new box applies it on its first boot like any other. It
does need its own `/mnt/shared` line in its state fstab, which it gets from the
image on a first boot and which `./scripts/03-build-state.sh cubox-3 192.0.2.68`
will verify (`--add-shared-mount` if it is missing).

## Changing the Fleet — the cheap path first

Most changes should not touch the image at all. Before rebuilding anything, apply
the three questions in *Where a change belongs*: if the answer is T2 (identical on
every box) or T3 (per-device), the change is minutes and needs no reboot.

```bash
# T2 -- a unit, a drop-in, a config file, a whole app tree
./scripts/16-fleet-rollout.sh --status          # which box is on which generation
cd /mnt/shared/generations && ...               # author on the designated box
cubox-app stage <name> <dir> && cubox-app activate --new

# T3 -- a per-device parameter
$EDITOR .../state/cubox-1/etc/...               # on the NAS
ssh cubox-1 systemctl restart cubox-state-restore.service

# T1 -- only for the kernel, a module, firmware, FFmpeg, a mountpoint dir,
#       or the applier itself
```

## Updating the Shared Rootfs

```bash
# Preferred, once a CuBox netboots: build on the device, then publish
./scripts/07-build-native.sh cubox-1
./scripts/08-publish-rootfs.sh cubox-1

# Fallback with no CuBox up: build on the Mac under Docker + qemu (hours)
./scripts/01-build-rootfs.sh
./scripts/02-prepare-pxe.sh --deploy
```

Then **both** boot-file steps and a reboot:

```bash
./scripts/02-prepare-pxe.sh --deploy    # rootfs swap (nfsroot -> nfsroot.old)
./scripts/02-prepare-pxe.sh             # kernel/initrd/DTB into the TFTP root
```

Both modes are required, and the reboot comes after both. `--deploy` alone
leaves the new rootfs paired with the old initramfs. The TFTP files are
overwritten in place with **no backup**, so they are unrecoverable from the NAS
once the second command has run.

Per-device state is untouched by a rootfs update — it lives in a different
directory and is restored at boot.

**Rollback** is `nfsroot.old`: re-running `--deploy` against the previous tarball
and re-extracting the previous kernel/initrd/DTB restores the old boot path.
`nfsroot.old` is created *by* the swap, so it does not exist until the first
deploy has run.

## Resetting a CuBox

```bash
# On the NAS
rm -rf /share/<BACKUP_VOLUME>/cubpxe/state/cubox-1
./scripts/03-build-state.sh cubox-1 192.0.2.66
ssh root@192.0.2.66 reboot
```

What is lost is the worker's own state — shard config, skip list, pass records. To
keep that and reset only the rest, re-run `03-build-state.sh` **without** `--force`
— it preserves `transcode/`. (It preserved the Jellyfin library as well until
2026-09-25, when that went with the server.)

> **Do not run `03-build-state.sh` against a box that is currently up.** The
> script does `rm -rf "$STATE_DIR"` and recreates the tree, so the box's cached
> file handles point at deleted inodes and the next access returns
> `Stale file handle`. Worse, every `cubox-state` unit is gated on
> `ConditionPathIsMountPoint=/mnt/state`, and a condition that is false is **not
> a failure** — so the save timer and the shutdown save both stop running and
> report nothing. The box looks healthy while quietly persisting nothing.
> Reboot it, or cycle the mount by hand. CLAUDE.md Key Constraint 3 has the recovery.

## Why NOT Use Docker

Docker would solve this differently: each CuBox runs containers off a base image.
Considered and rejected — `docs/07-bare-metal-vs-docker-decision.md` has the full
rationale. In short:

| Factor | Docker | This design |
|---|---|---|
| RAM overhead | +150-200 MB (daemon) | ~0 |
| Disk overhead | image layers (~600 MB) | one shared rootfs |
| Boot time | +5-10 s (image extract) | +1 s (tmpfs mounts) |
| Update mechanism | rebuild + pull image | tarball to NFS, reboot |
| NFS storage driver | `vfs` only (slow) | native NFS |
| VPU access | device passthrough + cgroup | direct `/dev/video*` |
| Recovery | `docker compose up` | reboot (re-seeds tmpfs) |
| Jellyfin NFS data dir | forbidden | forbidden (equally) |

Note the last row: **Jellyfin refuses a network data directory regardless of how
it is packaged.** Docker buys nothing there while costing ~150 MB of the 2 GB
budget, on a board whose entire purpose is a memory-hungry transcoder.

> **The last row is moot as of 2026-09-25** — there is no Jellyfin on the CuBox to have a
> data directory. It is kept because the row is what decided the question, and because the
> constraint is upstream's and would return with any Jellyfin put back on these boxes. The
> rest of the table still holds: the fleet is bare-metal, with no Docker daemon.

## Operational Considerations

### Jellyfin persistence — retired 2026-09-25

`/var/lib/jellyfin` held the SQLite databases, plugin data, metadata and
subtitles. It was tmpfs, so it was lost on reboot unless the state export caught
it — `cubox-state-save.timer` every 15 minutes plus a shutdown save, with a hard
power cut losing up to 15 minutes of library changes. That was the accepted trade
for keeping the databases off NFS, which Jellyfin forbids outright. **None of it
exists any more**: the mount is gone, `/etc/jellyfin` is no longer state-managed,
and the containerized Jellyfin on Storage-NAS keeps its own data.

### `system.xml` and the data directory must ship together — retired 2026-09-25

`IsStartupWizardCompleted` in `/etc/jellyfin/system.xml` was an **assertion** that
a populated data directory exists, not a preference. Those two artifacts were one
thing split across two restore paths, and `true` with an empty data directory
crash-looped Jellyfin on `no such table: ActivityLog`. The fix was that
`scripts/03-build-state.sh` preserved the box's own `system.xml` rather than
regenerating it — the running server owns that flag and the build script must not
have an opinion. docs/08 item 34. Both artifacts went with the server, and the
lesson is preserved in `03-build-state.sh` itself, where the pairing note sits
next to the preserved-together rule that now governs the worker's own config.

### Logs

Everything under `/var/log` is tmpfs and is lost on reboot. journald is
configured `Storage=volatile` with a 32M cap, which is not merely a preference —
a second copy on disk is impossible when `/` is read-only.

### eth0 must not appear in `/etc/network/interfaces`

The address arrives on the kernel command line, so ifupdown has nothing
legitimate to do with `eth0`. Two units run `ifdown` at shutdown —
`ifup@eth0.service` and `networking.service` — and both issue an
`ip -4 addr flush dev eth0`, which removes the address carrying the NFS root.
PID1 then blocks forever on a dead root filesystem, and the box never reaches
`systemd-shutdown`. The file must contain only:

```
auto lo
iface lo inet loopback
```

This is not a theoretical hazard; it hung `systemctl reboot` on cubox-1 until it
was found. docs/08-forensic-lessons.md item 27. Recovery when it does hang is SysRq-B over the
serial console (item 18).

### NFS write performance

Only the state export and the worker's completed output files are written over NFS.
The state export is written asynchronously on a timer rather than on the hot path;
the output files are large and sequential, which is what NFS does best. Nothing
latency-sensitive touches NFS, and the media library is read-only. (This paragraph
used to cite Jellyfin's tmpfs databases; they went with the server, 2026-09-25.)

### Kernel compatibility

Every node runs the same SoC, so one initramfs and one rootfs serve the whole
fleet. Adding a different SoC would require separate builds — the initramfs
module list in `configs/initramfs/modules` is board-specific (item 15).

### The SD card has two roles

A **boot** card is the whole card as FAT and stores nothing but `boot.scr`. A
**builder** card has a small FAT p1 and the rest unallocated, so the CuBox can
create its own ext4 scratch partition for the native build. macOS cannot create
ext4, which is why the space is left unallocated rather than pre-formatted. 8 GB
is the minimum for a builder card; 16 GB is comfortable. docs/08-forensic-lessons.md item 11.

## Implementation Summary

On Backup-NAS:

| Path | Purpose | Tier |
|---|---|---|
| `/share/<BACKUP_VOLUME>/cubpxe/nfsroot/` | shared RO Debian (~1 GB) | T1 |
| `/share/<BACKUP_VOLUME>/cubpxe/shared/` | shared RW dynamic layer: `generations/<n>/`, `current`, `apps/` | T2 |
| `/share/<BACKUP_VOLUME>/cubpxe/state/cubox-N/` | per-device persistence (~100 MB) | T3 |
| `/share/<BACKUP_VOLUME>/cubpxe/images/` | backup storage | — |
| `/share/<BACKUP_VOLUME>/Public/cubpxe-boot/` | TFTP root: zImage, initrd.img, DTB | T1 |

On each CuBox SD card: SPL + `u-boot.img`, and a FAT partition holding
`boot-<cubox-id>.scr`. A boot card is a few MB of actual content.

## Trade-offs vs Alternative Designs

### Alternative 1: Full local install per CuBox
- Pros: no network dependency at boot
- Cons: N× the storage, updates require per-device action, and the whole point of
  the fleet is that the images are identical

### Alternative 2: Docker per CuBox
- Pros: familiar pattern, image-based updates
- Cons: ~150 MB RAM for the daemon, `vfs`-only NFS storage driver, VPU
  passthrough complexity. See `docs/07-bare-metal-vs-docker-decision.md`.

### Alternative 3: iSCSI root instead of NFS
- Pros: block-level access, behaves more like local disk
- Cons: more server-side complexity than NFS, and lock-step updates are harder.
  It would also not have avoided the overlay defect — that was about layering,
  not about the transport.

### Alternative 4: overlayfs over NFS (the previous design)
- **Retired.** Broke every non-root read on the box. docs/08-forensic-lessons.md item 22.

**Chosen: read-only NFS root + tmpfs writable paths + a shared dynamic layer + a
per-device state export.**

## References

- Debian NFS root (KNRoot): https://wiki.debian.org/NFS/KNRoot
- `configs/exports` — what QTS actually serves, and why `/etc/exports` is not it
- `docs/02-storage-nfs-design.md` — the concrete mount layout
- `configs/shared/cubox-shared-apply` — the applier, with the disjointness
  contract and the "rename, never truncate" requirement in its header
- `configs/shared/cubox-app` — the authoring surface (`stage`/`activate`/`rollback`)
- docs/08-forensic-lessons.md item 22 — why there is no overlay here
- docs/08-forensic-lessons.md items 77–79 — the three traps the four-tier shape
  exists to avoid: the T2→T3 promotion, the unachievable ordering, and the
  fstab-wins-over-image no-op
