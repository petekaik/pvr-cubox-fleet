#!/bin/bash
# 02-prepare-pxe.sh
# Prepare Backup-NAS (a QNAP NAS, 192.0.2.60) as the CuBox netboot host:
# NFS export, TFTP boot files, and the per-device state directories.
#
# Boot transport is TFTP, served by QTS's own opentftpd. The original design
# assumed thttpd on port 8080; that is wrong for this host -- ports 80/8080/8081
# are QTS Apache (the admin UI) and the only thttpd listens on 127.0.0.1:58080.
# uBoot's "load http" is also not a real command; "tftp" is, and is built in by
# default.
#
# QTS constraint: opentftpd's "Root Folder" must name an SMB *share*, not a
# path. So boot files live under the Public share, and the QTS TFTP manager is
# used rather than running opentftpd behind QTS's back -- it then survives QTS
# updates and reboots.
#
# NFS constraint: QTS only exports paths it recognises as shares, and rebuilds
# /etc/exports from its own share database on every NFS start. A one-time
# manual step is therefore unavoidable -- the cubpxe share must exist before
# this script can configure it. Step 2 detects that and says exactly what to
# do. See configs/exports for the full explanation and the known limitation on
# per-host access control.
#
# Usage:
#   ./scripts/02-prepare-pxe.sh              # create tree, configure export+TFTP
#   ./scripts/02-prepare-pxe.sh --deploy     # also install/refresh the rootfs
#                                            # from ~/cubpxe-build via atomic swap
#   ./scripts/02-prepare-pxe.sh --status     # report current state, change nothing
#
# Environment overrides: BACKUP_IP, BACKUP_USER, BACKUP_CUBOX_DIR, TFTP_SHARE,
# TFTP_SUBFOLDER, BUILD_DIR

set -euo pipefail

# Site values, from the gitignored .env. REQUIRED, with no defaults -- see the
# note at the top of scripts/fleet-env.sh for why.
. "$(dirname "${BASH_SOURCE[0]}")/fleet-env.sh"
fleet_require BACKUP_IP        "the TFTP/PXE and NFS host"
fleet_require BACKUP_USER      "the SSH user on the NASes"
fleet_require BACKUP_CUBOX_DIR "the cubpxe tree on Backup-NAS"
fleet_require CUBOX_1_IP       "cubox-1's address"
fleet_require CUBOX_2_IP       "cubox-2's address"

TFTP_SHARE="${TFTP_SHARE:-Public}"
TFTP_SUBFOLDER="${TFTP_SUBFOLDER:-cubpxe-boot}"
BUILD_DIR="${BUILD_DIR:-$HOME/cubpxe-build}"

# Single source of truth for device id -> IP. Keep in sync with 04-flash-cubox.sh,
# 05-verify-boot.sh, 07-build-native.sh, 08-publish-rootfs.sh, 11-transcode-verify.sh
# and 16-fleet-rollout.sh.
#
# The ROLE NAME is the stable handle; the ADDRESS is a .env parameter. Until
# 2026-10-07 these were literals here, defended as a fleet-role map rather than a
# site parameter. That is true of the roles and false of the addresses: which box
# answers to `cubox-1` is a fact about the installation, but which address it
# answers on is a fact about one LAN, and it was the last thing in the tree that
# could not be re-pointed without editing code. A fork edits .env, not this table.
DEVICES=(
    "cubox-1:$CUBOX_1_IP"
    "cubox-2:$CUBOX_2_IP"
)

MODE="setup"
case "${1:-}" in
    --deploy) MODE="deploy" ;;
    --status) MODE="status" ;;
    "")       MODE="setup" ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
esac

run_remote() {
    ssh "$BACKUP_USER@$BACKUP_IP" bash -s -- "$@"
}

# ssh flattens its arguments into one string that the remote login shell then
# re-splits, so a quoted argument containing spaces arrives as several
# arguments. Device entries are therefore passed as individual arguments and
# rejoined on the far side.
devices_after() {
    local n="$1"; shift "$n"
    echo "$*"
}

case "$MODE" in

# ---------------------------------------------------------------------------
status)
# ---------------------------------------------------------------------------
run_remote "$BACKUP_CUBOX_DIR" "$TFTP_SHARE" "$TFTP_SUBFOLDER" <<'REMOTE'
set -uo pipefail
BACKUP_CUBOX_DIR="$1"; TFTP_SHARE="$2"; TFTP_SUBFOLDER="$3"

echo "=== QTS ==="
uname -a

echo; echo "=== NFS enabled? ==="
/sbin/getcfg NFS Enable -d "(unset)"

echo; echo "=== /etc/exports ==="
if [ -s /etc/exports ]; then cat /etc/exports; else echo "(absent or empty)"; fi

echo; echo "=== exported now ==="
/usr/sbin/exportfs -v 2>/dev/null || echo "(none)"

echo; echo "=== TFTP ==="
for f in Enable PORT "Root Folder" "Root Subfolder"; do
    printf '  %-16s = ' "$f"; /sbin/getcfg "TFTP Server" "$f" -d "(unset)"
done
ps 2>/dev/null | grep -i opentftpd | grep -v grep || echo "  opentftpd: not running"

echo; echo "=== tree ==="
ls -la "$BACKUP_CUBOX_DIR" 2>/dev/null || echo "(no $BACKUP_CUBOX_DIR)"

