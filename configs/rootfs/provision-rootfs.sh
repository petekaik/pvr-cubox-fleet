#!/bin/bash
set -euo pipefail

# --- Site values: REQUIRED, asserted before anything is built ---------------
#
# The addresses and NAS paths this image is built for. They arrive as environment
# variables from whichever build path is running: scripts/01-build-rootfs.sh
# passes them into the build container, and scripts/07-build-native.sh exports
# them into the chroot on the device. Both read them from the operator's .env,
# which is gitignored -- this repository is published, and one LAN's addresses are
# parameters of a deployment of it rather than part of its design.
#
# NO DEFAULTS, deliberately, and that is the load-bearing half. A default would
# have to be *some* address, and these are baked into the /etc/fstab and
# /etc/resolv.conf of every box built from this image. A wrong one is a box that
# mounts the wrong NAS or resolves nothing; on a read-only root the repair needs a
# rebuild. So an unset value stops the build here, by name, rather than at the end
# of a three-hour FFmpeg compile. `.env.example` carries the key list.
#
# This is also the only guard against the two build paths drifting. The fork is
# SILENT otherwise: a value present on the Mac and missing on a device produces a
# perfectly good image with the wrong contents, and nothing in the log says so.
: "${STORAGE_IP:?STORAGE_IP is not set -- copy .env.example to .env and fill it in}"
: "${BACKUP_IP:?BACKUP_IP is not set -- copy .env.example to .env and fill it in}"
: "${GATEWAY_IP:?GATEWAY_IP is not set -- copy .env.example to .env and fill it in}"
: "${RECORDINGS_PATH:?RECORDINGS_PATH is not set -- copy .env.example to .env and fill it in}"
: "${TRANSCODED_PATH:?TRANSCODED_PATH is not set -- copy .env.example to .env and fill it in}"

# The shared layer's export, in the SHORT advertised form (/cubpxe/shared) rather
# than the real path under /share/<BACKUP_VOLUME>: QTS serves the export root for the
# short form and, silently, something else for the wrong one
# (docs/08-forensic-lessons.md item 20). One variable rather than one fstab line
# and one applier default, because those two have to agree exactly or the layer
# mounts in one place and is looked for in another.
: "${SHARED_EXPORT:?SHARED_EXPORT is not set -- copy .env.example to .env and fill it in}"

export DEBIAN_FRONTEND=noninteractive

# An initramfs generated during provisioning would be built before
# /etc/initramfs-tools/hooks/cubox-overlay is installed -- i.e. without the hook
# this system needs to boot at all -- and it is regenerated unconditionally
# later in the build, by 01 or by the native worker, once that hook is in place.
# So every generation here is pure waste, and under emulation it is minutes.
#
# Silencing them takes TWO mechanisms, because the three generations the build
# used to produce do not share a caller. Measured on debian:bookworm
# (2026-09-22):
#
#   /etc/kernel/postinst.d/initramfs-tools   run-parts, from the kernel
#                                            package's postinst: -c -k <ver>
#   initramfs-tools.postinst                 -u
#   the dpkg trigger for initramfs-tools     -u
#
# The kernel hook is silenced with chmod -x. run-parts runs only executable
# files and skips the rest without a word (verified: the hook disappears from
# run-parts --test), so the file stays present and correct and is simply not
# invoked.
#
# The two -u callers are silenced by /etc/initramfs-tools/update-initramfs.conf
# set to update_initramfs=no, the documented switch, tested at the top of the
# real script's update(). It is NOT sufficient on its own, and the conffile says
# so itself -- "disables any update to initramfs beside kernel upgrade" --
# because that guard lives only in update(), so -c -k from the kernel hook sails
# straight past it. Measured with the switch set: -u prints "Not updating
# initramfs." while -c -k all still generates.
#
# What this file did before was install a no-op stub at
# /usr/local/sbin/update-initramfs, on the reasoning that /usr/local/sbin
# precedes /usr/sbin on the PATH dpkg gives maintainer scripts. That is correct
# about dpkg and useless here, and the reason is the part worth keeping: APT
# STRIPS /usr/local/* FROM THAT PATH. Measured, one probe package, the same stub
# in place for both:
#
#   dpkg -i          PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
#                    command -v update-initramfs -> /usr/local/sbin/update-initramfs
#   apt-get install  PATH=/usr/sbin:/usr/bin:/sbin:/bin
#                    command -v update-initramfs -> /usr/sbin/update-initramfs
#
# Everything in this file is installed by apt, so that stub was invisible to
# every caller it was written for and could not have run. It is deleted rather
# than repaired: a stub that shadows nothing is a comment that lies about what
# is keeping the build honest. Note the shape, because this project keeps
# meeting it -- the check could not express the question, and it reported
# success.
apt-get update -qq

# initramfs-tools ALONE first, for two ordering reasons. It is what creates
# /etc/initramfs-tools/update-initramfs.conf, and that file is a dpkg CONFFILE:
# writing it before the package has been unpacked leaves dpkg facing a
# pre-existing modified conffile and inviting a prompt that noninteractive mode
# does not reliably answer. And no kernel is installed yet, so nothing at this
# point can be wanting an initramfs.
apt-get install -y --no-install-recommends initramfs-tools

# Now silence both generations, before the kernel arrives in the next command.
sed -i 's/^update_initramfs=.*/update_initramfs=no/' \
    /etc/initramfs-tools/update-initramfs.conf
if ! grep -qx 'update_initramfs=no' /etc/initramfs-tools/update-initramfs.conf
then
    # Not fatal: the build is still correct, it just generates an initramfs here
    # and throws it away. Only say so, because failing a 20-minute build over
    # wasted minutes would be the wrong trade.
    echo "W: update_initramfs=no did not take, so an initramfs will be built" >&2
    echo "   here and then discarded. Harmless, only slower." >&2
fi
chmod -x /etc/kernel/postinst.d/initramfs-tools

# nfs-common only: there is no "nfs-utils" package in Debian (that is the Red
# Hat name) and asking for it aborts the install.
#
# debootstrap and fdisk (with e2fsprogs and util-linux, both already in the base
# system and listed here for intent) are for 07-build-native.sh, NOT for this
# machine's own use.
#
# They are baked in because the native build runs ON a CuBox, and a CuBox cannot
# install anything at runtime: its root is a read-only NFS mount that the boot
# hook deliberately does not mask, so apt would have to unpack into /usr and
# /sbin and there is no writable filesystem to put them on. Making /var/lib/dpkg
# writable would not help -- the package FILES still have nowhere to go.
# Installing them here is what makes the native path possible at all.
apt-get install -y --no-install-recommends \
    linux-image-armmp \
    initramfs-tools \
    nfs-common \
    net-tools iproute2 ethtool \
    openssh-server \
    ca-certificates curl wget gnupg rsync \
    sqlite3 \
    dbus kmod \
    systemd-sysv \
    systemd-timesyncd \
    debootstrap e2fsprogs util-linux fdisk

# Deliberately NO hostname, NO /etc/network/interfaces, NO Jellyfin: those are
# per-device and arrive from the state export at boot.

