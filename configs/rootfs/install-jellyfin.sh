#!/bin/bash
# RETIRED 2026-09-25 -- DO NOT INVOKE.
#
# This installed the bare-metal Jellyfin server. The fleet no longer runs one:
# transcoded content is served by the containerized Jellyfin on Storage-NAS, and
# the CuBoxes are transcoding appliances. Neither 06-build-jellyfin.sh nor the
# native build worker calls this file any more, and 06's sanity check now
# asserts that /usr/bin/jellyfin is ABSENT.
#
# It is kept rather than deleted because it is the only measured account of a
# trap that would be re-discovered the hard way: on armhf, Jellyfin's own repo
# still advertises the architecture while the server has been dropped from it,
# so a plain `apt-get install jellyfin` fails outright, and pinning only the
# metapackage silently pairs a 10.10.7 server with a 12.1 web UI. See
# docs/08-forensic-lessons.md item 30. Read this before proposing to put
# Jellyfin back on armhf.
#
# Runs INSIDE the rootfs chroot (via qemu-arm-static in Docker on the Mac), not
# on the Backup-NAS. The Backup-NAS is a Marvell Feroceon ARMv5 and cannot
# execute armhf binaries at all -- an armhf chroot there dies with SIGILL.
#
# Formerly invoked by scripts/06-build-jellyfin.sh.

set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

# The newest Jellyfin that exists for armhf, and it is pinned deliberately --
# all three packages, not just the metapackage.
#
# UPSTREAM HAS DROPPED 32-BIT ARM FOR THE SERVER. Measured against
# repo.jellyfin.org/debian/dists/bookworm (Release dated 2026-09-15), whose
# Architectures line still reads "amd64 armhf arm64":
#
#     jellyfin-server, newest per arch     armhf 10.10.7+deb12   arm64 12.1+deb12
#     jellyfin-ffmpeg8, newest per arch    armhf (none)          arm64 8.1.2-5
#
# The repo keeps advertising armhf because old versions linger and jellyfin-web
# is Architecture: all, so it is still published at 12.1. That combination is
# what makes a plain `apt-get install jellyfin` fail rather than quietly install
# something old -- the metapackage's newest version (12.1) depends on
# jellyfin-ffmpeg8, which has no armhf build, so apt reports
#
#     jellyfin : Depends: jellyfin-ffmpeg8 but it is not installable
#
# and stops. That is how the first native build died, at worker step 8.
#
# Pinning only the metapackage is NOT enough, and the failure is silent rather
# than loud: the metapackage's Depends on jellyfin-web carries no version, so
# `jellyfin=10.11.11+deb12` resolves to server 10.10.7 with web **12.1** -- a
# major-version mismatch between the server and the web UI it serves, which
# installs cleanly and then misbehaves at runtime. All three are pinned so the
# set can only ever be internally consistent:
#
#     jellyfin-server  10.10.7+deb12   (armhf; the binding constraint)
#     jellyfin-web     10.10.7+deb12   (would otherwise float to 12.1)
#     jellyfin         10.10.7+deb12   (metapackage; depends on ffmpeg7)
#
# The CuBox i4Pro is Cortex-A9 -- 32-bit ARMv7, it cannot run arm64 -- so no
# package route gets this fleet past 10.10.7. The pin is exact so that the day
# Jellyfin prunes 10.10.7 from the repo the build FAILS at this line, loudly,
# rather than resolving to whatever is newest and shipping a broken mix.
#
# jellyfin 10.10.7 depends on jellyfin-ffmpeg7, which IS built for armhf
# (7.1.1-2-bookworm), so the stock FFmpeg arrives as a dependency and needs no
# separate install. Override with JELLYFIN_VERSION if the fleet ever moves.
JELLYFIN_VERSION="${JELLYFIN_VERSION:-10.10.7+deb12}"

# Without this, every postinst that ships a systemd unit tries to start it and
# fails, because a chroot has no running systemd.
cat > /usr/sbin/policy-rc.d <<'EOF'
#!/bin/sh
exit 101
EOF
chmod 0755 /usr/sbin/policy-rc.d