echo; echo "=== free ==="
# The share root, derived rather than spelled out: BACKUP_CUBOX_DIR is
# /share/<volume>/cubpxe, so its parent is the volume this box actually exports
# from. A NAS whose volume is not named <BACKUP_VOLUME> then reports its own free space
# instead of a bogus "No such file or directory".
df -h "${BACKUP_CUBOX_DIR%/*}" | tail -1
free 2>/dev/null | head -2
REMOTE
;;

# ---------------------------------------------------------------------------
deploy)
# ---------------------------------------------------------------------------
TARBALL="$BUILD_DIR/cubox-rootfs-trixie-armhf.tar.gz"
if [[ ! -f "$TARBALL" ]]; then
    echo "ERROR: $TARBALL not found. Run ./scripts/01-build-rootfs.sh first." >&2
    exit 1
fi

# --- Measure the swap BEFORE uploading anything -----------------------------
# The peak the NAS must hold is the uploaded tarball PLUS the extracted tree
# PLUS the tree it replaces (which becomes nfsroot.old and stays there as the
# rollback). All three coexist at the end of a successful deploy, so gating on
# free space after the upload would be too late -- and this NAS is shared, so
# filling it is a way to break services that are nothing to do with this fleet.
#
# The uncompressed size comes from `gzip -l`, NOT from summing a field of
# `tar tzvf`. That was the first attempt and it is a trap: this script runs on
# macOS, where tar is bsdtar and its verbose listing is
#
#     drwxr-xr-x  0 root   root        0 Sep 18 18:01 ./
#                  ^$1   ^$2    ^$3    ^$4
#
# -- field 3 is the OWNER. GNU tar is the layout everybody remembers
# (`-rw-r--r-- root/root 1234 ...`), where field 3 IS the size, and summing
# field 3 under bsdtar therefore adds the string "root" a few hundred thousand
# times and yields 0. That is the same shape as docs/08-forensic-lessons.md item 8's BusyBox
# traps, one layer over: the tool is not the one the command implies.
#
# `gzip -l` is also the better estimate of the two. It reports the size of the
# tar stream -- member data plus headers and 512-byte padding -- which is what
# tar actually writes to disk, whereas a sum of member sizes omits both. Checked
# against the box: 1302405120 B here vs `du -sk nfsroot` on the NAS at 1302 MiB
# for the same tree.
#
# ISIZE is mod 2^32, so this wraps past 4 GiB. The guard below refuses on an
# implausible reading rather than dividing a wrapped number, because a gate that
# reports a pass from a wrapped figure is worse than no gate.
TARBALL_BYTES=$(stat -f %z "$TARBALL" 2>/dev/null || stat -c %s "$TARBALL")
UNCOMP_BYTES=$(gzip -l "$TARBALL" | awk 'NR == 2 {print $2}')
if [[ -z "$UNCOMP_BYTES" || ! "$UNCOMP_BYTES" =~ ^[0-9]+$ ]]; then
    echo "ERROR: could not parse an uncompressed size from 'gzip -l'." >&2
    echo "       The free-space gate cannot express the question, so it is" >&2
    echo "       refusing rather than reporting a pass." >&2
    exit 1
fi
if (( UNCOMP_BYTES < TARBALL_BYTES )); then
    echo "ERROR: 'gzip -l' reports $UNCOMP_BYTES B uncompressed against a" >&2
    echo "       $TARBALL_BYTES B tarball. A rootfs tarball is always larger" >&2
    echo "       expanded, so this reading is wrong -- most likely ISIZE has" >&2
    echo "       wrapped past 4 GiB. Refusing to gate on it." >&2
    exit 1
fi
TARBALL_KB=$(( TARBALL_BYTES / 1024 ))
UNCOMP_KB=$(( UNCOMP_BYTES / 1024 ))
echo "==> Tarball $(du -h "$TARBALL" | cut -f1); expands to ~$(( UNCOMP_KB / 1024 )) MiB"

echo "==> Free-space gate on $BACKUP_IP"
run_remote "$BACKUP_CUBOX_DIR" "$TARBALL_KB" "$UNCOMP_KB" <<'REMOTE'
set -euo pipefail
BACKUP_CUBOX_DIR="$1"; TARBALL_KB="$2"; UNCOMP_KB="$3"

cd "$BACKUP_CUBOX_DIR"

# BusyBox parsing: no awk assumption, and `set --` on df's last line is the
# portable way to reach field 4. QTS ships BusyBox userland (docs/08-forensic-lessons.md item 8).
set -- $(df -k "$BACKUP_CUBOX_DIR" | tail -1)
AVAIL_KB="$4"

OLD_KB=0
if [ -d nfsroot ]; then
    set -- $(du -sk nfsroot)
    OLD_KB="$1"
fi

# 25% margin: see the note on block rounding above.
NEED_KB=$(( (TARBALL_KB + UNCOMP_KB + OLD_KB) * 125 / 100 ))

printf '  tarball      %8s MiB\n' "$(( TARBALL_KB / 1024 ))"
printf '  extracted    %8s MiB\n' "$(( UNCOMP_KB / 1024 ))"
printf '  nfsroot.old  %8s MiB  (the rollback, kept after the swap)\n' "$(( OLD_KB / 1024 ))"
printf '  required     %8s MiB  (incl. 25%% margin)\n' "$(( NEED_KB / 1024 ))"
printf '  available    %8s MiB\n' "$(( AVAIL_KB / 1024 ))"

if [ "$AVAIL_KB" -lt "$NEED_KB" ]; then
    echo >&2
    echo "ERROR: not enough free space on $BACKUP_CUBOX_DIR." >&2
    echo "       need $(( NEED_KB / 1024 )) MiB, have $(( AVAIL_KB / 1024 )) MiB." >&2
    echo "       A half-extracted tree is not left behind (the swap aborts before" >&2
    echo "       touching nfsroot), but a part-uploaded tarball may be. Free space" >&2
    echo "       with: rm -rf $BACKUP_CUBOX_DIR/nfsroot.old" >&2
    exit 1