# SSH access for root: the OPERATOR's key and the MONITOR's, and they are two
# different keys on purpose.
#
#   mac_id.pub      the operator. This is the way in when nothing else works,
#                   so it must not depend on anything the box does at runtime.
#   monitor_id.pub  the sentinel container on Storage-NAS (<MONITOR_REPO>;
#                   it was called cubox-monitor until 2026-10-06, which is why
#                   the key's own comment still says so). A service
#                   credential: least privilege, revocable by dropping its
#                   public half from the image, and not the operator's own key
#                   (the plan's option B, rejected for exactly that reason).
#
# THIS IS A REDIRECT, NOT AN APPEND, AND IT MUST STAY ONE. The file is rebuilt
# from these two sources on every build, so revoking a key means removing its
# source file -- not editing an accumulated file on a tree both boxes have
# mounted read-only.
#
# Both sources must be NON-EMPTY. `cp` of a 0-byte file succeeds, and the box
# then netboots into a state where every ssh is refused with no error anywhere
# -- a build artefact that is present but empty (docs/08 item 58's family). The
# build scripts assert this too; this is the last gate and the only one inside
# the chroot.
for k in mac_id monitor_id; do
    if [ ! -s "/build/$k.pub" ]; then
        echo "FATAL: /build/$k.pub is missing or empty, so authorized_keys would" >&2
        echo "       authorise less than it claims. Refusing to continue." >&2
        exit 1
    fi
done

mkdir -p /root/.ssh
# The `echo` is not decoration: it guarantees a line break between the two keys
# whether or not the first file ends with one. Two ed25519 lines run together
# form one unparseable line and sshd drops BOTH keys silently. sshd ignores the
# blank line this leaves when the sources are already newline-terminated.
{
    cat /build/mac_id.pub
    echo
    cat /build/monitor_id.pub
} > /root/.ssh/authorized_keys
chmod 700 /root/.ssh
chmod 600 /root/.ssh/authorized_keys

# DNS. This box is given a STATIC address by boot.scr, so nothing ever hands it
# a resolver -- and the gateway is the only DNS server on the LAN: the site
# baseline records no internal DNS server, and `$GATEWAY_IP` below is that one
# address. (The baseline itself is withheld from publication; it is an inventory
# of one network, and the design does not depend on its contents.)
#
# Without this file a netbooted CuBox resolves nothing, which breaks every apt
# operation -- including the debootstrap that 07-build-native.sh runs to build
# the next rootfs on the device. The failure looks like a network outage and is
# not one.
#
# A plain file, not resolvconf or systemd-resolved: neither is installed, and
# if either were it would manage this path itself. Per-device state does not
# save or restore this file (configs/state/cubox-state covers hostname, hosts,
# network, systemd/system and the SSH host keys only), so nothing overwrites it
# at boot.
# Unquoted, so $GATEWAY_IP expands -- this line and boot.scr's `gatewayip` used to
# be two independent hardcodes of the same fact, which is the kind of pair that
# drifts without anyone noticing. The second entry is a public resolver, kept as a
# fallback for the case where the gateway answers DHCP but not DNS.
cat > /etc/resolv.conf <<EOF
nameserver $GATEWAY_IP
nameserver 8.8.8.8
EOF

sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config
sed -i 's/^#*PermitRootLogin.*/PermitRootLogin prohibit-password/' /etc/ssh/sshd_config

# AuthorizedKeysFile is a LIST, and both entries are load-bearing.
#
# /etc/ssh/authorized_keys.d/%u lives in the tmpfs /etc, so a key placed there --
# delivered by the per-device state export, which is T3 -- is picked up without a
# rebuild. /root/.ssh/authorized_keys stays as the baked copy below and is the
# lockout insurance: this fleet's boxes have no console attached, so "sshd now
# accepts no key at all" is not a mistake that can be walked back by logging in.
# If the dynamic path is missing for any reason, sshd falls through to the baked
# file rather than refusing every login.
#
# The MECHANISM is T1 -- it is part of how anything arrives, so it cannot itself
# be delivered by the thing it delivers. Only the key FILES become dynamic.
if grep -qE '^#*AuthorizedKeysFile' /etc/ssh/sshd_config; then
    sed -i 's|^#*AuthorizedKeysFile.*|AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u /root/.ssh/authorized_keys|' \
        /etc/ssh/sshd_config
else
    printf 'AuthorizedKeysFile /etc/ssh/authorized_keys.d/%%u /root/.ssh/authorized_keys\n' \
        >> /etc/ssh/sshd_config
fi
# Asserted rather than trusted: the sed above matches a commented line, an
# uncommented one, or nothing at all, and "nothing at all" leaves sshd on its
# built-in default with no error anywhere. Measured on the fleet before this
# change: `sshd -T` resolved to ".ssh/authorized_keys .ssh/authorized_keys2".
grep -qxF 'AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u /root/.ssh/authorized_keys' \
    /etc/ssh/sshd_config \
    || { echo "ERROR: could not set AuthorizedKeysFile in /etc/ssh/sshd_config" >&2; exit 1; }

# i.MX6 VPU. The mainline driver is the CODA V4L2 mem2mem driver, and in this
# kernel it is the module "coda-vpu" (lsmod: coda_vpu), in
# drivers/media/platform/chips-media/. Its OF aliases include fsl,imx6q-vpu,
# so it binds the i.MX6 Quad in the CuBox i4Pro.
#
# It is NOT the module called plain "coda": that one is the Coda distributed
# FILESYSTEM (kernel/fs/coda/), unrelated, and naming it here would load the
# wrong driver -- or nothing.
#
# There is no imx_vpu or galcore module in linux-image-armmp -- galcore is the
# out-of-tree Vivante GPU driver and is not needed for transcoding. Once its
# FIRMWARE loads, the VPU surfaces as /dev/video*, never /dev/vpu -- and until
# then coda owns no video node at all, so the presence of /dev/video* is NOT
# evidence of a working VPU. See the firmware block below, and docs/08-forensic-lessons.md item 35.
mkdir -p /etc/modules-load.d
cat > /etc/modules-load.d/cubox-vpu.conf <<'EOF'
coda-vpu
v4l2_mem2mem
EOF

# --- VPU and SDMA firmware (proprietary, vendored) --------------------------
# Neither driver can probe without its firmware. Measured on cubox-1 before
# this was added:
#
#   coda 2040000.vpu: firmware: failed to load vpu_fw_imx6q.bin (-2)
#   coda 2040000.vpu: firmware request failed
#   imx-sdma 20ec000.dma-controller: firmware: failed to load imx/sdma/sdma-imx6q.bin (-2)
#
# Nothing in Debian ships these. firmware-imx does not exist as a Debian package
# (only an unfulfilled ITP, Debian bug #1035055) and this image is debootstrapped
# from main with no non-free-firmware component enabled. They are not in mainline
# linux-firmware either -- the VPU blob is Chips & Media proprietary, shipped by
# NXP under the NXP Software License. They are vendored into the repo at
# configs/firmware/, with provenance and checksums recorded in its README.md.
#
# The destination paths are NOT the layout NXP ships. NXP puts SDMA at
# firmware/sdma/sdma-imx6q.bin; this kernel asks for imx/sdma/sdma-imx6q.bin.
# Both paths here were taken from the driver error lines above, not guessed.
# /lib is a symlink to usr/lib in this usr-merged image, so /lib/firmware and
# /usr/lib/firmware are the same directory and either spelling resolves.
#
# Do NOT verify this with `ffmpeg -encoders | grep v4l2m2m`: that reads a
# compile-time table and reports h264_v4l2m2m on a box with no firmware at all.
# dmesg is the authority -- look for "Initialized CODA960" and
# "Firmware version: 3.1.1".
mkdir -p /usr/lib/firmware /usr/share/doc/cubox-firmware
cp -a /build/firmware-src/vpu /build/firmware-src/imx /usr/lib/firmware/
cp /build/firmware-src/COPYING /usr/share/doc/cubox-firmware/COPYING
chmod 0644 /usr/share/doc/cubox-firmware/COPYING
test -s /usr/lib/firmware/vpu/vpu_fw_imx6q.bin \
    || { echo "VPU firmware missing after provision" >&2; exit 1; }