echo "--- adding the Jellyfin package repository"
install -m 0755 -d /etc/apt/keyrings

# --batch --yes --no-tty, and the rm below, are all load-bearing. Without them
# this script works ONCE and fails on every re-run, which is exactly how the
# retry after the version pin died at worker step 8:
#
#     gpg: cannot open '/dev/tty': No such device or address
#     curl: (23) Failed writing body
#
# `gpg -o` to a path that already exists asks "Overwrite? (y/N)" before it
# writes, and to ask it opens /dev/tty. The worker is launched under `setsid`,
# so it has no controlling terminal: the open fails with ENXIO, gpg exits 2,
# the pipe closes, and curl reports the broken pipe as its own failure. The
# message therefore names curl while the cause is gpg.
#
# On a FIRST run the file does not exist, there is nothing to confirm, and it
# works -- which is why this surfaces only on a re-run against a tree that has
# already been through step 8 once.
#
# Measured in the chroot on cubox-1, with the keyring already present:
#
#     gpg --dearmor -o <existing>                  rc=2, cannot open /dev/tty
#     gpg --batch --yes --no-tty --dearmor -o ...  gets past it
#
# The rm is not redundant with --yes: it makes the intent explicit instead of
# relying on a flag to answer a prompt that should never have been asked, and
# it guarantees the fixed-size file cannot survive as a truncated one. A
# truncating keyring is worse than a missing one -- apt would trust the file
# and every signature check against it would fail.
rm -f /etc/apt/keyrings/jellyfin.gpg
curl -fsSL https://repo.jellyfin.org/jellyfin_team.gpg.key \
    | gpg --batch --yes --no-tty --dearmor -o /etc/apt/keyrings/jellyfin.gpg
chmod 0644 /etc/apt/keyrings/jellyfin.gpg

cat > /etc/apt/sources.list.d/jellyfin.sources <<'EOF'
Types: deb
URIs: https://repo.jellyfin.org/debian
Suites: bookworm
Components: main
Architectures: armhf
Signed-By: /etc/apt/keyrings/jellyfin.gpg
EOF

apt-get update -qq

echo "--- installing Jellyfin (pinned to $JELLYFIN_VERSION)"
apt-get install -y --no-install-recommends \
    "jellyfin=${JELLYFIN_VERSION}" \
    "jellyfin-server=${JELLYFIN_VERSION}" \
    "jellyfin-web=${JELLYFIN_VERSION}"

# The stock FFmpeg arrives with the metapackage rather than being installed
# here, so this asserts rather than attempts. It lacks --enable-v4l2-m2m and
# therefore cannot use the i.MX6 VPU; it exists only as a software-transcoding
# fallback. The VPU build from configs/rootfs/build-ffmpeg.sh is what Jellyfin
# is actually pointed at (see the EncoderPath in the state export's
# etc/jellyfin/encoding.xml).
if dpkg-query -W -f='${Status}' jellyfin-ffmpeg7 2>/dev/null | grep -q "install ok installed"; then
    echo "    stock jellyfin-ffmpeg7 present as the software fallback"
else
    echo "    WARNING: jellyfin-ffmpeg7 is NOT installed, but the metapackage"
    echo "    depends on it. Only the custom VPU build will be present."
fi

echo "--- Jellyfin installed:"
command -v jellyfin
dpkg-query -W -f='    ${Package} ${Version}\n' jellyfin 2>/dev/null || true

# The install must be usable at runtime, and the rootfs is read-only, so nothing
# else can be added later.
for d in /var/lib/jellyfin /var/cache/jellyfin /var/log/jellyfin /etc/jellyfin; do
    mkdir -p "$d"
    chown jellyfin:jellyfin "$d" 2>/dev/null || true
done

# Jellyfin transcodes through /dev/video*; without this it cannot open the VPU.
adduser jellyfin video 2>/dev/null || true

echo "--- jellyfin groups: $(id -nG jellyfin 2>/dev/null || echo 'user not found')"