fi
echo "  free-space gate passed"
REMOTE

echo "==> Uploading rootfs tarball"
scp -q "$TARBALL" "$BACKUP_USER@$BACKUP_IP:$BACKUP_CUBOX_DIR/"

echo "==> Extracting via atomic swap (nfsroot.new -> nfsroot)"
run_remote "$BACKUP_CUBOX_DIR" "$(basename "$TARBALL")" <<'REMOTE'
set -euo pipefail
BACKUP_CUBOX_DIR="$1"; TARBALL_NAME="$2"

cd "$BACKUP_CUBOX_DIR"

# Extract into a staging dir, never over the live rootfs. Anything currently
# booted keeps running against the old tree until we swap.
rm -rf nfsroot.new
mkdir -p nfsroot.new
tar xzf "$TARBALL_NAME" -C nfsroot.new/

# Two sentinels across different top-level trees, and a member count. One path
# test can pass against a truncated extraction that happened to land its early
# entries; this asks the question the swap needs answered, which is "is there a
# complete Debian rootfs in here". tar's own exit status is not enough on its
# own -- `tar xzf` on a truncated archive can exit 0 having extracted a prefix
# when the truncation falls on a member boundary.
#
# NO -mindepth HERE. This block runs on the Backup-NAS under QTS's BusyBox find,
# whose whole expression grammar is -follow, -name, -print, -type, -perm,
# -mtime. An unsupported option makes it print usage to stderr and exit, so with
# the error discarded the count came out 0 -- and the floor below then refused
# EVERY deploy while blaming the tree. Measured 2026-09-25 against the complete
# extraction of a good tarball: `find -mindepth 1` gave 0, plain `find` gave
# 33117 for the same tree, and both sentinels were present. See
# docs/08-forensic-lessons.md items 8 and 69 -- and note the direction of that
# failure, because a gate that rejects good input is how operators learn to walk
# past gates.
#
# find prints its starting directory as the first line, so subtract it. If find
# itself fails the count goes negative and still trips the floor, which is the
# direction we want to fail in.
NEWCOUNT=$(find nfsroot.new 2>/dev/null | wc -l | tr -d ' ')
NEWCOUNT=$(( NEWCOUNT - 1 ))
if [ ! -e nfsroot.new/usr/bin/apt ] || [ ! -e nfsroot.new/etc/debian_version ]; then
    echo "ERROR: extracted tree does not look like a Debian rootfs" >&2
    echo "       (usr/bin/apt or etc/debian_version is missing)" >&2
    echo "       $BACKUP_CUBOX_DIR/nfsroot is UNTOUCHED -- nothing was swapped." >&2
    exit 1
fi
if [ "$NEWCOUNT" -lt 1000 ]; then
    echo "ERROR: extracted tree holds only $NEWCOUNT entries." >&2
    # The sentinel test above has already passed by this point, so a tiny number
    # here means the COUNT is broken rather than the extraction -- which is
    # exactly what happened. Say so, so the next reader does not go looking at
    # the tarball.
    echo "       the sentinels were found, so if this number is 0 or negative the" >&2
    echo "       COUNT is broken rather than the extraction -- check the counting" >&2
    echo "       tool on this host before touching the tarball." >&2
    echo "       $BACKUP_CUBOX_DIR/nfsroot is UNTOUCHED -- nothing was swapped." >&2
    exit 1
fi
echo "  staged $NEWCOUNT entries; sentinels present"

# The two renames below are the atomic part. nfsroot.old has to be removed
# first to free the name, which is why this order is unavoidable -- but note
# that the PREVIOUS rollback dies at the first line, so this is a one-slot
# scheme and not a history.
if [ -d nfsroot ]; then
    rm -rf nfsroot.old
    mv nfsroot nfsroot.old
fi

if ! mv nfsroot.new nfsroot; then
    echo "ERROR: the final rename failed." >&2
    echo "       The PREVIOUS rootfs is intact at nfsroot.old and can be put" >&2
    echo "       back with:  mv nfsroot.old nfsroot" >&2
    exit 1
fi

echo "Swapped. Previous rootfs kept at $BACKUP_CUBOX_DIR/nfsroot.old"
echo "(remove it once the CuBoxes have rebooted cleanly)"
REMOTE

# --- The rootfs and the TFTP boot files are a PAIR --------------------------
# `--deploy` swaps the rootfs only. `setup` is what extracts kernel, initrd and
# DTB into the TFTP root, and it reads them OUT OF nfsroot -- so the moment this
# script swaps the tree, the files uBoot is being served are of the previous
# vintage. The "Rebuilding shared rootfs" note in CLAUDE.md: a new rootfs paired with the OLD initramfs boots the
# old path, which for the overlay removal is a live regression rather than a
# cosmetic mismatch. The old TFTP files are overwritten in place with no backup,
# so this cannot be undone from the NAS once `setup` has run.
#
# This is a WARNING and not a failure on purpose: `--deploy` followed by `setup`
# is the documented two-step flow, so differing hashes here are the EXPECTED
# state for a correctly half-finished deploy. Making it fatal would break the
# normal path; saying nothing is what has bitten twice.
echo ""
echo "==> Checking the TFTP boot files against the rootfs just deployed"
run_remote "$BACKUP_CUBOX_DIR" "$TFTP_SHARE" "$TFTP_SUBFOLDER" <<'REMOTE'
set -euo pipefail
BACKUP_CUBOX_DIR="$1"; TFTP_SHARE="$2"; TFTP_SUBFOLDER="$3"

