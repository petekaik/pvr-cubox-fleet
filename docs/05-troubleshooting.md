# Troubleshooting Guide — CuBox PXE Boot

> **Currency, 2026-10-06.** This guide grew alongside the build and is still
> organised by the original phases, so **its structure predates the current
> design even where its content is current.** Read it like this:
>
> - **Still current** — Phase 1 (SD/uBoot), Phase 2 (TFTP/NFS), Phase 3 (kernel,
>   modules, VPU), the clock entries, and every entry that names a *mechanism*
>   the fleet still uses. `configs/initramfs/`, `configs/state/` and
>   `configs/transcode/` are the source of truth for the parts they own.
> - **Retired, kept as history** — anything about running a Jellyfin *server* on
>   the CuBox, `jellyfin.service`, `/var/lib/jellyfin`, or Jellyfin's own
>   transcode settings. Phase 5 carries its own RETIRED banner; the VPU FFmpeg is
>   the transcode worker's dependency, not a server — and since 2026-10-09 it is
>   the fleet's own mainline build at `/usr/bin/ffmpeg`, so **no Jellyfin-named
>   path exists on the fleet at all** (docs/11).
> - **Superseded rather than retired** — anything prescribing overlayfs, or
>   sizing a workload by counting Jellyfin clients or Docker pulls. The fleet
>   runs one bare-metal worker and no containers; writability is tmpfs
>   (items 22 and 24).
>
> Where this file and `CLAUDE.md`'s four-tier table disagree, the table wins.

## Phase 1: SD Card / uBoot Failures

### "CuBox does nothing when powered on"
**Symptom:** No LED, no console output.

**Causes:**
- Bad 5V supply (voltage too low)
- Wrong polarity on barrel jack (center-positive required)
- MicroSD not inserted properly
- SD card corrupt

**Fix:**
1. Verify 5V/2A supply with multimeter
2. Reseat MicroSD
3. Re-flash SD card with known-good SPL + u-boot.img

### "CuBox stuck at SPL"
**Symptom:** LED on, but no transition to uBoot menu.

**Cause:** SPL could not load u-boot.img.

**Fix:**
1. Verify SPL was written at offset 1024 (not 0)
2. Verify u-boot.img at offset 69 × 1024 = 70656
3. Re-write with explicit block sizes:
   ```bash
   sudo dd if=SPL of=/dev/rdiskN bs=1024 seek=1 conv=fsync
   sudo dd if=u-boot.img of=/dev/rdiskN bs=1024 seek=69 conv=fsync
   ```

### "uBoot: Could not find boot.scr"
**Symptom:** uBoot prints uBoot banner then halts at prompt.

**Cause:** boot.scr not on SD card partition, or wrong format.

**Fix:**
1. Check FAT32 partition is mounted properly
2. Verify boot.scr is at root of partition:
   ```bash
   ls -la /Volumes/CUBOXBOOT/boot.scr
   ```
3. boot.scr must be compiled from boot.cmd via mkimage, NOT a plain text file.

## Phase 2: Network Boot Failures

### "uBoot: Loading kernel... TFTP error"
**Symptom:** uBoot fails to fetch kernel over TFTP.

**Cause:** opentftpd not running, the file is not in the TFTP share, or — the one
that catches people — `boot.scr` names a **path** instead of a bare filename.

> **This entry used to describe HTTP boot via thttpd, and that mechanism does not
> exist here.** `load http` is not a uBoot command, ports 80/8080/8081 on
> Backup-NAS are QTS Apache, and the only `thttpd` is bound to loopback. There is
> no HTTP fallback to try and no `atftpd` to install — the transport is TFTP and
> it is already there.

**Fix:**
1. Check the server and what it is actually serving:
   ```bash
   ssh admin@192.0.2.60 'ps 2>/dev/null | grep -i opentftpd | grep -v grep'
   ./scripts/02-prepare-pxe.sh          # reports the tree vs what is served
   ```
2. Check `boot.scr`'s filenames are **bare** — opentftpd's root *is* the share, so
   `zImage` works and any path prefix does not (`configs/cubox-boot.cmd`).
3. Check the TFTP share is an SMB **share** in QTS, not a plain directory —
   opentftpd's "Root Folder" cannot name a directory, and a directory is never
   served.
4. **Do not measure this with `curl`.** curl's TFTP client understates the server
   by ~12× and will convince you the boot is slow when it is not
   (docs/08-forensic-lessons.md item 48).

### "uBoot: ARP request failed"
**Symptom:** uBoot cannot reach gateway.

**Cause:** Network connectivity issue.

**Fix:**
1. Verify CuBox has Ethernet link: LED near Ethernet port
2. Verify router DHCP is responding
3. From uBoot prompt:
   ```
   setenv serverip 192.0.2.60
   setenv ipaddr 192.0.2.66
   ping 192.0.2.60
   ```
4. If ping fails, check physical connection and VLAN tagging

## Phase 3: Kernel Boot Failures

### "Kernel panic - not syncing: VFS: Unable to mount root fs"
**Symptom:** Kernel loads but panics trying to mount NFS.

**Cause:** Wrong nfsroot kernel parameter, or NFS server not serving.

**Fix:**
1. Verify NFS from a Linux client (e.g., Storage-NAS):
   ```bash
   ssh admin@192.0.2.50
   mkdir -p /tmp/nfs-test
   mount -t nfs -o vers=3,tcp 192.0.2.60:/share/<BACKUP_VOLUME>/cubpxe/nfsroot /tmp/nfs-test
   ls /tmp/nfs-test | head
   umount /tmp/nfs-test
   ```
2. If mount fails, check Backup-NAS exports:
   ```bash
   ssh admin@192.0.2.60 'showmount -e localhost'
   ```
3. Check kernel cmdline in uBoot:
   ```
   printenv bootargs
   ```
4. Verify nfsroot path matches actual export path

### "No init found"
**Symptom:** Kernel boots but can't find `/sbin/init`.

**Cause:** initrd.img not loaded, or wrong root.

**Fix:**
1. Verify initrd.img exists at correct path:
   ```bash
   ssh admin@192.0.2.60 'ls -la /share/<BACKUP_VOLUME>/cubpxe/tftp/cubox/'
   ```
2. Verify initrd.img is for the right kernel version
3. Rebuild the initrd **in the rootfs build, then redeploy** — do not patch the
   live nfsroot on the NAS. `/` is read-only over NFS, so a chroot into
   `/share/<BACKUP_VOLUME>/cubpxe/nfsroot` on the NAS cannot write `/boot` at all, and
   an initramfs generated there would not be in the tarball the atomic swap
   deploys. Run it from `01-build-rootfs.sh` / `06-extend-rootfs-ffmpeg.sh` /
   `native-build-worker.sh`, all of which already do, then:

   ```bash
   ./scripts/02-prepare-pxe.sh --deploy   # rootfs (atomic swap)
   ./scripts/02-prepare-pxe.sh            # kernel/initrd/DTB into the TFTP root
   ```

   Note the call shape if you ever run it by hand: **`-c -k all`, not
   `-u -k all`.** `-u` updates initramfs files that already exist, so on a
   `/boot` with no `initrd.img-*` it prints nothing, exits **0**, and creates
   nothing — a silent no-op. `-c` enumerates installed kernels and generates.

   The regenerated `initrd.img` must then be copied into the TFTP root, which is
   what the second `02-prepare-pxe.sh` above does.

### "Kernel panic - not syncing: No working init found"
**Symptom:** Same as above but deeper in init chain.

**Cause:** systemd not installed, or libs missing.

**Fix:**
1. Verify rootfs has systemd:
   ```bash
   ssh admin@192.0.2.60 'ls /share/<BACKUP_VOLUME>/cubpxe/nfsroot/lib/systemd/systemd'
   ```
2. If missing, rebuild rootfs with `systemd-sysv` package

### "CuBox cycles every ~133s with a 9s ping window, and never reaches userspace"

**Symptom:** the board is pingable for ~8-10s, then silent for ~124s, forever.
Period measured at 132-144s across many cycles. No TCP listener ever appears
(no RST from port 22), and the NAS's `nfsd` counters never move, so no
NFS I/O ever happens.

**What the 9s window is.** uBoot answers ICMP echo requests, but only while it is
inside a network operation — during the TFTP fetch. At an idle prompt it is
silent. The window is therefore the *fetch*, not a live kernel.

**What the ~128s is.** The i.MX6 WDOG1 is enabled from power-on with the SoC
default timeout and **nothing pets it**. Mainline uBoot's `mx6cuboxi` delegates
to `arch_cpu_init()`, which contains no watchdog-disable call (only
`imx_wdog_disable_powerdown()`, which *keeps* it running). The kernel is built
`CONFIG_WATCHDOG_HANDLE_BOOT_ENABLED=y`, so loading a watchdog driver is enough
to stop the resets — but the stock initramfs contains no `drivers/watchdog/`
tree at all, so no driver can load during that phase.

**Two traps when diagnosing this.** Both produce confident wrong answers:

- **TTL does not distinguish uBoot from Linux.** uBoot's ping reply copies the
  requester's IP header verbatim and never touches `ip_ttl`, so it echoes
  macOS's own TTL of 64.