test -s /usr/lib/firmware/imx/sdma/sdma-imx6q.bin \
    || { echo "SDMA firmware missing after provision" >&2; exit 1; }

# i.MX6 watchdog. WDOG1 runs from power-on with the SoC default timeout
# (~128s) and nothing pets it unless a driver is loaded. The initramfs loads
# imx2_wdt early (see configs/initramfs/modules) and, because the kernel is
# CONFIG_WATCHDOG_HANDLE_BOOT_ENABLED=y, the kernel core then keeps petting
# the hardware on its own -- but that only holds until userspace opens
# /dev/watchdog, so the driver must also be present and loaded in the real
# root. Keeping it here means a CuBox that somehow boots without the
# initramfs module still comes up instead of resetting every ~128s.
#
# Note this is the i.MX2-style watchdog block, NOT the "wdog" on other i.MX
# parts, and it is a module (CONFIG_IMX2_WDT=m) in linux-image-armmp.
cat > /etc/modules-load.d/cubox-watchdog.conf <<'EOF'
imx2_wdt
EOF

# i.MX6 cpufreq. BAKED HERE *AS WELL AS* WRITTEN BY THE BOOT-TIME HOOK.
#
# imx6q_cpufreq wedges this board. The i.MX6Q branch of imx6q_set_target() calls
# clk_set_parent(PLL1_SW, STEP) UNCONDITIONALLY and has no same-frequency early
# return, so ANY transition reparents the mux -- which runs the clk notifier
# chain into twd_rate_change(), the ARM TWD timer's notifier, and that issues a
# synchronous cross-CPU call while holding the clock framework locks. If another
# CPU is in a long IRQ-disabled region when the IPI lands, CPU0 spins for
# minutes. The boot stall clears by itself in roughly 6 minutes; an `rmmod` of
# the driver does NOT and wedges the box for ~13. The full traces are in
# docs/08-forensic-lessons.md item 19 and docs/05-troubleshooting.md.
#
# Nothing in /etc references the module -- udev autoloads it by modalias during
# coldplug, and it races the GPU driver's probe -- so a blacklist is the only
# way to keep it off.
#
# The runtime hook (configs/initramfs/scripts/nfs-bottom/cubox-overlay) writes
# this same file into the SEEDED TMPFS /etc at every boot. This copy is the belt
# to that braces: if the seed ever fails, /etc is this read-only one, and this
# file is then the only thing between the board and the CPU driver that hangs
# it. `blacklist` alone stops the modalias autoload; `install ... /bin/true`
# additionally covers an explicit `modprobe imx6q_cpufreq` by name and returns
# success so callers see no spurious error.
mkdir -p /etc/modprobe.d
cat > /etc/modprobe.d/cubox-cpufreq.conf <<'EOF'
blacklist imx6q_cpufreq
install imx6q_cpufreq /bin/true
EOF

# Serial console on ttymxc0 (i.MX6 UART), the only view we get on a failed boot.
mkdir -p /etc/systemd/system/getty@ttymxc0.service.d
cat > /etc/systemd/system/getty@ttymxc0.service.d/override.conf <<'EOF'
[Service]
ExecStart=
ExecStart=-/sbin/agetty -L 115200 ttymxc0 linux
EOF
systemctl enable getty@ttymxc0.service 2>/dev/null || true

# Journald keeps its journal in RAM. The root is a read-only NFS mount and
# /var/log is a tmpfs, so a second copy on disk is not merely redundant here,
# it is impossible.
mkdir -p /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/volatile.conf <<'EOF'
[Journal]
Storage=volatile
RuntimeMaxUse=32M
EOF

# Clock. There is no RTC on this board that holds anything (hwclock -r reads
# 1970-01-01) and the base system ships no NTP client, so systemd falls back to
# its clock-epoch floor -- the rootfs build time -- and the box comes up months
# wrong. Measured on cubox-1: it reported Apr 27 2026 against a real date of
# Sep 19 2026.
#
# That is not cosmetic. apt rejects Release files whose Valid-Until has passed,
# so `apt update` fails outright and the NATIVE rootfs build cannot even start
# -- and that build is the one that would install an NTP client. It also breaks
# TLS certificate validation for Jellyfin metadata fetches. Installing
# systemd-timesyncd here is the durable half of breaking that loop; the first
# build still has to be preceded by setting the clock by hand (CLAUDE.md
# item 23), because this package does not exist until this rootfs does.
#
# The enable link is written directly rather than via "systemctl enable". Note
# what the build actually showed, because the usual rationale for doing that is
# WRONG for a package-shipped unit: dpkg runs the package postinst, which runs
# deb-systemd-helper, which does NOT need dbus. The native build log printed
# both symlinks being created by the package itself --
#
#     Created symlink /etc/systemd/system/sysinit.target.wants/systemd-timesyncd.service
#     Created symlink /etc/systemd/system/dbus-org.freedesktop.timesync1.service
#
# -- so this link is belt-and-braces rather than load-bearing, and `ln -sf` is
# idempotent. It is kept because it costs nothing and because a changed
# postinst, or a future move to installing this package some other way, would
# otherwise leave the clock unsynchronised and say nothing about it.
#
# The state units further down are the genuinely different case: those are OUR
# files, installed by this script, so no postinst exists and the explicit
# symlink is the only thing that ever enables them.
mkdir -p /etc/systemd/system/sysinit.target.wants
ln -sf /lib/systemd/system/systemd-timesyncd.service \
    /etc/systemd/system/sysinit.target.wants/systemd-timesyncd.service

# The root filesystem is read-only, so an unattended-upgrades run would only
# produce failures. Updates are applied by rebuilding the shared rootfs.
rm -f /etc/apt/apt.conf.d/20auto-upgrades 2>/dev/null || true