# Same derivation `setup` uses: the TFTP root is the SHARE plus the subfolder --
# /share/<volume>/Public/cubpxe-boot -- and NOT under $BACKUP_CUBOX_DIR. Getting
# that wrong is silent, which is why the guard below reports rather than exits 0.
#
# The volume is BACKUP_CUBOX_DIR's parent rather than a literal, so a NAS whose
# volume is not named <BACKUP_VOLUME> works. That assumes cubpxe sits directly under the
# share root, which is the layout .env.example describes; a deeper nesting would
# need the volume named in .env separately.
BACKUP_SHARE="${BACKUP_CUBOX_DIR%/*}"
TFTP_ROOT="$BACKUP_SHARE/$TFTP_SHARE/$TFTP_SUBFOLDER"

if [ ! -d "$TFTP_ROOT" ]; then
    echo "  TFTP root $TFTP_ROOT does not exist, so no boot files are being"
    echo "  served at all. Run ./scripts/02-prepare-pxe.sh (setup mode)."
    exit 0
fi

# md5sum, one simple pattern per file: a compound grep -oE over several files
# returned nothing against files that demonstrably matched, so the NAS rule is
# one question at a time (docs/08-forensic-lessons.md item 8).
STALE=""
MISSING=""
NEWINITRD=$(ls -1 "$BACKUP_CUBOX_DIR"/nfsroot/boot/initrd.img-* 2>/dev/null | tail -1 || true)
NEWKERNEL=$(ls -1 "$BACKUP_CUBOX_DIR"/nfsroot/boot/vmlinuz-* 2>/dev/null | tail -1 || true)

for pair in "initrd.img:$NEWINITRD" "zImage:$NEWKERNEL"; do
    TFTPNAME="${pair%%:*}"
    SRC="${pair#*:}"
    if [ -z "$SRC" ]; then
        MISSING="$MISSING $TFTPNAME"
        continue
    fi
    if [ ! -f "$TFTP_ROOT/$TFTPNAME" ]; then
        MISSING="$MISSING $TFTPNAME"
        continue
    fi
    A=$(md5sum "$SRC" | cut -d' ' -f1)
    B=$(md5sum "$TFTP_ROOT/$TFTPNAME" | cut -d' ' -f1)
    if [ "$A" != "$B" ]; then
        STALE="$STALE $TFTPNAME"
    fi
done

if [ -n "$MISSING" ]; then
    echo "  NOT SERVED:$MISSING has no counterpart in $TFTP_ROOT."
fi
if [ -n "$STALE" ]; then
    echo "  STALE: the TFTP copies of$STALE no longer match the deployed rootfs."
fi
if [ -z "$MISSING" ] && [ -z "$STALE" ]; then
    echo "  TFTP kernel and initrd match the deployed rootfs"
fi
REMOTE

echo ""
echo "  ---------------------------------------------------------------"
echo "  NEXT: ./scripts/02-prepare-pxe.sh          (extract boot files)"
echo "  THEN: reboot the CuBoxes"
echo "  Both are required, and the reboot must come after both."
echo "  ---------------------------------------------------------------"
;;

# ---------------------------------------------------------------------------
setup)
# ---------------------------------------------------------------------------
echo "==> Configuring $BACKUP_USER@$BACKUP_IP"
run_remote "$BACKUP_CUBOX_DIR" "$TFTP_SHARE" "$TFTP_SUBFOLDER" "${DEVICES[@]}" <<'REMOTE'
set -euo pipefail
BACKUP_CUBOX_DIR="$1"; TFTP_SHARE="$2"; TFTP_SUBFOLDER="$3"
shift 3
DEVS="$*"

# See the note on the other TFTP_ROOT: the volume comes from BACKUP_CUBOX_DIR.
TFTP_ROOT="${BACKUP_CUBOX_DIR%/*}/$TFTP_SHARE/$TFTP_SUBFOLDER"

echo "=== Step 1: Directory tree ==="
mkdir -p "$BACKUP_CUBOX_DIR"/{nfsroot,images}
# The shared dynamic layer (T2) is a third subdirectory of the SAME cubpxe
# share, so it needs no new export and no setcfg change -- only the directories.
# generations/ is load-bearing: step 8 uploads into shared/.seed.tmp and renames
# the result to generations/0000, so a missing parent fails the seed outright.
# `.staging/` and `apps/` are what the layout is documented to be -- cubox-app
# creates .staging on demand, and apps/ is where a T2 app tree will execute in
# place (rule 2: text is copied, bulk is executed in place).
mkdir -p "$BACKUP_CUBOX_DIR"/shared/{generations,apps,.staging}
echo "  shared/{generations,apps,.staging}"
mkdir -p "$TFTP_ROOT"
for entry in $DEVS; do
    CUBOX_ID="${entry%%:*}"
    mkdir -p "$BACKUP_CUBOX_DIR/state/$CUBOX_ID"
    echo "  state/$CUBOX_ID"
done
echo "  TFTP root: $TFTP_ROOT"

