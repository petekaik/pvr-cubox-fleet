# uBoot boot script -- source for boot.scr on the CuBox MicroSD card.
#
# This file is a TEMPLATE. scripts/04-flash-cubox.sh substitutes the @...@
# placeholders and compiles the result with mkimage into boot-<cubox-id>.scr,
# which is written to the card as boot.scr.
#
# Do not hand-edit the compiled .scr; edit this file and re-run 04-flash-cubox.sh.
#
# Boot process:
#   1. i.MX6 boot ROM loads SPL from 1 KiB, which loads u-boot.img from 69 KiB
#   2. mainline u-boot distro boot finds boot.scr on the FAT partition
#   3. This script fetches kernel, DTB and initrd over TFTP
#   4. The kernel mounts its root from NFS, read-only
#   5. initramfs mounts tmpfs over /etc (seeded from an archive baked into the
#      rootfs) and over /tmp, /var/tmp, /var/log and /build, then mounts
#      per-device state read-write at /mnt/state. Nothing is layered over /.
#
# HTTP is deliberately not used: the Backup-NAS has no HTTP server capable of
# serving a file tree. Its QTS Apache owns ports 80/8080/8081 for the admin UI,
# and the only thttpd on the box is bound to 127.0.0.1. TFTP is available.

# === Network ===
setenv serverip @SERVERIP@
setenv ipaddr @IPADDR@
setenv netmask 255.255.255.0
setenv gatewayip @GATEWAYIP@

# === Device identity ===
# Read by the initramfs hook to locate this device's state export.
setenv cubox_id @CUBOX_ID@

# === Memory layout (i.MX6 Quad, DDR at 0x10000000) ===
setenv loadaddr   0x10800000
setenv fdtaddr    0x18000000
setenv initrdaddr 0x20000000

# Disable relocation of the DTB and initrd. i.MX6 with cma=256M has enough
# reserved high memory that relocation is a needless source of boot failures.
setenv fdt_high    0xffffffff
setenv initrd_high 0xffffffff

echo "CuBox ${cubox_id}: booting from ${serverip} over TFTP"

# === Fetch over TFTP ===
# BARE FILENAMES ONLY. opentftpd's root on Backup-NAS IS the cubpxe-boot
# directory, so a path with a directory component in it resolves to
# <root>/cubpxe-boot/zImage and the server answers "No Such File/No Access".
# Verified by probe: "get zImage" succeeds, "get cubpxe-boot/zImage" does not.
#
# The initrd is fetched last so that ${filesize} still holds its size for bootz.
if tftp ${loadaddr} zImage; then
    echo "  kernel loaded"
else
    echo "ERROR: kernel TFTP fetch failed"
    exit 1
fi

if tftp ${fdtaddr} imx6q-cubox-i.dtb; then
    echo "  device tree loaded"
else
    echo "ERROR: device tree TFTP fetch failed"
    exit 1
fi

if tftp ${initrdaddr} initrd.img; then
    echo "  initrd loaded"
else
    echo "ERROR: initrd TFTP fetch failed"
    exit 1
fi

# === Kernel command line ===
#
#   console=      serial console for uBoot/initramfs diagnostics
#   root=/dev/nfs NFS root filesystem
#   ro            the shared rootfs is exported read-only; writability comes
#                 from the tmpfs layers the boot hook mounts, not from NFS
#   nfsroot=      server, export path and mount options.
#
#                 THESE OPTIONS ARE PARSED BY klibc's nfsmount, NOT BY
#                 mount.nfs. It is a ~2006 UDP-only implementation and its
#                 entire option vocabulary is:
#                     hard nfsvers noac nocto nointr nolock retrans
#                     rsize soft timeo wsize
#                 Anything else is rejected with "bad option" and the mount
#                 fails before a single packet is sent. So:
#                   * it is nfsvers=3, NEVER vers=3
#                   * there is no tcp option at all -- passing one gives
#                     "NFS over TCP not available from <server>". klibc is
#                     UDP-only, and both these mistakes produce a silent,
#                     instant failure that looks exactly like a dead server.
#                 nolock is required: there is no rpc.statd in the initramfs.
#   ip=           static address, no DHCP dependency at boot. Note the
#                 literal eth0 in field 6 -- see net.ifnames=0 below.
#   net.ifnames=0 pins the interface name. The justification is DEFENSIVE, not
#                 a live fix -- do not cite it as the reason the boot works.
#                 It was added believing udev renames the FEC device off eth0,
#                 and that is measurably NOT what happens on this board.
#                 Debian's /usr/lib/systemd/network/99-default.link lists
#                 `NamePolicy=keep` FIRST, so the kernel name survives, and the
#                 card booted many times with no such flag, on eth0, with
#                 ip=...:eth0:off resolving normally. It is kept only because a
#                 renamed interface is the one netboot failure that is both
#                 fatal and invisible without a serial console: if it ever did
#                 change, configure_networking() takes field 6 as DEVICE and
#                 polls /sys/class/net/${DEVICE} for netdevwait=180s, so the
#                 boot simply cannot finish, and that is indistinguishable on
#                 the wire from a dead NFS server.
#
#                 It is NOT inert, and the side effect is non-obvious: with it,
#                 systemd-udevd skips net_setup_link altogether, so the netdev
#                 ADD uevent reaches /usr/lib/udev/rules.d/80-ifupdown.rules and
#                 fires ifup@eth0.service. That unit is
#                   ExecStart=sh -ec 'ifup --allow=hotplug %I; ifquery --state %I'
#                 so a STATIC stanza for eth0 in /etc/network/interfaces
#                 collides with this ip= parameter -- "RTNETLINK answers: File
#                 exists" -- and the unit fails on every boot. eth0 must be
#                 declared `manual` there; see scripts/03-build-state.sh.
#   cma=256M      contiguous memory for the VPU and GPU drivers
#   cubox.id=     per-device state export selector
#   cubox.overlay=off  escape hatch: skip the writable tmpfs layers and boot
#                 the plain read-only NFS root. The cpufreq mask is baked into
#                 the image as well as written by the hook, so this path is safe.
setenv bootargs "console=ttymxc0,115200 root=/dev/nfs ro nfsroot=@NFSROOT@,nfsvers=3,nolock,rsize=32768,wsize=32768 ip=${ipaddr}:${serverip}:${gatewayip}:${netmask}::eth0:off:@DNSSERVER@ net.ifnames=0 cma=256M cubox.id=${cubox_id}"

echo "  bootargs: ${bootargs}"
bootz ${loadaddr} ${initrdaddr}:${filesize} ${fdtaddr}