# --- Mask the housekeeping units that cannot work on a read-only root -------
# The same argument as the line above, applied to the three Debian housekeeping
# jobs that fail on a timer forever rather than once. There is nothing to rotate
# in a /var/log that is a tmpfs discarded at reboot, nothing to back up in a
# dpkg database that can never change, and nothing to upgrade in a rootfs that
# cannot be written to at all.
#
# This is the other half of the failure family in docs/08-forensic-lessons.md item 36. The
# StateDirectory= half is fixed by the tmpfs mount in the boot hook; these three
# are not fixable that way, because giving them storage would only let them
# succeed at doing something pointless.
#
# Masking is a symlink to /dev/null rather than `systemctl mask`, and that is
# load-bearing rather than a shortcut. A chroot has no dbus, so `systemctl mask`
# would fail outright -- but more importantly a symlink is a FILE, so it lands
# in the /etc seed archive along with everything else in /etc and is therefore
# in place from the first instant of every boot. Nothing has to run to apply it,
# which is the same property that makes the baked cpufreq mask the fallback for
# the hook-written one.
#
# apt-daily is masked even though it has NOT failed yet, and that is deliberate:
# measured on cubox-1, its timer is active but has never fired
# (LastTriggerUSec empty) while /var/lib/apt is measurably read-only. It is a
# failure waiting for its first scheduled run, not a healthy unit -- so
# `systemctl --failed` under-reports this family and cannot be the check.
# Masking the .timer as well as the .service is what stops it being retried; the
# .service alone would be re-triggered every day.
#
# Deliberately NOT masked, and each for a measured reason rather than an
# assumption: e2scrub_all and fstrim both report Result=success on this fleet
# (e2scrub skips mounted filesystems, fstrim skips NFS), so there is no fault to
# fix. Masking units that have no fault is how a mask list stops meaning
# anything -- and this project has already written three gates that passed for
# the wrong reason.
for unit in logrotate.service logrotate.timer \
            dpkg-db-backup.service dpkg-db-backup.timer \
            apt-daily.service apt-daily.timer \
            apt-daily-upgrade.service apt-daily-upgrade.timer; do
    ln -sf /dev/null "/etc/systemd/system/$unit"
done

# --- Stop the two units that hang every shutdown ----------------------------
# docs/08-forensic-lessons.md item 27. / is NFS, so flushing eth0's address at shutdown makes every
# RPC to the root block in D state unkillably, PID1 never reaches
# systemd-shutdown, the watchdog is never armed, and the box hangs until it is
# power-cycled. TWO units do it -- ifup@eth0.service and networking.service --
# and fixing one just moves the hang to the other.
#
# The primary fix is the absent eth0 stanza in /etc/network/interfaces, which
# 03-build-state.sh writes and ifupdown reads at runtime; it needs none of this.
# These drop-ins are defence in depth for an eth0 that is put back into the
# interface table for some other reason.
#
# BAKED HERE AS WELL AS WRITTEN BY THE BOOT HOOK, for the same reason as the
# cpufreq mask: the hook writes into the SEEDED tmpfs /etc, so if that seed
# fails, /etc is this read-only one and the hook's write fails with it. This
# copy is then the only thing keeping the box rebootable.
#
# Note this is genuinely second-line for a different reason than usual: the
# state export also ships these files, but a unit file delivered by the state
# restore is INERT until something runs `systemctl daemon-reload`, because
# systemd has already read its configuration. Measured on cubox-1: file present
# and correct at 265 bytes while `systemctl show -p NeedDaemonReload` said yes
# and DropInPaths was empty. Landing in the image avoids that entirely.
#
# The literal `eth0` in the unit NAME is deliberate, and provisioning is the
# wrong place to try to improve on it. Three writers emit these drop-ins --
# this file, scripts/03-build-state.sh (on the Mac) and the boot hook -- and
# only the hook can derive the name, because only the hook executes on the box
# at boot with /sys/class/net readable. This one runs inside a Debian container
# on the build host, which has no view of the target's netdevs at all. On a
# renamed box the eth0 drop-in simply matches no unit and does nothing, while
# the hook's ifup@<newname>.service covers the interface actually carrying the
# NFS root. An unmatched drop-in is inert; a missing one is item 27's hang.
for unit in "ifup@eth0.service" "networking.service"; do
    mkdir -p "/etc/systemd/system/${unit}.d"
    cat > "/etc/systemd/system/${unit}.d/override.conf" <<'EOF'
[Service]
# Configured by the kernel cmdline (ip=...), not by ifupdown, so there
# is nothing for ifdown to undo. Emptying ExecStop makes stopping this
# unit instantaneous. See docs/08-forensic-lessons.md item 27.
ExecStop=
EOF
done

# --- Fleet-wide mounts ------------------------------------------------------
# These live in the shared rootfs because they are identical on every CuBox, and
# the image is the DEFAULT. /etc/fstab is ALSO delivered through the per-device
# state export (configs/state/cubox-state, save_etc), so an operator changes a
# mount point with an edit plus a reboot rather than a rebuild.
#
# That reversed an earlier decision, and the old reasoning is kept here because
# it is correct about a DIFFERENT case: the state restore runs after
# local-fs.target, so an fstab arriving from state cannot mount anything AT BOOT.
# It does not have to. Both lines below carry noauto,x-systemd.automount, so
# neither is part of local-fs.target -- nothing mounts them until something reads
# the path, and an automount that arrives late is mounted late, which is what an
# automount is for. What makes a delivered fstab live at all is the
# `systemctl daemon-reload` at the end of cubox-state's restore_etc(): it re-runs
# systemd-fstab-generator, which is what turns fstab lines into .automount units.
#
# The image's copy is what a first boot uses; once a box has saved its own fstab,
# the state export's copy is that box's authority.
#
# MEASURED, and this file used to say the opposite. Until 2026-10-06 it read "the
# daemon-reload mechanism is asserted from systemd's documentation and has NOT been
# measured on this fleet yet" -- but it has been, and the MEASURED note above
# save_etc() in configs/state/cubox-state carries the boot timeline (restore at
# 14:06:55Z, remote-fs.target active 14:07:00Z). The stale half was THIS file, which
# is the one the tier procedure tells you to edit. Read the note there before
# changing anything here.
mkdir -p /mnt/state /mnt/recordings

# /mnt/transcoded is the offline batch transcode worker's output root, and it is
# a mount point for the same reason as the two above: the root is read-only at
# boot, so a directory the worker needs cannot be created at runtime. The worker
# REFUSES to run unless its output root is a real mount point, deliberately --
# a silently-failed NFS mount would otherwise turn a two-hour transcode into a
# filled RAM disk, because the Phase A stand-in (/build/out) sits on a 64M tmpfs.
#
# Adding this directory is additive and does not disturb Phase A: the worker
# DERIVES its output root, preferring /mnt/transcoded when the directory exists
# and falling back to /build/out when it does not. So a box still running the
# state-export delivery keeps working across the rebuild.
mkdir -p /mnt/transcoded

# /mnt/shared is the fleet's shared DYNAMIC layer (T2): /cubpxe/shared on
# Backup-NAS, mounted read-write, applied onto the tmpfs /etc at boot and every
# 15 minutes by cubox-shared-apply. It is the channel that makes a unit, a script
# or a config default changeable without rebuilding this image and rebooting both
# boxes -- which is what the fleet did for every such change before it existed.
#
# The directory is in the image for the same reason as the three above: the root
# is read-only when the boot hook runs, and the hook REFUSES to mount over a
# directory that does not exist rather than mounting over nothing.
#
# It is deliberately NOT mounted by the boot hook and NOT an automount unit.
# cubox-shared-apply mounts it explicitly, under `timeout 20`, before
# basic.target. See the matching note on its fstab line below for why an
# automount cannot be used here.
mkdir -p /mnt/shared