echo
echo "=== Step 2: NFS export for the cubpxe share ==="
# How NFS actually works on QTS, established empirically:
#
#   * /etc/exports is NOT the source of truth. /etc/init.d/nfs runs
#     "/sbin/gen_exports > /etc/exports" on every start, so anything written
#     there by hand survives only until the next NFS restart -- including the
#     reboot right after this script.
#   * /etc/config/nfssetting IS the source of truth, but in sectioned INI form
#     ([Access], [AllowIP], [SquashOption], ...). Raw export lines in that file
#     are silently ignored -- verified by putting only our own line in the file
#     and watching gen_exports drop it.
#   * gen_exports emits an entry only for a path QTS knows as a SHARE. A plain
#     directory is never exported, which is why the cubpxe share has to exist
#     before this script can do anything useful.
#
# So this step configures the share's NFS attributes and then verifies. It does
# not invent exports.
NFSSETTING=/etc/config/nfssetting
CUBOX_SHARE="$BACKUP_CUBOX_DIR"

if [ ! -f "$NFSSETTING" ]; then
    echo "  ERROR: $NFSSETTING is missing; this does not look like QTS" >&2
    exit 1
fi
if [ ! -f "$NFSSETTING.cubpxe.bak" ]; then
    cp "$NFSSETTING" "$NFSSETTING.cubpxe.bak"
    echo "  backed up existing -> $NFSSETTING.cubpxe.bak"
fi

if [ "$(/sbin/getcfg Access "$CUBOX_SHARE" -f "$NFSSETTING" -d "(unset)")" = "(unset)" ]; then
    echo >&2
    echo "  ERROR: QTS has no NFS configuration for the share $CUBOX_SHARE." >&2
    echo >&2
    echo "  QTS will not export a directory it does not consider a share, so this" >&2
    echo "  has to be created once by hand:" >&2
    echo "    1. Open the Backup-NAS web UI as admin" >&2
    echo "    2. Control Panel -> Privilege -> Shared Folders" >&2
    echo "       (or Shared Folders -> Create)" >&2
    echo "    3. Create a share named '$(basename "$CUBOX_SHARE")' on the data volume" >&2
    echo "    4. Edit it -> NFS Host Access -> enable NFS access, access right rw" >&2
    echo "    5. Re-run this script" >&2
    echo >&2
    echo "  The share must contain these directories, which step 1 created:" >&2
    echo "    nfsroot/  state/cubox-N/  images/" >&2
    exit 1
fi

# Attributes the CuBox needs. rw for the state export, and no_root_squash
# because the CuBox mounts as root and init cannot read its own rootfs if root
# is remapped to nobody.
/sbin/setcfg Access       "$CUBOX_SHARE" "rw"             -f "$NFSSETTING"
/sbin/setcfg SquashOption "$CUBOX_SHARE" "no_root_squash" -f "$NFSSETTING"
/sbin/setcfg AnonUID      "$CUBOX_SHARE" "65534"          -f "$NFSSETTING"
/sbin/setcfg AnonGID      "$CUBOX_SHARE" "65534"          -f "$NFSSETTING"

for key in Access AllowIP SquashOption; do
    printf '  [%-13s] = ' "$key"
    /sbin/getcfg "$key" "$CUBOX_SHARE" -f "$NFSSETTING" -d "(unset)"
done

# NOTE on AllowIP: it is left as QTS has it. Restricting it is not usable --
# a comma-separated list makes gen_exports emit adjacent client specs with no
# separator, which exportfs rejects outright ("bad option list"), and a
# space-separated list silently gives the options to only the last entry. So
# the export is reachable by anything on the LAN. The CuBox mounts nfsroot
# read-only client-side; see docs/02-storage-nfs-design.md.
if [ "$(/sbin/getcfg AllowIP "$CUBOX_SHARE" -f "$NFSSETTING" -d "*")" = "*" ]; then
    echo "  NOTE: AllowIP is '*'; the share is readable and writable by any LAN host."
fi

echo
echo "=== Step 3: Enable NFS ==="
# Enable via QTS first, so its own state is consistent before we export.
/sbin/setcfg NFS Enable TRUE
/sbin/setcfg NFS Enable_V4 TRUE 2>/dev/null || true
/etc/init.d/nfs stop 2>/dev/null || true
sleep 1
/etc/init.d/nfs start
sleep 2

echo
echo "=== Step 4: Verify the export is live ==="
# The restart in step 3 regenerated /etc/exports from nfssetting. Check the
# result rather than assuming it: a CuBox that cannot mount its rootfs gives no
# useful diagnostic on its console, so this is worth failing loudly here.
if ! /usr/sbin/exportfs -v 2>/dev/null | grep -q "^$CUBOX_SHARE\$"; then
    echo >&2
    echo "  ERROR: $CUBOX_SHARE is not exported." >&2
    echo "  /etc/exports now contains:" >&2
    sed 's/^/    /' /etc/exports >&2
    echo "  Check that NFS is enabled and that the share has NFS access." >&2
    echo "  The pre-change nfssetting is at $NFSSETTING.cubpxe.bak" >&2
    exit 1
fi

echo "  live export:"
/usr/sbin/exportfs -v 2>/dev/null | grep -A1 "^$CUBOX_SHARE\$" | sed 's/^/    /'

# The CuBox mounts subdirectories of this export. Confirm they are reachable
# through it, since a missing directory here fails only at boot.
#
# `shared` is in this loop for a different reason than the other two. Its
# absence does not stop a box booting -- cubox-shared-apply records the layer as
# unavailable and exits 0, by design, so a NAS outage cannot fail a boot. That
# is exactly why the check belongs HERE: the failure is silent on the box, and
# this is the last place that can fail loudly (item 76 -- an unavailable layer
# and a never-seeded layer are the same observation from the box's side).
for sub in nfsroot images shared; do
    if [ -d "$CUBOX_SHARE/$sub" ]; then
        echo "    ok: $sub/"
    else
        echo "    MISSING: $CUBOX_SHARE/$sub" >&2
        exit 1
    fi
