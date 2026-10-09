# NFS Design — Shared Rootfs, Shared Dynamic Layer, Per-Device State

There is **no overlay** in this design and there has not been since the fix for
docs/08-forensic-lessons.md item 22. Earlier revisions of this document described per-device NFS
"overlay" directories stacked under an overlayfs; that design was never deployed
in its overlayfs form and is now removed. Do not reintroduce it — an overlay over
an NFSv3 lower makes **every** non-root read on the box fail with `EOPNOTSUPP`
(95), which is what broke `jellyfin.service` and `apt`'s `_apt` sandbox. The
full measurement matrix is in docs/08-forensic-lessons.md item 22.

Writability now comes from **tmpfs mounts placed by the boot hook**, and
persistence from a per-device **state export** that is rsynced in at boot and out
on a timer. Neither is an overlay layer.

## Architecture

```
Backup-NAS (192.0.2.60)

/share/<BACKUP_VOLUME>/cubpxe/            <- the NFS export (a QTS SHARE)
├── nfsroot/                       <- shared Debian rootfs, mounted ro at /
│                                     T1: kernel, modules, firmware, the /etc
│                                     seed, the applier. Rebuild to change
├── nfsroot.old/                   <- previous rootfs; rollback target (created
│                                     by the atomic swap, empty until one runs)
├── nfsroot.new/                   <- staging during a deploy
├── shared/                        <- T2: fleet-identical, changeable live,
│   ├── generations/0000/          │   mounted rw at /mnt/shared. No rebuild,
│   ├── generations/0001/          │   no reboot. IMMUTABLE once activated --
│   ├── current                    │   never reuse or edit a generation number
│   └── apps/                      └─  binary trees, executed in place with RPATH
├── state/
│   ├── cubox-1/                   <- T3: per-device persistence, rw at /mnt/state
│   └── cubox-2/
└── images/                        <- backup storage

/share/<BACKUP_VOLUME>/Public/cubpxe-boot/   <- TFTP root (opentftpd)
├── zImage
├── initrd.img
└── imx6q-cubox-i.dtb
```