# NOTE: /var/lib/jellyfin, /var/cache/jellyfin and /var/log/jellyfin used to be
# created here for the bare-metal Jellyfin server. That server is GONE as of
# 2026-09-25: transcoded content is served by the containerized Jellyfin on
# Storage-NAS, and these boxes are transcoding appliances. Nothing on the fleet
# reads those paths, so do not re-add them.
#
# Until 2026-10-09 this note went on to carve out ONE exception: the VPU FFmpeg
# at a Jellyfin-named private prefix, which the transcode worker called and which
# therefore had to stay. That path is gone -- FFmpeg is now the fleet's own
# mainline build at the PACKAGING locations (/usr/bin/ffmpeg, libraries in
# /usr/lib/arm-linux-gnueabihf; docs/11, docs/12 task 3) -- so there is no
# jellyfin-named path this image keeps. The exception is not narrowed, it is
# deleted, and the scan at the end of the removal block below is TOTAL.

# --- Retired server: REMOVE it, do not merely stop installing it -------------
# The distinction is load-bearing, and getting it wrong is silent. This block
# used to be only the NOTE above, which is a statement about what this script
# INSTALLS. On a tree that already carries the server, "does not install" is not
# "is not present" -- and the native path REUSES its scratch tree on purpose:
# native-build-worker.sh step 4 keeps $TARGET whenever /etc/debian_version
# exists, so that a retry does not pay for debootstrap again.
#
# Measured on cubox-1, 2026-09-25, on the tree left by the Sep 18 build:
#
#   /usr/lib/jellyfin                                    (the server binaries)
#   /usr/bin/jellyfin -> /usr/lib/jellyfin/bin/jellyfin
#   /etc/jellyfin
#   /etc/systemd/system/multi-user.target.wants/jellyfin.service   <- ENABLED
#
# None of it was removed by the retirement, so the image would have BOOTED a
# Jellyfin server while every source file in the repo said the server was
# retired. It was caught by the negative gate in native-build-worker.sh, which
# refused to publish -- and that gate is the reason this is a comment about a
# caught bug rather than about a fleet that quietly reinstated the thing it
# retired. (That gate was later BROADENED, because the version that caught this
# first case turned out to be too narrow to catch the second one below.)
#
# So the removal is explicit, and it runs on EVERY build, clean tree or not: on
# a fresh tree it matches nothing and costs a few stats and three `dpkg -s`.
#
# The jellyfin ACCOUNT is deliberately left alone. It is inert -- no unit
# references it once the files below are gone -- and deleting it would edit
# /etc/passwd during provisioning for no functional gain. If you are here to
# "finish" the removal, this is finished; see docs/08-forensic-lessons.md item
# 30 for what the account was for.
#
# ---------------------------------------------------------------------------
# SECOND MEASUREMENT, same build, same day -- because the first version of this
# block was INCOMPLETE, and the shape of the incompleteness is the lesson.
#
# It purged a package called `jellyfin`. Upstream splits the suite and there is
# no such package: the installed ones were `jellyfin-web` and `jellyfin-server`,
# both 10.10.7+deb12, both `install ok installed`. `dpkg --purge jellyfin`
# matched nothing, so the packages stayed installed, and with them:
#
#   /usr/share/jellyfin                     60 MB of web assets
#   /usr/share/doc/jellyfin-web  /usr/share/doc/jellyfin-server
#   /var/lib/jellyfin  /var/cache/jellyfin  /var/log/jellyfin
#   /etc/apt/sources.list.d/jellyfin.sources
#   /etc/apt/keyrings/jellyfin.gpg
#   /var/lib/apt/lists/repo.jellyfin.org_*
#   /var/lib/dpkg/info/jellyfin-web.*
#
# The block's own gate did not catch it either. That gate tested three paths
# (/usr/bin/jellyfin, /usr/lib/jellyfin, the enable symlink); the body removed
# six; the package it purged was named something else again. Three spellings of
# "the retired server" in one block, and the build went green with all of them
# still in the image.
#
# So the names now live in ONE place -- the two lists below -- and both the
# decision to report and the removal itself read them. A gate whose job is to
# decide whether to clean must not be able to disagree with the cleaning.
#
# The apt lines are the ones that travel. /etc is exactly what the boot hook
# seeds from the cpio archive, so a source file left in /etc is not merely in the
# image: it is restored into the live /etc of every CuBox on every boot. Measured
# surviving into the step-10 archive as apt/sources.list.d/jellyfin.sources.
JELLYFIN_PKGS="jellyfin jellyfin-web jellyfin-server"
JELLYFIN_PATHS="
/usr/bin/jellyfin
/usr/lib/jellyfin
/usr/share/jellyfin
/usr/share/doc/jellyfin-web
/usr/share/doc/jellyfin-server
/etc/jellyfin
/etc/default/jellyfin
/etc/systemd/system/multi-user.target.wants/jellyfin.service
/etc/systemd/system/jellyfin.service.d
/lib/systemd/system/jellyfin.service
/usr/lib/systemd/system/jellyfin.service
/etc/apt/sources.list.d/jellyfin.sources
/etc/apt/keyrings/jellyfin.gpg
/etc/apt/trusted.gpg.d/jellyfin.gpg
/var/lib/jellyfin
/var/cache/jellyfin
/var/log/jellyfin
"

# This scan drives the MESSAGE ONLY. The removal below is unconditional, so a
# bug in the scan costs a missing log line rather than a server left in the
# image -- which is the failure above, and it is worth the asymmetry to make it
# unrepeatable. On a clean tree the whole block is a handful of stats and three
# `dpkg -s` calls, which is cheaper than getting a gate right a second time.
_jf_present=0
for _pkg in $JELLYFIN_PKGS; do
    if dpkg -s "$_pkg" >/dev/null 2>&1; then _jf_present=1; fi
done
for _p in $JELLYFIN_PATHS; do
    if [ -e "$_p" ]; then _jf_present=1; fi
done
if [ "$_jf_present" = "1" ]; then
    echo "provision-rootfs: removing the retired bare-metal Jellyfin server"
fi

# Purge first, so the package database stays consistent with the filesystem;
# then remove paths, which is belt-and-braces for a tree whose dpkg is already
# confused -- this one's is, because an earlier build rm'd files jellyfin-server
# owned without telling dpkg about it. Neither may fail the build.
for _pkg in $JELLYFIN_PKGS; do
    if dpkg -s "$_pkg" >/dev/null 2>&1; then
        dpkg --purge --force-all "$_pkg" >/dev/null 2>&1 || true
    fi
done
for _p in $JELLYFIN_PATHS; do
    rm -rf "$_p"
done

# These two are matched by pattern rather than listed, because the name carries
# the repo or the package rather than being the path itself. Both are caches:
# apt rebuilds its lists on the next update, and dpkg's are read only by dpkg,
# which has just stopped knowing these packages exist.
rm -f /var/lib/apt/lists/repo.jellyfin.org_*
rm -f /var/lib/dpkg/info/jellyfin-web.* /var/lib/dpkg/info/jellyfin-server.*