done
for entry in $DEVS; do
    CUBOX_ID="${entry%%:*}"
    if [ -d "$CUBOX_SHARE/state/$CUBOX_ID" ]; then
        echo "    ok: state/$CUBOX_ID/"
    else
        echo "    MISSING: $CUBOX_SHARE/state/$CUBOX_ID" >&2
        exit 1
    fi
done

echo
echo "=== Step 5: Configure TFTP ==="
# Root Folder must be a share name; Root Subfolder narrows it to our directory.
/sbin/setcfg "TFTP Server" "Enable" "TRUE"
/sbin/setcfg "TFTP Server" "PORT" "69"
/sbin/setcfg "TFTP Server" "Root Folder" "$TFTP_SHARE"
/sbin/setcfg "TFTP Server" "Root Subfolder" "$TFTP_SUBFOLDER"
/sbin/setcfg "TFTP Server" "Log Folder" "$TFTP_SHARE"
/sbin/setcfg "TFTP Server" "Log Subfolder" ""
/sbin/setcfg "TFTP Server" "Allowed mode" "0"
/etc/init.d/opentftp.sh restart 2>/dev/null || /etc/init.d/opentftp.sh start
sleep 2

if ps 2>/dev/null | grep -q "[o]pentftpd"; then
    echo "  opentftpd running"
else
    echo "  ERROR: opentftpd is not running" >&2
    exit 1
fi
echo "  serving: $(sed -n '/^\[HOME\]/,/^$/p' /etc/opentftpd.ini | sed -n 2p)"

echo
echo "=== Step 6: Publish kernel + initrd + DTB to TFTP root ==="
if [ ! -d "$BACKUP_CUBOX_DIR/nfsroot" ] || [ ! -d "$BACKUP_CUBOX_DIR/nfsroot/boot" ]; then
    echo "  WARNING: no rootfs deployed yet -- skipping boot files."
    echo "  Deploy it with: ./scripts/02-prepare-pxe.sh --deploy"
else
    # ls | tail -1 rather than a glob test: a glob matching two kernels expands
    # to two words and silently inverts a [[ -f ]] test.
    KERNEL=$(ls -1 "$BACKUP_CUBOX_DIR"/nfsroot/boot/vmlinuz-* 2>/dev/null | tail -1 || true)
    INITRD=$(ls -1 "$BACKUP_CUBOX_DIR"/nfsroot/boot/initrd.img-* 2>/dev/null | tail -1 || true)

    # The DTB is located with GLOBS, never with find. QTS ships BusyBox find
    # (v1.01), which supports neither -L nor -maxdepth: given either option it
    # prints its usage to stderr and returns nothing. Combined with the
    # 2>/dev/null that used to be here, that turned into a completely silent
    # failure -- "could not locate dtb" for a DTB that was present the whole
    # time, while the kernel and initrd copied across fine.
    #
    # The exact name is matched, not a wildcard suffix: the kernel ships
    # imx6q-cubox-i.dtb, imx6q-cubox-i-emmc-som-v15.dtb and
    # imx6q-cubox-i-som-v15.dtb, and a glob would sort the wrong one first.
    #
    # Two layouts are tried because they differ by architecture: armhf (this
    # build) flattens to /usr/lib/linux-image-<ver>/imx6q-cubox-i.dtb, while
    # arm64 and the /boot/dtb-<ver> symlink keep a freescale/ level. An
    # unmatched glob stays literal, so [ -f ] simply fails and we try the next.
    DTB=""
    for cand in \
        "$BACKUP_CUBOX_DIR"/nfsroot/boot/dtb-*/imx6q-cubox-i.dtb \
        "$BACKUP_CUBOX_DIR"/nfsroot/boot/dtb-*/freescale/imx6q-cubox-i.dtb \
        "$BACKUP_CUBOX_DIR"/nfsroot/usr/lib/linux-image-*/imx6q-cubox-i.dtb \
        "$BACKUP_CUBOX_DIR"/nfsroot/usr/lib/linux-image-*/freescale/imx6q-cubox-i.dtb
    do
        if [ -f "$cand" ]; then DTB="$cand"; break; fi
    done

    for pair in "kernel:$KERNEL" "initrd:$INITRD" "dtb:$DTB"; do
        if [ -z "${pair#*:}" ]; then
            echo "  ERROR: could not locate ${pair%%:*}" >&2
            exit 1
        fi
    done

    # ---- boot-artifact backup (docs/11, "Rollback") -------------------------
    # The three cp's below are IN PLACE and leave no backup, so rolling the
    # rootfs back would pair nfsroot.old with a NEWER kernel than it was built
    # against -- a box that boots, badly, with no obvious cause. Save what is
    # here before the first overwrite.
    #
    # Created ONCE and never refreshed: refreshing would overwrite the original
    # with an already-updated set, which is exactly the state a rollback needs
    # to leave. ${TFTP_ROOT%/*} is $BACKUP_SHARE/$TFTP_SHARE, spelled as a
    # parameter expansion so nothing has to be spawned to compute it.
    BOOTBACKUP="${TFTP_ROOT%/*}/cubpxe-boot-backup"
    if [ -e "$BOOTBACKUP" ]; then
        echo "  boot backup already present, NOT overwritten: $BOOTBACKUP"
    else
        mkdir -p "$BOOTBACKUP"
        for bf in zImage initrd.img "$(basename "$DTB")"; do
            if [ -f "$TFTP_ROOT/$bf" ]; then
                cp -a "$TFTP_ROOT/$bf" "$BOOTBACKUP/$bf"
                echo "  boot backup: $bf"
            fi
        done
        # Nothing was there to save (a first setup against an empty TFTP root).
        # Drop the empty marker so the NEXT run -- the one that really is about
        # to overwrite a previous boot set -- still gets its chance to capture.
        rmdir "$BOOTBACKUP" 2>/dev/null || true
        echo "  boot backup -> $BOOTBACKUP"
    fi

    cp "$KERNEL" "$TFTP_ROOT/zImage"
    cp "$INITRD" "$TFTP_ROOT/initrd.img"
    cp "$DTB"    "$TFTP_ROOT/$(basename "$DTB")"
    echo "  kernel: $(basename "$KERNEL")"
    echo "  initrd: $(basename "$INITRD") -> $(du -h "$INITRD" | cut -f1)"
    echo "  dtb:    $(basename "$DTB")"
    ls -la "$TFTP_ROOT"