- **A short window cannot distinguish "kernel running with eth0 down" from
  "`bootz` failed, uBoot back at its prompt" from "kernel hung early".** All
  three are equally silent.

**Use the cycle period instead.** It needs no link, no driver and no cooperation
from the OS under test: install an initramfs whose `mountroot()` does
`sleep 40; /bin/reboot`, and if the kernel reaches userspace the period collapses
from ~133s to roughly 60s. A ~2x change is unambiguous.

**Established by measurement on this fleet:**

- The NAS side is fully exonerated — raw RPC MOUNT v3 succeeds for every
  candidate export path, portmapper answers on both TCP and UDP, `exportfs -v`
  is live, and a full 25MB TFTP fetch succeeds from the Mac.
- uBoot **completes all three fetches**. 25.0MB in ~9s is ~2.8MB/s; a failed
  early fetch would end the window in ~2s. So the failure is at or after
  `bootz`, not in the transport.
- The served `zImage` is a valid ARM zImage (magic `0x016f2818` at `0x24`) with
  `start=0`, and the served DTB is `solidrun,cubox-i/q` + `fsl,imx6q` — both
  correct for an i.MX6 Quad CuBox.
- The decompressed kernel (~25MB at `0x10808000`) does **not** overlap the
  initrd at `0x20000000`, so that classic failure mode is excluded.
- Patching the served DTB's memory node proves nothing: uBoot's
  `arch_fixup_fdt` → `fdt_fixup_memory_banks` overwrites `/memory` from
  `dram_init()` on every boot, so the served value can never take effect.

**Why nothing remote can show the actual error.** `netconsole=` and `earlycon=`
both require kernel command line, and the command line comes from `bootargs` in
`boot.scr` on the SD card — and uBoot overwrites `/chosen/bootargs` in the DTB
with that same `bootargs`, so the served DTB cannot inject one either. And
`panic=` is empty, so a panic **hangs** rather than rebooting, which is why this
looks like a watchdog reset and not like a panic.

**This needs a serial console.** A USB-TTL adapter on the CuBox console header
at 115200 baud is the only way to see uBoot's output, the kernel command line,
decompression, and the initramfs handoff. See `docs/03-pxe-boot-design.md`.

**Three real defects found on the way, all fixed in this repo:**

- `fec` (the i.MX6 ethernet driver, `CONFIG_FEC=m`) was absent from
  `configs/initramfs/modules`. The kernel has no `CONFIG_IP_PNP`, so it never
  configures the NIC itself; eth0 exists only if something modprobes `fec`.
- `imx2_wdt` was in the shared rootfs but in no `modules-load.d` file, and not
  in the initramfs at all.
- `at803x` — the PHY driver — was nowhere either, and it is the one that
  actually keeps the link from working. See item 16 of `CLAUDE.md`.

### Reading a CuBox that has no console and no network

When the box neither boots nor answers, three channels look available and only
one works:

- **netconsole** is genuinely built in (`/init:222` modprobes it with
  `${netconsole}`, and `/init:82` sources `conf/conf.d/*`, so it can be enabled
  by adding a file to the image with no SD-card change) — but it **cannot load
  until eth0 exists**. It is structurally too late for the FEC and PHY probe
  messages, which are the ones worth having. `echo "<line>" > /dev/kmsg` turns
  any string into a fresh `printk` that netconsole forwards, so
  `dmesg | while read -r l; do echo "$l" > /dev/kmsg; done` replays the ring
  buffer — but only once there is a netdev to send on.
- **A short ping window** proves nothing (see above), and **TTL** proves nothing
  either.
- **The cycle period is the channel that works.** It needs no link, no driver
  and no cooperation from the OS under test. The initramfs inspects the system,
  holds for a number of seconds encoding what it found, and reboots; the period
  between successive uBoot TFTP bursts, visible with nothing but `ping`, reads
  the value back. Held values are spaced ~14s apart against a constant ~39s of
  fetch-and-boot overhead, so each observation is unambiguous. A 0.3s-interval
  ping loop that reports each UP onset with the period since the previous one is
  enough to decode it.

### What uBoot does to the device tree

Worth knowing before blaming the DTB: mainline uBoot's `mx6cuboxi` board file
runs `ft_board_setup()`, which calls `find_ethernet_phy()` — a `phy_find_by_mask`
over addresses 0, 1 and 4 — and then explicitly rewrites the `status` property of
`ethernet-phy@0`, `@1` and `@4` under
`/soc/bus@2100000/ethernet@2188000/mdio` to enable exactly the one it found. The
DTB on the TFTP server is therefore *not* what the kernel sees; the served file
has `@0` and `@4` both enabled, and uBoot fixes that up at boot.

The corollary is the useful part: **uBoot can only do this because uBoot's own
ethernet works on this hardware.** uBoot TFTPs 25MB in ~9s, so the PHY, the
magnetics, the cable and the switch port are all proven good. When the kernel
then fails to produce eth0, nothing physical is implicated — it is purely the
kernel/initramfs software path, and the search belongs there. Note also that the
served DTB's `qca,clk-out-frequency` properties are the evidence that the PHY is
an Atheros AR8035, not the Micrel KSZ9021 the docs used to assume.

## Phase 4: NFS-Mounted Rootfs Issues

### "NFS connection refused"
**Symptom:** Kernel boots but cannot reach NFS server.

**Cause:** Firewall, NFS service not running, or wrong IP.

**Fix:**
1. Verify NFS running on Backup-NAS:
   ```bash
   ssh admin@192.0.2.60 '/etc/init.d/nfs status'
   ```
2. Check firewall on Backup-NAS:
   ```bash
   ssh admin@192.0.2.60 'iptables -L -n'
   ```
3. Check NFS server reachable from CuBox kernel:
   - Connect serial console
   - At boot prompt, check network init messages

### "Permission denied on rootfs"
**Symptom:** Kernel mounts NFS but cannot read files.

**Cause:** NFS export options wrong, or user mismatch.

**Fix:**
1. Check exports:
   ```bash
   ssh admin@192.0.2.60 'cat /etc/exports'
   # Must have no_root_squash for CuBox to write if needed
   ```
2. Reload exports:
   ```bash
   ssh admin@192.0.2.60 'exportfs -arv'
   ```
3. Test mount from Storage-NAS as user nobody:
   ```bash
   ssh admin@192.0.2.50 'chroot /tmp /bin/sh -c "ls /mnt/nfs-test 2>&1"'
   ```

### "NFS stalls under load"
**Symptom:** CuBox boots fine but commands on the NAS-backed paths hang, or a
transcode pass crawls.

**Cause:** Backup-NAS ARM CPU not enough for NFS *plus a competing bulk transfer*.
The two original examples — Docker pulls and concurrent Jellyfin clients — are
both gone from this fleet (no containers on the box, item 1 of CLAUDE.md; no
Jellyfin server at all since 2026-09-25). The cause survives them: **anything
else moving bulk data to or from Backup-NAS competes with the box's own reads**,
and the CuBox's `/` is NFS, so the whole machine stalls, not just the transfer.

**Fix:**
1. Profile with iperf3 from CuBox:
   ```bash
   ssh root@192.0.2.66 'iperf3 -c 192.0.2.60 -t 30'
   ```
2. If bandwidth < 50 Mbit/s, NFS is CPU-bound
3. Mitigations:
   - Stop whatever else is pulling bulk data (the deploy paths in `02`/`08`
     are the usual suspect, and they are operator-initiated)
   - Check the box is not itself the load: a full-length pass reads its source
     across `/mnt/recordings` for ~90 minutes
   - Move NFS to Storage-NAS (Phase 2 fallback)

### "The box boots, but `/etc` is read-only and `/mnt/state` is empty"

**Read this first: `/` being read-only is CORRECT and is not the symptom.** Since
overlayfs was dropped (docs/08-forensic-lessons.md items 22 and 24), `/` is *supposed* to be a plain
read-only NFS mount and nothing is layered over it. Do not "fix" that by adding an
overlay back — an overlay over an NFSv3 lower breaks every non-root read on the
box.

What a broken boot hook costs you now is the **tmpfs layers**, and `/etc` is the
one that matters.

**Symptom:** SSH works, the machine is stable, `mount` shows `/` as NFS `ro`, but
there is no tmpfs on `/etc`, `/tmp`, `/var/tmp`, `/var/log`, `/build` or
`/var/lib/systemd`, and `/mnt/state` is present but empty. `touch /etc/x` gives
`Read-only file system`, and `getent passwd root` still works — the image's own
`/etc` is being read, which is exactly why this is easy to miss.

```
192.0.2.60:/cubpxe/nfsroot on / type nfs (ro,relatime,...)
# ... and no other lines for /etc, /tmp, /var/tmp, /var/log, /build, /var/lib/systemd
```

