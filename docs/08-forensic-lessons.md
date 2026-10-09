# Forensic Lessons — items 6–96

> **Paths are as-of-their-writing and are deliberately not rewritten.** The fleet moved to
> mainline FFmpeg 9 at the packaging locations on 2026-10-09 (was: the fork's 7.1.4 under
> `/usr/lib/jellyfin-ffmpeg-v4l2`) — see `docs/11-os-ffmpeg-upgrade.md`. Transcripts below
> record commands run against the old tree, including its prefix. The same applies to
> `configs/rootfs/install-jellyfin.sh` and `docs/04-jellyfin-arm-config.md`, both deleted
> with the retired server: where an item cites them, the *fact* is what survives, and item
> 30 now states its own. `scripts/06-build-jellyfin.sh` was renamed
> `scripts/06-extend-rootfs-ffmpeg.sh` on 2026-10-09; items below keep the old name as
> written, and the `06` number they cite is unchanged.

**These are the numbered items that used to live inside `CLAUDE.md`.** They were
extracted verbatim, numbering intact, so that every `item N` citation across the
repo still resolves — `grep -n '^22\. ' docs/08-forensic-lessons.md`.

**Why they moved.** `CLAUDE.md` is injected into every session's context, verbatim,
on every turn. The items were 399 KB of it — 96% — which left so little working
headroom that autocompact fired every 45–100 seconds and the session could not make
progress. The items still matter enormously; they are simply *reference material
read on demand*, not *context carried at all times*.

**How to use this file.** Do not read it end to end — it is ~6000 lines. Read the
index in `CLAUDE.md` ("Forensic lessons — index"), find the item whose title
matches the thing you are about to touch, and read that one item. Several items are
hard rules, not history: items 25, 45, 50, 51, 56, 57, 58 and 64 in particular
describe mistakes that are *repeatedly* made on this project.

The items 1–5 operational how-tos stay in `CLAUDE.md` — they are short and are the
instructions for routine operations (add a node, rebuild the rootfs, reset a box,
update Jellyfin, change VPU modules).

---

6. **Adding a chroot step to the rootfs build** — three traps, all of which fail
   *silently* or with a misleading error. Read this before touching
   `01-build-rootfs.sh` or `06-build-jellyfin.sh`:

   - **Name `/bin/sh` explicitly in every chroot invocation.** Write
     `chroot "$ROOTFS" /usr/bin/qemu-arm-static /bin/sh /some/script`, never
     `chroot "$ROOTFS" /usr/bin/qemu-arm-static /some/script` and let the shebang
     resolve. Under qemu + binfmt_misc, exec of an armhf interpreter from inside
     the chroot fails, and it fails with **no output at all** — the command exits
     1 having printed nothing. This is what made the rootfs build die silently for
     several revisions.
   - **debootstrap leaves `/proc -> /proc` in the target.** Its `detect_container()`
     sees `/.dockerenv`, so `setup_proc_symlink()` replaces the target `/proc`
     with a self-referential symlink. Inside the chroot every `/proc/self/fd/N`
     lookup returns ELOOP, and that is exactly how GNU tar chmods a directory it
     holds open — so `dpkg-deb -x` fails on every package containing a directory.
     Both scripts repair it before use; keep that repair, and never `rm -f
     /.dockerenv` to dodge the detection (it does not help and it perturbs
     debootstrap's other container branches).
   - **Bind `/build` into the target before chrooting.** `-v "$BUILD_DIR:/build"`
     mounts at the *container* root. A chroot resolves `/build/...` against the
     *target* root, so `/build/provision-rootfs.sh` means
     `/rootfs/build/provision-rootfs.sh` — which does not exist, giving
     `No such file or directory` and exit 127. Unmount it before tarring, and
     `rmdir` (never `rm -rf`) after confirming the unmount, or a surviving bind
     turns the removal into a delete of the Mac-side build directory.

   - **A mount that sits *under* `/build` does not survive the bind.**
     `mount --bind` is **not recursive**. Staging sources with
     `-v "$STATE_SRC:/build/state-src:ro"` puts a mount *underneath* `/build`,
     so the bind into the target drops it — the chroot sees whatever the
     underlying `$BUILD_DIR` holds instead. With empty placeholder directories
     left there by an older revision, that produced the worst shape of failure
     available: `cp /build/mac_id.pub` **succeeded** by copying a 0-byte file, so
     the rootfs would have shipped with an empty `authorized_keys` and accepted
     no SSH key at all — on a box that may have no console — and then the build
     died later, at the first state unit it could not find.

     The fix is to stop bind-mounting the sources: `cp -a` them into
     `$BUILD_DIR` as **real files** before the container runs, and guard that
     `mac_id.pub` is non-empty. `--rbind` plus `umount -R` also works but
     reintroduces the EBUSY hazard in the note above. Empty directories and
     zero-byte files on disk are worse than missing ones, because `cp` and
     `install` succeed against them.

7. **The provisioning definition has one home — `configs/rootfs/provision-rootfs.sh`
   — and `01` copies it rather than generating its own.** This was a duplicated
   definition until it was refactored: `01` carried a ~400-line heredoc copy and
   the native path shipped the checked-in file, with a `cmp -s` assertion as the
   only thing preventing the two from diverging. That assertion could only catch
   drift *after* somebody had already written both copies differently, and its
   failure mode was a fleet built by one path and not the other — discovered at
   boot. `01` now does `cp "$REPO_DIR/configs/rootfs/provision-rootfs.sh"
   "$BUILD_DIR/provision-rootfs.sh"` and guards the copy with `-s` plus `bash -n`,
   which catches a truncated or half-written file before any build time is spent.

   **To change provisioning, edit the checked-in file.** Do not reintroduce a
   second copy — in `01`, in the worker, or anywhere else. The build-time
   initramfs hook deliberately avoids the same shape for the seed archive: it
   regenerates by re-running `update-initramfs` rather than repeating the `cpio`
   command in the worker, for exactly this reason.

   Note the item survives its own fix because the *rule* does, not the bug. And
   the historical warning still applies to the file it moved to: `01` copies
   provisioning early in its run, so **do not edit `provision-rootfs.sh` while a
   build is running** — the copy may already have been taken, in which case the
   build silently uses the old revision, or it may be taken mid-write.

8. **The QTS boxes run BusyBox userland, not GNU.** Anything in `02-prepare-pxe.sh`
   or `03-build-state.sh` executes on Backup-NAS under QTS's BusyBox, and the two
   tools that differ most both fail *silently* when their errors are discarded:

   - **`find` is BusyBox v1.01** and supports **neither `-L` nor `-maxdepth`** —
     only `-follow`, `-name`, `-print`, `-type`, `-perm`, `-mtime`. Given an
     unsupported option it prints its usage to stderr and returns **nothing**.
     With `2>/dev/null` attached, that is indistinguishable from "no match":
     the DTB lookup in step 6 reported `could not locate dtb` for a DTB that was
     present the whole time, so the TFTP root shipped with no device tree at all
     and uBoot would have failed with a bare `TFTP error`. **Use globs**, not
     `find`, on the NAS side.
   - **`tftp` is BusyBox v1.14.2** and takes `-g -l <local> -r <remote> <host>`.
     It does **not** read an interactive `get <file>` from stdin, which is the
     BSD/`tftp-hpa` form. The old self-test used that form and so reported
     `FAILED to fetch` for files that were being served correctly — a false
     alarm that points at the server instead of at the test.
   - **`seq` does not exist at all.** A loop written as `for i in $(seq 1 10)`
     silently iterates zero times, because the command substitution yields the
     empty string. Write `i=0; while [ $i -lt 10 ]; do ...; i=$((i+1)); done`.
   - **`cp` has no `-n`**, and **`ls` has no `--time-style`** — both are GNU
     extensions. `grep` rejects `--include=` outright (`unrecognized option`),
     the same failure class as the `find` trap above.
   - **A compound `grep -oE 'A|B'` over two files returned NOTHING against files
     that demonstrably contained both patterns.** Measured on the NAS
     (2026-09-20), checking cubox-2's freshly written Jellyfin config:

         grep -oE '<EncoderPath>[^<]*</EncoderPath>|IsStartupWizardCompleted>[^<]*' \
             .../system.xml .../encoding.xml     -> no output, "key ABSENT"
         grep -c "IsStartupWizardCompleted" .../system.xml -> 1

     The artifact was correct and the check was lying, which is the fifth time
     this project has hit that shape. **The precise mechanism was NOT isolated**
     — `-o`, `-E`, the alternation and the two-file form were varied together,
     so do not record a specific BusyBox limitation here without measuring it.
     What is safe to carry: **on the NAS, grep one simple pattern per file**, and
     when a check reports "absent", re-ask with the simplest possible form before
     believing it.
   - **QTS `/tmp` does not durably hold a detached process's output.** A
     `nohup ... &` sampler whose log was written to `/tmp` reported a live PID
     and left the script on disk, but never created the log file. Write
     background output under `/share/HDA_DATA/...` instead. Related: piping a
     script into `ssh admin@NAS 'sh -s'` produced no output at all and hung
     until timeout — prefer a file copied over, then invoked.
   - **`nohup` does not exist at all** — measured 2026-09-26 by asking
     directly: `command -v nohup` on Storage-NAS prints nothing, while
     `command -v reboot` resolves to `/sbin/reboot` (a busybox symlink) with
     `/sbin` already on the non-login PATH. So the sampler above was not
     "`nohup` failed to keep the process alive" — the command it prefixed
     never ran, and that bullet's diagnosis is incomplete at best. The
     consequence is worse than a dead sampler, because a reboot rides the same
     form:

         ssh storage 'nohup sh -c "sleep 2; reboot" >/dev/null 2>&1 & echo issued'
         -> issued          (and storage did not reboot)

     `issued` came from the outer `echo`, which is a **separate command that
     succeeds whatever the backgrounded subshell does**; and the `2>&1` I
     attached sent `nohup: not found` into `/dev/null`, so the one line that
     named the fault was the one line I had deliberately silenced. `set -e`
     cannot catch it either — a backgrounded job's failure does not affect the
     parent's exit status. The reboot had to be issued by hand from the QTS
     web UI ~20 minutes later, while the fault it was meant to clear (a
     Storage-NAS kernel oops) stayed live.

     **Two rules follow, and both are this project's oldest lesson in a new
     costume.** Never discard a remote command's stderr — the failure text is
     the artifact. And never accept "the shell printed something" as evidence
     that the command ran: on a BusyBox box, **prove the tool exists first**
     (`command -v <tool>`) and then prove the effect (`uptime`, a new boot
     time), because the effect is the only signal that cannot be faked by a
     command that never executed. A reboot has no self-report; without a
     second observation, "issued" and "rebooted" are the same string.

   The general rule: do not assume GNU utilities on the NAS. When a check on the
   NAS reports "not found", confirm the tool can express the question before
   believing the answer. The authoritative TFTP check is from the Mac, with the
   real client uBoot is equivalent to.

   **And it must be TFTP, not HTTP — QTS does not serve the TFTP root over
   HTTP.** Measured 2026-09-20: fetching all three boot files over HTTP from the
   Mac returned **one identical md5 for all three**
   (`118a489422be0c5ca0cecf3bb7903c7e`). Three different files cannot share a
   hash, so that body was an error page, not the artifacts. The tell is the
   *equality*, not any error status — `curl` without `-f` exits 0 and writes the
   body, so nothing upstream reports a problem. `ssh admin@NAS 'md5sum <path>'`
   is the correct way to read the served bytes, and it agreed with the Mac-side
   rollback copy for `zImage` and the DTB while disagreeing for `initrd.img` —
   which is exactly how a stale rollback set was caught before it mattered.

9. **`configs/initramfs/initramfs.conf` REPLACES Debian's stock file.** It is
   sourced *instead of* it, not merged with it, so every variable `mkinitramfs`
   reads from it must be defined there or it is simply empty. `COMPRESS` is
   **mandatory** — `mkinitramfs` line 173 is `compress=${COMPRESS?}`, and the
   `?` operator is a hard error independent of `set -u` (which `mkinitramfs`
   does not even use). Omitting it fails every generation with
   `COMPRESS: parameter not set`, after the ~20-minute debootstrap, at the last
   step. `COMPRESSLEVEL` is guarded (`:-`) and `BUSYBOX`/`KEYMAP` merely expand
   empty, so `COMPRESS` is the only fatal omission — but all three are carried
   deliberately. `gzip` is set rather than the stock `zstd` because zstd is not
   installed in this rootfs and `mkinitramfs` only *warns* before falling back,
   so every initramfs built so far was silently gzip anyway.

10. **Never build in a bind-mounted macOS directory.** macOS APFS is
    case-**in**sensitive by default. Two separate builds have now failed on this,
    for two different reasons, and both fail with a message that blames the
    wrong thing:

    - **uBoot (`04-flash-cubox.sh`)** needs `spl/` (the SPL build tree, a
      directory) and `SPL` (the i.MX SPL image mkimage writes, a **file** at the
      repo root) to exist at once. On APFS they are one path, the directory wins,
      and mkimage dies with `Can't open SPL: Is a directory` followed by
      `make[1]: *** [arch/arm/mach-imx/Makefile:248: SPL] Error 1` — which reads
      like a broken Makefile. The Makefile is correct; `SPL: MKIMAGEOUTPUT =
      SPL.log` is exactly what an i.MX6 with SPL should do. The build now runs in
      the `cubox-uboot` Docker **volume** (ext4, case-sensitive) and only the
      three finished artifacts — `SPL`, `u-boot.img`, `mkimage-host` — are copied
      to `~/cubpxe-build/u-boot/`.
    - **The rootfs (`01-build-rootfs.sh`)** cannot use a macOS directory because a
      bind-mounted one is `nodev`, so debootstrap refuses to install into it.
      That one already used the `cubox-rootfs` volume.

    The rule for anything new: if a build produces files whose names differ only
    in case, or needs device nodes, it goes in a Docker volume. A Docker volume
    also survives `--rm`, which is what makes an incremental rebuild cheap.

11. **Laying out a builder SD card** (`04-flash-cubox.sh --builder`) — four traps,
    all measured on this Mac, each of which produces a card that looks plausible
    and cannot do the job:

    - **`diskutil partitionDisk` lengthens the LAST partition to the end of the
      disk.** So `partitionDisk "$DISK" MBR FAT32 NAME 256M` does *not* make a
      256 MB partition: it makes a 256 MB *request* that is then stretched to fill
      the card. Measured on a 4.0 GB card — one `DOS_FAT_32` of 4.0 GB, `256M`
      silently discarded, nothing left free. The unallocated remainder must be
      asked for explicitly, as a trailing triplet whose size `0` means "the rest":

          diskutil partitionDisk "$DISK" MBR FAT32 "$LABEL" "$FAT_SIZE" \
              "Free Space" FREE 0

      The name is ignored for a Free Space triplet but the argument must still be
      present. This is stated in `diskutil partitionDisk`'s own usage text and
      nowhere else, so it is easy to lose.
    - **`diskutil list -plist` has no `FreeSpace` key.** Verified: it carries only
      `AllDisksAndPartitions`, `Partitions`, `Size`, `VolumeName` and friends. A
      guard that greps for `FreeSpace` therefore reads 0 on *every* card, so it
      fires identically on a good card and a useless one — a warning carrying no
      information, and one that trains you to walk past it. Parse the text table's
      `(free space)` row instead, which does exist.
    - **diskutil prints DECIMAL sizes; the worker gates on MiB.** Normalise through
      bytes (`GB → v * 1000000000`, then `/ 1048576`) before comparing against
      `07-build-native.sh`'s limits. An intermediate version here multiplied by
      1000 and *then* divided by 1024 twice, reporting 3, 7 and 16 MiB for 4, 8 and
      16 GB cards — off by 1000×, while looking exactly like the GB figures you
      expect. Check unit arithmetic against a known card, not against intuition.
    - **A 4 GB card cannot be a builder card at all.** It leaves 3814 MiB free,
      below the 4096 MiB floor `07-build-native.sh` dies on. 8 GB is the minimum,
      16 GB is comfortable. `04`'s guard is fatal rather than a warning for this
      reason: the worker would otherwise fail later, on the CuBox, where the
      failure is invisible without a serial console.

    Two further faults live in the same few lines of `04`, and they surfaced as
    two *different* errnos on two runs of the same card. Neither was what it
    first looked like, so both are recorded with the measurement that settled
    them.

    - **`dd` to `/dev/rdisk*` fails with `Invalid argument` when the write length
      is not a multiple of the device's 512-byte block.** Measured:

          SPL          60416 B = 118 × 512 +   0   -> writes fine
          u-boot.img  608648 B = 1188 × 512 + 392  -> EINVAL

      It is the **length**, not the offset and not the block size: `u-boot.img`
      fails at offset 1 KiB and at 69 KiB, and fails identically under `bs=512`,
      while 594 whole blocks of zeroes write happily to those same offsets. `dd`
      reads in whole blocks, so a file whose size is not a multiple of `bs`
      leaves a short final read, and the raw device rejects the short `write()`.
      SPL divides evenly by 512 — which is precisely why the first failure read
      like a problem with the card rather than with the second file.

      `conv=sync` pads the final short block and fixes it. The padding lands past
      the end of the image and inside the 1 MiB reserved ahead of the FAT
      partition (`u-boot.img` ends at 679304 B; the partition starts at
      1048576), so nothing is overwritten, and a readback confirms the image is
      byte-for-byte intact.

      **This was first misdiagnosed as a removable-reader/diskarbitrationd race**,
      because the identical command succeeded against a loopback disk image. It
      did not "succeed" — the loopback tests all used zeroes with aligned
      lengths. Before blaming the hardware, check the write length against the
      block size.
    - **`dd` fails with `Resource busy` when the unmount was not run as root.**
      `diskutil unmountDisk` executed as the user prints

          Unmount of all volumes on disk4 was successful

      whether or not it actually released the disk's claim, and the write that
      follows gets EBUSY. Run the unmount under the same `sudo` as the `dd`.
      `force` is still needed on top: it unmounts a volume another process holds
      open.

    `04` therefore unmounts with `sudo ... force` immediately before each write
    (no sleep between — sleeping there is what gives diskarbitrationd time to
    hand the volume back out), retries, and **reads the images back and compares
    them**. `dd` exiting 0 only means the write was accepted, and this project
    has twice been bitten by steps that reported success while producing nothing
    (an empty TFTP root, a zero-byte `authorized_keys`).

12. **The initramfs is klibc, NOT BusyBox — and that decides how you may patch it.**
    `initrd.img` is built by `mkinitramfs` with `MODULES=netboot`, and its
    userland is klibc. `/bin` and `/usr/bin` hold only:

        cat chroot cpio dd dmesg false fstype gunzip halt insmod ipconfig kill
        kmod ln losetup ls minips mkdir mkfifo mknod mount mv nfsmount nuke
        pivot_root poweroff readlink reboot resume run-init sh sleep sync true
        udevadm umount uname

    plus `blkid dmsetup modprobe rmmod` in `/sbin` and `/usr/sbin`. There is
    **no `sed`, no `awk`, no `grep`, and no `busybox`** — so every initramfs
    patch must be **pure shell**, using `case` and parameter expansion
    (`${x#prefix}`, `${x%%:*}`) where you would otherwise reach for `sed`.
    `{halt|reboot|poweroff}` take `[-n]`. `mkdir -p` and `[` are available.

    **klibc's `mount` speaks a different dialect from BusyBox's, and the wrong
    spelling fails before `mount(2)` is ever reached.** Use

        mount -n -o move SRC DST

    and never `mount --move SRC DST`. klibc's `/bin/mount` is a 2.5 KB binary
    whose getopt string is `fhino:rt:w` — there are **no long options at all** —
    so `--move` is rejected with `invalid option -%` and returns non-zero
    without mounting anything. The usage string gives it away:
    `Usage: %s [-r] [-w] [-o options] [-t type] [-f] [-i] [-n] device directory`.

    This is a trap rather than a footnote because **initramfs-tools ships both
    spellings in the same tree**, since it supports klibc and BusyBox userlands
    alike. `/usr/share/initramfs-tools/scripts/init-bottom/udev` carries

        mount -n -o move /dev "${rootmnt}/dev" || mount -n --move /dev "${rootmnt}/dev"

    with a comment about `-o move` not being understood — that fallback is for
    *BusyBox*, whose `mount` needs the long option. klibc is the exact opposite,
    so copying the wrong one from that file is the natural mistake. `/init`
    itself uses the klibc form throughout (`mount -n -o move /run
    ${rootmnt}/run`), which is the tell.

    It cost cubox-1 its first successful boot's overlay: `cubox-overlay` used
    `--move`, every step after the first was skipped, and the machine came up on
    the plain read-only NFS root — with `/mnt/state` unmounted, which in turn
    silently disabled every `cubox-state` unit, because they are all gated on
    `ConditionPathIsMountPoint=/mnt/state` and a condition that is false is not
    a failure. Nothing anywhere reported an error.

    **klibc's `mount` also requires every option to come BEFORE the positional
    arguments.** Always write `-t`/`-o` first:

        mount -t overlay -o lowerdir=... overlay /merged     # works
        mount -t overlay overlay -o lowerdir=... /merged     # Usage, rc=1

    The second form is the one anyone would write, because util-linux accepts
    it. klibc's `getopt` does not permute argv the way GNU's does: parsing stops
    at the first non-option argument, so everything after the device name is
    read as more positionals, the count is wrong, and `mount` prints its usage
    and returns 1. **It never reaches `mount(2)`**, so there is no kernel-side
    error and nothing in `dmesg` — the only symptom is a mount that did not
    happen.

    Commas are a red herring: `lowerdir=a,upperdir=b,workdir=c` in one `-o` is
    fine, as is splitting them across three `-o`s. Order is the whole of it.
    Both rules were isolated by staging the image's own `/bin/mount` plus
    `/lib/klibc-*.so` as a chroot in the CuBox's writable tmpfs and running it
    against the live kernel — which is far cheaper than iterating by reboot, and
    is the technique to reach for whenever klibc userland behaviour is in
    question:

        mount -t tmpfs   -o size=8M tmpfs /mnt        rc=0
        mount -t tmpfs   tmpfs -o size=8M /mnt        rc=1  Usage:
        mount -t overlay -o lowerdir=... overlay /mnt rc=0  mounted
        mount -t overlay overlay -o lowerdir=... /mnt rc=1  Usage:

    Note also what that staging disproved: overlayfs on this kernel accepts an
    NFS lower with a tmpfs upper (verified live on cubox-1, kernel
    6.1.0-50-armmp, `lowerdir=/usr` on the NFS root), so a failing overlay mount
    is a userspace argument problem, not a kernel or NFS-version limitation.

    **klibc's `mount` cannot mount NFS at all — use klibc's `nfsmount`.** This is a
    third dialect trap, and the most misleading of the three, because the failure
    points at the server rather than at the client:

        nfsmount -o nolock,nfsvers=3 host:/export/path /mnt   <- works
        mount -t nfs -o nfsvers=3,nolock host:/export/path /mnt
                                        -> "mount: Invalid argument", rc=255

    NFS dropped the legacy `mount(2)` interface in Linux 5.6, so `mount -t nfs`
    reaches `mount(2)` with a data string the NFS client now rejects and gets
    EINVAL back — a bare `Invalid argument`, with nothing in `dmesg`, because it
    never gets far enough to log anything. klibc ships `/bin/nfsmount` (6156 B)
    for exactly this, and `/scripts/nfs:75` uses it for the root itself:

        nfsmount -o nolock ${roflag} ${NFSOPTS} "${NFSROOT}" "${rootmnt?}"

    What makes it a trap is that **util-linux's `mount(8)` works fine on the
    identical path and options**, because it goes through libmount and the new
    mount API. Measured on cubox-1 against the live kernel, same server, same
    export, same options: `mount(8)` rc=0 and the right directory; klibc's
    `mount` rc=255 EINVAL. So the symptom reads as a bad path, a missing export,
    or a server-side permission problem, and none of those is it. The state
    export at `/mnt/state` was misdiagnosed this way for a whole session.

    The option vocabulary trap survives underneath: `nfsvers=3`, never `vers=3`,
    and never `tcp` — klibc knows only `hard nfsvers noac nocto nointr nolock
    retrans rsize soft timeo wsize`, rejects `vers=` as a "bad option", and has
    no TCP support at all ("NFS over TCP not available"; it is UDP-only).

    Three structural facts that cost real time to rediscover:

    - **`run_scripts()` does not scan a directory — it sources that directory's
      `ORDER` file.** At *runtime* that is the whole story: you cannot add a
      file to `/scripts/` from a booted box, so an unregistered hook simply
      never runs, and `/scripts/init-premount/` **does not exist** in this image
      at all, so `run_scripts` returns early there. Measured against the
      generated 2026-09-18 initramfs, the directories that *do* exist are
      `init-top`, `init-bottom`, `local-premount` and `nfs-bottom` — there is
      **no** `nfs-top` and no `nfs-premount`, despite an earlier revision of
      this item listing them.
    - **At BUILD time the `ORDER` file is generated for you — the repo correctly
      ships none, and there is no writer to go looking for.**
      `cache_run_scripts()` in `/usr/share/initramfs-tools/hook-functions`
      (0.142+deb12u3, lines 900-910) does `true > "${initdir}/ORDER"` and then,
      for every script present in that directory, appends
      `${scriptdir}/${crs_x} "$@"` followed by
      `[ -e /conf/param.conf ] && . /conf/param.conf`, sequenced by
      `get_prereq_pairs | tsort` over each script's declared `prereqs`. That is
      why the image's `/scripts/nfs-bottom/ORDER` names `cubox-overlay` and
      carries that trailing `param.conf` line although **nothing in this repo
      writes either** — a fact worth stating, because hunting for the missing
      writer cost most of a session. Consequences: dropping a file into
      `configs/initramfs/scripts/nfs-bottom/` is *sufficient* to register it,
      and installing an `ORDER` of our own would be redundant. Upstream
      `/usr/share/initramfs-tools/scripts/` ships no `ORDER` files at all; they
      only ever existed in the image because something generated them.
    - **ORDER entries are *executed*, not sourced** — the body is literally
      `initdir=${1}; [ ! -d "${initdir}" ] && return; shift; . "${initdir}/ORDER"`,
      so the ORDER file is sourced into `/init`'s shell but the *commands* in it
      are ordinary commands. `/scripts/nfs-bottom/ORDER` holds
      `/scripts/nfs-bottom/cubox-overlay "$@"` with **no leading dot**, so the
      hook runs as its own process and inherits only *exported* variables
      (`/init` exports `rootmnt`, which is why the hook can see it). That is
      also why the hook's many `exit 0` failure paths are safe: `exit` in a
      child process cannot kill init, whereas the same `exit` in a *sourced*
      hook would take the boot down with it.
    - **`/conf/modules` is the only unconditional module-load path.**
      `/scripts/functions:load_modules()` reads it line by line and
      `/sbin/modprobe`s each entry; it is called from `/init` right after
      `init-top` (which is where udevd starts). The stock image's list is
      exactly `overlay nfs nfsv3 sunrpc af_packet`; ours is
      `nfs nfsv3 sunrpc af_packet fec imx2_wdt at803x` (items 15, 16 and the
      overlay removal in item 22). Each line carries a **trailing space**, so a
      `grep -qx nfs` check FAILS against a correct file — match with
      `grep -qE "^nfs[[:space:]]*$"`.
    - **`/scripts/nfs` is sourced after `/scripts/local`**, so its
      `mount_bottom()` wins on an NFS root. Anything installed to
      `scripts/local-bottom/` never runs. (This is why the overlay hook lives in
      `scripts/nfs-bottom/`.)

13. **A short ping window cannot tell uBoot from Linux — and neither can TTL.**
    Two traps, both of which produced confident wrong answers here:

    - uBoot v2024.10 **does** answer ICMP echo requests (`net/ping.c`), but only
      while it is inside a network operation such as a TFTP transfer. At an idle
      prompt it is silent. So "the box is pingable for ~9s per cycle, which is
      exactly the TFTP burst" is consistent with *three* different worlds: the
      kernel running with eth0 down, the kernel hanging early, and `bootz`
      having failed with uBoot back at its prompt. It does not discriminate.
    - TTL does not discriminate either. uBoot's reply path copies the
      requester's IP header verbatim (`net_copy_ip`, then `ip_sum`/`ip_off`
      recomputed) and **never touches `ip_ttl`** — the `ip_ttl = 255` line lives
      in `net_set_ip_header`, which that path does not use. uBoot therefore
      echoes macOS's own TTL of 64, exactly as Linux would.

    **Use the cycle period instead.** It is observable with nothing but `ping`
    and it needs no link, no driver and no cooperation from the OS under test:
    install an initramfs whose `mountroot()` does `sleep 40; /bin/reboot`, and if
    the kernel reaches userspace the cycle collapses from the watchdog's ~128s to
    roughly 60s. A ~2x change in period is unambiguous. (The same trick is the
    cheapest way to prove *any* remotely-deployed initramfs actually executed.)

14. **The i.MX6 watchdog is the clock the whole netboot runs against.** WDOG1 is
    enabled from power-on with the SoC default timeout of roughly **128s**, and
    nothing pets it. The kernel is built `CONFIG_WATCHDOG_HANDLE_BOOT_ENABLED=y`,
    which is the escape hatch: the moment a watchdog driver registers, the kernel
    core pets the hardware and keeps doing so until userspace opens
    `/dev/watchdog`. So **`imx2_wdt` must be in the initramfs module list**
    (`configs/initramfs/modules`), not merely in the rootfs — the stock initramfs
    carries no `drivers/watchdog/` tree at all, so no driver can load during that
    phase however long it runs, and the reset lands while the initramfs is still
    deciding where its root is.

    This is what makes a slow initramfs fatal rather than merely slow.
    `/scripts/nfs:configure_networking()` polls `/sys/class/net/${DEVICE}` for up
    to `netdevwait=180` **seconds**, where `DEVICE` comes from field 6 of the
    `ip=` parameter (`eth0`). 180 exceeds 128, so an eth0 that never appears is
    not a slow boot — it is a boot that cannot finish, and the symptom on the
    wire is indistinguishable from a dead NFS server.

15. **`fec` is the CuBox's ethernet driver, it is a module, and nothing loads
    it by default.** `CONFIG_FEC=m`, and the kernel is built **without
    `CONFIG_IP_PNP`**, so the kernel never configures the NIC itself — eth0
    exists only if something modprobes `fec`. It is *present* in the initramfs
    tree (`mkinitramfs` copies it in) and `modules.dep` resolves it, including
    its `selftests`/`of_mdio`/`fixed_phy`/`fwnode_mdio`/`libphy` chain, and both
    `alias platform:imx6q-fec fec` and `alias of:N*T*Cfsl,imx6q-fecC* fec` are in
    `modules.alias` — but present is not loaded. The only autoload path is udev's
    `80-drivers.rules` matching MODALIAS, which is not something to bet a boot
    on. It is listed in `configs/initramfs/modules` for that reason.

    The same reasoning applies to `imx2_wdt`: present in the shared rootfs,
    referenced by no `modules-load.d` file, therefore never loaded.

16. **The CuBox's PHY is an Atheros AR8035 and `at803x` is a third module
    nothing loads — this is what leaves eth0 up but mute.** The driver is not
    named anywhere in the docs; it comes from the device tree, and it is worth
    reading that tree rather than guessing, because the obvious guess is wrong.
    The served DTB's fec node is:

        compatible = "fsl,imx6q-fec";
        phy-mode = "rgmii-id";
        phy-reset-gpios = <&gpio1 15 GPIO_ACTIVE_LOW>;
        mdio {
            ethernet-phy@0 { reg = <0>; qca,clk-out-frequency = <125000000>; };
            ethernet-phy@4 { reg = <4>; qca,clk-out-frequency = <125000000>; };
        };

    `qca,` is Qualcomm Atheros, and the two nodes are the SOM revisions'
    alternative addresses for one populated PHY. (Micrel is not involved; an
    early guess at the KSZ9021 cost a cycle.)

    **The populated PHY is at MDIO address 4, and address 0 is empty.** An
    earlier revision of this item reasoned from the absent `phy-handle` that
    `fec` "falls back to `phy_find_first()` and takes address 0". That
    conclusion is wrong, and the box's own kernel log says so plainly:

        mdio_bus 2188000.ethernet-1: MDIO device at address 0 is missing.
        Qualcomm Atheros AR8035 2188000.ethernet-1:04: attached PHY driver
            (mii_bus:phy_addr=2188000.ethernet-1:04, irq=POLL)
        fec 2188000.ethernet eth0: Link is Up - 1Gbps/Full - flow control off

    `address 0 is missing` is **expected and benign, not a fault** — do not go
    looking for a problem there, and do not "fix" it by enabling `@0` in the
    served DTB. uBoot's `ft_board_setup()` / `find_ethernet_phy()` scans the
    mask {0,1,4} and rewrites the `status` of those three nodes to match what
    it physically found; the kernel then attaches where the PHY actually
    answers. Which of those two — uBoot disabling `@0`, or the kernel walking
    all children regardless of `status` — produces the message was **settled**
    by dumping the served DTB and listing its non-okay nodes: of the three, only
    `ethernet-phy@1` carries `status = "disabled"`, while `@0` and `@4` are both
    left enabled. So uBoot did *not* disable `@0`, and the "address 0 is
    missing" line is simply the kernel probing an enabled-but-unpopulated
    address. That is the expected, benign case. What *is* measured is that the
    AR8035 binds at `:04`, by the real `at803x` driver, and that the link comes
    up at 1 Gbps.

    (The DTB also confirms the VPU for item 5: `/soc/bus@2000000/vpu@2040000`
    carries `compatible = "fsl,imx6q-vpu", "cnm,coda960"` and is enabled, so the
    `coda-vpu` binding has something to attach to on this board.)

    Three separate things keep the driver from loading, and only the first is
    the one you would predict:

    - **A PHY driver is never a `modprobe` dependency of its MAC driver.** `fec`
      and `at803x` are matched at runtime by PHY ID, so `modules.dep` linking
      `fec` to `libphy` says nothing about `at803x`.
    - **The PHY nodes carry no `compatible`**, so there is no `of:` modalias for
      udev to autoload on.
    - There *is* an `mdio:` modalias derived from the PHY ID register, and
      `modules.alias` does carry `alias mdio:...01110010 at803x` for the AR8035
      — but that is only useful if udev module autoloading works in this image,
      and **it does not**. `fec` and `imx2_wdt` both have valid aliases and
      neither ever autoloaded; every module this initramfs needs has had to be
      listed explicitly. Treat `/conf/modules` as the only load path that
      exists.

    Falling back to the generic driver is a quiet failure, not a loud one.
    `genphy` has no `config_init`, so it never programs the RGMII delays that
    `phy-mode = "rgmii-id"` requires. The netdev still appears,
    `/sys/class/net/eth0` still exists, the copper side may even report link —
    but no frame survives the RGMII bus. `ipconfig` gets nowhere, ping never
    answers, and the whole thing presents as an unreachable NFS server. It is
    listed in `configs/initramfs/modules`.

17. **klibc's `modprobe` is driven by `modules.dep`; copying a `.ko` into a
    built initramfs is not enough.** This is the trap that made the first
    corrected image fail in a way that looked like the fix had not been applied
    at all: the image carried `imx2_wdt` in `/conf/modules` *and* the matching
    `imx2_wdt.ko`, and still reset every ~128s.

    /init's `load_modules()` reads `/conf/modules` line by line and runs
    `/sbin/modprobe $m`. `/sbin/modprobe` is a symlink to `/bin/kmod`, klibc's,
    and its failure mode is in its strings: `Module %s not found in directory
    %s`, having tried `modules.dep` and then `modules.dep.bin`. `mkinitramfs`
    writes a **filtered** `modules.dep` covering only the modules it copied in —
    so a `.ko` added afterwards has no line, and `modprobe` cannot see it even
    though the file sits right there.

    `insmod` with an explicit path does not consult the database, which is why
    the beacon image's `insmod /lib/modules/<kver>/kernel/drivers/watchdog/
    imx2_wdt.ko` worked while `/conf/modules` did not. That difference — same
    module, same box, same image lineage — is the whole diagnosis.

    A **real** build is fine: `mkinitramfs` runs `depmod` itself, so listing a
    module in `configs/initramfs/modules` is sufficient and correct. The trap
    applies only to hand-patched images, which is what the boot debugging used.
    When hand-patching, regenerate: `depmod -b <tree> <kver>` (kmod's depmod
    parses ELF and is architecture-independent, so it runs fine in an amd64
    container over an armhf tree). Note `/lib` is a **symlink to `usr/lib`** in
    these images, so `/lib/modules/...` resolves at runtime while the archive
    genuinely contains only `usr/lib/modules/...`.

18. **Getting eyes on a boot: there IS a serial console, and netconsole is the
    fallback when the adapter is not attached.** Read the serial section first —
    it is strictly more informative than netconsole, because it starts at power-on
    and shows uBoot, which netconsole structurally cannot.

    **Serial console.** A USB-TTL adapter on the CuBox console header at
    **115200 8N1** gives the full boot log. It is an operator tool, attached on
    demand rather than permanently wired, so a given box may or may not have one
    on it — check before planning around it. Verified working on cubox-1
    (2026-09-18): the adapter enumerated as `/dev/cu.usbserial-DB008PJ0`, and the
    kernel cmdline carries `console=ttymxc0,115200`, so kernel output is already
    directed at the port with no change to `boot.scr`.

    Three things about reading it on macOS, the first of which cost a wrong
    "the adapter is not connected" conclusion:

    - **`stty -f $DEV 115200` followed by `cat $DEV` does not work.** The settings
      do not survive the close of the device between the two processes, so `cat`
      reopens at its default baud and every byte arrives framed wrong. The tell is
      a *repeating* pattern — measured: `g W Z g W Z` — which is what a baud
      mismatch looks like and is easy to mistake for a bad adapter or a floating
      pin. A floating input reads as noise, not as a rhythm.
      Use `screen` instead, which sets the baud within its own open and can log
      detached — this is the working recipe:

          cd /tmp && rm -f screenlog.0
          screen -L -dmS cuboxcap /dev/cu.usbserial-DB008PJ0 115200
          #   ... power-cycle or trigger the boot ...
          screen -S cuboxcap -X quit
          cat /tmp/screenlog.0

    - **Use `/dev/cu.*`, never `/dev/tty.*`.** The `cu` (call-up) device does not
      block waiting for DTR the way `tty.*` does, so it cannot hang your capture.
      Opening it did not reset the box (checked: `uptime` unbroken across the
      port open), but a `tty.*` open is the one that can assert the modem lines.
    - **A running box is silent on the console.** Nothing printks when nothing
      happens, so an empty capture proves nothing about whether the adapter is
      wired. Prove the path cheaply, with no reboot, by making the kernel speak
      and looking for it:

          # on the box
          echo "SERIALPROBE-$$" > /dev/kmsg

      If the marker appears in the capture, the console works and you will see
      the next boot from uBoot onward.

    - **SysRq over the serial console reboots a wedged box with no physical
      access, and this is the recovery path for the item-47 shutdown hang.**
      Verified on cubox-1 (2026-09-18) against a box hung mid-shutdown for 20+
      minutes with 100% ping loss: BREAK then `b` on `/dev/cu.usbserial-DB008PJ0`
      had it back at `U-Boot SPL` within seconds. This matters because the hang
      does **not** recover on its own — PID1 never reaches `systemd-shutdown`, so
      the item-19 watchdog is never armed and there is no in-kernel escape. The
      only previous remedy was pulling power.

      The kernel must actually support it. Check the config rather than assuming:

          CONFIG_MAGIC_SYSRQ=y
          CONFIG_MAGIC_SYSRQ_SERIAL=y                 # serial BREAK is enabled
          CONFIG_MAGIC_SYSRQ_DEFAULT_ENABLE=0x01b6    # 438
          CONFIG_MAGIC_SYSRQ_SERIAL_SEQUENCE=""       # empty => BREAK, not a string

      Read the mask as bits — 438 = 0x1B6 sets bit 1 (console loglevel), 2 (SAK),
      4 (nice), 5 (**sync**), 7 (**reboot/poweroff**) and 8. Two consequences:

      - **`b` is enabled, so the reboot works.** Send `s` (sync) first only if a
        writable filesystem is mounted; on a hung shutdown `/` is NFS read-only,
        the tmpfs layers are RAM, and `/mnt/state` has already unmounted, so a bare
        `b` is safe and a `sync` on a dead network can itself block.
      - **Bit 3 (0x8, task dumps) is NOT set, so `w`/`t` are disabled** — SysRq
        cannot show you the blocked tasks. Do not plan a diagnosis around it.

      `screen` cannot send a BREAK, and two processes cannot hold the port at
      once, so quit the capture session first (the `screenlog.0` on disk survives)
      and drive the port from Python. `termios.tcsendbreak` is what emits the
      BREAK; set 115200 8N1 in the same `tcsetattr` as the send, because baud
      settings do not survive a close:

          screen -S cuboxcap -X quit
          python3 -c 'import os,termios,time
          fd=os.open("/dev/cu.usbserial-DB008PJ0", os.O_RDWR|os.O_NOCTTY|os.O_NONBLOCK)
          a=termios.tcgetattr(fd); a[0]=0; a[1]=0
          a[2]=termios.CS8|termios.CREAD|termios.CLOCAL; a[3]=0
          a[4]=termios.B115200; a[5]=termios.B115200
          termios.tcsetattr(fd, termios.TCSANOW, a)
          termios.tcsendbreak(fd, 0); time.sleep(0.4); os.write(fd, b"b")'

      A BREAK is a long low on the line, so it is baud-independent; the `b` that
      follows is not, which is why the speed must be set before the write.

      Note `Reset cause: WDOG` in the uBoot banner afterwards is **expected and
      not evidence of a watchdog recovery** — i.MX6 `machine_restart` triggers the
      SoC reset through the watchdog, so a clean software reboot reports the same
      thing. Do not read it as the item-19 self-recovery having fired.

    **netconsole** is for when no adapter is attached, and the rest of this item
    still applies to it. Two pieces, both already present in the stock image:

    - **`/init:222` is `[ -n "${netconsole}" ] && /sbin/modprobe netconsole
      netconsole="${netconsole}"`**, and `/init:82` sources `conf/conf.d/*`.
      So dropping `conf/conf.d/netconsole` into the image enables it with no
      change to `boot.scr` and no re-flash of the SD card. Syntax:

          netconsole="6666@192.0.2.66/eth0,6666@192.0.2.164/<mac>"

      i.e. `[src-port]@[src-ip]/[dev],[tgt-port]@<tgt-ip>/[tgt-macaddr]`.
      Receive it with a UDP listener on 6666 — and note this streams the whole
      kernel log, so log it to a file rather than to a monitor that emits one
      notification per line.

    - **netconsole cannot be loaded until the netdev exists**, so it is
      structurally too late for the FEC and PHY probe messages — the exact ones
      worth having. `echo "<line>" > /dev/kmsg` turns any string into a fresh
      `printk`, which netconsole then forwards, so `dmesg | while read -r l; do
      echo "$l" > /dev/kmsg; done` replays the ring buffer over the wire. This
      is what makes the technique useful rather than merely clever.

    The ordering constraint is real and easy to get wrong: `/init` runs
    `run_scripts /scripts/init-top` (219), then the netconsole modprobe (222),
    then `load_modules` (224). Since `fec` is loaded by `load_modules`, netconsole
    would be attempted *before* eth0 exists. Loading FEC from an `init-top`
    script — registered in `/scripts/init-top/ORDER`, which `run_scripts`
    **sources as shell**, not as a directory listing — is what closes that gap.

19. **`imx6q_cpufreq` produces two different failures, and only one of them needs
    hands.** They are easy to conflate because both present as "the box stopped
    answering", and an earlier revision of this file did conflate them — it
    claimed a single permanent wedge requiring a power cycle. That is wrong for
    the common case and it sent a working boot to the bin:

    | | trigger | looks like | outcome |
    |---|---|---|---|
    | **boot stall** | driver *loads*, schedutil asks for a transition | ping 100% loss, no SSH, netconsole still streaming | **self-clears in ~6 min** |
    | **shutdown hang** | `rmmod imx6q_cpufreq` | ping answers, SSH refused (mid-shutdown) | **~13 min, via the shutdown watchdog** |

    Both are avoided the same way: never let the module load at all. Do not
    `rmmod` it either — an unloaded driver cannot be a problem, but unloading one
    wedges the box harder than loading it does.

    The driver changes CPU frequency. The i.MX6Q branch of `imx6q_set_target()`
    calls `clk_set_parent(PLL1_SW, STEP)` **unconditionally** and has **no
    same-frequency early return**, so *every* transition reparents the mux. That
    runs the clk notifier chain into `twd_rate_change()`, the ARM TWD timer's
    notifier, which issues a *synchronous* cross-CPU call
    (`on_each_cpu()` → `smp_call_function_many_cond()`) and blocks in
    `generic_exec_single()` waiting for an ACK IPI — **while holding the clock
    framework locks**. If another CPU is in a long IRQ-disabled region when the
    IPI lands, the ACK never comes and CPU0 spins — for minutes, until that other
    CPU's IRQ-disabled region ends and the IPI is finally taken:

        sugov_work -> __cpufreq_driver_target -> imx6q_set_target [imx6q_cpufreq]
          -> clk_set_parent -> clk_core_set_parent_nolock -> __clk_recalc_rates
          -> __clk_notify -> srcu_notifier_call_chain -> twd_rate_change
          -> on_each_cpu_cond_mask -> smp_call_function_many_cond   <-- spins

    Long-standing and upstream, not ours: reported against 4.0.5 on
    linux-arm-kernel in June 2015 with a byte-for-byte identical trace. Nothing
    in `/etc` loads the module — it arrives by udev modalias autoload during
    coldplug, and it races the GPU driver's probe.

    **During the stall the box is a zombie, not a dead one, and that is what
    makes it confusing.** `netconsole` keeps streaming (TX is issued by `printk`
    on the spinning CPU0 itself) while `ping` gets 100% loss. The reason is IRQ
    affinity: on ARM, IRQs default to CPU0, so the FEC's NAPI poll is stuck
    behind the spin and **network RX is dead**. There is no inbound path at all.
    And it will not reset itself, because `imx2_wdt` is loaded and the kernel is
    built `CONFIG_WATCHDOG_HANDLE_BOOT_ENABLED=y`, so the kernel core keeps
    petting the hardware watchdog — the very mechanism item 14 relies on for
    netboot. So the stall has to clear in-kernel or not at all.

    **It clears in-kernel, in roughly 6 minutes. Wait, do not power-cycle.**
    Measured on cubox-1: written off as a zombie, then found booted — `uptime`
    20 min, `sshd` listening, `overlay on /` active, `systemctl --failed` clean —
    with no intervention. Everything before that point had been inferred from the
    *absence* of a login prompt, which during a stall is indistinguishable from a
    dead box. Expect ~6 min from power-on to a login prompt against ~40-60 s
    healthy. The stall is consistent with CPU0 blocked in `generic_exec_single()`
    waiting on an ACK IPI from a CPU inside a long IRQ-disabled region: when that
    region ends, the IPI is taken, the call completes, the boot proceeds.

    **The rule: give a boot at least 8 minutes before calling it failed.** Ping
    loss plus a silent port 22 is exactly what a recoverable stall looks like.
    The discriminating signal is netconsole — if the `sugov:0` reports keep
    arriving and nothing else happens, wait; if they stop and SSH is still dead,
    that is something else.

    **The genuinely fatal mode is `rmmod`, not load.** `rmmod imx6q_cpufreq`
    blocks in D state, unkillable, in a *different* place from the boot stall:

        sys_delete_module -> bus_remove_driver -> driver_detach
          -> platform_remove -> imx6q_cpufreq_remove [imx6q_cpufreq]
          -> cpufreq_unregister_driver -> subsys_interface_unregister
          -> cpufreq_policy_free -> cpufreq_policy_put_kobj
          -> __wait_for_common                        <-- waits forever

    The live box survives the `rmmod` itself (no stall, SSH stays up, `lsmod`
    shows `imx6q_cpufreq 24576 -1` — refcount −1, a dying module), so it looks
    survivable. It is not: `systemd-shutdown` waits on that D-state task, which
    cannot be signalled, so a shutdown or reboot started afterwards stops
    partway. The box ends up pingable with no sshd — no inbound path at all.

    **It does still come back, in roughly 13 minutes, and the mechanism is worth
    knowing because it is the opposite of the boot stall's.** At shutdown
    `systemd-shutdown` opens the hardware watchdog itself:

        systemd-shutdown[1]: Using hardware watchdog 'imx2+ watchdog', device /dev/watchdog0
        systemd-shutdown[1]: Watchdog running with a hardware timeout of 10min.

    When shutdown cannot complete, nothing pets it, and 10 minutes later the SoC
    resets. Measured: shutdown began 03:09:19, the box was booting again by
    ~03:22:38 — the ~10 min watchdog, then reboot, TFTP and kernel. So the
    recovery is *not* in-kernel (as it is for the boot stall) but a hardware
    reset that only exists because a shutdown was in progress. Note the practical
    consequence: **that escape hatch is not available while the box is merely
    booting** — during the boot stall nothing has opened the watchdog with a
    deadline, which is exactly why the stall needs its own separate explanation.

    So: wait ~15 minutes before reaching for the power cable. But the real rule
    is not to `rmmod` this driver at all — the mask must be in place before it
    ever loads rather than applied by unloading it afterwards.

    **Do not "fix" this with `cpufreq.default_governor=performance`.** That
    removes the *schedutil*-driven transitions only. `CONFIG_CPU_THERMAL=y`
    means the `step_wise` thermal governor throttles by lowering `policy->max`,
    which calls `set_target` again — precisely when the box is hot *and* loaded,
    which for a transcoder is the worst possible moment. Only not loading the
    driver removes the failure mode.

    **The fix lives in `cubox-overlay`** (`configs/initramfs/scripts/
    nfs-bottom/cubox-overlay`), which writes into the seeded tmpfs `/etc` before
    `run-init`, so the mask is in place before systemd starts udev coldplug:

        blacklist imx6q_cpufreq
        install imx6q_cpufreq /bin/true

    It is now **also baked into the image** (`provision-rootfs.sh` writes
    `/etc/modprobe.d/cubox-cpufreq.conf`), because the boot hook's `/etc` is a
    tmpfs seeded from an archive: if that seed ever fails, `/etc` falls back to
    the read-only image copy, and this file is then the only thing between the
    board and the CPU driver that hangs it.

    The initramfs hook remains the *primary* home rather than the rootfs, because
    the rootfs is *shared* — an older deployed vintage would otherwise still
    wedge, and the initramfs is what is under our control at every boot.

    The cost is low here: the VPU does the H.264 work, not the CPU. The thing to
    watch is the other side of that trade — with no cpufreq driver there is no
    thermal throttling at all. That is worse than it sounds, because on this
    board there is **no thermal zone to read and no thermal trip to fire**, so
    nothing throttles *and* nothing shuts the box down if it gets hot:

        ls /sys/class/thermal/thermal_zone*   -> (nothing; no zones exist)
        ls /sys/class/thermal/cooling_device* -> three, all gpu (etnaviv), not cpu

    Do **not** read that as a missing device-tree node. The served DTB does
    describe it, enabled and live:

        /proc/device-tree/soc/bus@2000000/anatop@20c8000/tempmon
            compatible = "fsl,imx6q-tempmon"

    The gap is that `imx_thermal` loads and then **binds to nothing** — its
    driver directory holds only `bind module uevent unbind`, with no device
    symlink — and it prints no probe message either way. So the node is present
    and the driver is present and the two never meet.

    **This was an open question here for a while and it is now ANSWERED — and the
    answer is that it is a direct consequence of this very item's cpufreq mask,
    not an independent fault.** The two paragraphs above say "with no cpufreq
    driver there is no thermal throttling at all", which is true, but the reason
    there is no thermal *zone* either is not a mystery about device matching.
    `/sys/kernel/debug/devices_deferred` names it in one line:

        20c8000.anatop:tempmon    imx_thermal: failed to register cpufreq cooling device

    The driver's own strings carry the pair, so this is its code path and not an
    inference:

        %s: CPUFreq policy not found
        failed to register cpufreq cooling device
        imx_thermal_register_legacy_cooling / cpufreq_cpu_get / cpufreq_cooling_register

    `imx_thermal_probe()` calls `imx_thermal_register_legacy_cooling()`, which
    does `cpufreq_cpu_get(0)` to bind a CPU cooling device to the new zone. With
    `imx6q_cpufreq` masked there is no policy, the lookup returns NULL, the
    registration fails, and the probe is left deferred — forever, because a
    masked module can never appear to satisfy it. Confirmed on the same box:
    `/sys/devices/system/cpu/cpu0/cpufreq/` is **empty**, and the boot log carries
    `cubox-overlay: step3 ok: masked imx6q_cpufreq`. The `nvmem`/`imx-ocotp0`
    guess recorded here previously was **wrong** — that provider is bound
    (`imx-ocotp0`, and `imx_ocotp -> 21bc000.efuse`), and it was never the
    blocker.

    So the cost of the cpufreq mask is larger than this item originally priced:
    it does not merely remove throttling, it removes the **temperature reading
    itself**. There is no thermal zone, so nothing can be measured, throttled, or
    used to trigger a shutdown. Do not go looking for a DT patch: the failing
    call is the driver's own legacy-cooling registration and runs regardless of
    what the served DTB's cooling maps say. The three routes, and why the first
    two are not worth it — (a) unmask cpufreq: reintroduces the ~6-minute boot
    stall and the ~13-minute shutdown hang; (b) supply a no-op cpufreq driver so a
    policy exists: real work, and it must never call `imx6q_set_target`, which is
    where the PLL-reparent hang lives; (c) accept it. Treat "watch the thermal
    zone" as not currently possible on this fleet, and treat any sustained-load
    plan — which is exactly what the FFmpeg post-processing role is — as needing
    an answer to "what protects this fanless box from cooking itself" that does
    not come from the thermal subsystem.

    **VERDICT — asked and answered on 2026-09-23: the module does not need
    fixing. Keep the mask, permanently.** It is in place at two layers and
    verified live on cubox-1: `modprobe -n -v imx6q_cpufreq` prints
    `install /bin/true`, `/sys/devices/system/cpu/cpu0/cpufreq/` does not exist,
    and the boot log carries `cubox-overlay: step3 ok: masked imx6q_cpufreq`.
    Unmasking is not a fix, it is a regression — it buys back a CPU frequency
    and pays with the ~6-minute boot stall and the ~13-minute shutdown hang.

    Three measurements taken while settling that are worth more than the verdict
    itself, because they price the mask and close two tempting wrong fixes.

    - **The mask costs CPU frequency, not merely frequency *scaling*, and that
      was not priced before.** The board is a 996 MHz part running at **792
      MHz**: uBoot says so in its own banner —
      `CPU: Freescale i.MX6Q rev1.2 996 MHz (running at 792 MHz)` — and
      `/sys/kernel/debug/clk/clk_summary` agrees (`arm 792000000`,
      `pll1_sw 792000000`, `step 396000000`). uBoot sets 792 MHz and the driver
      is what would have raised it. So the price is **up to +26% on CPU-bound
      work** (996/792), which lands squarely on the one CPU-dominated step in an
      offline transcode — the software deinterlace of item 41. **Every capacity
      number in items 39 and 41 was measured at 792 MHz**, so unmasking would
      improve them by about that much and still leave live transcode below
      realtime (0.30x -> ~0.38x). It changes no conclusion; do not re-run the
      matrix to chase it.

    - **The thermal gap is a cpufreq problem and NOT a device-tree problem —
      measured, because the DT looks exactly like a second blocker.** The served
      DTB has **no `thermal-zones` node at all**, confirmed against the real
      path: `ls /sys/firmware/devicetree/base/` lists 28 top-level nodes and no
      thermal or temp node among them. That reads as an independent reason the
      zone cannot exist. It is not one: `imx_thermal.ko` imports
      `thermal_zone_device_register` and carries the literal zone name
      `imx_thermal_zone`, and carries **no** `devm_thermal_of_zone_register`
      symbol. This kernel's driver therefore registers a *legacy* zone whose
      trips are defined in the driver, and the absent DT node is irrelevant to
      it. **A cpufreq policy is the only thing missing** — which keeps route (b)
      smaller than this item priced it, and removes a DTB patch from the
      candidate list. That fix would have cost a kernel rebuild and a TFTP
      redeploy and changed nothing at all.

    - **`/dev/mem` is not a way around the missing sensor**, and this is worth
      having measured rather than assumed, because it is the obvious workaround:
      `od -j $((0x020C8180)) -N 16 /dev/mem` (TEMPMON) and the same against the
      CCM at `0x020C4000` both return **`Bad address`**, while RAM at
      `0x10000000` returns `Operation not permitted`. `CONFIG_STRICT_DEVMEM=y`.
      Do not plan a register-poking temperature reader.

    **The one temperature instrument this fleet does have, and it is free.**
    uBoot prints the SoC junction temperature in its banner at every boot:

        CPU:   Extended Commercial temperature grade (-20C to 105C) at 36C

    It is sampled about a second after reset, so it understates the peak by
    however much the SoC cools between the load stopping and the banner — but it
    is a real reading, it needs no change to anything, and it is already on the
    wire for the box with a serial console. **Run the intended sustained load,
    reboot, read the banner.** That is the cheap way to decide whether these
    fanless boxes need protection *before* building any — and it is why "watch
    the thermal zone" has a partial answer after all: it cannot be watched
    continuously, but it can be sampled at every boot.

    **A caution about how this was nearly got wrong, because it cost two wrong
    conclusions in a row — and the explanation this item first recorded for it
    was itself one of them.** `find /proc/device-tree -iname "*temp*" -o -iname
    "*thermal*"` returns **nothing** even when both match. The cause given here
    used to be "`-o` with no explicit `-print` binds the implicit print to the
    last expression only". That is a real `find` trap in general and it is
    **not** what is happening: the parenthesised form returns nothing too.
    Measured on cubox-1 (2026-09-23), all three of these return empty:

        find /proc/device-tree -iname "*temp*" -o -iname "*thermal*"    -> nothing
        find /proc/device-tree \( -iname "*thermal*" -o -iname "*temp*" \) -print -> nothing
        find /proc/device-tree -name tempmon -print                     -> nothing

    **`/proc/device-tree` is a symlink to `/sys/firmware/devicetree/base`, and
    `find` does not follow it without `-L`.** The same query against the real
    path, or with `-L`, finds the node immediately. So the emptiness was a
    statement about the *symlink*, not about the tree — and because `tempmon` is
    demonstrably present, "the node is absent" was never inferable from it.

    The test that "confirmed" the correction compounded it: it used `-maxdepth 3`
    against a node at depth 4, so it also returned nothing, for a third reason
    and one entirely self-inflicted. Three consecutive empty results, three
    different causes, and only the last was found by asking what the check could
    actually express.

    **Use `ls` for a top-level question** (`ls /sys/firmware/devicetree/base/`)
    and the real path for a deep one; `find` on `/proc/device-tree` answers
    nothing either way. The DTB is also a file and can simply be parsed —
    `scripts/dtb-dump.py` walks one with no `dtc` or `libfdt`. With no filter it
    lists every non-okay node, which is how the item 16 question about
    `ethernet-phy@0` was settled.

20. **A QTS NFS export must be named the way `showmount -e` advertises it, and
    the wrong form fails *only under NFSv3* — which is why it looked like a
    working boot.** QTS's `mountd` resolves a requested path against its **export
    namespace**, where this share lives at `/cubpxe`. Given the real filesystem
    path it fails to match an export and serves the **export root** instead —
    `rc=0`, no error, wrong directory.

    The trap is that the failure is version-dependent, so it does not present as
    a path problem at all. Measured on cubox-1 with klibc's own `/bin/nfsmount`
    staged out of the deployed initrd (the item 12 technique — mount a tmpfs,
    untar `bin/` + `/lib/klibc-*.so`, `mknod dev/null c 1 3`, bind `/proc`, then
    `chroot`):

    | `nfsroot=` path form | `nfsvers` | result |
    |---|---|---|
    | real `/share/HDA_DATA/cubpxe/nfsroot` | **3** | **export root** — `rc=0`, silent, WRONG |
    | real | 2 | valid Debian root |
    | short `/cubpxe/nfsroot` | 3 | valid Debian root |
    | short | 2 | valid Debian root |

    So the real form resolves **only under NFSv2**. With `vers=3` it quietly
    mounts the export root, `/etc/debian_version` is absent, and the A/B/C/D
    fallback chain in the deployed `/scripts/nfs` walks down to its NFSv2 variant
    and boots anyway — on **NFSv2, UDP-only, by accident**. That is what cubox-1
    did for its whole early life: `/proc/fs/nfsfs/volumes` showed the root on v2
    (`dev 0:23`) with the failed v3 export-root attempt (`dev 0:22`) still
    stacked underneath it, and the overlay's *lower* layer was NFSv2 — precisely
    the case item 12's overlay notes say cannot supply reliable `d_type`.

    Two consequences worth carrying forward:

    - **`BACKUP_CUBOX_DIR=/share/HDA_DATA/cubpxe` is correct as written and must
      not be "fixed" to match.** It is a NAS-side filesystem path used over SSH,
      where the real path is the right one. Only the *NFS export path* takes the
      short form.
    - **klibc's `nfsmount` and nfs-utils' `mount.nfs` resolve paths identically
      here.** An earlier revision of this item reasoned that klibc must differ
      from nfs-utils and that the kernel's root mount was therefore fine. The
      staged test disproved it; the real explanation is the v2 fallback above.
      Do not re-derive this from the client's identity — measure it.

    **`/proc/fs/nfsfs/volumes` is how to read the NFS version of a mount**, and
    it is per-*superblock*, so it reports mounts `/proc/mounts` cannot. It is
    also what answered the long-standing "why is the NFS root absent from
    `/proc/mounts`" question: `run-init` discards the initramfs root the
    mountpoint lived in, so the mount is **detached** and survives only as a
    superblock referenced by the overlayfs lower.

21. **`net.ifnames=0` is not needed on this board, and it silently arms
    `ifup@eth0.service` against the kernel's `ip=` parameter.** Two independent
    facts that only interact when you add the flag.

    - **The flag's stated justification is false.** Debian's
      `/usr/lib/systemd/network/99-default.link` is
      `NamePolicy=keep kernel database onboard slot path` — `keep` is **first**,
      so the kernel name `eth0` survives with no help. The card booted many times
      with no such flag, on `eth0`, with `ip=...:eth0:off` resolving normally.
      The flag is retained as cheap insurance (a renamed interface is the one
      netboot failure that is both fatal and invisible without a serial
      console), but it is **not** why the boot works — do not cite it as such.
    - **It is not inert.** With it, systemd-udevd skips `net_setup_link`
      entirely, so the netdev ADD uevent reaches
      `/usr/lib/udev/rules.d/80-ifupdown.rules` —

          SUBSYSTEM=="net", ACTION=="add|remove", RUN+="ifupdown-hotplug"

      — and fires `ifup@eth0.service`, whose body is

          ExecStart=/bin/sh -ec 'ifup --allow=hotplug %I; ifquery --state %I'

      A **`static`** stanza for `eth0` in `/etc/network/interfaces` then
      collides with the address the initramfs already assigned, so `ifup` dies
      with `RTNETLINK answers: File exists`, the following `ifquery --state`
      returns 1 because ifupdown never recorded the interface as up, and **the
      unit is `failed` on every boot**. It must be

          allow-hotplug eth0
          iface eth0 inet manual

      **An earlier revision of this item ended there and said the stanza must
      still exist, because "no stanza at all gives `Unknown interface eth0` from
      the same unit". That is wrong, and item 27 is why it matters.** The unit
      is only reached through udev's `ifupdown-hotplug`, whose `net_ifup()` gate
      is

          TARGET_IFACE=$(ifquery --allow hotplug -l "$INTERFACE" || true)
          [ -z "$TARGET_IFACE" ] && exit 0

      Measured on cubox-1 (2026-09-18): with the stanza, that returns `eth0`;
      with **no** stanza it returns empty, so the helper exits *before* starting
      the unit. The unit never runs, so it cannot fail, and `Unknown interface
      eth0` is unreachable. `manual` is therefore **not** the right stanza — it
      is harmless at boot and harmful at shutdown, because it is what puts eth0
      into `/run/network/ifstate` and so into `ifdown -a`'s path. The correct
      content for this file is:

          auto lo
          iface lo inet loopback

      with no eth0 stanza at all. `manual` remains the right answer for any
      *other* interface the cmdline does not own; it is specifically wrong for
      the one carrying the NFS root.

    **That file is not part of the shared rootfs.** It is written by
    `scripts/03-build-state.sh` into the per-device state export and restored at
    boot, so this is fixed by re-running `03-build-state.sh` and rebooting — no
    rootfs rebuild, and no need to touch the other CuBox.

    **The general lesson, which cost a wrong attribution here.** Regenerating
    `boot.scr` from the repo template while making the item-20 fix carried
    **four** changes onto the card at once (`nfsroot` path form, `vers=` →
    `nfsvers=`, dropping `tcp`, and adding `net.ifnames=0`), because task #20 had
    queued the last one separately. When a *new* symptom appears after a change,
    `diff` the deployed artifact against the regenerated one **before** blaming
    the change you meant to make — `diff boot-cubox-1.cmd.deployed
    boot-cubox-1.cmd` named the culprit in one command, and the culprit was not
    the change under discussion.

22. **A non-root user cannot read any file that lives on the NFS lower of the
    overlay — every such access fails with `EOPNOTSUPP` (Error 95). The same
    file read directly off the NFS mount, by the same uid, succeeds, and root is
    unaffected everywhere. This is the most consequential defect found on this
    fleet so far.**

    It surfaced while chasing something much smaller (`apt` could not resolve
    `deb.debian.org`), and it cost a long misdiagnosis in the other direction
    first. That wrong answer is recorded here because it was so convincing.

    **The symptom is `Operation not supported`, not `Permission denied`**, and it
    appears in whichever way you happen to ask:

        # apt
        Could not resolve 'deb.debian.org'      (and, with one nameserver,)
        Couldn't execute /usr/bin/apt-key to check ... InRelease
        # systemd, for any unit with User=
        Main processes terminated with: code=exited/status=203     (EXIT_EXEC)
        # a trivial setuid-then-exec
        chroot --userspec=nobody:nogroup / /bin/echo OK
        chroot: failed to run command '/bin/echo': Operation not supported  rc=126

    Those read like three unrelated faults — DNS, GPG, privilege separation —
    and they are one fault.

    **The trap, in detail.** `chroot --userspec=nobody`, `su -s /bin/sh _apt`,
    `systemd-run --uid=nobody` and `setpriv --reuid` all fail identically, and
    the same commands with `root` all succeed, so the obvious reading is "this
    kernel cannot exec after switching to a non-root uid". That reading is
    **wrong**, and it survives several tests that appear to confirm it, because
    `execve` of a dynamic ELF also opens the *interpreter*
    (`/lib/ld-linux-armhf.so.3`) — and that file is on the NFS root. So the exec
    fails not because of the uid but because of a file `execve` opened on the
    caller's behalf. Copying the binary to tmpfs does not help, and neither does
    `/mnt/state` (a direct NFS mount): the interpreter is still on NFS. Three
    tests that look like they exonerate NFS all fail for that one reason.

    What settles it is to **exec the interpreter itself from tmpfs**, since
    `ld-linux-armhf.so.3` has no `PT_INTERP` and is directly executable. With
    `/dev/shm/ld.so` and `/dev/shm/cat` and `--library-path /dev/shm`, nothing
    on NFS is touched, and the harness runs correctly as `nobody` — which by
    itself disproves the uid theory. Feeding it NFS paths then gives a clean
    four-way split:

        /dev/shm/plain.txt        tmpfs, no overlay, no NFS   -> works
        /etc/hostname             overlay UPPER (tmpfs)       -> works
        /usr/lib/os-release       overlay LOWER (NFS)         -> EOPNOTSUPP
        /mnt/state/etc/hostname   direct NFS, no overlay      -> works
        (the same file, as root)                              -> works

    So it is not the uid, not the ELF loader, and — this is the part an earlier
    revision of this item got wrong — **not the mounter, and not NFS on its own.
    It is overlayfs over an NFS lower.**

    **The mount is not the variable. The layering is.** Every earlier attempt to
    blame the mounter was measuring the wrong thing. Measured on cubox-1
    (kernel 6.1.0-50-armmp), non-root read of `/usr/lib/os-release`:

        direct on the NFS mount, klibc's own `nfsmount` ......  works
        direct on the NFS mount, util-linux, same options ....  works
        direct on the NFS mount, ro or rw ....................  works
        overlay over that same mount .........................  EOPNOTSUPP
        overlay over a tmpfs lower ...........................  works
        overlay over NFS, export server-side rw ..............  EOPNOTSUPP
        overlay over NFS, export server-side ro ..............  EOPNOTSUPP
        any of the above, as root ............................  works

    The overlay is the only variable that survives, and it is **version-gated**:

        lower = NFSv2  ->  non-root through the overlay  works
        lower = NFSv3  ->  non-root through the overlay  EOPNOTSUPP

    NFSv2 is the version with no `ACCESS` procedure at all, which is what points
    at the v3 permission path — `nfs_permission()` asks the server via
    `nfs_do_access()`, and converts a server `EACCES` into `EOPNOTSUPP` when the
    requested mask is exactly `MAY_READ`. But the server is **not** what refuses:
    the failure reproduces on both the `ro` `nfsroot` export and the `rw`
    `state/cubox-1` export identically, while direct reads of both succeed for
    the same uid. **No QTS export change can fix this** — do not go looking for
    a squash or ACL option.

    Two instruments that look like they should settle it and do not:

    - **The `ACCESS` counter in `/proc/net/rpc/nfs` cannot discriminate.** First,
      field 2 of the `proc3` line is the *procedure count*, so `ACCESS` is field
      **7**, not 6. With that corrected the counter does not move for *any* of
      the cases above, including the ones that work — so the "delta 4 vs 0" in
      an earlier revision of this item was measuring nothing. Do not cite it.
    - **There is no `nfs_access` tracepoint on this kernel.** `events/nfs/` has
      no such event, so the earlier claim of "396 `nfs_access` events" was
      reading a file that does not exist.

    **Do not try to instrument this with kretprobes.** A return probe on
    `nfs_permission`, `ovl_permission` or `nfs_do_access` makes the ARM unwinder
    fail —

        unwind_frame from save_stack_trace_regs
        __ftrace_trace_stack from trace_event_buffer_commit
        trace_event_buffer_commit from kretprobe_trace_func
        kretprobe_dispatcher from __kretprobe_trampoline_handler

    — and the resulting dmesg flood saturates the console and **kills the SSH
    session**, twice, taking the run's output with it. If it must be run at all,
    run it detached with output under `/share/HDA_DATA/...`, and clear
    `kprobe_events` afterwards: leftover enabled probes hold the file busy
    (`cannot create .../kprobe_events: Device or resource busy`). Tracepoints
    are safe; kretprobes on these functions are not.

    **What this breaks, and what to do:**

    - **`jellyfin.service` ships `User=jellyfin`, so it cannot start** — its
      binary and every shared library are unreadable to it. This is why
      `scripts/03-build-state.sh` ran it as root for a while; that workaround is
      reverted now that the overlay is gone.
    - **`apt` cannot use its `_apt` sandbox**, so no `apt install` works on a
      CuBox as shipped. The *emulated* path never saw any of this: `01` runs apt
      inside Docker as root, where nothing drops privileges.
    - **The fix is to stop putting an NFS lower under the overlay — and it is
      done.** Overlayfs is gone; the root is mounted read-only at `/` with tmpfs
      over the writable paths. This keeps NFSv3 (the NFSv2 root was the other
      candidate, and it was only ever reached by accident) and fixes the defect
      for every non-root consumer at once. What remains of this item is the
      *diagnosis* — the tables above are what ruled out NFS itself, the mounter,
      the export and the uid, and they are still the cheapest way to tell this
      fault from the three lookalikes. Item 24 has the mechanism that replaced it.

    **Not determined:** the precise kernel field or function that differs
    between the direct and the overlayed v3 path. What is measured is the
    scoping — overlay + NFSv3 lower + non-root, client-side, independent of
    export, options, mounter and uid. Do not derive a fix from a guess about
    `NFS_CAP_ACCESS`; the discriminating test is the table above, and it costs
    one ssh and no reboot.

23. **The clock is months wrong at every boot, and it is a hard gate on the
    native build.** There is no NTP client in the rootfs and no working RTC, so
    systemd falls back to its `clock-epoch` floor — the rootfs build time. The
    box reported `Mon Apr 27 19:50 UTC 2026` against a real date of
    `Fri Sep 18 2026`, and `hwclock -r` read `1970-01-01`, i.e. the RTC holds
    nothing.

    `systemd-timesyncd` is **not installed**, not merely disabled, so
    `timedatectl` fails outright with `The name org.freedesktop.timedate1 was
    not provided by any .service files`. This is not cosmetic: `apt` rejects
    Release files whose `Valid-Until` has passed, so `apt update` fails before
    the native rootfs build can start — the very build that would install a
    proper NTP client.

    Anything already in the rootfs will do it; `curl` and `wget` both are, and
    both the Backup-NAS and the router answer with a correct header:

        date -s "$(curl -sI --max-time 5 http://192.0.2.60/ \
                     | tr -d '\r' | sed -n 's/^[Dd]ate: //p')"

    The durable fix is now in `provision-rootfs.sh` — in **both** copies at the
    time this was written, one file now (item 7):
    `systemd-timesyncd` is installed, and a `sysinit.target.wants` symlink for it
    is written directly. It cannot bootstrap itself — the package does not exist
    until the rootfs that installs it has been built — so the first build after a
    from-scratch debootstrap still needs the `date -s` above. That makes this a
    once-per-debootstrap problem rather than a once-per-build one.

    **That is necessary but NOT sufficient, and the gap was found on cubox-1
    (2026-09-19) only because the clock was still wrong after a full rebuild that
    carried the fix.** `systemd-timesyncd` is installed and enabled — both
    symlinks are present under `/etc/systemd/system/` — and it still never syncs,
    because the unit carries

        RuntimeDirectory=systemd/timesync
        StateDirectory=systemd/timesync

    and `/var/lib/systemd` sits on the read-only NFS root, so it dies in exactly
    the way item 36 describes for every other `StateDirectory=` user:

        systemd-timesyncd.service: Failed to set up special execution directory
            in /var/lib: Read-only file system
        Main process exited, code=exited, status=238/STATE_DIRECTORY

    It then trips `Start request repeated too quickly` and stays `failed`. So the
    clock problem in this item and the unit failures in item 36 are **one fault,
    not two**, and item 36's tmpfs over `/var/lib/systemd` is what actually fixes
    this. Read the two together: installing the package was the visible half, and
    the writable state directory is the half that lets it run.

    The diagnostic trap is worth naming. `systemctl is-enabled
    systemd-timesyncd` answers **`enabled`**, which is true and looks like a
    solved problem; `is-active` answers **`failed`**. Only the second one is the
    question "is the clock actually being synced", and an earlier revision of
    this item checked the first.

    **One correction worth carrying, because the obvious rationale is wrong.**
    Enabling a *package-shipped* unit needs neither a dbus nor us: dpkg runs the
    package postinst, which runs `deb-systemd-helper`, and the native build log
    shows it creating both symlinks by itself inside the chroot —

        Created symlink /etc/systemd/system/sysinit.target.wants/systemd-timesyncd.service
        Created symlink /etc/systemd/system/dbus-org.freedesktop.timesync1.service

    — so the explicit `ln -sf` in provisioning is belt-and-braces rather than
    load-bearing, and `ln -sf` is idempotent. Contrast the `cubox-state-*` units,
    where the same symlink IS load-bearing: those are our own files with no
    postinst, so nothing else would ever enable them. Do not generalise from one
    case to the other, and do not conclude from "chroot" that enablement needs a
    running system.

    Note the clock is not merely wrong at boot: with no RTC and no NTP, `date -s`
    does not survive a reboot either. Until timesyncd is in the running image,
    every boot restarts from the clock-epoch floor. That is why the hand-set
    clock has to be re-applied before *each* native build, not just the first.

    A second, independent `apt` failure worth knowing while debugging there:
    with **two** nameservers in `/etc/resolv.conf`, `apt` reports `Could not
    resolve 'deb.debian.org'` even though `curl` and `getent` resolve fine.
    Reducing to one nameserver makes resolution succeed. glibc 2.36 resolves
    against multiple servers in parallel and `apt` 2.6.1's seccomp filter
    predates that path. `curl` is unaffected, so **"curl works but apt cannot
    resolve" is the tell** — and note this is a *different* fault from the
    sandbox one above, which it will otherwise be confused with.

    **The wrong clock leaves a permanent fossil in the state export, and it reads
    exactly like a save that never happened.** Anything written to disk while the
    clock was months out keeps that timestamp forever, because `cubox-state`'s
    `rsync -a` *preserves source mtimes* — so the NAS copy of a file it synced
    correctly at 09:41 today still shows `Apr 28` if the box last wrote that file
    under the bad clock. Measured on cubox-1 (2026-09-20): a save that fired on its
    own timer, logged `checkpointed jellyfin.db` then `save complete`, and left
    `data/` with an mtime of exactly the save time — while `jellyfin.db` inside it
    read `Apr 28 00:56`, 172032 B. That is success, not staleness.

    NTP being fixed does not retire this: the fossil files keep their April mtimes
    until something rewrites them. So **do not judge a save by mtimes** — check
    `/mnt/state` is mounted (item 3's silent-failure gate), then compare md5s
    between the live box and the NAS export. That is decisive, costs one ssh, and
    is what actually settled it here.

    Also note the sibling trap in the timer itself: `cubox-state-save.timer` is
    `OnBootSec=10min` / `OnUnitActiveSec=15min`, so `LastTriggerUSec` is *legitimately
    empty* for the first ten minutes after any reboot. A verify run in that window
    sees an empty LAST and a service that has never started, which looks precisely
    like item 3's damage. Distinguish them before diagnosing.

24. **Writability without overlayfs: `/etc` is a tmpfs seeded from a cpio archive
    the rootfs carries, and klibc's `cpio` can only extract.** This is what
    replaced the overlay (item 22). The NFS root stays mounted read-only at `/`
    and is **never moved**; the boot hook mounts tmpfs over the paths that need
    to be writable:

        /etc        64M 0755  SEEDED from /usr/lib/cubox/etc.cpio
        /tmp       128M 1777  empty
        /var/tmp    64M 1777  empty
        /var/log    64M 0755  empty (+ /var/log/jellyfin as a mountpoint)
        /build      64M 0755  empty

    `/root` is deliberately **not** masked: a tmpfs over it would hide
    `/root/.ssh/authorized_keys` and lock us out of a box with no console. The
    cost is that root's `known_hosts` and shell history are unwritable; ssh
    warns and continues.

    Four things about this are traps rather than footnotes.

    - **klibc's `cpio` is EXTRACT-ONLY.** Its usage is `Usage: %s [-V] -i [<
      archive]` — there is no `-d`, no `-p`, no `-m`, and it reads newc only.
      Two consequences that shape the hook: the destination can only be the
      **cwd**, hence `cd "${rootmnt}/newetc"` before `cpio -i`; and directories
      are not created for you, so the archive is built with `find . -mindepth 1`
      and relies on `find`'s pre-order traversal to emit every directory before
      its children. Extraction was **measured**, not assumed: a GNU cpio 2.13
      newc archive of the live `/etc` extracts to a tree that `diff -r
      --no-dereference` reports byte-identical (768/768 entries, symlinks
      `/etc/mtab`, `/etc/localtime` and 284 under `/etc/ssl/certs` intact, modes
      preserved — `passwd` 644, `shadow` 640, ssh host keys 600). Do not
      "simplify" the archive generation to a single tar or to `cp -a`: there is
      no `tar`, `gzip` or `sed` in this initramfs at all (item 12).

    - **The archive is generated by the build-time hook, not by the rootfs build
      scripts** (`configs/initramfs/hooks/cubox-overlay`, which `mkinitramfs`
      sources on every `update-initramfs`). That means all three build paths —
      `01`, `06` and the native worker — refresh it automatically, so it cannot
      go stale relative to the tree it ships beside. It **fails the build**
      (`exit 1`, which aborts `mkinitramfs`) if `/etc/passwd` or
      `/etc/nsswitch.conf` is empty, if `cpio` is missing, or if the result is
      implausible (<100 entries or <10000 bytes). That guard is the important
      half: a half-built tree must not ship a poison archive, because the failure
      would appear as an unbootable box rather than as a build error.

    - **A failed seed must degrade, not kill the boot.** The hook mounts the new
      tmpfs first, extracts into it, and checks a sentinel (`passwd` **and**
      `nsswitch.conf` non-empty) *before* moving it over `${rootmnt}/etc`; on
      failure it `umount`s and leaves the read-only image `/etc` in place. The
      old hook had two failure paths that left `${rootmnt}` **empty** with no
      rollback — an unloggable box on a fleet with no serial console. This one
      never moves the root, so the worst case is "boots with a read-only `/etc`",
      which is also why the cpufreq mask is baked into the image as well as
      written by the hook (item 19). `05-verify-boot.sh` asserts the sentinel,
      because a tmpfs that mounted but whose extraction failed looks mounted and
      is empty.

    - **Every tmpfs mountpoint must exist in the image, and `01`'s teardown was
      deleting one of them.** The root is read-only at boot, so the hook cannot
      create the directory it is about to mount over — `_mount_tmpfs` says so
      explicitly and returns 1, and the boot continues with that path
      unwritable. For `/build` that is not a degraded boot but a broken one: the
      native build has nowhere to stage, and `05-verify-boot.sh` fails on the
      missing mount. The directory had two creators and one destroyer. Both
      provisioning copies made it at the time (`provision-rootfs.sh:192`, and the
      heredoc in `01` at its `mkdir -p /build`; that heredoc is gone now — item 7),
      but `01`'s teardown then ran
      `rmdir "$ROOTFS/build"` *after* unmounting the staging bind — removing the
      mountpoint from the packaged image. The bind and the mountpoint are two
      different roles on one path and both are needed: the bind is staging for
      the chroot, the empty directory is what the runtime hook mounts over.
      `01` now refuses to package while the bind is still mounted (an `rm -rf`
      through a surviving bind would delete the Mac-side build directory),
      `rm -rf`s it once the unmount is confirmed, and re-creates it with
      `mkdir -p -m 0755` followed by a `test -d` assertion. The gate in
      `verify-built-rootfs.sh` checks `/build` for exactly this reason — it
      caught the defect, and the tarball that would have shipped without it
      differed by precisely one empty member, `./build/`.

    **Rehearsing an initramfs hook without rebooting.** All of the above was
    verified on the running cubox-1 before anything was deployed, using a harness
    that runs the hook inside `unshare -m --propagation private` against a tmpfs
    stand-in root, then `remount,ro`s it and inspects the result. Three details
    make the difference between that harness working and lying to you — the first
    attempt at it was invalid:

    - **Do not bind klibc's `mount` over `/bin/mount`.** klibc's mount has no
      long options at all (item 12), so every later `mount --bind` in the harness
      fails and the whole rehearsal cascades into reporting a clean pass that
      never ran. Reach klibc's `mount`/`umount`/`nfsmount` through a **`PATH`
      shim**, which is also how the hook calls them — unqualified — and use
      `/bin/mount` by absolute path throughout the harness. Only `cpio` needs a
      real bind, because the hook names it as `/bin/cpio`.
    - **Put a marker file in the archive that is not in the source tree, and
      check for it after extraction.** Without one, a `cp -a /etc` stand-in
      followed by a *failed* extraction still leaves a full-looking `/etc`, and
      every sentinel passes for the wrong reason. The harness also `diff -r`s the
      seeded tree against the source, since entry counts and modes are necessary
      but not sufficient.
    - **`/scripts` does not exist on a booted box** — it lives only inside the
      initramfs — and the hook sources `/scripts/functions` unguarded, so the
      bind has no mountpoint and the hook dies at line 154. Creating that one
      empty directory is the only write such a harness makes outside its
      namespace; remove it again afterwards.

25. **Inside `scripts/01-build-rootfs.sh`, the container body is a SINGLE-QUOTED
    string — one stray apostrophe ends the script.** The body is passed as
    `docker run ... bash -euo pipefail -c '...'`, so a lone `'` anywhere inside
    it, in code *or in a comment*, terminates the string early. The symptom is
    `line NNN: unexpected EOF while looking for matching ''` followed by
    `syntax error: unexpected end of file`, which points at the end of the file
    rather than at the apostrophe that caused it. It is easy to do while writing
    prose comments ("klibc's", "the hook's") or while quoting a shell fragment
    (`grep -aq 'bin/cpio'`).

    There is a legitimate close/reopen idiom already in the file for lines that
    genuinely need a quoted value — `'"$TARBALL_NAME"'` — but new text should
    contain no apostrophes and no quoting at all. `bash -n` is what catches it,
    and it is in the pre-commit list at the top of this file.

    **The same class has a second location, and it is the one a reader will assume is safe:
    an apostrophe inside `${var:+word}`.** Item 40 has the measurement. In short,

        ok "prefix${flag:+ (from this box's journal)}"

    does not parse — bash ends the string at the apostrophe even though the whole thing is
    double-quoted — and the file dies ~200 lines later with `syntax error near unexpected
    token`. Rewrite the phrase without the apostrophe; do not try to escape it.

    **The sibling hazard, and it fails SILENTLY rather than loudly: an unquoted
    heredoc in these scripts EXPANDS, and `bash -n` cannot see it.** Several
    heredocs here are deliberately unquoted (`<<EOF`, not `<<'EOF'`) because
    their bodies interpolate — the fstab, `/etc/hosts`, `system.xml`, and the
    Jellyfin override. In those bodies every `$` and every backtick is live, and
    a backtick is *executed*. Measured on `scripts/03-build-state.sh`, whose
    Jellyfin override is unquoted: a comment reading ``a `touch` in that
    directory`` ran `touch` with no arguments on every invocation — the stray
    `usage: touch [-A [-][[hh]mm]SS] ...` on stderr was the only symptom — and
    wrote the comment out with the word missing:

        # Note what a  in that directory reports: success.

    The author had escaped every dollar in that heredoc (`\$JELLYFIN_WEB_OPT`,
    which is why those survive into the unit) and simply missed the one backtick.
    Confirmed by extracting the heredoc verbatim, running it, and diffing the
    result against the deployed `/etc/systemd/system/jellyfin.service.d/
    override.conf` — byte-identical, so the heredoc is the sole source and the
    diff is the whole of the damage. It was a comment, so nothing functional
    broke; a backtick in an `ExecStart=` line would have silently emptied it
    instead, and `bash -n` passes either way.

    So when editing any heredoc here, check which quoting it uses before writing
    prose in it: **quoted `<<'EOF'` bodies are literal and safe, unquoted `<<EOF`
    bodies are code.** Escape with a backslash if the metacharacter must survive.
    A repo-wide audit of every unquoted heredoc found exactly one instance of
    this, and no other, so it is a trap to respect rather than a mess to clean.

26. **Under `set -o pipefail`, `producer | grep -q pattern` returns 141 even when
    `grep` MATCHED — and it reads as "the artifact is wrong".** This aborted the
    2026-09-18 rootfs build at `01-build-rootfs.sh:564` with `the klibc cpio
    binary is not in the generated initramfs`, against an initramfs that
    contained it. The mechanism has nothing to do with the match: `grep -q` exits
    the *instant* it matches, closing its end of the pipe while the producer is
    still writing; the producer then dies of `SIGPIPE` (141), and `pipefail`
    promotes that non-zero left-hand status to the status of the whole pipeline.
    So the `|| failure-branch` fires on success.

    Measured on that exact image:

        zcat initrd.img | grep -aq bin/cpio   ->  rc=141 under pipefail
        zcat initrd.img | grep -aq bin/cpio   ->  rc=0   without pipefail

    with the match found in both cases. It bites only when the producer's output
    exceeds the 64 KB pipe buffer — `zcat` of a 19.5 MB initramfs certainly does,
    while the NAS-side checks (a few KB out of `getcfg`) cannot, which is why the
    same shape elsewhere in the repo is latent rather than broken. The fix is to
    remove the pipe: decompress to a file and `grep` the file, without `-q`, since
    there is nothing left to gain from an early exit once the data is on disk.

    Four corollaries, all of which cost time here:

    - **Anchor the pattern to the entry that must exist.** The old check grepped
      for `bin/cpio`, which matched `usr/bin/cpio` as a *substring* — passing for
      the wrong reason — and would equally have matched the text of any script
      that merely mentioned the path, including the source of the runtime hook
      itself. Name the path that is really in the image.
    - **That path is `usr/bin/cpio`, never `bin/cpio`.** The generated image is
      usr-merged: it has no `bin/` children at all, `bin` is a top-level
      **symlink** to `usr/bin`. The hook's absolute `/bin/cpio` resolves through
      that symlink at runtime and is correct as written; only a check against the
      archive's member *names* has to say `usr/bin`. Item 12's `/bin` listing
      comes from an older, hand-patched image and is not the generated layout.
    - **`cubox-rootfs-builder` has no `cpio`.** In-container, `cpio -t` returns
      `command not found`, and with stderr discarded that is indistinguishable
      from "the archive holds nothing" — the item-8 failure class exactly, and it
      makes every member check report FAIL against a good archive. Inspect
      archives on the Mac instead: copy the artifact out with `docker run --rm -v
      "$VOLUME:/r:ro" "$IMAGE" cat /r/<path> > local`, then use macOS `cpio`,
      which reads `newc` fine.
    - **The stored member names carry NO `./` prefix** — measured on cubox-1
      (2026-09-19) against the seed archive the native worker produces:
      `cpio -t` prints `udev`, `default/jellyfin`, `jellyfin/logging.json`. The
      hook builds the archive as `cd /etc && find . -mindepth 1`, whose *output*
      is `./default/jellyfin`, but **GNU cpio strips the `./` when it writes the
      name**, so the archived form differs from the command that produced it.
      An earlier revision of this item asserted the `./` was kept — that was
      inferred from the `find` command rather than measured, and a member check
      written to match it is **false for every archive**, which is the same
      defect as a check that is always true: it blocks good artifacts and says
      nothing useful while doing it. This was re-derived the hard way, by
      writing exactly that check into the worker and watching it fail against an
      archive that had the file all along. Match `default/jellyfin`, or if the
      container path ever needs to be covered too, `^(\./)?default/jellyfin$` —
      but measure before choosing.
    - **`conf/modules` lines carry a trailing space** (item 12), so `grep -qx nfs`
      fails against a correct file.

    The general rule, which this file keeps rediscovering: **when a check says an
    artifact is wrong, first prove the check can express the question.** Here the
    artifact was correct and the gate was lying — and the gate was mine.

27. **Two units run `ifdown` on eth0 during shutdown, and either one hangs the box
    forever — because `/` is NFS and `ifdown` flushes the address that carries it.**
    This is what made `systemctl reboot` uncompletable on cubox-1. It reproduced
    twice, and the second time proved a fix has to cover *both* callers rather than
    one.

    The two units, read from the built rootfs rather than from memory:

        ifup@eth0.service   ExecStop=/sbin/ifdown eth0
        networking.service  ExecStop=/sbin/ifdown -a --read-environment --exclude=lo

    Nothing else on the box calls `ifdown`: `ifupdown-wait-online.service` has no
    ExecStop, and the sysv `/etc/init.d/networking` is shadowed by the native unit of
    the same name. Grep for the callers rather than assuming them.

    **What those commands actually do** was settled with the same binary the shutdown
    uses, in dry-run — one ssh, no risk, no reboot:

        ifdown eth0 --no-act
            ip -4 addr flush dev eth0 ; ip link set dev eth0 down
        ifdown -a --read-environment --exclude=lo --no-act
            ip -4 addr flush dev eth0

    The **address flush is the fatal part**, and both do it. With the address gone the
    NFS root is unreachable, every RPC to it blocks in `D` state unkillably, PID1
    never reaches `systemd-shutdown`, the item-19 watchdog escape hatch is never
    armed, and the box simply stops.

    `nfs: server 192.0.2.60 not responding, still trying` on the console is
    **client-side** and is the tell that the client removed its own address — it is
    not evidence about the server. Confirmed from the Mac during the hang: 192.0.2.60
    answered ping, with rpcbind and nfs open and `showmount -e` listing `/cubpxe`
    normally, while the box's ARP entry read `(incomplete)`. This is item 13's lesson
    again: the cheap observation admits two readings, so check the other end.

    **`ifdown -a` including eth0 is the part that is easy to get wrong.** The natural
    assumption is that `-a` means the `auto` class, so the `allow-hotplug` /
    `manual` stanza of item 21 would exempt eth0. It does not: `--all` walks the
    interfaces in `/run/network/ifstate`, not just the `auto` class, and
    `ifup@eth0.service` puts eth0 there at boot by running `ifup --allow=hotplug
    eth0`. Measured: `cat /run/network/ifstate` gives `lo=lo` and `eth0=eth0`.

    The symptom misattributes easily for one more reason: `networking.service` sets
    `TimeoutStartSec=5min` but **no `TimeoutStopSec`**, so systemd's
    `DefaultTimeoutStopSec=90s` applies and the console spinner counts to
    `1min 31s`. That reads like one hung job rather than a box that has lost its root
    filesystem.

    **The fix is to delete the eth0 stanza from `/etc/network/interfaces`.** Not to
    change it, and not to override the units — delete it. The file then holds only

        auto lo
        iface lo inet loopback

    Both callers then skip eth0 entirely, because both go through ifupdown's
    interface table, and eth0 is not in it. Measured on cubox-1 (2026-09-18), with
    the stanza removed:

        ifdown eth0 --no-act                       -> ifdown: ignoring unknown interface eth0=eth0
        ifdown -a --read-environment --exclude=lo  -> the same, and ZERO `ip -4 addr flush` lines
        the same again with ifstate emptied (a fresh boot)  -> nothing to do, rc=0

    **And it costs nothing, which is the part item 21 got wrong.** The unit that
    would complain is only ever reached through udev's `ifupdown-hotplug`, whose
    `net_ifup()` bails out *before* starting it:

        TARGET_IFACE=$(ifquery --allow hotplug -l "$INTERFACE" || true)
        [ -z "$TARGET_IFACE" ] && exit 0        # <- empty with no stanza

    Measured: that returns `eth0` with the stanza and **empty** without it, so
    `ifup@eth0.service` is never started, cannot fail, and eth0 never reaches
    `/run/network/ifstate` — which is the entry `ifdown -a` walks. Removing the
    stanza is upstream of the whole mechanism rather than a patch on it.

    **This is the only fix available that needs no reload and no rebuild**, because
    ifupdown reads `/etc/network/interfaces` at *runtime*. `scripts/03-build-state.sh`
    writes it, so this lands with a re-run of that script and a reboot. It also
    **reverses item 21's** "the stanza must still exist" — see that item.

    Coupling to respect: `cubox-state`'s `save_etc` rsyncs the live `/etc/network`
    back into the export every 15 minutes, so a hand-edit of the live file on a
    running box must match what `03-build-state.sh` writes or the next save reverts it.

    **The `ExecStop=` drop-ins are kept as defence in depth**, covering an interface
    that is put back into the table for some other reason:

        [Service]
        ExecStop=

    That is honest rather than a hack: ifupdown did not configure this interface — the
    address, netmask, gateway and DNS all arrive on the kernel command line — so
    there is nothing for `ifdown` to undo legitimately. Stopping either unit becomes
    instantaneous, and `ExecStopPost` (which only touches
    `/run/network/restart-hotplug`) still runs. But they carry the reload requirement
    below, which the stanza fix does not, so they are the second line and not the
    first.

    Four things about the drop-ins in particular:

    - **Fixing one caller just moves the hang to the other.** After
      `ifup@eth0.service` was neutered, the next boot stopped it cleanly —
      `[ OK ] Stopped ifup@eth0.service`, no stall — and then stalled on
      `networking.service` instead. A single-unit fix that appears to work is only
      evidence that the *other* caller has not run yet.
    - **A state-restored systemd unit silently does not apply, because systemd caches
      unit configuration and the restore never reloads it.** This is the trap that
      made the first "successful" fix a lie, and it deserves its own bullet because it
      affects *every* unit the state export delivers — the Jellyfin override included.
      `configs/state/cubox-state`'s `restore_etc()` rsyncs the state tree over `/etc`,
      `/etc/systemd/system/` and all, but `cubox-state-restore.service` runs long after
      `networking.service` and `jellyfin.service` have been read. The files land on
      disk and nothing reads them. Measured after a clean reboot: the drop-in was
      present and correct at 265 bytes, while
      `systemctl show -p NeedDaemonReload networking.service` said **`yes`**,
      `ExecStop` was still the stock `ifdown -a`, and `DropInPaths` was **empty**.
      `systemctl daemon-reload` fixed it instantly, and only then did `ExecStop` go
      empty. **The false pass is the dangerous part**: the reboot that "verified" the
      fix had both drop-ins staged by hand *and* reloaded first, so it tested the
      manual path and not the durable one. `restore_etc()` now ends with a
      `daemon-reload`, which is the general fix for everything else the state export
      delivers — but it still cannot help a box that boots without it.
    - **Verify before rebooting, and check the right thing.** `systemctl show -p
      ExecStop networking.service` must be empty, `-p DropInPaths` must name the
      drop-in, and `-p NeedDaemonReload` must say `no`. The last one is what catches
      this trap: `ExecStop` alone looks correct the moment the file is written. Since
      the stanza fix needs none of that, `grep eth0 /etc/network/interfaces` returning
      nothing is the cheaper gate — and it is the one that holds on a fresh boot.
    - **The durable home for anything that must be in `/etc` before systemd reads it
      is the initramfs hook**, which writes into the seeded `tmpfs` `/etc` while
      `run-init` still has to happen — so the files are there from the first instant
      and nothing ever needs reloading — plus `provision-rootfs.sh` as the fallback
      for when the `/etc` seed itself fails, exactly as item 19 does for the cpufreq
      mask. That is where the `ExecStop=` drop-ins belong; folding them in is filed as
      a task. The stanza fix does not need it, because ifupdown reads its file at
      runtime, so it works today rather than at the next rebuild.

      **When that is folded in, note that the two sources cannot fight.**
      `restore_etc()` rsyncs with `rsync -a --no-owner --no-group` and **no
      `--delete`**, so a file the hook wrote into the seeded `/etc` is not removed
      when the state export lands over it — and `03-build-state.sh` already writes
      both drop-ins into the export (its lines 275 and 282). The state copy therefore
      wins on content and the hook copy only supplies the earlier arrival, so the two
      must be kept saying the same thing, but neither can erase the other. The
      corollary is worth carrying: **removing an `/etc` file by changing the state
      export alone will not work** on any box that has already booted with a hook
      version that writes it. Nothing in this repo currently relies on that, but a
      future "just drop it from 03" fix would appear to work on a fresh box and fail
      on every existing one.

    **Recovery when it does hang is SysRq-B over the serial console** — item 18 — which
    turns this from a power cycle into about a minute. Measured: `sysrq: Resetting`
    appeared in the capture and uBoot came straight back. `Reset cause: WDOG` on the
    following boot is **expected on i.MX6 and is not evidence that anything reset
    it**; do not read it as the item-19 watchdog having fired.

28. **`pgrep -f PATTERN` run over `ssh host 'CMD'` matches the shell running it, so
    the check reports "running" when nothing is.** This is item 8's rule inverted:
    there a check reported *nothing* for something that was present, here it
    reports *present* for nothing at all. Both are a check that cannot express the
    question, and both fail in the direction that looks like an answer.

    `remote()` in `scripts/07-build-native.sh` runs its command as
    `ssh host 'CMD'`, so the remote shell's **own command line contains the literal
    text of CMD** — and `pgrep -f` matches against full command lines, including
    that shell's. The pattern matches the check's own invocation, and pgrep exits 0
    every time.

    Measured on cubox-1 (2026-09-18), with no build running and `/build` empty:

        ssh box 'pgrep -f native-build-worker.sh'              -> a pid, rc=0   WRONG
        ssh box 'pgrep -f "[n]ative-build-worker.sh"'          -> nothing, rc=1 correct
        ssh box 'bash -s' <<< 'pgrep -f native-build-worker.sh' -> nothing, rc=1 correct
        ssh box 'ps -eo pid,args | grep native-build'          -> nothing        correct

    The third line is what isolates the cause: under `bash -s` the shell's argv is
    just `bash -s`, so the same pattern behaves correctly. It is the *invoking
    shell's command line*, not the pattern, and not anything on the box.

    **The bracket in `[n]ative` is the fix, not decoration.** The shell's command
    line holds `[n]ative-build-worker.sh`, which does not contain the substring
    `native-build-worker.sh`, so the regex cannot match itself. Verified that it
    keeps the true positive: against a stand-in process whose argv is
    `/bin/bash /build/native-build-worker.sh`, *both* patterns return its pid.

    **The bracket protects the invocation, not the command.** It defends only
    against the pgrep call matching *itself*; any *other* unbracketed occurrence
    of the name in the same remote command re-breaks it, because the invoking
    shell's argv is the entire script. Measured on cubox-1 (2026-09-19) against a
    live build:

        ssh box 'pgrep -f "[n]ative-build-worker.sh"'                  -> 2490
        ssh box 'grep -c . /build/native-build-worker.sh >/dev/null;
                 pgrep -f "[n]ative-build-worker.sh"'                  -> 1193, 2490

    and the extra pid names itself, caught while it lived:

        pid=1203 ppid=1196 cmd=bash -c grep -c . /build/native-build-worker.sh
                                 >/dev/null; for p in $(pgrep -f "[n]ative-

    It is the shell running the check, and **the pid changes every invocation** —
    that is the tell if this is ever seen again. `07` is correct today only
    because all three of its remote pgrep commands contain the bracketed form
    *and nothing else*. So adding an innocent-looking diagnostic beside one —
    `remote "grep ... /build/native-build-worker.sh"` — would silently make the
    ALREADY gate always-true and launch a second worker into a live tree. That is
    exactly the corruption the gate exists to prevent, reintroduced by a line
    that reads as harmless.

    Three checks in `07` depend on this, and two fail dangerously rather than
    noisily — which is why this is worth a numbered item:

    - the "already running" gate always took the ALREADY branch, so it skipped the
      upload **and** the launch and then sat in the follow loop polling a log that
      did not exist. The symptom was a build that appeared to be running forever
      while `/build` stayed empty and no scratch partition was ever created.
    - the immediate-exit check after launch would never fire, so a worker that died
      on line 1 would be reported as launched successfully.
    - the death check in the follow loop would never fire, so a failed build would
      be followed indefinitely instead of reported.

    The general rule this file keeps relearning: **before believing a check, prove
    it can express the question.** A gate that is always true is worse than a gate
    that is always false, because it reports success.

29. **The native build path had never actually been run, and its first two steps failed
    on assumptions that only held under overlayfs.** `07`/`08`/`native-build-worker.sh`
    were written and reviewed but never executed, so the first real run is also the
    first test. Both faults below come from the same root cause: the code was written
    when `/` was an overlayfs whose upper was a tmpfs, so every path on the box looked
    writable. Item 22 removed that, and item 24's read-only root is what these now hit.

    - **`MOUNTPOINT=/mnt/build` cannot be created.** The worker does `mkdir -p
      "$MOUNTPOINT"` before mounting the scratch partition, and `/mnt` is on the
      read-only NFS root:

          mkdir: cannot create directory '/mnt/build': Read-only file system

      Measured: `touch /mnt/.w` fails with `Read-only file system`, while
      `touch /build/.w` succeeds. `/build` is one of the tmpfs mounts the boot hook
      places, and `07` already asserts it is writable before launching anything. The
      scratch mountpoint is therefore `/build/scratch`, with the build tree on the SD
      partition mounted over it — only the mountpoint is in RAM, not the tree, so the
      64M tmpfs cap does not apply. **This is the general shape: a mountpoint the
      worker creates at runtime must sit under a path the hook already made writable.**
      The alternative — baking an empty `/mnt/build` into the image, as item 24 does
      for `/build` — cannot bootstrap itself, because producing that image natively is
      the very thing that needs the mountpoint. Prefer a path under `/build`.
      `scripts/08-publish-rootfs.sh` carries the same `TARGET` and must move with it.

    - **The format gate tested `blkid`'s exit status, which is 0 for an unformatted
      partition.** Measured on a freshly created `/dev/mmcblk1p2`:

          blkid /dev/mmcblk1p2                  -> no output, rc=0
          blkid -s TYPE -o value /dev/mmcblk1p2 -> empty,     rc=0

      so `! blkid "$PART" >/dev/null 2>&1` was false, `mkfs` was skipped, and the
      worker announced

          /dev/mmcblk1p2 already carries ; reusing

      — with an **empty** filesystem type in the message, which was the tell — leaving
      the subsequent `mount` to fail on a bad superblock. The question is "does this
      partition carry a filesystem", and an empty `-s TYPE -o value` answers it; the
      exit code does not. Same family as items 8, 26 and 28: **before believing a
      check, prove it can express the question.**

    Both were found by running the thing rather than reading it. Neither is visible in
    review, because both are correct-looking code that is wrong only against the
    filesystem layout the overlay removal introduced.

30. **Upstream dropped 32-bit ARM for the Jellyfin *server* at 10.10.7, and the repo
    still advertises armhf — so `apt-get install jellyfin` fails, and pinning only the
    metapackage silently installs a mismatched server/web pair.** This is the ceiling
    on this fleet's Jellyfin version, and it is a hardware fact, not a packaging one.

    Measured against `repo.jellyfin.org/debian/dists/bookworm` (Release dated
    2026-09-15), whose Architectures line still reads `amd64 armhf arm64`:

    | | armhf (CuBox) | arm64 |
    |---|---|---|
    | `jellyfin-server`, newest | **10.10.7+deb12** | 12.1+deb12 |
    | `jellyfin-web`, newest | 12.1+deb12 (`all`) | 12.1+deb12 |
    | `jellyfin-ffmpeg8`, newest | **none** | 8.1.2-5-bookworm |
    | `jellyfin-ffmpeg7`, newest | 7.1.1-2-bookworm | — |

    The metapackage's newest armhf-visible version is 12.1, and 12.1 depends on
    `jellyfin-ffmpeg8`, which has **no armhf build at all**. So the plain install
    this plan used to do fails outright — this is how the first successful native
    build died, at worker step 8, after debootstrap, provisioning and the netboot
    initramfs had all completed:

        The following packages have unmet dependencies:
         jellyfin : Depends: jellyfin-ffmpeg8 but it is not installable
        E: Unable to correct problems, you have held broken packages.

    **Why the failure looks like a dependency puzzle rather than "no such package
    version".** A Debian repo's `binary-armhf/Packages` index also carries the
    `Architecture: all` packages, and `jellyfin-web` is `all` — confirmed by apt
    reporting `jellyfin-web (12.1+deb12 ... [all])` from the armhf index. So the
    arch-independent half of Jellyfin keeps advancing on armhf while the arch-dependent
    half stopped, and apt's solver sees a perfectly ordinary unsatisfiable dependency.
    The repo's `Architectures:` line is therefore **not** evidence that the architecture
    is supported; only the per-package version tables are. Read those, not the Release
    file.

    **Pinning only the metapackage is the trap, and it is silent.** The metapackage's
    `Depends` on `jellyfin-web` carries **no version**, so

        apt-get install jellyfin=10.11.11+deb12
            -> jellyfin-server 10.10.7+deb12   (armhf ceiling)
            -> jellyfin-web    12.1+deb12      (floats to newest)
            -> jellyfin-ffmpeg7

    installs **cleanly** — `apt-get install -s` exits 0 — and ships a 12.1 web UI
    against a 10.10.7 server. That is a major-version mismatch that only shows up at
    runtime. All three packages must be pinned to the same version:

        apt-get install -y --no-install-recommends \
            "jellyfin=${JELLYFIN_VERSION}" \
            "jellyfin-server=${JELLYFIN_VERSION}" \
            "jellyfin-web=${JELLYFIN_VERSION}"

    with `JELLYFIN_VERSION=10.10.7+deb12` in `configs/rootfs/install-jellyfin.sh` —
    the one place both build paths share. The pin is **exact** on purpose: when
    Jellyfin eventually prunes 10.10.7 the build must fail at that line rather than
    resolve to whatever is newest and ship another broken mix.

    `jellyfin 10.10.7` depends on `jellyfin-ffmpeg7`, which *is* built for armhf, so
    the stock FFmpeg now arrives as a dependency instead of being installed
    separately — that block in `install-jellyfin.sh` asserts rather than attempts.

    **The consequence to carry forward: this fleet is frozen at Jellyfin 10.10.7.**
    The CuBox i4Pro is an i.MX6 Quad — Cortex-A9, 32-bit ARMv7, and it cannot execute
    arm64, so no package route leads past 10.10.7 and no amount of rebuilding changes
    that. Any future Jellyfin upgrade is a **hardware** question, not a build one.
    That is worth knowing before investing more in this fleet: the VPU work is still
    sound (the i.MX6 VPU does the H.264 transcoding regardless of Jellyfin's version),
    but the server will not track upstream.

    **Operator decision, 2026-09-23: building Jellyfin 12 for armhf from source is
    dropped, and Jellyfin on the CuBoxes is closed to further investigation.** It was
    the last route past 10.10.7, and it is not worth taking because it buys no
    live-transcoding improvement — the transcode ceiling is the hardware (one VPU
    session, 0.35x realtime, item 41), not the server version. Do not reopen it.
    The fleet's forward role is offline/batch FFmpeg transcoding, which does not go
    through Jellyfin at all.

    *(The installer this item was written against, `configs/rootfs/install-jellyfin.sh`,
    was deleted 2026-10-09 with the rest of the retired server's machinery. The finding
    stands on its own: upstream dropped 32-bit ARM for the Jellyfin server at 10.10.7
    while the repo still advertised armhf, so the install failed and pinning only the
    version could not fix it. The fleet no longer installs from that repo at all — and
    note that the *FFmpeg* fork's armhf abandonment is a different fact about a
    different project, which does not apply to mainline FFmpeg.)*

31. **The native build path's first *re-run* exposed a family of idempotency bugs that a
    single run cannot reveal — and each one's error message named the wrong culprit.**
    `07`/`08`/the worker had only ever been executed once (item 29), so nothing had
    exercised the second pass against a tree the first pass had already touched. Two
    separate failures came out of that, and both would have been fixed by a single
    question: *what does this line do when it has already run?*

    - **The worker refused to run again, blaming a "live disk".** Its in-use guard saw
      the scratch partition still mounted from the previous run and bailed:

          !!! partitions of /dev/mmcblk1 are mounted:
                mmcblk1p2 -> /build/scratch
              unmount them first; refusing to repartition a live disk

      Every word of that is true and the conclusion is wrong: the mount was made *by
      this script*, because `cleanup_mounts()` on the failure path unmounts the binds
      inside the TARGET tree but not `MOUNTPOINT` itself. The guard's purpose is to
      protect a disk something else is using, and it had no way to tell its own mount
      from a foreign one. `PART` is now resolved *before* the guard so it can exclude
      exactly `$PART` at `$MOUNTPOINT`, and anything else on the disk is still fatal.
      Reusing the mount is also what makes a retry cheap — step 4 skips debootstrap
      when `/etc/debian_version` is already there.

    - **`gpg --dearmor` to an existing file died on `/dev/tty`, and the error blamed
      curl.** Adding the Jellyfin repo is

          curl -fsSL <key> | gpg --dearmor -o /etc/apt/keyrings/jellyfin.gpg

      which works perfectly the first time and fails on every subsequent run:

          gpg: cannot open '/dev/tty': No such device or address
          curl: (23) Failed writing body

      `gpg -o` to a path that already exists asks "Overwrite? (y/N)" before writing,
      and to ask it opens `/dev/tty`. The worker is launched under `setsid`, so it has
      no controlling terminal, the open fails with ENXIO, gpg exits 2, the pipe closes,
      and curl reports the broken pipe **as its own failure**. Measured in the chroot on
      cubox-1 with the keyring already present:

          gpg --dearmor -o <existing>                  rc=2, cannot open /dev/tty
          gpg --batch --yes --no-tty --dearmor -o ...  gets past it

      Fixed with `--batch --yes --no-tty` plus an explicit `rm -f` first. The `rm` is not
      redundant with `--yes`: a truncating keyring is worse than a missing one, because
      apt would trust the file and every signature check against it would fail.

    **The general lesson: a build path that has only ever been run once has not been
    tested.** Both bugs are correct-looking code — the guard is good practice, the gpg
    line is the canonical spelling — and both are wrong only on the second pass. When a
    long build fails, the cheapest question is not "what is broken" but "has this line
    run before on this tree?" The two errors above also show the house pattern again:
    the message named the device, and the message named curl, and neither named the
    cause. Before believing an error, ask what it is actually describing.

32. **`07` reported a healthy FFmpeg build as dead, because `! remote CMD` collapses "the
    answer is no" with "I could not ask".** This is item 28's family — a check that cannot
    express the question — but it fails in the *opposite* direction and is worth separating
    from it, because item 28's fix (the pgrep bracket) was already in place and correctly
    working when this happened.

    `ssh` exits **255** for its own failures (unreachable, refused, auth) and passes the
    remote command's status through otherwise. So `pgrep` not finding a process gives 1 and
    a dead network gives 255, and `if ! remote "$WORKER_PGREP"` merges them. Measured
    2026-09-18, mid-FFmpeg-compile:

        ERROR: the worker is gone and the log has no success line.
        ssh: connect to host 192.0.2.66 port 22: Network is unreachable

    The worker was alive the whole time — pid 17066, load 2.55, log actively growing
    through `CC libavformat/*.o`, uptime unbroken at 3h08m — and the box answered ping
    with 0% loss moments later. `07` exited 1 against a build that was minutes from
    finishing, and the only reason it was not killed is that nothing acts on that exit
    code automatically.

    **The asymmetry is what makes this worth a numbered item: the two callers fail in
    opposite directions.** In the follow loop, collapsing the two gives a *false failure*,
    which wastes a build. In the "already running" gate at the top of the same script, the
    same collapse gives ALREADY=0 on a blip — and then launches a **second worker into the
    same tree**, which is precisely the corruption that gate exists to prevent. A gate that
    reports success when it cannot see is worse than one that reports failure.

    Fixed with a three-valued `worker_state()` (0 running / 1 not running / 2 unknown),
    retrying on 255 before believing the worse answer, and three call sites that each treat
    `2` differently:

    - the gate **refuses to proceed** rather than launching a duplicate
    - the post-launch check only fails on a positive `1`
    - the follow loop exits **2** and says so in words — "Exit 2 is 'unknown', not
      'failed'. The build very likely continues." — so a caller cannot mistake it for a
      dead build

    Verified against a mock covering all three answers plus a 255-then-1 flake: `ok → 0`,
    `gone → 1`, `unreach → 2`, `flaky → 1`. Testing it against a mock rather than against
    the live box is deliberate — the live box was mid-build, and the branch most worth
    proving was the one that must *not* fire.

    **The transferable rule: an exit code that means "no" and an exit code that means "I
    could not find out" must not share a branch.** Anywhere this repo tests a remote
    condition through `ssh`, ask which of the two it is. `ssh`'s 255 is the tell.

33. **The VPU FFmpeg build was correct and unreachable: nothing put `$FFMPEG_PREFIX/lib`
    on the loader path, and the verification that should have said so blamed the encoder
    instead.** Two faults in one step, and the second is why the first took a session to
    find.

    `build-ffmpeg.sh` builds with `--enable-shared --disable-static` and installs to
    `/usr/lib/jellyfin-ffmpeg-v4l2`. Nothing adds that directory to the loader search
    path, so the binary does not execute at all:

        /usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg: error while loading shared libraries:
        libavdevice.so.61: cannot open shared object file: No such file or directory
        rc=127

    The libraries are installed correctly, right beside it, in
    `$FFMPEG_PREFIX/lib`. It is purely the search path.

    **What made this look like a broken encoder build.** The step ended with

        if "$FFMPEG_PREFIX/bin/ffmpeg" -encoders 2>/dev/null | grep -q h264_v4l2m2m

    so stderr — the one channel carrying the explanation — was discarded, stdout was
    empty, `grep` failed, and the script announced

        ERROR: h264_v4l2m2m encoder is MISSING from the build

    against a build whose own artifacts said otherwise:

        ffbuild/config.mak:  CONFIG_V4L2_M2M=yes
        config.h:            CONFIG_H264_V4L2M2M_ENCODER=yes
                             CONFIG_H264_V4L2M2M_DECODER=yes

    and whose configure output lists `h264_v4l2m2m` among the enabled encoders. Measured
    on cubox-1 (2026-09-18) with the libdir supplied by hand, which is the test that
    settles it in one command:

        chroot $T env LD_LIBRARY_PATH=/usr/lib/jellyfin-ffmpeg-v4l2/lib \
            /usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg -encoders | grep v4l2m2m
        ->  V..... h264_v4l2m2m   V4L2 mem2mem H.264 encoder wrapper (codec h264)
            (and h263/hevc/mpeg4/vp8 v4l2m2m beside it)

    and `ffmpeg -version` reports `7.1.4` with no other unresolved dependency. The build
    was never broken. **This is item 26's family — the artifact was right and the gate was
    lying — and it is worth noting that the gate was written by this project, twice now.**

    **Fixed with RPATH, deliberately, and the alternative is the trap.**
    `--extra-ldflags="-Wl,-rpath,$FFMPEG_PREFIX/lib"` puts the path in the ELF headers of
    the artifacts themselves. The obvious alternative — an `/etc/ld.so.conf.d/` entry plus
    `ldconfig` — **cannot work on this fleet**: `/etc` is a tmpfs seeded from a cpio
    archive (item 24), and that archive is generated at worker step 7, two steps *before*
    FFmpeg installs at step 9. A file written to `/etc` down there would not be in the
    archive, so it would be present in the chroot and gone at the next boot: the build
    would pass and the running box would fail, which is the worst shape available. RPATH
    depends on nothing at boot.

    **The verification now asks two questions separately**, because they have different
    answers and different fixes:

        ENCODERS="$(ffmpeg -encoders 2>&1)" && FFMPEG_RC=0 || FFMPEG_RC=$?
        rc != 0   -> "does not run; this is a load-path or link failure, NOT a missing
                      encoder" + a readelf hint, exit 1
        rc == 0 and no h264_v4l2m2m
                  -> "ffmpeg ran fine but has no h264_v4l2m2m encoder", exit 1

    **Before re-running a build that a gate says failed, read the gate.** The cheap
    discriminator here was `grep CONFIG_H264_V4L2M2M config.h` in the surviving source
    tree — the script exits before its `rm -rf "$SRC_DIR"`, so a failed step 9 leaves the
    source and the configure results in place to be interrogated. One command turned a
    "rebuild FFmpeg from scratch" into a one-flag fix.

34. **Jellyfin crash-looped every boot for two unrelated reasons, and both are
    consequences of the data directory being tmpfs. Neither is visible until the service
    is allowed to run as `jellyfin`.**

    The fleet ran `User=root` for a while, as a workaround for item 22's `EOPNOTSUPP`.
    Root masks both faults below, so both were discovered only on the first boot after
    the overlay removal let `User=jellyfin` be restored. They present identically —
    `activating`, `NRestarts` climbing — and they have nothing to do with each other.

    **Fault 1: `IsStartupWizardCompleted` is an assertion, not a preference.**
    `/var/lib/jellyfin` is tmpfs and is populated at boot by the state restore, while
    `/etc/jellyfin/system.xml` is a separate file that the state export also carries.
    Those two are one artifact split across two restore paths, and they must ship
    together or not at all: `true` with an empty data directory is as broken as `false`
    with a populated one. Jellyfin's first-start path runs

        MigrateActivityLogDb / MigrateUserDatabase
        -> SQLite Error 1: 'no such table: ActivityLog'

    on an empty database, and `Restart=always` turns that into a crash loop. Upstream
    jellyfin/jellyfin#15027 is the same signature. The fix is that
    `scripts/03-build-state.sh` **preserves the box's own `system.xml`** rather than
    regenerating it — the running server owns that flag, and the build script must not
    have an opinion about it.

    The fix shipped with a bug that is worth recording because it is the third instance
    in one script of the same shape: the restore was written to read
    `"$PRESERVE/jellyfin-conf/system.xml"`, but `rm -rf "$PRESERVE"` runs ~250 lines
    earlier, so the test was **always false** and every re-run would have written
    `IsStartupWizardCompleted=false` — reproducing exactly the bug it was written to fix.
    It read as working code because a branch that can never be taken looks precisely like
    a branch that always works. (The other two in that file: an SSH-host-key test that ran
    after the `rm -rf`, and a BusyBox `grep -o` — item 8.)

    **Fault 2: the state restore writes `/etc/jellyfin` as root, and Jellyfin's
    pre-startup migration runner cannot overwrite it.** `configs/state/cubox-state`'s
    `restore_etc()` rsyncs with `--no-owner --no-group`, so every file lands `root:root`
    644 even though the directory itself belongs to `jellyfin`. The PRE-startup migration
    runner — which runs before the server does anything else — rewrites
    `migrations.xml`, and dies:

        [FTL] Unhandled Exception
        System.UnauthorizedAccessException: Access to the path
            '/etc/jellyfin/migrations.xml' is denied.
           at Jellyfin.Server.Migrations.MigrationRunner.RunPreStartup

    **The check that hid this is the interesting part.** `runuser -u jellyfin -- touch
    /etc/jellyfin/.wtest` reports success, because creating a file in a directory and
    overwriting a file that someone else owns are different questions — and only the
    second is the one Jellyfin asks. Directory write permission is not file overwrite
    permission, and testing the first while believing you tested the second is item 26's
    rule again with a new costume. The fix is a `-R` chown:

        ExecStartPre=+/bin/chown -R jellyfin:jellyfin /etc/jellyfin /var/lib/jellyfin \
                                            /var/cache/jellyfin /var/log/jellyfin

    The `+` prefix is load-bearing: it runs with full privileges regardless of the unit's
    `User=`, which is the only way a `jellyfin`-owned process can chown root-owned files.

    **Verified after a real reboot, on the export-delivered path rather than by staging
    files by hand** (the distinction item 27 says is the difference between a test and a
    false pass): HTTP 200, `ServerName: cubox-1`, 10.10.7, `Core startup complete`,
    `FFmpeg: /usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg`, FTL count 0, `NRestarts` 0,
    MainPID uid 104.

    Two notes for whoever picks this up next. `StartupWizardCompleted:false` on the API is
    correct and intended — the server is up and the web wizard is the operator's manual
    step; the invariant above is about the *data directory* being consistent with the
    flag, not about the flag being true. And the state restore runs long after
    `jellyfin.service` has been read by systemd, so anything it delivers that systemd
    itself consumes needs a reload — see item 27's `daemon-reload` note, which applies to
    every unit the export ships, this override included.

35. **The VPU does not work, and every surface check on the fleet says it does. This is
    the fleet's entire purpose, so it is worth being blunt about the evidence.**

    Measured on cubox-1 (2026-09-19):

        dmesg | grep -i coda
            coda 2040000.vpu: firmware: failed to load vpu_fw_imx6q.bin (-2)
            coda 2040000.vpu: firmware: failed to load vpu/vpu_fw_imx6q.bin (-2)
            coda 2040000.vpu: firmware: failed to load v4l-coda960-imx6q.bin (-2)
            coda 2040000.vpu: firmware request failed
        ls /lib/firmware/                -> No such file or directory
        ls /sys/devices/platform/capture-subsystem/...  (all 9 video nodes)
            video0..video8 -> ipu1_csi0 / ipu1_ic_prpenc / ... / ipu_ic_pp
        grep -l coda /sys/class/video4linux/*/name   -> NONE
        lsmod | grep coda_vpu            -> loaded
        ffmpeg -encoders | grep v4l2m2m  -> h264_v4l2m2m present

    **Every one of those is a false green light, and the `/dev/video*` one is worse than
    false — it is misattributed.** All nine video nodes belong to the i.MX6 **IPU
    capture** subsystem (camera input and a colour-space scaler), which is a completely
    different piece of silicon from the VPU. `grep -l coda /sys/class/video4linux/*/name`
    matches nothing: **coda registered no video node at all**, because its probe aborted
    at the firmware request. So "the VPU surfaces as `/dev/video*`" (item 5) is true only
    once the firmware loads; until then those nodes are evidence of a camera pipeline, and
    citing them as VPU evidence is exactly backwards.

    `ffmpeg -encoders` reads a **compile-time table** — it reports what the binary was
    built with, not what the hardware can do, so it passes identically on a CuBox whose
    CODA960 has no firmware. `lsmod` says the module loaded, which it did; loading is not
    probing. **`dmesg` is the authority**, and the lines that mean success are
    `Initialized CODA960` and `Firmware version: 3.1.1`.

    The firmware is requested under **three** names, in this order, so any one of them
    will do: `vpu_fw_imx6q.bin`, `vpu/vpu_fw_imx6q.bin`, `v4l-coda960-imx6q.bin`
    (all at `-2`, ENOENT). It is an **NXP-EULA blob**: not in mainline linux-firmware, and
    **not in Debian bookworm at all** — `firmware-imx` does not exist as a bookworm
    package, and `scripts/01-build-rootfs.sh:461` debootstraps from
    `http://deb.debian.org/debian` with **main only**, so `non-free-firmware` is not even
    enabled. Nothing in `provision-rootfs.sh` or the `01` heredoc references firmware in
    any form, and `/lib/firmware/` does not exist in the built image — the directory
    itself must be created. Adding the component to the mirror line is necessary but not
    sufficient; the blob has to be vendored deliberately.

    **CMA is already handled and must not be "fixed".** The cmdline carries `cma=256M`
    and `dmesg` confirms `cma: Reserved 256 MiB at 0x80000000`, with 262144K counted as
    cma-reserved in the memory map. CODA on i.MX6 does need CMA, and it has it; the
    64M figure that circulates in older documentation is a floor, not the setting here.
    Do not add a second `cma=` parameter — the kernel takes the last one and a duplicate
    is a silent way to shrink it.

    **This is item 33's lesson one layer down, and the project has now written the
    same false-passing gate three times** — a check that reads a static artifact and
    reports on a dynamic condition. Before trusting any VPU check, ask what it would
    print on a box with no firmware. If the answer is "the same thing", it is not a check.

    **`05-verify-boot.sh`'s verdict is now three-valued, and the third value is the
    point.** It read `dmesg 2>/dev/null | grep -i coda` and treated an empty result as
    "no coda lines", which merges *dmesg is unreadable* with *dmesg holds nothing* —
    item 32's collapse, in the one check the whole project is judged on. `ssh` exits 255
    for its own failures and passes the remote status through, so the fix captures the
    status separately: rc≠0 reports `VPU state is UNKNOWN` and explicitly says it is
    **not** a firmware verdict, rather than adding a fifth false negative to a check
    family that already has four. All five branches were exercised against mocks
    (`255`, `1`, firmware-failed, initialized, no-coda-lines) rather than against the
    live box, which cannot currently produce the success case.

    The lesson generalises past the VPU: **before believing a check, prove it can
    express the question** (items 8, 26, 28, 29). Here the artifact and the question
    were both fine and only the *transport* could lie — which is the fourth distinct
    way this project has found for a check to be wrong while looking right.

    **There is a second, independent firmware failure on the same board**, and it hid
    behind the first because only one driver's dmesg lines were being read:

        imx-sdma 20ec000.dma-controller: firmware: failed to load imx/sdma/sdma-imx6q.bin (-2)

    The same NXP package carries that blob, but **not at the path this kernel asks for**.
    NXP ships it as `firmware/sdma/sdma-imx6q.bin`; the kernel requests
    `imx/sdma/sdma-imx6q.bin`. Both paths under `configs/firmware/` were taken from the
    driver error lines above, not guessed, and that is the rule for anything added there.

    The consequence for the plan, updated: the hardware acceleration this fleet exists
    for had never worked, and the VPU FFmpeg build (item 33), while correct, was
    transcoding on the CPU. The blobs are **now vendored** at `configs/firmware/` and
    wired through all four build surfaces — provisioning (item 7; two copies then, one now), `01`'s
    staging, the worker's verify step, and `07`'s upload — with size guards at three
    points, so a missing or zero-length blob fails the build rather than shipping a
    VPU-less rootfs. Provenance, licence and checksums are in
    `configs/firmware/README.md`.

    They came from NXP's own open path,
    `https://www.nxp.com/lgfiles/NMG/MAD/YOCTO/firmware-imx-<ver>.bin`, which needs **no
    login and no EULA click-through**; `sh firmware-imx-8.23.bin --auto-accept` is NXP's
    own unattended-extraction flag. 8.23 is the newest version that resolves — 8.24 and
    later return 404. Redistributing the blob from a third-party repo was considered and
    rejected: it would have left the provenance unverifiable.

    **What the driver can actually do is readable out of the module, and it is more than
    the symbol names suggest. Ask the table, not the symbol list.** Dumping the `*_ops`
    strings first gives a false answer: the coda9-specific entries are all JPEG
    (`coda9_jpeg_encode_ops`, `coda9_jpeg_prepare_encode`, ...), which reads as "the VPU
    only JPEG-encodes". It does not — the H.264 encode path is in the *shared*
    `coda_bit_encode_ops` (coda-bit.c), and `coda9_jpeg_*` is merely the JPEG backend. The
    authority is the per-variant codec table, and it is directly readable because kernel
    modules ship unstripped:

        scp root@192.0.2.66:/tmp/coda.ko .        # ELF 32-bit LSB, ARM, not stripped
        # find coda9_codecs in .symtab, then read .rodata at that value

    Measured on cubox-1 (2026-09-19), `coda9_codecs` = 140 bytes = **7 entries of 20**
    (`mode, src_fmt, dst_fmt, max_w, max_h`):

        YU12 -> H264   max 1920x1088     ENCODE
        YU12 -> MPG4   max 1920x1088     ENCODE
        YU12 -> JPEG   max 8192x8192     ENCODE
        H264 -> YU12   max 1920x1088     DECODE
        MPG2 -> YU12   max 1920x1088     DECODE
        MPG4 -> YU12   max 1920x1088     DECODE
        JPEG -> YU12   max 8192x8192     DECODE

    **So H.264 encode at 1080p IS supported on this board**, which is the whole reason the
    fleet exists. Note the two independent checks that make this robust: the table carries
    both directions of H.264 as *distinct* entries with different `mode` values (0 vs 8),
    so the conclusion does not depend on guessing the struct's field order; and the
    runtime-built format-pair strings `H264YU12` and `YU12H264` in `.rodata` corroborate
    it, the second of which can only describe an encode pair. `CODA960` is a variant string
    in the module, matching the DTB's `cnm,coda960`, so the i.MX6Q binds this table.
    The neighbouring tables must not be confused with it: `coda7_codecs` is CODA7541,
    `codahx4_codecs` and `codadx6_codecs` are other parts — `codadx6` is the one that
    encodes *only* MPEG4, and it is not this board.

    The ceiling this leaves is the firmware, not the codec support: with `dmesg` showing
    `firmware request failed`, coda registers no video node and this table is unreachable
    however capable it is.

    **One verification rule survives all of the above and is the thing to carry forward:
    `dmesg` is the only authority.** After the rebuild the boot is proven by
    `Initialized CODA960` and `Firmware version: 3.1.1`, not by any of the artefacts that
    read green on a box with no firmware at all.

    **It works as of 2026-09-19.** Measured on cubox-1 after the first boot carrying the
    vendored blobs:

        coda 2040000.vpu: firmware: failed to load vpu_fw_imx6q.bin (-2)      <-- benign
        coda 2040000.vpu: firmware: failed to load vpu_fw_imx6q.bin (-2)      <-- benign
        coda 2040000.vpu: Direct firmware load for vpu_fw_imx6q.bin failed with error -2
        coda 2040000.vpu: firmware: direct-loading firmware vpu/vpu_fw_imx6q.bin
        coda 2040000.vpu: Using fallback firmware vpu/vpu_fw_imx6q.bin
        coda 2040000.vpu: Firmware code revision: 46076
        coda 2040000.vpu: Initialized CODA960.
        coda 2040000.vpu: Firmware version: 3.1.1
        coda 2040000.vpu: coda-jpeg-encoder  registered as video0
        coda 2040000.vpu: coda-jpeg-decoder  registered as video1
        coda 2040000.vpu: coda-video-encoder registered as video2
        coda 2040000.vpu: coda-video-decoder registered as video3
        imx-sdma 20ec000.dma-controller: direct-loading firmware imx/sdma/sdma-imx6q.bin
        imx-sdma 20ec000.dma-controller: loaded firmware 3.6

    **The `failed to load` and `Using fallback firmware` lines are the SUCCESS path, not a
    fault — and they are the newest way this item can be misread.** The driver requests
    three names in order (above): it tries the bare `vpu_fw_imx6q.bin` first, which is
    *expected* to miss, then the `vpu/`-prefixed name, which succeeds. So a reader who
    greps `dmesg` for `failed` finds three hits on a perfectly healthy box, and the words
    "Using fallback firmware" read like a degraded mode when they mean "loaded from the
    second of the three candidate paths". The authoritative pair is `Initialized CODA960.`
    and `Firmware version: 3.1.1`, and the corroborating evidence is the four
    `registered as videoN` lines — **`coda` owning V4L2 nodes is the thing that was
    entirely absent before**, so `grep -l coda /sys/class/video4linux/*/name` returning
    `video0..video3` is a real check where the old one returning nothing was the fault.

    `05-verify-boot.sh`'s VPU block reports all four of those green, and the whole fleet's
    gating checkpoint now passes. (The block was later hardened — it now unions `dmesg` with
    `journalctl -b -k` and adds a log-independent firmware-blob test, because `dmesg -c` in a
    diagnostic silently deleted the lines it grades on. See item 40.) The two measurements that came with it, recorded because
    they bound what the hardware is good for: a 10 s 1080p30 `h264_v4l2m2m` encode completes
    successfully, and against `libx264 -preset ultrafast` on the same synthetic source it is
    only marginally faster (39 s vs 50 s wall, of which ~11 s is `testsrc` generation on the
    CPU, paid by both). **`ultrafast` is the CPU's best case, not Jellyfin's** — a realistic
    preset widens that gap substantially, and the synthetic source is not representative
    video. Do not quote a speedup figure from this test; it bounds the *low* end.

36. **Six units fail on every boot, and all six are one fault: a path that needs to be
    writable is on the read-only NFS root. Nothing reports it, because a `failed` unit is
    not a boot failure — the box comes up and serves Jellyfin normally.**

    Found on cubox-1 (2026-09-19) by reading `systemctl --failed`, which nobody had done.
    This is item 24's family — "every tmpfs mountpoint must exist in the image" — one layer
    up: *every unit that wants a writable directory needs one too*, and the failure mode is
    a unit that quietly never works rather than a boot that breaks.

    Measured, with the exact path each one wanted:

    | Unit | Wants to write | Result |
    |---|---|---|
    | `systemd-logind.service` | `/var/lib/systemd/linger` (`StateDirectory=systemd/linger`) | `status=238/STATE_DIRECTORY` |
    | `systemd-rfkill.service` + `.socket` | `/var/lib/systemd/rfkill` | 238, then `service-start-limit-hit` |
    | `logrotate.service` | `/var/lib/logrotate/status` | `status=3`, `Read-only file system` |
    | `dpkg-db-backup.service` | `/var/backups` (`savelog: could not touch alternatives.tar`) | `status=4/NOPERMISSION` |
    | `apt-daily-upgrade.service` | `/var/lib/apt//daily_lock` | `status=2` |

    **`238` is `EXIT_STATE_DIRECTORY`**, systemd's "I could not set up this unit's state
    directory" — it is not a permission or exec error, and the number is the whole diagnosis.
    `RuntimeDirectory=` is fine on this box: `/run/systemd` **is** writable, which is why
    logind gets 238 and not 240 (`EXIT_RUNTIME_DIRECTORY`). Check that split before
    theorising — it costs one `touch`.

    **`systemd-logind` being dead is very likely the other half of item 48** — `systemctl
    reboot` talking to a non-existent `org.freedesktop.login1` and reporting failure while
    the reboot proceeds by fallback. It is worth fixing rather than masking.

    Enumerating the whole family rather than the five that happened to fire is what makes the
    fix small — and the enumeration is cheap, one command per unit file:

        for f in /lib/systemd/system/*.service; do
            grep -qE "^(State|Cache|Logs|Configuration)Directory=" "$f" &&
                grep -hoE "^(State|Cache|Logs|Configuration)Directory=[^ ]*" "$f"
        done

    It shows that **every** `StateDirectory=` on this fleet resolves under `/var/lib/systemd/`
    — `linger`, `rfkill`, `backlight`, `pstore`, **`timesync`** — so **one tmpfs over
    `/var/lib/systemd` fixes all of them at once**, including the two that are merely
    inactive today because this board has no backlight and no pstore.

    **`timesync` is the one that list missed, and it carries the largest
    consequence.** `systemd-timesyncd.service` declares
    `StateDirectory=systemd/timesync`, so it fails on the read-only root with the
    same 238 and the clock is never synced. That makes the permanently-wrong
    clock — item 23, which was chased as "no NTP client is installed" and closed
    by installing and enabling the package — **this item instead**. Re-running the
    enumeration above on cubox-1 (2026-09-19) returns **seven** units, not the
    four named here; `systemd-timesyncd` and `systemd-journald@` (a
    `LogsDirectory=`) are the ones the original pass did not list.

    Note the diagnostic lesson, because it is the same shape as the rest of this
    file: `is-enabled` reports `enabled` for timesyncd on every boot while
    `is-active` reports `failed`. A check of the wrong one of those two reads as a
    solved problem, and this item's own enumeration — which asked only about unit
    *files* — could not have caught it either. The other three are Debian housekeeping that
    cannot work on a read-only root and should be **masked**, not given storage: there is
    nothing to rotate in a tmpfs `/var/log` that is discarded at reboot, nothing to back up
    in a dpkg database that can never change, and nothing to upgrade in a rootfs that is
    updated by rebuilding it.

    So the fix has two halves, and they belong in different places for the usual reasons:

    - `/var/lib/systemd` as a **tmpfs in the boot hook** (`configs/initramfs/scripts/
      nfs-bottom/cubox-overlay`, alongside `/tmp` / `/var/tmp` / `/var/log` / `/build`), plus
      `mkdir -p /var/lib/systemd` in `provision-rootfs.sh`. Both halves are needed and for
      different reasons: the mountpoint must exist in the image because the root is
      read-only at boot (item 24), and the mount itself only the hook can make.
    - the masks as **symlinks to `/dev/null` in `/etc/systemd/system/`**, created by
      `provision-rootfs.sh` — which puts them in the `/etc` seed archive automatically, since
      that archive is generated from the built `/etc`. A mask is a symlink, so this needs no
      `systemctl` and no dbus, and it survives the seed the same way every other `/etc` file
      does.

    **Applied and landed.** It was found while a native build was already running, and the
    sources for that build were staged on the box before the finding existed -- so it could
    not ride that artifact without making it ambiguous which revision produced it. The three
    edits are in the tree: the tmpfs in the boot hook, and `mkdir -p /var/lib/systemd` plus
    the mask loop in `provision-rootfs.sh`. Because item 7 means provisioning exists twice,
    the heredoc copy inside `01-build-rootfs.sh` was **spliced from the canonical file**
    rather than retyped -- the byte-identity `cmp` in `01` would otherwise fail the next `01`
    run, and hand-copying 367 lines is exactly how that drift starts.

    It has since been carried through a full native rebuild, publish (08's atomic swap),
    reboot and `05-verify-boot.sh`, so this is no longer a plan. The measurement that
    matters is that the mount comes from the **boot hook**, not from the hand-mount the
    paragraph below uses to prove the mechanism -- the box rebooted, so the tmpfs was
    recreated from scratch by `cubox-overlay`:

        tmpfs /var/lib/systemd tmpfs rw,relatime,size=16384k,mode=755 0 0

    and on that same boot:

        Sep 20 09:32:22 cubox-1 systemd-timesyncd[316]: Contacted time server 144.31.82.33:123 (0.debian.pool.ntp.org).
        Sep 20 09:32:23 cubox-1 systemd-timesyncd[316]: Initial clock synchronization to Sun 2026-09-20 09:32:22.988452 UTC.
        System clock synchronized: yes / NTP service: active
        systemd-logind is active; systemctl --failed -> clean (was six units, one of them timesyncd)

    which also disposes of the "install an NTP client" reading of item 23: the client syncs
    about **four seconds** after the unit starts, unprompted, on a stock config. Note that
    `is-enabled` would have called this solved all along while `is-active` said `failed` --
    `05-verify-boot.sh` asserts the second, and pairs it with a clock-vs-Mac skew check,
    because an *active* unit proves only that it started and with no RTC every boot restarts
    from the clock-epoch floor until it syncs.

    Two things the first analysis did not have, both measured afterwards, and both of which
    changed the shape of the fix:

    - **`apt-daily.service` had not failed yet, and that is the more interesting case.** It
      is `Result=success` and inactive because its timer is active but has **never fired**
      (`LastTriggerUSec` is empty) -- while `/var/lib/apt` is measurably read-only
      (`touch` gives `Read-only file system`). It is a failure waiting for its first
      scheduled run, not a healthy unit. **So `systemctl --failed` under-reports this
      family and cannot be the check**; the enumeration has to be the unit files. It is
      masked along with the other two.
    - **A tmpfs over a populated directory is a deletion as much as a mount, so what it
      hides had to be checked.** `/var/lib/systemd` holds four things: `catalog/database`
      (214 KB), `coredump/` (empty -- journald is `Storage=volatile`),
      `deb-systemd-helper-enabled/` (unused; nothing installs packages here) and `pstore/`
      (empty). Only the catalog needed justifying, and it is a **cache, not the source**:
      the real catalogs are 17 files under `/usr/lib/systemd/catalog/` on the read-only
      root, which this mount does not touch, and `journalctl` rebuilds the database from
      those -- into the tmpfs, which is now writable. Do not "preserve" the catalog by
      seeding it; there is nothing in it that is not regenerable.

    Deliberately **not** masked: `e2scrub_all` and `fstrim`. Both measure `Result=success`
    on this fleet (e2scrub skips mounted filesystems, fstrim skips NFS), so there is no
    fault to fix -- and masking units that have no fault is how a mask list stops meaning
    anything. This project has already written three gates that passed for the wrong reason.

    Note what the check would have to be to catch this class in `05-verify-boot.sh`, because
    "are any units failed" is not it — that is true on a healthy fleet too, until this is
    fixed. The assertion worth writing is narrower and states the intent: `systemd-logind`
    is **active**, and the masked units are **masked**.

    **NTP is entirely viable here, and the proof is worth keeping because the question
    recurs.** Measured on cubox-1 (2026-09-20) on the *running* box, by mounting the missing
    tmpfs live -- 16M over `/var/lib/systemd` -- and then `systemctl reset-failed` + `start`
    on `systemd-logind`, `systemd-rfkill.service`, `systemd-rfkill.socket` and
    `systemd-timesyncd`:

        Contacted time server 95.216.154.135:123 (0.debian.pool.ntp.org)
        clock: Tue Apr 28 11:47:34 UTC 2026  ->  Sun Sep 20 06:57:42 UTC 2026

    synced in about five seconds. Nothing about the protocol, the daemon, DNS or the network
    was ever wrong: `pool.ntp.org` resolved (`185.251.115.30`, `65.109.54.59`), the config
    was stock, and the unit came up the instant its `StateDirectory` existed. The clock being
    months out at every boot was *entirely* this item — so "a CuBox cannot keep time", which
    is the natural reading of item 23's headline, is false. The fix is the mount, not an NTP
    client, and the client has been installed and enabled all along.

    That rehearsal is also the cheap way to prove this item **before** spending a build on
    it: the tmpfs is RAM, so it commits nothing, needs no reboot, and the box keeps serving
    Jellyfin throughout. It does not survive a reboot -- which is precisely why the durable
    version has to be the boot hook rather than anything run by hand.

37. **Jellyfin takes ~110 seconds from unit start to bind :8096, so any check that runs
    straight after a reboot reports a healthy box as broken.** This is the fifth
    false-negative in the family of items 8, 26, 28, 29, 32 and 35, and the first found in
    the Jellyfin block rather than in a build gate.

    Measured on cubox-1 (2026-09-20), the first boot of the rebuild that landed item 36:

        jellyfin.service started          09:32:26
        first probe                       503
        first 200 on :8096                ~09:34:18     -> 112 s

    The verify run that caught this had begun while the box's uptime was **under a minute**,
    so it was asking a question the box could not yet answer -- and it reported
    `[FAIL] Jellyfin HTTP returned 000000 on port 8096` against a box that came up healthy,
    served HTTP 200, ran as `User=jellyfin` with `NRestarts=0`, and had `h264_v4l2m2m` in
    its available encoders. The re-run after the fix gave **38/38**.

    **The six-zero string was two answers concatenated, and that is its own trap.** curl
    prints `000` to stdout for its own connection failure and exits non-zero; the old code
    was `code="$(curl ... || echo 000)"`, so the fallback appended a second `000` with no
    separator. `000000` is not a status any server can return -- it is "curl could not
    connect" written twice. Read the *exit status* separately from the status string, which
    is item 32's rule one layer down: the code that produced this had already collapsed
    "the server said no" with "I could not reach the server".

    **`05-verify-boot.sh` now retries, and the retry is bounded by the unit's state as well
    as by a count** -- twelve attempts at 15 s, broken early if `systemctl is-active jellyfin`
    is not `active`, because if the unit is not running then waiting cannot help and the
    answer should come in seconds rather than minutes. Only `200` passes; `503` is retried
    rather than reported, since it means the listener is bound but the server has not
    finished initialising. Do not "fix" a slow first boot by lengthening the sleep alone --
    bound it on the unit, or a genuinely dead Jellyfin costs the full three minutes on every
    single verify run.

    The general rule, which is the one this file keeps relearning: **before believing a
    check, prove it can express the question** -- and for a service, that includes asking
    whether it was *allowed the time to answer*.

38. **The native worker's bind unmount is guarded with `|| true`, so a silent failure there
    ships a rootfs containing the build host's `/proc` and `/sys`.** The worker tears down
    its chroot binds at step 10 with

        mountpoint -q "$TARGET/$mp" && umount "$TARGET/$mp" || true

    and that `|| true` is correct in isolation -- a bind that was never established should
    not fail the build. The problem is that it makes "the unmount failed" indistinguishable
    from "there was nothing to unmount", which is item 32's collapse again, in a place where
    the consequence lands on a *different* machine than the one that reported success.

    What it would have shipped: `08-publish-rootfs.sh` tars `$TARGET` and deploys the result
    as the fleet's shared rootfs. With `/proc` and `/sys` still bind-mounted inside it, that
    archive carries `/proc/kcore` -- huge, sparse, and nonsense as a file member -- plus the
    **build host's own device nodes** and dangling `fd` symlinks. The build would report
    success and the damage would appear on a netbooted box. Measured on the 2026-09-20
    build: both were already unmounted, so the exclusion below changes nothing today and
    exists purely for the failure path.

    `08` now excludes the **contents** while keeping the directories:

        tar czf - -C $TARGET --exclude=./proc/* --exclude=./sys/* .

    The directories have to survive because the initramfs mounts over them, and because
    item 24's rule applies to them as much as to `/etc` and `/build`. This is the same
    shape as item 6's `/build` bind trap -- a mount that outlives its usefulness turns a
    later operation on the tree into an operation on something else -- but it is worth
    separating from it, because item 6 is about the *emulated* path on this Mac where a
    surviving bind deletes Mac-side files, and this one is about the *native* path where a
    surviving bind contaminates the artifact that ships to the fleet. Different blast
    radius, different machine, same mistake.

    Note also the asymmetry with `08`'s own pre-flight, which is deliberate: it refuses to
    run at all if `/proc/mounts` shows anything under `$TARGET` (the loud half), and then
    excludes the contents anyway (the quiet half). The gate is what you want to hear from;
    the exclusion is what you want to be true when the gate is bypassed.

39. **The VPU transcodes exactly ONE 1080p stream, it runs at 0.35× realtime, and the harness
    that had been reporting on this was measuring nothing at all.** This is the fleet's
    headline capability and its hard ceiling, so both halves matter.

    Measured on cubox-1 (2026-09-22), 1080p25 h264 High broadcast recording → 720p 3000k +
    AAC, `-ss 600 -t 30`, 200 s cap per stream:

    | Cell | wall | realtime | frames | CPU | rc |
    |---|---|---|---|---|---|
    | VPU ×1 | 86.9 s | **0.35×** | 858 | 278.3 s (320% of one core, 80% of four) | 0 |
    | VPU ×2 | 89.7 s | — | 858 total | 284.5 s | **`0 244`** |
    | libx264 ×1 | 184.9 s | **0.16×** | 750 | 679.7 s (368%, 92% of four) | 0 |
    | libx264 ×2 | 200.1 s (cap) | — | 702 total | — | **`137 137`** |

    Decode alone is fine — 38 fps, **1.52× realtime**. It is the *encode* that does not fit.
    The VPU is worth roughly **2× software x264** on this source, so the hardware is doing its
    job; the ceiling is a single CODA960 on a 2013 SoC. **Do not quote a speedup figure from
    this** — `libx264`'s *default* preset is the CPU's slow end, and a synthetic or
    faster-preset comparison moves the ratio a lot.

    **The second concurrent VPU transcode fails outright, at setup rather than by running
    slowly.** Stream 1 of VPU ×2 died after ~4 s of CPU time while stream 0 completed all 858
    frames at the *same* 0.339× it achieves alone — so there is no CPU contention; the second
    session simply cannot start:

        [h264_v4l2m2m] VIDIOC_STREAMON failed on capture context
        Error encoding a frame: Cannot allocate memory
        Task finished with error code: -12 (Cannot allocate memory)

    dmesg puts it on **CMA**:

        cma: cma_alloc: reserved: alloc failed, req-size: 173 pages, ret: -12
        coda 2040000.vpu: dma alloc of size 708608 failed
        coda 2040000.vpu: failed to allocate framebuffers

    A 692 KB allocation failing while `/proc/meminfo` reads `CmaFree: 259892 kB` is
    **fragmentation, not exhaustion** — the contiguous block is not there. CODA960 allocates
    framebuffers from the CMA pool (`cma=256M`, `CmaTotal: 262144 kB`). Do not "fix" it with a
    larger `cma=` — a second `cma=` parameter is silently ignored in favour of the last one.

    **The pool does not accumulate and a reboot is not a confound — this item originally said
    the opposite and was wrong.** Watching `CmaFree` fall 227 MB → 65 MB across a session was
    read as a leak, and "reboot before measuring this" was written on the back of it. Two
    later measurements killed that: the pool **recovered on its own** to 259920 kB before a
    reboot and 259980 kB after (99%), and the second-transcode failure then **reproduced
    exactly on a freshly booted box** — `CmaFree: 259892 kB` at start, `rc=[0 244]`,
    `frames=858`, `cpu=284.9s`, against a mid-session `rc=0 244` / 858 / 284.5s. The failing
    run ends with `CmaFree` back at 259028 kB. The ceiling is **instantaneous, not
    cumulative**. The real confounds in this measurement are the start position of the
    content and `CAP`; a reboot was never one of them. (An earlier revision of this sentence
    said "the seek offset", citing an "item 66" that has never existed in this file. Item 49
    then measured the VPU decode failure from t=0, with no seek at all, so the confound is
    where the content starts, not the act of seeking.) This is the fourth false gate this file has had to
    retract, and it is item 26's rule again — the observation was real, the inference from it
    was not.

    **The ceiling is two VPU *sessions*, not one, and that is narrower than "a second stream
    fails".** Measured on a clean boot:

    | Concurrent load | VPU contexts | Result |
    |---|---|---|
    | 2x VPU decode only | 2 | both complete, **1.53x** realtime combined, 5.4 s CPU |
    | 2x (software decode + VPU encode 720p) | 2 | both complete, **0.62x** combined, 372.3 s CPU |
    | 2x full transcode (VPU dec + scale + VPU enc) | 4 | **one dies at setup**, `rc=[0 244]` |

    A decode-only pair and an encode-only pair each fit; two *transcodes* do not, because each
    holds a decoder **and** an encoder context at 1080p-in/720p-out simultaneously. The
    user-visible rule is unchanged — one transcode per box — but the reason is 4 contexts, not
    2, and that is the fact to carry if anything about the pipeline changes. The failure's
    userland signature also varies with timing: `VIDIOC_STREAMON failed on capture context` in
    one run, `vf#0:0 Terminating thread with return code -12` then `Could not open encoder
    before EOF` in another. The dmesg pair (`cma_alloc ... ret: -12`, `dma alloc of size
    708608 failed`) is constant, and it is what to match on.

    **libx264 ×2 fails differently and must not be quoted.** Both streams hit the 200 s cap
    (`rc=137 137`, SIGKILL from `timeout`) without either finishing, so the aggregate `0.30×`
    is arithmetic on two incomplete runs and the `cpu=` column reads `0.0s` precisely because
    the subshell was killed before bash's `time` could print. Software has no cliff — it just
    gets slower until nothing completes.

    Practical consequence, which the README's Success Criteria had to be corrected to say:
    **one transcode per box, and even that will not keep up with playback** (0.35× realtime
    means a client needing a transcode buffers). Direct play is unaffected, and direct play is
    what most clients do. Plan the fleet for direct play; treat transcoding as a one-client
    best-effort fallback, not a capacity.

    **Most of that cost is the RESCALE, not the encode — and this is the most actionable
    finding of the set.** Decomposed into single-stream runs on the same segment. **Read this
    table as being about an *actual downscale*: item 41 later measured Jellyfin's own filter
    chain and found its `scale` to be a no-op at 1920×1080, costing nothing at all. The rows
    below are a real 1080p→720p conversion, which is a different thing that happens to be
    spelled the same way.**

    | Variant | wall | realtime | CPU (user+sys) |
    |---|---|---|---|
    | VPU decode only | 19.8 s | **1.52×** | **2.4 s** |
    | VPU dec+enc, **no scale** (1080p out) | **46.0 s** | **0.65×** | **20.3 s** |
    | VPU dec+enc, 720p out | 75.1 s | 0.40× | **233.5 s** |
    | VPU dec+enc, 720p, no `-b:v` | 75.5 s | 0.40× | 233.5 s |
    | VPU dec + libx264 `veryfast` 720p | 116.9 s | 0.26× | 429.7 s |
    | sw dec + libx264 `veryfast` 720p | 96.9 s | 0.31× | 369.2 s |

    Keeping the resolution costs **20 s of CPU**; downscaling to 720p costs **233 s** — a 10×
    increase for a 1.6× wall-time increase. VPU *decode* is nearly free (2.4 s CPU for 750
    frames), so essentially none of that 233 s is the VPU doing work. **The mechanism is NOT
    isolated** — the consistent reading is that a resolution change breaks the encoder's
    direct-buffer path and forces a software scale plus a frame copy, but that was not
    measured. Do not build on the implication until it is; the implication is that a
    **bitrate-only transcode at source resolution is ~1.6× faster and ~10× cheaper in CPU**
    than one that downscales, which matters because the VPU caps at 1920×1088.

    Two further traps in that table. **`-b:v` makes no difference at all** (rows 3 and 4 are
    identical to within noise) — bitrate is not what costs. And **VPU decode + libx264 is
    *slower* than software decode + libx264** (0.26× vs 0.31×) even though VPU decode is
    nearly free: the decode does not appear to overlap the encode, so the VPU decode time is
    added rather than hidden. Do not assume pairing the VPU decoder with a software encoder
    is a win on this board; measured, it is the opposite.

    **Every earlier capacity number on this project was reading a header.** The harness lived
    at `/tmp/vpu-load-test.sh` and ended:

        { time {
            ...
            exit $rc                 # <-- terminates the WHOLE harness
        } ; } 2>/tmp/vpu-time.$
        echo "STREAMS=$STREAMS ENCODER=$VENC REAL=${REAL}s ..."   # never reached

    `{ ...; }` with only a redirection is a **group, not a subshell**, so that `exit` exits
    the enclosing script before the result line. Every cell then appeared to have exactly
    three lines — `cat -A` confirmed it — which is why it read as a truncation problem
    (`| tail -3`) and was chased as one. **If a harness's output line is absent, look for an
    `exit` inside a group before blaming the pipe.** And it shipped `SS=${SS:-300}`, a known
    CODA960 hang offset (item 35's caveat), with no `timeout` at all.

    Four constraints for any replacement, each of which cost time:

    - **`/usr/bin/time` does not exist** on this rootfs. Use bash's `time` **keyword** around
      one ffmpeg per subshell with `TIMEFORMAT`; it goes through `wait4` rusage and includes
      the ffmpeg grandchild behind `timeout`. **Not `times`** — bash's `times` builtin returns
      `0m0.000s 0m0.000s` for children on this box even after reaping a known CPU hog.
    - **Wrap every stream in `timeout -s KILL`.** A VPU decode hang is silent and blocks
      forever. 124 means the timeout fired, 137 means SIGKILL — both mean "did not finish",
      which is a different answer from a low frame count.
    - **Write per-stream logs to files and read them back.** Piping ffmpeg's output over ssh
      into `tail`/`tr` yields **no output at all**: `tail` waits for EOF, and if the remote
      `timeout` fires after ffmpeg has exited, EOF never comes. Count frames with
      `tr '\r' '\n' | sed -n 's/^frame=[ ]*\([0-9]*\).*/\1/p' | sort -n | tail -1` — ffmpeg
      writes progress with `\r`, so a plain `grep` sees one enormous line.
    - **`/tmp` is tmpfs** (item 24), so a harness parked there is gone at the next reboot.
      If it is meant to be re-runnable it belongs in the repo.

    The transferable rule is the one this file keeps relearning, now in its fifth distinct
    form: **a check that cannot express the question is worse than no check, because it
    reports.** Here the harness could not report *at all* and was read as reporting fine.

40. **`dmesg -c` in a diagnostic destroys the evidence `05-verify-boot.sh` grades on, and
    an apostrophe inside `${var:+word}` ends the string even though it is double-quoted.**
    Two unrelated traps, found within minutes of each other on 2026-09-22, both while
    cleaning up after the concurrency measurements. Neither is about the VPU.

    - **`dmesg -c` empties the ring buffer, and the VPU check reads that buffer.** A
      throwaway benchmark harness began with `dmesg -c` to isolate its own kernel messages.
      It worked, and it deleted the boot-time `Initialized CODA960` / `Firmware version:
      3.1.1` lines that the fleet's gating checkpoint greps for. The next verify run
      reported

          [FAIL] coda loaded but no CODA960 init and no firmware error -- state unclear

      against a box whose VPU had encoded 858 frames through `h264_v4l2m2m` minutes
      earlier, in that same boot. **The artifact was healthy and the log had been
      edited** — item 26's family again, but the first instance where the damage was
      self-inflicted by a *diagnostic* rather than by a build step.

      The fix has two halves, and the second is the one that generalises:

      - `scripts/09-vpu-bench.sh` now carries an explicit "Do NOT add `dmesg -c` anywhere
        here" warning, since that file is where the next harness author will look.
      - `05-verify-boot.sh` **no longer treats the live ring buffer as authority.** It
        unions `dmesg` with `journalctl -b -k` for the boot and reports which one supplied
        the answer, because journald captured those messages when they were emitted and
        holds them for the life of the boot. It also adds a **log-independent** check —
        `test -s /lib/firmware/vpu/vpu_fw_imx6q.bin` — which no buffer clearing or ring
        wrap can invalidate. That brought the gate to 39 checks per box / 78 fleet-wide **as
        of this item**; item 45's two `nfsroot=`/interface checks took it to **41 and 82**,
        which is the current figure. Read 39 here as the count at the time, not today's.

      The general rule: **a mutable log is corroboration, not authority.** The ring buffer
      wraps on a busy box and any process with CAP_SYSLOG can empty it; if a gate's verdict
      lives only there, the gate is reporting on the buffer, not on the machine. This is
      the sixth false negative this project has found in that family (items 8, 26, 28, 29,
      32, 35) and the first caused by the project's own tooling.

      **The fallback is now load-bearing in production, not merely defensive — measured on
      cubox-1 (2026-09-23), 19h into a boot:**

          dmesg | grep -ci coda                      -> 1926
          dmesg | grep -ci 'Initialized CODA960'     -> 0        <-- evicted
          journalctl -b -k | grep -ci 'Initialized CODA960' -> 1  <-- survived

      The whole ring buffer now begins at t=2101s; everything from the boot, including the
      probe at ~t=22s, has been pushed out. Without the journal union this box's VPU check
      would report `no coda lines ... cannot tell whether the VPU probed` — a FAIL — against a
      VPU that is working.

      **CORRECTED 2026-10-09 — the `from_journal` suffix was never a signal.** This item
      originally read it as one, and drew the two boxes' difference from it: "cubox-2 holds 12
      coda lines and still has the init line (`from_journal=0`), cubox-1 does not
      (`from_journal=1`)"; an earlier note had attributed the suffix to cubox-2 and that
      attribution was "corrected" to the opposite. Both readings were about a variable that was
      never consulted. The suffix printed **unconditionally, on every run and every box**,
      because it was initialised `local from_journal=0` — and `${var:+word}` tests for unset or
      **empty**, so a `0` is exactly as truthy as a `1`. Measured four consecutive times on
      2026-10-09 with `dmesg` in hand returning 12 coda lines including the init line in 544ms,
      while the sentence printed anyway, and `bash -x` showing `from_journal=0` at that moment.
      The VERDICT was always right — the branch is chosen by the greps below, not by this
      variable — so nothing the check *decided* was wrong, and no census could ever see it. Only
      the message lied, in the direction that reads as an alarm: it is what sent a later session
      hunting for a log-eviction mechanism that was not there. Fixed to `local from_journal=""`.
      Both directions are now driven by `scripts/test-verify-transcode.sh`, on the span extracted
      from `05-verify-boot.sh` rather than retyped (item 84) — cases `dmesg-holds-it` (suffix must
      be absent) and `journal-only` (suffix must be present) — and each is proven able to go red
      under `--mutate`. **The measurement quoted above is unaffected:** the two boxes' `dmesg`
      contents really did differ, and those figures come from `dmesg | grep` directly, not from
      this suffix. The general rule is the one this item already states, applied to a message
      rather than a verdict: **a claim has to be derived from something.**

      What produced the flood is item 49's family and is worth knowing for the
      post-processing phase: **every one of the 1926 lines is `coda 2040000.vpu: decode
      failed`**, sustained at ~18 lines/second across a single 109-second window (t=2101s to
      t=2210s) and silent since. It is not a slow leak and it is not ongoing. Do not read it
      as a new fault; do read it as the decoder failing in a tight retry loop rather than
      hanging silently, which is the *other* face of item 49 and the more damaging one for a
      log-parsing gate — a silent hang costs you a stream, a flood costs you the boot log.

    - **An apostrophe inside `${var:+word}` terminates the string, double quotes or not.**
      Written as a one-line status suffix:

          ok "CODA960 VPU initialized${from_journal:+ (recovered from this boot's journal)}"

      bash does not treat the `'` in `boot's` as literal there — the parser ends the string
      at it — and the file dies with

          line 615: syntax error near unexpected token `('
          line 615: `    if ping_once "$ip"; then echo "  $id ($ip): UP"; ...`

      which is ~200 lines away from the apostrophe and reads as a fault in the ping helper.
      `bash -n` does catch it, and what it names is the line where the mis-parse finally
      becomes visible, not the line at fault. This is item 25's class — an apostrophe in a
      shell-adjacent context, reported at a distance — but a **new location**: item 25 is
      about the single-quoted `docker run` body, and this is inside an ordinary
      double-quoted string, which is the case a reader will assume is safe.

      The working spelling avoids the apostrophe ("the journal of this boot"). Do not
      "fix" it by escaping — `${var:+ ...\'\'' ...}` is guesswork; rewrite the phrase.

    Both are recorded together because both cost the same thing: a confident wrong verdict
    about a healthy box. The VPU check is the checkpoint the whole project is judged on,
    so a fault in it is worth more than a fault anywhere else — and on this occasion the
    project broke its own gate while measuring, which is the version of this that no
    amount of care about production code would have caught.

41. **A real recording transcodes at 0.30× realtime, the deinterlace is 58% of that cost — and
    the finding that matters is not the number, it is that Jellyfin is transcoding the video at
    all. Copying the video and transcoding only the audio runs at 1.36× on 24 CPU-seconds, a
    15× reduction.** This is the measurement that decides what this fleet is for, and it
    supersedes the implied conclusion of item 39.

    Triggered by the operator reporting that playback was unwatchable from a laptop browser —
    "CPU util% sits above 300% on cubox and load times are terrible" — on **both** boxes.
    Measured on cubox-1 (2026-09-22) by reproducing Jellyfin's own command line verbatim
    (lifted from `/var/log/jellyfin/FFmpeg.Transcode-*.log`) against the real recording,
    `-ss 324 -t 30`, VPU FFmpeg, then removing one thing at a time:

    | Variant | realtime | wall | CPU-seconds | rc |
    |---|---|---|---|---|
    | **A — exactly what Jellyfin ran** | **0.30×** | 100.0 s | **348** | 0 |
    | B — same, minus `yadif` | **0.73×** | 41.1 s | **146** | 0 |
    | C — same, minus `scale` | 0.30× | 98.6 s | 345 | 0 |
    | D — minus both | 0.72× | 41.4 s | 146 | 0 |
    | E — VPU doing the decode, full filters | — | 150 s (cap) | — | **137** |
    | F — VPU decode, no yadif/scale | — | 150 s (cap) | — | **137** |
    | **G — video `copy` + AAC only** | **1.36×** | 22.0 s | **24** | 0 |

    Variant A is the control, and it holds: it produced `speed=0.303x` against the live
    server's own logged `speed=0.304x`, and 348 CPU-s against a reported "above 300%". **A
    harness that cannot reproduce the number the user is complaining about is measuring
    something else.**

    **The deinterlace is the whole of it.** Removing `yadif` alone takes 0.30× → 0.73× and
    drops 348 → 146 CPU-seconds: 202 CPU-seconds, **58% of the total**, for one filter. The
    source is **1080i** — `ffprobe` reports `field_order=tt` on the movie *and* on the Futurama
    episodes, so this is DVB 1080i25 h264 Main L4.0 throughout, and `yadif` is on *every*
    playback of *every* file in the library. Item 39's whole matrix was measured on a synthetic
    **progressive** 1080p25 source, which is why this never appeared in it.

    **The `scale` filter costs nothing, and item 39 must not be read as saying otherwise.**
    Variant C is identical to A to within noise (345 vs 348 CPU-s), because Jellyfin's filter —
    `scale=trunc(min(max(iw\,ih*a)\,min(1920\,1080*a))/64)*64:trunc(min(max(iw/a\,ih)\,min(1920/a\,1080))/2)*2` —
    evaluates to **1920×1080 for a 1920×1080 source**. It is a no-op that happens to be spelled
    like a resize. Item 39's "the cost is the rescale" row remains true *for an actual 720p
    downscale* (233.5 s CPU there, 20.3 s unscaled), and the two are easy to conflate: the
    lesson is that a Jellyfin filter chain must be evaluated before it is costed, not read.

    **VPU decode is not an available optimisation for this content.** E and F both produced
    **zero frames** and were killed by `timeout -s KILL` at the 150 s cap — the silent decoder
    hang of item 49, reproducing on live library content at the very offset Jellyfin itself uses
    (324 s). Item 49 then showed that offset is **incidental**: the same failure comes from t=0
    with no seek at all, so "let the VPU decode too" is off the table outright rather than
    merely at some offsets. The decode path for this fleet is software; the VPU does the
    encode.

    **G is the number that decides the fleet's role.** Copying the video and transcoding only
    the mp2 audio costs **24 CPU-seconds and runs at 1.36× realtime** — the CPU is otherwise
    idle, and it is faster than playback needs because it is bound by reading the transport
    stream off NFS, not by compute. Against A that is **4.5× the wall speed and 15× less CPU**.

    **So the lever is not to make the transcode faster. It is to remove the reason Jellyfin
    transcodes.** Two facts point at the reason, and neither is yet proof:

    - `InterlacedVideoNotSupported` **is** a real member of Jellyfin's `TranscodeReason` enum —
      confirmed by pulling the member list out of `/usr/lib/jellyfin/bin/MediaBrowser.Model.dll`
      with `strings`, alongside `RefFramesNotSupported`, `AnamorphicVideoNotSupported` and the
      rest. Interlacing is the *only* property of this file that is not universally
      client-supported; h264 Main L4.0 8-bit 25fps 1920×1080 is otherwise unremarkable.
    - `-codec:v:0 copy` has **never once** appeared in this box's Jellyfin logs. Every playback
      it has ever served re-encoded the video.

    What is **not** measured is the reason string Jellyfin actually set — that is logged at
    Debug level and reading it needs a deliberate capture. Do not record it as fact until it is
    read.

    **Two independent traps in the same log, both worth knowing before optimising anything:**

    - **Every seek restarts the transcode from zero.** Jellyfin's log shows three ffmpeg
      spawns — 15:21:54, 15:23:24, 15:30:48 — for a watch that stopped at 5:34. That is the
      "terrible load times": at 0.30× a 3-second HLS segment takes ~10 s to produce, so startup
      is slow *and* each seek pays the whole startup again. Any fix that speeds the transcode
      helps this proportionally; direct play removes it outright.
    - **`Failed to set force key frame: Invalid argument`, 37 times.** The VPU encoder cannot
      honour Jellyfin's `-force_key_frames expr:gte(t,n_forced*3)`. It is mostly masked here by
      `-g:v:0 75` / `-keyint_min:v:0 75`, which place a keyframe every 3 s at 25fps anyway, so
      HLS segmentation survives — but segment boundaries are then relative to the transcode
      start rather than absolute, which costs seek precision. The related
      `All capture buffers returned to userspace. Increase num_capture_buffers to prevent
      device deadlock or dropped packets/frames.` is a real VPU encoder starvation signal, but
      it cannot rescue 0.30× while `yadif` dominates 58% of the cost.

    **The conclusion, stated plainly because it is the fleet's premise:** live transcode of this
    library is not achievable on a CuBox by any tuning. The cheapest *useful* transcode is
    variant B at **0.73× — still below realtime, and it is the variant with the deinterlacing
    removed, i.e. one that would look wrong.** `DeinterlaceMethod` is already the cheap
    single-rate yadif (`yadif=0:-1:0` with `DeinterlaceDoubleRate=false`), the scale is free,
    and VPU decode hangs. The box is not failing at playback; it is being asked to deinterlace
    1080i in software on behalf of a browser that cannot deinterlace either.

    **Corollary for anyone measuring this again:** reproduce Jellyfin's command, not a
    convenient one. `scripts/09-vpu-bench.sh --deint` now carries suite A–G so the numbers are
    re-derivable after a reboot — `/tmp` is tmpfs (item 24) and every earlier harness on this
    project was lost that way. The source path has spaces in it; quote it.

42. **`idet` gives a different verdict for byte-identical frames depending on where they sit
    in its input, so a probe anchored at a seek offset measures the anchor as much as the
    file. This invalidated the 13-file EDL/interlacing correlation in *both* directions at
    once, and it is the seventh member of the false-check family (items 8, 26, 28, 29, 32,
    35, 37, 40).**

    Found on `Futurama_2026-09-17_16-55.ts` while chasing a plain contradiction: a 2-second
    window at 92 s reported `combed=25`, and the 40-second window at 78 s that **contains**
    it reported `combed=0`.

    **The frames are not in question.** `framemd5` over both windows puts all 50 frames of
    `-ss 92 -t 2` at indices 351..400 of `-ss 78 -t 40`, in order, **0 of 50 absent** —
    contiguous, byte-identical pixel data. The pixels are the same; only the verdict differs.

    The isolation matrix, one decode per row, all on that file:

    | probe | frames idet saw | combed |
    |---|---|---|
    | `-ss 78 -t 40 -vf idet` (control) | 1000 | **0** |
    | `-ss 78 -t 40 -vf select=n(0..999),idet` | 1000 | **0** |
    | `-ss 78 -t 40 -vf select=n(0..400),idet` | 401 | **0** |
    | `-ss 78 -t 40 -vf select=n(300..500),idet` | 201 | **0** |
    | `-ss 78 -t 40 -vf select=n(351..400),idet` | 50 | **25** |
    | `-ss 78 -t 40 -vf select=n(351..999),idet` | 649 | **25** |
    | `-ss 78 -t 2` · `-ss 78 -t 16` · `-ss 90 -t 6` | 50 · 400 · 150 | **0** |
    | `-ss 92 -t 2` | 50 | **25** |
    | `-i F -ss 92 -t 40` (output seek, decodes from byte 0) | 3268 | **0** |

    Rows 3, 4 and 5 **share one decode and all contain frames 351..400**; only the rows where
    those frames *begin* idet's input read 25. `select n=0..999` equals the no-select control
    exactly, so the filter is innocent — the variable is position in the input.

    Two things that make this a trap rather than a curiosity:

    - **Position alone is not sufficient.** `-ss 88 -t 2` also starts idet's input and reads
      0, and 38 of 41 dense-sweep probes over the movie read 0. So it needs the right content
      *and* the right position together, which is exactly the combination that makes a
      spurious reading look like a real find — it shows up as a razor-sharp single-window
      spike (a 2 s step map from 70 to 124 over that file shows 25 at 92 and 4 at 112, and
      zero in every one of the other nine windows).
    - **Anchored at 92, widening the window does not dilute it.** `-t` through 2/4/8/16/32/64
      reports `combed=25` **every time**, with the 25 always at the start and everything added
      afterwards progressive. That invariance is the signature, and it is what made an earlier
      read of this ("a decode warm-up artifact of `-ss` input seeking") look confirmed. **That
      explanation is wrong**: the `select n=351..400` row involves no seek at all, and the
      output-seek row decodes from byte 0 and still reads 0.

    **The mechanism is NOT isolated.** Do not derive a fix from a guess about it. What is
    measured is the scoping — same file, same decode, same pixels, verdict follows the
    position of the frames in idet's input. Anything that depends on understanding *why*
    should wait for a dedicated investigation.

    **What it broke, and it is worse than a false positive.** The 13-file correlation over 13
    EDLs and 66 probes used 2-second windows reached by `-ss` input seeking, so **every probe
    put its measured frames at the start of idet's input**:

    - **False positives.** The two Futurama hits at 92 s and 112 s are this artifact.
    - **False negatives.** The movie's real combing is in bursts of roughly 25 s; a 2 s probe
      steps over them. The correlation reported the movie clean, and 60 s windows then found
      **619 combed of 1500** at 2300 s and **88 of 1500** at 2260 s — a 7x swing from sliding
      the window by 40 s, which is the control that a real burst passes and this artifact
      fails. The headline 4x enrichment (`P(combed|marked)=5/37=13.5%` vs
      `P(combed|gap)=1/29=3.4%`, Fisher two-sided p~0.218) was computed from that mixture and
      is **withdrawn**; it is neither significant nor trustworthy.

    **The rule, and it is cheap to apply.** Put the region of interest *inside* idet's input,
    never at its start, and corroborate with a differently-anchored window:

    - Probe as `-ss (target - 20) -t 60`, so the target sits ~500 frames in. That placement
      also carries its own control: if the run combs from frame 0 the boundary is not the
      mark, and if it combs only after ~20 s the mark is the boundary.
    - Never compare readings of different window lengths as if they measured the same thing.
      A 2 s and a 60 s window over the same span can legitimately disagree by a factor of
      twenty-five.
    - Corroborate every positive with a second anchor. The movie's bursts survived that test;
      the Futurama spikes did not.

    **None of this is on the playback path.** Jellyfin does not consult `idet`. `IsInterlaced`
    comes from container-level `field_order`, which is `tt` on every one of these recordings,
    so yadif runs over ad breaks and show alike and the item-41 cost model is unchanged. A
    correct EDL/interlacing correlation is worth having as a fact about the content; it is not
    a lever on the transcode path, and it must not be quoted as one.

43. **The initramfs was being generated three times per build, the guard against it had never
    executed once, and the two facts are coupled: silencing the extra generations also
    disarms the call the build depends on. `apt` strips `/usr/local/*` from the PATH it gives
    maintainer scripts — `dpkg` does not — and `-u -k all` enumerates initramfs files that
    *already exist*, so on an empty `/boot` it is a silent `rc=0` no-op.**

    Measured 2026-09-22 against `/tmp/01-build3.log` and a container mirroring the
    provisioning sequence. Two independent faults that only look like one because the fix for
    each breaks the other if applied alone.

    **The three generations, and which caller produced each.** Every `01` run logged three
    `Generating /boot/initrd.img-6.1.0-50-armmp` lines. They come from three different
    callers, and the call *shape* differs — which is the whole reason a single switch cannot
    cover them:

    | Caller | How | Shape |
    |---|---|---|
    | `/etc/kernel/postinst.d/initramfs-tools` | run-parts, from the kernel package's postinst | `-c -k <ver>` |
    | `initramfs-tools.postinst` (line 41) | the package's own postinst | `-u` |
    | the dpkg trigger for `initramfs-tools` | dpkg, deferred ("deferring update (trigger activated)") | `-u` |

    Only the third is the one that ships a usable image: it is the one that runs with the
    `cubox-overlay` build hook in place, and it is the one whose log line carries the
    `cubox-overlay:` output and the seed-archive line. The other two are generated and thrown
    away, and they are not free — each is a full `mkinitramfs` over a 19.5 MB image.

    **Fault 1: the suppression guard was at `/usr/local/sbin/update-initramfs`, and it was
    unreachable.** The reasoning was that `/usr/local/sbin` precedes `/usr/sbin` on the PATH
    `dpkg` hands maintainer scripts, so a no-op stub there would shadow the real script. That
    is correct about `dpkg`, and it does not matter, because **`apt-get install` strips
    `/usr/local/*` from that PATH entirely.** Measured with one probe package, the same stub
    installed for both:

        dpkg -i          PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
                         command -v update-initramfs -> /usr/local/sbin/update-initramfs
        apt-get install  PATH=/usr/sbin:/usr/bin:/sbin:/bin
                         command -v update-initramfs -> /usr/sbin/update-initramfs

    Everything in `provision-rootfs.sh` is installed by apt, so the stub was invisible to
    every caller it was written for and could not have run. **This is the eighth member of the
    false-check family (items 8, 26, 28, 29, 32, 35, 37, 40, 42), and the first where the
    check was not merely unable to express the question but was never consulted at all.**

    It is deleted rather than repaired. A stub that shadows nothing is a comment that lies
    about what is keeping the build honest, which is worse than no stub.

    **Fault 2: the replacement suppression is two mechanisms, because there are two call
    shapes, and neither covers both.**

    - **`chmod -x /etc/kernel/postinst.d/initramfs-tools`** kills the `-c -k <ver>` caller.
      This is PATH-independent and needs no cooperation from anything: `run-parts` runs only
      *executable* files and skips the rest **without a word**. Verified — the hook disappears
      from `run-parts --test` output. (The `--verbose` build log's
      `/etc/kernel/postinst.d/initramfs-tools:` prefix is run-parts' own output, not the
      hook's; that is how you spot it firing.)
    - **`update_initramfs=no`** kills the two `-u` callers. It is the documented switch and it
      is checked at the top of the real script's `update()`
      (`/usr/sbin/update-initramfs:248`).

      **It is not sufficient on its own, and the conffile says so itself.** Line 10 of
      `/etc/initramfs-tools/update-initramfs.conf` reads *"If set to no disables any update to
      initramfs beside kernel upgrade"* — the guard lives only in `update()`, so `-c -k` from
      the kernel hook sails straight past it; `/usr/sbin/update-initramfs:361` handles
      `version=all` on a separate path. Measured with the switch set: `-u` prints `Not
      updating initramfs.` while `-c -k all` still generates.

    Both are **re-armed and asserted** at the tail of provisioning. The assertions matter more
    than the `sed`s, because the failure they guard is silent in the worst way — see the
    coupling below.

    **The coupling, which is the part that cost the most.** Suppressing all three generations
    leaves `/boot` **empty**, and `01`'s own explicit call was written `-u -k all`:

        -u -k all   enumerates initramfs files that ALREADY EXIST
        -c -k all   enumerates INSTALLED KERNELS

    With no `initrd.img-*` present, `-u -k all` **prints nothing, exits 0, and creates
    nothing.** So the moment the three wasted generations were silenced, the one generation
    that matters became a no-op too — and the build would have shipped a rootfs with no
    initramfs at all, discovered only on a box at boot. Measured both shapes in a container,
    with a fake `/boot/config-6.1.0-50-armmp` supplying `CONFIG_RD_GZIP=y` (without a config,
    both shapes die earlier on `E: gzip compression (CONFIG_RD_GZIP) not supported by
    kernel`, which masks the question):

        -u -k all          rc=0, no output, /boot still empty
        -c -k all          generates
        -u -k <version>    generates      (an explicit version is not filtered by existence)

    **`rc` cannot distinguish the shapes — both exit 0.** That is why the gate has to be the
    artifact (`test -e "$ROOTFS/boot/initrd.img-$KVER"` plus a size floor), which `01` and the
    worker already carry.

    The pre-fix `-u` form only ever worked **by accident**: the three wasted generations had
    left a file behind for it to update. An `-u` call that appears to work is therefore not
    evidence that it can create anything — which is exactly the trap that made "silence the
    redundant generations" look like a safe, isolated change.

    All four call sites are now `-c -k all`: `scripts/01-build-rootfs.sh`,
    `configs/rootfs/native-build-worker.sh` (×2), `scripts/06-build-jellyfin.sh`. Net effect:
    **3 generations → 1**, and the survivor is the one that carries the build hook and
    refreshes the seed archive.

    **Two guards were measuring the wrong thing and were converted.** `01:304` and the
    worker's step-1 gate both tested for the *absence* of the old stub. With the stub deleted
    that becomes trivially true forever — a gate that always passes, which is item 28's warning
    with the sign flipped. Both now assert that the switch is **re-armed**:

        grep -qx 'update_initramfs=yes' \
            "$ROOTFS/etc/initramfs-tools/update-initramfs.conf" || { ... exit 1; }

    **A measurement trap worth recording separately, because it nearly produced the opposite
    conclusion.** The first container check of the stub's inertness installed
    `linux-image-armmp`, which **does not exist on amd64 or arm64** — apt returned 100 and
    installed nothing. The run then showed zero generations, which reads exactly like "the stub
    works", against a container where no kernel had been installed to trigger anything. Redone
    with `linux-image-6.1.0-50-arm64`, the arm64 equivalent at the same `-50` version. **Match
    the version, not the flavour** — and treat "the expected failure did not happen" as a
    result to be explained, not a pass.

    **Sibling traps while editing this, both already numbered.** `01-build-rootfs.sh`'s
    container body is a single-quoted string (item 25), so an apostrophe in the new comment
    prose would have ended the script — and this change added a lot of prose. All edits were
    validated with `bash -n`, which is the check that catches it. And the end-to-end mirror of
    the new sequence was written to a file and bind-mounted rather than passed through
    `docker run ... sh -c '...'`: the nested version reported `switch: FAILED` with a filename
    that did not exist while the `sed` had demonstrably worked. **Do not nest three levels of
    shell quoting to save writing a file.**

    **The native worker generates the initramfs TWICE on purpose, and that number must not be
    "fixed" down to one.** Read together with the paragraph above this is a trap: the emulated
    path's target is a single generation, so the obvious reading of this item is that one is the
    correct number everywhere. It is not. `native-build-worker.sh` generates at **step 7** (the
    bootstrap initramfs, so the tree is bootable) and again at **step 10** (`finalise`,
    `regenerating initramfs + /etc seed archive from the final tree`) — and the second one is
    load-bearing, because the `/etc` seed archive is produced *by the build-time hook during
    `update-initramfs`*. Anything installed between step 7 and step 10 is therefore only in the
    archive if step 10 re-runs. Jellyfin is installed at step 8. Deleting the step-10 generation
    would ship a rootfs that boots with no Jellyfin config in its seeded `/etc`, which is task
    #52's original fault.

    **The 2026-09-22 build verified that the regeneration is faithful, but NOT the differential
    that makes it necessary — and the difference matters if anyone re-tests this.** The archive
    produced at step 10 carries `jellyfin/logging.json`, `default/jellyfin`,
    `apt/keyrings/jellyfin.gpg` and `systemd/system/jellyfin.service.d/jellyfin.service.conf`, and
    matches the final tree exactly — **881 members, 0 in the tree but not the archive, 0 in the
    archive but not the tree**. That is a real invariant and it is the one #52 cares about. But the
    build could not show step 10 *adding* content that step 7 lacked, because the worker reused an
    existing tree: both generations reported 881 entries. The "load-bearing" argument above rests
    on the mechanism (the hook generates the archive during `update-initramfs`) plus the fact that
    Jellyfin arrives at step 8 — **it was not demonstrated by a differential, and no build so far
    has demonstrated it.** A build that actually tests it must force a fresh tree first.

    Two smaller facts from the same build, both worth having. The worker's step-4 debootstrap is
    **skipped when a tree is already present** (`reusing existing tree at /build/scratch/rootfs`),
    so a re-run against the same SD card is *not* a from-scratch test — a build that reports
    success has not necessarily exercised the bootstrap ordering, and the log says nothing beyond
    that one line. This is item 31's lesson in a new place: a build path that has only ever been
    run against a reused tree has not tested the path that creates one. And the Jellyfin `/etc`
    files carried mtimes of `04-05` on a September build: that is item 23's wrong-clock fossil, not
    staleness. The archive's own mtime is the authoritative one, because `update-initramfs`
    rewrites it at step 10.

44. **The deploy path now gates itself, and writing that gate produced two more instances of the
    project's own oldest lesson — one of them a wrong path that failed SILENTLY.** `--deploy`
    used to upload the tarball and swap the tree with no pre-flight at all. It now has three
    additions, and the way the first two were got wrong is the part worth keeping.

    **The three additions.** (a) A **free-space gate** that runs *before* the upload, because the
    peak the NAS must hold is the tarball **plus** the extracted tree **plus** the tree it
    replaces — all three coexist after a successful swap, since `nfsroot.old` is the rollback and
    is deliberately left in place. Gating after the upload would be too late, and this NAS is
    shared, so filling it breaks services that have nothing to do with this fleet. (b) **Staging
    sentinels** — `usr/bin/apt` *and* `etc/debian_version` *and* an entry count over 1000, because
    one path test can pass against a truncated extraction that landed its early members, and
    `tar xzf` on a truncated archive can exit 0 when the truncation falls on a member boundary.
    Both failure paths now say explicitly that `nfsroot` is **untouched**. (c) A **pair check**:
    `--deploy` swaps the rootfs but `setup` is what extracts kernel/initrd/DTB into the TFTP root,
    and it reads them *out of* `nfsroot` — so the instant the tree is swapped, the files uBoot is
    served are of the previous vintage. That is CLAUDE.md item 2's documented trap, and it is a
    **warning, not a failure**, because `--deploy` then `setup` is the correct two-step flow and
    differing hashes are the expected state halfway through. The script now also ends by printing
    the next two commands and the fact that the reboot must follow both.

    **Trap 1 — `tar tzvf | awk '{s+=$3}'` sums the OWNER on macOS, not the size.** The first
    version measured the uncompressed size that way. It is the GNU layout everybody remembers —

        -rw-r--r-- root/root      1234 2026-09-20 12:00 ./path
                    ^$2            ^$3

    — and this script runs on macOS, where tar is **bsdtar**:

        drwxr-xr-x  0 root   root        0 Sep 18 18:01 ./
                    ^$2    ^$3       ^$4     <- field 3 is the owner

    So the sum added the string `root` a few hundred thousand times and yielded **0**. This is
    item 8's family — the tool is not the one the command implies — one layer over: item 8 is
    BusyBox on the NAS, this is BSD on the Mac. The portable measure is `gzip -l`, whose second
    field is the size of the **tar stream** (member data plus headers plus 512-byte padding),
    which is what tar actually writes and therefore a better estimate than a sum of member sizes.
    Cross-checked against the box: `gzip -l` gave 1302405120 B while `du -sk nfsroot` on the NAS
    gave 1302 MiB for the same tree. It carries two guards — the field must be all digits or the
    gate refuses, and the reading must exceed the compressed size or the gate refuses, since
    ISIZE is mod 2^32 and a wrapped figure would otherwise divide into a plausible-looking
    number.

    **The saving grace is that the `-le 0` guard was already in the first version, and it fired.**
    The bad measurement was caught by the gate rather than by the NAS filling up — which is the
    whole argument for writing the refusal path even when the happy path looks right. Measured:

        UNCOMP_KB=0 -> "ERROR: could not measure the tarball's uncompressed size."

    **Trap 2 — the TFTP root is not under `BACKUP_CUBOX_DIR`, and my block's `|| exit 0` made the
    wrong path indistinguishable from "nothing to do".** The block derived
    `$BACKUP_CUBOX_DIR/$TFTP_SUBFOLDER`, i.e. `/share/HDA_DATA/cubpxe/cubpxe-boot`, while `setup`
    builds it as `/share/HDA_DATA/$TFTP_SHARE/$TFTP_SUBFOLDER` — `TFTP_SHARE` is a **share name**
    (`Public`), not a subdirectory of the cubpxe tree. The block printed **nothing at all** on the
    live NAS: not the match line, not the stale line. That silence is the tell, and it is the
    seventh member of the false-check family this file keeps collecting. The guard now *reports*
    ("the TFTP root does not exist, so no boot files are being served at all") instead of exiting
    quietly, because a path the author got wrong and a legitimate no-op must not share a branch —
    item 32's rule, applied before it could cost anything.

    **Both traps were found by running the blocks against the live NAS rather than by reading
    them.** They are extracted verbatim from the script and fed to `ssh admin@NAS bash -s -- args`,
    which is cheap, read-only for these two, and is the only thing that would have caught either:
    the code looks correct on the page in both cases, and the second one is *silent* by
    construction. Verified afterwards that the pair check can produce **both** answers — against
    the live TFTP root it reports a match, and against a scratch tree staged with the older
    `initrd.img.v10` it reports `STALE: ... initrd.img` plus `NOT SERVED: zImage`. A check that has
    only ever been seen to pass has not been tested; that is item 31's lesson (a build path run
    once has not been run) in its smallest possible form.

    Two smaller things this touched, worth carrying:

    - **`--deploy` still destroys `nfsroot.old` before creating a new one**, and that is
      unavoidable: the name must be free for the rename of the live tree. So this is a
      **one-slot** rollback and not a history — the previous rollback dies at that line. What was
      added instead is that a failed final `mv` now names the surviving tree and the exact command
      to restore it (`mv nfsroot.old nfsroot`), rather than leaving the operator to work it out.
    - **`run_remote` is `ssh "$BACKUP_USER@$BACKUP_IP" bash -s -- "$@"`** — the script body arrives
      on **stdin** and the arguments as positional parameters. That is why item 8's BusyBox
      constraints apply to the *utilities* and not to the shell: the remote interpreter is bash.
      It also means `set -euo pipefail` inside the block does propagate, so a refused gate exits
      non-zero through ssh and stops the deploy.

45. **Three hardening gates now stand between a bad change and a bad fleet, and all three were built
    because the checks that existed could only be run *after* the mistake was already on the wire.**
    None fixes a live fault; each closes a class. The klibc option vocabulary (item 12) and the
    nfsroot path form (item 20) are each documented at length above, and each was, until now, only
    ever validated by *booting a box and watching what happened* — which on a fleet with no serial
    console attached means validating it by outage. The third is on the publish path and is at the
    end of this item.

    **`04-flash-cubox.sh` refuses to write a card whose generated `boot.cmd` would not boot.** It
    reads the `setenv bootargs` line out of the substituted template and asserts three things: that
    the line exists at all, that `nfsroot=` is in the **short as-advertised** form
    (`${BACKUP_IP}:/cubpxe/...`) rather than the real NAS filesystem path, and that every
    comma-separated option is in klibc's vocabulary — `hard nfsvers noac nocto nointr nolock
    retrans rsize soft timeo wsize`, and nothing else. `vers=` and `tcp` are the two that matter
    and both are fatal, and both fail *before a packet is sent*, so on the wire they are
    indistinguishable from a dead NFS server. Verified 12/12 against crafted artifacts, driven
    from the gate block **extracted verbatim** from the script rather than from a copy of it, so
    what was tested is what ships: the good template, `vers=3`, `tcp`, both, the real NAS path, no
    options, no `setenv bootargs` line, no `nfsroot=`, a widened but valid vocabulary, a trailing
    comma, an unknown option (`mountproto=udp`), and a wrong server IP.

    Two details in it are deliberate. It carries the same refusal path as item 44's gate — if the
    option list parses to **zero** tokens it fails loudly rather than reporting a pass, because a
    parse that matched nothing and a file with no options must not share a branch. And it is
    `case`-based parameter expansion throughout, not `sed`/`awk`, matching the pure-shell style the
    initramfs work already forced on this repo.

    **`05-verify-boot.sh` asks the same question of the card that actually booted**, which is the
    only thing covering cards flashed before the gate existed — and both boxes are exactly that.
    It reads `/proc/cmdline` from the running box, re-runs the same whitelist against the **live**
    options, and reports the count it checked. Live on both boxes: `nfsroot= options are all in
    klibc's vocabulary (4 checked)`.

    **The interface name is now derived rather than assumed, and the three writers disagree on
    purpose.** Item 27's `ExecStop=` drop-ins exist so that `ifdown` cannot flush the address
    carrying the NFS root. The hook names the unit `ifup@<dev>.service`, so a renamed interface
    would silently take the real instance out of that defence — the box works until a shutdown and
    then hangs forever, with nothing reporting it. `cubox-overlay` therefore enumerates
    `/sys/class/net`, skips `lo`, and builds the unit list from what it finds, falling back to the
    literal `eth0` if the enumeration is empty (coverage can then never be *worse* than the
    hardcoded form it replaced). `05-verify-boot.sh` derives the same name from field 6 of the
    kernel's `ip=` parameter, so the verifier and the hook agree by construction.

    **The other two writers must keep the literal `eth0`, and that is not an oversight to fix.**
    `provision-rootfs.sh` runs inside a Debian container on the build host and `03-build-state.sh`
    runs on the Mac against a state tree that may predate the device's first boot; neither can see
    the target's netdevs. The outcome is correct anyway: on a renamed box the `eth0` drop-in
    matches no unit and is inert, while the hook's `ifup@<newname>.service` covers the interface
    actually carrying the root. **An unmatched drop-in is inert; a missing one is a permanent
    hang.** Both files carry a comment saying so, because the asymmetry reads like a bug.

    One measurement worth keeping, because it is the kind of thing that gets "fixed" wrongly:
    `ip=` has either **six or seven** fields depending on whether `<device>` is present
    (`ip=<client>:<server>:<gw>:<netmask>:<hostname>:<device>:<autoconf>`). With both hostname and
    device empty, `ip=a:b:c:d::off` parses field 6 as the literal string **`"off"`**. The verifier
    does not trust the parse: it tests the candidate against `/sys/class/net/<name>` on the box and
    falls back to enumerating the real interfaces when the parse yields something that is not an
    interface. Both boxes report `the booted interface is eth0 (from ip=)`, and the check count is
    **41 per box, 82 fleet-wide** (up from 39 — the two new cmdline checks), both green.

    **A third gate, on the path that is now the normal one.** `verify-built-rootfs.sh` inspects the
    seed archive, the `ORDER` entry, `conf/modules` and the hook **inside the generated initramfs** —
    and it inspects them in the Docker volume, i.e. on the *emulated* path. It is a deliberate
    manual pre-deploy gate (`Usage: ./scripts/verify-built-rootfs.sh`) and nothing invokes it. That
    was fine when `01`/`06` were the normal route. They are not any more: item 31's own framing is
    that `07`/`08` are the normal route and `01`/`06` are recovery, so the gate is on the route
    taken when something has already gone wrong, and the route taken every day was ungated.

    `08-publish-rootfs.sh` already had real gates — no bind mounts under `$TARGET`, a
    `etc/debian_version` sanity check, `chroot`-relative presence checks, `policy-rc.d`, and the two
    firmware blobs — but it did not check the **writable-layer machinery**, which is the family that
    fails in the direction that looks healthiest: the box boots, serves Jellyfin, and simply never
    writes anything. Six members added, each of which has already gone wrong once here:

        ./usr/lib/cubox/etc.cpio                                  the seed archive itself
        ./etc/modprobe.d/cubox-cpufreq.conf                       the item-19 CPU mask
        ./etc/systemd/system/ifup@eth0.service.d/override.conf    item 27, first caller
        ./etc/systemd/system/networking.service.d/override.conf   item 27, second caller
        ./build/                                                  item 24 mountpoint
        ./var/lib/systemd/                                        item 36 mountpoint

    **The trailing slash on the last two is load-bearing, and getting it wrong is a check that is
    false against every archive.** Measured on this Mac against a probe archive and then confirmed
    against the real published tarball (36,044 members): bsdtar emits `./build/` and
    `./var/lib/systemd/`, never `./build` or `./var/lib/systemd`, and `check_member` is
    `grep -qxF` — an exact match, not a substring. So the unslashed form would block every good
    build while saying nothing useful, which is the same defect as a check that is always true and
    is worse than no check because it reports. The `08` listing is produced by `tar tzf` **on the
    Mac**, so bsdtar's format is the one that matters here — not GNU tar's.

    Verified in both directions, against `tar tzf` output of the real 543 MB published tarball,
    with the block **extracted verbatim** from `08` rather than retyped: unmodified → rc=0 with all
    nine members reported `ok`; each of the six removed in turn → rc=1 **and the missing member
    named**, with the listing at 36,043 lines to prove the mangling landed; an emptied listing →
    rc=1, which is the always-true control.

    Two harness bugs of my own were caught by that test and are worth recording as the reason to
    print *all* the quantities rather than just the verdict. The first run reported six "BAD"s when
    the gate was in fact correct: `wc -l < file` pads its output with leading spaces on this
    platform, so `[ "$n" = "36043" ]` was comparing against `"   36043"` — trim it. The run before
    that reported six rc=1s that *looked* right and were meaningless, because the block under test
    ends in `rm -f "$LISTING"`, so the first case deleted the very listing the later cases read.
    **A test that shares mutable state with the code under test will report the answer you expect
    for a reason that has nothing to do with the code** — that one was caught only because the
    harness also printed whether the member was named, which was 0.

46. **`05-verify-boot.sh` reports false FAILURES, because every check is a bare `if remote ...`
    — so "the answer is no" and "I could not ask" share a branch. This is item 32's rule violated
    in the one gate the whole project is judged on, and the tenth member of the false-check family
    (items 8, 26, 28, 29, 32, 35, 37, 40, 42, 43).**

    The cause is the **branch collapse alone**, and it is worth separating from the one thing
    `remote()` used to do that made it hard to see: it discarded ssh's stderr (`2>/dev/null`). That
    discard is *not* what produced the wrong verdict — a bare `if remote ...` reads `1` and `255`
    identically whatever the stderr says — it is what hid the reason, and it is the reason this took
    a session to diagnose rather than one command. Both were fixed, for those two different reasons.

    Observed on 2026-09-22 against a healthy cubox-1, minutes after the same box passed the same
    check in an 82/82 fleet run:

        ./scripts/05-verify-boot.sh cubox-1
          [FAIL] /var/lib/jellyfin is not tmpfs
         Summary: 40/41 checks passed
        1 check(s) failed.        (exit 1)

    **The box was not broken, and this was measured rather than assumed.** While that FAIL was on
    the record: `findmnt` reported tmpfs with `fstype=tmpfs`, 512M; `var-lib-jellyfin.mount` was
    `loaded active mounted` with `ActiveEnterTimestamp=Tue 2026-09-22 15:06:51 UTC`,
    `NRestarts=0` and an empty `InactiveEnterTimestamp` (i.e. it had been mounted since boot and
    had never restarted); `/proc/mounts` carried the full
    `tmpfs /var/lib/jellyfin tmpfs rw,nosuid,nodev,relatime,size=524288k,mode=755 0 0` line; and
    the exact command the check runs returned **rc=0 on 6 of 6 attempts**. The mount was correct
    for the entire time the gate was calling it wrong.

    **The mechanism is in two lines.**

        SSH_OPTS=(-o ConnectTimeout=8 -o StrictHostKeyChecking=no -o BatchMode=yes)
        remote() { ssh "${SSH_OPTS[@]}" "root@$1" "$2" 2>/dev/null; }

    `ssh` exits **255** for its own failures — unreachable, refused, auth, or here simply a
    handshake that took longer than `ConnectTimeout=8` — and passes the remote command's status
    through otherwise. `grep -q` that does not match gives 1. So `if remote ...; then ok else bad`
    turns *both* into FAIL, and `2>/dev/null` deletes the one channel that carries the
    explanation. The gate has no way to tell "the mount is missing" from "this particular ssh did
    not answer".

    **The transport is the plausible part, and it is specific to this fleet.** `remote()` opens a
    **fresh connection per check** — there is no `ControlMaster`/`ControlPersist` in `SSH_OPTS` —
    so a fleet run is ~82 full handshakes against a 1 GHz Cortex-A9, each with an 8-second
    deadline. That is the shape you would design if you wanted a rare, load-dependent, one-check
    false failure, and it is exactly what was observed: a fleet run at 82/82 and a single-box run
    minutes later at 40/41. It is *not* systematic — **150 rapid sequential ssh calls were 150/150
    clean** — so this is a rare event, not a persistent fault, and it cannot be reproduced on
    demand. Do not read the failure to reproduce (below) as evidence the defect is not real: the
    code path is unambiguous, and item 32 already fixed the identical collapse in `07` for the
    identical reason.

    **The audit: 14 collapse sites**, 12 positive and 2 negated. The negated pair is the worse
    half and is easy to miss when reading for `if remote`:

        line  81   if ! remote "$CUBOX_IP" true                         reachability gate (deliberate)
        line 130   if remote ... grep -q ' $d tmpfs ' /proc/mounts      root-fs tmpfs loop
        line 140   if remote ... test -s /etc/passwd && ...
        line 147   if remote ... touch /etc/.cubox-write-test && rm ...
        line 160   if remote ... runuser -u nobody -- cat ...
        line 170   if remote ... runuser -u $u -- cat ...               (loop)
        line 307   if remote ... grep -qE 'allow-hotplug|auto' ...
        line 347   if remote ... test -s .../networking.service.d/override.conf
        line 458   if remote ... mountpoint -q /mnt/state
        line 460   if remote ... test -d /mnt/state/etc
        line 471   if remote ... grep -q ' $d tmpfs ' /proc/mounts      jellyfin tmpfs loop (FIRED)
        line 571   if remote ... test -s /lib/firmware/vpu/vpu_fw_imx6q.bin
        line 602   if ! remote "$CUBOX_IP" 'command -v jellyfin ...'    negated
        line 634   if remote ... test -x $ff

    Lines 130 and 471 are the **same loop written twice**, so those two are one fix in a shared
    helper. Line 81 is deliberate and stays as it is: it is the reachability gate, and "I could
    not ask" is precisely what it is asking about. **Line 602 is the one to look at hardest** —
    it is `! remote`, so a 255 makes the *negative* branch fire, which means a dropped connection
    is reported as `ok, Jellyfin is not installed` on a box that has it. **A false pass in a
    negated check is worse than a false failure in a positive one**, and no amount of care about
    the positive sites would have caught it.

    **The fix direction is item 32's, transplanted.** `07` already solved this exact problem with
    a three-valued `worker_state()` (0 running / 1 not running / 2 unknown), retrying on 255
    before believing the worse answer, with each call site treating `2` differently. The same
    shape belongs here:

        rc=0          -> ok
        rc=1          -> the real FAIL, reported as now
        anything else -> retry once; if it is still not 0-or-1, report UNKNOWN and never FAIL

    `05` now carries that helper. Two constraints on it, both load-bearing:

    - **The checks themselves are not to be loosened or removed, and in particular the
      `/var/lib/jellyfin is tmpfs` assertion stays fatal.** It guards the constraint the whole
      architecture exists to satisfy — Jellyfin refuses an NFS data directory outright, and it
      is the constraint whose violation cost the fleet its first crash-looping boot (item 34).
      The bug is that the gate cannot tell *no* from *could not ask*; the remedy is to make it
      able to say "I do not know", not to make it quieter.
    - **UNKNOWN must be visible and must not exit 0.** A run whose checks could not all be
      answered has not passed, and reporting it as a pass is the always-true gate of item 28.
      It should name the checks it could not answer and exit non-zero, distinctly from a real
      content failure.

    The reproduction attempt turned up a **second, different stall — recorded here because it
    happened, not because its cause is settled. It is not.** Two consecutive single-box runs were
    launched to try to catch the false FAIL again. They did not reproduce it. They stopped
    progressing and never returned.

    **Fault 2: a run that stops progressing with `ssh` ESTABLISHED and the box healthy.**
    `ConnectTimeout=8` bounds only the TCP/handshake phase. Once the connection is
    **ESTABLISHED** nothing bounds it: a session that stalls — no data, no FIN, no RST — makes
    `ssh` wait indefinitely, and `set -uo pipefail` has nothing to time out on. The gate simply
    stops, having printed nothing about it and with no way to report. That is the mechanism **if**
    the cause is a stalled connection. Measured:

        ps -o pid,ppid,etime,stat,command
          77598  2:23:02  /bin/bash ./scripts/05-verify-boot.sh cubox-1
          77657  2:22:51  /bin/bash ./scripts/05-verify-boot.sh cubox-1     <- a $( ) subshell
          77658  2:23:11  ssh -o ConnectTimeout=8 ... root@192.0.2.66 \
                             systemctl show -p ExecStop --value networking.service
        netstat -an -p tcp | grep 192.0.2.66.22
          tcp4  0  0  192.0.2.164.51142  192.0.2.66.22  ESTABLISHED     <- 0 bytes queued
        # and the box, while that was stuck:
          ssh root@192.0.2.66 'uptime; systemctl show -p NeedDaemonReload --value networking.service'
           03:55:04 up 12:48,  0 user,  load average: 0.00, 0.00, 0.07
           no
        # the run's last output line, ~2.4 hours earlier:
          [ ok ] ifup@eth0.service has no ExecStop

    **THE CAUSE IS NOT SETTLED, AND THE LIKELIER EXPLANATION IS THAT THE MAC WAS ASLEEP — NOT
    THE SCRIPT.** This was written up as a settled ssh fault first, and that write-up had to be
    retracted the next day, when the same stall recurred and the machine's own sleep log was read:

        pmset -g log | grep -iE "Sleep|Wake"
        2026-09-23 08:09:16 +0300 Sleep      Entering Sleep state due to 'Maintenance Sleep' ... 166 secs
        2026-09-23 08:12:08 +0300 Sleep      Entering Sleep state due to 'Maintenance Sleep' ...  96 secs
        2026-09-23 08:22:21 +0300 Sleep      Entering Sleep state due to 'Maintenance Sleep' ... 1075 secs
        2026-09-23 08:40:18 +0300 Sleep      'Sleep Service Back to Sleep'                      ... 1041 secs
        2026-09-23 08:57:41 +0300 Sleep      'Sleep Service Back to Sleep'                      ...  922 secs
        2026-09-23 09:13:05 +0300 Sleep      'Sleep Service Back to Sleep'                      ...  610 secs
        2026-09-23 09:23:24 +0300 Sleep      'Entering Sleep state due to 'Maintenance Sleep''   ... 983 secs
        (battery, Charge:16%, with 2-9 s DarkWake windows between them)
        2026-09-23 09:39:47 +0300 DarkWake
        2026-09-23 09:42:14 +0300   pid 80002(caffeinate): PreventUserIdleSystemSleep, for 300 secs

    That is **~90 minutes of continuous Sleep/DarkWake cycling**, and the run launched before it
    never advanced. Sleep explains every observation above and needs no ssh fault at all: the
    connection stays ESTABLISHED because nothing closes it, no bytes flow because the machine is
    not running, and the box is answering normally the whole time. The `etime` figures are
    **inflated by the sleep** — a `sleep 600` from the same window was still alive and reporting
    `01:46:34` elapsed, which is impossible for a 600-second sleep unless its timer was suspended.
    That is the tell, and it is worth knowing because it is cheap: **a short `sleep` showing a long
    `etime` means the machine slept, and every elapsed time on the box is then unreliable.**

    **THE WATCHDOG DOES NOT COVER THIS CASE, AND THE CLEANEST MEASUREMENT OF THAT IS THE
    WATCHDOG ITSELF FAILING TO FIRE.** The next attempt wrapped the whole gate in a 300-second
    `kill` watchdog:

        ( sleep 300; kill -TERM "$p"; echo "*** KILLED after 300s ***" ) &
        ...
        echo "exit=$rc  elapsed=$((end-start))s"
          exit=143  elapsed=5884s        <- a 300-second cap, enforced after 98 minutes
        ...
          [ ok ] systemd-logind is active        <- and the run had progressed the whole time
          [ ok ] logrotate.timer is masked
        *** KILLED after 300s ***

    A `sleep 300` that took **5884 seconds** to expire is not a slow box, a slow script, or a
    stalled connection — it is a timer that was suspended because the machine was not running.
    The same run also reached `systemd units`, well past the section that had appeared frozen, so
    **nothing was ever stuck**: it was advancing only during the machine's brief awake windows and
    reporting nothing in between. Two things follow, and the second is the general one:

    - `REMOTE_MAX` is enforced by `sleep "$REMOTE_MAX"`, so a stall of this kind simply makes the
      deadline later in wall-clock terms, exactly as above. `ServerAliveInterval` does not cover
      it either: the peer is not failing to answer, it is not being **asked**. **The only thing
      that bounds a machine sleep is not sleeping.**
    - **Wrapping the gate in `caffeinate -i` is not sufficient on this Mac either**, and expecting
      it to be is how the 5884-second run was launched in the first place. It was on battery at
      16% and cycled through `Maintenance Sleep` regardless — the assertion the log does show is
      `PreventUserIdleSystemSleep`, which is not the same thing as a guarantee. Treat any
      long fleet operation from this laptop as unreliable while it is on battery, and treat a
      missing or late result as "the machine slept", not as a fault on the box, until `pmset -g
      log` says otherwise.

    What survives as a real fault is the **shape**, and it is worth keeping for that reason: the
    gate had a handshake deadline and no session deadline, and a genuinely stalled connection
    would still hang it. Bounding that is correct hardening. But the specific incident must not be
    cited as the measurement that proved it, because a machine sleep was never excluded and fits
    the evidence better. This is item 26's rule turned on this file's own newest entry: the
    observation was real, the inference from it was not.

    **The box was healthy while the session was stalled**, and the two are only distinguishable by
    asking the box directly. Note which command it stuck on: it is one of the two **value-reads**
    (`why="$(remote ...)"`), which fail *silently* under this fault — a hung substitution produces
    no output, so the check reads it as an empty `ExecStop` and reports `ok, no ExecStop` for a
    unit that has one. A hang on a *test* at least stops the run; a hang on a *value read* is both
    a hang and a lie. Both are now bounded and rc-checked.

    The fix is a **client-side deadline**, because the two server-side guards do not cover it:

        SSH_OPTS=(... -o ServerAliveInterval=5 -o ServerAliveCountMax=3)
        REMOTE_MAX="${REMOTE_MAX:-30}"

    `ServerAliveInterval` is cheap and catches a **server that has stopped answering** — but it
    does **not** catch a remote command that never returns while sshd keeps answering keepalives,
    which is a different situation and a real one. So `remote()` also runs `ssh` in the background
    under a watchdog subshell that `kill -TERM`s it after `REMOTE_MAX` (macOS ships neither
    `timeout` nor `gtimeout`, so there is no external tool to reach for). Two details are
    load-bearing:

    - **A watchdog kill must be reported as 255, not as the command's status.** SIGTERM gives ssh
      **143** (128+15), which is a non-zero status and would read as *the box answered no* — i.e.
      as a content failure. `remote()` maps 143 → 255 so the watchdog's verdict is "could not
      ask", which the three-valued caller then reports as UNKNOWN.
    - **`wait "$pid" 2>/dev/null` is not decoration.** When the watchdog fires, bash prints its
      own `Terminated: 15 ssh ...` job notice, which reads exactly like the script failing.
      Verified that the redirect suppresses the notice *and* leaves the status intact.

    One cosmetic wart, recorded so it is not re-diagnosed as a leak: `kill -TERM "$wd"` kills the
    **watchdog subshell but not its `sleep` child**, so every `remote()` call whose ssh returned
    promptly leaves one orphaned `sleep 30` reparented to pid 1. A full 41-check run transiently
    holds up to ~41 of them; each self-expires at its 30 s mark and none of them can fire a `kill`
    (the statement that would is in the subshell that was just killed). Harmless, and not worth a
    fix that would make a load-bearing helper harder to read.

    Verified against a mock `ssh` on `PATH` covering four answers, with `REMOTE_MAX=3`: `ok → 0`,
    `no → 1` (a real FAIL — the regression guard), `255 → 2`, and **`hang → 2 in 6 s`** (two
    attempts, watchdog each time) reported as `[????]` with `FAILURES=0`. The reporting shapes
    were verified too: 0 → `[ ok ]`, 1 → `[FAIL]`, 2 → `[????]` with `UNKNOWNS=1, FAILURES=0`,
    and all of it under this Mac's bash 3.2.57.

    **A live end-to-end run against the box HAS now been recorded, and an earlier revision of
    this item said it had not.** The first two live attempts were the two runs that stalled
    (above), and the `41/41` that was written here came from the pre-change run's shape rather
    than from a post-change measurement — that part of the retraction stands. What replaced it is
    a complete run on cubox-1, `exit=1 elapsed=13191s`, `Summary: 40/41 checks passed`, and it is
    in `/tmp/verify-c1c.txt` (78 lines, written 2026-09-23 15:54:37 — i.e. after this item was
    applied and before item 47's clock fix). Its shape is the point: **exactly one `[FAIL]` and
    zero `[????]`**, so the three-valued helper neither swallowed a real failure nor invented an
    unknown, and all 40 passing checks were really answered. The single FAIL was the clock check,
    which was itself wrong — see item 47. That is the case a mock cannot produce, and it is why
    this is now a measurement rather than owed.

    **Both faults share one root cause and it is worth naming: this gate had no way to represent
    "I could not find out".** One ssh exit code had to carry three different meanings — *yes*, *no*,
    and *no answer* — and it could only carry two, so the third was silently folded into whichever
    branch was nearest. That is Fault 1 exactly, and it is settled. Fault 2's stall is *not* the
    same fault and should not be filed under this heading: it is a run that stopped returning, and
    its cause is the machine sleeping rather than any missing value. Only Fault 1's remedy is
    justified by Fault 1's evidence; the three-valued helper is what the false FAIL needed, and
    the watchdog is separately-defensible hardening that the stall did not actually prove.

    **The transferable rule is the file's oldest one, now in its tenth distinct form: before
    believing a check, prove it can express the question.** Here the artifact was correct, the
    check was correct, and only the *transport* could lie — and the lie is one-directional in the
    positive sites (false FAIL) and the other way in the negated ones (false PASS). When a gate
    is built on `ssh`, ask which of those two directions its failure mode points, whether the code
    can tell "no" from "no answer", and — the question this item did not ask the first time —
    **whether it can return at all.** `ssh`'s 255 is the tell; `ConnectTimeout` is not a
    deadline.

    **And a fourth source of lies that is not in the code at all: the machine running the gate.**
    Every timing this project records is produced by a laptop that sleeps, and a sleeping laptop
    makes a working box look like a hung one, inflates every `etime` and every `ps` reading, and
    pauses the very watchdog that was added to bound the problem. Before diagnosing any stall or
    any timing anomaly, check `pmset -g log` — this cost a wrong root cause written into this file,
    which is the expensive version of the mistake. The general form: **a measurement's environment
    is part of the instrument**, and this file has spent ten items learning that a check can fail
    to express the question without ever asking whether the machine was in a position to ask it.

    **The size of that effect, measured (2026-09-23).** The gate does roughly **40 seconds of real
    work** — 41 checks, each one ssh round-trip. Across three live attempts on this Mac it consumed
    about **2 hours of wall clock**, and every second of the difference is machine sleep. The third
    attempt had `caffeinate -i` assertions *held the entire time* and still went through Sleep
    cycles at 13% battery:

        pid 81533(caffeinate): 01:08:38 PreventUserIdleSystemSleep named: "caffeinate command-line tool"
        2026-09-23 13:05:49 Sleep  Entering Sleep state due to 'Maintenance Sleep' ... 986 secs
        2026-09-23 14:28:59 DarkWake from Deep Idle ... Using BATT (Charge:13%)

    So **`caffeinate -i` does not prevent `Maintenance Sleep` on this Mac on battery** — the
    assertion is held and the sleep happens anyway, which is also why the 900 s cap on that attempt
    (`caffeinate -i sleep 900`) had still not fired after 68 minutes. Do not reach for `caffeinate`
    and consider the problem solved; the only reliable fix is **AC power**.

    What that attempt did produce is still worth recording, and it is recorded as partial on
    purpose: **43 lines, every check `[ ok ]`, zero `[FAIL]`, zero `[????]`** — including both
    `ExecStop` value-reads (`ifup@eth0.service`, `networking.service`) that are the exact calls the
    original stall was reported against, and `systemd-timesyncd is active`, which is item 36's fix
    confirmed on a live box. It did not reach a `Summary:` line — but the run that did is the
    40/41 recorded above, which is complete and needs no caveat.

    **`REMOTE_MAX` is not a deadline, and that is now a measurement rather than an inference
    (2026-09-23).** 40 sequential `remote()` calls took **21514.2 s — six hours** — with a worst
    single call of **3288.43 s**, against a `REMOTE_MAX` of 30. One call returned 255. Every one
    of the 40 exceeded 30 s, so the watchdog fired on all of them and none of them was cut short:
    the `sleep 30` that enforces the deadline is suspended along with the machine, exactly as the
    `sleep 600`/`01:46:34` case above shows. The per-call `rc=0 out=[]` rows from that run are
    **not** interpreted — the harness was inline and is not on disk, so what it was reading
    cannot be reconstructed; the wall-clock totals do not depend on that and are unambiguous.
    The consequence for the gate is the one already stated: a client-side deadline is correct
    hardening, but **the only thing that bounds a machine sleep is not sleeping.**

47. **`05-verify-boot.sh` reported `[FAIL] clock is out by 0h` against a box whose clock was
    correct to within one second. Two clocks sampled at instants up to an hour apart, plus integer
    division, produced a confident false FAIL — and the mirror of it was a false PASS in the same
    block. This is the twelfth member of the false-check family (items 8, 26, 28, 29, 32, 35, 37,
    40, 42, 43, 46) and the second found in this gate.**

    Observed on cubox-1 (2026-09-23), in the complete 40/41 run that item 46 now records:

        [ ok ] systemd-timesyncd is active
        [FAIL] clock is out by 0h -- the box reads Wed Sep 23 11:28:24 UTC 2026

    **`0h` was the tell, and it was the only tell.** The block computed the magnitude as
    `$(( skew / 3600 ))`, so any skew from 301 s to 3599 s renders as **`0h`** — the check could
    not express the size of the error it was reporting. The actual skew was **1575 s**, and every
    second of it was the Mac's sleep, not the box.

    **Three independent instruments agree, and none of them needed a reboot.**

    - **The box's own journal dates every ssh round-trip the gate made.** `journalctl -b | grep
      "Accepted publickey"` on cubox-1 shows the epoch probe's login at `11:02:09 UTC` and the
      `date -u` from the FAIL message at `11:28:24 UTC` — a gap of **1575 s (26.2 min)** with
      nothing in between. The FAIL message is self-refuting: it prints the two instants it is
      comparing.
    - **The Mac's sleep log covers exactly that window.** `pmset -g log` for 2026-09-23 reads
      `14:02:05 DarkWake` → `14:02:07 Sleep` → `14:18:35 Maintenance Sleep ... 580 secs` →
      `14:28:15 DarkWake`.
    - **The arithmetic closes it**: `1575 / 3600 = 0`.

    **The timezone nearly hid the corroboration, and the trap is cheap to state.** The box logs
    **UTC**; the Mac logs **`+0300`**. Box `11:02:09 → 11:28:24` *is* Mac-local `14:02 → 14:28`.
    A first `pmset` grep written against local hours `(0[89]|1[0-2]):` returned nothing, which
    reads as "the Mac did not sleep" — the opposite of the truth. **Convert before concluding that
    a corroborating instrument disagrees.** This is the same class as item 13: the cheap
    observation admits two readings, so check the other end.

    **The mechanism, in the old two-line form.**

        box_epoch="$(remote "$CUBOX_IP" 'date +%s')"          # returns when ssh returns
        ...
        local skew=$(( $(date +%s) - box_epoch ))             # a SEPARATE evaluation

    `remote()` returns when ssh returns. After a Maintenance Sleep that is up to an hour later,
    while the box answered immediately — so `$(date +%s)` on the Mac side is sampled long after
    the value it is subtracted from. The "skew" measures the Mac's sleep. It is item 46's machine-
    sleep problem wearing a new costume, and it is worth separating from it: item 46 is about a
    run that fails to *return*, this is about a run that returns and then **compares two clocks it
    sampled at different times.**

    **The mirror-image fault was in the same block and is worse, because it passed.** The
    `rc != 0` branch said "clock state UNKNOWN" in words but called `info()`, which increments
    nothing — so a probe that could not be answered at all left the gate on track to **exit 0**
    with the clock never read. That is item 28's always-true gate with the sign flipped. The
    three-valued convention is the fix, and it is the same one item 46 established: an
    unanswerable check is `unknown()`, it is visible as `[????]`, and the run exits non-zero.

    **Fixed in `scripts/05-verify-boot.sh`.** The replacement does four things, each answering one
    of the faults above:

    - **Both box values come from ONE round-trip** — `date +%s; date -u` in a single ssh — so the
      printed human time is guaranteed to be the instant that was measured. The old form fetched
      `date -u` in a *second* ssh, which a sleep could push arbitrarily far from the epoch it was
      being compared against. (The two lines are split on the first newline: `${box_out%%\n'*}` and
      the `${box_out#*\n'}` complement.)
    - **The Mac samples the clock immediately before and immediately after that one ssh**, and
      **if the two differ by more than 60 s the check reports `unknown`, not `bad`** — "could not
      be compared, the probe spanned Ns (the Mac slept); re-run on AC power". A suspended laptop
      and a box with a wrong clock are indistinguishable from here, which is exactly the three-
      valued case.
    - **The magnitude is printed in seconds and minutes**, never integer-divided into `h`. `301 s`
      and `3599 s` no longer both render as `0h`.
    - **An unreadable clock is `unknown()`**, so the gate can no longer exit 0 having never read
      the clock.

    The stale explanatory text went with it. The old `[info]` lines — "no RTC and no synced NTP:
    every boot restarts the clock from the rootfs build time. This is the /var/lib/systemd mount,
    not NTP." — printed two lines *below* `[ ok ] systemd-timesyncd is active`, so the gate
    contradicted itself, and the text predates item 36's fix. A wrong clock now means the
    `/var/lib/systemd` tmpfs failed, which is what the new text says.

    **Verified in both directions, on mocks and live.** Eleven mock scenarios with a **file-backed**
    date counter — healthy→`ok`; 600 s→FAIL `600s (10 min)`; 1575 s→FAIL `1575s (26 min)`; **the
    measured case (box delay 4 s, Mac gap 1575 s, box correct)→UNKNOWN, not FAIL**; worst case
    (slept before connecting)→UNKNOWN; exactly 300 s→`ok`; 301 s→FAIL `301s (5 min)`; −450 s→FAIL
    `450s (7 min)`; a 90 s straddle→UNKNOWN; `rc=255`→UNKNOWN counted; empty output at `rc=0`→
    UNKNOWN counted. Live, through the real `remote()` with its real 30 s watchdog and the real
    143→255 mapping, on both boxes:

        ===== 192.0.2.66
          raw output of 'date +%s; date -u' on 192.0.2.66:
            | 1790175598
            | Wed Sep 23 14:59:59 UTC 2026
          [ ok ] clock agrees with the Mac to within 0s
          => checks=1 failures=0 unknowns=0
        ===== 192.0.2.67
          raw output of 'date +%s; date -u' on 192.0.2.67:
            | 1790175658
            | Wed Sep 23 15:00:58 UTC 2026
          [ ok ] clock agrees with the Mac to within 0s
          => checks=1 failures=0 unknowns=0

    One ssh returning **two clean, mutually consistent lines** is the part mocks cannot reach: the
    epoch and the human form agree to the second, which is what the single-round-trip rewrite was
    for.

    **A mock harness of this project's own making was wrong in the usual way first.** The first
    version counted `date` invocations with `DATE_CALL=$((DATE_CALL+1))` inside `$( )` — a subshell
    — so the increment never reached the parent, both `date +%s` calls returned the same value, and
    every "gap" measured 0. Scenario 4 passed for a reason unrelated to the code. The fix was a
    file-backed counter. **Before believing a check, prove it can express the question** — including
    when the check is the harness you wrote to validate the check.

    **Not a fleet fault, and do not go looking for one.** The box's clock has been correct
    throughout; the fleet has an active `systemd-timesyncd` (item 36) and syncs within seconds of
    `/var/lib/systemd` becoming writable. Nothing was wrong on either CuBox, and the only thing this
    item retracts is a verdict printed by the Mac.

    **What was still owed here is now PAID, 2026-09-24.** The complete post-item-47 gate run was
    recorded and it reports

        Summary: 86/86 checks passed
          cubox-1 (192.0.2.66): UP
          cubox-2 (192.0.2.67): UP
        All checks passed.
        exit=0

    split **45 on cubox-1 / 41 on cubox-2**, with **zero `[FAIL]` and zero `[????]`**. That is the
    case the mocks could not produce and the one this item was waiting on: the three-valued helper
    neither swallowed a real failure nor invented an unknown, all 86 checks were actually answered,
    and it ran on AC power as item 46 requires. Note the two earlier live attempts stalled and were
    machine sleep, not the box — see the caveat below.

    **Superseded in one respect, 2026-09-24: 41 is no longer the target count and it is no longer
    the same on both boxes.** 41 was the measured base *before* the offline-transcode block of
    item 62 existed, and that block is gated on whether a box is enrolled — so it contributes
    **4** checks on an enrolled box, **3** within the first 15 minutes of a boot (the start-time
    arm legitimately has no verdict yet), and **0** on a box with no worker. The run owed above was
    therefore a **45 / 41** pair (86 fleet-wide) rather than a flat 82 — and item 62's arm census
    predicted that pair exactly, arm for arm, which the run above then confirmed. The totals are
    now **measured, not derived**; the sentence here previously said the opposite, and it is
    corrected rather than left standing because it was a claim about an outstanding measurement
    (item 57). The historical figures elsewhere in this file are dated measurements and are
    deliberately left as written. `README.md` and `docs/07` carry the same correction.

    One more measured fact from that run, because it closes a question this item left open:
    **cubox-2 contributed 0 transcode checks and said so in words** — `not enrolled -- no
    /etc/cubox-transcode/worker.sh, so no worker is expected here. Phase A delivers it through the
    per-device state export.` That is the intended `info` path, not a silent skip, and it is what
    makes the per-box counts differ by design rather than by accident.

48. **`curl`'s TFTP client understates this server by roughly 12x, and reading the TFTP phase off
    it inflated the boot's cost from 11 seconds to 74 and nearly reflashed both SD cards to fix a
    problem that did not exist.** The instrument measured itself. This is item 8's family — *the
    tool is not the one the command implies* — one layer over: item 8 is BusyBox on the NAS, item
    44's trap 1 is bsdtar on the Mac, and this is curl's TFTP client standing in for a uBoot that
    is the only real client this server ever has.

    **The two measurements, same server, same files, same block size** (cubox-1, 2026-09-23):

        curl tftp://192.0.2.60/zImage, 1468-byte blocks   ->    332.0 KB/s
        uBoot, zImage, from a serial capture               ->    840.8 KiB/s
        uBoot, initrd.img, same capture                    ->      3.9 MiB/s

    The uBoot figures come from the boot's own TFTP progress output, which is the client that
    matters. The whole boot-time transfer of 25,033,902 bytes — `zImage` + DTB + `initrd.img` —
    takes **11.32 s**, not the ~74 s the curl baseline implied. The 74 s figure had already been
    turned into a task proposing a uBoot rebuild with `CONFIG_IP_DEFRAG=y` plus
    `setenv tftpblocksize 8192`; that task is now recorded as **do not do this**.

    **The documented `tftpblocksize` trap is real and still not worth paying for.**
    `sanitize_tftp_block_size_option()` in `net/tftp.c` caps TFTPGET at `max_defrag - 32` only when
    `CONFIG_IP_DEFRAG` is enabled, and otherwise at a hard **1468**. `CONFIG_IP_DEFRAG` is absent
    from the built `.config`, so `setenv tftpblocksize 8192` prints
    `Capping tftp block size option to 1468 (was 8192)` and changes nothing. Enabling it means a
    uBoot rebuild and a re-flash of every card in the field, to speed up a phase that costs 11
    seconds and whose largest component is a 5-second stall a bigger block size would not address
    anyway. Leave it.

    **The residual, recorded rather than fixed: the *first* fetch stalls ~5.2 s before its first
    data block.** From the capture, `zImage`'s RRQ is at t=11.196 and the first `#` at t=16.411;
    the DTB then fetches in 15 ms and the initrd's RRQ-to-first-block gap is 0.39 s. Once moving,
    `zImage` runs at 4.94 MB/s against the initrd's 4.02 MB/s, so this is start-up and not
    throughput. Candidates — ARP resolution, a switch port still settling after autoneg completed
    at t=11.079, or a lost first RRQ and retry — are **not isolated**, so nothing is concluded
    from them. It is ~5 s of a 54 s boot.

    **How to measure this class of thing, which is the transferable part.** The authority is the
    serial capture of a real boot: it costs one reboot and reports what the real client achieved.
    There is no way to make a Mac-resident TFTP client impersonate uBoot's timing faithfully
    enough to be trusted, and the attempt produced a 12x error. Two practical notes: the capture
    is read as a file, so **use `/usr/bin/grep`** — this harness's `grep` is a shell function that
    silently returned nothing at all, not even a count, against a 73 KB log whose content
    demonstrably matched, which is item 8's failure shape again, this time in the shell rather than
    on the NAS; and `/tmp` is tmpfs (item 24), so a capture parked there is gone at the next
    reboot.

    **The general rule is item 46's, and this is its second instance: a measurement's environment
    is part of the instrument.** Item 46 found it in the laptop that sleeps; this item finds it in
    the client that is not uBoot. Before quoting a number, ask what produced it and whether that
    thing is capable of producing the number you think you read — and when the number is about to
    justify a change to hardware that must be physically re-flashed to undo, get it from the real
    client first.

49. **The offline (batch) transcode pipeline works on real library content at 0.327x, and VPU
    *decode* is unusable for it — but not for any of the three reasons the docs imply. The
    isolation ruled out interlacing, the container, and a broken decoder, and it left three
    variables confounded. This item also retires the four dangling "item 66" references, which
    pointed at a CLAUDE.md item that has never existed.**

    Measured 2026-09-23 by `scripts/10-probe-offline-transcode.sh` (new, in this repo) on
    cubox-1 and cubox-2, against real 1080i25 h264 Main L4.0 DVB library content
    (`field_order=tt`, mp2 audio, 3658 kb/s, 2100 s per episode). This is the measurement the
    fleet's forward role rests on, and it is the first successful *batch* run any document here
    records — item 41's numbers were a reproduction of Jellyfin's own live command, not a batch.

    **Arm 1, the design's premise, is proven.** Software decode + `yadif=0:-1:0` + VPU
    `h264_v4l2m2m` encode, from t=0 with no seek, 60 s of source:

        rc=0  wall=185s  frames=1462
        bench: utime=621.465s stime=6.644s rtime=183.412s
        bench: maxrss=127484KiB
        output: 56249253 bytes, bitrate 7504.9 kbits/s
        ffprobe: codec_name=h264 width=1920 height=1080 field_order=progressive

    **0.327x realtime**, 628 CPU-seconds (3.4 of 4 cores), 127 MB peak RSS, and — the part that
    matters — an output whose `field_order` is **progressive**, i.e. genuinely direct-playable.
    That reproduces item 41's 0.30x for the same work in a batch shape, which is the
    corroboration worth having: two different harnesses, same number.

    Capacity arithmetic, so nobody re-derives it: 0.327x means a 2100 s episode takes ~107 min
    of wall clock, and a box yields **24 h x 0.327 = ~7.8 h of video per day** (~13 episodes);
    the fleet, ~27/day. This is a background migration measured in weeks, not hours — which is
    fine, and is why nothing about it is on the live playback path.

    **Arm 2 — VPU decode + yadif + VPU encode, the only difference being the decoder — did not
    finish.** `rc=137`, killed at the 900 s cap, `frames=none`, **no artifact produced**, and
    15668 `coda 2040000.vpu: decode failed` kernel lines at ~17/s. Two things follow
    immediately. First, **software decode is the design's decode path**; the VPU does the
    encode, which is what the fleet exists for. Second, this is **not seek-specific** — item 41's
    variants E and F failed at a seek offset and #66 filed the fault as "hangs at some seek
    offsets", but this run starts at t=0 and never seeks, and fails identically. The item-66
    framing is wrong in its scope.

    **What the isolation then ruled out, which is the more useful half.** Three cheap tests, all
    on cubox-2, killed the three obvious explanations:

    | Test | Input | VPU decode result |
    |---|---|---|
    | control | **progressive** synthetic h264, MP4, t=0 | rc=0, 500 frames, **2.07x**, 0.8 CPU-s |
    | T2 | **interlaced** synthetic h264 (`-flags +ilme+ildct`), MP4 | rc=0, rtime 12.4 s |
    | T1 | real 1080i TS remuxed `-c copy` to MP4, from `-ss 600` | rc=0, rtime 24.6 s for 40 s (**~1.6x**), 1.6 CPU-s |
    | T3 | real 1080i TS remuxed `-c copy` to MP4, from **t=0** | rc=137, 430 frames in 180 s, **0.0952x** |
    | T4 | real 1080i TS remuxed `-c copy` to **TS**, from **t=0** | rc=137, **identical to the digit** |

    - **Interlacing is not the discriminator.** T2 is a genuinely interlaced bitstream
      (`field_order=tt`) and the VPU decodes it without complaint. The hypothesis that CODA960
      chokes on PAFF/MBAFF — which is what this whole library is, and was the first guess here —
      is **disproved**.
    - **The container is not the discriminator.** T3 and T4 are the same content, the same start
      point, the same `-c copy`, differing only in the muxer, and they report *identical* results
      to the digit (`frame=430 fps=2.4 time=00:00:17.04 speed=0.0952x`, rc=137 both). A
      container difference cannot produce bit-identical progress output. This also disposes of
      the "v4l2m2m needs avcC extradata and TS has none" theory, which was the second guess and
      which T3 was written to test.
    - **The VPU decoder is not broken.** cubox-2 logged **zero** `coda ... decode failed` lines
      across T3 and T4 while producing frames, against cubox-1's 15668 during arm 2. So the
      decoder errors are a property of *that* run, not of the hardware.
    - **T1 is the outlier and the lead.** Identical content, decoded at ~1.6x and 1.6 CPU-s, from
      a remux taken at a 600 s input seek. From t=0, the same path is **17x slower**.

    **The mechanism is NOT isolated, and the confounds are worth stating so nobody re-derives
    them wrongly.** Three variables moved across these six runs and only two of them were ever
    controlled:

    - **Content position.** t=0 versus a 600 s seek. A DVB transport stream's first packets
      precede the first IDR (noted elsewhere in this file as normal), so a t=0 start is a dirty
      start; `-ss 600` is a clean one. This is the strongest candidate and is **not** confirmed.
    - **The VPU encoder in the same filter graph.** arm 2 is decode + yadif + encode in one
      process; T3 and T4 are decode-only to `-f null`. Item 39 measured two VPU contexts as fine
      across *two* streams, but a single process holding a decoder *and* an encoder is a shape
      that table did not cover.
    - **The box.** arm 2 ran on cubox-1, every isolation test on cubox-2 — and cubox-1 is the
      box with a prior history of this exact flood (item 40's 1926 lines). Nothing here
      distinguishes "cubox-1 is degraded" from "that graph shape fails".

    A clean answer needs a 2x2x2 and is filed as task #66. **Do not derive a fix from any of the
    three candidates above.** What is measured is the scoping, and the scoping says the fault is
    neither interlacing nor the container nor the hardware.

    **Item 40's hardening was re-proved here under an 8x larger flood, and that is a real
    result, not a footnote.** After arm 2, on cubox-1:

        dmesg  | grep -c 'Initialized CODA960'  ->  0     (evicted; ring is 3854 lines, 1927 of them decode failures)
        journalctl -b -k | grep -c 'Initialized CODA960'  ->  1
        test -s /lib/firmware/vpu/vpu_fw_imx6q.bin  ->  yes
        grep -l coda /sys/class/video4linux/*/name | wc -l  ->  4

    Item 40 was written against a 1926-line flood and its mitigation was the `journalctl -b -k`
    union plus a log-independent firmware-blob test. **Without those two, `05-verify-boot.sh`
    would have reported FAIL on a box whose VPU is working perfectly** — the boot init line is
    simply gone from the ring buffer. 15668 lines is 8x the flood that motivated the fix and the
    fix held. Note the arithmetic trap for anyone re-measuring: `dmesg` still shows **1927**
    decode failures, so "the flood is small" and "the flood is old" are not the same question.

    **The dangling "item 66" references are retired.** Six occurrences, across item 39 (twice),
    item 40 (twice) and item 41 (twice), cited "item 66" for this fault — but this file's
    numbered items end at 48, and #66 is a *task* number that was written into prose as if it
    were an item. All six now point here, and the two that named the seek offset as the
    confound were corrected rather than merely repointed, because item 49 measured the failure
    from t=0.

    **The transferable rule, and it is item 26's for the eleventh time: before believing a
    mechanism, prove the test can separate it from its neighbours.** Two confident hypotheses —
    interlacing, then the container — were each written down and each was disproved by one cheap
    run. The thing that actually advanced the question was T3 and T4 producing *identical*
    output, because identical results from a changed variable are proof the variable is inert,
    and that is a stronger signal than any single success.

50. **The offline worker's probe ran the WHOLE FILE because its duration argument sized the
    watchdog and not the content — and the duration window it was then graded against is
    unsatisfiable by any correct artifact longer than the segment. This is the first member of
    the false-check family that is wrong by construction rather than conditionally: not a check
    that *can* fail to express the question, but one that *cannot* express it.**

    Found on 2026-09-23 while reading the command `--probe-run` actually builds, before running
    it — which is the only reason it cost minutes instead of an hour and a half. The plan's own
    contract for step 3 was explicit: *"transcodes a bounded segment (60 s, ...) ... in about
    three minutes. This is the acceptance test."* The code could not meet it.

    **Two different things were spelled `dur`.** `run_transcode` and `run_copy` took a duration
    argument and used it only to size `timeout -s KILL`:

        cap=$(( secs * 6 + 300 ))          # transcode: 0.327x means ~3.06x dur, 6x gives headroom
        cap=$(( secs * 2 + 300 ))          # copy: floor 600
        timeout -s KILL "$cap" "$FF" ... -i "$src" ... -f mp4 ... "$tmp"

    Nothing bounded the **content**. `probe_run` passed `CAP_SEG` (60) as that duration, so the
    probe built a 660-second watchdog around an unbounded encode of whatever file it had picked
    — and the file it picked, by the plan's own shortest-first ordering and the recency filter,
    was the **3h15m movie**. ffmpeg then did exactly what it was asked: transcoded the whole
    thing, was SIGKILLed at the cap, and `verify_artifact` reported

        verify: KILLED at the cap (rc=137)          ->  probe: FAIL

    against a pipeline that was working perfectly. That is item 41's lesson in a new costume —
    the *absence* of a result is the signature of items 49 and 52, not a low frame count — and it
    would have been read as a VPU fault on real content.

    **The harder half is that the grading window was unreachable even if ffmpeg had finished.**
    `verify_artifact` compares the artifact's duration against `[0.95, 1.05]` **of the same
    segment length it is passed**, i.e. 57–63 s. A complete three-hour artifact can never land
    inside that window. So the check had no passing outcome for any source longer than the
    segment: it was a **FAIL generator**, and every run of it would have burned the full cap and
    then reported a fault. The always-FALSE gate is the mirror of item 28's always-true one and
    is worse in a specific way worth naming — an always-true gate wastes trust, an always-false
    one wastes *work*, because the only way to reach its verdict is to run the whole job first.

    **The fix keeps the two meanings apart, and the job path deliberately does not opt in.** An
    optional final argument `tlim` emits `-t "$tlim"` as an **output** option; `dur` continues to
    size only the watchdog:

        run_transcode() { local src="$1" tmp="$2" dur="$3" logf="$4" br="$5" tlim="${6:-}" cap secs
            local lim=()
            ...
            case "$tlim" in ''|*[!0-9]*) ;; *) lim=(-t "$tlim") ;; esac
            timeout -s KILL "$cap" "$FF" ... "${lim[@]}" -f mp4 -movflags +faststart "$tmp"

    `probe_run` now passes `"$CAP_SEG"` **twice** — once as the watchdog, once as the content
    bound. **The job path must not pass it at all**, and that is the trap in the fix rather than
    a detail: `-t <source duration>` would truncate the artifact whenever `ffprobe` under-reports
    the source by a fraction, and `verify_artifact`'s whole `[0.95, 1.05]` window exists to catch
    exactly that class of loss. A bound that is *inferred* from a probed value defeats the check
    that guards the probe, so it has to be asked for explicitly.

    The array form was chosen over `${tlim:+-t "$tlim"}` deliberately — partly because the
    `${var:+word}` spelling is item 25 and item 40's documented apostrophe hazard, and partly
    because an empty array expands to nothing under `set -u` on this box's bash 5.2, which is a
    property to rely on only where it has been checked.

    The dead `src_duration` probe went with it: it was a full `ffprobe` pass over the 3h15m movie
    for a value nothing read, and its presence is what implied the segment was bounded by the
    source. Removing it is what makes the remaining `-t` the only bound in the function.

    **Verified live on cubox-1 (2026-09-23), which is also the acceptance test the plan asked
    for.** The real command line now carries `-t 60 -f mp4 -movflags +faststart`, and the probe:

        18:36:11  probe: Elokuva_ 007 No Time to Die (16)/...2026-09-17_22-05.ts  (first 60s of source)
        18:36:11  probe: shard check -- this box OWNS this file
        18:36:13  probe: yadif + VPU @ 6121k
        18:39:37    bench: maxrss=126420KiB
        18:39:38    frames=1476
        18:39:39    verify: ok -- 45.9 MiB, duration 1000/1000 of source, audio=2
        18:39:39  probe: PASS -- pipeline sound on this box (compared against the 60s segment)
        18:39:39  probe: artifact deleted (never renamed).

    206 s for a 60 s segment is **0.291x**; the excess over item 49's 0.327x is the `+faststart`
    second pass over the file, which is a known and priced cost. Peak RSS 126420 KiB against item
    49's measured 127 MB, and a duration ratio of exactly 1000/1000 — so the window the old code
    could never satisfy is now satisfied exactly. Nothing was renamed into the library and no
    `.part` or `.probe` file was left in the output tree.

    **One live measurement that is a negative result and is worth recording as one.** The box
    showed `dmesg | grep -c 'decode failed'` = **1927**, which is item 49's number and looks like
    the flood recurring. It is entirely stale, and proving that is two commands rather than an
    assumption: the probe ran 18:36–18:39 and

        journalctl -b -k --since "2026-09-23 18:36:00" --until "2026-09-23 18:40:00" \
            | grep -c "decode failed"      ->  0
        dmesg -T | head -1                 ->  [Wed Sep 23 16:53:42 2026]   (the ring's oldest line)

    Every one of the 1927 predates the probe window. Item 49's warning that "the flood is small"
    and "the flood is old" are different questions needs this recipe attached to it, because a
    cumulative counter with no timestamp is the shape that makes a healthy box look like a
    failing one — and a successful probe adds nothing to it.

    **The transferable rule: for every bound, ask what it bounds — the ask or the watchdog.**
    `dur`, `seg`, `-t`, `timeout`, a `-mmin` window and a `sleep` all read as "how much", and they
    do not bound the same thing; two of them in one function is a defect that only shows up on
    input larger than the segment. The corollary is sharper and costlier here: **before trusting
    a check that compares an artifact against a limit, prove a correct artifact can land inside
    the window.** A window nothing can satisfy is not a strict check, it is a guaranteed failure
    that reports — and it will be believed, because it is the check the project wrote on purpose.

51. **A `find -printf '%s %P'` record split by DEFAULT-FS awk silently truncates every path
    containing a space — and the truncation is a *data corruption*, not a display bug, because
    the mangled key still looks exactly like a path. This is the false-check family's thirteenth
    member (items 8, 26, 28, 29, 32, 35, 37, 40, 42, 43, 46, 47) and its first *parser* variant:
    every earlier member was a check that could not express the question, and this is a check
    that was never *asked* the right one because its input had already been mangled upstream.**

    Found on the first real run of `scripts/11-transcode-verify.sh` (2026-09-23, cubox-1). The
    tool reported three orphans with impossible names:

        -- outputs with no source (3)
          Elokuva_
              no source for this output
          Futurama/Futurama
              no source for this output

    Neither path exists. The real entries are
    `Elokuva_ 007 - Elä ja anna toisten kuolla (16)/…_2026-06-30_18-00-2.mp4` and
    `Futurama/Futurama S01E01.mp4`. **The truncated key reads as a plausible relative path** —
    a directory, even — which is the whole reason this is worth a numbered item: nothing about
    the output says "I lost the rest of that string".

    **The defect, and it was three stages agreeing on the wrong key.** The output listing is
    collected on the box as `<size> <relpath>` (`walk.sh`'s `-printf '%s %P\n'`), piped into
    `$T/out`, and then reduced to one rel → largest size:

        $SORT -k2,2 -k1,1n "$T/out" \
            | $AWK '{ if ($2 != "") s[$2] = $1 } END { for (r in s) print s[r], r }' \
            | $SORT -k2 > "$T/out.u"

    All three split on **default FS** — `sort -k2,2` (fields), the awk's `$2`, and `sort -k2`
    again. So the dedup key is the first *token* of the path. Two consequences, and the second
    is the one that matters:

    - The orphan list prints truncated keys.
    - **`out.u` is what the classifier's `done` test reads.** `osz[rel]` is looked up by the
      *full* rel from the source listing, and the truncated key never matches it. So **every
      output whose path contains a space read as never-done and as an orphan forever, however
      correctly it had been transcoded** — a permanent false negative on the very column the
      operator uses to decide whether the backlog is draining.

    **The blast radius, measured rather than assumed.** A grep for `\$[0-9]` across all 834 lines
    of `11` shows every other awk uses an explicit delimiter (`-F'|'`, `-F'='`, `-F'\t'`) and
    **this is the only default-FS field split in the file.** `walk.sh` is space-safe by
    construction (`-printf '%P\n'` + `while IFS= read -r`), and the classify program below it is
    space-safe too (`index(l, " ")` for a first-space split, at two sites). So it was one site,
    established by audit.

    The source side is where it bites: **1 of the 13 sources contains a space** —
    `Elokuva_ 007 No Time to Die (16)/Elokuva_ 007 No Time to Die (16)_2026-09-17_22-05.ts` —
    and that is **exactly the file the probe had already transcoded to `PASS`**, with 45.9 MiB
    of verified, correct output. The worker handles spaces perfectly. Only the reporting tool
    could not see it, so the one file known to be good was the one file it would have called
    unfinished forever.

    **The count was wrong by 5x, which is the number to remember.** Before the fix: 3 orphans.
    After: **15**. The truncated keys were *collapsing* distinct paths into shared tokens, so
    the tool under-reported by a factor of five while appearing to work. An independent
    cross-check from the Mac — separate tooling, separate code path, comparing stems between
    the two listings — returns exactly 15 and confirms **all 15 are x86-pool content (Bond
    features and two `Futurama` entries) with zero CuBox artifacts.** Paths carrying spaces and
    non-ASCII (`Elä`, `Älä`, `vyöhykkeellä`) all come through intact after the fix.

    **The fix is a first-space split, and it is a quoted heredoc so the test can extract it.**

        cat > "$T/dedup.awk" <<'DEDUP'
        { p = index($0, " "); if (p == 0) next
          sz = substr($0, 1, p - 1) + 0
          r  = substr($0, p + 1)
          if (r == "") next
          if (!(r in s) || sz > s[r]) s[r] = sz }
        END { for (r in s) printf "%d %s\n", s[r], r }
        DEDUP
        $AWK -f "$T/dedup.awk" "$T/out" | LC_ALL=C $SORT -k1,1n > "$T/out.u"

    `<<'DEDUP'` rather than `<<DEDUP` for item 25's reason (a quoted body is literal, so a
    backtick or a `$` in the program cannot execute) **and** for item 45's (a heredoc is what
    `test-transcode-verify.py` can pull out *verbatim*). The sort key moved to field 1, which is
    the size — total order is all that was ever needed here, since `out.u` is a lookup table and
    nothing reads its sequence.

    **`test-transcode-verify.py` could not have caught this, and that is the item's real
    lesson.** The suite exists to protect `11`, it extracts the classify program verbatim, and it
    has 13 fixture cases plus two controls — but it built `out.u` **directly**, in Python:

        outf = w("out.u", ["%d %s" % (sizes[r], r) for r in RELS if r in done])

    with `RELS` containing **no spaces at all**. So the suite bypassed the very stage that was
    broken, and no fixture could have failed. A test that constructs its subject's *input*
    differently from the way the subject constructs it is not testing the subject's input path;
    the dedup program is now extracted and driven with space-bearing rels, and the regression
    guard is the collapsing case — two rels sharing a first token must stay **two** entries.
    Proven to discriminate, against the old program extracted and run:

        OLD  printf '10 Elokuva_ 007 A.mp4\n20 Elokuva_ 007 B.mp4\n'
             -> one entry: "20 Elokuva_"        <- the exact reported symptom
        NEW  -> two entries, both paths whole

    **Two further faults in the same tool, both found by refusing to accept its exit code.**

    - **`[FAIL] output /build/out is NOT mounted on cubox-2` fired on the *intended* state.**
      The plan's own Phase A gate asks for the peer box to be provably untouched. So the FAIL
      fired identically on the correct fleet and on a broken one, making `rc=1` permanent — item
      11's `FreeSpace` guard exactly: *"a warning carrying no information, and one that trains
      you to walk past it."* The output-mount verdict is now gated on `config_present`: a box
      with **no readable config** has no worker, claims nothing and writes nothing, so an
      unmounted output is `info` ("not enrolled, no outputs expected"); a box **with** a config
      and no mounted output is still a genuine `bad`, because that is the case where the
      worker's own guard would refuse to run and abort the pass. `config_present` is emitted by
      `facts.sh` as a literal `1`/`0` (never empty), so the comparison cannot fall into a third
      state.
    - **`orphan` is expected forever and its heading implied a fault.** The output tree is
      *shared with the x86 transcode pool* — the operator's explicit decision, one tree for
      both. Orphans are therefore normal, and the honest fix is the heading
      (`outputs with no source in the recordings tree (the x86 pool writes this tree too, so
      some are expected forever)`), **not** filtering them: a filter would hide a genuine
      orphan, which is the one case worth seeing. `orphan` remains display-only and contributes
      nothing to the exit code.

    **The exit code moved from 1 to 2, and 2 is the correct answer rather than a smaller
    problem.** With cubox-2 not yet enrolled, `11` cannot read its `TOTAL`, so the ownership
    arithmetic is genuinely incomplete and a zero-owner file must be reported as `unknown`
    rather than as a `GAP` — that is the guard against the gap that hides. `rc=2` says so in
    words and is distinguishable from `rc=1`; the old `rc=1` was a false claim *about the
    fleet*, and the new `rc=2` is a true claim *about the tool's own coverage*. That is items
    46/47's three-valued convention working as designed, and it is the distinction that matters:
    **an unanswerable question is `unknown`, it is visible, and it exits non-zero — it does not
    become a pass, and it does not become a failure.**

    **The transferable rules, in the order they cost time.**

    - **A field separator cannot appear in the field.** Any `<a> <b>` record format written with
      a space is a format that cannot carry a space-bearing `b`. This project stores media paths
      — which contain spaces, non-ASCII, and parentheses as a matter of course — in exactly that
      shape, in `find -printf`, in `sort -k`, and in awk positional fields. Prefer an explicit
      `-F'\t'`, or split on the first separator only, and **treat a path that came out short as a
      parse failure rather than as a path.**
    - **A corrupted key that still looks like a key is worse than an absent one.** `Elokuva_`
      passed every downstream test: it is a valid string, a plausible directory, and it was
      dutifully printed under a heading that made it look like a finding. Items 26/28 collect the
      always-true and always-false gates; this is the third shape — **a value that is wrong but
      well-formed**, and nothing in the pipeline is positioned to notice.
    - **And the suite that was supposed to catch it could not, because it never fed the tool its
      own input.** Item 26 says *before believing a check, prove it can express the question*;
      this adds the fixture-set corollary: **prove the fixture reaches the code under test by the
      same path the production input does.** A harness that hand-builds the intermediate file
      tests the logic downstream of the corruption and is structurally blind to it.

52. **Every full-length batch transcode died at the END of the source, after ~92 minutes of work,
    and produced no artifact — because `v4l2_m2m`'s drain path calls `poll()` with a `-1` timeout.
    The knob is `-num_capture_buffers`, whose default of 4 is also its floor.**

    This was the whole offline cluster failing, silently and identically on both boxes: four live
    jobs froze at frames **44959 / 44965 / 44971 / 44962** of a ~45001-frame episode, i.e. at the
    last few frames, and left a `.part` file that was non-empty and unplayable. The failure costs
    the full job each time — there is no partial result to inspect.

    **The mechanism, read out of the FFmpeg source rather than inferred.** In
    `libavcodec/v4l2_m2m_enc.c`'s `v4l2_receive_packet()`, early in the function:

        if (s->draining)
            goto dequeue;
        ...
    dequeue:
        return ff_v4l2_context_dequeue_packet(capture, avpkt);

    So once the encoder is draining, the wrapper **skips frame submission entirely** and goes
    straight to dequeuing from the capture context. And in `libavcodec/v4l2_context.c`,
    `ff_v4l2_context_dequeue_packet()` does

        avbuf = v4l2_dequeue_v4l2buf(ctx, -1);      // timeout -1 == block forever

    whose only wait primitive is `poll(&pfd, 1, timeout)`. With `-1` it **never returns**, and the
    function's own `ctx->done -> AVERROR_EOF` exit is downstream of that call and therefore
    unreachable. There is no timeout, no retry, and no error path: the process simply stops
    producing frames and sits in `poll()` until something kills it.

    **The warning that names the condition is real and is in that same function.** Wrapped in
    `if (!V4L2_TYPE_IS_OUTPUT(ctx->type) && ctx->buffers)`, a loop scans for a buffer in
    `V4L2BUF_IN_DRIVER`; only when the scan finds **zero** — nothing that can ever signal `POLLIN`
    — does it print the combined string `All capture buffers returned to userspace. Increase
    num_capture_buffers to prevent device deadlock or dropped packets/frames.` That is a
    description of the deadlock, not a symptom near it.

    **The knob, from the build's own help:**

        ffmpeg -h encoder=h264_v4l2m2m
            -num_output_buffers  <int> (from 2 to INT_MAX) (default 16)
            -num_capture_buffers <int> (from 4 to INT_MAX) (default 4)

    **4 is the floor AND the default**, and `E..V.......` marks both as encoder-private video
    options, so they go on the output side. There is no configuration in which the default is not
    the minimum.

    **The clean three-case measurement, and it is one token apart.** cubox-1, real 1080i25 library
    content, a 65.33 s tail clip (`-ss 1735`) of `Futurama_2026-09-21_17-30.ts`:

    | case | capture buffers | output | verdict | frames | capbuf lines | artifact |
    |---|---|---|---|---|---|---|
    | **A** | 4 (default) | `-f mp4 +faststart` | **STALLED** at `time=00:01:04.76` | 586 records, final `frame=1619` | **75** | 37224496 B, **`moov atom not found`** |
    | **B** | **16** | `-f mp4 +faststart` | **COMPLETED** | 1631 | **0** | 37913520 B, `field_order=progressive`, `duration=65.360000` |
    | **C** | 4 (default) | `-f null -` | **COMPLETED** | 1631 | 0 | — |

    **A vs B differ in exactly one token** (`-num_capture_buffers 16`) and that is the whole
    difference between a dead job and a good artifact. **A vs C differ in exactly one thing** (the
    output), which is what says the muxer is implicated at all.

    **The independent discriminator, on the other box.** cubox-2, the **full 1800 s episode**, from
    `t=0` with no seek, `-f null`, **default 4 buffers** — i.e. the failing buffer count:

        frame=44974 fps=8.4 q=-0.0 Lsize=N/A time=00:29:59.66 bitrate=N/A speed=0.337x
        bench: utime=17807.200s stime=113.401s rtime=5334.583s
        bench: maxrss=130464KiB

    `rc=0`, a real source EOF reached, 88.9 min wall. So a second box and a 27× longer source
    reach the drain and complete — the buffer count is not fatal on its own, and the mp4 muxer's
    backpressure is the other necessary ingredient. **The consistent reading** is that the muxer's
    writes delay buffer return, so at drain time fewer capture buffers are available than the
    encoder needs; 16 buffers absorbs it, 4 does not. **That reading is NOT independently
    isolated** — it is the shape the evidence fits, and the measured scoping is what should be
    relied on.

    **Two necessary ingredients, and `-t` avoids both.** The stall needs the mp4 muxer **and** a run
    that reaches the **end of the source**. Item 49's arm 1 completed with `-f mp4` because it was
    bounded by `-t 60` and stopped a long way from EOF; the live jobs and case A both ran to the
    end. This is also why the probe passed and production failed — the probe's own bound is what
    hid the fault from it.

    **What the stall looks like, because the surface signature is misleading in four ways.**

    - **The final numbers are frozen, not slow.** A's `time=` pins at `00:01:04.76` and stops. The
      `fps=` and `speed=` on the same line **keep decaying toward zero**, because both are averages
      over elapsed wall clock. A decaying `speed=` reads exactly like a job that is merely slow.
    - **The process is neither spinning nor blocked on one call — it is cycling.** 13 of 14 threads
      show `du=0 ds=0` across a 60 s sample and the main thread shows 4 ticks: **40 ms of CPU across
      14 threads in 60 s**. But the progress-record rate sits *exactly* on `print_report()`'s 500 ms
      gate in every run measured (1.98/s, 1.99/s, 1.98/s), so the thread is waking, reporting and
      blocking again. Neither fact makes the record rate a liveness probe.
    - **The healthy and stalled states differ in `wchan`, and that is the discriminator.** Healthy:
      `enc0:0:h264_v4l` at `futex_wait_queue`, syscall **240**, **22 threads**. Stalled: inside
      `poll()` on `/dev/video2`, `wchan=do_sys_poll`, syscall **168**, **14 threads**. On ARM
      syscall 168 is `poll` and 240 is `futex`.
    - **The 14-thread count is the structural tell.** The demuxer, both decoders and the audio
      filter have already exited — the **input side is torn down at source EOF**, which places the
      stall on the output side, at or after EOF, rather than anywhere upstream.

    **The artifact is non-empty and unplayable, which is the failure a size check alone misses.**
    37 MB of a valid-looking container that `ffprobe` rejects with `moov atom not found` because
    `+faststart` never got to write the atom. A done-test of "the file exists and is non-empty"
    would file it as finished forever; the size+duration+`rc` verify catches it. The plan's design
    is what makes this recoverable rather than permanent.

    **A confound that was ruled out by reproducing the failure byte-for-byte.** The first clean run
    of case A was contaminated: a worker resurrected mid-run by the state-save drop-in (item 54)
    opened `/dev/video2` under the test and its stale-temp sweep deleted the artifact. The re-run
    with both the worker and the timer stopped reproduced A **byte-identically** — same final
    `frame=1619`, same `time=00:01:04.76`, same artifact size **37224496**, capbuf 75 vs 78. So the
    contention was real and **was not the cause**. A byte-identical reproduction is a stronger
    exoneration than a clean run would have been.

    **The `-ss` tail-corruption hypothesis was bounded and dismissed.** Head (`-t 60` from `t=0`)
    and tail (`-ss 1740 -t 60`) both exited `rc=0` with the *same* log noise (`non-existing PPS 0
    referenced`, `no frame!`, `decode_slice_header error`). That set is a `-ss` seek artifact, not
    damage at the end of the file — so nothing about the tail of the file is special, and the
    stall is about reaching EOF, not about what is there.

    **The fix, applied to `configs/transcode/worker.sh`:** `-num_capture_buffers 16` on the
    transcode path, plus `CAPTURE_BUFFERS="${CAPTURE_BUFFERS:-16}"` so it is configurable and
    visible in `--showconf`. The copy path (`-c:v copy`) is untouched — it runs no VPU encoder and
    needs no encoder buffers. **The cost is nil:** `maxrss=123920KiB` for case B against a ~127 MB
    baseline, and cubox-2's 16-buffer-equivalent run measured 130464 KiB.

    **One instrument trap in this measurement, recorded because it nearly produced a wrong answer.**
    **`rtime=` contains the substring `time=`.** The watcher extracted the media position with
    `sed -n 's/.*time=\([0-9][0-9:.]*\).*/\1/p'` and took the last match — which on a `-benchmark`
    log is the `bench: rtime=5334.583s` line. It reported `time=5334.583` where a media position
    was expected. **On any `-benchmark` log the last `time=` is wall-clock, not media position.**
    Caught only by refusing to trust the watcher and reading the log directly.

    And a second, in the same harness: **`watch()` reported a completed job as `rc=2`.** It tested
    `[ -d "/proc/$pid" ]` before checking for `Lsize=`, so any job finishing inside a 10 s tick was
    reported as "process exited". Two cases whose own report lines both said `trailer=1` were
    scored as failures. **`trailer=1` was the real signal and the verdict mapping was the false
    check** — item 26 again, this time in throwaway code.

    **The transferable rule, and it is narrower than "add a timeout".** A long job that produces no
    result is not a slow job, and the absence of a result is a *different* signal from a low frame
    count — item 49's warning, here in its most expensive form. The specific lesson is that **a
    drain/flush path is a separate code path from the streaming path**, and a library that works
    perfectly for 92 minutes says nothing about it. Anything that bounds a job by *duration* rather
    than letting it reach the end of its input (item 50) will never exercise the flush, and will
    therefore never reproduce a flush-path fault.

    **PROVEN AT FULL SCALE — the acceptance run, measured on cubox-1 (2026-09-24).** A whole-file
    transcode of the real 833060900 B `Futurama_2026-09-21_17-30.ts` (**1800.334066 s**,
    `field_order=tt` so the yadif path ran, 25 fps), from t=0 with no seek, 16 capture buffers,
    `-f mp4 -movflags +faststart`:

        rc=0  wall=5522s
        frames=10895  capbuf=0  trailer=1
        last frame=44974
        bench: utime=17947.639s stime=176.128s rtime=5515.002s
        bench: maxrss=138676KiB
        artifact 1030476135 bytes
          probe: codec_name=h264  width=1920  height=1080
          probe: field_order=progressive
          probe: duration=1800.360000
          (streams: video h264 + audio aac 2ch)

    **0.3264x realtime** (1800.334066 / 5515.002) — 92 minutes of wall clock for a 30-minute episode,
    peak RSS 138676 KiB, and an artifact that direct-plays. `capbuf=0` against the failing case's
    **75**, and 1030476135 B rather than the unplayable 37224496 B partial. The fix holds at 27x the
    length of the case that found it.

    **The frame count is corroborated by an independent run on the other box, and that corroboration
    is what makes `44974` a measurement rather than a hope.** N1 — cubox-2, the *same source file*,
    `-f null -`, the *failing* buffer count of 4, from t=0 — reaches

        frame=44974 fps=8.4 q=-0.0 Lsize=N/A time=00:29:59.66 bitrate=N/A speed=0.337x

    **Byte-identical final frame**, from a different box, a different output target and a different
    capture-buffer count. Two runs agreeing exactly is the strongest evidence shape this project has
    (item 49's T3/T4), and it settles that 44974 is the source's true decodable length rather than a
    number the mp4 path happened to stop at. The two runs differ by 140 CPU-s and 180 s of wall, and
    that difference is the muxer plus the `+faststart` pass — nothing else.

    **Do not read `frames=10895` as a frame count.** It is the number of *progress records*, which is
    `wall / print_report()`'s 500 ms gate — 5515 s over 500 ms is 11030, and 10895 is that with the
    startup and faststart gaps. The frame count is the separate `last frame=44974` line. Comparing the
    two reads as a run that lost 75% of its frames, and it is the same 500 ms gate item 52 relies on
    when it says the record rate is not a liveness probe.

    **Correct the `+faststart` price.** The plan estimated `~15-30 s for a 1.2 GB file`; measured, it is
    **~180 s** on a 1.03 GB artifact — 6-10x the estimate. Still only 3.3% of a 92-minute job, so the
    design is unchanged, but a free-space or timeout budget built on the old figure would be wrong.

    **The `decode failed` count must be read windowed, and this run is the clean example of why.** The
    box's cumulative `dmesg | grep -c 'decode failed'` reads **1927** — item 49's number — while the
    run's own window contains **zero**:

        journalctl -b -k --since "2026-09-24 06:40:00" --until "2026-09-24 08:20:00" \
            | grep -c 'decode failed'      ->  0

    The ring buffer's oldest line was `Wed Sep 23 16:53:42`, i.e. all 1927 predate the run. Item 50's
    warning that "the flood is small" and "the flood is old" are different questions is the whole of
    it: **a successful job adds nothing to a cumulative counter**, so an un-windowed count makes a
    healthy box look like a failing one.

    **And one correction to the paragraph above, which resolves an inconsistency item 52 carried.**
    The tail-corruption test dismissed `non-existing PPS 0 referenced` / `no frame!` /
    `decode_slice_header error` as "a `-ss` seek artifact" — while noting in the same sentence that the
    **head** run, which has no `-ss` at all, showed the identical set. A plain `ffprobe` of this source
    with no seek anywhere emits it too. So it is a **start-of-stream** artifact — the transport
    stream's first packets precede the first IDR, item 49's "dirty start" — and not a seek artifact.
    The conclusion the test drew is unaffected (the tail of the file is still not special), but
    "seek artifact" would send the next reader looking in the wrong place.

53. **`mawk` on armhf silently switches to scientific notation above 2^31, and the free-space guard
    read that string as a number — so the guard was disabled entirely on any library containing a
    file ≥ ~2.1 GB. `printf "%.0f"` is the fix, and the fault is invisible on the Mac.**

    Measured failure, in the worker:

        worker.sh: line 830: [: 7.46117e+09: integer expression expected

    `7,461,170,000` is a 3h15m recording. mawk's `print` of an integral double checks whether the
    value fits a C **`long`** and falls back to `OFMT` (`"%.6g"`) when it does not — and on
    **armhf** that `long` is 32 bits. So a byte count above 2147483647 prints as `7.46117e+09`.

    **The consequence is worse than a bad message, and it is silent.** The string reaches
    `[ "$largest" -gt 0 ]`, bash cannot parse it, the test returns **2**, the `&&` short-circuits,
    and **`check_space()` never runs at all.** The guard does not report an error or a wrong
    number; it ceases to exist. On a shared NAS where a filled disk breaks services unrelated to
    this fleet, that is the guard that mattered most.

    Verbatim on cubox-1 (2026-09-24), the two forms side by side:

        awk 'BEGIN{ m=7461170000 } END{ print m+0 }'          ->  7.46117e+09     FAILS the -gt 0 test
        awk 'BEGIN{ m=7461170000 } END{ printf "%.0f\n", m }' ->  7461170000      passes

    **Architecture-specific, and it cannot be reproduced on the Mac.** macOS ships BSD awk (and an
    amd64/arm64 `long` is 64 bits regardless), so the same expression prints the integer there.
    **A defect that only exists on the target architecture will never appear in local testing** —
    which is the general form of this item, and the reason the fix was proven on the box rather
    than on the Mac. The fix pairs `printf "%.0f\n"` with a `case` numeric guard, so a
    scientifically-formatted value can never reach the comparison again even if the formatting
    regresses.

    **This is item 29's rule in a new place.** There: *the rc is not the answer, the value is.*
    Here the value was produced in a notation nothing downstream could consume, and the failure
    surfaced as a line-numbered bash error in a log nobody reads until something else breaks.

54. **`systemctl stop` on the transcode worker was not durable: the Phase A activation drop-in
    resurrected it every ~15 minutes, and it did so mid-experiment.** The fix is a per-boot
    marker in `/run`, because the wanted lifetime is exactly "since this boot".

    Phase A cannot start the worker from its `multi-user.target.wants` symlink: both the unit and
    the symlink arrive via the state export at `sysinit.target`, after systemd has built
    `multi-user.target`'s job set, and `daemon-reload` deliberately does not enqueue start jobs for
    units newly wanted by an already-queued target. So the start comes from an `ExecStartPost` on
    `cubox-state-save.service`.

    **That service is timer-driven, and the drop-in's own justification reasoned about one state
    and shipped a claim about both.** Its comment read:

        `systemctl start` on an already-active unit is a no-op returning 0, so the 15-minute
        save timer firing repeatedly is harmless.

    True for the **active** case. False for the **stopped** one — and the stopped case is the only
    one an operator creates deliberately. So the statement also meant "a `systemctl stop` is
    silently undone within 15 minutes, every time, forever". Measured 2026-09-24: a worker stopped
    at **06:23:03** was still `inactive` at 06:42:33 *only because the save timer had also been
    stopped by hand*; on the prior run it came back at the next save, opened `/dev/video2` under a
    running measurement, and invalidated that run's result (item 52).

    **This is a bug against the tool's own documented interface**, not an undocumented quirk:
    `transcode-ctl`'s header says explicitly that it does not start or stop the worker and that
    **systemctl is the control surface**. A stop that resurrects itself breaks the one contract that
    tool names.

    **The fix.** `cubox-transcode.service` gains
    `ExecStartPost=/bin/touch /run/cubox-transcode.started`, and the drop-in becomes

        ExecStartPost=/bin/sh -c 'test -e /run/cubox-transcode.started || exec /bin/systemctl start --no-block cubox-transcode.service'

    `/run` is tmpfs and is cleared at boot, which is precisely the wanted lifetime: the marker means
    "the worker has already been started during THIS boot", so the drop-in starts it once and leaves
    it alone, and a bare `systemctl stop` is durable for the rest of the boot. A reboot clears the
    marker and the worker returns, which is the correct declared state.

    **Two alternatives were designed and rejected, and the reasons matter more than the choice.**

    - **Moving the drop-in to `cubox-state-restore.service`.** Rejected: the drop-in *arrives during
      that unit's own `ExecStart`* — `restore_etc()` writes it and then runs `daemon-reload` — so
      systemd may not apply a newly-appeared `ExecStartPost` to an already-running start job. That
      is item 27's "the file lands and nothing reads it" bet, which has already lost once on this
      project. The save service works precisely because its configuration is loaded long before its
      job runs (`OnBootSec=10min`).
    - **A sentinel file on the state export.** Rejected on lifetime, not on mechanism: it would make
      the stop survive **reboots** too, and the fact being recorded is "started at boot", which
      should not outlive the boot.

    **How the gate was verified, and a self-inflicted trap on the way.** `systemd-analyze verify`
    passed the staged parent and drop-in with `rc=0` and no output — which proves nothing until you
    know the tool read the drop-in at all, since a silently-ignored file also verifies clean. The
    control is to inject a bogus key and confirm the tool complains; it did, naming the drop-in at
    line 75. **Only then is the `rc=0` a real pass.** The gate logic itself was driven from the
    body **extracted verbatim** from the shipped file (item 45), against a marker path substituted
    for `/run`: no marker → gate opens; marker as a file → silent; marker as a directory → silent.

    **And the first run of that very test was invalid** — it substituted the `exec` target but left
    the marker path at `/run/cubox-transcode.started`, which does not exist on macOS, so `test -e`
    was false in all three cases and the gate opened every time. It reported three identical
    results, which is exactly what a working gate and a broken instrument both look like. Caught by
    printing the instrument line before reading its output. **Item 26 applies to the harness you
    wrote to validate the harness.**

    **The general rule.** A service that starts something is a statement about *when*, and a
    timer-driven service makes that statement repeatedly. **If a mechanism exists to start a unit,
    ask what stops it and whether that stop survives the mechanism.** An `ExecStartPost` justified
    by "it is a no-op when already running" has only been reasoned about in the state where nothing
    needs to happen.

    **The parse is now VERIFIED, and the first attempt at verifying it could not answer the
    question.** The gate rests on an assumption about how systemd splits `/bin/sh -c '...'` --
    that it hands the whole quoted string to `sh -c` as a single argument rather than parsing the
    `||` and the `test -e` itself. If systemd split them, the gate would be nonsense and nothing
    anywhere would say so.

    Measured on cubox-1 (2026-09-24) by staging the checked-in drop-in somewhere that cannot
    disturb the running configuration, and reading systemd's own parse of it:

        systemctl show -p ExecStartPost --value cubox-state-save.service
        { path=/bin/sh
          argv[]=/bin/sh -c test -e /run/cubox-transcode.started || exec /bin/systemctl start --no-block cubox-transcode.service
          ... }

    **One argv element**, quotes stripped, the `||` opaque to systemd and handed to `sh` intact.
    The gate is sound.

    That is not what the first attempt measured, and the reason is worth carrying. It staged the
    file at `/run/systemd/system/cubox-state-save.service.d/transcode-start.conf` -- the **same
    filename** -- on the reasonable-looking assumption that `/run` outranks `/etc`. It does not.
    `systemd-analyze unit-paths` on this box lists `/etc/systemd/system` **fifth** and
    `/run/systemd/system` **seventh**, so for a same-named file `/etc` wins and `/run`'s is never
    read at all: `DropInPaths` listed only the `/etc` one, and the probe duly reported the
    **deployed** line under a heading that implied it had staged the new one. It was one step from
    being believed, and it would have been believed as a *confirmation*.

    So: **a probe staged under `/run` to avoid touching live state must use a DIFFERENT filename**,
    or it silently measures the very thing it was built to avoid. Under a distinct name both
    drop-ins load -- `ExecStartPost=` is additive, not a reset -- which is also the general way to
    add a probe to a unit whose drop-in directory is already occupied.

    **The durability half is now LANDED, and that REVERSES what stood here.** This paragraph used
    to read "the deployed drop-in is still the pre-fix one, because the fix ships through
    `03-build-state.sh` and `03` has not been re-run". It was written *before* the test -- and the
    test's own result depends on which drop-in is actually deployed -- so it was settled against
    the artifacts rather than restated. It is false, and the measurement that falsifies it is below.
    This is item 26's rule turned on this file's own newest item: the observation was real, the
    inference from it was not.

    Three independent reads agree, and none of them needed a reboot:

    - **All three copies are byte-identical** -- repo, NAS state export, and the box's live `/etc`:

          228736ed28fadb2984d14c14e4832c3a  cubox-state-save.service.d/transcode-start.conf
          945b0b61382b3cb6df0a9d592391e021  cubox-transcode.service

      and the same two files read **through the box's own `/mnt/state` mount** -- i.e. the exact bytes
      `restore_etc()` will consume at the next boot -- return the same two hashes. So the gate is not
      merely present on a running box; it is in the artifact the boot path reads.
    - **The export's mtime places `03` BEFORE the test.** Both live `/etc` files carry
      `2026-09-24T08:55:08Z` and the wants symlink `Sep 24 08:55`; `rsync -a` preserves mtime, so
      that is the export's write time and not the restore's. The test window opened at **09:03:31**,
      eight minutes later. `03` has therefore been re-run since the drop-in fix.
    - **The live parse is the gated one.** `systemctl show -p ExecStartPost --value
      cubox-state-save.service` reports **one** argv element -- `/bin/sh -c test -e
      /run/cubox-transcode.started || exec /bin/systemctl start --no-block
      cubox-transcode.service` -- quotes stripped, the `||` opaque to systemd and handed to `sh`
      intact. `DropInPaths` names the drop-in and **both** units report `NeedDaemonReload=no`, so
      item 27's "the file lands on disk and nothing reads it" is not in play here.

    **What the test proved, and the control that makes it decisive.** `TEST_RC=0`, with:

        FIX CONFIRMED: the gate body ran (start_time advanced) AND the worker stayed stopped.
        A bare systemctl stop is durable.

    The **stop-survives** direction is the half that can be faked, so the control is what separates a
    working gate from a skipped one. With the marker present at `/run/cubox-transcode.started`, the
    drop-in's body demonstrably executed -- `cubox-state-save.service`'s `ExecStartPost` `start_time`
    advanced **09:03:31 -> 09:43:34** -- while the worker stayed `failed`, `MainPID 0`, with
    `ActiveEnterTimestamp` unmoved at 09:02:02. Body ran, worker did not start. That is the gate
    working rather than the gate being absent.

    **The general rule, and it is why the test had to be shaped this way: "marker present + worker
    active" is compatible with a completely UNGATED drop-in.** `systemctl start` on an already-active
    unit is a no-op returning 0, so a box whose worker is simply running its loop looks identical
    under either form -- which is the state this box spends nearly all of its life in. Only **worker
    STOPPED + marker PRESENT** is decisive, because it is the only combination in which the two forms
    produce different observable outcomes. Stated generally: **a mechanism that starts something must
    have its STOP tested, and tested in the state where nothing needs to happen.** An `ExecStartPost`
    that is argued for on the grounds that it is a no-op when the thing is already running has only
    been reasoned about in the state where nothing needs to happen.

    **What is still owed, narrowed.** Whether the whole chain brings the worker up *at boot* -- wants
    symlink, unit, `touch`, marker, then the save timer honouring the gate -- still cannot be proven
    without a reboot. That is the plan's own honest limit and it is unchanged. What has narrowed is
    the prior worry: the durable artifact is no longer in question. The old workaround
    (`systemctl stop cubox-state-save.timer` first, so a save cannot resurrect the worker) is now
    correct **only** for a box still running the ungated drop-in, and which one that is has to be
    read from the artifact rather than assumed:

        systemctl show -p ExecStartPost --value cubox-state-save.service

    A bare `start --no-block` with no `test -e` guard means pre-fix, and the timer workaround
    applies; `transcode-ctl`'s header states the same conditional. cubox-1 prints the gated form.

55. **`--dry-run` wrote the record that `--status` reads, so the one mode whose whole contract is
    "claims nothing" caused the box to report a completed pass it had never run. The counters were
    right, the file was right, and only the LABEL was wrong — in the direction that overstates
    work.**

    This is the probe.log defect's sibling and the more consequential of the two, because that mark
    is a file a human might happen to read while this record is machine-read: it is the output of
    the tool's own status command, the one thing that answers "what has this box actually done".

    `pass()` ends by writing a one-line summary to `$STATE_DIR/run/$HOST.last`. `--dry-run` routes
    into `pass()` -- deliberately, since a dry run should compute and report exactly the counters a
    live pass would -- so a dry run wrote that file too. `status()` then printed it under a
    **constant** label:

        printf 'last pass: %s\n' "$(cat "$last")"

    Measured on cubox-1 (2026-09-24). A dry run left

        2026-09-24T07:14:36Z|mode=dry|sources=13 done=0 mine=13 notmine=0 jobs=0
        failed=0 skipped=0 deferred=0 recent=0 would=13 envfail=0

    on disk, and `worker.sh --status` printed that line under `last pass:`. Every counter in it is
    a *projection* -- `would=13` means "13 files would be transcoded", `done=0` means none were --
    under a heading that says a pass ran. The gap between a projection and a result is the entire
    difference between the dry run being useful and being dangerous, and the label closed it.

    **The fix carries the mode in the RECORD rather than inferring it, which is the part worth
    copying.** A record is written by exactly one function, so the writer knows its own mode and
    any reader does not; putting the fact in the record means the reader needs no model of who
    writes what:

        case "$MODE" in
            --dry-run) runmode=dry ;;
            *)         runmode=live ;;
        esac

    and `status()` labels on `|mode=dry|`, falling through to `last pass:` otherwise. **The
    fall-through is not politeness, it is the backward-compatibility half**: every record written
    before the field existed has no `mode=`, and all of them are genuinely passes, because
    `--dry-run` is the only non-live way in. A reader keying on anything fuzzier -- "does it
    contain `would=`" -- would relabel the fleet's history, and a live pass carries `would=` too.

    **The guard for this is BEHAVIOURAL, and writing it structurally would have been this
    project's own oldest mistake.** A grep for `mode=dry` inside `status()` is satisfied by *the
    comment that explains the branch* -- the always-true shape the delivery section of
    `scripts/test-worker.sh` had already been rewritten once to remove. The question is what
    `status()` PRINTS for a given record, so the test writes records and reads the output, in both
    directions, and both mutations were run against a throwaway copy of the tree:

    | mutation | guards that went red |
    |---|---|
    | the constant label restored (the original defect) | 3 -- every dry-record guard |
    | the reader labels every record dry | 2 -- both live-record guards |

    They are mirror images, and each passes the checks the other fails. That is what "both
    directions" has to mean to be worth anything: a reader that labelled everything dry passes the
    first trio, and one that labelled nothing dry passes the second pair.

    **The general rule: a diagnostic must not write to the record its own status command reports
    from.** A dry run exists so an operator can ask what would happen without consequence, and it
    stopped being consequence-free the moment its output became indistinguishable from a result.

56. **A regression guard went stale when the fix it guarded changed, and its failure message named
    the ARTIFACT rather than itself -- so the repair it invited was to revert the fix. This is a
    new shape in the false-check family: not a check that cannot express the question, but one that
    expresses a superseded one.**

    `scripts/test-worker.sh` guards the Phase A activation drop-in. It asserted the ungated call:

        chk_line "drop-in starts the worker with --no-block" "$DROP" \
            '^ExecStartPost=/bin/systemctl start --no-block cubox-transcode[.]service$'

    Correct until item 54 wrapped that call in a `/run`-marker test so the drop-in would stop
    resurrecting an administratively-stopped worker. **The fix updated the drop-in and did not
    update its guard.** Measured 2026-09-24, against a drop-in that was RIGHT:

        Summary: 121 passed, 1 failed
        [FAIL] drop-in starts the worker with --no-block -- no line matches
          /^ExecStartPost=/bin/systemctl start --no-block cubox-transcode[.]service$/

    **What makes this worse than an ordinary stale test is the direction of the error.** Most of
    the false checks in this file report a wrong *answer* -- the artifact is fine and you are told
    it is not. This one reports a wrong *direction of repair*: the message names the drop-in, the
    drop-in is the file that is correct, and the shortest route to a green suite is to edit the
    drop-in back to the form the guard wants. That silently restores the resurrection bug, whose
    own symptom is a `systemctl stop` undone within 15 minutes with nothing reporting it. **A guard
    left behind by a fix is not merely a broken test; it is a trap for whoever trusts it.**

    So the rule to carry: **when a guard fails, the first question is not "what is broken" but
    "which of the two moved"** -- and it is answered by reading the *artifact*, not the guard.
    Here `systemctl show -p ExecStartPost --value cubox-state-save.service` settled it in one line,
    on the live box, and confirmed the deployed drop-in was the newer and correct form.

    **The replacement guards the gate's semantics rather than its spelling**, since asserting the
    new line verbatim would go stale again the next time the gate changed:

    - the gated form, as
      `/bin/sh -c .*test -e /run/cubox-transcode[.]started [|][|] exec /bin/systemctl start --no-block cubox-transcode[.]service`
    - the unit's half, `^ExecStartPost=/bin/touch /run/cubox-transcode[.]started$` -- the gate is a
      **pair**, and a guard on one half alone cannot see the two drift apart
    - a `chk_noline` that the marker is NOT under `/mnt`, the alternative item 54 rejected on
      lifetime grounds

    All three were mutation-tested, each against a throwaway copy of the tree so nothing live was
    touched (`cp -a configs scripts /tmp/mut`, mutate the copy, run, restore, then verify the live
    files by md5):

    | mutation | guards that fired |
    |---|---|
    | drop-in reverted to the ungated call | the gated-form guard only |
    | marker moved to `/mnt/state` | the gated-form guard, plus the `/mnt` negative |
    | unit stops touching the marker | the unit's own guard only |

    Each fires on its own mutation and on none of the others'.

    **Two details in the guards are deliberate.** The pattern contains no literal single quote,
    which cannot appear inside a single-quoted shell string without escaping -- this file's
    convention is character classes over escaping. And the gated-form pattern carries no trailing
    `$` because the line ends in a quote; the `^ExecStartPost=` anchor is what carries the weight,
    since a comment can never satisfy it.

    **The general rule: land the guard in the same change as the thing it guards.** A guard is a
    claim about a specific artifact, and a change to that artifact invalidates the claim as part of
    that change. Reviewing them separately is precisely how this happened -- the drop-in was
    verified by hand on the box, and the suite was not run.

57. **Every `--help` in this repo printed its own header by a LINE COUNT, and six of the eight were
    wrong -- five of them withholding or leaking real content, one of them the sentence that says a
    4 GB card cannot do the job at all. The rule had no home in this file: all eight cited `item
    45`, which is a DIFFERENT rule living in the same file.**

    The idiom was `sed -n '2,35p' "$0" | sed 's/^# \{0,1\}//'`: skip line 1 (the shebang), print a
    fixed number of lines, strip the comment marker. That number is a **hardcoded claim about how
    long the header is**, and nothing re-derives it when the header grows. A truncated page says
    nothing about being short. That is item 56's shape in a different costume -- a claim about an
    artifact, invalidated by the next change to that artifact -- except here the artifact is the
    documentation a tool prints about itself, which is the last place anyone re-reads.

    Measured across all eight help branches (2026-09-24), each against its file's real header:

    | file | range | verdict |
    |---|---|---|
    | `scripts/04-flash-cubox.sh` | `2,30` | **truncates -- withholds 21 lines** |
    | `scripts/01-build-rootfs.sh` | `2,35` | **over-runs into the body by 9 lines** |
    | `scripts/06-build-jellyfin.sh` | `2,30` | truncates -- withholds 5 lines |
    | `scripts/08-publish-rootfs.sh` | `2,20` | truncates -- withholds 2 lines |
    | `scripts/07-build-native.sh` | `2,30` | over-runs into the body by 2 lines |
    | `scripts/09-vpu-bench.sh` | `2,56` | short by 1 line -- **blank only, latent not live** |

    Both directions are real and they read differently. **Truncation is the quiet one.** `04` cut
    off mid-paragraph and withheld `A 4 GB card cannot do this job at all.` plus its
    `Environment overrides` line -- and `04` is the script whose item-11 guard exists precisely
    because a too-small builder card does not fail there, it fails later, on the CuBox, where the
    failure is invisible without a serial console. The help text was withholding the one fact that
    stops an operator from reaching that state. `06` and `08` likewise each withheld the list of
    their own only knobs. **Over-run is the loud one and still misleading**: `01` leaked
    `BUILD_DIR="${BUILD_DIR:-$HOME/cubpxe-build}"` and `TARBALL_NAME=...` into `--help` as though
    they were documentation, and `07` printed the literal text `set -euo pipefail`.

    The replacement terminates on the header's own structure rather than its length:

        awk 'NR > 1 { if ($0 !~ /^#/ && $0 !~ /^[[:space:]]*$/) exit; sub(/^# ?/, ""); print }' "$0"

    i.e. print until the first line that is neither a comment nor blank -- which for every one of
    these files is its `set`/`usage`/`case` line. It cannot go stale and it needs no arithmetic.
    `sub(/^# ?/, "")` is semantically identical to `sed 's/^# \{0,1\}//'` for the lines that reach
    it, since those lines are comments or blank by construction. All eight `--help` runs were then
    checked to be **byte-exact** matches of their headers (25, 50, 34, 27, 21, 56 lines) rather
    than merely non-empty, and in both directions: the four previously-withheld strings are now
    present, and the three previously-leaked body fragments are now absent.

    **The finding worth more than the fix: all eight cited `item 45`, and item 45 is a different
    rule.** Item 45 is *"verify against the artifact extracted verbatim from the shipped file
    rather than retyped"*, stated twice in its own body, and it is about `boot.cmd` option gates
    and `08`'s `check_member` block. It says nothing about help headers. Both rules are real, both
    are this project's, and one citation was resolving to the wrong one. Nothing was *broken* by
    that -- a wrong pointer is not a wrong behaviour -- but a reader who follows it lands on a rule
    about `tar tzf` listings and reasonably concludes the header comment is prose rather than a
    rule. Which is exactly how it stayed stale in five files at once. The eight citations now point
    here. The five legitimate item-45 citations elsewhere, in `test-transcode-verify.sh`,
    `11-transcode-verify.sh` and three places in this file, were each verified to be citing the
    verbatim rule and were left alone.

    Three things about how this was found, because the audit instrument lied twice before the
    artifact was read -- item 26's rule turned on the audit itself:

    - **The first audit script printed the wrong variable.** It computed the printed-line count and
      then emitted a *different* variable in that column, so the column silently duplicated the
      true-header figure and carried no information on any row. Rewritten to compare the two
      outputs as **files** (`cmp` plus a prefix test), with no arithmetic left to get wrong, and
      given a deliberately impossible control row -- a range running past the end of a 226-line
      file -- to prove the harness can report a failure at all.
    - **The "true header" counter counted trailing blank lines as header**, which reported
      `09-vpu-bench.sh` as *truncated by 1 line* when the only withheld line is blank. The withheld
      lines were then inspected directly rather than trusted, the file was reclassified as latent
      risk, and the comment written into it says exactly that instead of implying a fault that does
      not exist today.
    - **A case-sensitive `grep 'item 45'` found only one of the two pre-existing citations**,
      because the other spells it `Item 45`. Reading both files settled what the grep could not.
      That is the fourth distinct way this project has found for a check to be unable to express its
      question, after one that is always-true (item 28), one that is always-false (item 45), and
      one whose input was mangled upstream (item 51).

    The general rule: **a range is a claim, and a claim about a length has no way to notice that
    the length changed.** Print to a terminator -- the first line that does not belong -- or the
    page silently becomes wrong in whichever direction the next edit happens to move it. And when a
    rule is cited rather than restated, verify the citation resolves: **a pointer to the wrong rule
    is worse than no pointer, because it looks like documentation.**

    One corollary, recorded so it is not "fixed" later. `scripts/test-worker.sh` sources the worker
    with `sed -n '1,/^main() {/p'`, which is the **correct** form of this same idiom -- a range
    bounded by a literal marker rather than by a count, so it cannot go stale the way the eight
    above did. It was audited and deliberately left alone. The distinction to keep is that
    `sed -n 'A,Bp'` is a defect only when B is a number.

58. **A verification `grep` is a RETYPING of the code it searches for, so item 45's rule governs it
    too -- and this one missed by a single backslash, reporting "the fix is absent" against a fix that
    was present, correct, and already applied. The damage direction is what makes it worth an item: a
    false ABSENT is the one wrong answer that makes you re-apply work that is already done.**

    Found 2026-09-24 while auditing the three deploy-gating markers before the next `03` + reboot. The
    question was whether task #85's free-space fix (the mawk 32-bit `long` truncation) had survived
    into `configs/transcode/worker.sh`. The check was a five-way alternation, which is exactly the
    shape item 8 warns about:

        /usr/bin/grep -n 'printf "%.0f"\|7461170000\|OFMT\|integer overflow\|32-bit' worker.sh
        -> one hit, on a COMMENT, and nothing else

    which reads as "the fix is not there". It is there, at `worker.sh:849`, together with a `case`
    guard at 850-854 that turns a non-numeric reading into an explicit `env_fail` rather than the
    silent skip that was the original fault:

        largest="$(printf '%s\n' "$listing" | awk '{ if ($1+0 > m) m = $1+0 } END { printf "%.0f\n", m }')"

    **The alternation was innocent, and so was the tool.** The pattern required a literal `"` straight
    after `%.0f`, and the source has `\n` between them -- `printf "%.0f\n"`. Retyped from memory, the
    pattern sat one character away from matching and reported total silence.

    The isolation is cheap and should be routine. `/usr/bin/grep` here is
    `grep (BSD grep, GNU compatible) 2.6.0-FreeBSD`, and `\|` works correctly:

        T1  'BETA\|DELTA' against a two-line control       -> BOTH lines    alternation exonerated
        T2  'OFMT\|integer overflow'                       -> comment only   the second phrase is simply
                                                                             absent; the real text nearby
                                                                             is "integer expression expected"
        T3  'printf "%.0f'   -- no closing quote           -> line 849       the fix, found
        T4  'printf "%.0f"'  -- closing quote, as retyped  -> line 841 only  the fix, missed

    T1 rules out the alternation and T2 rules out the second alternative, so both obvious suspects are
    exonerated and only the retyping is left. Re-asking with the simplest possible form is the remedy
    item 8 already records -- what this item adds is *why* it worked, so the next person does not go
    hunting for a BusyBox or a BSD limitation that is not there. This was on the Mac, with GNU-compatible
    tools; the project's two other grep defects (item 8's BusyBox `grep -oE 'A|B'`, item 57's
    case-sensitive `'item 45'`) were each something else again.

    **Rule V is the general form, and it is the one to carry: verify against the artifact extracted
    VERBATIM rather than retyped.** That rule is written in this file for `boot.cmd` gates and test
    fixtures, where it reads as being about *those* -- but a search pattern is a transcription too, and
    it fails the same way and in the same direction. The mechanical corollary: **do not write a
    verification pattern from memory.** Copy the bytes out of the file, or grep a short fragment with
    no quoting in it at all -- `%.0f`, never `printf "%.0f"` -- because every character added from
    memory is another chance to miss by one, and a miss reports as an absence.

59. **`ENV_FAILURES` was documented and reported as a per-PASS figure and was stored per-PROCESS, so
    two transient NAS failures latched a count of 2 that truncated every subsequent pass to a single
    job -- forever, silently, with a summary line that made it look correct. This is item 36's
    "enumerate the whole family" applied to a COUNTER rather than to a unit, and that is the
    generalisation worth carrying: a comment claiming a variable's scope is a claim about its
    LIFETIME, and nothing in the language checks it.**

    Three separate places described the variable as per-pass, and all three were wrong in the same
    direction. The numbers in this block are the **pre-fix revision's** and are kept because the
    illustration is the shape -- three claims, one direction -- not because they are current:

        line  995   log "two environment failures this pass -- aborting"
        line 1025   log "pass summary [$runmode]: ... env-fail=$ENV_FAILURES"
        line 1022   printf '%s|mode=%s|...|envfail=%s' ... "$ENV_FAILURES"    (the run record)

    while its only initialisation was at **process load**:

        line  303   ENV_FAILURES=0

    **Three of those four have moved, and one of them now resolves to different code**, which is
    the misleading half rather than the merely stale one: in the repo today `1022` is the abort
    test, not the run record, so a reader who checks the block against the file finds a plausible
    line and is confirmed in the wrong reading -- item 51's shape, a key that is wrong but still
    well-formed. The durable form is the recipe in the paragraph further down, not these numbers.
    The one that did *not* move is `303`, the initialisation itself; the numbers that drifted are
    the three describing the *symptoms*, and that is the right way round for a defect whose cause
    is a missing reset -- the init is the one line nobody edits.

    **Nothing re-initialised it, and nothing could.** `main()`'s loop arm is a single process:

        loop)  while : ; do if pass; then sleep "$IDLE_JOBS"; else sleep "$IDLE_EMPTY"; fi; done ;;

    with `IDLE_JOBS=10`. `pass()` is called from inside that `while`, not across a restart, so there
    is no process boundary for a reset to live at and no `Restart=` event that could notice. Once the
    count reached 2 it stayed at 2 for the life of the service.

    **The part that makes it truncate rather than merely mis-report is where the abort test sits** --
    inside the per-job loop body, evaluated after EVERY job rather than only after an env-failing one:

        [ "$ENV_FAILURES" -ge 2 ] && { log "two environment failures this pass -- aborting"; break; }

    A latched 2 therefore fires on the FIRST job of the next pass and `break`s out of the loop, so
    every pass from then on does **at most one job**. Two transient failures during a single NAS blip
    are enough to latch it, and a blip is the expected environment rather than an exotic one -- item
    3's whole family is about the state export going quietly wrong.

    **Why it is invisible, which is item 51's shape again: the number stays plausible.** `env-fail=2`
    is a true statement about the pass that latched it and a false one about every pass after, and a
    reader looking at a one-job pass beside `env-fail=2` has no reason to connect the two -- the
    obvious reading is "this pass hit two environment failures", which is exactly what the words say.
    Nothing counts passes, so nothing can say "this pass did one job and so did the last forty".

    **The fix is the reset, placed in `pass()` rather than in the loop:**

        pass() {
            local root
            # ... comment ...
            ENV_FAILURES=0

    at a line that **precedes every `pass()`-reachable `env_fail`**. That ordering is the claim, and
    it is re-derivable rather than memorable:

        /usr/bin/grep -n ENV_FAILURES configs/transcode/worker.sh
        /usr/bin/grep -n env_fail     configs/transcode/worker.sh

    and the invariant to check is that the reset sits ABOVE every `env_fail` reachable from `pass()`.
    Compare against the first pass-reachable one -- the `/mnt/state is not mounted` test -- rather
    than against the whole list, since the `job()`-local sites (source unreadable, rename failed)
    are on a different path and may legitimately sit anywhere. A reset landing *after* one of those
    call sites would leave that path incrementing a stale value: the same defect, one line narrower.

    **The line numbers themselves are not the fact, and recording them as one is how this paragraph
    went wrong.** An earlier revision enumerated nine of them and named line 786; by the time item 60
    landed the file had grown and four of the nine had moved, so the enumeration had become a false
    claim about the artifact -- item 57's rule (a claim about a length cannot notice the length
    changed) applied to prose, and it feeds item 58's false-ABSENT direction, where an auditor who
    greps the quoted number finds nothing and concludes the fix was lost. At the time of writing
    there are ten mentions, 303 and 305 (the process-load init and the increment inside `env_fail`),
    three in comments, the reset, the abort test, the run record and the summary -- and the useful
    thing is the ordering above, not that list.

    **Line 303's process-load initialisation is NOT redundant and must be kept.** `probe_run()` never
    calls `pass()` -- structurally, the same reason it cannot record a strike -- so 303 is the only
    initialisation covering that path. That asymmetry is the thing to hold on to: the two entry points
    share one variable and only one of them passes through the function that now resets it.

    **Applied, and what is owed.** The reset, and the corrected comment in `job()` that item 60
    covers, are in `configs/transcode/worker.sh`, and the file is `bash -n` clean. Both are **inert until
    `03-build-state.sh` re-delivers the file**, and `03 ... cubox-1` must not run while the box is up
    (item 3), so they land after the Phase A acceptance pass. Behavioural validation is owed, and the
    regression guard has two halves -- a pass that aborts after two environment failures, **and the
    next pass still processing its full candidate set**. Only the second half guards this defect: the
    first half passes against the broken code too, because the broken code aborts as well.

    **Asked whether these were deployed, and the first answer was wrong -- the check could not express
    the question.** Measured 2026-09-24, the repo worker was `22af6301` / 63482 B / 1349 lines while
    **both** the live box copy and the NAS export were `8bd38975` / 59024 B / 1275 lines. Comparing
    live against the export is worthless here: `restore_etc()` rsyncs whatever the export holds, and
    `03` wrote the export, so the two agree *by construction* and the comparison is silent about the
    repo in every case. It is item 26's family in the **false-PRESENT** direction, which is the
    dangerous half -- a false ABSENT makes you redo work, but a false PRESENT makes you skip it, and
    nothing fails loudly when two fixes simply never apply. **The question is live-versus-REPO**, and
    it is one command:

        diff -u <(ssh cubox-1 cat /etc/cubox-transcode/worker.sh) configs/transcode/worker.sh

    The answer was three hunks, 75 added / 1 removed, accounting for the whole 74-line gap with
    nothing unexplained -- a 17-line comment-only NOTE, item 60, and this reset. So at that moment
    **item 52 was deployed and items 59, 60 and 61 were not**, and the live worker's own
    `grep -n ENV_FAILURES` proved it in one line: 303, 305, 948, 975, 978 and no reset, against the
    repo's 813. A diff that accounts for every line of the gap is a stronger statement than a
    matching md5, because it also says *what* is pending rather than merely that something is.

60. **`job()` had six exits and exactly one of them was invisible to BOTH of the worker's escape
    hatches -- it burned no attempt and raised no environment failure -- so a source whose duration
    would not read was re-probed on every pass forever, for the life of the fleet. Its log said
    "skipping", which was false. This is item 59's sibling: there a counter's claimed SCOPE did not
    match its lifetime, here an exit path's CLASSIFICATION did not match its behaviour. Both come
    down to one fact about this worker -- there are exactly two legitimate ways out of a bad file,
    and a third exit that resembles neither is undetectable by construction.**

    **The two hatches are the whole recovery vocabulary**, and the defect is defined by falling
    outside both:

    | Exit | Reached via | Advances toward `MAX_ATTEMPTS` | Raises `ENV_FAILURES` |
    |---|---|---|---|
    | struck failure | `skip_bump` | **yes** -- the file retires at 3 | no |
    | environment failure | `env_fail` | **no** -- never retires | **yes** -- two abort the pass |
    | **the orphan, pre-fix** | **neither** | **no** | **no** |
    | success | -- | -- | -- |

    **The enumeration is a claim about a count, so state the rule and re-derive the count rather
    than recording the count.** Every exit from `job()` must make exactly one of two claims -- a
    strike says the FILE is bad, an environment failure says the WORLD is bad -- or be a success.
    The entire vocabulary is two functions, `skip_bump` and `env_fail`, so the recipe is

        /usr/bin/grep -n 'skip_bump\|env_fail\|return' configs/transcode/worker.sh

    restricted to the body of `job()`. That gives three environment failures (unreadable source,
    unwritable target directory, failed rename), one success, and two strikes (the post-verify
    failure, and the one this item is about). **A strike is a claim that the file is bad. An
    environment failure is a claim that the world is bad. Every exit must make one of those two
    claims or be success** -- and pre-fix, the duration path made neither.

    An earlier revision recorded those as bare line numbers (`667`, `722`, `757`, `753`, `762`,
    `673`) and that was wrong in the worst available way: **`667` still matches the deployed file,
    so a spot-check confirms it, while the other five had drifted** -- they were taken from an
    intermediate revision of the worker and point at unrelated lines today. A stale enumeration in
    which one entry is still correct is worse than one in which none are, because the surviving
    entry is precisely the evidence that stops you looking. That is item 51's corrupted-key shape
    (wrong but well-formed), and it is the same defect item 59's enumeration had.

    **Its two symptoms have one cause, and it is worth not treating them as two bugs.** Because it
    never called `skip_bump`, the file was never retired: `MAX_ATTEMPTS` was unreachable, so it was
    re-selected and re-probed on every pass forever. Because it also never called `env_fail`,
    `ENV_FAILURES` stayed at 0, so it could not trip the two-in-a-pass abort in the pass loop either. Those
    look like two independent oversights and are one: **the path was never classified**, and both
    hatches are reached by classification rather than by position in the code.

    **The ordering pass does not save it, and an earlier reading of this claimed otherwise.**
    Ordering assigns `d=999999` to an unreadable duration, which sorts these files **LAST** -- so
    they never block real work and the library does drain normally. That is exactly what makes this
    quiet: the box looks healthy for the entire time the fault is active. What they do instead is
    survive every pass forever, and **the cost is bounded but permanent** -- once the readable files
    are done and `is_done` excludes them, these are the ENTIRE candidate set, so every pass
    re-probes each one, logs a failure, and exits with `failed>0` and `jobs=0`. For the life of the
    fleet. This is **wasted work, not a stall**, and the distinction decided the fix.

    **The wrong reading was written into the code comment, and its direction is why it had to be
    hunted down rather than left.** The first revision of that comment said these files made every
    pass "abort on them at the two-env-fail check" -- which contradicts the paragraph two above it
    in the same block, and is false, because the counter stays at 0. A comment that is merely wrong
    is cheap; this one was wrong **in the direction of repair**: believing it makes "rewrite this
    path as `env_fail` so it stops aborting the pass" look like the fix, and `env_fail` burns no
    attempt, so it retires nothing -- converting a wasted-work bug into an unbounded one while
    appearing to address the reported symptom. That is item 56's shape (a stale claim that names
    the wrong repair) living in a comment instead of in a test. The comment now states the
    correction explicitly, including that the earlier reading was false and must not be
    reintroduced.

    **The fix, and the retry that makes it safe:**

        # ONE retry first: a single bad read is not a property of the file.
        case "${dur%.*}" in ''|*[!0-9]*) sleep 2; dur="$(src_duration "$src")" ;; esac

        case "${dur%.*}" in
            ''|*[!0-9]*)
                n="$(skip_bump "$key" "$rel")"
                log "  FAILED $rel -- no readable duration (attempt $n/$MAX_ATTEMPTS)"
                return 1
                ;;
        esac

    The retry is load-bearing and is the reason a strike is the right classification here. A
    single failed `ffprobe` read is not a property of the file, and without the retry three
    transient read failures would permanently retire a perfectly good recording. With it, a
    transient costs two seconds and the file proceeds; a genuine source property -- empty,
    truncated, header-only, or a format whose duration `ffprobe` cannot report -- survives the
    retry and is struck. The classification is safe precisely because the environmental causes have
    already been cleared by the time control reaches it: the source's readability is tested first,
    `ffprobe` is executable and `SRC_ROOT` exists and in loop mode is a mountpoint, and the output
    is writable.

    **That ordering is the claim, and it is stated as a shape rather than as numbers** because the
    numbers were all wrong in one direction -- see the recipe below. The invariant is that the
    readability test sits above the duration read, which sits above the retry, which sits above
    both `skip_bump` call sites. An earlier revision of this paragraph gave them as `667`, `712`,
    `717`, `714`, `718` and `763`.

    **Measured 2026-09-24, they are 17 lines low, and the offset is uniform where it was checked
    exactly.** `667` -> `684` (the readability test), `712` -> `729` (the retry) and `717` -> `734`
    (the message) each land **exactly** 17 below. The two naming a `skip_bump` call are within two
    lines -- `714` -> `733`, `763` -> `779` -- so they were approximate when written, or moved a
    little more than once; the recipe settles it and the arithmetic must not be stated more
    precisely than it was measured. The 17 is a 17-line comment-only NOTE later added to
    `ensure_out`, above all of them, which is why the offset is one number rather than six. The
    numbers had been **correct when written**, and that is the point worth carrying: the natural
    reading of a stale number is carelessness, and the correct reading here is item 57's rule --
    *a number is a claim about a length, and a claim about a length has no way to notice that the
    length changed* -- applied to prose instead of to a `sed` range.

    **Why it stayed invisible is item 51's shape.** Nothing reports a rate and nothing reports that
    the same file has been in the failed set for the four-hundredth time; the summary line reads
    `failed=1 jobs=0`, which is a plausible "the library has a bad file" reading and is the reading
    an operator will have. A value that is wrong but well-formed is undetectable downstream, and a
    counter that is merely *plausible* is the same thing one layer up.

    **The guard has a fixture problem that had to be handled in the same change, and it is item
    26's rule turned on the guard.** `job()` now has **two** distinct strikes writing the same
    skiplist, so a guard must tell them apart by their **message** -- one logs
    `-- no readable duration (attempt n/3)`, the other `(attempt n/3); ffmpeg stderr kept at ...` --
    and not by a line number, which is the mistake the paragraph above is about. And the fixture
    must **prove its own duration is unreadable** rather than assume it, because a truncated
    transport stream frequently still reports a format duration; the assertion belongs in the
    harness, the way `/tmp/nc-run23.sh` asserts the opposite property for its own control.

    **That harness has since been rewritten, and an earlier revision of this paragraph was still
    prescribing the rewrite.** It read: the header "currently reads *A merely corrupt .ts returns
    at line 673 before ever reaching skip_bump*", which is false now, so "Rewrite it with the fix."
    Measured 2026-09-24: **that string is absent from the file.** The header now carries the
    rewritten justification, and it is the right reasoning -- *"Pre-#91 a corrupt .ts returned at
    worker.sh line 673 having burned no attempt; that branch now records a strike at line 716,
    which is #91's entire purpose"* -- plus a note flagging the file as SUPERSEDED for the
    #91/#92 questions by `/tmp/nc91-92.sh`, which asserts strictly more on the same path. The
    paragraph was therefore doing the thing this item's own neighbouring passage warns about, one
    level up: **a stale claim inviting work that is already done, which is item 58's false-ABSENT
    direction** -- the one wrong answer that costs you the redone work rather than the missed
    finding. It inherits the same 17-line offset on the numbers it cites, and it will drift again
    for the same reason, which is why the message string and not the line number is the durable
    form.

    **The near-miss worth recording, because the grep that settled it returned a hit.** Searching
    for the quoted sentence outside the file matched **two lines of this session's own tool-call
    transcript** (an auto-mode classifier error log under `/tmp/claude-501/`), because the edit
    that removed the sentence records the removed bytes in its `removes` field. So a hit was found
    for a string that does not exist in any source file -- a grep matching **a record of a
    removal, which reads exactly like a record of a presence.** The tell is that the hit is not in
    a file the string could plausibly live in; the rule is the one this item already carries, that
    the check must be able to express the question, and here the question was "does the harness
    still say this" and the answer came from the wrong artifact entirely.

    **Applied, and what is owed.** The fix is in `configs/transcode/worker.sh` and the file is
    `bash -n` clean. It is **inert until `03-build-state.sh` re-delivers the file**, and
    `03 ... cubox-1` must not run while the box is up (item 3), so it lands after the Phase A
    acceptance pass -- exactly as item 59's reset does. Behavioural validation is owed, and the
    guard it needs is the one described above: a control with a **demonstrably unreadable
    duration**, asserting a strike whose message is the duration one. The pre-fix code passes
    neither -- it records no strike at all on that path -- so this guard does discriminate, which
    item 59's counterpart could not manage on its first half.

61. **The transcode unit had no `TimeoutStopSec`, so every stop of an in-flight job was a
    guaranteed 90-second SIGKILL -- and the first reading of it was "an unexplained stop",
    which is a claim about a *who* that a journal cannot express. The measurement was an
    administrative stop of this project's own making, and separating the provenance from the
    cost is the whole of this item.**

    Measured on cubox-1 (2026-09-24), stopping `cubox-transcode.service` mid-job:

        09:42:01  Stopping cubox-transcode.service - Offline batch transcode worker ...
        09:43:31  cubox-transcode.service: State 'final-sigterm' timed out. Killing.
        09:43:31  Killing process 9943 (timeout) with signal SIGKILL.
        09:43:31  Killing process 9944 (ffmpeg) with signal SIGKILL.
        09:43:31  Killing process 9946 (av:h264:df1) ... through 9966, SIGKILL.
        09:43:31  Failed with result 'timeout'.
        09:43:31  Consumed 2h 16min 23.541s CPU time.
        09:43:47  Starting cubox-transcode.service ...   (16s later, by hand)

    `TimeoutStopUSec=1min 30s`, `KillMode=control-group`, `KillSignal=15` -- i.e. systemd sent
    SIGTERM to the whole cgroup and ffmpeg had not acted on it 90 seconds later. The 90s is
    `DefaultTimeoutStopSec`, because this unit set nothing. `NRestarts=0` afterwards: an
    explicitly stopped unit is not restarted by `Restart=always`, which is correct systemd
    behaviour and is also why the box sat stopped until something started it again.

    The cost, which nothing had priced: **a stop discards the in-flight file** -- the plan's
    risk table accepts that ("a crash loses up to one file's elapsed work") -- **and additionally
    costs 90 seconds of dead time and reports `result 'timeout'`**, so an operator's deliberate
    stop is indistinguishable from a fault in `systemctl status` and in any monitoring. The
    restart then swept the corpse: `sweeping stale temp Futurama_2026-09-23_16-55.mp4.cubox-1.part
    (460062768 bytes)`, 40 minutes of transcoding thrown away, and the job relaunched from zero.
    That sweep working is the recovery path and it is load-bearing; do not remove it.

    **Provenance, because "unexplained stop" was the first thing written down here and it was
    wrong.** A journal records *what* happened, never *who* asked. Four independent readings
    established that the stop was this project's own durability test (item 54), not a fault:

    - **The marker's birth time is `09:02:02`**, the moment the unit first started, and it was
      continuously present until the restart rewrote its mtime at `09:43:47`. So the item-54
      gate `test -e /run/cubox-transcode.started` was **closed** at every save in between --
      **the drop-in did not start the unit at 09:43:47**, and did not fail to stop anything.
      Without `stat -c '%w'` this looked like an open question; `mtime` alone could not answer
      it, because the restart rewrote it and a rewritten marker looks like a new one.
    - **`cubox-state-save.timer` triggered none of the three saves in that window.**
      `LastTriggerUSec=06:10:16` while the service fired at `09:01:59`, `09:03:28` and
      `09:43:32` -- all three were manual `systemctl start cubox-state-save.service`, which is
      what a test does and what a timer never does.
    - **The timer's own `ActiveEnterTimestamp=09:44:26`** -- it had been stopped and restarted,
      which is item 54's documented workaround spelled out in that item and in `transcode-ctl`'s
      header: stop the timer first. That is a fingerprint, not an inference.
    - No OOM, no `cma_alloc`, no kernel kill, and `0 user` logged in.

    **The false reading to avoid, and it is the tempting one: "ffmpeg ignored SIGTERM, so fix the
    worker."** `trap` appears **nowhere** in `worker.sh`, and adding one would not have helped
    anyway -- bash defers a trap until its foreground child exits, and that child is the `timeout`
    wrapping ffmpeg, so the trap would run only once the thing it was meant to interrupt was
    already gone. Making it work means backgrounding the child and restructuring `job()`'s
    signal handling, which is real work against an accepted loss. **The mechanism by which
    ffmpeg failed to act on SIGTERM for 90 seconds is NOT established** -- mid-transcode with a
    `+faststart` NFS output and `-num_capture_buffers 16` is one candidate, a VPU ioctl is
    another, and nothing here separates them. What is measured is the interval.

    **Fixed with `TimeoutStopSec=20` on `configs/transcode/cubox-transcode.service`.** It bounds
    the dead time and keeps the remaining 70 seconds from buying nothing. It does not change the
    work loss, which is accepted. A stop **between** jobs is unaffected: SIGTERM to the cgroup
    kills an idle worker immediately, so this timeout is only ever reached in the case above.

    Two things this leaves standing, both deliberate. **There is no clean shutdown path at all**
    -- the unit has exactly two outcomes on stop, "dies instantly because it was idle" and "SIGKILL
    mid-file", and nothing to put between them without signal handling the worker does not have.
    And **the `.part` is always orphaned on a stop**, recovered only by the next pass's startup
    sweep. That is the same path a real crash takes, so it is one mechanism rather than two, but
    it does mean **a stop is only fully recovered by a start** -- which is why the manual restart
    16 seconds later was not cosmetic.

    **A second occurrence the same day, and it prices what that last sentence costs when nobody
    starts it.** Same administrative stop, a different job, the same interval to the second:

        11:21:02  Stopping cubox-transcode.service ...
        11:22:32  State 'final-sigterm' timed out. Killing.
        11:22:32  Failed with result 'timeout'.
        11:22:32  Consumed 5h 31min 17.747s CPU time.
        12:35:10  Starting cubox-transcode.service ...   (73 MINUTES later, by hand)

    Reproducing the 90s on a different job is what makes it structural -- `DefaultTimeoutStopSec`,
    not a property of that one file -- rather than a single reading.

    **The 73 minutes was measured, and its cause is not the one the documentation implies.** The
    obvious suspect is item 54's workaround (stop `cubox-state-save.timer` before a test), and that
    did happen -- but at **11:39:26**, seventeen minutes too late to explain anything. The mechanism
    was already in place at the instant of the kill, and the save log is the evidence:

        11:13:45  cubox-state-save.service ran      (BEFORE the stop)
        11:22:32  worker SIGKILLed
        11:29:16  cubox-state-save.service ran   <-- ExecStartPost fired 6m44s INTO the gap,
                                                     and did not start the worker
        11:39:26  cubox-state-save.timer Stopped
        12:35:10  restarted by hand, along with the worker

    That 11:29:16 save is a **positive control**: the drop-in's `ExecStartPost` demonstrably ran
    inside the gap, and the gate `test -e /run/cubox-transcode.started` was **closed**. What
    proves it was closed for the whole 73 minutes rather than merely at that moment is the
    marker's **birth time, `09:02:02`** -- this boot's first start -- which no stop changes; a
    stop does not remove it, and had it been recreated the birth time would be later. (Its `mtime`
    is `12:35:10`, i.e. the restart. Birth time is the immutable one, which is this item's own
    lesson about the marker reused one paragraph down.)

    **So item 54's gate is not only an operator-stop gate -- a FAILURE is durable for the boot in
    exactly the same way, and item 54 did not say so.** From the gate's point of view the two cases
    are identical: the marker reads "started this boot" and cannot distinguish a unit that was
    stopped deliberately from one that died. Item 54 priced the benefit (an operator's stop is no
    longer undone every 15 minutes) and this is the other half of the same trade, unstated there.
    Every reviver is off at once -- `Restart=always` does not fire on an administrative stop,
    the drop-in will not fire on anything once the marker exists, and `StartLimitIntervalSec=0`
    means no rate limiter holds it back either. The unit is simply down, and stays down.

    **Detection is therefore pull-based and nothing recovers it**, which is defensible for a batch
    worker -- failing loudly beats silently retrying into a broken environment -- but worth stating
    plainly, because the box gives no other signal: `systemctl --failed` and `05-verify-boot.sh`'s
    ACTIVE arm are the two detectors and both answer only when asked. Jellyfin keeps serving
    normally throughout.

    **`TimeoutStopSec=20` bounds the wait but does NOT remove `Failed with result 'timeout'`**,
    which is worth saying because the fix reads as if it would: ffmpeg still does not act on
    SIGTERM, so the unit still ends `failed`, in 20s rather than 90. The paragraph above is the
    reason -- there is no clean shutdown path -- so the shorter timeout changes the dead time and
    nothing else. Confirmed **loaded and effective on the live box**:
    `systemctl show -p TimeoutStopUSec --value cubox-transcode.service` returns **`20s`**. Spell
    the property `TimeoutStopUSec`; `-p TimeoutStopSec` exits **0** with **empty** output (item 63).

    **The deployed artifact was read rather than assumed, and it agrees with item 54 rather than
    correcting it.** Item 54 already states that the durable artifact is not in question and that
    `cubox-1 prints the gated form`, and asks for exactly that read; the read was done here and it
    holds -- `ExecStartPost=/bin/sh -c 'test -e /run/cubox-transcode.started || exec /bin/systemctl
    start --no-block cubox-transcode.service'`, live for the whole window above. So the 73 minutes
    is **not** evidence of an undelivered fix. It is a delivered fix producing a consequence item 54
    did not price, which is the paragraph above this one and is the whole reason it is recorded
    here rather than there. (What item 54 still owes is narrower and unchanged: whether the chain
    brings the worker up *at boot* needs a reboot to prove.) Item 56's rule still applies to the
    reading itself -- when a guard and its artifact could disagree, read the artifact.

    One observation was left **open, and deliberately not guessed**, in the first revision of this
    item. It is now **closed, by the log line rather than by the mechanism**. The paragraph above
    says the `.part` is always orphaned on a stop and recovered by the next pass's sweep. This stop
    orphaned one too, yet the 12:35:11 pass logged **no** sweep line. The sweep's own `find` was
    verified correct against the live tree in the same session -- it returns the in-flight part, so
    both the glob and the host token are right -- which left "a hand cleanup during the item-61 work
    removed it" or something else, and nothing then separated them. **No fault was demonstrable**,
    and the reason it does not matter is worth keeping: a stale part for a source still in the work
    list is harmless, because the job reopens the same path under `-y` and truncates it -- measured
    here, where the 12:35 job for that same source reused the orphaned name. The sweep is
    load-bearing for reclaiming space on sources that will never be retried, not for correctness.

    **The actor was #98's negative-control run (b), and it names itself.** The sweep is keyed on
    `$OUT_ROOT` and `$HOST`, **not** on `SRC_ROOT` or `STATE_DIR` -- so run (b), which isolated only
    `STATE_DIR=/build/n98-state` and `SRC_ROOT=/build/n98-src`, swept the *real* `/build/out`. Its
    log is still on the box in tmpfs `/build`, and line 10 of it reads:

        2026-09-24T12:03:26Z cubox-1 sweeping stale temp Futurama_2026-09-22_17-00.mp4.cubox-1.part (92536880 bytes)

    i.e. the exact orphan, named, 32 minutes before the 12:35 pass that logged nothing. That pass had
    nothing to sweep **because (b) had already taken it**, and the job it then ran re-created the same
    path under `-y` -- which is the 293,077,040-byte `Futurama/Futurama_2026-09-22_17-00.mp4.cubox-1.part`
    on disk now.

    **What made this closable when the first revision recorded it as unclosable.** That revision looked
    for a message from the actor (`Stopping` names nobody) and for confirmation in the *production*
    log, which structurally cannot carry an event that happened inside another process's pass. The
    fingerprint was in a different log, written by a different run, in a tmpfs that had not been
    rebooted. Same rule as the paragraph below, applied one level out: the question was not "why is
    the sweep line missing" but **"what else could have swept it"** -- and a control run whose
    isolation is partial is a thing that can.

    **The stop fix is durable at both layers, which is the exact regression item 61's own guard comment
    says nothing else would catch.** The guard in `05-verify-boot.sh` carries the warning verbatim:
    *"the unit arrives through the per-device state export: an older export silently restores the 90s
    default, the box keeps working, and nothing else on the fleet would notice until somebody stops a
    job."* Measured 2026-09-24, both layers, by reading the artifacts rather than assuming them:

    | layer | artifact | value |
    |---|---|---|
    | repo | `configs/transcode/cubox-transcode.service:79` | `TimeoutStopSec=20` |
    | delivered | `state/cubox-1/etc/systemd/system/cubox-transcode.service:79` on Backup-NAS | `TimeoutStopSec=20` |

    The delivered copy is **byte-identical rather than regenerated**, and that is what makes the first
    row load-bearing: `scripts/03-build-state.sh:600` does
    `scp -q "$TRANSCODE_SRC/cubox-transcode.service" ...` -- it *copies* the checked-in unit and
    contains no `TimeoutStop=` of its own. The two therefore cannot drift, for item 7's reason, and the
    only way the export can carry a stale value is if it was delivered *before* the fix landed. The
    export's own comment at line 62 (`# 90s is DefaultTimeoutStopSec: ...`) is a second, independent
    confirmation that it is the repo file and not a hand-edit.

    The mtimes settle the timing too: the export was written `Sep 24 14:54` local = **11:54 UTC**, and
    the unit's `ActiveEnterTimestamp` is **12:35:10 UTC** -- so the export the box booted against
    already carried the fix, and the live `20s` reading is that artifact's value rather than a leftover
    from a hand-staged file. (Local-vs-UTC is item 47's trap; the conversion is what makes the two
    comparable at all.)


    **The general rule, and it is item 46's about the instrument applied to a journal: a log tells
    you what happened, so an unexplained event is a claim about a cause that the log structurally
    cannot carry -- and the way to settle one is to look for the fingerprint of an actor, not for
    a message from one.** Here four cheap readings identified the actor while the event itself
    (`Stopping`) named nobody. And the corollary that cost real time: **`mtime` is not identity**
    -- a marker that is rewritten looks exactly like a marker that is new, so a question about
    whether a file *existed* needs its birth time, not its modification time.

62. **The transcode decision block in `05-verify-boot.sh` had a *third* copy of item 46's
    collapse -- an empty `SYNTAX` read as "the file does not parse" -- and it was one of TWO
    sibling sites in the SAME block with the other already fixed. `bash -n` passes and a
    read-through shows nothing, because the code is correct for every input it was written to
    expect. It was found by running the extracted block against a truncated probe.**

    This is the eleventh member of the false-check family (items 8, 26, 28, 29, 32, 35, 37, 40,
    42, 43, 46, 47, 51) and the *second* found inside this one gate. The block is lines
    **778-883**, and the defect was in its first verdict:

        if [[ "$T_SYNTAX" == "ok" ]]; then
            ok  "/etc/cubox-transcode/worker.sh parses"
        else
            bad "/etc/cubox-transcode/worker.sh does not parse (bash -n failed)"
        fi

    **An empty `T_SYNTAX` is not "bad", it is "not reported"**, and the two-armed form cannot tell
    them apart. The probe delivers nine `key=value` lines from one ssh; if it returns
    `PRESENT=1` and nothing else -- the remote command dying partway, which is the shape item 46
    established is reachable on this fleet -- then `T_SYNTAX` is empty and the block announces a
    **hard FAIL against a worker that parses perfectly**.

    **What makes it an item rather than a patch: the identical collapse had already been fixed
    three lines further down.** The empty-`ACTIVE` case carried an explicit `*)` arm reporting
    `unknown`, with a comment saying why. The empty-`SYNTAX` case, in the same `if` chain, did
    not. Fixing one sibling site and leaving the other is how a gate keeps a hole in it -- and
    the hole is invisible in review, because the fixed site is *evidence* that the class was
    considered. Enumerate the whole family (item 36) is the rule, and this block is the cheapest
    possible illustration of ignoring it: the family was five lines long.

    **Fixed with a `case` carrying three arms** (lines 818-822), matching the `ACTIVE` and
    `NRELOAD` arms already in the block:

        case "$T_SYNTAX" in
            ok)  ok  "/etc/cubox-transcode/worker.sh parses" ;;
            bad) bad "/etc/cubox-transcode/worker.sh does not parse (bash -n failed)" ;;
            *)   unknown "whether /etc/cubox-transcode/worker.sh parses could not be read" ;;
        esac

    **The census, recorded here because it is the artifact worth keeping** -- one row per case,
    and each verdict count derived from the block's own branch structure rather than from memory.
    `H="PRESENT=1"`, `AET="AET=Thu 2026-09-24 09:43:47 UTC"`, `STO="STOPTO=20s"` -- every
    `PRESENT=1` body carries `$STO`, and the reason is item 56's rule from the other end: the
    block gained an arm, so every fixture written before it now reads `unknown` and eleven
    previously-green cases go red. The tempting repair at that point is to loosen the block
    rather than to fix the fixtures. Nineteen rows plus the CONTROL:

    | case | input (beyond `H`) | ok | bad | info | unk |
    |---|---|---|---|---|---|
    | `rc255` | `T_RC=255`, empty `T_OUT` | 0 | 0 | 0 | 1 |
    | `empty-probe` | `T_RC=0`, empty `T_OUT` | 0 | 0 | 0 | 1 |
    | `not-enrolled` | `PRESENT=0`, rest present | 0 | 0 | 2 | 0 |
    | `healthy-with-summary` | `SYNTAX=ok ACTIVE=active $AET NRELOAD=no NRESTARTS=0 $STO UPTIME=5000 OUTDIR=/mnt/transcoded SUMLINE=<summary>` | 4 | 0 | 2 | 0 |
    | `summary-not-truncated` | as above, full 11-counter summary | 4 | 0 | 2 | 0 |
    | `syntax-bad` | `SYNTAX=bad` | 3 | 1 | 2 | 0 |
    | `fresh-boot-carve-out` | `ACTIVE=inactive AET= UPTIME=300` | 3 | 0 | 6 | 0 |
    | `never-started-past-15m` | `ACTIVE=inactive AET= UPTIME=2000` | 3 | 1 | 4 | 0 |
    | `active-unreadable` | `ACTIVE=` | 3 | 0 | 3 | 1 |
    | `restarting` | `ACTIVE=activating NRESTARTS=7` | 3 | 1 | 5 | 0 |
    | `needs-daemon-reload` | `NRELOAD=yes` | 3 | 1 | 4 | 0 |
    | `nreload-unreadable` | `NRELOAD=` | 3 | 0 | 3 | 1 |
    | `outdir-none` | `OUTDIR=none` | 4 | 0 | 3 | 0 |
    | `stopto-at-bound` | `STOPTO=1min` | 4 | 0 | 3 | 0 |
    | `stopto-default` | `STOPTO=1min 30s` | 3 | 1 | 4 | 0 |
    | `stopto-slow` | `STOPTO=5min` | 3 | 1 | 4 | 0 |
    | `stopto-garbage` | `STOPTO=infinity` | 3 | 0 | 3 | 1 |
    | `stopto-unreadable` | `STOPTO=` (present, empty) | 3 | 0 | 3 | 1 |
    | **`truncated-after-PRESENT`** | **`PRESENT=1` only** | **0** | **0** | **3** | **4** |

    **The stop-timeout arm gets five rows for one check, and the reason is that it is the only
    arm in the block that PARSES a value rather than classifying a token it was handed.** No
    census of a token can see a parse, so the parse is what the rows are for. Two of them pin the
    *direction* of the comparison -- `1min` passes, `5min` does not -- so a parse that clamped
    everything to 0 and a comparison written the wrong way round each turn a named row red
    instead of all of them green together. The bound is **`<= 60` seconds**, deliberately a bound
    rather than an exact match on the `20s` item 61 was fixed with: an exact match goes stale on
    the next deliberate tuning of the value (item 56), while `!= 90` would false-pass a `5min`
    and `<= 89` protects almost nothing.

    **`infinity` must classify as UNKNOWN and never as bounded**, and the mechanism is worth
    naming because it is load-bearing rather than incidental: `to_secs` takes `n="${p%%[!0-9]*}"`
    and returns 1 when `n` is empty, so a leading non-digit yields `rc=1` with empty output. That
    is the right direction -- **unbounded is the worst answer available and `0` is the best**, so
    folding `infinity` to 0 would invert the meaning of the check. The measured rendering
    vocabulary is `15s 20s 30s 1min 1min 30s 2min 3min 10min`, and the parse is driven against
    all of them; the multi-word form is what `stopto-default` also proves, since it shows the
    parse accumulates across a space rather than stopping at the first word.

    **The mutation test.** An earlier round compared the shipped block against a **patched copy**
    of the pre-fix form -- `block-old.txt` generated in Python rather than rewritten from memory,
    so the comparison was against the form the fix actually replaced -- and got

        block-new (as shipped)   15/15   -- 14 cases + the CONTROL
        block-old (pre-fix)      14/15   -- case 14 ALONE flips

    with the flip quoted from the harness:

        [FAIL] truncated-after-PRESENT   bad=1(want 0) unknown=2(want 3)
                                         missing-needle[parses could not be read]
          bad: /etc/cubox-transcode/worker.sh does not parse (bash -n failed)

    Every one of the other thirteen cases was byte-identical across the two blocks. Those two
    figures are the *then*-current count and are superseded -- `--mutate` now runs eight
    mutations plus the unmutated control against the **20/20** harness, all green:

        [ ok ] unmutated            rc=0  20/20
        [ ok ] syn-collapse         rc=1  red=1      [ ok ] stopto-lenient       rc=1  red=2
        [ ok ] active-collapse      rc=1  red=2      [ ok ] stopto-nobound       rc=1  red=1
        [ ok ] nreload-lenient      rc=1  red=2      [ ok ] no-fresh-carveout    rc=1  red=1
        [ ok ] sub-banner           rc=2  red=0      [ ok ] no-terminator        rc=2  red=0

    The two new ones are the arm's own pair of directions, and both were predicted before they
    were run. `stopto-lenient` rewrites the *unreadable* arm from `unknown` to `ok` -- the
    always-true direction, where the worst evidence earns the best verdict -- and it reds **two**
    rows, because `truncated-after-PRESENT` reaches that same arm with an empty `T_STOPTO`.
    `stopto-nobound` weakens the comparison to `!= 90` and reds **exactly one**: `stopto-slow`.
    `stopto-at-bound` stays green under it, which is the point of having both rows rather than
    two rows asserting `20s`.

    Every mutation fires on its own and on none of the others (item 56), and the CONTROL arm,
    which asserts a **deliberately wrong** expectation and is required to print `[FAIL]`, is what
    makes the 20/20 mean anything (item 45: an always-true control is worse than no check).

    **The census is a second implementation of the same logic and it can be wrong
    independently -- and it has now been wrong twice, in the same way both times.** The first
    time, eight of fourteen rows were wrong on the first attempt while every verdict was right.
    The second time, **five of the five new rows** were wrong while the thirteen rows carried
    over from the first census passed untouched. Both times the counts had been computed from
    memory rather than read off the block's branches, and both times the failure mode was a
    harness reporting FAILs against correct code. The second instance is the more instructive
    because the error was *copied between rows* rather than invented: the new rows were given
    the neighbouring `healthy-with-summary` row's `2 info`, and the true figures are **3** in
    the ok and unknown arms and **4** in the bad one. The reason is worth stating exactly,
    because it is entirely in the block's own `info` calls and none of it is guesswork --
    reading them out of the range gives:

        930  info "transcode output root on this box: ..."     <- unconditional, +1
        932  info "last pass: ..."                             <- non-empty SUMLINE, +1
        934  info "no completed pass in this boot's journal"   <- empty SUMLINE, +2
        935  info "so a freshly booted box legitimately has none. Not a fault."
        926  info "This is item 61: ..."                       <- the bad stop-timeout arm, +1

    So `healthy-with-summary` is `1 + 1 = 2`; `stopto-at-bound`, `stopto-garbage` and
    `stopto-unreadable` are `1 + 2 = 3`; and `stopto-default` / `stopto-slow` are `1 + 2 + 1 = 4`.
    **The empty-summary branch spends two lines where the non-empty one spends one**, which is
    the whole of the discrepancy and exactly the kind of thing a census derived from a
    neighbouring row cannot see. So: **derive the census from the source lines, and treat a
    census mismatch as a claim to re-derive rather than a result to act on.** That is item 26's
    rule ("before believing a check, prove it can express the question") turned on the harness
    itself, for the third time in this file -- item 47's subshell counter and item 54's `/run`
    staging were the other two.

    **Two details for anyone re-running this.** The block is not a standalone shell file: it
    references `T_OUT`, `T_RC`, `CUBOX_IP` and the four verdict functions, so the harness
    supplies stubs (`ok`/`bad`/`info`/`unknown` each increment a counter and append to `V_txt`;
    `remote()` echoes a fixed string) and wraps it in `under_test() { ... }`. The assembly is
    three pieces -- a preamble, the block extracted by marker, and a footer -- concatenated into
    one runnable file, which is what makes the block testable without editing it.

    **This harness now lives in the repo as `scripts/test-verify-transcode.sh`, with `--mutate`
    folded in as the half that matters.** While it was being written it sat under `/tmp/gate/` on
    the Mac, and an earlier revision of this paragraph recorded that as its home -- which is the
    mistake item 39 names: `/tmp` is tmpfs on the CuBox and is cleared on the Mac at the next
    reboot, so a harness guarding the fleet's newest gate cannot live there. The extraction and
    the census were the expensive parts to reconstruct, which is exactly the argument for not
    having to.

    **The general rule, and it is item 46's stated once more because this gate keeps
    re-teaching it: every verdict in a block that reads a remote probe needs three arms, and a
    two-armed `if` over one of those values is a collapse whether or not a sibling site was
    already fixed.** The cheapest audit is not to read the block but to feed it a truncated
    probe -- one line, `PRESENT=1`, and nothing else -- and see what it says. On the pre-fix code
    that is a FAIL; it is never a verdict at all.

63. **`systemctl show -p <Name>` exits 0 and prints NOTHING for a property name that does not
    exist, so "this property is unset" and "I have never heard of that property" are the same
    bytes -- and the wrong spelling was sitting inside the verification command for this very
    deploy.**

    Measured on cubox-1 (2026-09-24), three `-p` names against one unit:

        -p NoSuchPropertyHere   rc=0  bytes=0   []
        -p TimeoutStopUSec      rc=0  bytes=24  [TimeoutStopUSec=1min 30s]
        -p TimeoutStopSec       rc=0  bytes=0   []

    All three exit **0**. The empty output for `TimeoutStopSec` is not "unset" -- there is no
    such property; systemd exposes it as `TimeoutStopUSec` -- and nothing outside the tool can
    tell the two situations apart.

    **What it cost, which is why it is worth an item.** The pending-task text for the item 61
    deploy told the operator to verify the fix with

        systemctl show -p TimeoutStopSec -p NeedDaemonReload cubox-transcode.service   # expect 20s / no

    Followed verbatim that reports the timeout as **absent on a unit where it is set** -- item
    58's false ABSENT, but in the verification of the fix rather than in the fix. And a false
    ABSENT is the direction that makes you redo work already done, or conclude the deploy
    silently failed and run it again.

    This is **item 46's collapse, one layer out from ssh.** There, one exit code had to carry
    *yes* / *no* / *no answer* and could only carry two; here the tool offers **no miss at all**
    for a property lookup, so a typo is indistinguishable from a value. The lesson survives the
    move: the collapse is a property of the interface, not of `ssh`.

    **The working forms**, both of which answer the question the `-p` form only appears to:

        systemctl show cubox-transcode.service | grep -i timeoutstop
        systemctl show -p TimeoutStopUSec --value cubox-transcode.service

    Note what the second returns: `1min 30s`, **not** `90s`. The value is human-rendered, so a
    comparison written against an integer of seconds needs the property or an explicit
    conversion -- which is why the cheap cross-check is the unfiltered dump piped to `grep`,
    since **the name that comes back is the name the tool actually knows.**

    **General rule: where a tool cannot distinguish "absent" from "unknown", do not use its
    output as the authority for absence.** Dump the properties and grep, so the answer carries
    the name with it.

64. **The per-device state export's copy of an artifact is byte-identical to the live box's BY
    CONSTRUCTION, so comparing the box against the NAS proves the delivery worked and proves
    nothing about whether the repo was deployed. The NAS is a distribution channel, not a
    reference.**

    Measured on cubox-1 (2026-09-24), before the item 59/60/61 fixes had been deployed:

        repo   configs/transcode/worker.sh                          63482 B  1349 lines  md5 22af6301c78a593970076dfdaa4b3d8d
        live   /etc/cubox-transcode/worker.sh                       59024 B  1275 lines  md5 8bd389755d45e81913a0f0204ea48626
        NAS    state/cubox-1/etc/cubox-transcode/worker.sh          59024 B  1275 lines  md5 8bd389755d45e81913a0f0204ea48626

    **Two of those three agree exactly, and they are the pair that carries no information.**
    `cubox-state`'s `restore_etc()` rsyncs the export *into* `/etc` at every boot, so the live
    file is a copy of the export by construction and the two can never disagree. A verification
    that compares the box to the NAS therefore returns "identical, all correct" on a box missing
    every one of the three fixes -- and it returns it **confidently**, because the two artifacts
    really are identical.

    The only check that answers "is the repo deployed" is the hash of the **repo's own file**
    against the live one. That is why the verification for this deploy ends on the md5 rather
    than on a size, a timestamp, or a diff against the export: of the three available
    comparisons, two are tautologies.

    **This is item 7's shape one layer out.** Item 7 is about *two copies of a definition* inside
    the repo, held together by a `cmp` assertion; this is about a *downstream copy being mistaken
    for the reference*. Both fail identically -- you end up verifying the thing that is
    guaranteed to agree instead of the thing that can disagree -- and both are caught by asking
    of any comparison: **could these two ever differ?** If not, it is a tautology wearing the
    costume of a check.

    Operationally: for anything delivered through the state export, **the box and the NAS are
    both copies.** Rebuilding the export makes the box match the export, and neither event says
    anything about the repo. Keep the repo hash in the verification, or a deploy can silently not
    happen while every check reports green.

65. **A log file in the worker's `failed/` directory is written at JOB START and removed only on
    success, so its presence reads as "this file failed" on every job that is still running --
    the false-PRESENT mirror of the family, and the one direction that makes you distrust a
    healthy box.**

    Measured on cubox-1 (2026-09-24) immediately after stopping the worker mid-job:

        /mnt/state/transcode/failed/353b1ac8ad43505d7bad809978f98001.log   present, 05:21
        /mnt/state/transcode/skiplist                                     0 bytes
        worker log's last lines                                           job start only --
                                                                          no failure, no pass summary
        md5 of "Futurama/Futurama_2026-09-22_17-00.ts"                    == the log's basename key

    The shard key names the file that was killed. `worker.sh:682` opens the job log **directly in
    `FAILED_DIR`**, and `:769` `rm -f`s it **only on the success path** -- so the directory holds
    an entry for the duration of *every* job, healthy or not, and removes it exactly when the job
    turns out to have been fine.

    **The consequence, which is the operational half and the reason it was worth measuring:
    stopping the worker mid-job does not burn a strike.** Established by the skiplist being 0
    bytes, by the worker log ending on the job-start line with no failure line and no pass
    summary, and by the key matching the killed file. So a deploy that stops the worker, replaces
    the script and restarts is safe to repeat -- and the item-52 `.part` it leaves behind belongs
    to the startup sweep, not to a permanent scar.

    **This is item 51's third shape again: a value that is wrong but well-formed.** There, a
    truncated path that still looked like a path; here, a failure log that still looks like a
    failure. Both are artifacts whose *existence* is being read as a verdict, and in both cases
    the remedy is to ask what produced it and when -- for this one, whether a pass summary
    followed it, and whether the skiplist moved. **A directory whose contents are written before
    the outcome is known cannot be read by listing it.**

66. **`status()`'s "last pass:" line is structurally stale on this fleet, and it can describe a
    DIFFERENT source root than the box is working on. Two independent reasons, both by design,
    and nothing says either out loud.**

    `pass()` writes `$STATE_DIR/run/$HOST.last` at the **end** of a pass (repo `worker.sh:1050`).
    That is the right place for a summary, and on a box whose work list is long it has one
    consequence: **a pass that never finishes never writes one.** cubox-1 owns all 13 sources at
    `TOTAL=1` and each job runs ~90 minutes, so a full pass is ~20 hours of uninterrupted running
    -- and every pass so far has been stopped or killed long before that. Measured 2026-09-24:

        /mnt/state/transcode/run/cubox-1.last   mtime 2026-09-23 18:24:54   (nothing since)
        /mnt/state/transcode/run/cubox-1.job    mtime 2026-09-24 12:35:23   (live)

    So `status()` prints yesterday's summary beside a current heartbeat. **That half is not a
    fault** -- `run/$HOST.job` is the liveness signal and it is correct -- but the two lines are
    read as one report, and the stale half carries no marker saying it is stale.

    **The second reason IS the fault, and it is item 55's shape in a dimension item 55 did not
    cover: isolating `SRC_ROOT` does not isolate `STATE_DIR`.** The record on disk reads

        2026-09-23T18:24:53Z|sources=1 done=0 mine=1 notmine=0 jobs=0 failed=0 skipped=0
                            deferred=0 recent=1 would=1 envfail=0

    with **no `mode=` field**. `sources=1` is the tell: this box's real source root held **13**
    files at that moment. So that pass ran against a **non-default `SRC_ROOT`** -- a scratch tree
    holding one file -- while `STATE_DIR` was left at its default, and it wrote a scratch pass's
    record into the **production** run directory. `status()` labels that `last pass:` and will keep
    doing so until a real production pass completes, which on this work list is a day or more.

    **Which invocation wrote it is NOT isolated, and no mechanism should be derived from the
    guess.** The plan's own item-50 controls used `STATE_DIR=/build/n98-state
    SRC_ROOT=/build/n98-src` and were properly isolated, so something earlier produced this one.
    What is measured is the record, its mtime, and the mismatch between `sources=1` and the box's
    real work list.

    Item 55 fixed its version by putting the **mode** in the record rather than inferring it, and
    that reasoning generalises: **a record carrying only the fields its writer thought to include
    cannot be checked by a later reader.** The same remedy applies one field over -- a record
    carrying `srcroot=` cannot misdescribe a box whose source root has moved, and the `sources=1`
    anomaly would then be self-evident on sight instead of needing an inference to notice it.
    Filed rather than done, because changing the worker needs a state-export redeploy and a
    reboot, and it must not ride the pass that is currently in flight (item 52's lesson).

67. **The plan's own Phase A acceptance gate — "one full pass with all counters non-zero" — is
    UNSATISFIABLE, and it was found by reading the counter code before spending the ~28 h of wall
    clock it would have taken to fail. Four of the twelve counters are structurally zero on any
    pass; two more are zero exactly when the pass is healthy. This is item 50's shape at the level
    of the project's own contract, and it is the first member of the family that is wrong in the
    *work-wasting* direction rather than the trust-wasting one.**

    The gate is written in **two homes** -- `README.md` ("What remains is **the acceptance gate**:
    one full pass with all counters non-zero and no `GAP`") and the approved plan's Verification
    section ("**Phase A acceptance gate before Phase B:** one full pass with all counters non-zero
    and no `GAP`") -- which is item 7's shape: one claim, two copies, and a correction that must
    land on both or they drift. It has now been corrected on both, and the corrected form is the
    identity below.

    **The proof is four reads of `configs/transcode/worker.sh`, every line number re-derived
    verbatim (item 58).** The execution pass is a single loop over the candidates:

        1000        if [ -n "$LIMIT" ] && [ "$n_jobs" -ge "$LIMIT" ]; then
        1001            n_defer=$((n_defer + 1))
        1002            continue
        1003        fi
        1004        if [ "$MODE" = "--dry-run" ]; then
        1012            n_would=$((n_would + 1))
        1013            continue
        1014        fi
        1015        job "$rel" "$key" ""
        1017            n_jobs=$((n_jobs + 1))
        1019            n_fail=$((n_fail + 1))

    and `MODE`/`LIMIT` are parsed at the top as

        70    MODE="${1:-loop}"
        71    LIMIT=""
        73        --limit) LIMIT="${3:-}" ;;

    **`would` and `jobs` cannot both be non-zero in one pass, and that alone is fatal to the gate.**
    Line 1004's branch increments `n_would` at 1012 and **`continue`s at 1013**, so it never reaches
    `job()` at 1015 -- and the branch that *does* reach `job()` is the one where `n_would` is never
    touched. The two counters are disjoint by construction, in every mode, on every input. "All
    counters non-zero" therefore demands a single pass that is simultaneously a dry run and a live
    run. **This is not a small-library problem or a this-week problem; it is structural.**

    **Three more are zero for reasons that have nothing to do with the pass at all.**

    | counter | why it is structurally zero |
    |---|---|
    | `would` | only set on the `--dry-run` branch (1012), and the unit runs `worker.sh loop` -> `MODE=loop` (70), so `would=0` in production, always |
    | `deferred` | only set under the `LIMIT` test (1000), and `--limit` is parsed **only as `$2`** (73) -- the unit's `ExecStart` passes no `$2`, so `LIMIT=""` (71) and the branch is unreachable |
    | `notmine` | only set at 959 when `owns` fails; with one box enrolled, `TOTAL=1` and `MY_INDEX=0`, so every listed source is owned. It becomes reachable only once cubox-2 is enrolled |
    | `failed` | **`failed>0` means a job FAILED.** Demanding it non-zero demands a failure as the evidence of success |

    The last row is the one worth stating plainly, because it is not merely unsatisfiable but
    *inverted*: a gate whose passing condition includes a failed job would be satisfied by the
    fleet doing damage. Two further counters -- `done` and `skipped` -- are zero precisely on a
    healthy first acceptance pass, for the same kind of reason: `done` is zero *because this is the
    pass that produces the artifacts*, and `skipped>0` requires a source to have burned all
    `MAX_ATTEMPTS=3` strikes, which is a fault. So on the pass the gate certifies, six of the
    twelve counters are legitimately zero and at most `sources`, `mine`, `jobs` and `recent` can be
    anything else.

    **What replaces it: a conservation identity, which is checkable on every pass forever.** The
    selection pass (952-971) puts every listed source in exactly one bucket -- `notmine`, then
    `mine` split into `done`, `skipped`, or a candidate -- and the execution pass (995-1019) puts
    every candidate in exactly one bucket. So a **completed** pass must satisfy both:

        sources  =  mine + notmine
        mine     =  done + skipped + deferred + jobs + failed      (live pass)
        mine     =  done + skipped + deferred + would              (dry run)

    (`recent` is deliberately outside both: `-mmin +"$RECENT_MIN"` excludes those files from the
    listing the counters are built from, so `sources` and `recent` are disjoint by construction and
    `sources + recent` is the whole `.ts` set.)

    Checked against a real recorded pass rather than a constructed one -- the #98 negative-control
    dry run:

        sources=1 done=0 mine=1 notmine=0 jobs=0 failed=0 skipped=0 deferred=0 recent=1 would=1 envfail=0
        1 = 0 + 0 + 0 + 1        (dry-run form)      ok
        1 = 1 + 0                                    ok

    **Two things the identity is, and one it is not.** It is exact -- an equality, not a threshold,
    so it cannot be satisfied by a large library or broken by a small one. It is a **wiring** test:
    it says the counters are connected to the branches they claim to count, and it fires on the
    single most likely defect in that machinery, which is a counter incremented on the wrong side of
    a `continue`. It is **not** a measure of work done -- that question is `jobs` (live) or `would`
    (dry), asked separately, and the two are never both meaningful at once.

    **The honest caveat, and it is the same shape as the fault being fixed: the identity holds only
    for a pass that ran to completion.** The execution loop carries an early `break` on two
    environment failures (item 59's mechanism), which leaves candidates in `ordered` that no bucket
    counted -- so on an aborted pass the identity legitimately does not balance, and **an aborted
    pass must be graded as its own outcome rather than by this test.** That is the three-valued
    convention again: `envfail>0` is neither pass nor fail, it is "this pass did not run to
    completion, and the counters cannot be read." Do not "fix" a non-balancing aborted pass by
    adding a sixth bucket.

    **The general rule.** Item 50 established that *for every bound, ask what it bounds -- the ask
    or the watchdog*, and that a window nothing can satisfy is not a strict check but a guaranteed
    failure that reports. This is that rule applied one level up, to the **acceptance criterion
    itself** rather than to a check inside the code: a gate is a claim, and a claim about counters
    is a claim about the *branches* those counters live on. Before adopting "all counters non-zero"
    as an acceptance signal, the question is not "is the library big enough for that" but **"can
    these counters ever be non-zero together, in the mode the unit actually runs?"** -- which is
    answered by reading the branches, costs four greps, and here would have cost a full pass's
    wall clock to discover the other way. And the corollary that distinguishes this from the rest
    of the family: **an always-true gate wastes trust, an always-false gate wastes work.** This one
    is the second kind, and the work it wastes is measured in tens of hours, because the only way
    to reach its verdict is to run the whole job first.

    **#101 -- RECONCILED 2026-09-24. The two halves of the acceptance gate are the worker's
    identity above and `11`'s own partition assertion below, and they are NOT the same
    equation.** The second half is `scripts/11-transcode-verify.sh` lines **761-773**:

        761    BUCKET_SUM=$(( C_DONE + C_PEND + C_EXH + C_REC + C_UNK + C_DUP + C_GAP + C_LAG ))
        762    if [ "$BUCKET_SUM" != "$C_TOTAL" ]; then
        ...
        773    fi

    It runs **before any verdict is printed** and exits **2** -- "incomplete", a fault in the
    script rather than in the fleet. The ordering is the point: `11`'s most load-bearing output
    is the **absence** of a `GAP`, and an absence means nothing unless every source is provably
    in exactly one bucket. A classifier that silently dropped one prints no `GAP` and reads
    perfectly healthy. That this is fatal rather than a warning is safe because of one line
    above it: `$SORT -u "$T/key" > "$T/key.u"` (584) dedupes the key list, so `C_TOTAL` is a
    count of *distinct* relatives and cannot overcount against the per-line increments.

    **The three differences live in `11` itself, at lines 775-790, and are deliberately NOT
    restated here** -- two copies of one rule drift, which is item 7's whole subject, and this
    gate has already been bitten by that once (its own claim had two homes and both needed
    correcting). The pointer is the deliverable; read it there.

    **Two counters that must stay OUT of that sum, and both are the natural thing to add when
    extending the line.** `tiny` is an **annotation, not a bucket**: an undersized output
    increments it and then **falls through to the owner loop**, so it is *already* counted once
    -- folding it in double-counts it, and since this tree holds **twelve** undersized mp4s
    from a prior silent failure, the assertion would then fire on **every single run**.
    `orph` is **outside the universe entirely**: it counts outputs with no source, and the
    partition is over the SOURCE list. Both are traps in the same direction -- each reads as a
    bucket, each is named like a bucket, and adding either produces a gate that fires on a
    perfectly healthy fleet.

    **The guard lives in `scripts/test-transcode-verify.sh`, Part 3, and it was proven capable
    of failing before it was believed (item 26).** It drives the block with nine counter
    vectors -- four that must stay silent (including one where `tiny` and `orph` are as large
    as the list, proving they are ignored rather than merely small) and five that must fire --
    plus a control that the reporter *can* report RED. The block is extracted **by marker**
    (`/^BUCKET_SUM=/{f=1} f{print} f && /^fi$/{exit}`), never by line range, and the extraction
    is guarded by a required-marker loop so a truncated read cannot grade a fragment and report
    green (item 57). Discrimination was measured, not assumed, on throwaway copies with each
    mutation **proven to have landed** by a diff-line count before its output was graded:

    | mutation | rc | RED | which vectors fired |
    |---|---|---|---|
    | **M0** no mutation (control) | 0 | 0 | none -- the machinery manufactures no red of its own |
    | **M1** `BUCKET_SUM + C_TINY` | 1 | 3 | exactly the two tiny-bearing silent vectors and the "tiny folded in" one |
    | **M2** `BUCKET_SUM + C_ORPH` | 1 | 3 | exactly the orph mirror of M1 |
    | **M3** `!=` -> `==` | 1 | 10 | all nine vectors plus the control -- unavoidable, it inverts every verdict |
    | **M4** `exit 2` -> `exit 0` | 1 | 5 | exactly the five must-fire vectors; the silent ones untouched |

    Two things that measurement cost, both worth carrying.

    - **The first M3 never landed, and it is the reason a mutation must be proven to have
      landed.** The program scoped its substitution to the `BUCKET_SUM=` line -- but `!=` is on
      the **next** line, so the mutation was a no-op and the run reported `rc=0, RED=0`. Had
      that been read as "the suite has a blind spot", a blind spot that does not exist would
      have been written into this file. Isolated by `cmp -s` plus a `sub()` tested in
      isolation against the window; the working form is a window mutation that opens on
      `^BUCKET_SUM=`, acts on `!=`, and closes on `^fi$`.
    - **The guard's own control was coupled to the subject's inputs and went red for the wrong
      reason.** The control reused vector 1's arguments, which carry `tiny=2 orph=5` -- so under
      M1/M2 the control's vector *fired*, its expectation of `2` became satisfied, `pt_chk`
      printed `ok`, and the control tripped its own else-branch. It went red, but the control
      exists to prove `pt_chk` **can** report RED, and a control that re-tests the subject's
      inputs is not an independent probe of the reporter. Fixed by giving it a tiny/orph-neutral
      vector; the M1/M2 red counts dropping from 4 to 3 **is** the fix, since those mutations are
      now caught solely by the vectors that exist to catch them.

    **And a hazard in the harness that made the first version an always-true reader of a correct
    block.** A bare redirection is its own **null command with exit status 0**, and a newline
    silently detaches it:

        out="$( ( exit 2 ) <newline> 2>&1 )"   ->  rc=0    <- wrong, and silently so
        out="$( ( exit 2 ) 2>&1 )"             ->  rc=2
        out="$( ( exit 2 ) <newline> )"        ->  rc=2

    Measured on bash 3.2.57. The redirection must share a line with the construct it redirects,
    and the shipped Part 3 carries that as a comment because the natural formatting is the
    broken one. It reported `rc=0` for **every** vector -- a gate that could not express the
    question, inside the harness written to prove the gate could.

    **The general rule, and it is this item's own rule turned on its own remedy.** Item 50 says
    to ask what a bound bounds rather than what it reads like; item 26 says to prove a check can
    express the question. Applying both to the *acceptance gate* produced the identity -- and
    applying them to the *guard for the identity* produced three separate wrong harnesses in a
    row, each of which passed while proving nothing. **A gate is only as readable as the worst
    instrument in the chain that certifies it**, and the instrument that certifies a gate is
    usually one nobody thought to test.

68. **`worker.sh --status` blocks for up to an hour on the pass lock, so the one command that
    reports what the box has done cannot answer while the box is doing it. `--help` and
    `--showconf` block identically, and with them the entire read-only surface of
    `transcode-ctl`. This is the third defect in the `--status` path -- item 55 mislabelled its
    record, item 66 showed the record itself is stale and can name a different source root --
    and the first that makes the tool *unavailable* rather than wrong.**

    **The structure, and it is four lines apart.** The lock is taken at top level, before
    `main` is ever called:

        1337    mkdir -p /run/lock
        1338    LOCK=/run/lock/cubox-transcode.lock
        1339    if ! exec 9>"$LOCK"; then
        1343    if ! flock -w 3600 9; then
        1348    main
        1349    exit $?

    and **every mode is dispatched inside `main`**, so nothing can reach its arm without the
    lock already held:

        1276    case "$MODE" in
        1277        -h|--help)
        1297        status|--status) status ;;
        1298        showconf|--showconf|show-config) show_conf ;;

    `--status`, `--showconf` and `--help` read a file, read a config and print a comment block.
    None of the three can corrupt another instance, and all three wait on a lock held for the
    duration of a pass.

    **Measured.** `ssh cubox-1 '... worker.sh --status'` was run while a pass was in flight and
    did not return within the 120 s tool timeout, printing nothing on either stream. That is
    `flock -w 3600` behaving exactly as written: the deadline is an hour, and a pass here is
    ~20 hours of jobs, so the practical wait is "until the pass ends". The consequence is
    recorded rather than inferred -- **the pass counts in item 67 had to be read out of the log
    directly, because the tool that owns those counters would not answer.** That is also where a
    verification grep was written from memory twice and caught twice (item 58); the lock is why
    there was a temptation to reach for the log at all.

    **It propagates through the documented control surface.** `transcode-ctl` delegates rather
    than reprints, deliberately (its own comment: *"The worker owns this output. If it disagrees
    with what an operator expects, the fix belongs in worker.sh, not in a wrapper"*), so

        145        exec "$WORKER" --status
        149        exec "$WORKER" --showconf

    means the wrapper inherits the block exactly. There is no second entry point that still
    works.

    **The sting: the blocked read is the acceptance gate's own read path.** `pass()` writes
    `run/$HOST.last` at the end of a pass (`1050: > "$STATE_DIR/run/$HOST.last"`) and
    `status()` reads it at `1245: last="$STATE_DIR/run/$HOST.last"`. The corrected Phase A gate
    is a conservation identity over the counters in that file -- so the one command that can
    show the gate passing is the one command that will not run while the pass that could
    satisfy it is running. Waiting for the pass to end and then asking is the only sequence the
    tool permits, which is precisely the sequence in which nobody needs to ask.

    **Do NOT fix this by shortening `-w`, and the artifact already says why.** The comment above
    the lock (1317-1320) reads:

        # Serialise against a manual run overlapping the service. flock -w rather than
        # -n on purpose: a blocking lock keeps the unit active (running) while waiting,
        # so a stale holder never produces a restart storm or a start-limit-hit dead
        # unit -- which would look identical to a unit that was never enabled.

    That reasoning is correct, and it is correct **for the modes that need serialising**. It was
    never applied to the read-only modes, which is the whole of the defect: the lock's timeout
    was reasoned about, and the lock's *membership* was not. Shortening `-w` would trade this
    for a restart storm on the unit; the bug is that lock-free modes are in the lock.

    **The fix is a carve-out of exactly three arms, not "make the lock optional".** `--help` and
    `--showconf` compute nothing; `--status` reads three files (`run/$HOST.last`, the heartbeat
    `run/$HOST.job` at `1262`, and the skiplist) that a concurrent pass either has not touched
    yet or has already finished writing atomically. All three are safe to run unserialised and
    should be dispatched **before** the lock is taken. The two modes that must keep it are not
    incidental:

    - **`--probe-run`** (`1299-1306` does `validate_total`, `ensure_out`, then `probe_run`)
      opens `/dev/video2`. Item 52 measured what happens when a second process takes the encoder
      under a running measurement -- it invalidated a run and had to be reproduced
      byte-for-byte to exonerate the contention.
    - **`--dry-run`** (`1307`) runs a full selection pass. It claims nothing durable, but it
      shares `STATE_DIR` and reads the whole source tree.

    `loop` and `once` are the reason the lock exists at all. So the rule to encode is *which
    modes are read-only*, not *whether the lock is wanted*.

    **One correction, recorded because it was carried as an open question and resolved to
    something else.** An earlier note flagged the second `case "$MODE" in` at **1041** as a
    second dispatch site that a fix would have to account for. It is not one: 1041 is inside
    `pass()` and maps `$MODE` to the `runmode` variable for the run record (item 55's fix). There
    is exactly **one** dispatch site, at 1276. The fix is smaller than that note implied, and the
    note must not be written into this file as though it were true -- which is item 26's rule
    turned on a reviewer's own summary rather than on code.

    **The fleet gate is unaffected, and that is worth keeping true.** Nothing in
    `05-verify-boot.sh` invokes `--status`; item 62's block takes its data from `systemctl show`
    and the boot's journal. If that ever changes, the gate acquires this defect and acquires it
    silently, because a check that hangs reports nothing -- item 46's second fault in a new
    place.

    **How the contention was established, and what was not measured.** There is a live reading of
    the hang (no return in 120 s, nothing flushed, while the unit was `active` and its log was
    advancing) and there is a source-level proof (`flock -w 3600` at 1343 precedes `main` at
    1348; dispatch is at 1297 inside it). A `/proc/locks` read against the lock's inode was
    **never taken** -- the Bash classifier was unavailable during the session that found this
    and the command was not run rather than reshaped to fit. Do not upgrade one of those to the
    other in either direction: the hang alone admits item 46's alternatives (a stalled session, a
    sleeping Mac), and the structure alone is a reading of the code. Together they are
    conclusive; separately neither is.

    **The guard belongs in the same change (item 56), and its fixture problem is item 62's.**
    The assertion is behavioural -- hold the lock, run `--status` under a bound, require it to
    return -- against a substituted `LOCK` path in a throwaway tree, because the live lock is
    held by a real job. A guard that greps for the carve-out in the source is satisfied by the
    comment that explains it, which is the always-true shape. And item 58 governs the pattern:
    take the strings out of the artifact rather than retyping them.

    **It must not ride the in-flight pass**, and it lands through the state export like every
    other worker change (item 59/60). Until then the workaround is the one this session used:
    read the log, and expect `--status` not to answer.

    **The general rule: a lock's membership is a separate claim from its timeout, and only the
    timeout gets reviewed.** `flock -w 3600` was chosen deliberately and is right; what nobody
    asked was which callers the lock was for. When a mutex is taken at a point structurally
    outside the dispatch that needs it, every mode inherits it, and the modes that inherit it
    wrongly are the ones whose entire purpose is to be answerable while work is in progress.
    Ask of any lock not "how long does it wait" but **"who is waiting, and does that caller
    actually conflict with the holder?"** -- the read-only modes here conflict with nothing, and
    they were the only modes whose value depended on not waiting.

69. **The retirement of the bare-metal Jellyfin server was implemented as "stop installing", and
    on the native path that is not the same as "is not present" -- the scratch tree is REUSED --
    so the image would have booted the very server every source file said was retired. The first
    fix for that was itself incomplete, and the shape of the incompleteness is worth more than
    the bug: the removal's GATE WAS NARROWER THAN ITS OWN BODY, and the package it purged was
    named something else again. Three spellings of one thing inside a single block, and the
    build went green with 60 MB of it still in the image.**

    **The measurement (cubox-1, 2026-09-25).** The step-10 tree gate passed, the build printed
    `=== NATIVE BUILD OK ===`, and the tree still contained: `jellyfin-web` and `jellyfin-server`
    both `install ok installed` (10.10.7+deb12), 60 MB of web assets under `/usr/share/jellyfin`,
    `/usr/share/doc/jellyfin-{web,server}`, `/var/{lib,cache,log}/jellyfin`,
    `/etc/apt/sources.list.d/jellyfin.sources`, `/etc/apt/keyrings/jellyfin.gpg`,
    `/var/lib/apt/lists/repo.jellyfin.org_*` and `/var/lib/dpkg/info/jellyfin-*`.

    **The mechanism is threefold, and only the first is about Jellyfin.** (a) The retirement
    stopped INSTALLING; the native path reuses `$TARGET` whenever `/etc/debian_version` exists
    (`native-build-worker.sh` step 4), so a tree that already had the server kept it. (b) The
    removal block that was added for that reason gated itself on `/usr/bin/jellyfin`,
    `/usr/lib/jellyfin` and the enable symlink, removed six paths, and purged a package called
    `jellyfin` -- which does not exist, because upstream splits the suite into `jellyfin-web` and
    `jellyfin-server`. One block, three vocabularies, no agreement between them. (c) A stock
    `jellyfin-ffmpeg7` (32.6 MB) had arrived as a DEPENDENCY of `apt install jellyfin` and was
    never installed by provisioning at all, so it was pure drift that only a reused tree could
    carry.

    **The rule for the fix: a gate whose job is to decide whether to clean must not be able to
    disagree with the cleaning.** Both now derive from ONE list in one place. Better still, the
    gate does not enumerate the forbidden at all -- it enumerates what is ALLOWED
    (`/usr/lib/jellyfin-ffmpeg-v4l2`, the single jellyfin-named thing this fleet keeps) and fails
    on everything else. **A block-list can only forbid what someone thought of; an allow-list
    fails closed on what nobody did.** The tree gate now also carries a `dpkg` half, because
    `find` cannot see a package that is still installed but whose files were already deleted by
    hand -- which is exactly the state the first attempt produced.

    **Prove a gate in both directions or it is decoration.** The scan was run against the clean
    tree (empty, and the `-v4l2` exception not tripped) and then against the same tree with
    `/usr/share/jellyfin` and `/var/lib/jellyfin` planted in it (both caught). A gate that has
    never been seen to fail is a comment with syntax.

    **There is a SECOND delivery path, and it undoes the first.** The image is not the only thing
    that writes `/etc` on this fleet: `restore_etc()` in `configs/state/cubox-state` does
    `rsync -a "$STATE_DIR/etc/" /etc/`, wholesale. cubox-1's per-device state export carried
    `etc/jellyfin/`, `etc/systemd/system/jellyfin.service.d/`, an ENABLED
    `multi-user.target.wants/jellyfin.service` and `var/lib/jellyfin/**` -- so every boot would
    have restored into the live `/etc` precisely what the new image had just removed, leaving the
    unit enabled against a binary that no longer exists. **When a thing is retired, ask which
    paths deliver it, not just which files contain it.** The cure was already latent in
    `03-build-state.sh`: it preserves only `etc/ssh`, `etc/fstab` and `transcode/`, so re-running
    it drops everything else -- which is why the residue was on cubox-1 only, whose export
    predates the retirement, and never on cubox-2, whose export was built after it.

    **And the scan that was supposed to find all this reported CLEAN while the files sat there.**
    QTS is BusyBox: its `find` has no `-iname` and no `-maxdepth`, and the unsupported expression
    makes it print usage to stderr and exit -- so with `2>/dev/null` the caller sees an empty
    result, which is indistinguishable from "nothing found". Item 8 warns about BusyBox `find`;
    what is new here is the DIRECTION of the failure. A verification scan fails in the direction
    that reads as success, and this one was one redirect away from certifying a tree it had never
    examined. **Never write a scan for the tool you are used to; confirm the tool implements the
    expression, and prefer an expression whose failure is loud.** The re-run used `-name`.

    **Hours later the identical defect turned up in a checked-in gate, pointed the other way.**
    `02-prepare-pxe.sh --deploy` counted the extracted tree with
    `find nfsroot.new -mindepth 1 | wc -l`, to prove the swap was about to promote a complete
    rootfs. BusyBox v1.01 on that NAS has no `-mindepth`, so the option made find print usage to
    stderr and exit; `2>/dev/null` discarded it; `wc -l` counted the empty stdout and returned 0;
    and the floor below refused the deploy. The gate's own sentinel test -- two paths in two
    different top-level trees -- had ALREADY PASSED on that same tree, so the two halves of one
    check disagreed with each other and the wrong half won. Measured against that complete
    extraction: `-mindepth 1` gave 0, plain `find` gave 33117, and both sentinels were present.

    The lesson is in the pairing, and it is not just "BusyBox". **One unsupported option produces
    a FALSE NEGATIVE in a scan and a FALSE POSITIVE in an assertion** -- one direction ships a bad
    tree, the other blocks a good one, and both are silent. An unsupported option is not a quirk
    to memorise; it is a tool answering a question it did not understand, and the
    discard-the-error habit (`2>/dev/null`) is the thing that converts that non-answer into an
    answer. Both sites now use a plain `find` whose failure mode is a negative count that still
    trips the floor, and the count path now states out loud that the COUNT is the suspect when the
    sentinels were found -- because that failure sends the next reader to the tarball, which was
    never the problem.

    **Finally, the same class bit the emulated path in a different file.** Adding the equivalent
    gate to `06-build-jellyfin.sh` introduced a syntax error hundreds of lines away, because that
    block sits inside the single-quoted body of `run_in_rootfs` and the new comment contained
    apostrophes plus a pair of single quotes around the find pattern. That is item 25 exactly,
    one file over, and the tell is the same: the error names a line that has nothing wrong with
    it.

70. **The deadlock's fix was recorded as settled by inference, and the first controlled comparison
    falsified it: raising the VPU encoder's capture pool does not merely make the failure rarer, it
    REMOVES it on the file tested — 16 deadlocks and 64 completes, same source, same box, same day,
    one token different. Two predictions made from the earlier data were both wrong, and the second
    was wrong in the direction that would have stopped the fix from ever being tried. Running
    alongside it, the operator's own hypothesis about garbled recordings was CONFIRMED as a real
    second fault and CONFIRMED as irrelevant to this one: the sources carry deterministic bit
    errors, and the successful run carries the same corruption rate as the deadlocking ones.**

    **What was claimed, and on what evidence.** Item 52 established the mechanism and left
    `-num_capture_buffers 16` as the fix. `worker.sh`'s header then went further and stated that
    "raising the pool does not remove the condition, it only makes it rarer". That sentence was
    INFERENCE, and it is the kind that reads as a finding: what had actually been measured was
    pools of 4 and 16 — 4 deadlocks, 16 does not (on a 65 s tail clip), and 16 *does* deadlock on
    full-length content, which is what the next five jobs demonstrated. Everything about 32 and 64
    was extrapolated from those two points. The header was, in effect, extrapolating a curve
    through two samples and quoting the extrapolation as a measurement.

    **The controlled comparison.** cubox-1, `Futurama_2026-09-19_10-30.ts`, the full 1800 s
    episode, the same day, with only the pool size changed:

    | arm | verdict | rc | wall | last frame | drain warnings | corrupt frames | artifact |
    |---|---|---|---|---|---|---|---|
    | **16** | **DEADLOCK** | 137 | 9199 s (hand-killed at the cap) | 44987 | 1 | 234 | **1,019,215,920 B, no `moov`** |
    | **64** | **COMPLETED** | 0 | 5588 s | **44989** | **0** | 229 | 1,020,909,188 B |

    Both arms produce a file of about a gigabyte. The 16-buffer one is present, unplayable, and
    carries no `moov` at all — which is the reason `verify_artifact()` checks six things rather
    than one, and the reason "an artifact exists" has never been the done-test on this fleet. The
    deadlock stops two frames short of where the *successful* arm ended — 44987 against 44989 — and
    it stops at the same frame every time (44987 for this file across two independent runs);
    `09-19_11-00` deadlocked at 44979 on **both** boxes. Note what that is and is not: the two
    figures that agree are both FAILURES, and the only thing the success establishes is that the
    encoder had two more frames in it. A "stops N frames short of EOF" rule is not available here,
    because ffmpeg's final output frame index does not equal `duration x fps` on any of these
    sources (45019.5 predicted against 44989 reached).

    **And it replicated twice more, on the production path.** The first comparison was a diagnostic
    harness with hand-set arguments; the confirmations came from the worker itself, on both boxes and
    two further sources, each file compared against its own failing run:

    | file | at 16 | at 64 |
    |---|---|---|
    | `09-19_10-30` | arm: DEADLOCK frame 44987, artifact had no `moov`; worker attempt 2: **cap-killed** | **published, 5496 s** — 1,022,894,912 B, `duration 1000/1000` |
    | `09-25_16-55` | **DEADLOCK, stall-killed** at frame 44974 | **published, 5403 s** — 1,022,582,332 B, `duration 1000/1000` |
    | `09-19_11-00` | **DEADLOCK at frame 44979 on BOTH boxes**; attempt 2 stall-killed | **published, 5418 s** — 1,095,660,187 B, `duration 1000/1000` |

    So the tally is **three sources, three 16-buffer deadlocks, three 64-buffer publishes**, spanning
    a same-day adjacent comparison, a production re-run on the other box, and a file that failed on
    both boxes independently. That is n=3, and it changes the recommendation from "the pool size at
    which the failure stopped once" to "the pool size at which three files that each deadlocked at 16
    all completed" — while still not being proof about a source nobody has tried. All three were also
    **rescued from the permanent skip list**: each sat at 2/3 strikes, one failure short of
    retirement, and `is_done()` is tested before the strike test, so a published artifact retires the
    ledger entry's power without the entry disappearing. Anyone auditing the skiplist will still see
    them; the correct reading is that a `done` file's strikes no longer matter.

    **The memory prediction was falsified, and it was the load-bearing one.** Arm 64 had been
    predicted to be unallocatable: item 52's CMA measurements show a single 1080p job holding
    `CmaFree` at 12 kB of a 262144 kB pool for the whole run, and ~200 MB of capture buffers on top
    of that looked impossible. Measured instead: peak RSS **136,120 kB at 16** and **135,180 kB at
    64** — identical to within 1% — with `CmaFree` at 0 kB during *both* runs and ~52 MB returned
    after a clean exit. The pool is not where the memory goes, and the run that "could not be
    allocated" allocated and encoded normally for 93 minutes. **A capacity argument is the easiest
    kind of prediction to make and the easiest to be wrong about, and it is the kind that gets used
    to cancel the experiment: had it been trusted, the fix would have been ruled out by arithmetic
    instead of tested.**

    **Corruption: a real second fault, and not this one's discriminator.** The operator reported
    that the DVB-T stick on Storage-NAS had stopped recording on its second tuner, that the driver
    is hand-built against real kernel source to run on QTS at all, and that recordings might be
    damaged. Measured across full-length runs at 16 buffers: 259, 241, 231 and 213 corrupt decoded
    frames on four different files, 4.7–5.7 per 1000 — while `Continuity check failed` is **0** and
    `Packet corrupt` is **0–2**. The container is intact and the damage is inside the H.264
    payload, which is the bit-error signature of a marginal tuner through a hand-built driver, not
    of packet loss. Reproducibility across independent processes and different boxes settles the
    rest:

    | file | box | run | corrupt | terminal frame |
    |---|---|---|---|---|
    | `09-19_10-30` | cubox-1 | worker attempt 2 | 231 | **44987** |
    | `09-19_10-30` | cubox-1 | arm 16 | 234 | **44987** |
    | `09-19_11-00` | cubox-1 | worker attempt 1 | 213 | **44979** |
    | `09-19_11-00` | cubox-2 | worker attempt 2 | 215 | **44979** |

    The terminal frame is identical and the count agrees to ~1%: the errors are burned into the
    source, deterministic, and not introduced by the pipeline. **The operator's domain hypothesis
    was right.** And it was still not the cause here, which the success sample says outright: arm
    64 completed with **229** corrupt frames, squarely inside the deadlocking files' 213–259 range.
    Success and failure carry the same corruption rate, so corruption does not predict the deadlock
    and the deadlock does not require corruption. **Two faults that present in the same place are
    still two faults**, and the one that is confirmed real can be the one that is not responsible —
    a corrupted source is a better story than a driver bug, and it would have absorbed the
    investigation if it had been allowed to.

    **The confirming sample arrived the next evening, and it arrived at 16 buffers.** cubox-2 took
    `09-25_17-25` — 2100 s, the longest source on the fleet — to completion at
    `-num_capture_buffers 16` and published it: `verify: ok -- 1162.3 MiB, duration 1000/1000 of
    source, audio=1`, 6471 s wall. The retained log reads **308 corrupt frames over 52457 frames =
    5.9 per 1000**, which is at the TOP of the deadlocking files' 4.7–5.7 range. So the answer to
    the question that had never been answerable is that a successful full-length run is not less
    corrupt than a failing one — it is *more* corrupt than three of the four. Corruption does not
    discriminate here: not marginally, not at all.

    **That same run also says 16 is not uniformly fatal**, which the working hypothesis had drifted
    toward. Of the five sources that have failed on this fleet, four deadlocked at EOF
    (`09-18_17-00`, `09-19_10-30`, `09-19_11-00`, `09-25_16-55`, each at 16) and one stalled 66 s in
    (`09-22_17-30`); one full-length source completed at 16 (`09-25_17-25`), plus item 52's 65 s clip.
    The pool size does not by itself determine the deadlock, and nothing measured predicts which
    sources fail: the 2100 s source is the one that survived, so it is not simply "longer is worse".

    **A caveat that is itself a finding: a failing run's pool size is not always recoverable from the
    argv.** `09-22_17-30`'s attempt-1 argv is gone, and so is the image that would have fixed the
    default for it — deploying a rootfs replaces the tree, and `nfsroot.old` on this NAS carries no
    worker.sh at all. That run is therefore deliberately NOT counted in the n=3 above despite
    completing at 64.

    **What the config's mtime recovers, and what it does not (measured 2026-09-26).** The value is
    inferrable without the argv, and the chain is worth stating precisely because an inference is not
    a measurement. cubox-1's `/mnt/state/transcode/config` was last written **2026-09-25T23:38:24Z**,
    AFTER the failing run ended (2026-09-25T00:52:42Z) — so the value at that run's start was the
    pre-edit one. The pre-edit value is not guessed: cubox-2's config was written two seconds later
    (23:38:26Z), and its pass that same day MEASURED 16 in the running argv at 22:00Z, inside a window
    the mtime says was never written in between. So 16 is the pre-edit value on cubox-2, and 16 on
    cubox-1 follows from the two-second parity of the edit and from the seed default. Conclusion:
    **attempt 1 ran at 16, so `09-22_17-30` is very probably a fifth 16-dies/64-lives datapoint — and
    it STILL stays out of the n=3**, because a pool size inferred from an mtime is not one read from
    an argv, and the cost of treating the second as the first is this item's entire subject.

    **A job should log the pool size it actually used**, the way it already logs its bitrate
    (`[yadif + VPU @ 4317k]`): the effective value is otherwise recorded nowhere outside the
    process's own `/proc`, which dies with the process. That gap is what made the paragraph above
    necessary. Until it lands, treat any pool-size attribution older than the running image as
    unproven unless an mtime chain like this one is stated alongside it.

    So **64 remains the right setting and it remains a bet on n=3** — which is exactly the argument
    for keeping the watchdog rather than trusting the number.

    **The log that carried the 308 no longer exists.** The publish deleted it: `failed/` held
    `acd3813f…log` for the whole 6471 s and held only the two deadlock logs afterwards. The 308 is
    readable at all because a snapshotter was copying the in-flight log to a separate tree every
    20 s — the retention that had to be built before the question could be asked. Item 65's
    "presence is not failure" has a converse measured here for free: **absence is not success
    either, and a success destroys its own evidence.**

    **That question could not be answered from the evidence that was being kept.** Whether
    successful runs are less corrupt than failing ones had never been tested, and *could not* be:
    a successful job deletes its stderr log (item 65, `failed/<md5>.log` is removed on publish), so
    a full-length success leaves no corrupt count behind. There was no such sample in existence and
    no way for one to come into existence. The fix was to stop asking and start retaining — a
    snapshotter now copies the in-flight log every 20 s — and the experiment retained its own log
    for the same reason, which is where arm 64's 229 comes from. **When a question is unanswerable
    from the retained evidence, the work is to change what is retained, not to reason harder from
    what is not.** Note also what the answer turned out to be: the sample that everyone wanted
    existed only because a diagnostic was written that did not clean up after itself.

    **The stall watchdog is what makes the value safe; the value is not safe by itself.** n=3 for
    "64 removes it", on three files that each deadlocked at 16 — and the sources that have never been
    run at 64 are exactly the ones nobody can speak for. The watchdog bounds a recurrence to
    300 s (`STALL_POLL` 15 × `STALL_SAMPLES` 20) instead of the 3 h 05 m cap, and it is the thing
    that converts "safe to RAISE" from "safe to TRUST". Raising a knob and removing the guard that
    would catch it failing are one decision, not two. It has now fired twice unattended in
    production (item 52 / section D of the working log), both times on the same file at the same
    frame, and it correctly distinguished the deadlock from the ~180 s `+faststart` tail that also
    freezes the frame counter.

    **And the stall is NOT anchored to EOF — `09-22_17-30` stalled 66 seconds in and burned three
    hours.** It had been written up as "a second class: the short, badly damaged recording", stopping
    at frame 1649 of its own EOF. The arithmetic does not allow that: the source is **1800.53 s ≈
    45013 frames**, so 1649 frames is not an EOF stop, and the source file's mtime is its original
    recording time, so it has not been swapped for a shorter one. The worker's own log gives the
    decisive pair:

        2026-09-24T21:47:42Z  job: Futurama_2026-09-22_17-30.ts  [yadif + VPU @ 4317k]  dur=1800s
        2026-09-25T00:52:42Z  FAILED ... (attempt 1/3)

    21:47:42 to 00:52:42 is **exactly 11100 s = 6 x 1800 + 300, the cap**, and the stall watchdog did
    not exist yet. So the encoder stopped producing frames at frame 1649 and then sat for the
    remaining ~10900 s until the cap killed it — the same frozen-counter symptom as item 52, at a
    trigger point nowhere near EOF. At 64 buffers it then **published, 5388 s, `duration 999/1000`,
    956.0 MiB**. So the claim "the trigger follows EOF wherever EOF is" is dead, and the deadlock
    needs describing as a stall on a source the driver cannot get through rather than as a drain
    failure. The 21 corrupt frames in those 1649 (**12.7 per 1000**, ~2.5x the full-length rate) sit
    in the stretch where it stopped, which makes "badly damaged region stalls the encoder" the
    obvious candidate — and it is a candidate only: one file, no control, and the correlation is
    between a count and a location that were never mapped against each other.

    **Its evidence was destroyed twice, and the second one is a defect.** The per-job stderr goes to
    `failed/<md5>.log`, and the worker **reuses that path on the next attempt** — so attempt 3
    overwrote the only copy of attempt 1's log, and then the publish deleted it (item 65's rule,
    working as designed). What survived is the worker's own log, which is a different file: it
    records job boundaries and outcomes but no frame counters or corrupt counts. **That is why the
    cap-kill could still be established and the stall itself could not** — the retention covers the
    lifecycle and not the evidence. Item 65 says presence is not failure; the converse measured here
    is that neither the failure's evidence nor its absence can be read from `failed/` at all once a
    retry has happened.

    **The harness reporting on the encoder was measuring the wrapper.** `scripts/12` and `scripts/14`
    arm an encode as `timeout -s KILL <cap> ffmpeg ...` and then sample the child's
    `/proc/<pid>/task/*/stack` to identify the parked thread. The fallback for "could not resolve
    the child" was `ffpid="$pid"` — the wrapper — and it did so **silently**, so arm 16's report
    read `rss 744 kB` and a single `sigsuspend` thread for a process that had 136,120 kB across
    8 threads. The numbers were real, and they described a different object. This is item 32's and
    item 46's family exactly — a check that cannot distinguish "the answer is no" from "I asked the
    wrong question" — and it is the third instance on this project, which is why the fallback now
    ANNOUNCES itself and names what is unavailable rather than substituting. **A fallback that
    silently changes the subject is worse than a failure, because the output is still plausible.**

    **Fixing that exposed an orphan hazard underneath it.** `kill -9` on `timeout` does not reap its
    child: the ffmpeg is reparented to init and keeps `/dev/video*` open. So the old fallback, on
    the runs where it fired, would have killed only the wrapper and left an encoder alive — and the
    NEXT arm would then have been measuring two encodes contending for one VPU, which item 39
    already established does not work. A measurement harness that can leave a process holding the
    hardware is not a measurement harness. The kill path now walks children first (`kill_tree()`),
    which is correct whether the argument is the wrapper or the encoder.

    **Delivery, and the proof it landed.** `CAPTURE_BUFFERS` is a `config.default` key, so the fix
    was a config edit through the per-device state export — no rebuild, no redeploy, no reboot, the
    intended shape for a per-device knob. Two checks were run rather than one, because the config
    reader and the encoder are different things: `--showconf` reports `CAPTURE_BUFFERS 64` on both
    boxes, and the **live argv** of the running job contains `-num_capture_buffers 64`. Only the
    second one is evidence about the encoder. The worker then recomputed its own bitrate for the
    file (4404k) against the experiment's hand-set 4392k — a 0.27% difference, which is why
    hand-placing the experiment's artifact was never the right move: the worker redoing the file at
    64 supersedes it and does not carry a deviation to disclose.

    **And the watcher for that success reported the opposite of what happened.** Both an armed
    monitor and an ad-hoc `ls` at 23:47:45Z concluded "no artifact — did not publish". The publish
    line is timestamped **23:47:51Z**, six seconds later. The watcher's trigger was "the ffmpeg
    process is gone", which is true the moment the encoder exits — but the worker still has to
    verify (six gates), rename the `.part` into place and copy the `.edl` after that. **Encoder exit
    is not job outcome**, and a watcher that keys on the process exiting will read a success as a
    failure every time it is fast enough to look. This is item 37's family — the check that runs
    immediately after a state change and reports the state from before it — and the fix is the same
    one: trigger on something the worker itself writes (its `verify:`/`published` log line, or the
    `.part` disappearing), not on a proxy that changes earlier.

    **The rules.** (a) **A pool size, a timeout or a count that was tuned at two points has a curve
    fitted through it, not a finding**, and the extrapolation is where the wrongness lives. Write
    the sentence so the measured points are visible inside it. (b) **A capacity prediction must be
    measured before it is allowed to cancel a test** — the arithmetic said 64 could not be
    allocated and it was allocated in 93 minutes of production encoding. (c) **An artifact is not a
    result**: both arms left ~1 GB, one of them with no `moov`. (d) **When a confirmed real fault
    and a suspected fault share a location, the confirmed one will absorb the investigation** —
    measure the confirmed one's rate in the SUCCESS cases before concluding it discriminates.
    (e) **If a success destroys the evidence needed to interpret success, retain the evidence before
    asking the question.** (f) **Raising a limit is only safe in company with the detector that
    catches the limit being wrong.**


71. **The emulated build path reused a Docker volume it had no way to clean, so its gate refused a tree that
    was already materially clean — three EMPTY directories — and it did so only after the hours-long
    emulated FFmpeg build had been spent, with a remedy that throws that build away.** The gate was right
    to fail closed; what was wrong was that failing was the ONLY thing `06-build-jellyfin.sh` could do
    about a stale volume.

    **The setup.** `06` extends the volume `01-build-rootfs.sh` produced, in place, then repackages the
    deployment tarball. After the 2026-09-25 retirement of the bare-metal Jellyfin server, `06` gained an
    allow-list scan in step 3 that refuses to publish a tree carrying any `*jellyfin*` path outside
    `/usr/lib/jellyfin-ffmpeg-v4l2` — the one jellyfin-named path the fleet keeps. That shape is item 69's
    and it is the right shape: name the single permitted thing and fail on everything else, so a leftover
    nobody predicted still fails closed. Its own comment then stated the limitation plainly, and that
    sentence is what this item is about:

        # This does NOT make the emulated path safe against a stale volume -- 06
        # never runs provision-rootfs.sh, so it cannot REMOVE what an old build
        # left. It only refuses to publish it.

    **The measurement (2026-09-26, the volume on the operator's Mac).** Three jellyfin-named paths —
    `/var/lib/jellyfin`, `/var/cache/jellyfin`, `/var/log/jellyfin` — all with `entries: 0`, all dated
    Sep 18 10:07, i.e. from the era when the server existed. No `/var/lib/dpkg/info/jellyfin*` files, so
    the packages were already purged; and `/usr/lib/jellyfin-ffmpeg-v4l2` did not exist at all, so `06` had
    never completed a single run on this volume. The tree held no server, no package and no data — three
    empty directories, and a match is a match: step 3 would have refused it.

    **The cost, which is the actual defect.** Step 3 runs AFTER step 2, the emulated FFmpeg build, which is
    hours under qemu. So the refusal arrives having already paid for the build — and the remedy the gate
    printed (`./scripts/01-build-rootfs.sh`, rebuild from scratch) discards it, because `01` clears the
    target before debootstrap. A tree one `rm -rf` away from passing was instead thrown away in full.

    **A wrong inference, made while investigating this, and worth recording because it inverted the
    conclusion.** `01` gates `docker volume rm` behind `--fresh`, and `--fresh` prints *"Any
    Jellyfin/FFmpeg work from 06-build-jellyfin.sh is lost."* Reading only that, the gate's remedy looks
    circular: a plain re-run would supposedly debootstrap over a non-empty volume and leave the remnants
    in place, so the operator would loop. That reading is wrong. `FRESH` is tested exactly once, at line
    99, for the `docker volume rm`; the target is cleared separately and UNCONDITIONALLY at line 260 —
    `rm -rf "$ROOTFS"/* "$ROOTFS"/.[!.]* 2>/dev/null || true`, with no enclosing `if` between it and
    debootstrap. So `--fresh` names the more destructive of two clears, not the only clear, and the remedy
    was valid all along. **A flag that removes something is not the only path that removes it: read the
    body, not the flag.** (The tell was in `CLAUDE.md`, which had said "It wipes the `cubox-rootfs` volume
    and rebuilds from debootstrap" without qualifying it with `--fresh` — the doc was more accurate than
    the inference drawn from the flag.)

    **The fix.** Step 1 — the slot that used to chroot `install-jellyfin.sh`, kept as a numbered no-op so
    step references still resolve (item 30) — now does the OPPOSITE of installing: it strips the retired
    server out of whatever tree the volume holds. The number is unchanged and the numbering rationale
    survives intact; only the no-op went away. Crucially it uses the SAME allow-list as the step-3 gate,
    deliberately, so the cleaner and the checker are two uses of one criterion and cannot disagree about
    what is permitted. That is item 69's rule applied in the direction that was missing: a gate whose job
    is to decide whether to clean must not be able to disagree with the cleaning — and a cleaner that
    shares the gate's criterion cannot either.

    Two details in the removal are load-bearing. Packages are matched by PATTERN
    (`dpkg-query -W "jellyfin*" | cut -f1`) rather than by a list of names, so a stale tree carrying a
    jellyfin package nobody predicted is caught, and so is `jellyfin-ffmpeg7` — the retired server's
    dependency, which lives under a prefix one letter from the one that must be kept. And **the filesystem
    scan must carry `-xdev`**: `run_in_rootfs` bind-mounts `/build` at `$ROOTFS/build`, and the staged
    build inputs contain `configs/rootfs/install-jellyfin.sh` — a jellyfin-named file that must neither be
    deleted nor fail the build. Without `-xdev` the removal would delete the very scripts step 2 needs, and
    the step-3 gate would have failed on them too. Verified after the fact: the staged script survived, the
    three empty directories were removed, the count came back 0, and the volume still passes `06`'s own
    precondition (`/etc/debian_version` 12.15, `/usr/local/sbin/cubox-state`, `/var/lib` back to its 14
    entries).

    Step 3 is deliberately STILL a refusal, and is now documented as the backstop rather than the only
    defence: reaching that line means step 1 failed to remove something it should have, and an unexplained
    leftover is exactly what must not be published. The stale sentence quoted at the top of this item —
    *"it cannot REMOVE what an old build left"* — was true when written and false the moment step 1 gained
    the removal, which is item 56's family: a comment describing a capability goes stale when the
    capability changes, and it must be corrected in the same edit that changes it.

    **The rules.** (a) **A gate that can only refuse must have a remedy that is both CORRECT and CHEAP.**
    When the remedy is correct but expensive — here, discarding a multi-hour emulated build to delete three
    empty directories — the expense is the defect, not the gate. (b) **"Fails closed" and "cannot clean"
    are different claims.** The first is about safety and was true; the second is about capability and was
    the thing that needed fixing; conflating them is how a limitation gets filed as a design. (c) **A
    name-based scan that must not touch a bind-mounted input needs `-xdev`, and the proof is that the input
    survives the run** — assert it, do not assume it from the mount being "obviously" separate. (d) **An
    empty directory is a leftover no package database can record**, so a removal justified by purging
    packages is incomplete by construction; scan the filesystem too. (e) **A cleaner and the gate that
    grades it must share one criterion**, or the two will eventually disagree about what is permitted and
    the disagreement will look like a broken build.

72. **The Phase A fleet-coverage gate printed `Coverage is complete` and exit 0 while reporting `done 0`
    and `orphan 18` on a fleet that had published twelve verified artifacts — and it had FIVE independent
    faults, each of which hid the next.** `scripts/11-transcode-verify.sh` is the second half of the Phase A
    acceptance gate: it asks whether every recording is either done or owned by exactly one box, and it
    exists because a mis-set `TOTAL` can leave a residue class owned by nobody while both boxes look busy.
    Its own header warns that a gate which cries wolf gets ignored inside a week. This run did the opposite
    and got the same result: it reported success while measuring nothing, and the two faults that mattered
    most were only reachable once the first was fixed.

    **Fault 1 — the done test joined two disjoint key spaces.** The source walk lists `*.ts`; the output
    walk lists `*.mp4`. `classify.awk` built its output map keyed by the output rel and then tested a
    SOURCE rel against it:

        if (rel in osz) { ... }              # rel ends .ts, osz is keyed by .mp4

    They can never match. `done` was therefore structurally 0 — not zero-because-nothing-is-finished, but
    zero-because-the-test-cannot-succeed — and every transcoded source fell through to `pending`, which is
    a legitimate bucket, so the partition assertion (`total = done + pending + …`) passed and the script
    exited 0. The mirror-image half was wrong too: the orphan test compared an OUTPUT rel against the
    source-rel map (`!(rel in uni)`), so all eighteen outputs were reported orphaned. The relation was
    never in doubt and the script already carried it, one screen up, in the audio sampler:
    `o="$out/$rel"; o="${o%.*}.mp4"`. The classifier simply never got it.

    Fixed by joining on the **stem** — the rel with its basename extension removed — on both sides, with
    the real output rel retained for display, because an orphan is reported by path and the operator has to
    be able to find it:

        st = rel2; sub(/\.[^.\/]*$/, "", st)     # \.[^.\/]*$ , not \..*$ : the
                                                 # basename's extension, not a dot
                                                 # in a directory component

    **Fault 2 — the test fixture applied no transformation at all, so it agreed with the bug.** The
    "independent reimplementation" in `scripts/test-transcode-verify.py` wrote its `out.u` from `RELS` —
    the SOURCE rels — so in every fixture the join was an identity and the two implementations could not
    disagree. Its own docstring claims agreement here is evidence rather than restatement; on this join it
    was the same rule typed twice, which is exactly what item 45 says a check must not be. It passed for the
    whole life of the defect. The orphan counter had no fixture either — nothing exercised it — which is why
    its mirror-image error survived just as long. Both were fixed at the source of the problem, in the
    fixture: `outrel()` now applies the worker's own `.ts → .mp4` transformation in the direction the worker
    applies it, and the suite gained the assertion that was missing. The guard was verified LIVE by
    reverting the join in a scratch copy: three fixtures mismatched and the new control printed
    `done=0 …, orphan=2 (must be 0)` — the live symptom, reproduced in miniature.

    **Fault 3 — `remote_run` accepted a stdin file and never used it.** The audio comparison passed its rel
    list through a fourth parameter documented as `<stdinfile|->`; the function set it to `/dev/null` for
    `-` and otherwise read it nowhere, because the remote snippet IS stdin (`ssh … bash -s … < "$lf"`). So
    the list never reached the box, the sampler's `while IFS= read -r rel` consumed the tail of its own
    script, and its loop ran zero times. The parameter is gone rather than documented, and the rels now
    travel as arguments, one argv element each, so the spaces in `Futurama S01E01` and `Elokuva_ 007 No Time
    to Die (16)` survive whole.

    **Fault 4 — the stride filter selects nothing at stride 1, which is the only value this fleet can
    reach.**

        stride=$(( C_DONE / AUDIO_SAMPLE )); [ "$stride" -lt 1 ] && stride=1
        awk -v s="$stride" -v n="$AUDIO_SAMPLE" 'NR % s == 1 && c < n { print; c++ }'

    No integer leaves a remainder of 1 modulo 1, so at `s == 1` the filter selected zero lines. `stride` is
    clamped to 1 whenever `C_DONE <= AUDIO_SAMPLE`, and `AUDIO_SAMPLE` defaults to 20 against 12 done files,
    so it was ALWAYS 1. Corrected to `(NR - 1) % s == 0`, which selects line 1, 1+s, 1+2s — the intended
    deterministic stride, and every line at s = 1.

    **Fault 5 — the empty result was reported as an all-clear.** With nothing sampled, `audio.out` and
    `audio.bad` were both empty, and the else-branch printed *"every sampled pair kept its audio stream
    count"* — a true statement about the empty set, presented as a passing check. Zero pairs compared is now
    `unknown`, so the run is exit 2 rather than a clean bill of health.

    **Fault 6 — the count itself, reachable only once 1–5 were fixed.** The comparison then ran on all
    twelve pairs and FAILED every one: `audio streams 2 -> 1`. It was not a real loss. Every recording here
    is a DVB multiplex — a transport stream declaring **four programs that all reference the same PIDs** —
    so ffprobe lists its stream table once per program. Measured on `Futurama_2026-09-25_16-55.ts`: ten
    `-show_streams` entries for a five-stream file, and `-select_streams a` returning `index 2, mp2, 48000,
    2ch` TWICE with an IDENTICAL `start_time` (`49971.262500`) — one stream, counted twice. The proof that
    nothing was dropped is the worker: it passes `-map 0:a`, which maps every audio stream of the input, and
    it wrote exactly one aac track. Had ffmpeg seen two, it would have written two. Counting DISTINCT
    streams (`-show_entries stream=id` piped through `sort -u`) gives `src=1 out=1` for both probes, and the
    check kept its teeth: a synthetic genuine two-track file still counts 2.

    Had that gone unfixed, the gate would have reported a lost audio track for every file on the fleet
    forever. **A permanent false FAIL across the whole library is worse than no check at all** — it is
    precisely the gate an operator learns to skip, and it would have arrived wearing the authority of a
    measurement.

    **The ordering is the transferable part.** The audio block is gated on `C_DONE > 0`, so while the
    done-join was broken, faults 3–6 were unreachable and untestable: the block never ran. Fixing the join
    did not just repair a count — it switched on four more faults that had been sitting behind it, and each
    was discovered only by fixing the one in front. A gate that is measuring nothing cannot be validated by
    a run that passes, and the code DOWNSTREAM of its guard has probably never executed either. That is the
    same shape as items 39 and 43: the first honest run of a check that had always been "passing" is the one
    that finds the rest.

    Two smaller notes. `grep -qF` was passed a marker beginning with `-` (`-show_entries stream=id`), which
    grep read as a bundle of options: it printed its usage and exited non-zero, and the harness scored that
    as "the marker is missing" — the right answer from the wrong reason, which is still the wrong answer.
    `--` fixed it. And the worker's own `nb_a` (`worker.sh`) also counts with `stream=index`; there it is
    correct, because it probes the produced MP4 (one program, no duplication) and only tests `>= 1`, so
    there is no defect to fix — but the difference is worth knowing before copying either count anywhere.

    **The orphan report's first honest run found a real problem in its author's own work.** With the join
    fixed, `orphan 6` named six outputs with no source: three recordings the operator had deleted, and
    `_bufexp/full-16-fs.mp4`, `_bufexp/full-64-fs.mp4`, `_bufexp/out16.mp4` — **2.14 GB of the buffer
    experiment's output, written into the production transcoded tree.** Worse than the space: the directory
    also held `full-16-fs-poster.jpg`, `full-16-fs.nfo` and `folder.jpg` written AFTER the mp4s, so the
    containerized Jellyfin on Storage-NAS had indexed the scratch directory and generated library metadata
    for it. A diagnostic namespace belongs outside the tree that a media server serves, however convenient
    the mount is.

    **The rules.** (a) **A join between two listings is keyed on what the two sides share, and the
    transformation is usually already in the script** — find it and reuse it, do not retype the relation in
    a second place where it can diverge. (b) **A fixture whose inputs make the join an identity grades
    nothing**, and an "independent model" fed those inputs is a restatement wearing the word independent
    (item 45, extended: the fixture's inputs are part of the test). (c) **A parameter accepted and silently
    dropped is the same defect class as a check that cannot fail** — remove it, or refuse it loudly;
    documenting it is not enough. (d) **`NR % s == 1` is not a stride when `s` can be 1**, and the small
    library that produces `s == 1` is the normal case, not the edge case: test the stride at 1 explicitly.
    (e) **"Every X passed" over an empty set is not a pass.** Gate the all-clear on the count being
    non-zero, or the check's best outcome is reachable by having examined nothing. (f) **A gate that fails
    on every file is as broken as one that passes on every file**, and the false-FAIL form is more
    dangerous because it arrives with a number attached. (g) **Do not point a diagnostic at a tree a media
    server serves.** (h) **When a gate turns out to have been measuring nothing, assume everything behind
    its guard has never run** and go read it — the guard was the first fault, not the only one.

73. **Never unbind a DVB driver while a consumer holds the frontend open — and a container whose PID 1
    cannot exit cannot be recovered without a reboot.** Two oopses, one instruction, and a Storage-NAS
    that could not be restarted from software for the rest of its uptime. Measured 2026-09-26.

    **The intent was right and the order was backwards.** Adapter 0 (`Si2168 #0`) had received nothing
    since 2026-09-17 while adapter 1 carried every mux, so the remedy branch was an adapter reset rather
    than a rescan (item 72's RCA work) and a rebind is the cheap form of that reset. The procedure I
    handed the operator did the rebind in steps 1–3 and restarted TVH in step 4. That is the hazard: TVH
    **opens `frontend0` once at adapter init and holds it open persistently** — fds 24 and 28 were
    measured held with no active subscription — so the unbind freed `em28xx`'s private data while open
    file descriptions still pointed at it. The rebind itself succeeded and both adapters re-probed
    cleanly with unchanged minors (`212,0` / `212,4`), which is exactly why nothing looked wrong yet.
    The damage landed later, when TVH's threads exited and `dvb_frontend_release` called into
    `em28xx_dvb_bus_ctrl` on the freed struct.

    Both faults are the **same instruction**, ten seconds apart, in different threads of the same
    container — and recognising that is the whole diagnostic:

        807805.657959  general protection fault, non-canonical address 0x203a646568636143  [#1]
                       PID: 9175  Comm: tvheadend   (exiting via syscall_exit_to_user_mode,
                       ORIG_RAX 3 = close, RDI 0x1c = fd 28)
        807815.545286  BUG: kernel NULL pointer dereference, address 0  [#2]
                       PID: 10211 Comm: tvh:svcmap  (via do_exit)
        RIP: 0010:em28xx_dvb_bus_ctrl+0xd/0x30 [em28xx_dvb]     <- BOTH
        Call Trace: dvb_frontend_release -> __fput -> task_work_run -> do_exit
        807815.967884  Fixing recursive fault but reboot is needed!

    `RAX = 0x203a646568636143` decodes to ASCII **`"Cached: "`** — a fragment of a `/proc/meminfo` line.
    An address register holding printable text is the signature of freed memory that has been handed to
    something else, i.e. a use-after-free, and it is what proves the fault is ours rather than a
    pre-existing vendor bug. I had been one line away from filing oops #1 as an unrelated QTS kernel
    problem — a GP fault in `tvheadend` holding a `"Cached: "` pointer reads like someone else's memory
    corruption, and it is a different fault *type* from oops #2. **Two oopses at the same instruction
    are one fault until proven otherwise**; the discriminator is the instruction pointer, never the
    process name or the fault class.

    The consequence chain is the part worth carrying forward, because every obvious recovery is a dead
    end. The oopses killed tasks inside the container's PID namespace at a moment when PID 1 was already
    in `do_exit`, leaving PID 1 wedged in `zap_pid_ns_processes -> kernel_wait4 -> do_wait` — waiting for
    namespace members that died inside the kernel and can never finish exiting. That state is not
    reachable by a signal, so **every** recovery reported failure or, worse, reported nothing:
    `docker restart` → `tried to kill container, but did not receive an exit event`; `docker stop -t 0`,
    `docker kill`, and a second `docker start` failed identically; a host-side `kill -9` on PID 1 changed
    nothing. `docker ps` meanwhile showed `Up 9 days (running)` and unhealthy — an unkillable container
    that looks alive. TVH stayed down (connection refused on .52:9981) and the tuner question could not
    be re-asked, for as long as the box stayed up. `/proc/4459/stack` named the state and the
    impossibility of the kill in five lines; the Docker CLI's error text named neither. **Read the stack
    early.** And do not spend an hour on stop/kill/start variants — if PID 1 is in
    `zap_pid_ns_processes`, the kernel has already said `reboot is needed` and it means it.

    Rules, in the order they matter:

    - **Stop the consumer, then unbind its device, then start the consumer.** A rebind is not
      interchangeable with a reboot: the reboot re-initialises the driver with no window in which a live
      fd can outlive its private data. When a device needs re-initialising, **prefer the reboot** — it
      achieves the same reset and cannot dangle. If a rebind really is required, confirm nothing holds
      the device first, and never trust "no active subscription" as that confirmation: TVH holds the
      frontend open precisely when it is idle.
    - **Both CuBoxes and the NAS are one maintenance operation each, not two.** The rebind was written as
      a 4-step procedure the operator ran stepwise, which is how a correct step 3 could be followed by a
      destructive step 4. When the steps have an order that can be got wrong, state the order as a single
      sentence before the steps.
    - **The monitor caught this unaided, and that is the first real validation of the whole monitoring
      layer.** It reported `tvh_container fail: tvheadend is running but UNHEALTHY` and
      `tvh_response_ms fail: Connection refused` on its own, and showed zero collateral across the other
      16 containers — which is what its incident logic was built for. It also proves the
      absent-data rule earns its keep: the outage did not resolve the *tuner* incident, because no
      positive observation arrived, which is exactly the distinction that rule exists to preserve.

74. **`05-verify-boot.sh` took 30+ minutes per box because a watchdog written to bound a hung command
    added a flat 30 s to every call it wrapped — the watchdog subshell inherited the command
    substitution's pipe.** The fix is one redirect, and it took 05 from 30+ minutes to **26 seconds**
    with all 40 checks still passing.

    The symptom was a verifier that appeared to hang. Sampling its *rate* rather than its position is
    what cracked it: output advanced by exactly one line per ~30 s, which is a constant, not progress.
    Three theories were falsified by measurement before the real one was found, and each falsification
    was cheap:

    - **Item 68's pass-lock contention** (a `worker.sh --status` blocking on the pass lock). Falsified:
      no lock file at any plausible path, no `worker.sh --status` process, no D-state, and the worker was
      between passes at load 0.00.
    - **The watchdog's own `wait "$wd"` blocking for the full `sleep $REMOTE_MAX`**, on the theory that
      bash defers a signal until its foreground child exits. Falsified: replicating `remote()`'s exact
      lines as a plain compound command returned in **0.48 s**, the same as the control.
    - **A slow or hung remote command.** Falsified: the identical ssh, with the script's exact options,
      returned in **0.5 s**.

    The mechanism is a pipe. `remote()` backgrounds ssh, then backgrounds `( sleep "$REMOTE_MAX";
    kill -TERM "$pid" )`, then waits on ssh. When `remote()` is called inside a command substitution —
    and 05 does that roughly twenty times — *both* background jobs inherit the substitution's stdout,
    which is a pipe. Killing the watchdog subshell does not kill its `sleep`: that is a separate
    process, a child of the subshell, and it survives as an orphan **still holding the pipe's write
    end**. A command substitution cannot complete until every writer has closed it, so `$( ... )` waits
    out the entire sleep even though ssh finished in half a second. The guard meant to bound a hung
    command instead billed 30 s to every call it guarded.

    The measurement that separates the two explanations is a one-line difference — same box, same
    command, same substitution, only the watchdog's stdio changed:

    | Shape | Elapsed |
    |---|---|
    | `( sleep "$REMOTE_MAX"; kill -TERM "$pid" ) &` inside `$( )` | **30 s** |
    | `( sleep "$REMOTE_MAX"; kill -TERM "$pid" ) >/dev/null 2>&1 &` inside `$( )` | **1 s** |

    **The first replication missed it because it omitted the caller's context.** Run as a plain compound
    command there is no pipe, so the orphaned `sleep` holds nothing open and the bug is invisible. A
    reproduction that drops the caller's redirection can falsify a bug that is really there — so
    reproduce the *shape*, not the text.

    The fix is `>/dev/null 2>&1` on the watchdog subshell, in `scripts/05-verify-boot.sh` and
    `scripts/11-transcode-verify.sh`. The watchdog still fires and still kills; only its stdio changes.
    Exit-code passthrough was re-verified rather than assumed, because the whole three-valued contract
    rests on it: `true` → 0, `false` → 1, `grep` no-match → 1, unreachable host → 255 (after the
    ConnectTimeout, not after 30 s). In 11 the change is **latent, not live** — every `remote_run` call
    site is a bare `if`, never a `$( )` — and the comment there says so rather than implying a fix that
    was needed.

    Rules, in the order they matter:

    - **Any process backgrounded inside a function that may be called in a command substitution must
      have its stdio redirected explicitly.** Inheriting the caller's stdout is how an orphan comes to
      hold a substitution pipe open, and the symptom is a delay that looks like slowness in whatever the
      function was asked to do.
    - **When a long run is slow, sample the rate, not the position.** "Still at check 12" is
      uninformative; "one line per 30 s, and 30 s is a constant this script defines" names the culprit.
      The constant matching a configured timeout is the tell.
    - **Never pipe a long verification run into `tail`.** Stdio is block-buffered down a pipe, so the
      first invocation printed *nothing* and read as a hang; redirect to a file and read the file
      instead. That cost a 7-minute timeout and a wrong diagnosis before the rate sample was possible.
    - **A guard that cannot be seen to work is worth timing once.** This one was in the repo for the
      whole project, on the critical verification path, and its only observable effect was a runtime
      nobody had attributed to it.

75. **A check that reports one subject on its bad path and another on its good path opens an incident that
    can never resolve — the incident KEY is the identity, and nothing else matches it.** Found on the
    fleet monitor's `state_save_age_min`, measured live on 2026-09-26 within minutes of both boxes
    rebooting onto the new image.

    `store.incident_key()` is `(target, check_id, subject)`, and `sync_incident` resolves or freezes
    **only the row it looks up by that key**. The check's fail path reported
    `subject="cubox-state-save.service"`; its ok and unknown paths reported
    `subject="cubox-state-save.timer"`. So the incident was opened under a key that no later observation
    could ever match.

    Measured on cubox-1: `fail` at e203/e204 under `…|cubox-state-save.service`, then **five consecutive
    `ok` at e205–e209** filed under `…|cubox-state-save.timer`, and the row was still `open` with
    `resolved_at` NULL. The damage is not only the missing resolution: had the box instead gone quiet,
    the row would not have frozen to `unknown` either, because the freeze has the same key lookup. It
    would have sat at `open` with a stale `last_seen` — reading as a live fault nobody was confirming,
    which is the state an operator most needs to be able to trust.

    Two consequences worth carrying to any future check:

    - **The subject is part of the check's contract, not a message.** Treat it as a constant of the
      check. A subject that varies with the outcome is a check whose incidents are unreachable, and
      nothing in the store can catch that for you — it looks exactly like a fault that will not clear.
    - **Test the property across EVERY path, not just the one the bug took.** The first regression test
      drove the fail→ok round trip and caught the ok-route regression. Reverting the subject on the
      *unknown* route alone left it green, because that test never takes that route. The test that
      closed the gap asserts one subject across all five reachable paths of the check, and it is the
      mutation of the unknown route alone that proved it.

76. **`ConditionResult=no` is also systemd's default for a condition that was NEVER EVALUATED, so reading
    it without `ConditionTimestamp` turns the fleet's known silent failure into a permanent false FAIL.**
    Same check, same evening, same minute.

    `cubox-state-save.service` is gated on `ConditionPathIsMountPoint=/mnt/state`, so
    `ConditionResult=no` genuinely is the fingerprint of the stale-mount fault this project documents in
    CLAUDE.md item 3 — the unit is SKIPPED, systemd records success, and every save silently stops. The
    check read `no` as exactly that and returned RED.

    But systemd reports `no` for a unit whose conditions have **never been evaluated this boot** too:
    `no` is the default value of an unset result, not a verdict. So every box went RED for the first ten
    minutes of every boot, until its `OnBootSec=10min` timer first fired — on the one row this fleet most
    needs to be believable. Item 72's rule, again: a permanent false FAIL is worse than no check.

    What made it decidable was not systemd semantics but a **stronger, independent probe on the same
    box**. Measured on cubox-2 at e209, ~4 minutes into a fresh boot: `state_save_cond=no` with an
    **empty** `ConditionTimestamp`, empty `ExecMainExitTimestamp`, empty `LastTriggerUSec`, timer
    `active` — while the box's own `mountpoint -q /mnt/state` and `findmnt -n -M /mnt/state` both
    returned **0**, and the monitor's own sentinel probe (`state_mount`, which reads `etc/hostname` out
    of the mount and compares it to the device id) confirmed the mount live and pointing at cubox-2. A
    condition strictly *weaker* than those cannot be the thing that failed, so the `no` was the
    unevaluated default. `ConditionTimestamp` — set on every evaluation, empty until the first — is the
    field that separates the two, and `boxfacts.sh` now emits it as `state_save_cond_ts`.

    The transferable rule: **when a field's "off" value is also its "never asked" value, the field
    cannot be graded alone** — find the companion field that records whether the question was asked, or
    find a stronger independent probe, and never let "cannot tell" resolve to FAIL. This is item 63's
    ambiguity (an absent property printing nothing) in a different field, and it will recur.

77. **A per-device state save promotes the shared layer into per-device state, silently, within fifteen
    minutes — the fix for a "two writers" defect created a third one.** Found while designing the
    four-tier layering (`/mnt/shared`, T2) on 2026-09-29, by reading `save_etc()` before writing the
    layer that would feed it.

    `configs/state/cubox-state`'s `save_etc()` rsyncs `systemd/system` **recursively** from the live
    tmpfs `/etc` into the per-device export. That is correct for the state it was written to save. But
    the tmpfs `/etc` is also where `cubox-shared-apply` copies the shared layer's units into, so every
    unit the fleet publishes to T2 is copied into `state/cubox-N/etc/systemd/system/` by the next
    15-minute tick, and from then on the **per-device** copy wins on restore.

    The failure is the exact shape of the defect the migration exists to remove
    (`provision-rootfs.sh:709-714`), one level up. A fleet change is then not merely slow to land: it
    lands on one box, stops tracking T2, and **nothing reports it**. Item 64's tautology applies to the
    check you would reach for — comparing the box's copy against the layer's copy is a comparison of a
    thing against the copy it was made from. The comparison that can fail is box against **repo**.

    What makes it self-reinforcing is the direction of the drift. T3 beats T2, so the promoted copy is
    not overwritten by the next generation — a fleet-wide change would appear to work on both boxes at
    apply time and then quietly revert on one of them at the next reboot, and only on the box whose
    timer happened to fire between the apply and the reboot.

    Fixed by having the save **not** record what the applier placed: `save_etc()` removes the paths
    listed in `/mnt/state/fleet/applied.files` from the state tree *after* the save, rather than
    excluding them from the rsync. The post-save delete is the safer half of the choice because it also
    cleans up a promotion that already happened before this fix landed — an exclude would leave the
    existing promoted copies in place forever, and they are exactly the ones that would win.

    The rule this is an instance of: **a save that walks a directory tree cannot distinguish content
    that originated in that tree from content that was copied into it.** Any layer that writes into a
    directory another layer persists has to declare its own paths, and the layer that persists has to
    honour that declaration — or the first one silently becomes the second one.

78. **"Apply the shared layer, then the per-device layer, both before sysinit" is not achievable, and
    the ordering that would make it work is the one systemd will not give you.** Same design session.
    This is the reason the layering is built around *disjointness* rather than precedence, and it is
    worth recording because precedence looks like the simpler design right up until you try to
    schedule it.

    Both layers arrive over NFS through `x-systemd.automount`, and an automount unit is attached to
    `remote-fs.target.requires`. `remote-fs.target` is reached **after** sysinit; the restore is
    `Before=sysinit.target`. The measured boot in CLAUDE.md item 3 is the proof: restore at 14:06:55Z,
    `remote-fs.target` active at 14:07:00Z, five seconds later. So a unit that runs before sysinit and
    reads `/mnt/shared` does not block, does not fail, and does not warn — it reads the **empty baked
    mountpoint directory**, finds nothing, and **exits 0**. Item 27's shape: the failure is a success
    code.

    Running the applier *after* sysinit fixes the read and inverts the precedence, which is worse: the
    per-device restore would have already run, so the shared layer would overwrite per-device identity
    instead of being overridden by it. There is no ordering that reads both mounts and prefers the
    right one, because the mount that must be read second is the one that cannot be mounted first.

    The resolution was to stop needing the ordering. T2 and T3 are **disjoint by contract** — they may
    never name the same relative path, and `cubox-shared-apply` refuses a generation that collides with
    `/mnt/state/etc/` — so neither can overwrite the other and the applier is free to run where it is
    safe (`After=cubox-state-restore.service`, `Before=basic.target`). The generalisation: **when two
    inputs cannot be ordered, make them non-overlapping rather than ordered.** Precedence is fragile,
    because it depends on a schedule you do not control; disjointness is not, because it is a property
    of the content. Note also what the disjointness assertion buys beyond the ordering — it is the only
    check in the system that catches the promotion in item 77, which is the same defect arriving by a
    different route.

79. **`/etc/fstab` is delivered WHOLE by the per-device state export and wins over the image on every
    boot, so editing the image's fstab is a silent no-op on any box that has ever saved one.** Third
    trap from the same session, and the one most likely to be walked into by anyone adding a mount.

    The image carries an `/etc/fstab`; the state export carries an `/etc/fstab`; the restore runs
    `After=local-fs.target` and the delivered file is the **whole** file. Measured fixtures showed
    `fstab_md5 == state_fstab_md5` on both live boxes. So a new mount line added to the image reaches a
    box only until that box's first state save, after which the image can be rebuilt, redeployed and
    rebooted any number of times and the line still will not appear. There is no error and no warning:
    the mount simply is not there, and the thing that needed it fails later for an unrelated-looking
    reason.

    Note the asymmetry that makes this specific to these mounts, so the rule is not over-applied.
    `03-build-state.sh` **preserves** an existing state fstab and never writes one, so the file's
    existence is the switch. And the line travels correctly only because `/mnt/recordings` and
    `/mnt/transcoded` carry `noauto,x-systemd.automount`: they are not part of `local-fs.target`, so
    the restore's `daemon-reload` regenerates their units before `remote-fs.target` starts. A
    boot-time mount with no `noauto` belongs to `local-fs.target`, which the restore runs *after*, and
    those stay baked into the image. Same file, two different delivery paths, decided by one option.

    Handled by making the silence loud rather than by adding a writer. `03-build-state.sh` now probes
    the export's fstab and reports four distinct answers — `none` (no export copy; the image is the
    authority), `present`, `missing` (warn, exit 0, and name the exact fix), and, only under an
    explicit `--add-shared-mount`, `added`. It deliberately does **not** create an fstab on a box that
    has none: that would make this script a second writer of the whole file, which is the defect the
    rest of the change removes. The hard assertion — that the *live* fstab carries the line — belongs
    in `05-verify-boot.sh`, where it can distinguish "no" from "could not ask" (items 46/62).

80. **A removal block that could not execute, under an unconditional `rm -rf` that had already done its
    job — and a passing test that asked whether the line was correct rather than whether it could be
    reached.** Found 2026-09-29 by a behavioural fixture written for a different reason.

    `03-build-state.sh` had a `RETIRED_PATHS` loop that removed four dead paths from the state export,
    followed by a verification that they were gone. Both were **unreachable**: an earlier
    `rm -rf "$STATE_DIR"` is unconditional, so by the time the loop ran the paths did not exist. It
    iterated zero times, printed `0 retired path(s) removed`, and its verification could not fail —
    it was asserting a property the wipe had already guaranteed, using code that never ran to
    guarantee it. Twelve mutation tests had been run against that region and **every one of them went
    red**, because every one mutated a line the guard was reading. None of them asked whether the line
    could be reached. Mutation testing measures whether a guard *notices* a change; it cannot measure
    whether the guard has a subject.

    The test hid it too, and this is the transferable half. The fixture planted the four retired paths
    and asserted they were gone — and passed. It passed for the wrong reason: the wipe removed them, so
    the case would have gone green with the entire removal block deleted. A test whose subject is
    reachable by two independent mechanisms cannot tell you which one ran. Rewritten to prove the wipe
    is **total** rather than targeted: it plants the four retired paths *and* an unrelated file that no
    removal list mentions, and requires all five to be gone. A targeted removal leaves the unrelated
    file and fails; the wipe passes. The unrelated file is the whole test — it is the only thing in the
    case that distinguishes the mechanism.

    The resolution was to delete the dead block and replace it with a comment stating the actual
    invariant — **the retired paths are removed by the rebuild, not by a removal step**, and what keeps
    them gone is that nothing creates them. An unreachable safety net is worse than no safety net: it
    reads as a guarantee, it satisfies a reviewer looking for one, and it is the reason nobody wrote
    the test that would have found the real problem.

    The rule: **when a destructive step is unconditional, everything after it in that scope is
    decoration.** Ask of each guard not "is this correct?" but "what would have to change for this to
    run at all?" — and when a test fixture has two mechanisms available to produce its expected
    outcome, remove one of them or add a subject only the intended one can touch.

81. **A test stub that is kinder than the real thing is a test that cannot fail — the ssh stub passed
    argv faithfully, and ssh does not.** Same session, same fixture.

    The first version of the stub read its arguments and executed them, which is what a reasonable
    person writes. Real `ssh` does something else: it joins its command argv with single spaces and
    hands the string to the remote shell, which **re-splits it**. So an argument containing whitespace
    arrives as several arguments, and a trailing empty argument disappears entirely. 03's own
    `${4:-}` note had recorded the empty-argument variant for months.

    Through the faithful stub, the flattening is not a subtle hazard but a load-bearing fact: `03`
    passes a multi-line list of paths as a single argument, which arrives as four, so `$2` is one path
    and the other three land in `$3 $4 $5`. Every check still passed — because the code consuming that
    argument was the unreachable block in item 80, so the malformed argument could not matter. The
    stub had been hiding a real defect behind another real defect, and it took fixing the faithful
    version to see the shape of either.

    It also retroactively justified a line that looked like superstition. The fstab line is passed as
    `"'$SHARED_LINE'"` — literal embedded single quotes — with an assertion that the value contains no
    single quote. Under a faithful stub, mutation-testing that to a plain unquoted pass turns six
    checks red, including "the line is there": the line arrives split at its spaces and the remote
    `grep -qF` searches for its first word. The quoting is not decoration; it is the only thing making
    the argument survive the transport.

    The rule: **a stub must reproduce the failure modes of the thing it replaces, not just its
    interface** — and the way to check is to mutate the code the stub exercises and see whether the
    stub can tell. A stub written to "make the test run" is a stub written to make the test pass.


82. **`scp` could not upload a directory to a path that did not exist — on the one server where
    creating that path was the whole point — and the error named canonicalization, not disk or
    permissions.** Found 2026-09-29, during migration Step 1 (seeding generation `0000` of the shared
    dynamic layer).

    `02-prepare-pxe.sh`'s seed step staged a tree locally and uploaded it with the obvious form:

        scp -q -r "$SEED" "$BACKUP_USER@$BACKUP_IP:$BACKUP_CUBOX_DIR/shared/.seed.tmp"

    It fails every time, with

        scp: realpath /share/HDA_DATA/cubpxe/shared/.seed.tmp: No such file
        scp: upload "...": path canonicalization failed

    The cause is a protocol change, not a configuration on this fleet. Modern `scp` (OpenSSH 9.0+)
    speaks **SFTP** by default, and it canonicalizes the destination with `realpath` *before*
    transferring. Backup-NAS runs OpenSSH **7.6p1**, whose `sftp-server` backs that request with
    `realpath(3)` — which returns `ENOENT` for a directory that does not exist yet. So the client
    cannot create the destination, because the step it performs in order to create the destination
    is the step that fails. Recursive upload to an *existing* directory is unaffected, which is why
    the other `scp` in the same script — the 426 MB rootfs tarball, copied into a directory step 1
    already made — has worked for months and said nothing about this.

    **The reading is what costs the time, and it is worth stating separately.** `path
    canonicalization failed` names a path-resolution problem, so the first three hypotheses are
    "the parent is wrong", "the share is not exported", "there is no space" — and the parent had just
    been created and verified in step 4 of the same run. Nothing in the message says *the client is
    modern and the server is old*, and nothing distinguishes "the destination does not exist" from
    "the destination is not reachable".

    Two things had to be fixed, and only one of them was this:

    - **The missing tree is the real defect.** `02`'s step 1 made `nfsroot` and `images` and never
      made `shared/`, so the seed step was written against a directory nothing created. It failed
      after steps 1–7 had already run — every one of them correct and idempotent — which reads as
      "the whole run is broken" when it is "the last step's precondition was never met". Step 1 now
      makes `shared/{generations,apps,.staging}`, and step 4's reachability gate now includes
      `shared` — not because a missing layer stops a box booting (it must not: `cubox-shared-apply`
      records the layer as unavailable and **exits 0**, by design), but because that silence is
      exactly why the check has to live at the last place that *can* fail loudly. This is item 76's
      shape: from the box's side, a never-seeded layer and a NAS outage are the same observation.
    - **The upload form is now protocol-independent.** The destination directory is created by the
      remote shell first and the seed's *contents* are copied into it:

          ssh ... "rm -rf '.../shared/.seed.tmp' && mkdir -p '.../shared/.seed.tmp'"
          scp -q -r "$SEED/." "...:$BACKUP_CUBOX_DIR/shared/.seed.tmp/"

      `scp -O` — the legacy SCP protocol, which creates the target itself — was measured to work,
      and was deliberately **not** used: OpenSSH has deprecated that protocol, so the fix that works
      today is the fix that breaks silently whenever the flag is finally removed. Pre-creating the
      directory is correct under both protocols.

    Verified after the fix: `current` reads `0000`; the MANIFEST's md5 list is `hex`, **two spaces**,
    relative path, sorted by path (the format `cubox-shared-apply` splits on, item 51); and from
    cubox-1 a hand-mount of `192.0.2.60:/cubpxe/shared` with the intended options
    (`vers=3,tcp,rw,soft,timeo=50,retrans=2,nolock`) **verified the MANIFEST through the mount** —
    `md5sum -c` against the delivered bytes, which is the only check that proves the upload and the
    checksum agree rather than that each is internally consistent. The short path form is the right
    one: `showmount -e 192.0.2.60` advertises `/cubpxe` (item 20).

    The `umount` of that test mount failed the first time with `device is busy`, because the same
    ssh session had `cd`'d into it — item 27's family. A fresh session unmounted it cleanly. Worth
    writing down because the mount lived in the box's **tmpfs** `/tmp`, where a leftover is invisible
    to `df` and survives until the next reboot.

83. **The other half of item 79: editing `/etc/fstab` in the per-device state export is *also* a
    silent no-op, for the opposite reason — because the export's copy is a snapshot of the box's
    LIVE file, refreshed at every shutdown.** Found 2026-09-29, while re-reading the migration plan
    before executing Step 2. No run failed; the plan's own instruction was the defect.

    Item 79 established that the export's fstab **wins over the image** every boot, so adding a mount
    line to `provision-rootfs.sh` changes nothing on a box that has saved one. The natural next move
    — write the line into `state/cubox-N/etc/fstab` on the NAS instead — is what the plan said to do,
    and it is equally dead:

        save_etc() copies /etc/fstab over the export UNCONDITIONALLY
        cubox-state-save-shutdown.service is WantedBy=shutdown.target,
        Before=shutdown.target umount.target  ->  it runs on EVERY reboot and poweroff

    So the edit is overwritten with the box's *unedited* live fstab before the reboot finishes, and
    the box comes back up with no mount, no error, and no warning anywhere. **Neither the image nor
    the export is where a mount change is written.** The two no-ops have opposite causes and the same
    signature, which is why the pair is worth keeping side by side: one is "the export outranks you",
    the other is "something outranks the export, fifteen seconds before you reboot".

    **The corollary is the part that is easy to get backwards.** `/etc` is a tmpfs, so the live file
    does not survive a reboot *either* — the live edit is durable only because the shutdown save
    copies it **out** and the next boot's restore copies it back **in**. The tmpfs file and the
    export are not two copies of one fact; they are one fact with a round trip through the NAS, and
    that round trip is what makes "edit the box, then reboot" the real mechanism. A reboot is
    therefore not incidental to this change — it is the delivery.

    **What decides the fix is a second-order trap underneath it.** `03-build-state.sh` does
    `rm -rf "$STATE_DIR"`, which frees the inodes the box currently has mounted, so any write through
    `/mnt/state` afterwards fails `ESTALE` — and every `cubox-state` unit is gated on
    `ConditionPathIsMountPoint=/mnt/state`, where a **false condition is not a failure**. A save that
    happens after `03` silently persists nothing at all. That splits the obvious fix in two and
    makes each half unreliable on its own:

    - append to the **export** (`03 --add-shared-mount`) and reboot — survives only if the shutdown
      save does *not* run, which is precisely what the `03` wipe tends to cause;
    - append to the **live** `/etc/fstab` and reboot — survives only if the save *does* run.

    Both branches were reachable and neither was selectable on purpose, so the fix is not to pick
    one: **write both, then reboot.** Whichever way the save goes, the copy that wins carries the
    line — if the save runs it writes the live file step 1 already fixed, and if the save fails the
    export already has the line from step 2. `--add-shared-mount` also reaches a running box with
    **no** reboot at all, via the idempotent `cubox-state restore`, which is the one path where the
    exit-code-0 silence above is not a hazard.

    Recorded in three places so the next reader cannot get only half of it: `provision-rootfs.sh`'s
    fstab heredoc (which carried the wrong instruction in a delivered comment),
    `03-build-state.sh`'s block above `SHARED_LINE` and its `added` / `missing` messages (which told
    the operator to reboot after an export-only edit), and here.

84. **The fix for item 77's promotion trap was deployed to both boxes, byte-identical to the repo, and
    removed nothing — because it joined a path that already began with `etc/`.**

    `applied.files` records the applier's ownership list as MANIFEST and LINKS relpaths —
    `etc/systemd/system/cubox-transcode.service` — which are relative to `/`, not to `/etc`. The
    de-promotion loop then removed `"$STATE_DIR/etc/$rel"`, prepending a SECOND `etc/` and testing
    `.../etc/etc/systemd/...`, a path that cannot exist. So `_removed` stayed 0, so the
    `de-promoted N shared-layer path(s)` line never printed, so nothing anywhere reported a problem.
    The guard ran on every save tick for the whole of the Step 3 rollout and had never once deleted a
    file.

    Measured 2026-09-30. After the layer applied on both boxes, the first save tick put all three
    delivered systemd paths back into both exports, and `16-fleet-rollout.sh --diff` read COLLISION on
    **both** boxes — for paths the operator had already run `--clean` against. `--clean` had in fact
    worked; the save re-promoted them 15 minutes later, which is exactly what its own code comment
    predicted and what the broken join made permanent.

    **The tell is that a companion check already had the rule right.** `configs/monitor/app/boxfacts.sh`
    tests the same contract as `shared_promoted` and joins `"/mnt/state/$_rel"` — correct. So there
    were two retypings of one rule, one right and one wrong, and the wrong one was the one that
    deletes. Item 58 says a retyping moves with the code it copies; it says nothing about two
    retypings that never compare themselves to each other, and this is that gap. A path-join bug is
    invisible to every check that re-runs the same expression.

    Fixed at the join, plus a post-condition that re-derives the destination from the **contract**
    rather than re-running the expression that was wrong — a verification that re-runs the code it
    checks agrees with any bug in that code, which is precisely how an off-by-one-directory join
    survived deployment to two boxes. The end-to-end proof is the log line that had never printed:
    `de-promoted 3 shared-layer path(s) out of the state export`.

85. **The shared dynamic layer was a ONE-SHOT delivery. It landed when activated, and silently ceased
    to exist at the next reboot — with `applied` and `current` agreeing and every check green.**

    `cmd_apply`'s skip is `[ "$applied" = "$gen" ]` → `already on generation N -- nothing to do`. The
    record lives in `/mnt/state/fleet/`, which **persists**. The content it describes is written into
    `/etc`, which is **tmpfs**. So on every boot after the first, the record survives, the content does
    not, and the skip fires: the applier returns 0 having placed nothing.

    Measured 2026-09-30 on cubox-1 by pointing the delivery target at an empty directory — which is
    exactly the post-reboot state, and needs no reboot to produce: `rc=0`, `already applied`, zero
    files placed. Before the fix, redirecting to an empty `/etc` delivered 0 files; after it, 13.

    **The consequence is the shape this project keeps re-learning.** The box runs the T1 image's baked
    copies while `applied` equals `current`, so `SharedLayerApplied` — the plan's designated PRIMARY
    check, and the one written specifically to catch a stale fleet — reads green. Both boxes agree, so
    `SharedLayerParity` is green too. Nothing in the fleet could see it. And it was invisible during
    Step 3's own verification for a reason worth naming: Step 2e rebooted *before* the activation, so
    no reboot had yet separated the record from the content it described.

    Fixed by recording the boot the apply landed in (`/proc/sys/kernel/random/boot_id`) and requiring
    it to match for the skip. An unreadable value is treated as a **different** boot, because applying
    is idempotent and skipping is the failure — item 46's rule, applied to a guard rather than to a
    check. An exact string compare, deliberately, rather than arithmetic on the `applied.uptime` field
    already recorded: no truncation to get wrong, and no clock involved (the box has no RTC, item 23).

    Guarded in `scripts/test-shared-apply.sh` section 5b and mutation-proved: reverting the boot check
    turns exactly three assertions red and reproduces the shipped message verbatim
    (`already on generation 0001 -- nothing to do`), while the same-boot positive control stays green —
    which is what separates a real fix from simply disabling the check.

    The generalisable rule, and the reason this is worth a number of its own: **a record that outlives
    the thing it describes must record which boot it belongs to.** Any "already done" marker for work
    that lands in tmpfs has this bug by default, and it fails in the direction that reads as success.

86. **`save_etc()`'s recursive rsync of `systemd/system` does not promote "the shared layer" — it
    promotes THE WHOLE TREE, and that silently defeats any future change to a baked unit.**

    Item 77 recorded the promotion as a T2→T3 leak of the layer's own files. Measured 2026-09-30, the
    extent is far wider. cubox-1's export carries 14 entries at the top level of `etc/systemd/system`
    alone: distro masks (`apt-daily.service -> /dev/null`, `apt-daily-upgrade.*`, `dpkg-db-backup.*`),
    `dbus-org.freedesktop.timesync1.service`, `getty.target.wants/`, `getty@ttymxc0.service.d/`,
    `ifup@eth0.service.d/`, every `cubox-state-*` unit, `cubox-shared-apply.service` and `.timer`, and
    `cubox-transcode.service` — plus the contents of each `.wants` and `.d`.

    Why that reaches past item 77: the restore copies that tree over the live tmpfs `/etc` *before* the
    layer is applied, and T3 wins. So an edit to any **baked** unit — the transcode unit, the state
    units, the applier's own units — has **no effect** on a box that has ever saved. It is applied to
    the image, deployed, the box reboots, and the per-device copy is restored over it. The image is
    the fallback for a box that has never saved, and for nothing else. The `applied.files`
    de-promotion covers only what the layer delivers; everything else in that tree is unowned,
    unremoved, and authoritative.

    **Not fixed here, and deliberately: the fix is not "stop copying the tree".** That same tree is how
    legitimately per-device unit state persists (`getty@ttymxc0.service.d/`, `ifup@eth0.service.d/`),
    which is real T3 content. The honest statement is that `systemd/system` is currently **both tiers
    at once** — rule 1's violation contained inside a single path — and it needs a split between
    "units the fleet owns" and "drop-ins this box owns", not a deletion.

    Measured while chasing this, and recorded because it cost a wrong conclusion: BusyBox `find` on
    QTS has no `-mindepth`, so `find ... -mindepth 1 | wc -l` printed `0` on a directory holding 14
    entries, and read as "the export is empty" — the opposite of the truth. Item 8 governs everything
    that runs on those boxes, and a probe that fails silently is indistinguishable from a finding.

87. **`cubox-shared-apply`'s pass gate was PERMANENTLY true, because `worker.sh` holds the pass lock
    for the LIFETIME OF THE PROCESS, not for the pass — so the T2 rollout could deliver a file and
    never make the fleet run it.**

    `cubox-shared-apply`'s comment stated the contract plainly: "worker.sh takes an EXCLUSIVE flock on
    this file for the whole pass." That was false, and the code below it was wrong in exactly the way
    the comment was. worker.sh took `exec 9>"$LOCK"` + `flock -w 3600 9` ONCE, at top level, before
    `main`, and `flock` appears exactly twice in the file — there is no `flock -u` anywhere. So the
    lock was released only when the process died. `ExecStart=/bin/bash .../worker.sh loop` runs
    `while : ; do pass; sleep; done` INSIDE that one process, and `Restart=always` means it does not
    die. Measured: pid 625 on cubox-1 had held it for 475 minutes; pid 617 on cubox-2, 1427.

    `pass_in_flight()` is a non-blocking `flock` from a DIFFERENT process, so it could only ever
    answer "in flight". The decisive measurement is one second of clock — a pass summary at
    `21:27:36`, and `deferred ... a pass is in flight` at `21:27:37`, with zero ffmpeg processes
    running and `jobs=0`. Over 23 hours that produced **92 consecutive deferrals on cubox-1**, against
    a box that completed 262 passes in the same window.

    **The consequence is worse than a delayed restart, and it is the plan's headline claim.** The file
    still landed in `/etc` — but a running `bash` has already parsed the script it is executing, so
    the `loop` process kept running the OLD worker until something restarted it, and nothing would.
    "Publish a worker change with no rebuild and no reboot" did not hold. Nothing surfaced it: the
    primary check was green (files delivered), both boxes agreed, and `restart-pending` sitting in
    `/mnt/state` is not something anything watched.

    **The belief was already measured and written down, in three places, and the newest artifact
    still re-stepped it.** `configs/monitor/app/boxfacts.sh` (2026-09-26) says in as many words that
    `held` "deliberately does NOT mean 'busy transcoding': the lock is held through the 300 s idle
    sleep between passes too, so a check that read it as 'a pass is in flight' would be permanently
    UNKNOWN on a fleet whose worker always runs" — and it reports three values rather than two for
    that reason. Item 68 is about the same lock. A session-local waiter was also built on it. So this
    is not an unknown-unknown: the repo knew, and a later artifact written from the same wrong premise
    produced a permanent, silent, self-consistent failure. That is item 56's family with a fourth
    instance, and the lesson is that documenting a trap in one file does not protect the next file
    written by someone who has not read it — only making the code match the contract does.

    **Fixed in worker.sh, not in the applier**, and that choice is the point: the applier tests a
    path, and the path was always right. Moving the lock into `with_lock`/`lock_take`/`lock_drop`
    around `pass_body()` (and `probe_run_body()`) makes the code match what the comment already
    claimed, needs no applier change, and is pure T2 — no rebuild, no reboot.

    **It also preserves what the lock is actually for.** The old comment chose a blocking `flock` "on
    purpose" so a manual run would wait rather than fail — but with the lock held forever, a manual
    run against a live service could only block for an hour and then die. Per-pass is what delivers
    the intended behaviour, because the wait is now bounded by one pass.

    **Bootstrap ordering, because the fix cannot deliver itself:** the new worker.sh arrives THROUGH
    this applier, and the applier cannot restart the worker until the new worker is running. The first
    activation after the fix needs one manual `systemctl restart cubox-transcode` per box. After that
    the loop closes. A fix for a delivery bug that is itself delivered by the broken mechanism is a
    general shape worth recognising early.

    Two things this did NOT fix and should not be read as fixed. The narrow TOCTOU window between the
    check and the restart stays (a pass can begin in between and be killed) — item 65 is what makes
    that acceptable. And the per-pass lock changes what the monitor's `pass_lock=free` means: it no
    longer implies "the worker is stopped", only "idle between passes or stopped". Its consumers read
    it as evidence and never gate on it, so no verdict changed, but `boxfacts.sh`'s comment was
    updated because leaving it would have re-created this item's own defect in the file that first
    documented it.

88. **The fix for item 87 re-stepped the exact trap its own file documents, one function below the
    paragraph warning about it — and the failure mode was MUTE LOGGING, which is indistinguishable
    from a stall.**

    `lock_drop()` was written as `flock -u 9 2>/dev/null || true` followed by `exec 9>&- 2>/dev/null`.
    A command-less `exec` applies its redirections to the CURRENT SHELL permanently — that is the
    idiom behind `exec >logfile` — so `exec 9>&- 2>/dev/null` sent this shell's stderr to `/dev/null`
    for the rest of the script. Every `log()` writes to `>&2`, so the worker went silent after its
    first pass.

    The paragraph warning about precisely this sat in `lock_take()`, directly above, quoted from the
    original lock block: "NEITHER REDIRECTION HERE MAY BE `2>/dev/null` ... `--dry-run` exited 1
    having printed NOTHING on either stream." It was copied faithfully into `lock_take` and then
    ignored in `lock_drop`, which was new code written in the same sitting by the same hand.

    **How it presented, and why that matters more than the bug.** A candidate worker run in `loop`
    mode for 12 s printed two lines and stopped. That reads as a worker that STALLED after one pass —
    a serious, plausible failure, and the honest conclusion to draw from the log alone. It had not
    stalled: it completed 10 passes normally. The only thing that exposed it was a SECOND, independent
    signal disagreeing — the pass count in the same run was ~10x lower than the expected rate, and
    the count came from the same log, so the discrepancy showed up as "the log says one thing and the
    rate says another" rather than as anything in the text.

    **A silent logger and a dead worker produce identical evidence.** This is item 76's shape (a
    field whose "off" value is also its "never asked" value) applied to the whole stderr stream: once
    every diagnostic channel is suppressed, the absence of output cannot distinguish "nothing
    happened" from "nothing was recorded". Anything that redirects the shell's own stderr is therefore
    not a cosmetic choice, and the check for it is a side-channel (a counter, a rate, an external
    sampler), never the log itself.

    Re-confirmed after the repair, same box, same harness, both workers run back to back: before,
    `free=0 held=15` over 11 passes; after, `free=12 held=3` over 10 passes. The pass counts matching
    is what proves the earlier `passes=1` was the logger, not the lock.

89. **A harness's macOS shims SHADOW the real tools when it is run on the box, so its
    `timeout` bounds vanished and its watchdog could never trip — and the harness is the one
    place nobody re-checks for that.**

    `scripts/test-worker.sh` opens with two shims for tools the Mac lacks, installed into a
    scratch `PATH`: a `timeout` that strips the duration, and a `stat` that translates `-c %Y`
    to BSD `-f %m`. Both are correct on macOS and both are HARMFUL on GNU coreutils, and the
    file installed them unconditionally — including when it runs on a CuBox, which it must,
    because the item 68 and pass-boundary guards need `flock`. Measured on cubox-1, 2026-10-03:

    - `stat -f %m F` means "report on the FILESYSTEM" to GNU stat, so the shim errored; with
      the worker's `2>/dev/null` that became an EMPTY `mtime` on every sample, so
      `[ "$mtime" != "$prev_mtime" ]` was false forever, `stall_watch`'s freeze counter could
      never reach `STALL_SAMPLES`, and `stall_case deadlock` spun against a stub whose whole
      design is to never exit. **Two hours of wall clock, ended by hand.** The visible symptom
      was a test process in `do_wait` with a live `sleep 1` child — indistinguishable, from
      outside, from a slow suite.
    - The timeout shim DISCARDS the duration, so every `timeout N` in the file silently became
      unbounded. That includes the item 68 guard's `timeout 8`, whose entire purpose is to
      notice that `--status` blocked. **A bound that is not a bound is item 80's vacuous guard,
      sitting inside the harness that exists to catch vacuous guards.**

    Both are the same move: a tool that is absent on the developer's machine gets a local
    double, and the double is then carried to the machine where the real tool exists and
    quietly wins. The fix is one condition per shim — install it only when the real tool cannot
    do the job (`timeout --version` fails, `stat -c %Y /` fails). The general form: **a shim is
    a portability hack, and a portability hack that does not detect the platform is a
    downgrade.**

    **What made this findable, and what did not.** Nothing in the output said "shim". There was
    no wrong answer to read — there was NO answer, for two hours, which is the failure mode
    that gets attributed to the environment and then to the box. What settled it was going to
    the process itself (`ps -eo pid,ppid,etime,args` showing the fake-ffmpeg alive at 01:59:59
    with a `sleep 1` sibling, then `/proc/<pid>/wchan` reading `do_wait`) instead of re-reading
    the harness. The code was not wrong in the way reading it would suggest; every line of it
    was right on the machine it was written for.

    **And the corollary, which is a property of the harness rather than a bug.** Neither host
    runs the whole file. On cubox-1 there is no `ffmpeg` on PATH — the fleet's only build is at
    `/usr/lib/jellyfin-ffmpeg-v4l2/bin/` — so the REAL-artifact gates run on the Mac and are
    SKIPPED on the box, while the `flock` guards are SKIPPED on the Mac and run on the box
    (153 checks here, 136 there, 0 failed on both, measured 2026-10-03). "Green" therefore names
    a host, and a claim that the suite passed has to say which one. That is now written at both
    gates rather than inferred from the header's "Mac-side, no box required".

90. **The drift check compared each box against a copy it CALLED "the repo", and the copy was
    the stale side — so a correct check spent thirteen hours reporting the fleet as the
    deviant.**

    On 2026-10-04 the monitor showed, on both boxes, an amber that had opened within 83 seconds
    of the other — `cubox-1 worker_drift` first seen 2026-10-03 21:10:34Z, `cubox-2` at 21:11:57Z,
    640 and 639 observations — and those two instants are the minute generation 0002 landed.
    The message read:

        worker.sh on this box differs from the repo (1f3ac6c8c5d2 vs 143573c6fd8d):
        6 functional difference(s), 0 dead default(s); first: repo 'pass() {' vs box ...

    Measured, all four values, rather than argued:

    | | md5 |
    |---|---|
    | repo `configs/transcode/worker.sh` | `1f3ac6c8c5d28d2de3a1e081e55809f8` |
    | cubox-1 live `/etc/cubox-transcode/worker.sh` | `1f3ac6c8c5d28d2de3a1e081e55809f8` |
    | cubox-2 live `/etc/cubox-transcode/worker.sh` | `1f3ac6c8c5d28d2de3a1e081e55809f8` |
    | the monitor's "repo" | `143573c6fd8df9cc8bb4b5baff66e2fa`, mtime 2026-09-30 22:18 |

    Both boxes were byte-identical to the repo. The file the check called "the repo" is
    `$MONITOR_DIR/expected/worker.sh`, and it is a **snapshot** written by
    `15-deploy-monitor.sh:475` — taken three days before the fix it was being compared against
    was even authored. The first functional difference it printed, `pass() {`, is the OLD
    definition; the box has the new `lock_take`/`lock_drop`/`with_lock` machinery. **The check
    was describing item 87's fix accurately and attributing it to the wrong party.** An
    operator reading that line concludes the fleet is running code nobody deployed. The truth
    was the exact inverse.

    **Why it cannot self-heal, which is the actual lesson.** One comparison has two sides, and
    after the T2 migration the two sides are maintained by different mechanisms: the box's side
    now changes through `cubox-app activate` (the shared layer), while the reference side changes
    only when someone runs `15-deploy-monitor.sh`. Nothing on the path that changes `worker.sh`
    touches the file the check compares it to, so the reference is behind after **every**
    rollout, by however long it takes a human to notice an amber they have already been taught
    to read as "the fleet". This is item 64's rule outliving the structure it was written for:
    "compare the box against the repo, never against T2" is exactly right, and it silently
    assumed the monitor's copy of the repo was live. It never was — it just happened to agree
    until the fleet started changing through a path that does not go past it.

    **The fix, and what was deliberately not done.** `_ref_age()` in `checks/cubox.py` stats the
    reference and the age now travels with **every** verdict — `reference taken 2026-09-30 22:18,
    3.5d ago` — and the title, the four messages and the evidence key (`repo_md5` →
    `reference_md5`) all name the reference copy instead of the repo. A copy that is older than
    the fleet can no longer read as a box that has gone rogue; the operator has the whole story
    from the incident line. What was NOT done is the tempting fix: having `16-fleet-rollout.sh
    --activate` refresh the reference. `16` knows only Backup-NAS and the two boxes, while the
    monitor holds its own macvlan address on **Storage**-NAS — so that fix would make a rollout
    depend on a monitoring service being deployed and reachable, and a monitor outage would
    block an activation. **A check may depend on the fleet; the fleet must not depend on the
    check.** The reference still needs `15-deploy-monitor.sh` after a rollout, and that is now a
    documented consequence rather than a trap.

    **Both incidents resolved on the first epoch after the refresh** (green 63 → 65, 0 errors,
    container `healthy`, 0 restarts) — which is item 75's fail→ok round trip and the reason the
    fix was verifiable rather than merely plausible. The general form is item 85's sibling:
    **a record that outlives the thing it describes must name which version of that thing it
    describes** — 85 said which *boot*, this one says which *copy*.

91. **A deferred-work note is a design assertion nobody re-measures, and this pair prescribed
    machinery the problem did not need — while reading as settled fact.**

    Two thresholds in `checks.conf` carried `claim =` lines beginning *NOT YET IMPLEMENTED* and
    *PHASE 3*. They are why tasks #29 and #59 sat open. Both were wrong, and not in their
    conclusion — the checks are worth having — but in the mechanism they said the work needed:

        That two-sample comparison needs the previous interval's sample from the store,
        which the collector does not hand to checks yet.

    That is a plumbing change: a store handle added to `Context`, so a check can read its own
    previous epoch. It is also unnecessary, and treating it as settled is what kept the work
    deferred. Two measurements replaced it, neither of which the claim had:

      * **The worker removes its temp on every path that ends a job.** Success renames it to
        the final artifact (`worker.sh:967`), failure deletes it (`:989`). The one exception is
        a failed rename, which leaves the temp and reports an environment failure — a real
        fault, not a confusing one. So "does a `.part` exist" is uninteresting; "does one exist
        with **no pass in flight**" is decisive, and it needs no second sample at all. The
        claim's own warning — *a naive count would be RED on a fleet transcoding normally* — is
        true, and the pass lock is what makes the count not naive.
      * **`pass_lock` only became usable on 2026-10-01**, when item 87's fix moved the lock from
        per-process to per-pass. Before that `held` was the permanent state of any running box
        (item 87 measured 92 deferrals against 262 passes on that reading), so a check written
        earlier *could not* gate on it and had to infer running-ness from growth instead. The
        claim was not careless; it was written against a fleet that no longer exists, and
        nothing marks the difference.

    The heartbeat half needed one further fact, and it was found by reading `lock_take()`
    rather than adding a probe: it opens the lock with `exec 9>"$LOCK"` — a **truncate**
    redirect — so the file's mtime *is* the current pass start, and `with_lock()` takes it once
    per pass. That is the gate. `run/<host>.job` is written at job START and **never cleared**
    on completion, so without it a box whose current pass has not reached its first job grades
    the *previous* pass's heartbeat.

    **And the capture of 2026-09-26 was already carrying the false RED that version would have
    produced:** `heartbeat_mnt 1790390408` against `last_end_mtime 1790408209`, i.e. a heartbeat
    4 h 58 m OLDER than the pass that had just ended. Graded, it is a red on a box that was
    working when the probe ran — on the first live poll, on both boxes, with the amber that
    item 72 says trains an operator to ignore red. That capture is now the FIRST case in the
    new test, unmodified: the measurement, not a construction.

    The check therefore refuses to grade without one of two positive facts — the heartbeat is
    not older than the pass lock, or an encoder's output exists right now — and an absent
    `lock_mtime` (the state of every box that has not taken the probe deploy) reads as
    *cannot tell*, not as *fine*. The general form: **a note that says what must be built is a
    hypothesis, not a specification — when the work is picked up, re-derive the requirement
    from the code it describes.** Item 64's rule from the other end: the description is not
    the thing, and the fleet the description was written against is not the fleet you have.

    A SECOND INSTANCE, from the task list rather than from a source comment, and it sharpened
    the rule. A note read *"no check reads `unit_active_state` / `unit_state`"* — and by the
    time it was picked up, `unit_active_state` was read by three checks, two of them written
    days earlier. Only the `is-enabled` half was still unread, and the whole gap it stood for
    collapsed to one word: a *stopped* unit and a *disabled* one were indistinguishable, and
    they have different lifetimes — this fleet's remedy for a wedged box is a reboot, and a
    reboot brings back the first and not the second. **A stale note does not stay the same
    size.** Left alone it reads as a standing invitation to build something large; re-read, it
    is usually a sentence that was true once. Measure the note first, then size the work.

92. **A state machine with exactly one exit has no exit for the subject that stops being
    gradeable — and the docstring claiming otherwise had been there, unread, for as long as
    the machine had.**

    The monitor's board carried a red that **no action could clear**:

        storage|tvh_response_ms|tvh-http
        severity red, state unknown, resolved_at NULL, observed_count 38,
        first_seen 2026-09-26, on a TVH answering 401 in 3-5 ms the whole time.

    TVH has authentication ON, so every probe returns 401 and the check — correctly — refuses
    to read "any HTTP code" as health, because a 500 would then read green. So the check can
    now only ever return UNKNOWN. `sync_incident` has exactly one exit from the board, a
    POSITIVE observation, and UNKNOWN deliberately FREEZES rather than resolves (that rule is
    right and is now asserted by a test, so nobody "fixes" it: the absence of an answer is not
    the answer "fine"). A subject that stops being gradeable therefore had no exit at all. Item
    72: an alarm nobody can clear is how an operator learns to ignore red.

    Three faults, each hiding the next, and only the first was reachable from the docstring:

    | # | Fault | Why it stayed invisible |
    |---|---|---|
    | 1 | `severity` was written once at INSERT and never updated, so a frozen row kept the `red` it earned while it was still gradeable | `sync_incident`'s docstring **said "severity is capped"**. A documented behaviour that was never implemented |
    | 2 | A row that started FAILING again stayed labelled `unknown` | `unknown` means "can no longer be observed"; the machine asserted that during epochs in which it was being observed, and failing |
    | 3 | There was no operator exit at all — not a CLI, not a branch, nothing | It was never needed until a check became ungradeable, and then it was the only thing needed |

    Fault 2 is what makes fault 1 dangerous rather than untidy. Both readers sort by
    `severity = 'red' DESC`, so an uncapped frozen red **outranks every live red on the
    dashboard** — the row nobody can see is pinned above the rows somebody can. And the cap is
    only honest *while the row really is unobservable*, so capping without unfreezing would
    have been a second lie in the safe-looking direction.

    The fix added a `dismissed` state, a `dismiss.py` operator verb, and the cap. Two details
    are the ones worth carrying forward:

    - **`dismissed` is not `resolved`, and the distinction is the point.** `resolved_at` stays
      NULL. `resolved` asserts "a positive observation proved this gone"; a dismissal asserts
      "a human looked and decided this should stop being shown". Collapsing them would let a
      later reader treat an operator's judgement call as a measurement. It is also what keeps
      the history honest: the row stays on the board's history beside the new incident that a
      real failure opens afterwards, starting from `pending` and re-earning its streak.
    - **A fix that does not reach the row it was written for is not a fix.** The cap must
      re-assert itself on the already-`unknown` branch, not only on the open->unknown
      transition — because the live row was ALREADY frozen when the cap was written, and
      capping only on transition would have left it red forever *with the fix deployed*. This
      was verified live (`red unknown` -> `amber unknown`) rather than reasoned about.

    The general form, and the reason this is item 91's sibling rather than a repeat of it:
    **item 91 was a note describing work that had not been done; this is a note describing
    behaviour that was not there.** Both read as settled. A docstring is not a specification
    and it is not a test — "severity is capped" was a claim about code, written by the person
    writing the code, and it survived unexamined because the only reader it ever had was
    someone already inclined to believe it. When a comment makes a claim about *behaviour*,
    that claim is exactly as good as the assertion under it, and if there is no assertion the
    claim is a hypothesis. It costs one test to find out which. It cost a permanent red, and a
    week of an operator learning that the board's reds are decoration.

93. **The promotion is a two-way loop, so pruning a running box is undone inside one save
    tick — and four separate measuring tools agreed with the bug, each reporting a confident,
    specific, wrong number.** Item 86 named the mechanism; this is it running, plus the
    measuring traps that nearly stopped it being seen.

    THE MEASUREMENT. Both exports held 57 entries under `etc/systemd/system`, and all 57 were
    paths the deployed `nfsroot` also carries — zero T3 content. Deleting all 57 on both boxes
    took the tree to nothing. Within about a minute cubox-1 was back to 57 entries, with the
    same contents, while cubox-2 stayed empty. Not a failed delete: the next command after the
    delete had confirmed the directory was gone.

    WHY IT CAME BACK, and why that makes the loop two-way. `cubox-state-save.timer` fires every
    15 minutes and `save_etc()` copies the box's LIVE `/etc` into the export. The live `/etc`
    holds the export's copy of every one of those files, because the boot restore put it there —
    `restore_etc()` runs before everything and rsyncs `$STATE_DIR/etc/` over `/etc`. So the
    export writes itself into the live tree at boot and the live tree writes itself back into
    the export every 15 minutes. Neither direction is visible from the other side, and the two
    together mean **an export promoted before the fix landed re-promotes itself forever**; the
    fixed `save_systemd()` de-promotes on every save, which is what makes it converge — but only
    once that code is actually running on the box.

    THE DISCRIMINATOR I GOT BACKWARDS, which is the part worth keeping. To tell "a save tick
    re-promoted it" from "the prune silently failed", I compared the re-created file's comment
    wording against the image's: the live `/etc` is seeded from the image at boot, so a fresh
    save should have carried the IMAGE's wording. It carried the export's. I read that as
    *falsifying* the re-promotion — but the premise was the very thing item 86 disproves: the
    live `/etc` is NOT the image's, it is the export's, because the restore overwrote it. **The
    control I used to test the hypothesis was an instance of the hypothesis.** One ssh to the
    box and one `cat` of the live file settled it in a way no amount of reasoning about the NAS
    could: the live file carried the export's wording, exactly as the loop predicts.

    THE MEASURING TOOLS, all four of which lied in the same direction — toward "clean":
    * `find . -mindepth 1` is not BusyBox. QTS's `find` printed its usage text and exited
      non-zero; the loop body never ran once, and the script reported `0 image-owned, 0
      layer-owned` — a clean bill of health for a tree of 57 promoted paths. This is item 80's
      shape precisely: an unreachable body reading as a guarantee.
    * `find -maxdepth 1` likewise, and its empty output was read as an empty directory.
    * `cmp` FOLLOWS SYMLINKS. The `.wants` entries point at absolute paths
      (`/lib/systemd/system/logrotate.timer`), which resolve against the NAS's own filesystem
      rather than the tree under comparison, so `cmp` reported 24 healthy paths as drifted. The
      measuring tool's resolution context was not the thing being measured.
    * The prune counter incremented per *candidate*, not per success, and printed `pruned 57`
      for a 56-item tree — the extra item being `etc/systemd/system` itself, deleted because the
      guard `case "$rel" in */etc/systemd/system)` requires a leading path component and so
      never matched the bare relative path.

    THE RULE. Every one of those four reported a specific number and none was caught by
    re-reading its own output; each surfaced only from a second measurement taken through a
    *different* mechanism (a content diff, a live read, an `ls`). **Agreement between a tool and
    your expectation is not evidence when the tool is the thing you were already trusting** —
    and on this fleet the tools are BusyBox, a foreign filesystem, and a clock stuck at epoch,
    so "measure it twice, differently" is not caution, it is the only method that has ever
    worked here.

    CONSEQUENCE FOR THE ROLLOUT, and it removes a step rather than adding one. The hand-prune
    is unnecessary: the fixed `save_systemd()` de-promotes on every save, so the export
    self-heals within one tick of the new image booting. The acceptance test is therefore *"the
    export de-promoted by itself"* — which is strictly stronger than a prune performed by hand,
    because it exercises the shipped code instead of a transcription of it (item 84).

    MEASURED 2026-10-04 — that acceptance test was run and passed, on both boxes, with nothing
    done by hand. Both exports went **57 → 1** (the `etc/systemd/system` directory itself, and
    nothing under it) on the first save after the new image booted:

        cubox-state: de-promoted 56 image/layer-owned path(s) out of the state export

    cubox-1 at 19:05:04Z, cubox-2 at 19:09:08Z. The first save of a boot is gated `OnBootSec`,
    so the self-heal lands about **ten** minutes in, not fifteen — worth knowing before calling a
    silent export a defect. Two things came out of the "before" measurement that the reasoning
    above had only assumed:

    * **All 57 were T1-owned and none was T3.** Classifying every path of the subtree against
      `/usr/lib/cubox/etc.list` (885 entries — and the shipping `etc.cpio` holds exactly 885
      members, so the inventory and the seed agree) and against `fleet/applied.files` left nothing
      over. The subtree was not *partly* shadow, it was **entirely** shadow: nine files, thirty-five
      symlinks and thirteen directories of image content wearing a per-device export's clothes.
      That is the worst case item 86 describes, and it was the live state on both boxes.
    * **The shadow is real, and a content diff is the only thing that can grade it.** Two of the
      nine files differed from the shipping image — `ifup@eth0.service.d/override.conf`
      (`fd4c2f41` on the box, `8b015227` in the image) and `networking.service.d/override.conf`
      (`65c4d9f9` vs that same `8b015227`). The diff proved **comment-only**: all three carry
      `[Service]` and an empty `ExecStop=`, so the item-27 protection was intact and the reboot was
      safe. The shape is what matters — the image having *unified* the two drifted copies (item 63)
      is precisely the kind of edit that reaches no box that has ever saved, and presence proves
      nothing about it (item 64).

    One asymmetry to expect rather than debug: de-promotion prunes the **export**, not the live
    `/etc`. cubox-1 came up with the stale `fd4c2f41` in its live `/etc` — the restore had written
    it over the fresh seed, which is this loop running forwards — and it stays there for that boot.
    The next boot is clean, because the export no longer holds a copy to write back. **The loop is
    broken at the export, and that is the right end to break it**: the live tmpfs is rebuilt from
    the seed every boot, so the export is the only copy that persists.

94. **A control is only a control if it differs from the treatment in exactly the variable under
    test — and a self-inflicted regression reported as pre-existing is the worst possible
    outcome, because it closes the investigation.** The defect below is small; the reason it
    took three attempts to find is not.

    THE CHANGE. `applied.writer` on both boxes read `cubox-12026-10-03T00:46:37Z` — a hostname
    glued to a timestamp. `cubox-app:294` writes `AUTHOR` as
    `printf '%s  %s\n' "$(hostname)" "$(date -u ...)"` (two fields), and the applier recorded
    the whole line with `record applied.writer "$(cat "$root/AUTHOR")"`. Cosmetic in effect —
    nothing compares the field — but wrong, so it was fixed at both ends: the applier takes
    `head -n1 ... | awk '{print $1}'`, and `test-shared-apply.sh`'s fixture now writes the real
    two-token shape instead of the single token it had been writing.

    THE REGRESSION. `test-shared-apply.sh` then reported `activate <gen> succeeds` RED on
    cubox-1. The first applier edit had dropped a `|| true` that the original carried:

        author="$(head -n1 "$root/AUTHOR" 2>/dev/null | awk '{print $1}' || true)"

    Without it, a generation with **no** `AUTHOR` file — the ordinary hand-staged case, and
    generation `0000` in the fixture — makes `head` fail; under `set -o pipefail` the pipeline
    returns 1 and `set -e` kills the applier *after* dropped paths were already deleted and
    *before* the ownership record was written. The symptom is therefore not an error about
    `AUTHOR` at all: it is a **half-applied generation**, which is the failure mode the applier
    exists to prevent. Item 26's family, in the one script where the blast radius is `/etc`.

    THE METHODOLOGY ERROR, which is the actual lesson. It was reported as pre-existing. The
    "pristine" isolation run reverted the *fixture* line while continuing to use the already
    modified applier — so both arms of the comparison carried the variable under test, and the
    one arm that was supposed to be the control was not one. This is item 58/item 93 again in
    its most tempting form: the run looked like a controlled experiment, and its output was
    consistent with the wrong conclusion, so nothing in it invited a second look.

    WHAT SETTLED IT. A three-way control with the arms genuinely separated, plus an `xtrace`
    wrapper (`exec bash -x .../cubox-shared-apply "$@"`) on the failing arm, which printed
    `+ author=` and then nothing — the assignment was the death. A: original applier +
    pristine fixture = 94/0, which is the true baseline and disproves "pre-existing".
    B: fixed applier + fixed fixture = 94/0. C: original applier + fixed fixture = 93/1,
    `[FAIL] author recorded (not the applier) -- got 'box-a  2026-10-03T00:46:37Z',
    want 'box-a'` — reproducing the live value byte-for-byte, which is what makes the fixture
    change a real guard rather than a cosmetic one.

    THE RULE, since this file has now recorded it three times in three disguises: when a test
    goes red after your own edit, the prior probability is **you**, not the codebase. Assert
    that by constructing the control so that reverting *your* change is the only difference —
    not by reasoning about which files "should" be involved. And note the delivery asymmetry
    that survived all of this: the display fix (`16-fleet-rollout.sh`, a Mac script) is live,
    while the applier's own fix is T1 and does not reach a box until the next rebuild →
    `02 --deploy` → `02` → reboot. **A fix that has landed and a fix that has shipped are
    different states, and only one of them is visible in the repo.**

    ADDENDUM, same session, one artifact later: the identical trap reappeared inside the NEW
    code written to avoid it, and it made a safety guard UNREACHABLE. `04-flash-cubox.sh
    --push` refuses a card it cannot identify, and the extraction that feeds that refusal was
    `CARD_ID="$(grep -ao 'setenv cubox_id ...' file | awk '{print $3; exit}')"`. `grep` exits
    **1 when it matches nothing** -- which is exactly the "no cubox_id on this card" case the
    next branch exists to report -- so under `set -e` the pipeline died at the extraction and
    the refusal message never printed. Measured: the script exited 1 having said nothing at
    all, which reads as a crash rather than as a decision. The outcome (no write) was correct
    for the wrong reason, and item 80's question -- "can this line be REACHED?" -- is the one
    that found it. `awk` alone does the match, the print and the exit-0 either way.

    The same test run leaked a mount: the body died after `mount` and before its `umount`, so
    the next run failed with "already mounted", an error that points at the wrong cause
    entirely. Both are now structural rather than fixed-in-place -- one `trap ... EXIT` covers
    every branch, and a pre-emptive `umount` makes an interrupted run self-healing. **A guard
    that cannot print its refusal is not a guard, and a failure path that leaks state turns one
    bad run into a confusing second one.

95. **A diagnostic that runs through the same broken thing it is diagnosing cannot be believed —
    and this one did not merely fail to diagnose, it asserted the opposite cause, confidently.**
    `04-flash-cubox.sh` writes the bootloader with `sudo dd`. When that failed on 2026-10-05 the
    post-mortem dumped `lsof` (also under `sudo`), got nothing, read the silence as "no userland
    process holds the device", attributed the claim to the kernel, and told the operator to
    **eject the card and re-attach it**. The card had never been busy. The true message —
    `sudo: a terminal is required to read the password` — had been printed to the terminal five
    times over, once per retry, and the post-mortem never looked at it.

    Three faults stacked, each hiding the next, which is why the fix is in three places and not
    one. **The retry loop discarded stderr**, so the only direct evidence was thrown away and the
    reader was invited to supply a cause. **The loop itself was wrong**: it retried a *permission*
    failure five times with 20 s of sleeps, treating every failure as contention because
    contention was the only failure it had ever been written for. And **the post-mortem's `else`
    was a single-cause assertion** — "lsof names nothing, therefore the kernel holds it" — when
    lsof naming nothing is equally consistent with lsof never having run: items 46/62, in the one
    place where the two collapsed branches need opposite remedies.

    What made it cost real time is structural rather than careless. **Every step before the write
    runs unprivileged** — `diskutil partitionDisk`, the format, the mount — so sudo's first real
    use is the SPL write, *after* the card has been erased and partitioned. An unusable sudo is
    therefore not a precondition, it is a mid-run failure arriving at the one point in the script
    least able to interpret it. Step 4b now settles the privilege before the first write; the
    post-mortem's remedy follows the classified cause rather than the only one the author had
    met; and `dd_failure_cause()` is exercised by `scripts/test-flash-postmortem.sh`, which
    extracts it from the script instead of retyping it — item 84's rule, in a file small enough
    that the temptation to retype it was real.

    **MEASURED end to end, 2026-10-05, against a throwaway 8 GB disk image** (so the guard is
    proved with no card in the machine). With sudo unusable and no tty, the script reproduces
    the original failure exactly -- `sudo: a terminal is required to read the password` -- and
    now stops at step 4b before the erase: `NOTHING HAS BEEN WRITTEN TO /dev/disk4. It is
    exactly as it was.`, exit 1, and `diskutil list` afterwards shows the image carrying no
    partition table at all. The same command under the old code erased and partitioned that
    image first, and then explained the subsequent `dd` failure by telling the operator to
    eject a card that was never busy.**

96. **A line that reads a file into itself is a deletion — and it hid at the end of a script whose
    real work was somewhere else.** `open(p, "w").write(open(p).read())` is a no-op only if you read
    it left to right as a human does. Python evaluates the truncating `open(p, "w")` FIRST and the
    argument second, so `open(p).read()` returns `""` and the write replaces the file with nothing.
    It was the last line of a scratch script that had just done twelve legitimate `str.replace`
    edits, carried over from an earlier block where it had been meant as a "make sure the file
    exists" touch. `docs/09-monitoring-system.md` — 60 KB, 1,043 lines, the whole design record of
    the monitor — went to zero bytes two minutes after it was moved into the new repo.

    **The failure then disguised itself twice.** The next step's thirteen replacement targets all
    reported "not found", and the summary line read `doc: no stale paths left`, because searching
    an empty file for a string and searching a correct file for a string it does not contain are
    the same result. And when the loss was noticed, the reasoning about its cause was **wrong**:
    the stray line was believed to name the *old* path (so it would have created a harmless empty
    file beside the new one), which contradicted the directory mtimes and led nowhere. What settled
    it was reading the command back out of the session transcript — the line named the *new* path
    all along. **A belief about one's own past action is a hypothesis like any other, and it needs
    a measurement rather than a recollection** (items 84, 93) — here, that the `open(p, "w")`
    truncation is visible in the file mtime and invisible in the directory mtime, which is exactly
    the pair of facts that rules the alternative out.

    **THE FLEET REPO HAD NO VCS, AND THAT IS WHAT MADE THIS DANGEROUS RATHER THAN ANNOYING.** The
    recovery came from Claude Code's own `~/.claude/file-history/<session>/<hash>@vN` — versioned
    pre-edit copies kept by the tool, not by the project. Time Machine also held it (a local APFS
    snapshot from 79 minutes earlier) but needed sudo, so the tool's history was the only route
    available from inside the session. Both are someone else's safety net, and neither is a
    substitute for the repo owning its own history: `git init` on this repo shipped in the same
    change.

    **PROVING THE RESTORE IS A SEPARATE ACT FROM MAKING IT.** The recovered copy was accepted only
    after two independent agreements: md5-identical to the snapshot, and the sixteen `grep -n` line
    anchors that had been taken from the live file *before* the move landing on the same lines
    afterwards. The anchors were the load-bearing half — an md5 proving a file matches the thing
    it was restored *from* says nothing about whether that thing was current, and the first
    candidate found in the transcript was a 634-line revision from weeks earlier that would have
    passed a naive "the file is back" check while silently reverting four days of edits.

    **THE MOVE HAD A SECOND SILENT SIDE-EFFECT, OF A DIFFERENT SHAPE.** `deploy.sh`'s
    `rsync -az --delete` had never excluded `ssh/` — harmless while the key lived *in* the source
    tree, because the path then existed on both sides and there was nothing to delete. The moment
    the key was moved to `~/.ssh`, `ssh/` became a path the source does not have, so `--delete`
    would have removed the container's key and `known_hosts` on every deploy and rebuilt them a few
    lines later. The window is small and the outcome usually identical, which is exactly what makes
    it worth excluding rather than relying on the rebuild: **a `--delete` is scoped by what exists
    on the source side, so moving a file out of a tree silently widens the blast radius of every
    exclusion list that named it.**

97. **A message that says "I have not been told X yet" is not a message that says "X is wrong" --
    and the fleet's "bit-corruption" was the first read as the second.** `Dinofarmi-(S)_-_Pieni-
    villikko.-Dinof.ts` (595.25 s, sat at 2/3 strikes) carried `non-existing SPS 0 referenced in
    buffering period`, `non-existing PPS 0`, `decode_slice_header error` and `no frame!` in its
    attempt log. Read cold, that is the signature of a damaged H.264 payload, and it was read that
    way. It is not damage. The decoder is reporting that it has not yet been handed a parameter
    set: the file's first one arrives about 0.9 s in, which is what a recording that BEGINS MID-GOP
    looks like, and decoding recovers at the first IDR. The artifact is confined to the head -- in
    the attempt log all 23 occurrences sit at lines 1-138, before ffmpeg has even finished probing
    the input, and every one of the 558 s of decode that followed is clean.

    Four measurements, each with the control that makes its silence mean something:

      - UNIVERSE. A full software decode of the failing file AND three that are published and
        served -- `Egyptin-kadonneet-aarteet` (820 s), `Frendit` (809 s), `Futurama_-_Alkuperäisen-
        Star-Tr` (1801 s) -- gives head-failure counts of 23 / 29 / 9 / 20 and `corrupt decoded
        frame` = 0 in all four. A published, playing file carries MORE head failures than the
        failing one. The artifact is universal; only its wording varies (`non-existing SPS` vs a
        bare `decode_slice_header error`), and that varies with where in the GOP the recording
        happened to begin.
      - TRANSPORT. A whole-file demux at `-err_detect crccheck+bitstream+buffer` reports
        `Continuity check failed` ZERO times over 349 MB. The control is the point: overwrite 40 TS
        packets with copies of 40 others -- identical 188-byte alignment, so the continuity counter
        is the ONLY defect introduced -- and the identical command reports 9. The instrument can
        say no, so its silence here is evidence.
      - PATH. md5 of the file read locally on Storage-NAS and read over NFS from cubox-1 are equal,
        twice each (`1cb5935b287240f0b4da3b6fed666fb9`). This file's bytes reach the CuBox intact
        and reproducibly, so the NFS share is not the corruption channel.
      - DECODER. The attempt log itself -- the box's own `jellyfin-ffmpeg` 7.1.4, 558 s of decode --
        carries 0 `corrupt decoded frame`. That metric DOES fire when there is damage: the
        2026-09-25 deadlocking files carried 213-259 of them. The zero is a measurement, not a
        blind instrument.

    What actually killed the job was item 52's drain deadlock, not its input: the log's last line is
    `frame=13953 ... time=00:09:18.80` of a 595.25 s source, with no error, no `Conversion failed`
    and no drain message -- the stall watchdog ended it. `CAPTURE_BUFFERS` was 128 on cubox-1 and 64
    on cubox-2, and the deadlock landed on the same frame at both. That is item 70's result a third
    time: the pool bounds the frequency of the condition, not the condition.

    The two remaining candidates answer structurally, and both are the SAME shape -- they would
    have to drop TS packets, which is exactly what the continuity control above can see. Both DVB
    frontends are ONE device, a Hauppauge WinTV-dualHD (`2040:8265`, em28xx, one Si2168 per
    frontend), on the USB2 root hub at 480 Mbps; `dmesg` since boot shows registration and a
    firmware load and nothing else -- no reset, no disconnect, no over-current, no frontend error;
    and two services out of a DVB-T2 mux is ~10 Mbit/s against 480.

    **The lesson is the control, not the file.** Every one of these four questions had its answer
    already sitting in the fleet, and three of them were settled by asking whether a KNOWN-GOOD
    artifact produces the same message. A population is what turns "this looks damaged" into "this
    looks like everything else" -- and a diagnostic that reports a number without one is reporting
    a hypothesis. Item 13 asked this exact question on 2026-09-25 and could not answer it: its
    header says so, in the sentence that names the comparison it exists to make.

98. **An A/B whose control never produced the failure proves nothing -- and this one had to be
    re-run to get a control that did.** The item-52 encoder deadlock has been described for weeks
    as a source-EOF drain. It is not. Measured 2026-10-09 on `Dinofarmi-(S)_-_Pieni-villikko.-Dinof.ts`
    (595.25 s): the frame counter stops at 13953, i.e. source ~558.5 s, while the video stream's last
    packet is at 593.62 s and the audio's at 592.35 s -- **~34 s of BOTH still to come**. Seeked to
    520 s the same source wedges at frame 977, the same source position, so `-ss` does not move it.
    And 64 and 128 both freeze at 13953, which is arithmetic the old story cannot survive: if the
    capture pool were what ran out, 128 would have bought 2.56 s (~64 frames) of extra progress, and
    it bought none. The config's own history had already recorded a non-EOF stall (`09-22_17-30`
    stalled at frame 1649 of ~45013) and filed it as the exception.

    The thread dump at the freeze is item 52's signature, reproduced on demand: `enc0:0:h264_v4l`
    parked in **syscall 168 (`ppoll`) with arg1 = `0xffffffff`** -- an infinite timeout -- with all 21
    other threads futex-waiting, `mux0:mp4` among them.

    The fix is one output option, `-max_interleave_delta 1`. Its default is `10000000` (10 s), and
    `ffmpeg -h full` flags it `E` -- an *encoding/output* option. Measured as a matched pair, same
    source, same `-ss 520`, same `-num_capture_buffers 64`, one option apart:

        default muxer            WEDGED   frozen at frame 977, ppoll(-1)   (the control)
        -max_interleave_delta 1    rc=0   frame 1852, 52124 KiB, 0 muxer warnings

    The artifact grades clean on every axis the worker checks -- h264, `progressive`, one audio
    track, and **zero** `Non-monotonous` / `not in dts order` / `forcing output` lines -- and it is
    not badly interleaved either: 1.91 packets per stream switch against the published single-pass
    files' 1.33, i.e. chunkier, not finer.

    **Then the full source, which is the test the matched pair is not.** The pair above is short and
    seeked; the thing that actually fails in production is the whole file from the start. Run that
    way -- no `-ss`, `-num_capture_buffers 64`, the option in place, the production argv shape --
    `Dinofarmi-(S)_-_Pieni-villikko.-Dinof.ts` **completes: rc=0 at frame 14828, 449,994,703 bytes,
    0.195x, maxrss 123620 KiB.** It does not stop at 13953, which is precisely where the identical
    command without the option stopped, three times, at two pool sizes. `ffprobe` on the output:
    h264 `progressive`, **one** aac track, duration **595.12 s** against the source's 595.25, moov
    present, and zero muxer warnings of any of the four kinds. A 595 s artifact of the full source
    is the thing item 52 recorded as unreachable at this configuration.

    **The control is the part worth recording.** The first attempt at this fix "wedged", and that
    result was carried for a while as evidence that the option does not work. It was worthless:
    `f1` and `f2` were launched in the *same second* on the *same box*, and this hardware has only
    ever run one 1080p VPU stream at a time -- two arms sharing `/dev/video2` measure each other.
    What exposed it was not re-reading their logs but a property of the runs themselves: both
    stopped at frame 978 with ~28 MB, which is a collision, not a result. Run one arm at a time and
    the same configuration wedges cleanly while the option completes. **Two arms in the same second
    is a control that cannot fail, and a control that cannot fail is not a control** (item 94 is the
    same lesson pointing the other way).

    Two claims about the mechanism had to be withdrawn, both mine, and both were load-bearing enough
    to have sent the fix in the wrong direction. The first: that `per_dts`'s `max_interleave_delta`
    escape "is guarded on the very condition that is failing, so it can never fire". Reading
    `libavformat/mux.c` (release/7.1) says otherwise -- the guard
    `nb_interleaved_streams == stream_count + noninterleaved_count` is **satisfied** at `2 == 1 + 1`
    when exactly one stream is starved, and `flush = 1` pops exactly ONE packet
    (`mux.c:1064-1076`), so a firing escape degenerates to passthrough and *cannot* wedge. It is the
    escape's absence that wedges, which is exactly why forcing it closes the hole. The second: that
    the muxer hoards capture buffers. Line 987 already flushes whenever every stream has a packet
    buffered, so in steady state it holds about one packet per stream. **What is measured is that
    the option works, and what the encoder blocks on. The chain from the muxer's window to a 10 s
    default that never opens is not measured and is not claimed.**

    A third claim was withdrawn before it shipped, and it is why worker.sh's comment now says the
    *opposite* of what a draft of it said. The driver's `[h264_v4l2m2m] All capture buffers returned
    to userspace. Increase num_capture_buffers to prevent device deadlock...` reads like a
    steady-state complaint, and the draft asserted it "fires continuously from ~7 s into a HEALTHY
    run" -- which would have made the message worthless as evidence and quietly deleted a real
    signal. The nine probe logs are all still on the box and settle it in one command: the message
    fires in **every one of the five runs at the default muxer (19-82 times) and in none of the four
    runs carrying the fix**, one of those past frame 5943. So it names the condition (the original
    comment was right) and it names the wrong remedy (128 changes neither the message nor the
    wedge). **A plausible-sounding correction is a claim like any other, and this one was a single
    `grep -c` away from being true.**

    Two things were tested and are not the answer, so nobody re-derives them. Mainline FFmpeg will
    not fix this: `v4l2_m2m_enc.c`, `v4l2_m2m.c` and `v4l2_context.c` are byte-identical between
    jellyfin-ffmpeg 7.1.4 and FFmpeg master, and `v4l2_buffers.c` differs only by an include and a
    `fallthrough` macro -- so "drop the fork, go mainline" is a no-op for this bug, because the code
    already *is* the newest code. Nor will the kernel: `drivers/media/v4l2-core/v4l2-mem2mem.c` and
    `.../chips-media/coda` show only treewide refactors and a resume interface. A two-pass split
    (VPU video-only, then `-c:v copy` + AAC) does work -- 242 s + 44 s against the 227 s the
    single-pass costs on the same clip, about +29% -- and is *not* needed; it stays as the fallback
    if some future source wedges with the option in place.

    The guard is a **range check, not a grep**: the option is silently inert before the input, which
    is how the mis-tested attempt could have shipped looking correct. `scripts/test-worker.sh`
    asserts the option's presence *and* that it sits after `-i "$src"` and before the output, and it
    was mutation-tested both ways -- removing it reddens both halves, moving it before the input
    reddens only the placement half.