fi

echo
echo "=== Step 7: Verify TFTP locally ==="
# BusyBox tftp, NOT the BSD/hpa client. QTS ships BusyBox v1.14.2, which takes
# -g/-l/-r flags and does not read an interactive "get <file>" from stdin. The
# previous `echo "get $f" | tftp 127.0.0.1` form therefore reported FAILED for
# files that were being served perfectly well -- a false alarm that sends you
# hunting for a fault in the server. Verified: -g/-l/-r fetches correctly.
#
# The DTB is checked too. It is the file that goes missing silently: the boot
# script fetches it by exact name, and uBoot says only "TFTP error".
#
# This test catches a stopped daemon or a wrong root folder. The authoritative
# check is from the Mac with the same kind of client uBoot uses:
#   printf 'binary\nget zImage\nquit\n' | tftp <nas-ip>
cd /tmp
for f in zImage initrd.img imx6q-cubox-i.dtb; do
    if [ ! -f "$TFTP_ROOT/$f" ]; then
        echo "  $f: NOT PUBLISHED"
        continue
    fi
    rm -f "/tmp/$f"
    if tftp -g -l "/tmp/$f" -r "$f" 127.0.0.1 >/dev/null 2>&1 && [ -s "/tmp/$f" ]; then
        echo "  $f: OK ($(wc -c < "/tmp/$f") bytes)"
    else
        echo "  $f: FAILED to fetch"
    fi
    rm -f "/tmp/$f"
done
REMOTE

# ---------------------------------------------------------------------------
# The shared dynamic layer (T2): /cubpxe/shared
#
# Step 1 above created the directories. This seeds generation 0000 -- and it is
# deliberately a REAL generation holding one real file, not an empty placeholder.
#
# The reason is not tidiness. `current` names a generation, and cubox-shared-
# apply validates whatever `current` names on every boot. A `current` pointing at
# a generation that cannot validate would make the applier exit non-zero on every
# box at every boot: a PERMANENT FALSE FAILURE, which is worse than no check at
# all (docs/08-forensic-lessons.md item 72). The two alternatives were both worse
# -- leaving `current` absent makes every boot record "the layer was unavailable",
# which is exactly what a NAS outage records, so the two become indistinguishable
# (item 76); and relaxing the validator to accept an empty manifest would be
# weakening a check to fit a fixture.
#
# So generation 0000 delivers the layer's own README. It is the smallest honest
# thing that makes `current` meaningful, and a box that has applied it carries a
# description of the tier it is running and the commands that author it.
#
# Everything here is ADDITIVE. Nothing reads this tree until a box is running the
# image that carries cubox-shared-apply, which is the next step of the migration.
#
# Built on this Mac and uploaded rather than generated on the NAS: the MANIFEST
# is an md5 list, and the QTS boxes run BusyBox (docs/08-forensic-lessons.md item
# 8). The format is md5sum's own -- hex, TWO spaces, path, sorted BY PATH -- and
# both halves of that matter: cubox-shared-apply splits on the literal two spaces
# (item 51, a record split by default-IFS awk silently truncating a path with a
# space in it) and validates that the paths are in ascending order.
# ---------------------------------------------------------------------------
echo
echo "=== Step 8: Seed the shared dynamic layer (T2) ==="

if ssh "$BACKUP_USER@$BACKUP_IP" "test -e '$BACKUP_CUBOX_DIR/shared/current'" 2>/dev/null; then
    echo "  shared/current already exists -- leaving the layer alone."
    echo "  (this step only ever seeds an empty layer; it never replaces one)"
else
    SEED="$(mktemp -d "${TMPDIR:-/tmp}/cubox-t2-seed.XXXXXX")"
    mkdir -p "$SEED/etc/cubox-shared-layer"
    cat > "$SEED/etc/cubox-shared-layer/README" <<'SEEDREADME'
The fleet's shared dynamic layer (T2).

This file is delivered by generation 0000, the first generation of the shared
layer at /cubpxe/shared on Backup-NAS. It is mounted at /mnt/shared and applied
onto this box's /etc at boot by cubox-shared-apply. If you are reading it on a
CuBox, the layer is working and this box is converged onto it.

WHAT THE LAYER IS FOR

A fact that is identical on every box -- a systemd unit, a script, a config
default -- used to be changeable only by rebuilding the shared read-only rootfs,
redeploying it and rebooting both boxes. That is an expensive way to change a
line, and it meant such facts got misfiled as per-device knobs. This layer is the
cheap channel: one box authors a generation, every box converges onto it within
15 minutes, with no rebuild and no reboot.