**Check `/var/lib/systemd` separately, because it is the one whose absence hides
best.** The other five are scratch space and their loss is obvious the moment you
try to write. `/var/lib/systemd` is not scratch: it is the `StateDirectory=` tree
that `systemd-logind` and `systemd-timesyncd` need in order to start at all, and
without it both fail with `status=238/STATE_DIRECTORY` while the box otherwise
looks healthy and reports nothing. The clock stays months wrong and
`systemctl reboot` talks to a logind that does not exist. `systemctl is-enabled
systemd-timesyncd` answers `enabled` — which is true and reads as solved. Only
`is-active` (`failed`) is the real question. See docs/08-forensic-lessons.md item 36.

**The failure is silent at boot, but the hook's own diagnostics survive it.**
`cubox-overlay` (the `nfs-bottom` hook) is written to fall back to the read-only
image on every failure path, so a broken hook produces a fully bootable machine
that looks healthy and merely refuses to write. Every one of those paths calls
`_diag`, which does `echo "cubox-overlay: ..." > /dev/kmsg` — a `printk` into the
kernel ring buffer. **The ring buffer outlives the initramfs**, so although this
failure mode leaves no error in any log file on disk, the lines are retrievable
from the booted box:

```
dmesg | grep cubox-overlay
```

That is the first thing to run, and it usually ends the investigation. (Do not
conclude the diagnostics are unreachable just because no serial console is
attached — see docs/08-forensic-lessons.md item 18, which covers both the serial console and
netconsole and the traps in reading the former.)

**The `/etc` seed and `/mnt/state` are separate failures, now.** They used to be
one bug, because state was mounted after the overlay was assembled. The rewrite
made them independent on purpose: the `/etc` seed is device-independent and runs
first, and only the state mount needs `cubox.id`. So if `/etc` is read-only and
`/mnt/state` *is* mounted, the seed failed and the state path is fine — which
narrows the search a long way.

The hook's own diagnostic names which happened:

```
cubox-overlay: no /etc seed archive in the image; /etc stays read-only
```

**Why nothing else reported it.** Every `cubox-state` unit is gated on
`ConditionPathIsMountPoint=/mnt/state`. A false condition is not a failure, so
`systemctl --failed` is clean and the units are simply skipped. Any check of
the form "did the state get restored" must therefore test the mount, not the
unit status. The same applies to the `/etc` seed: nothing in systemd knows it
was supposed to happen, which is why `05-verify-boot.sh` asserts it explicitly.

**Confirming it is fixed** — all five must hold:

```bash
ssh root@192.0.2.66 '
  grep " / " /proc/mounts         # / is nfs, ro -- CORRECT, not a fault
  grep " /etc tmpfs " /proc/mounts # /etc IS a tmpfs (seeded)
  test -s /etc/passwd && test -s /etc/nsswitch.conf   # and it is not empty
  touch /etc/.w && rm /etc/.w     # /etc is writable
  mountpoint /mnt/state           # state export is mounted
'
```

A tmpfs that mounted but whose extraction failed is the dangerous case: it looks
mounted and it is empty. That is why the check tests `passwd` **and**
`nsswitch.conf` rather than just the mount.

**Historical note — the old failure that produced this shape.** The pre-rewrite
hook used `mount --move`, and **klibc's `mount` has no long options**. Its getopt
string is `fhino:rt:w`, so `--move` fails with `invalid option -%` before
`mount(2)` runs, the `if !` takes the fallback, and everything after the first
step silently skips. That was the original cause of this section. See item 12 of
`CLAUDE.md` for the full trap and why initramfs-tools ships both spellings. The
rewrite never moves the root at all, so that specific failure is no longer
reachable — but the klibc dialect traps are not gone, and anything new added to
the hook must still obey them.

**Debugging it without a console.** The hook writes `cubox-overlay: ...` lines
into `/dev/kmsg`, which netconsole forwards to the UDP listener on the Mac —
`mountroot()` in `/scripts/nfs` loads netconsole before `nfs-bottom` runs, so the
channel is open by then. Grep the capture for `cubox-overlay:`. Note the hook
reports a *failed* mount with the captured stderr replayed after it, and says so
explicitly when there was none, because "failed with no message" and "the message
did not make it" look identical from the outside.

### "The box boots, then stalls ~25 s in — `sugov:0` spinning in `smp_call_function_many_cond` for ~6 minutes"

**Symptom:** `sshd` does not answer, `ping` reports 100% loss, and the boot looks dead —
but **netconsole keeps streaming**, one report every ~23 s. It looks terminal and it is
not: the stall clears on its own, see "It self-resolves" below. Do not power-cycle it.
What netconsole shows, repeating every ~23 s:

```text
rcu: INFO: rcu_sched self-detected stall on CPU
CPU: 0 PID: 331 Comm: sugov:0 Tainted: G  C  L  6.1.0-50-armmp
PC is at smp_call_function_many_cond+0x15c/0x3b4
 smp_call_function_many_cond from on_each_cpu_cond_mask+0x24/0x2c
 on_each_cpu_cond_mask from twd_rate_change+0x48/0x54
 twd_rate_change from srcu_notifier_call_chain+0x74/0xd8
 srcu_notifier_call_chain from __clk_notify+0x88/0xb4
 __clk_notify from __clk_recalc_rates+0x9c/0xa0
 __clk_recalc_rates from clk_core_set_parent_nolock+0x20c/0x2bc
 clk_core_set_parent_nolock from clk_set_parent+0x40/0x164
 clk_set_parent from imx6q_set_target+0x428/0x510 [imx6q_cpufreq]
 imx6q_set_target [imx6q_cpufreq] from __cpufreq_driver_target+0x12c/0x2f8
 __cpufreq_driver_target from sugov_work+0x50/0x5c
```

**Why you cannot get in, and why the watchdog does not rescue you.** On ARM, IRQs default
to CPU0's affinity, so the FEC's NAPI poll is stuck behind the spinning CPU0 and **network
RX is dead**. That is precisely why `ping` gets nothing while netconsole *TX* — issued by
`printk` on CPU0 itself — still flows. There is no inbound path of any kind, so the box
cannot be reached *during* the stall. And it will not reset itself out of it: `imx2_wdt` is
loaded and the kernel is built `CONFIG_WATCHDOG_HANDLE_BOOT_ENABLED=y`, so the kernel core
keeps petting the hardware watchdog and no reset comes. The stall has to clear in-kernel or
not at all.

**It self-resolves — this is the part that was got wrong first time round.** The stall is a
multi-minute *boot delay*, not a permanent hang. Measured on cubox-1: the box was written
off as a zombie needing a physical power cycle, and was then found booted — `uptime` 20 min,
`sshd` listening, the writable layers mounted (an overlay, at the time; tmpfs mounts now),
`systemctl --failed` clean — with no intervention. Everything before that point had been
inferred from the *absence* of a login prompt, which during the stall is indistinguishable
from a dead box.

**Expect roughly 6 minutes from power-on to a login prompt when this fires**, against ~40-60 s
for a healthy boot. The mechanism is not fully pinned down, but the stall is consistent with
CPU0 blocked in `generic_exec_single()` waiting for an ACK IPI from a CPU that is inside a
long IRQ-disabled region: when that region ends the IPI is finally taken, the cross-CPU call
completes and the boot proceeds. Nothing unwedges it from outside; the box simply outlasts it.

**The practical rule: wait at least 8 minutes before concluding a boot has failed.** Do not
power-cycle on the basis of ping loss plus a silent SSH port — both are exactly what a
recoverable stall looks like. The distinguishing signal is netconsole: if the `sugov:0`
stall reports keep arriving *and* nothing else is happening, wait. If they stop and SSH still
does not answer, that is a different failure.

**Cause.** `imx6q_cpufreq` changes the CPU frequency; the i.MX6Q branch of
`imx6q_set_target()` calls `clk_set_parent(PLL1_SW, STEP)` **unconditionally** and has
**no same-frequency early return**, so every transition reparents the mux. That runs the
clk notifier chain into `twd_rate_change()`, the ARM TWD timer's clock notifier, which
issues a *synchronous* cross-CPU call (`on_each_cpu()` → `smp_call_function_many_cond()`)
and blocks in `generic_exec_single()` waiting for an ACK IPI — **while holding the clock
framework locks**. If any other CPU is inside a long IRQ-disabled region when that IPI
lands, the ACK never arrives and CPU0 spins — for minutes, until that other CPU's
IRQ-disabled region ends and the IPI is finally taken. Hence the ~6-minute delay rather
than a permanent hang.