The TFTP root is a **separate share** from the export, and the boot files are
bare filenames inside it (docs/08-forensic-lessons.md item 8 covers why: BusyBox `tftp` on the
client side and opentftpd's root being the share itself).

## NFS Exports

The authoritative description of what QTS actually serves — including why
`/etc/exports` is *not* the source of truth on this box — is the header of
`configs/exports`. Read that before changing anything here; it is long because
each claim in it was measured.

In summary, QTS exports exactly one path, configured through its own INI
mechanism (`/etc/config/nfssetting`, driven by `scripts/02-prepare-pxe.sh`):

```
/share/<BACKUP_VOLUME>/cubpxe    <world>(rw,async,wdelay,insecure,no_root_squash,no_subtree_check)
```

The CuBox never mounts that path. It mounts **three subdirectories**:

| Client mount | Export subpath | Options |
|---|---|---|
| `/` | `nfsroot` | `nfsvers=3,nolock,rsize=32768,wsize=32768`, mounted **`ro`** |
| `/mnt/shared` | `shared` | `vers=3,tcp,rw,soft,timeo=50,retrans=2,nolock,noauto` |
| `/mnt/state` | `state/cubox-N` | `nfsvers=3,nolock`, **`rw`** |

`shared` needs **no `setcfg` change**: the export above is the *share*, QTS
exports the whole of it, and a subdirectory of an exported share is reachable
through it without being an export of its own — which is already how the other
two work. What it needs is the mount path in the **short advertised form**,
`/cubpxe/shared` rather than `/share/<BACKUP_VOLUME>/cubpxe/shared`; the real filesystem
path fails to match an export under NFSv3 and silently serves the export **root**
(`rc=0`, wrong directory). Item 20 has the matrix, and `configs/exports` has the
asymmetry worth remembering: `BACKUP_CUBOX_DIR` in `02-`/`03-` *is* the real path
and is correct, because those run over SSH.

Note the options asymmetry, which is deliberate. `soft,timeo=50,retrans=2` and
**no `x-systemd.automount`** — so no automount unit is created and
`remote-fs.target` cannot pull it. That is the difference between a NAS blip
causing one delayed boot and one failed boot (trap 2, docs/08 item 78).

**There is no per-host ACL, and this is a known limitation rather than an
oversight.** QTS's `AllowIP` cannot express two hosts on one export: comma-
separated entries make `gen_exports` emit the client specs with no separator
between them (`exportfs` rejects that outright), and space-separated entries make
the first host a separate *read-only* client with default options while only the
second gets the `rw` options — silently wrong. Since the export is one share,
both CuBoxes are separated by **path convention** and by each being pointed at
its own `state/cubox-N`, not by the server. `configs/exports` has the full
argument, including why this is acceptable here.

Why `no_root_squash`: the CuBox mounts as UID 0, and with root squashing its
init cannot read its own rootfs.

Why the rootfs is `ro`: writability on the CuBox comes from tmpfs, never from
NFS. The client-side `ro` is what stops a device mutating the shared image. The
export itself is `rw` — the read-only-ness is a property of the mount, not of the
server.

## NFS Version, and the path form that is easy to get wrong

**NFSv3, over UDP.** klibc's `nfsmount` — which is what mounts both the root and
the state export during boot — has no TCP support at all and understands only
`hard nfsvers noac nocto nointr nolock retrans rsize soft timeo wsize`. Note
`nfsvers=`, never `vers=`, and never `tcp`.

**The export path must be the SHORT advertised form.** `nfsroot=` carries
`192.0.2.60:/cubpxe/nfsroot`, not the real filesystem path
`/share/<BACKUP_VOLUME>/cubpxe/nfsroot`. QTS's `mountd` resolves a requested path
against its export namespace, and given the real path it fails to match an
export and serves the **export root** instead — `rc=0`, no error, wrong
directory. The failure is version-dependent, which is why it presents as
anything but a path problem:

| `nfsroot=` path form | `nfsvers` | result |
|---|---|---|
| real `/share/<BACKUP_VOLUME>/cubpxe/nfsroot` | **3** | **export root** — rc=0, silent, WRONG |
| real | 2 | valid Debian root |
| short `/cubpxe/nfsroot` | 3 | valid Debian root |
| short | 2 | valid Debian root |

Measured on cubox-1; full method and consequences in docs/08-forensic-lessons.md item 20.

**`BACKUP_CUBOX_DIR=/share/<BACKUP_VOLUME>/cubpxe` is correct as written.** It is a
NAS-side filesystem path used over SSH, where the real path is the right one.
Only the *NFS export path* takes the short form. Do not "fix" one to match the
other.

## What is writable, and where it comes from

`/` is a read-only NFS mount. Everything writable is either a tmpfs the boot hook
places, a tmpfs from `/etc/fstab`, or the state export:

| Path | Source | Size | Notes |
|---|---|---|---|
| `/` | NFS `nfsroot` | ~1 GB | **read-only** |
| `/etc` | tmpfs, **seeded** from `/usr/lib/cubox/etc.cpio` | 64M | state restore rsyncs here |
| `/tmp` | tmpfs | 128M | |
| `/var/tmp` | tmpfs | 64M | |
| `/var/log` | tmpfs | 64M | |
| `/build` | tmpfs | 64M | native build staging; **must exist in the image** |
| `/var/lib/systemd` | tmpfs | 16M | not scratch space — it is the `StateDirectory=` tree for `linger`, `rfkill`, `backlight`, `pstore` and `timesync`. Without it `systemd-logind` and `systemd-timesyncd` die with `status=238/STATE_DIRECTORY` and nothing reports it (docs/08-forensic-lessons.md item 36) |
| `/mnt/shared` | NFS `shared` | — | **rw**, fleet-wide. Mounted by `cubox-shared-apply` under `timeout 20`, *not* by the boot hook — an unavailable layer is recorded, never a failed boot |
| `/mnt/state` | NFS `state/cubox-N` | — | **rw**, per device |
| `/mnt/recordings` | NFS from Storage-NAS | — | `ro`, `noauto` + automount |
| `/mnt/transcoded` | NFS from Storage-NAS | — | `rw`, the worker's output root; the worker refuses to run unless this is a real mount point |
| `/root` | — | — | **deliberately NOT masked** |

Two of those are **NFS**, and the rule that keeps them from fighting is that they
are **disjoint**: T2 (`shared`) and T3 (`state/cubox-N`) must never name the same
relative path, and `cubox-shared-apply` refuses a generation that collides with
`/mnt/state/etc/`. Precedence between two mounts you cannot order is not a thing
you can make reliable — docs/08-forensic-lessons.md item 78 — so the design makes
them non-overlapping instead. Note also that both deliver into the *same* tmpfs
`/etc`: it is the single delivery point, which is why disjointness, not a merge
policy, is what is asserted.

`/root` is left read-only on purpose: a tmpfs over it would hide
`/root/.ssh/authorized_keys` and lock us out of a box with no console. The cost
is that root's `known_hosts` and shell history are unwritable — ssh warns and
continues.

> **Three tmpfs mounts were removed on 2026-09-25, with the bare-metal Jellyfin server.**
> `/var/lib/jellyfin` (512M), `/var/cache/jellyfin` (192M) and `/var/log/jellyfin` (64M)
> no longer exist, and neither do the `/etc/fstab` lines that created them. The reason they
> existed was upstream's hard guard against a network data directory — that guard is still
> real, but nothing on the fleet has a data directory any more: the CuBoxes are transcoding
> appliances and the containerized Jellyfin on Storage-NAS serves the result. `/etc/jellyfin`
> is likewise no longer state-managed. The VPU FFmpeg is untouched by all of this.

The `/etc` seed is a `newc` cpio archive generated at **build** time by the
initramfs hook, so it cannot go stale relative to the tree it ships beside. klibc's
`cpio` is extract-only, which is why the archive is shaped the way it is — see
docs/08-forensic-lessons.md item 24.

## Boot Sequence

```
 1. i.MX6 boot ROM loads SPL from the SD card
 2. SPL loads u-boot.img from the SD card
 3. uBoot reads boot-<cubox-id>.scr from the card's FAT partition and TFTPs
    zImage, imx6q-cubox-i.dtb and initrd.img from Backup-NAS (bare filenames)
 4. bootz with cmdline:
        root=/dev/nfs ro nfsroot=192.0.2.60:/cubpxe/nfsroot,nfsvers=3,...
        ip=<addr>:<server>:<gw>:<mask>::eth0:off:<dns> cma=256M cubox.id=cubox-N
 5. initramfs mounts the NFS root read-only; run_scripts runs the nfs-bottom
    ORDER, which sources /scripts/nfs-bottom/cubox-overlay
 6. the hook: seeds the /etc tmpfs from the cpio archive, mounts the scratch
    tmpfs layers (/tmp, /var/tmp, /var/log, /build, /var/lib/systemd), writes the cpufreq mask,
    then nfsmounts state/cubox-N at /mnt/state
 7. run-init -> systemd starts on the read-only root with the tmpfs layers over it
 8. cubox-state-restore.service rsyncs /mnt/state back into the live filesystem
 9. cubox-shared-apply.service (After=step 8, Before=basic.target) mounts
    /mnt/shared if needed and applies the current shared generation into the
    tmpfs /etc, then daemon-reloads
10. cubox-transcode.service starts (jellyfin.service did until 2026-09-25)
11. cubox-state-save.timer copies the writable state back out every 15 minutes,
    and cubox-state-save-shutdown.service does the same at shutdown;
    cubox-shared-apply.timer re-converges the shared layer at 6 min and every
    15 minutes after
```

Two things about step 6 are load-bearing and easy to get wrong: the hook is
registered by **`/scripts/nfs-bottom/ORDER`**, which is generated by
`mkinitramfs` at build time (the repo ships none, and nothing in it writes one),
and every mount in it must use **klibc's** dialect — `mount -n -o move`, options
before positionals, and `nfsmount` rather than `mount -t nfs`. docs/08-forensic-lessons.md item 12
has all three traps; each one fails silently.

## Failure Scenarios

### The state export is missing or unmountable
**Non-fatal, by design.** A first-ever boot has no state export yet, and a CuBox
that loses the NAS should still serve its library. The hook warns and boots
without persistence. The symptom is a box that works but forgets everything on
reboot.

### The shared layer is missing or unmountable
**Also non-fatal, and for the same reason.** `cubox-shared-apply` mounts
`/mnt/shared` itself, under `timeout 20`; on failure it records
`/mnt/state/fleet/shared-unavailable` and **exits 0 — it must never fail the
boot.** The box then runs whatever the image's `/etc` seed and the last state
restore gave it, which is a working box one generation behind. The monitor's
`SharedLayerApplied` check is what makes that visible; `shared_fallback` in
`boxfacts.sh` is the probe. (The monitor moved to `<MONITOR_REPO>` on
2026-10-06 -- both the check and the probe live there now. Nothing on the fleet
depends on it.)

This is the deliberate difference from the *rootfs* mount: an unreachable
`nfsroot` means no root and a watchdog reboot loop (above), while an unreachable
`shared` means a box that is merely not up to date. That asymmetry is why the
shared mount is not in the boot hook at all — the hook's design principle is that
the worst case is a box that boots with one path read-only, and a second blocking
NFS mount in `/init` would trade it away for nothing.

### The `/etc` seed fails
The hook unmounts the failed tmpfs and leaves the read-only image `/etc` in
place, so the box boots with a read-only `/etc`. This is the deliberate
degradation — an earlier hook had two failure paths that left `${rootmnt}`
**empty** with no rollback. `scripts/05-verify-boot.sh` asserts
`/etc/passwd` and `/etc/nsswitch.conf` are non-empty, because a tmpfs that
mounted but whose extraction failed looks mounted and is empty.

### The NFS root is unreachable
The kernel never gets a root. The i.MX6 watchdog resets the box at roughly 128s
and it loops. This is indistinguishable on the wire from a dead NFS server, which
is why the authoritative TFTP/NFS check is run from the Mac.

### Backup-NAS is completely down
Both CuBoxes go down. TVH and the Storage-NAS services are unaffected. Recovery
is bringing Backup-NAS back up; the CuBoxes retry on their next boot.

### State corruption on one device
Delete `state/cubox-N`, re-run `scripts/03-build-state.sh`, reboot. Losing it costs
the worker's shard config, skip list and pass records — not source files, which live
on Storage-NAS. To keep that worker state and reset only the rest, re-run
`03-build-state.sh` **without** `--force` — it preserves `transcode/`. (It used to
preserve `var/lib/jellyfin` as well; that went with the server on 2026-09-25.)

> **Re-running `03-build-state.sh` against a box that is currently up
> invalidates that box's `/mnt/state` mount, and every failure is silent.**
> See CLAUDE.md Key Constraint 3 — reboot the box, or cycle the mount by hand.

## Operational Commands

### Update the shared rootfs
```bash
# Preferred: build natively on a CuBox that is already netbooting
./scripts/07-build-native.sh cubox-1
./scripts/08-publish-rootfs.sh cubox-1     # tar -> Mac -> NAS, atomic swap

# Fallback, when no CuBox is up: build on the Mac under Docker + qemu (hours)
./scripts/01-build-rootfs.sh
./scripts/02-prepare-pxe.sh --deploy       # uploads the tarball and swaps it in
```

`02-prepare-pxe.sh --deploy` performs the atomic swap (`nfsroot.new` -> `nfsroot`)
and **moves the previous tree to `nfsroot.old`**, which is what makes a rollback
possible. `nfsroot.old` is empty until the first deploy.

### Refresh the TFTP boot files
```bash
./scripts/02-prepare-pxe.sh                # setup mode: extracts kernel/initrd/DTB
```

**Both modes are required after a rootfs change, and the reboot must come after
both.** `--deploy` only swaps the rootfs tree; a new rootfs paired with the old
initramfs is a mismatched boot. The TFTP files are overwritten in place with no
backup, so they are unrecoverable from the NAS once setup has run.

### Add a new device
```bash
# 1. Add to DEVICES in scripts/02-prepare-pxe.sh and re-run it; it creates
#    state/<id> and writes the export
./scripts/02-prepare-pxe.sh

# 2. Build the per-device state export
./scripts/03-build-state.sh cubox-3 192.0.2.68

# 3. Compile boot-<id>.scr and flash the SD card
./scripts/04-flash-cubox.sh cubox-3
```

CLAUDE.md "Important Notes" item 1 lists every place the device ID has to be
added — note that `04` and `05` use `case` rather than associative arrays,
because macOS `/bin/bash` is 3.2.

### Reset one device's state
```bash
rm -rf /share/<BACKUP_VOLUME>/cubpxe/state/cubox-1     # on the NAS
./scripts/03-build-state.sh cubox-1 192.0.2.66
ssh root@192.0.2.66 reboot
```

## Verification

```bash
# On the NAS -- what is actually exported
ssh admin@192.0.2.60 'exportfs -v'

# On a booted CuBox -- the mount layout
findmnt -o TARGET,SOURCE,FSTYPE,OPTIONS | grep -E 'nfs|tmpfs'

# Expected shape:
#   /                192.0.2.60:/cubpxe/nfsroot  nfs    ro
#   /etc             tmpfs                         tmpfs  (seeded, non-empty)
#   /tmp /var/tmp /var/log /build                  tmpfs
#   /mnt/shared      192.0.2.60:/cubpxe/shared        nfs  rw
#   /mnt/state       192.0.2.60:/cubpxe/state/cubox-1  nfs  rw
#   /mnt/recordings /mnt/transcoded                      nfs  (from Storage-NAS)

# The seeded /etc is both populated and writable
test -s /etc/passwd && touch /etc/.w && rm /etc/.w && echo OK

# The regression this design exists to prevent -- must succeed.
# `nobody` rather than `jellyfin`: there is no jellyfin user any more (2026-09-25),
# and the item-22 defect was never about a particular account.
runuser -u nobody -- cat /usr/lib/os-release

# Per-device separation
hostname          # cubox-1
cat /etc/hostname

# The shared dynamic layer is mounted, applied, and current
cat /mnt/state/fleet/applied      # what this box applied
cat /mnt/shared/current           # what the fleet is on -- compare against the
                                  # REPO, not against each other (item 64)
systemctl show -p Result cubox-shared-apply.service
```

The `/mnt/shared` line lives in **`state/cubox-N/etc/fstab`, not in the image**,
on any box that has booted before: `/etc/fstab` is delivered *whole* by the state
export and wins over the image every boot, so adding the line to the image changes
nothing there. `./scripts/03-build-state.sh` probes for it and warns;
`--add-shared-mount` appends it. That is trap 3 (docs/08-forensic-lessons.md item
79), and it is the reason the check lives in the live fstab rather than in the
tree the build produced.

`./scripts/05-verify-boot.sh cubox-1` runs all of the above and exits non-zero on
any failure. Its verdicts are **three-valued**: `[ ok ]`, `[FAIL]` for a check that
ran and failed, and `[????]` for one that could not be run at all (ssh unreachable,
or the box did not answer inside the per-check deadline). Both `[FAIL]` and `[????]`
exit non-zero, but they mean different things — **`[FAIL]` is a real fault on the
box; `[????]` means re-run.** The distinction exists because a transient ssh failure
used to be reported as a content failure of the box; docs/08-forensic-lessons.md item 46 has the
measurement.

## Performance Notes

NFS over 1 Gbit LAN: ~115 MB/s theoretical, ~80 MB/s real-world. A CuBox NFS root
read (e.g. `cat /etc/passwd`) is <5 ms latency; the first read of a cold file is
what the page cache is for.

The paths that matter for write latency are all RAM or local, deliberately: the
scratch tmpfs layers absorb everything that is not durable, and per-device state is
written back asynchronously on a 15-minute timer rather than synchronously. Nothing
latency-sensitive writes to NFS — the worker's only NFS writes are its completed
output files, which are large and sequential by design. (This paragraph used to say
Jellyfin's SQLite databases lived on tmpfs; they went with the server, 2026-09-25.)

See `06-multi-cubox-architecture.md` for the architecture discussion and
`configs/exports` for the export's own reasoning.