THE FOUR TIERS

  T0  SD card          uBoot + boot.scr, per device      reflash to change
  T1  shared image     /cubpxe/nfsroot, NFS ro           rebuild + redeploy
  T2  shared dynamic   /cubpxe/shared, NFS rw            author + activate
  T3  per-device       /cubpxe/state/cubox-N             edit on the NAS + restore

WHERE A CHANGE BELONGS

  1. Does it change what happens before /etc exists, or the machinery by which
     anything else arrives? (kernel, initramfs, the /etc seed, a mountpoint
     directory, the applier itself)         -> T1, or T0 if it is only boot params
  2. Is it identical on every box?           -> T2
  3. Is it different per box, or is it
     something a box writes?                 -> T3

No to all three means it is not fleet content and belongs in scripts/ as a
diagnostic.

ONE PATH, ONE TIER

T2 and T3 must never name the same relative path. cubox-shared-apply refuses a
generation that collides with this box's state export, because the winner would
otherwise depend on whether the applier ran before or after cubox-state restore
-- an ordering that cannot be made reliable. Disjointness can be checked;
precedence cannot.

T2 IS FLEET-OWNED. NEVER HAND-EDIT THIS TREE.

It is one directory that both boxes read. Exactly one box is the designated
author, recorded in /mnt/state/fleet/author, and only that box may stage or
activate. On the author:

    cubox-app status                     what is current and what is staged
    cubox-app stage <name> <dir>         build a candidate from <dir>/etc/...
    cubox-app activate <name>            number it, make it current, apply here
    cubox-app rollback <gen>             go back to an earlier generation

<dir> may also carry DROP (paths to remove) and MASK (paths to replace with a
symlink to /dev/null -- the only way to remove a unit that the T1 image also
carries). A staged candidate is validated before it is given a number; a
generation that fails validation is never made current.

Every other box picks the change up on its own. If a transcode pass is in flight
the restart is deferred to the pass boundary, so activating is always safe.
SEEDREADME

    ( cd "$SEED" && find etc -type f | LC_ALL=C sort | while IFS= read -r f; do
          printf '%s  %s\n' "$(md5 -q "$f")" "$f"
      done ) > "$SEED/MANIFEST"
    printf '%s  %s\n' "$(hostname)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$SEED/AUTHOR"

    # Uploaded to a staging name and renamed into place, so an interrupted upload
    # cannot leave a half-written generation under generations/. And `current` is
    # written LAST and only after the rename: a pointer is only ever written for
    # a tree that is already complete.
    #
    # The destination directory is created by the remote shell FIRST, and the
    # seed's *contents* are copied into it -- not `scp -r "$SEED" <new path>`.
    # That form fails against this server, measured 2026-09-29:
    #
    #     scp: realpath /share/HDA_DATA/cubpxe/shared/.seed.tmp: No such file
    #     scp: path canonicalization failed
    #
    # Modern scp speaks SFTP, and QTS's sftp-server (OpenSSH 7.6p1) runs
    # realpath(3) on the destination before the transfer -- which returns ENOENT
    # for the directory scp was about to create. So the one case that matters
    # here, uploading a tree to a path that does not exist yet, is the one case
    # that cannot work. The failure names canonicalization, not disk or
    # permissions, which sends you looking in the wrong place entirely.
    #
    # The obvious repair is `scp -O` (the legacy SCP protocol, which creates the
    # target itself). It works -- verified -- and it is NOT used, because
    # OpenSSH has already deprecated that protocol and its removal turns this
    # line into a silent breakage years from now. Pre-creating the directory is
    # correct under both protocols, so it cannot rot.
    #
    # Note the other scp in this script (the rootfs tarball, deploy mode) is
    # unaffected: it copies INTO a directory that step 1 already made.
    ssh "$BACKUP_USER@$BACKUP_IP" "rm -rf '$BACKUP_CUBOX_DIR/shared/.seed.tmp' && mkdir -p '$BACKUP_CUBOX_DIR/shared/.seed.tmp'"
    scp -q -r "$SEED/." "$BACKUP_USER@$BACKUP_IP:$BACKUP_CUBOX_DIR/shared/.seed.tmp/"
    ssh "$BACKUP_USER@$BACKUP_IP" "mv '$BACKUP_CUBOX_DIR/shared/.seed.tmp' '$BACKUP_CUBOX_DIR/shared/generations/0000'"
    # `echo` and not `printf '0000\n'`: inside the local double quotes that wrap
    # an ssh command, a printf escape needs a doubled backslash to survive the
    # local shell, and getting that count wrong writes a literal "0000\n".
    # cubox-shared-apply strips whitespace from this file anyway.
    ssh "$BACKUP_USER@$BACKUP_IP" "echo 0000 > '$BACKUP_CUBOX_DIR/shared/current'"
    rm -rf "$SEED"

    echo "  generation 0000 seeded; current -> 0000"
    echo "  contents:"
    ssh "$BACKUP_USER@$BACKUP_IP" "sed 's/^/    /' '$BACKUP_CUBOX_DIR/shared/generations/0000/MANIFEST'"
    ssh "$BACKUP_USER@$BACKUP_IP" "printf '    current = '; cat '$BACKUP_CUBOX_DIR/shared/current'"
fi

echo
echo "==> Backup-NAS prepared."
echo
echo "Verify from this Mac:"
echo "  showmount -e $BACKUP_IP"
echo "  printf 'binary\\nget zImage\\nquit\\n' | tftp $BACKUP_IP"
;;
esac