# --- jellyfin-ffmpeg7: the retired server's FFmpeg dependency ----------------
# A different thing from the server, so it gets its own block rather than another
# name in the list above.
#
# `jellyfin-ffmpeg7` (stock 7.1.1-2-bookworm, 32.6 MB installed) arrived as a
# DEPENDENCY of `apt install jellyfin`. Nothing in this script installs it, so a
# fresh tree does not have it -- which makes it pure drift on a REUSED tree, and
# the native path reuses trees on purpose (native-build-worker.sh step 4).
# Measured on cubox-1, 2026-09-25: present, `install ok installed`, owning
# /usr/lib/jellyfin-ffmpeg/**.
#
# This block KEEPS REMOVING rather than merely asserting, and that is deliberate
# (docs/11, "Out of scope"): a tree built before 2026-09-25 can still carry it,
# and those trees are exactly the ones the native path reuses. A purge costs a
# few stats on a clean tree; turning it into a refusal would instead spend a full
# build to discover a stale tree, which is the mistake item 71 records.
#
# It used to be framed as a hazard because the stock package's prefix is one
# letter away from the Jellyfin-named prefix the fleet's own build lived at, the
# one path that had to survive. Both halves of that are history as of
# 2026-10-09: the fleet's FFmpeg is at the packaging locations, so nothing
# jellyfin-named survives at all (see the total scan below).
#
# Removing it is safe, and that was measured rather than assumed:
#
#   * nothing depends on it. Full reverse-dependency scan over every installed
#     package: no Depends, Recommends or Pre-Depends anywhere names it.
#   * the worker hard-codes the FFmpeg path (FF= and FFPROBE= in
#     configs/transcode/worker.sh) as /usr/bin/ffmpeg -- with no candidate list
#     and no fallback at all as of 2026-10-09 (docs/12 task 8; the one-release
#     fallback that named the old -v4l2 prefix was deleted with the move to the
#     packaging locations). Nothing names a prefix any more, this one included.
#   * no file under /etc, /usr/local, /usr/lib/systemd or /lib/systemd
#     references the stock path.
#
# Every path below is an exact literal with no glob. That mattered when a
# similarly-named prefix had to be spared; it is kept because a wildcard here
# would still be a scan that removes whatever it happens to match.
if dpkg -s jellyfin-ffmpeg7 >/dev/null 2>&1; then
    echo "provision-rootfs: purging jellyfin-ffmpeg7 (the retired server's FFmpeg dependency)"
    dpkg --purge --force-all jellyfin-ffmpeg7 >/dev/null 2>&1 || true
fi
rm -f  /usr/share/jellyfin-ffmpeg        # a symlink to the directory below
rm -rf /usr/lib/jellyfin-ffmpeg
rm -rf /usr/share/doc/jellyfin-ffmpeg7
rm -f  /var/lib/dpkg/info/jellyfin-ffmpeg7.*

# --- the total scan ---------------------------------------------------------
# The removal above is driven by LISTS, and a list can only remove what someone
# thought of. This is the backstop, and it is TOTAL: after this point in the
# build there is no jellyfin-named path the image is allowed to keep, so anything
# that matches is a build failure rather than something to manage.
#
# It was an allow-list until 2026-10-09 -- one `-not -path` naming the fleet's
# own Jellyfin-named prefix -- and that exception made the assertion weak: it said "one of these
# may live here", which is exactly the condition the retirement was meant to end
# (item 69). With FFmpeg at the packaging locations the exception has nothing to
# name.
#
# /build is excluded: it is the build's own scaffolding, holding provision-rootfs.sh
# itself, and on the native path it also contains the scratch tree being built.
# None of it ships. /proc and /sys are excluded for the obvious reason -- they are
# bind-mounts into a live system, not parts of the image.
if find / -xdev -iname '*jellyfin*' -not -path '/proc/*' -not -path '/sys/*' -not -path '/build/*' 2>/dev/null | grep -q .; then
    echo "ERROR: jellyfin-named files remain in the tree. The retirement did not complete." >&2
    echo "       Nothing jellyfin-named is allowed in this image any more -- see the" >&2
    echo "       note above. The survivors:" >&2
    find / -xdev -iname '*jellyfin*' -not -path '/proc/*' -not -path '/sys/*' -not -path '/build/*' 2>/dev/null >&2
    exit 1
fi

# /build is where 07-build-native.sh stages its sources and writes its log; the
# boot hook mounts a tmpfs over it. A read-only root cannot create the
# directory, so it has to be baked in. Do not remove it as "unused" -- it is
# unused on a box that never runs the native build, and essential on one that
# does.
mkdir -p /build

# /var/lib/systemd is a boot-hook tmpfs mountpoint too, and the hook refuses to
# create it -- it cannot, on a read-only root (docs/08-forensic-lessons.md item 24). It is the
# single directory every StateDirectory= on this fleet resolves under, so one
# mount fixes systemd-logind, systemd-rfkill and the two that are merely latent
# on this board. See the long note in the boot hook for the measurements.
#
# This line is an ASSERTION of that dependency rather than a creator: systemd
# itself ships the directory, so it is already present. It is written out
# because the hook hard-depends on it, `_mount_tmpfs` only warns when it is
# missing, and a future base image that stopped shipping it would produce four
# failed units and no explanation anywhere.
mkdir -p /var/lib/systemd

# Backup-NAS, NOT Storage-NAS. They are two different machines and confusing them
# is easy at a glance: one serves the media trees and the containerized Jellyfin,
# the other serves the rootfs, the per-device state and the shared layer over NFS.
# The variables are named for their roles rather than their addresses so that the
# fstab lines below read as roles too; swapping them produces a box that mounts
# the wrong NAS, which is indistinguishable from an outage.
#
# The values are asserted as REQUIRED at the top of this file.

cat > /etc/fstab <<EOF
# Generated by scripts/01-build-rootfs.sh -- this is the IMAGE DEFAULT.
#
# Do not edit this file on a running CuBox: the root is read-only and /etc is
# tmpfs, so the edit lives in RAM until the next reboot and then vanishes. The
# DURABLE way to change a mount is the per-device state export, whose fstab is
# restored at boot and wins over this one once a box has saved its own -- edit
# state/cubox-N/etc/fstab on Backup-NAS and reboot. A rebuild is needed only to
# change the default every box starts from.

# Recordings from Storage-NAS. noauto + automount so an unreachable or slow
# Storage-NAS degrades the library instead of blocking boot.
$STORAGE_IP:$RECORDINGS_PATH /mnt/recordings nfs vers=3,tcp,ro,nolock,noauto,x-systemd.automount,x-systemd.idle-timeout=60 0 0

# The offline batch transcode worker's output tree -- the same tree the x86
# transcode pool writes, which is the operator's decision: one output root for
# both. Read-WRITE, unlike the recordings line above.
#
# vers= and not nfsvers=, and that is deliberate rather than an inconsistency.
# This file is read by nfs-utils in userspace, which accepts both spellings;
# the klibc form (nfsvers=) is required only by the initramfs, where the option
# whitelist in the 04 boot.cmd gate applies (docs/08-forensic-lessons.md item 45). Do not "fix"
# this line to match that whitelist -- it is a different consumer.
#
# soft is load-bearing and is NOT the usual advice for a write mount. A hard
# mount that loses Storage-NAS wedges the worker in unkillable D state, and
# timeout -s KILL cannot kill D state, so Restart=always would not recover it
# either -- the unit would sit there forever with a rising NRestarts and no
# explanation. soft turns a NAS outage into a failed job, which is recoverable.
# Its classic cost (silent truncation on a short write) is exactly what the
# worker's mandatory verify-before-publish covers: size, duration, codec and
# field_order are all checked before the .part is renamed into place.
#
# idle-timeout is 600s rather than the recordings line's 60s because a single
# job holds this mount continuously for up to ~2 hours, so a short timer has
# nothing to gain here and only remount churn to cause.
$STORAGE_IP:$TRANSCODED_PATH /mnt/transcoded nfs vers=3,tcp,rw,soft,nolock,noauto,x-systemd.automount,x-systemd.idle-timeout=600 0 0