This is a long-standing i.MX6 hazard, not something this project introduced: it was
reported against 4.0.5 on linux-arm-kernel in June 2015 (*"i.MX6 cpufreq: rcu_sched
kthread starved"*) with a byte-for-byte identical trace, and the underlying
notifier-vs-`clk_get_rate()` locking problem goes back to 2012.

**Why it only appeared once the writable layers were fixed.** While the boot hook was
broken and the machine came up on the plain read-only root, almost every service failed,
so there was never enough load for schedutil to ask for a frequency change — the bug was
*masked*, not absent. The moment the writable paths existed and systemd could actually do
work, `sugov` requested a transition and the box wedged. Note the timing:
`etnaviv ... bound 134000.gpu` at t=25.02 s and the hang at ~t=25 s — the transition raced
the GPU driver's probe during coldplug.

This is worth keeping in mind as a general shape: this fleet's failure modes have twice
been *hidden by a bigger failure in front of them*, and a boot that "improves" can
therefore surface a fault that was always there. The cpufreq mask is what makes that
particular one moot; do not read a newly-appearing hang after a boot-path change as
necessarily caused by that change.

**Nothing in `/etc` loads this driver.** It is not in `/etc/modules`,
`/etc/modules-load.d/` or any `modprobe.d` file; it arrives purely by **udev modalias
autoload during coldplug**.

**Why pinning the governor to `performance` is NOT a fix.** It removes the *schedutil*
transitions, but `CONFIG_CPU_THERMAL=y` means the `step_wise` thermal governor throttles
by lowering `policy->max`, which calls `set_target` again — precisely when the box is hot
*and* under load, which for a Jellyfin transcoder is the worst possible moment. Only not
loading the driver removes the failure mode entirely.

### "I stopped the stall by `rmmod`ing the driver, and now the box is pingable with no SSH"

**Do not `rmmod imx6q_cpufreq`.** It costs ~13 minutes of a box that answers ping and
nothing else, and it is easy to walk into because the live box appears to survive it. It is
a *different* hang from the boot stall above, in the removal path:

```text
sys_delete_module -> bus_remove_driver -> driver_detach -> platform_remove
  -> imx6q_cpufreq_remove [imx6q_cpufreq] -> cpufreq_unregister_driver
  -> subsys_interface_unregister -> cpufreq_policy_free
  -> cpufreq_policy_put_kobj -> __wait_for_common      <-- blocked forever, D state
```

The task blocks in **D state**, which cannot be signalled, so `systemd-shutdown`'s "Waiting
for process: 660 (rmmod)" never resolves. A shutdown or reboot started in this state stops
partway: **`ping` still answers because the network stack is up, but `sshd` is gone
(connection refused)** and there is no inbound path at all. `lsmod` shows the tell:
`imx6q_cpufreq 24576 -1`, a refcount of **−1** meaning a dying module.

**It recovers by itself in ~13 minutes, so wait before reaching for the power cable.** The
mechanism is *not* the same as the boot stall's — it is a hardware reset, because
`systemd-shutdown` arms the SoC watchdog on its way down:

```text
systemd-shutdown[1]: Using hardware watchdog 'imx2+ watchdog', device /dev/watchdog0
systemd-shutdown[1]: Watchdog running with a hardware timeout of 10min.
```

`systemd-shutdown` opens `/dev/watchdog0` with a 10-minute timeout, and once shutdown is
stuck nothing pets it — so the SoC resets 10 minutes in. Measured: shutdown began 03:09:19
and the box was booting again by ~03:22:38 (the ~10 min watchdog, then reboot, TFTP and
kernel). This escape hatch **only exists because a shutdown was in progress**; while the box
is merely booting, nothing has opened the watchdog with a deadline, which is why the boot
stall needs its own explanation rather than relying on this one.

Note the symptom difference, because it decides what you do: the *boot stall* is
ping-loss, the *rmmod hang* is ping-**success** with port 22 refused. Wait ~8 min for the
first, ~15 min for the second; neither needs hands.

Masking the module (below) is what makes this moot — an unloaded driver cannot be rmmod'd,
and a masked one cannot load. Apply the mask; never unload the driver to work around it.

**Fix.** Mask the module before udev runs. `cubox-overlay` (the `nfs-bottom` hook) writes
this into the seeded tmpfs `/etc`, so it is present before systemd starts:

```ini
blacklist imx6q_cpufreq
install imx6q_cpufreq /bin/true
```

`blacklist` stops the modalias autoload; the `install` line additionally covers an
explicit `modprobe imx6q_cpufreq` by name and returns success, so callers see no spurious
error. Doing it in the initramfs hook rather than in the rootfs is deliberate: the rootfs
is *shared*, so an older deployed vintage would otherwise still wedge.

**It is also baked into the image now**, at `/etc/modprobe.d/cubox-cpufreq.conf`, by
`configs/rootfs/provision-rootfs.sh`. That is belt and braces, and it matters because the
hook's `/etc` is a tmpfs seeded from an archive: if that seed ever fails, `/etc` falls
back to the read-only image copy, and this baked file is then the only thing standing
between the board and the driver that hangs it. So a box reporting
`no /etc seed archive in the image` is degraded but not in danger of the item-19 wedge —
check `cat /etc/modprobe.d/cubox-cpufreq.conf` before concluding anything about the mask
from the hook's log alone.

**The cost is *not* negligible, and this section previously understated it in two ways.**
Both corrections are measured (docs/08-forensic-lessons.md item 19, 2026-09-23).

**It is not "nearly free" — the CPU runs at 792 MHz against a 996 MHz part.** uBoot says so
in its own banner:

```text
CPU:   Freescale i.MX6Q rev1.2 996 MHz (running at 792 MHz)
```

and `/sys/kernel/debug/clk/clk_summary` agrees (`arm 792000000`, `pll1_sw 792000000`,
`step 396000000`). uBoot sets 792 MHz; the driver is what would have raised it. That is
**up to +26% on CPU-bound work**, which on this fleet is the software deinterlace — and
every capacity number in docs/08-forensic-lessons.md items 39 and 41 was measured at 792 MHz.

**"Critical shutdown" is not the failure mode, because there is no thermal zone at all.**
The earlier text here said sustained load "would go to a critical shutdown rather than
throttling". It would not. `imx_thermal` never registers a zone, so there is no passive
trip, no critical trip and no cooling device: **nothing throttles and nothing shuts the box
down.** Confirm with `ls /sys/class/thermal/` — no `thermal_zone*` is listed.

**`cpufreq.default_governor=performance` is not the fix, and must not be used as one.**
It removes only the schedutil-driven transitions, while `CONFIG_CPU_THERMAL=y` still lets
the `step_wise` governor lower `policy->max` — which calls `set_target` again, precisely
when the box is hot and loaded. The gap is a missing cpufreq **policy**, not a missing
governor.

The good news, measured: **the device tree is not a second blocker.** The served DTB has no
`thermal-zones` node at all, which looks like an independent cause, but `imx_thermal.ko`
imports `thermal_zone_device_register` (and the literal zone name `imx_thermal_zone`) rather
than `devm_thermal_of_zone_register` — this kernel's driver registers a legacy zone with its
trips defined in the driver. So a cpufreq policy is the *only* thing missing, and a DTB
patch would change nothing. `/dev/mem` is not a workaround either: reads of the IO regions
return `Bad address` and RAM returns `Operation not permitted`.

**Until a policy exists, the instrument is uBoot**, which prints the SoC junction
temperature on every boot (`... temperature grade (-20C to 105C) at 36C`). Run the intended
sustained load, reboot, read the banner. That bounds the question without a sensor, and it
is how to decide whether these fanless boxes need protection before building any.

**Confirming it took effect** — the driver must be absent, and so must the policy:

```bash
ssh root@192.0.2.66 '
  lsmod | grep imx6q_cpufreq     # must print nothing
  ls /sys/devices/system/cpu/cpufreq/ 2>&1   # must not list policy0
  grep . /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>&1
'
```

The hook reports its step lines into `/dev/kmsg`, so the netconsole capture shows whether
the mask was installed even if the boot then fails for an unrelated reason. Look for:

```
cubox-overlay: step3 ok: masked imx6q_cpufreq in /etc/modprobe.d/cubox-cpufreq.conf
```

If instead you see `step3: could not write ... (expected if step1 fell back)`, the `/etc`
seed failed and the mask is coming from the copy baked into the image — which is fine, and
is the reason that copy exists. Confirm either way with
`cat /etc/modprobe.d/cubox-cpufreq.conf` on the running box.

## Phase 5: Jellyfin (bare metal) — RETIRED 2026-09-25

> **The bare-metal Jellyfin server is gone.** Transcoded content is served by the
> containerized Jellyfin on Storage-NAS (`192.0.2.53`), and the CuBoxes are offline batch
> transcode appliances. Of the entries in this Phase:
>
> - **Retired with the server** — "jellyfin.service is 'activating'…", "Jellyfin transcodes
>   on the CPU even though the VPU works", and "Playback stutters, CPU is pegged above 300%".
>   All three are kept as the record of item 34 and item 41, and none is actionable on the
>   fleet today: there is no playback here to stutter.
> - **Still current, and only the caller changed** — "coda: firmware request failed", "The
>   VPU ffmpeg exits 127", "A second transcode fails immediately", and the decoder-hang
>   caveat. These are about the VPU and its FFmpeg, which **stay exactly where they were**;
>   the transcode worker is now their only caller.
>
> **Never read this retirement as "the VPU FFmpeg was removed."** It was not. It is at
> `/usr/bin/ffmpeg` — the packaging location, since 2026-10-09 — it is still built by
> `configs/rootfs/build-ffmpeg.sh`, and it is the fleet's whole reason for existing.

Jellyfin was apt-installed directly on the shared rootfs. The compose file that
`configs/` used to carry was a reference kept for comparison and was never used;
it was deleted 2026-10-09 along with the installer. Any step that
mentions a container, a compose file or a device-passthrough entry is describing
the abandoned design — see `docs/07-bare-metal-vs-docker-decision.md`.

### "jellyfin.service is 'activating' and NRestarts keeps climbing"

**Two unrelated causes produce this identical symptom, and both are consequences
of the data directory being tmpfs** (`/var/lib/jellyfin` is RAM, populated at
boot by the state restore). Both were invisible while the fleet ran `User=root`,
because root masks them. See docs/08-forensic-lessons.md item 34.

**Cause 1 — the config/data split.** `/etc/jellyfin/system.xml` and
`/var/lib/jellyfin` are one artifact carried by two different restore paths, and
they must ship together or not at all. `IsStartupWizardCompleted=true` with an
empty data directory is as broken as `false` with a populated one: the first-start
path runs `MigrateActivityLogDb` / `MigrateUserDatabase` against an empty SQLite
database and dies with

```text
SQLite Error 1: 'no such table: ActivityLog'
```

and `Restart=always` turns that into a crash loop. (Upstream
jellyfin/jellyfin#15027 is the same signature.) The fix is that
`scripts/03-build-state.sh` **preserves the box's own `system.xml`** rather than
regenerating it — the running server owns that flag.

**Cause 2 — the restore writes `/etc/jellyfin` as root.** `cubox-state`'s
`restore_etc()` rsyncs with `--no-owner --no-group`, so every file lands
`root:root` even though the directory belongs to `jellyfin`. The PRE-startup
migration runner rewrites `migrations.xml` before the server does anything else,
and cannot:

```text
[FTL] Unhandled Exception
System.UnauthorizedAccessException: Access to the path
    '/etc/jellyfin/migrations.xml' is denied.
   at Jellyfin.Server.Migrations.MigrationRunner.RunPreStartup
```

**Do not test this with `touch`.** `runuser -u jellyfin -- touch
/etc/jellyfin/.wtest` **succeeds**, because creating a file in a directory and
overwriting a file somebody else owns are different questions — and only the
second is the one Jellyfin asks. Testing the first while believing you tested the
second is this project's recurring trap; see docs/08-forensic-lessons.md item 26.

The fix is a `-R` chown in the unit, with the `+` prefix that makes it run with
full privileges regardless of `User=`:

```ini
ExecStartPre=+/bin/chown -R jellyfin:jellyfin /etc/jellyfin /var/lib/jellyfin \
                                    /var/cache/jellyfin /var/log/jellyfin
```

### "coda: firmware request failed" — the VPU does not work

**This is the fleet's entire purpose, so treat it as the headline failure rather
than a detail. `dmesg` is the only authority on whether the VPU works.**

```bash
ssh root@192.0.2.66 'dmesg | grep -i coda'
```

Working looks like:

```text
coda 2040000.vpu: Initialized CODA960.
coda 2040000.vpu: Firmware version: 3.1.1
```

Broken looks like:

```text
coda 2040000.vpu: firmware: failed to load vpu_fw_imx6q.bin (-2)
coda 2040000.vpu: firmware: failed to load vpu/vpu_fw_imx6q.bin (-2)
coda 2040000.vpu: firmware: failed to load v4l-coda960-imx6q.bin (-2)
coda 2040000.vpu: firmware request failed
```

The driver requests those three names in order; any one of them will do. The
blobs are proprietary (Chips & Media, shipped by NXP) and are vendored at
`configs/firmware/` — its `README.md` records provenance and checksums. Without
them `coda` loads, registers **no** V4L2 device, and does nothing at all.

**Every surface check passes on a box with no firmware.** All three below are
false green lights, and one is actively misleading:

| Check | Why it lies |
|---|---|
| `lsmod \| grep coda_vpu` | loading a module is not probing a device |
| `ls /dev/video*` | all nine nodes on this board are **IPU capture**, unrelated to the VPU |
| `ffmpeg -encoders \| grep v4l2m2m` | reads a compile-time table; it cannot see hardware |

The authoritative test for the device node is
`grep -l coda /sys/class/video4linux/*/name`. With no firmware it matches
**nothing** — that absence is what proves the VPU registered no node.

**Do not add a second `cma=` to the kernel cmdline.** CODA needs CMA and already
has it: `cma=256M` is on the cmdline and `dmesg` confirms
`cma: Reserved 256 MiB`. The kernel takes the *last* `cma=` parameter, so a
duplicate silently shrinks it. The 64M figure in older documentation is a floor,
not this board's setting.

The same package also supplies SDMA, which fails the same way and is easy to miss
because only the coda lines tend to get read:

```text
imx-sdma 20ec000.dma-controller: firmware: failed to load imx/sdma/sdma-imx6q.bin (-2)
```

Note the path: NXP ships that file as `firmware/sdma/...`, but this kernel asks
for `imx/sdma/...`. Both paths under `configs/firmware/` mirror the **kernel's**
expectation, taken from these error lines rather than guessed.

### "Jellyfin transcodes on the CPU even though the VPU works"

Check which ffmpeg the server is actually using, from the API rather than from a
config file:

```bash
curl -s http://192.0.2.66:8096/System/Info | grep -o '"FFmpegPath":"[^"]*"'
```

Expected: `/usr/bin/ffmpeg`. If it names the stock `jellyfin-ffmpeg7` path, the
fleet's build is present but unreferenced — Jellyfin
does not take `EncoderPath` from `encoding.xml` for this. Set it in the UI under
Dashboard → Playback → FFmpeg path, after confirming the binary runs at all
(next section).

### "Playback stutters, CPU is pegged above 300%, and load times are terrible"

**This is expected on this fleet for the recordings library, and it is not a fault to fix.**
The VPU is working; it is being asked to do the one thing it cannot.

Start by confirming Jellyfin's own numbers rather than guessing:

```bash
ssh cubox-1 'f=$(ls -t /var/log/jellyfin/FFmpeg.Transcode-*.log | head -1)
  grep -m1 "codec:v" "$f" | grep -o "\-codec:v:0 [a-z0-9_]*"
  tr "\r" "\n" < "$f" | grep -oE "speed=[0-9.]+x" | tail -1'
# -codec:v:0 h264_v4l2m2m      <- the VPU IS engaged
# speed=0.304x                 <- and it is 3.3x too slow to keep up
```

Then the reason. The recordings are **1080i**:

```bash
ssh cubox-1 '/usr/bin/ffprobe -v error -select_streams v:0 \
  -show_entries stream=field_order,profile,level -of default=nw=1 \
  "/mnt/recordings/<dir>/<file>.ts"'
# field_order=tt   <- interlaced, top-field-first
```

Interlaced input forces Jellyfin to insert `yadif`, and **the deinterlace is 58% of the total
cost** — measured 348 CPU-seconds per 30 seconds of video with it, 146 without. On four cores
that is the "above 300%". It also forces a **software** decode, so the VPU only does the final
encode.

The other half of the symptom is separate and worse: **every seek restarts the transcode from
scratch.** Three ffmpeg processes were spawned for a watch that lasted ten seconds. At 0.30×, a
3-second HLS segment takes ~10 s to produce, so startup is slow and *each seek pays it again*.

**What actually helps, in order of value:**

| | Effect |
|---|---|
| Play from a client that deinterlaces itself (Jellyfin Media Player, Kodi, a TV box) | Jellyfin can direct-stream; cost falls to ~24 CPU-s |
| Deinterlace the recordings once, offline | Permanent; the CuBoxes then direct-play progressive files |
| Direct play from a browser | Works, but browsers do not deinterlace — you get combing on motion |

**What does not help, and has been measured so it need not be tried again:**

- `DeinterlaceMethod` — already the cheap single-rate yadif (`yadif=0:-1:0`,
  `DeinterlaceDoubleRate=false`).
- Transcoding to a lower resolution — an *actual* downscale measured 233 s CPU against 20 s
  unscaled; Jellyfin's own `scale` in this pipeline is a no-op and costs nothing.
- Letting the VPU decode as well — the CODA decoder returns **zero frames** on this content
  and hangs until killed (see the decoder-hang entry below).
- A bigger `cma=` — this is not a CMA fault; see the one-transcode entry below.

Full measurement matrix in docs/08-forensic-lessons.md items 39 and 41.

### "The VPU ffmpeg exits 127, or cannot open libavdevice.so.61"

> **Retired 2026-10-09 — this symptom can no longer occur.** It belonged to the
> fleet's own build under `/usr/lib/jellyfin-ffmpeg-v4l2`, whose libraries sat
> beside the binary and needed an RPATH. FFmpeg now lives at the packaging
> locations, so its libraries are in `/usr/lib/arm-linux-gnueabihf` — on the
> loader's default path, with no RPATH involved. The entry is kept because the
> *diagnosis* was the expensive part: a load-path failure reads as a missing
> encoder, and the two have opposite remedies (docs/08-forensic-lessons.md
> item 33).

That is a **load-path failure, not a missing encoder**, and the build is fine:

```text
/usr/bin/ffmpeg: error while loading shared libraries:
libavdevice.so.61: cannot open shared object file: No such file or directory
```

A library the binary declares is not reachable. Under the old layout it was
installed beside the binary in `$FFMPEG_PREFIX/lib` and nothing had put that
directory on the loader search path, so a `grep v4l2m2m` on a hand-built path
answered it. An `/etc/ld.so.conf.d/` entry **cannot** work here either way:
`/etc` is a tmpfs seeded from a cpio archive generated two steps *before* FFmpeg
installs, so the file would be present in the build chroot and gone on the
running box.

Confirm the diagnosis in one command — under the packaging layout there is
nothing to supply by hand:

```bash
ssh root@192.0.2.66 '/usr/bin/ffmpeg -encoders | grep v4l2m2m'
```

If that lists `h264_v4l2m2m`, the build was never broken. Before re-running a
build that a gate says failed, read the gate: a failed step leaves its source
tree and `config.h` behind, so `grep CONFIG_H264_V4L2M2M config.h` answers it in
one command.

### "A second transcode fails immediately with `Cannot allocate memory`"

That is expected, not a fault to chase. **The fleet runs one VPU transcode at a time.**

```text
[h264_v4l2m2m] VIDIOC_STREAMON failed on capture context
Error encoding a frame: Cannot allocate memory
Task finished with error code: -12 (Cannot allocate memory)
```

In dmesg the same event reads:

```text
cma: cma_alloc: reserved: alloc failed, req-size: 173 pages, ret: -12
coda 2040000.vpu: dma alloc of size 708608 failed
coda 2040000.vpu: failed to allocate framebuffers
```

The VPU allocates its framebuffers from the **CMA pool** (`cma=256M` on the cmdline).
A request of 692 KB failing while `/proc/meminfo` reads `CmaFree: 259892 kB` is
**fragmentation, not exhaustion** — `cma_alloc` needs a *contiguous* block, and while
two transcodes are both allocating framebuffers no free run that long exists. Two
things follow:

- **A larger `cma=` will not fix it.** Do not add it, and never add a *second*
  `cma=` parameter: the kernel takes the last one, so a duplicate silently shrinks
  the pool rather than extending it.
- **Rebooting is not a workaround, and do not spend a reboot on it.** An earlier
  revision of this entry said a well-used box "fails *sooner* than a freshly rebooted
  one" — that came from watching `CmaFree` drop 227 MB → 65 MB over a session and
  reading it as accumulation. It is not. The pool was measured recovering on its own
  to **259920 kB before a reboot and 259980 kB after**, and the failure was then
  **reproduced identically on a freshly booted box** (`CmaFree: 259892 kB`,
  `rc=[0 244]`). The failed run itself ends with `CmaFree` back at 259028 kB. The
  allocation is transient and the ceiling is instantaneous, not cumulative.

**The ceiling is two VPU *sessions*, not one.** Each of these was measured on a clean
boot, and the shape matters when deciding what to tell a user:

| Concurrent load | Result |
|---|---|
| 2× VPU decode only | both complete, 1.53× realtime combined |
| 2× software decode + VPU encode | both complete, 0.62× combined |
| 2× full transcode | one dies at setup, `rc=[0 244]` |

A decode-only pair and an encode-only pair both fit. Two *transcodes* do not, because
each holds a decoder **and** an encoder context at once. The signature of the failure
varies with timing — `VIDIOC_STREAMON failed on capture context` in one run,
`vf#0:0 Terminating thread with return code -12` then `Could not open encoder before
EOF` in another — but the dmesg pair (`cma_alloc ... ret: -12`, `dma alloc of size
708608 failed`) is constant, and it is what to match on.

Note the asymmetry with the CPU: a second *software* transcode does not fail, it just
gets slower until nothing finishes — 2× software transcode ran to the 200s cap with
702 of 1500 frames done. So "the second stream died at setup" is a VPU signature; a
second software stream crawling at 0.16× realtime per stream is not the same fault.
Neither is fixable by tuning, and one box carries one transcode either way. Measured
detail, including why the single stream is only 0.35× realtime, is in
docs/08-forensic-lessons.md items 39 and 41.

---

## Phase 6: The Offline Batch Transcode Worker

This is the fleet's only role — pre-deinterlace the library once, in batch, so the
containerized Jellyfin on Storage-NAS direct-plays it forever. The worker is
`configs/transcode/worker.sh`, it runs as `cubox-transcode.service`, and it is driven
from the box by `transcode-ctl`. Start here:

```bash
transcode-ctl status                 # health, shard, last pass, skip list
transcode-ctl show-config            # effective config, defaults applied
/etc/cubox-transcode/worker.sh --dry-run    # what a pass would do; claims nothing
```

Everything below assumes you have read `transcode-ctl status` first. If it says the
worker is not running, go to the first entry; if it is running but nothing is moving,
go to the third.

### "The worker is not running, and `systemctl is-enabled` says `enabled`"

That combination is the expected signature of the Phase A delivery and it is **not**
necessarily a fault — but it is exactly item 36's shape, so check the real question.
`is-enabled` reports the symlink on disk; it says nothing about whether the unit ever
started. Ask for the two things that do:

```bash
systemctl is-active cubox-transcode.service          # want: active
systemctl show -p ActiveEnterTimestamp cubox-transcode.service   # want: NON-EMPTY
systemctl show -p NRestarts cubox-transcode.service
journalctl -u cubox-transcode.service -n 50 --no-pager
```

An empty `ActiveEnterTimestamp` with `active` is not possible; a **past** timestamp with
`inactive` is a unit that started and stopped. The interesting case is `inactive (dead)`
with a **rising `NRestarts`** — that is a broken environment (state export absent,
ffmpeg missing, the NFS output unmountable), and `StartLimitIntervalSec=0` means it
reports once a minute forever instead of landing in `start-limit-hit`. The worker
deliberately burns no retry attempts on an environment failure, so the skip list gives
you the second half of the diagnosis: if it is empty, nothing was ever attempted.

If the unit is simply absent, the Phase A delivery did not land. In order:

```bash
systemctl status cubox-state-restore.service     # did the state export restore at all
ls -l /etc/cubox-transcode/worker.sh             # tmpfs /etc; gone at every reboot until restored
systemctl show -p NeedDaemonReload -p DropInPaths cubox-state-save.service
```

`NeedDaemonReload` must be `no` and `DropInPaths` must name
`transcode-start.conf`. If the drop-in is listed but `NeedDaemonReload` is `yes`, the
files landed and **nothing read them** — systemd caches unit configuration, and a
state-restored drop-in silently does not apply until a `daemon-reload`. That is item 27's
exact failure and `cubox-state`'s `restore_etc()` ends in one for that reason.

### "I stopped the worker and it came back by itself, about 15 minutes later"

Fixed 2026-09-24 — docs/08-forensic-lessons.md item 54 — but worth recognising, because on a box still
carrying the old drop-in it looks like something is fighting you.

The Phase A activation drop-in lives on `cubox-state-save.service`, which is **timer
driven** (~15 min). Its `ExecStartPost` started the worker, and starting an
already-active unit is a no-op — so the case that was reasoned about was safe, and the
case that was not was `systemctl stop`, which the next timer fire silently undid. It
came back **mid-experiment** once and opened `/dev/video2` under a running test.

The fix is a per-boot marker at `/run/cubox-transcode.started`, set by the unit's own
`ExecStartPost`. `/run` is tmpfs, so the lifetime is exactly right: the drop-in starts
the worker **once per boot** and then leaves it alone, a bare `systemctl stop` is durable
for the rest of the boot, and a reboot brings the worker back — which is the declared
state, not a leak.

On an unpatched box the workaround is to stop the timer first:

```bash
systemctl stop cubox-state-save.timer
systemctl stop cubox-transcode.service
```

Do **not** reach for `systemctl mask` here. Masking makes the drop-in's
`systemctl start` fail, which marks `cubox-state-save.service` failed every 15 minutes —
an unverified interaction, and a worse problem than the one it solves.

### "I ran `--dry-run`, and now `--status` says a pass completed"

Fixed — docs/08-forensic-lessons.md item 55. A dry run is a **projection**, and it used to be reported as a
result.

```text
$ /etc/cubox-transcode/worker.sh --dry-run
$ /etc/cubox-transcode/worker.sh --status
last pass: 2026-09-24T07:14:36Z|mode=dry|sources=13 done=0 mine=13 notmine=0 jobs=0 \
           failed=0 skipped=0 deferred=0 recent=0 would=13 envfail=0
```

Every counter on that line is what a pass *would* do — `done=0` means nothing was transcoded
and `would=13` means thirteen files were proposed — printed under a heading that says a pass
ran. On a box whose operator is asking whether the backlog is draining, that reads as the
worst possible answer: a completed pass that did no work.

`--dry-run` routes through the same `pass()` that a live run uses, deliberately, so its
counters are computed identically — which is also why it wrote the same record. The fix
carries the mode **in the record** rather than inferring it at read time, because the writer
knows its own mode and the reader does not:

```text
last run : 2026-09-24T07:14:36Z|mode=dry|sources=13 done=0 ... would=13 envfail=0
           DRY RUN -- this proposed work and did none of it.
```

A record with **no** `mode=` field predates the field and is a genuine pass, so it still
prints as `last pass:`. Do not tidy that fall-through away — it is what keeps the fleet's
existing history from being relabelled.

**To confirm a real pass happened, read the counters, not the heading:** `done=` non-zero,
and `jobs=` equal to it. `would=` appears on live records too, so it discriminates nothing.

### "Every full-length job dies at the end of the source and leaves no artifact"

**This was the headline fault of the batch phase and it is fixed** — docs/08-forensic-lessons.md item 52.
The short version, because the surface signatures are all misleading:

```text
[h264_v4l2m2m] All capture buffers returned to userspace. Increase num_capture_buffers
               to prevent device deadlock or dropped packets/frames.
```

and the job then hangs **forever**, with the last progress line pinned at a frozen
`frame=`/`time=`, a `.part` file of plausible size on disk, and no `Lsize=` trailer. The
artifact is non-empty but unplayable — `moov atom not found` — so **an existence-only
done-test mis-files it as finished.** That is why the worker's done-test is size *and*
duration, not existence.

What the four failed live jobs froze at: **frames 44959 / 44965 / 44971 / 44962** of a
~45001-frame source. A 12-frame spread is pipeline depth, and every one of them is at
EOF. That is the tell — the fault is in the **drain** path, not in the streaming path.

The mechanism, read from the FFmpeg source and confirmed by measurement:
`v4l2_m2m_enc.c`'s `v4l2_receive_packet()` checks `s->draining` **first** and jumps
straight to `ff_v4l2_context_dequeue_packet()`, which calls `v4l2_dequeue_v4l2buf(ctx,
-1)` — a `poll()` with a **`-1` timeout, i.e. blocks indefinitely**. If every capture
buffer is already back in userspace at that moment, nothing can ever signal POLLIN and
the `poll` never returns. The warning above is printed by the loop that discovers exactly
that condition.

**The knob is `-num_capture_buffers`, whose default of 4 is also its floor:**

```text
ffmpeg -h encoder=h264_v4l2m2m
  -num_output_buffers   <int>  (from 2 to INT_MAX) (default 16)
  -num_capture_buffers  <int>  (from 4 to INT_MAX) (default 4)
```

The worker now sets `CAPTURE_BUFFERS=16` (override in `/mnt/state/transcode/config`).
**Do not lower it back to 4.** It is an encoder-private option, so it goes on the output
side; the memory cost is nil (measured peak RSS 123920 KiB at 16 buffers against a
~127 MB baseline).

Two necessary ingredients, and knowing both is what stops you chasing the wrong thing:

- **The mp4 muxer.** `-f null -` completes to a real source EOF with the default 4
  buffers, on both boxes, including a full 30-minute episode. The muxer's backpressure is
  what drains the capture queue; without it the bug is unreachable.
- **A run that actually reaches the end of the source.** A job bounded by `-t 60` stops
  far from EOF and therefore never drains — which is why the 60-second probe passed while
  every full-length job died. **A duration-bounded test cannot exercise a flush path.**

Two false leads, recorded so they are not re-chased. The `num_capture_buffers` warning's
*position* in the log tracks the buffer setting and the muxer, **not** the stall — the
count was 75 in the stalled run and 0 in both completed ones, so it is a symptom of the
configuration and correlating it with the freeze is a tautology. And the earlier
suspicion that VPU contention caused it is **exonerated**: the stall was reproduced
byte-identically (same frozen `frame=1619`, same `time=00:01:04.76`, same 37224496-byte
artifact) with nothing else touching the VPU.

**Instrument trap while you are in the log:** `bench: ... rtime=5334.583s` **contains the
substring `time=`**. Any `sed -n 's/.*time=\(...\)/\1/p'` over a `-benchmark` log will
return wall-clock on the last match, not media position. Read the last `frame=` and take
`time=` from the same physical line.

**Proven at full scale, and this is the run to point at.** A whole-file transcode of the real
833060900 B `Futurama_2026-09-21_17-30.ts` (1800.334066 s, `field_order=tt` so the yadif path
ran), from t=0 with no seek, 16 capture buffers, `-f mp4 -movflags +faststart`:

```text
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
```

**0.3264x realtime** — 92 minutes of wall clock for a 30-minute episode — with `capbuf=0`
against the failing case's **75**, and a 1030476135 B artifact rather than the unplayable
37224496 B partial. The fix holds at **27x the length** of the 65 s clip that found it.

Three readings of that block are each a trap:

- **`frames=10895` is NOT a frame count.** It is the number of *progress records* —
  `print_report()`'s 500 ms gate over 5515 s is 11030, and 10895 is that minus the startup and
  faststart gaps. The frame count is the separate `last frame=44974` line. Comparing the two
  reads as a run that lost 75% of its frames, and it is the same 500 ms gate that makes the
  record rate useless as a liveness probe.
- **`44974` is corroborated, and that is what makes it a measurement rather than a hope.** An
  independent run on **cubox-2**, on the *same source file*, with `-f null -`, the *failing*
  buffer count of 4, from t=0, reached `frame=44974 ... time=00:29:59.66 ... speed=0.337x` —
  **byte-identical final frame** from a different box, a different output target and a
  different buffer count. Two runs agreeing exactly with a variable changed is this project's
  strongest evidence shape (item 49's T3/T4), and it settles that 44974 is the source's true
  decodable length rather than a number the mp4 path happened to stop at. The two runs differ
  by 140 CPU-s and 180 s of wall, which is the muxer plus the `+faststart` pass and nothing
  else.
- **`+faststart` costs ~180 s, not the 15-30 s the plan estimated** — 6-10x, on a 1.03 GB
  artifact. Still only 3.3% of a 92-minute job, so the design is unchanged, but any free-space
  or timeout budget built on the old figure is wrong.

**And the `decode failed` counter will make a healthy box look like a failing one.** After this
run, the cumulative `dmesg | grep -c 'decode failed'` read **1927** — item 49's number, from
the *previous* day's work. The run's own window contains **zero**:

```text
journalctl -b -k --since "2026-09-24 06:40:00" --until "2026-09-24 08:20:00" \
    | grep -c 'decode failed'      ->  0
```

The ring buffer's oldest line was `Wed Sep 23 16:53:42`, i.e. all 1927 predate the run. **A
successful job adds nothing to a cumulative counter**, so always window the count — "the flood
is small" and "the flood is old" are different questions.

**One correction to the paragraph above.** The tail-corruption test dismissed
`non-existing PPS 0 referenced` / `no frame!` / `decode_slice_header error` as "a `-ss` seek
artifact" — while noting in the same sentence that the **head** run, which has no `-ss` at all,
showed the identical set. A plain `ffprobe` of this source with no seek anywhere emits it too.
It is a **start-of-stream** artifact — the transport stream's first packets precede the first
IDR (item 49's "dirty start") — not a seek artifact. The test's conclusion is unaffected (the
tail of the file is still not special), but "seek artifact" sends the next reader looking in
the wrong place.

### "The free-space guard never fires, however full the disk is"

Fixed — docs/08-forensic-lessons.md item 53 — and the mechanism is armhf-only, so **you cannot reproduce it
on the Mac.**

```text
worker.sh: line 830: [: 7.46117e+09: integer expression expected
```

`mawk`'s `print` of an integral double checks whether the value fits a C `long` and falls
back to `OFMT` (`"%.6g"`) when it does not. On armhf that `long` is **32 bits**, so any
byte count above ~2.1 GB comes out as `7.46117e+09`, `[ ... -gt 0 ]` returns 2, the
`&&` short-circuits — and **`check_space()` never runs at all**. The guard was not
weakened on a large library; it was *disabled*, silently, and the error line was the only
evidence.

The fix is `printf "%.0f\n"` plus a `case` numeric guard on the input. This is item 29's
rule in a new place: **the rc is not the answer, the value is.** A gate whose comparison
returns 2 is not a gate that passed.

### "A job is running but the log has not moved in an hour"

Check the freeze before you kill anything, because the drain stall above looks exactly
like this and so does a genuinely slow job:

```bash
tail -c 400 /mnt/state/transcode/log/cubox-1-worker.log
cat /mnt/state/transcode/run/cubox-1.job        # heartbeat, rewritten before each job
```

A `.job` heartbeat older than the job's expected duration is a wedged job. **Nothing
automatic can clear it** — the write mount is `soft` precisely so a NAS outage becomes a
recoverable failed job rather than a `hard`-mount process stuck in unkillable `D` state,
which `timeout -s KILL` cannot kill either.

`timeout -s KILL` is the right instrument and it is already wrapped around every ffmpeg
in the worker, at `dur × 6 + 300` s. Note what that bound is: it caps the **wall clock**,
not the content. Two different things are spelled "duration" in this codebase and item 50
is about exactly that confusion — for every bound, ask whether it bounds the ask or the
watchdog.

**Do not kill anything by pattern.** `pkill -f` on this fleet has been denied for good
reason; kill only PIDs you are tracking. And do not add `dmesg -c` anywhere (item 40) —
it deletes the buffer the VPU gate grades on.

### "The worker is transcoding a file that is still being recorded"

It should not be. The source listing is filtered with `-mmin +15`, so a file the PVR is
still writing is deferred and logged as `deferred-recent`, distinct from `done`. If you
see a growing source being worked on, that filter is the thing to check.

While you are in that code, the boundary semantics bite: `-mmin +N` and `-mmin -N` **both
exclude** a file sitting exactly on the boundary, so the exact complement of `-mmin +N` is
`! -mmin +N`, not `-mmin -N`.

## Recovery Procedures

### Complete Boot Recovery
If CuBox is in unknown state:
1. Power off (unplug)
2. Remove MicroSD
3. Insert into Mac
4. Wipe first 1MB:
   ```bash
   dd if=/dev/zero of=/dev/rdiskN bs=1024 count=1024
   ```
5. Re-flash with Phase 4 procedure
6. Optionally restore backup boot.scr

### Re-flash Rootfs on Backup-NAS

**Never `rsync` or `cp` a rootfs over a live `nfsroot/`.** The boxes mount that
tree with `nfsroot=`; writing into it while they are up replaces the inodes
underneath a running system, and a box that reboots mid-transfer boots a mixture
of two builds with no marker saying so. Use the atomic swap, which is what
`--deploy` exists for — it extracts to `nfsroot.new` and renames, and the rename
is what moves the old tree to `nfsroot.old` (so `nfsroot.old` does not exist
until the first `--deploy`, and is not a fallback you have before then).

1. Build the rootfs — natively on a booted CuBox if one is up (preferred), else
   emulated on the Mac:
   ```bash
   ./scripts/07-build-native.sh cubox-1     # preferred
   ./scripts/08-publish-rootfs.sh cubox-1

   ./scripts/01-build-rootfs.sh             # emulated fallback: base system
   ./scripts/06-extend-rootfs-ffmpeg.sh     # emulated fallback: the VPU FFmpeg
   ```
2. Deploy it — this uploads the tarball itself and performs the atomic swap:
   ```bash
   ./scripts/02-prepare-pxe.sh --deploy
   ```
3. Re-extract kernel + initrd + DTB into the **TFTP** root. Both steps are
   required: `--deploy` swaps only the rootfs tree, so a new rootfs paired with
   the previous `initrd.img` boots the wrong path. The TFTP root defaults to
   `/share/<BACKUP_VOLUME>/Public/cubpxe-boot` (`TFTP_SHARE` / `TFTP_SUBFOLDER`), and
   the old boot files are overwritten in place with no backup.
   ```bash
   ./scripts/02-prepare-pxe.sh
   ```
4. Reboot the CuBoxes **after both** steps. Per-device state survives in
   `state/cubox-N/`.

To roll back instead: `mv nfsroot.old nfsroot`, then step 3, then reboot.

### "scp: path canonicalization failed" — uploading a directory to Backup-NAS

```
scp: realpath /share/HDA_DATA/cubpxe/shared/.seed.tmp: No such file
scp: upload "...": path canonicalization failed
```

This is **not** a permissions, space or export problem, and chasing those wastes
an afternoon (the parent directory it names was created and verified seconds
earlier). Modern `scp` speaks SFTP and canonicalizes the destination with
`realpath` *before* transferring; Backup-NAS runs OpenSSH 7.6p1, whose
`sftp-server` returns `ENOENT` for a directory that does not exist yet. So
`scp -r <dir> <host>:<new path>` can never create the destination — the step it
performs in order to create it is the step that fails.

Uploading **into a directory that already exists** works normally, which is why
the 426 MB rootfs tarball has copied across for months without ever showing this.

Fix: create the directory on the far side first, and copy the *contents*:

```bash
ssh admin@192.0.2.60 "mkdir -p '/share/<BACKUP_VOLUME>/cubpxe/shared/.seed.tmp'"
scp -q -r "$SEED/." admin@192.0.2.60:/share/<BACKUP_VOLUME>/cubpxe/shared/.seed.tmp/
```

`scp -O` (the legacy SCP protocol, which creates the target itself) also works
and is deliberately not used in this repo — that protocol is deprecated, so it
is a fix with an expiry date. See [docs/08 item 82](08-forensic-lessons.md).

### Network Outage Recovery
If Backup-NAS is offline:
1. CuBox cannot boot (rootfs unreachable)
2. Once Backup-NAS is back:
   ```bash
   ssh admin@192.0.2.60 '/etc/init.d/nfs start'
   ```
3. Power cycle CuBox
4. CuBox will PXE-boot normally

If Backup-NAS is permanently lost:
- Use fallback: bake full rootfs onto MicroSD (see `03-pxe-boot-design.md`)

## Diagnostic Outputs to Collect

When reporting issues, gather:

```bash
# From Mac
echo "=== Mac ==="
uname -a
df -h ~

echo "=== Network ==="
for ip in 192.0.2.50 192.0.2.60 192.0.2.66; do
  ping -c 1 -W 2 $ip 2>&1 | head -3
done

# From Serial Console (when CuBox is up)
echo "=== uBoot ==="
printenv
printenv bootargs

# From SSH to CuBox
echo "=== CuBox logs ==="
dmesg | tail -50
journalctl -xe | tail -100
ls -la /var/log/

echo "=== NFS status ==="
mount | grep nfs
df -h
ls -la / 2>&1 | head -30

echo "=== Batch transcode worker ==="
# there is no Docker on these boxes, so there is no docker ps/logs to collect
transcode-ctl status
systemctl show -p ActiveState -p SubState -p NRestarts -p ActiveEnterTimestamp \
               cubox-transcode.service
journalctl -u cubox-transcode.service -n 60 --no-pager
ls -l /mnt/state/transcode/ /mnt/state/transcode/run/ 2>&1

# From SSH to Backup-NAS
echo "=== Backup-NAS ==="
ssh admin@192.0.2.60 'df -h; showmount -e localhost; cat /etc/exports; ls -la /share/<BACKUP_VOLUME>/cubpxe/tftp/cubox/'
```

---

## Phase 7: Storage-NAS DVB — a tuner that stops receiving

This is the NAS side, not the CuBox side. It is the one fault on this fleet that
produces **silent data loss**: recordings fail, and every presence check still
says the hardware is fine.

### "Recordings fail with `No input detected`, but both adapters are present"

Symptom, from the TVH log:

```
[ NOTICE] subscription: 0061: No input source available for subscription "DVR: X" to channel "Y"
[  ERROR] dvr: Recording unable to start: "X": No input detected
```

while `dvb_adapter_count` reports `2.0 >= 2 adapters` — because presence is not
function. Diagnose which adapter is silent, and whether the *other* one carried
the failing muxes; if it did, the mux definitions are fine and one tuner is
wedged. `tvh_tuner_silent_h` reports this directly (it was RED for 9 days at
222 h before 2026-09-26).

### The verified remedy: reboot the Storage-NAS

**Verified 2026-09-26.** A reboot re-initialises the em28xx/si2168 stack from
scratch and restores the tuner. On the reference occurrence, `Si2168 #0` had
received nothing for 9 days — 18 consecutive EPG grabs each held the full 605 s
data-completion timeout, against `#1`'s ~61–71 s — and afterwards:

| | before reboot | after reboot |
|---|---|---|
| `#0` epggrab hold time | 605 s (timeout), ×18 | **68.8 s** |
| `#1` epggrab hold time | 61–71 s | 65.3 s |
| frontend firmware | `B 4.0.2` (ROM only) | `B 4.0.11` (downloaded) |

The firmware line is the proof that matters: `si2168 9-0064: downloading firmware
from file 'dvb-demod-si2168-b40-01.fw'` means TVH actually opened the recovered
frontend. Without it, the adapters have merely *re-probed*.

Two things to expect during the reboot:

- **`/dev/dvb` does not exist for the first ~5 minutes.** The em28xx USB probe
  completed at t+291 s on the reference boot. A check run inside that window
  reports a false FAIL, so probe after `dmesg` shows
  `DVB extension successfully initialized` for **both** adapters.
- **TVH may not come back on its own.** A container that is running when the
  daemon dies is reconciled as `exited(255)` at the next start, and
  `unless-stopped` treats that as a *deliberate* stop — so it stays down
  silently. Reference: TVH was absent for 19 minutes after the reboot and needed
  `docker start tvheadend`. Check `docker ps -a` for `Exited` after any NAS
  reboot.

### Do NOT unbind the driver while TVH is running

**The order is stop → unbind/rebind → start. This order is reasoned, not
verified — the reboot above is the verified path.**

Unbinding `1-3:1.0` while tvheadend holds `frontend0` open is a use-after-free:
the unbind frees em28xx's private data, and the later `close()` reaches
`em28xx_dvb_bus_ctrl` through the stale file description. Measured 2026-09-26, it
cost a Storage-NAS outage — two kernel oopses, a container whose PID 1 could
never exit, and a reboot that could not be issued from software. TVH holds the
frontend open **precisely when it is idle**, so "no active subscription" is not
evidence that it is safe to unbind. See `docs/08-forensic-lessons.md` item 73.

If a rebind is genuinely required, stop the consumer first — and note that a
reboot achieves the same reset with no dangling-fd window, which is why it is the
preferred remedy.