# The fleet's shared DYNAMIC layer (T2), on Backup-NAS. Read-WRITE: this is the
# channel by which a unit, a script or a config default reaches every box with no
# rebuild and no reboot.
#
# NO x-systemd.automount, and that is the point rather than an oversight. An
# automount unit attaches to remote-fs.target.requires, and remote-fs.target is
# reached AFTER sysinit -- but cubox-shared-apply deliberately runs BEFORE
# basic.target, in the window that is provably after the state restore and before
# anything reads /etc. An automount would therefore not exist yet, and the
# applier would read this empty directory, find no generation, and exit 0: a
# failure shaped exactly like success (docs/08-forensic-lessons.md item 27).
# Mounting it explicitly inside the applier, under \`timeout 20\`, is what makes
# "the layer is unavailable" an observable answer instead.
#
# noauto for the neighbouring reason: a mount in local-fs.target would let an
# unreachable Backup-NAS stop a box coming up, which is the same rule the two
# media mounts follow.
#
# soft, like /mnt/transcoded and for the same reason: a hard mount that loses the
# NAS wedges the reader in unkillable D state, and timeout -s KILL cannot kill D
# state.
#
# timeo/retrans are short (5s, 2 tries) because this mount is on the boot path.
#
# ON A RUNNING BOX THIS LINE ALONE CHANGES NOTHING. /etc/fstab is delivered WHOLE
# by the per-device state export, and the export's copy wins over this one once a
# box has saved its own -- measured on both boxes: identical md5s, two mount
# lines. A rebuild changes only the default a FIRST boot uses.
#
# The other half of the change is NOT an edit to state/cubox-N/etc/fstab on
# Backup-NAS. This comment said it was until 2026-09-29, and that is a SILENT
# NO-OP: save_etc() copies the LIVE /etc/fstab over the export unconditionally,
# and cubox-state-save-shutdown.service (WantedBy=shutdown.target,
# Before=shutdown.target umount.target) runs it on every reboot -- so a NAS-side
# edit is overwritten with the box's unedited fstab before the reboot finishes.
# /etc is tmpfs, so the live file does not survive on its own either. The durable
# edit is to append the line to the LIVE /etc/fstab on each box and let the
# shutdown save persist it, the next boot's restore bringing it back; see the
# MEASURED note above save_etc() in configs/state/cubox-state. Writing it into
# the export as well is belt-and-braces against a skipped or failed shutdown save
# -- both copies must carry the line, because whichever wins has to have it -- but
# the export is not the mechanism.
$SHARED_EXPORT /mnt/shared nfs vers=3,tcp,rw,soft,timeo=50,retrans=2,nolock,noauto 0 0

# The three /var/{lib,cache,log}/jellyfin tmpfs mounts used to sit here, for the
# bare-metal Jellyfin server that could not use a network data directory. They
# are GONE with it (2026-09-25).
#
# What that returns, stated precisely: the daemon's resident set, and whatever
# its library database and transcode scratch actually held in RAM. The size=
# values those lines carried were CAPS on tmpfs, not reservations, so the mount
# lines themselves reserved nothing -- which is why this is margin rather than a
# windfall. It is NOT a CMA fix: CMA is a separately reserved region and the
# worker's exhaustion of it is unaffected by these lines.
EOF

# --- The image's own record of the site it was built for -------------------
#
# /etc/fstab carries the same values, but only as NFS sources and only for three
# of them, and a shell script that has to parse fstab to learn its own NAS is
# absurd. So they are written out once, here, as plain names, and sourced by
# whoever needs them.
#
# Baked into the read-only image, so this is not editable on a running box: /etc
# is tmpfs and an edit dies at the next reboot. Change .env and rebuild. READING
# it is the supported thing to do -- `cat /etc/cubox-fleet.env` on a box answers
# "what was this box built for?" without consulting the build host.
#
# It is inside the /etc seed archive by construction: the build-time initramfs
# hook archives all of /etc, and that hook runs at initramfs generation, which is
# after every line of this script (see the note at the top of this file). So the
# file is not merely present in the rootfs -- it is in the copy the boot hook
# unpacks over the tmpfs /etc, which is the only copy a running box ever reads.
#
# `chmod 644`: a configuration file, readable by every consumer, no secrets. The
# key material this fleet has is monitor_id.pub, which is public by design and
# installed elsewhere.
cat > /etc/cubox-fleet.env <<EOF
# Generated by configs/rootfs/provision-rootfs.sh. Do not edit -- rebuild.
#
# The site this image was built for. Sourced by the on-box scripts that need an
# address and cannot read the repository's gitignored .env: cubox-shared-apply
# takes SHARED_EXPORT, and the transcode worker takes STORAGE_IP and
# TRANSCODED_PATH as the defaults its per-device config overrides.
SHARED_EXPORT=$SHARED_EXPORT
STORAGE_IP=$STORAGE_IP
BACKUP_IP=$BACKUP_IP
GATEWAY_IP=$GATEWAY_IP
RECORDINGS_PATH=$RECORDINGS_PATH
TRANSCODED_PATH=$TRANSCODED_PATH
EOF
chmod 644 /etc/cubox-fleet.env

# --- Per-device state machinery --------------------------------------------
# The root filesystem is a read-only NFS mount and every writable path is a
# tmpfs, so nothing written at runtime survives a reboot unless it is copied out
# to the per-device state export. These units are that mechanism.
install -D -m 0755 /build/state-src/cubox-state \
    /usr/local/sbin/cubox-state
for unit in cubox-state-restore.service \
            cubox-state-save.service \
            cubox-state-save.timer \
            cubox-state-save-shutdown.service; do
    install -D -m 0644 "/build/state-src/$unit" "/etc/systemd/system/$unit"
done

# --- Offline batch transcode worker (Phase B) -------------------------------
# The same four files scripts/03-build-state.sh delivers in Phase A, installed
# from the same checked-in sources -- there is one copy of each, in
# configs/transcode/, and both paths read it. Install is what puts them in the
# seed archive: the build-time initramfs hook archives all of /etc, so these
# land in the tmpfs /etc at boot and are therefore in systemd's initial
# dependency graph, which the state export cannot achieve (its units arrive at
# sysinit.target, after multi-user.target's job set is built). The drop-in that
# used to be the Phase A workaround for that -- transcode-start.conf, on
# cubox-state-save.service -- is installed below and is now T1 content like the
# rest of this block.
#
# 03-build-state.sh MUST NOT also deliver these. Two writers of one fact is the
# failure this project keeps finding: restore_etc() rsyncs the state tree over
# /etc at boot with no --delete but WITH content, so an export copy would
# overwrite the image copy every boot -- an image-side fix would appear not to
# take effect, and the boot would silently run whatever the NAS happened to be
# holding.
#
# That change has landed: 03 no longer installs the worker, its unit, the
# activation drop-in or the wants symlink, and it DELETES any copy it previously
# left in the state export -- because a leftover there is restored over the image
# at every boot and would defeat the migration completely (docs/08-forensic-
# lessons.md item 69, where "stopped installing" was taken for "is no longer
# present"). If an image-side worker fix appears not to take effect, look for
# etc/cubox-transcode/ in the state export on the NAS before looking here.
install -D -m 0755 /build/transcode-src/worker.sh \
    /etc/cubox-transcode/worker.sh
# transcode-ctl's BODY goes to /etc/cubox-transcode/, not to /usr/local/sbin/.
# That is the only path the shared layer can deliver it to -- T2 delivers into
# /etc only -- so putting the body here is what lets the worker and its control
# surface move to T2 later with no path change. /usr/local/sbin/transcode-ctl is
# a stable shim that execs it. Before this, the body was installed at BOTH paths
# by two different scripts, and the state export's copy silently won at boot.
install -D -m 0755 /build/transcode-src/transcode-ctl \
    /etc/cubox-transcode/transcode-ctl
install -D -m 0755 /build/shared-src/transcode-ctl-shim \
    /usr/local/sbin/transcode-ctl
install -D -m 0644 /build/transcode-src/cubox-transcode.service \
    /etc/systemd/system/cubox-transcode.service
# The activation drop-in. It was T3 -- 03-build-state.sh delivered it -- and it
# is fleet-identical, so T3 was the wrong tier for it; it modifies a T1 unit
# (cubox-state-save.service) and it is part of the mechanism by which the worker
# is started, which is rule 4's territory. Moving it here is also what lets 03
# stop delivering anything transcode-related without the worker losing a start
# path on a box whose applier has not run yet.
#
# IT IS NOT YET RETIRED, and that is a decision rather than an oversight. Its own
# comment says it should be removed once the unit is baked into the image, and on
# a Phase B box the wants symlink does start the worker at boot -- so it looks
# redundant. What keeps it is the /run marker it reads: `run_marker` is published
# by boxfacts.sh as a monitor fact, and its contract is "if present, an operator
# stopped the worker ON PURPOSE and the monitor must NOT start it". Retiring the
# marker while the monitor still reads it would leave it permanently `absent`,
# which the monitor reads as "the gate is open" -- i.e. a healer free to restart
# a deliberately stopped worker. That is item 54's hazard re-entering through the
# monitoring system. The drop-in and the marker retire TOGETHER WITH the monitor
# change, in the same commit, or not at all.
install -D -m 0644 /build/transcode-src/cubox-state-save.service.d/transcode-start.conf \
    /etc/systemd/system/cubox-state-save.service.d/transcode-start.conf
# The operator template. worker.sh never reads it -- it is a reference the
# operator copies to /mnt/state/transcode/config, and 03 seeds that from its
# own copy on the NAS. Carried here so /etc/cubox-transcode/ is complete on a
# box whose state export failed to mount, which is exactly when someone is
# reading files to work out why.
install -D -m 0644 /build/transcode-src/config.default \
    /etc/cubox-transcode/config.default

# --- Shared dynamic layer (T2): the applier ---------------------------------
# This is the mechanism by which everything ELSE arrives, which is why it is T1
# and installed here rather than delivered by the layer it applies. The bootstrap
# must not depend on the thing it is a fallback for -- the same reason the /etc
# seed archive stays in the initramfs instead of moving to the NAS.
#
# cubox-app (the AUTHORING tool) is installed on every box, not only on whichever
# one happens to author today. The designation is T3 and can move without a
# rebuild, so the tool that honours it has to be everywhere the designation can
# land.
install -D -m 0755 /build/shared-src/cubox-shared-apply \
    /usr/local/sbin/cubox-shared-apply
install -D -m 0755 /build/shared-src/cubox-app \
    /usr/local/sbin/cubox-app
install -D -m 0644 /build/shared-src/cubox-shared-apply.service \
    /etc/systemd/system/cubox-shared-apply.service
install -D -m 0644 /build/shared-src/cubox-shared-apply.timer \
    /etc/systemd/system/cubox-shared-apply.timer

# "systemctl enable" needs a running dbus, which a chroot does not have, so the
# wants-symlinks are created directly.
mkdir -p /etc/systemd/system/sysinit.target.wants \
         /etc/systemd/system/timers.target.wants \
         /etc/systemd/system/shutdown.target.wants \
         /etc/systemd/system/multi-user.target.wants
ln -sf ../cubox-state-restore.service \
    /etc/systemd/system/sysinit.target.wants/cubox-state-restore.service
ln -sf ../cubox-state-save.timer \
    /etc/systemd/system/timers.target.wants/cubox-state-save.timer
ln -sf ../cubox-state-save-shutdown.service \
    /etc/systemd/system/shutdown.target.wants/cubox-state-save-shutdown.service
ln -sf ../cubox-transcode.service \
    /etc/systemd/system/multi-user.target.wants/cubox-transcode.service
# The applier's service is wanted by SYSINIT, deliberately, not by multi-user:
# it has to have run before anything that reads /etc starts. Its timer is an
# ordinary late unit -- it is the convergence guarantee, and it must NOT be in
# the pre-sysinit window.
ln -sf ../cubox-shared-apply.service \
    /etc/systemd/system/sysinit.target.wants/cubox-shared-apply.service
ln -sf ../cubox-shared-apply.timer \
    /etc/systemd/system/timers.target.wants/cubox-shared-apply.timer

# Re-arm both suppression mechanisms, undoing the top of this script. From here
# on a real generation is wanted: the build invokes update-initramfs explicitly
# once the cubox-overlay hooks are in place, and that call is the one whose
# initramfs ships.
#
# Both half-arms are load-bearing, and both are asserted rather than trusted.
# The switch especially, because 01 and the native worker call the script by
# ABSOLUTE path (/usr/sbin/update-initramfs), which update_initramfs=no does not
# exempt -- it is the script's own guard, not a PATH decision. Leaving it set
# would make that call print "Not updating initramfs.", exit 0, and ship a
# rootfs with a stale or absent initramfs, silently, visible only on a box at
# boot. The seed archive is regenerated by that same call, so a silent skip
# strands that too.
sed -i 's/^update_initramfs=.*/update_initramfs=yes/' \
    /etc/initramfs-tools/update-initramfs.conf
if ! grep -qx 'update_initramfs=yes' /etc/initramfs-tools/update-initramfs.conf
then
    echo "FATAL: update_initramfs is still disabled, so the build's own call" >&2
    echo "       would be a silent no-op and this rootfs would ship with no" >&2
    echo "       initramfs. Refusing to continue." >&2
    exit 1
fi
chmod +x /etc/kernel/postinst.d/initramfs-tools
if [ ! -x /etc/kernel/postinst.d/initramfs-tools ]; then
    echo "FATAL: the kernel initramfs hook is not executable, so any later" >&2
    echo "       kernel install would not regenerate the initramfs." >&2
    exit 1
fi
