# Jellyfin ARM Configuration with i.MX6 VPU — Bare-Metal

> **RETIRED 2026-09-25 — this document describes a configuration the fleet no longer
> runs.** The bare-metal Jellyfin server was removed from both CuBoxes. Transcoded content
> is served by the **containerized Jellyfin on Storage-NAS** (`192.0.2.53`, x86 Docker on
> macvlan), and the CuBoxes are **offline batch transcode appliances** running
> `configs/transcode/worker.sh` and nothing else. Why: live transcoding on these boards is
> not viable — measured, the VPU transcodes exactly **one** 1080p stream, at **0.30×
> realtime** with the `yadif` deinterlace this library's 1080i sources force (**58% of the
> cost**), while copying the video instead runs at **1.36×**. Two nodes cannot serve a
> household as Jellyfin servers.
>
> **The body is kept intact as the record**, because three of its findings are still
> load-bearing on this fleet: the VPU firmware requirement (point 2 below), the RPATH
> requirement (point 3), and the measurement matrix in Tests 3–5, which is what decided the
> repurposing. What the retirement makes false, specifically: the systemd override and its
> `User=jellyfin`, `/etc/jellyfin` as state, and the three `/var/{lib,cache,log}/jellyfin`
> tmpfs lines in the fstab block.
>
> **The VPU FFmpeg at `/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg`, and its `ffprobe`,
> STAY.** It is named after Jellyfin, but the transcode worker is now its only caller and it
> is the fleet's entire reason for existing. It is built by `configs/rootfs/build-ffmpeg.sh`
> and must not be removed.

> **Read these three things before using this document, because its central
> assumption was wrong.**
>
> **1. Jellyfin is pinned to 10.10.7, and that is a hardware ceiling.** Upstream
> dropped 32-bit ARM for `jellyfin-server` at 10.10.7; the CuBox i4Pro is a
> 32-bit Cortex-A9 and cannot execute arm64, so no package route leads past it.
> The repo still advertises `armhf` in its `Architectures:` line, but only the
> `Architecture: all` packages (`jellyfin-web`) keep advancing — so a naive
> install fails, or worse, silently succeeds with a mismatched server/web pair.
> All three packages must be pinned together. docs/08-forensic-lessons.md item 30.
>
> **2. The VPU needs proprietary firmware, and for most of this project's life it
> did not have it.** Without it `coda` requests `vpu_fw_imx6q.bin`, fails, and
> registers no video node — while `ffmpeg -encoders` and `lsmod` both still
> report success, because they read static artifacts. **`dmesg` is the only
> authority**: look for `Initialized CODA960` and `Firmware version: 3.1.1`.
> The blobs are vendored at `configs/firmware/` (see its README) and installed by
> `provision-rootfs.sh`. docs/08-forensic-lessons.md item 35.
>
> **3. The VPU FFmpeg must carry an RPATH.** It is built `--enable-shared` into
> `/usr/lib/jellyfin-ffmpeg-v4l2`, a directory nothing puts on the loader path,
> so without `-Wl,-rpath,...` the binary exits 127 with
> `libavdevice.so.61: cannot open shared object file`. An `/etc/ld.so.conf.d`
> entry **cannot** fix this here, because `/etc` is a tmpfs seeded from an
> archive generated before FFmpeg installs. docs/08-forensic-lessons.md item 33.
>
> The commands below are the original design record. The authoritative build is
> `configs/rootfs/install-jellyfin.sh` and `configs/rootfs/build-ffmpeg.sh`,
> which run under `scripts/06-build-jellyfin.sh` (emulated) or natively via
> `scripts/07-build-native.sh`. (**`install-jellyfin.sh` was retired 2026-09-25 and is
> no longer invoked; `build-ffmpeg.sh` is unchanged and still authoritative.**)

## Goal

Run Jellyfin natively on CuBox i4Pro (bare-metal, no Docker), with H.264 hardware acceleration via i.MX6 VPU.

## Architecture Decision

**Bare-metal, not Docker.** See `docs/07-bare-metal-vs-docker-decision.md` for full rationale.

Summary:
- Saves ~150MB RAM on a 2GB device
- Jellyfin forbids NFS data dir regardless of containerization
- Custom FFmpeg build is simpler without Docker layers
- Update flow is identical across devices (shared rootfs)

## Package Installation (in shared rootfs)

```bash
# On shared rootfs (one-time, applies to all CuBoxes)
chroot /share/<BACKUP_VOLUME>/cubpxe/nfsroot /bin/bash <<'EOF'
# Jellyfin official repo
curl -fsSL https://repo.jellyfin.org/jellyfin_team.gpg.key | \
    gpg --dearmor -o /etc/apt/keyrings/jellyfin.gpg

cat > /etc/apt/sources.list.d/jellyfin.sources <<'SRC'
Types: deb
URIs: https://repo.jellyfin.org/debian
Suites: bookworm
Components: main
Architectures: armhf
Signed-By: /etc/apt/keyrings/jellyfin.gpg
SRC

apt update
apt install -y jellyfin jellyfin-ffmpeg7

# Verify
which jellyfin
ls /usr/lib/jellyfin-ffmpeg/
/usr/lib/jellyfin-ffmpeg/ffmpeg -version | head -1

# Systemd unit (provided by package)
systemctl list-unit-files | grep jellyfin
ls /lib/systemd/system/jellyfin.service
EOF
```

## Custom FFmpeg with VPU Support

`jellyfin-ffmpeg7` package does NOT include `--enable-v4l2-m2m`. We need a custom build for i.MX6 VPU acceleration.

### Build dependencies

```bash
chroot /share/<BACKUP_VOLUME>/cubpxe/nfsroot /bin/bash <<'EOF'
apt install -y --no-install-recommends \
    build-essential cmake yasm nasm pkg-config \
    libx264-dev libx265-dev libvpx-dev libfdk-aac-dev \
    libmp3lame-dev libopus-dev libvorbis-dev \
    libssl-dev libxml2-dev libbluray-dev libass-dev \
    libfreetype6-dev libfontconfig1-dev \
    libgnutls28-dev libdrm-dev \
    libv4l-dev v4l-utils \
    libpulse-dev libsdl2-dev \
    python3-docutils pandoc \
    git
EOF
```

### Clone nyanmisaka/jellyfin-ffmpeg-dev

This fork has i.MX6/Rockchip VPU patches and is the basis for official Jellyfin builds:

```bash
chroot /share/<BACKUP_VOLUME>/cubpxe/nfsroot /bin/bash <<'EOF'
cd /usr/src
git clone https://github.com/nyanmisaka/jellyfin-ffmpeg-dev.git
cd jellyfin-ffmpeg-dev
git checkout release/7.1   # or latest stable tag
git submodule update --init --recursive
EOF
```

### Apply i.MX6 patches

Check for i.MX6-specific branches or patches in the fork:

```bash
chroot /share/<BACKUP_VOLUME>/cubpxe/nfsroot /bin/bash <<'EOF'
cd /usr/src/jellyfin-ffmpeg-dev
git branch -r | grep -iE "(imx|cubox|coda|vpu)"
# If a specific branch exists:
# git checkout <branch>
EOF
```

If no branch exists, apply patches manually:
- `https://github.com/FFmpeg/FFmpeg/commit/` — search for `coda` or `imx6` patches
- Or use `nyanmisaka/FFmpeg` mirror for development builds

### Configure and build

```bash
chroot /share/<BACKUP_VOLUME>/cubpxe/nfsroot /bin/bash <<'EOF'
cd /usr/src/jellyfin-ffmpeg-dev

./configure \
    --prefix=/usr/lib/jellyfin-ffmpeg-v4l2 \
    --enable-v4l2-m2m \
    --enable-v4l2-request \
    --enable-libdrm \
    --enable-version3 \
    --enable-gpl \
    --enable-nonfree \
    --disable-doc \
    --enable-shared \
    --enable-libx264 \
    --enable-libx265 \
    --enable-libfdk-aac \
    --enable-libmp3lame \
    --enable-libopus \
    --enable-libvpx \
    --enable-libbluray \
    --enable-libass \
    --enable-libfreetype \
    --enable-libfontconfig \
    --enable-libxml2 \
    --enable-gnutls

# Build (takes ~30-60 min on CuBox, ~10 min on Mac via cross-compile)
make -j$(nproc)
make install

# Verify
ls /usr/lib/jellyfin-ffmpeg-v4l2/lib/libavcodec.so*
/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg -encoders 2>&1 | grep h264_v4l2
# Expected: h264_v4l2m2m
EOF
```

**Cross-compile option (faster):** Build on Mac for ARMhf:

```bash
# On Mac
docker run --rm --platform linux/arm/v7 \
    -v ~/cubpxe-build:/build \
    debian:bookworm \
    bash -c '
        apt update
        apt install -y build-essential cmake yasm nasm pkg-config \
            libx264-dev libx265-dev libfdk-aac-dev \
            libmp3lame-dev libopus-dev libvpx-dev \
            libssl-dev libxml2-dev libbluray-dev libass-dev \
            libfreetype6-dev libfontconfig1-dev \
            libgnutls28-dev libdrm-dev libv4l-dev v4l-utils \
            git

        cd /usr/src
        git clone https://github.com/nyanmisaka/jellyfin-ffmpeg-dev.git
        cd jellyfin-ffmpeg-dev
        git checkout release/7.1

        ./configure --prefix=/build/ffmpeg-v4l2 \
            --enable-v4l2-m2m --enable-v4l2-request --enable-libdrm \
            --enable-version3 --enable-gpl --enable-nonfree \
            --disable-doc --enable-shared \
            --enable-libx264 --enable-libx265 --enable-libfdk-aac \
            --enable-libmp3lame --enable-libopus --enable-libvpx \
            --enable-libbluray --enable-libass \
            --enable-libfreetype --enable-libfontconfig \
            --enable-libxml2 --enable-gnutls

        make -j$(sysctl -n hw.ncpu)
        make install DESTDIR=/build/ffmpeg-v4l2-root
    '
```

### Install custom FFmpeg on shared rootfs

```bash
# Either:
# a) From Mac-built tarball
scp cubpxe-build/ffmpeg-v4l2/usr/local.tar.gz admin@192.0.2.60:/share/<BACKUP_VOLUME>/cubpxe/

# b) Or rebuild on CuBox
# (slower, ~1 hour)

# Either way, install to rootfs:
ssh admin@192.0.2.60 '
  cd /share/<BACKUP_VOLUME>/cubpxe
  tar xzf /tmp/ffmpeg-v4l2.tar.gz -C nfsroot/
  # Or rebuild via chroot
'
```

## Jellyfin Systemd Override

`scripts/03-build-state.sh` writes this into the state export, and
`cubox-state-restore.service` rsyncs it into `/etc` at boot. It is **not** in the shared
rootfs — it is per-device state — but the paths below are identical on both boxes.

```ini
[Service]
# Choose the VPU FFmpeg. This cannot be done in encoding.xml.
ExecStart=
ExecStart=/usr/bin/jellyfin $JELLYFIN_WEB_OPT --ffmpeg=/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg $JELLYFIN_SERVICE_OPT $JELLYFIN_NOWEBAPP_OPT $JELLYFIN_ADDITIONAL_OPTS

Environment="JELLYFIN_DATA_DIR=/var/lib/jellyfin"
Environment="JELLYFIN_CACHE_DIR=/var/cache/jellyfin"
Environment="JELLYFIN_CONFIG_DIR=/etc/jellyfin"
Environment="JELLYFIN_LOG_DIR=/var/log/jellyfin"

User=jellyfin
Group=jellyfin

ExecStartPre=+/bin/chown -R jellyfin:jellyfin /etc/jellyfin /var/lib/jellyfin /var/cache/jellyfin /var/log/jellyfin
```

Four things there are load-bearing, and each one cost a crash loop to find:

- **The empty `ExecStart=` before the real one.** Without it systemd appends a *second*
  `ExecStart` and the unit refuses to load.
- **`--ffmpeg=` on the command line, not `Environment="FFMPEG_PATH=..."`.** `FFMPEG_PATH`
  is a Jellyfin-**Docker** convention and this Jellyfin does not read it — the string
  appears nowhere in `/usr/lib/jellyfin` — so it is inert. Note what it was replacing:
  `encoding.xml` *does* carry `<EncoderPath>`, and Jellyfin rewrites that file and drops
  it, silently reverting the server to the stock `/usr/lib/jellyfin-ffmpeg/ffmpeg`, which
  is built **without** `--enable-v4l2-m2m`. The override is the supported way to pick the
  binary.
- **`User=jellyfin`, not `root`.** The fleet carried a `User=root`/`Group=root`
  workaround while overlayfs was in place (docs/08-forensic-lessons.md item 22); it is reverted. The
  `SupplementaryGroups=video` grant is what gives the service `/dev/video*` without root.
- **`ExecStartPre` with the `+` prefix.** `+` runs the command with full privileges
  regardless of the unit's `User=`. The state restore rsyncs with `--no-owner --no-group`,
  so every file under `/etc/jellyfin` lands `root:root` 644 even though the directory
  belongs to `jellyfin`. Jellyfin rewrites `migrations.xml` during **pre-startup**
  migrations — before it serves anything — and dies with
  `System.UnauthorizedAccessException`, which `Restart=always` turns into a loop. `-R`
  matters: the directory is already `jellyfin`'s, and the *files* are not.

Do not test the chown with `runuser -u jellyfin -- touch /etc/jellyfin/.wtest`. That
reports success, because creating a file in a directory and overwriting a file someone
else owns are different questions — and only the second is the one Jellyfin asks.

The override sets no `MemoryMax=`/`TasksMax=`. On a 2GB box sharing RAM with the tmpfs
layers, a hard cap converts a transient spike into an OOM kill rather than reclaim; if a
limit is wanted it should be sized against the measured working set, not guessed.

## Per-Device Configuration

### Hostname and network (in overlay)

`/etc/hostname`:
```
cubox-1
```

`/etc/network/interfaces`:
```
auto lo
iface lo inet loopback
```

**eth0 must have no stanza at all** — not `static`, and not `manual` either. This is the
least intuitive line in the docs, so here is all of it.

The address, netmask, gateway and DNS arrive on the kernel command line: `boot.scr` sets
`ip=<addr>:<server>:<gw>:<mask>::eth0:off:<dns>` and the initramfs applies it before
switching into the root. `ifupdown` therefore never configured this interface, and there
is nothing for it to undo legitimately.

- **`static` breaks every boot.** It duplicates the address the initramfs already set, so
  `ifup eth0` fails with `RTNETLINK answers: File exists`. Because `ifup@.service` is
  `ExecStart=sh -ec 'ifup --allow=hotplug %I; ifquery --state %I'`, the following
  `ifquery --state` then returns 1 — ifupdown never recorded the interface as up — and the
  unit is `failed` on every boot.
- **`manual` breaks every shutdown, and worse.** `/` is NFS, and **two** units run `ifdown`
  on eth0: `ifup@eth0.service` (`ExecStop=/sbin/ifdown eth0`) and `networking.service`
  (`ExecStop=/sbin/ifdown -a --read-environment --exclude=lo`). Both resolve to
  `ip -4 addr flush dev eth0` — confirmed with `--no-act` — which removes the very address
  carrying the NFS root. Every subsequent RPC to `/` blocks in `D` state unkillably, PID1
  never reaches `systemd-shutdown`, the hardware watchdog is never armed, and the box hangs
  until it is power-cycled (or SysRq-B'd over the serial console). Do not read `-a` as "the
  `auto` class": it walks `/run/network/ifstate`, and it is `manual` that puts eth0 there.
- **Having no stanza is safe, and the reason is one line of udev.** The unit that would
  otherwise complain is only reachable through `80-ifupdown.rules` →
  `ifupdown-hotplug`, whose gate is

      TARGET_IFACE=$(ifquery --allow hotplug -l "$INTERFACE" || true)
      [ -z "$TARGET_IFACE" ] && exit 0

  Measured: that returns `eth0` *with* the stanza and **empty** without it. With no stanza
  the helper exits before the unit is started, so it cannot fail, `Unknown interface eth0`
  is unreachable, and eth0 never enters `/run/network/ifstate` — the list `ifdown -a`
  walks.

The `ExecStop=` drop-ins for both units are kept as defence in depth, but they are the
*second* line: they need a `daemon-reload` to take effect, and the stanza fix does not,
because `ifupdown` reads this file at runtime.

Generated by `scripts/03-build-state.sh`, not by the rootfs build. `cubox-state`'s
`save_etc` rsyncs `/etc/network` back into the export every 15 minutes, so a hand-edit on
a running box must match what the script writes or the next save reverts it.

### fstab (in the shared rootfs, NOT the state export)

`/etc/fstab` is generated by `configs/rootfs/provision-rootfs.sh` at build time:

```
# Recordings from Storage-NAS. noauto + automount so an unreachable or slow
# Storage-NAS degrades the library instead of blocking boot.
192.0.2.50:/share/<STORAGE_VOLUME>/Programs/pvr/media/recordings /mnt/recordings nfs vers=3,tcp,ro,nolock,noauto,x-systemd.automount,x-systemd.idle-timeout=60 0 0

# Jellyfin refuses to start with its data directory on a network filesystem
# (upstream hard guard), so these are RAM.
tmpfs /var/lib/jellyfin   tmpfs defaults,nosuid,nodev,size=512M,mode=0755 0 0
tmpfs /var/cache/jellyfin tmpfs defaults,nosuid,nodev,size=192M,mode=0755 0 0
tmpfs /var/log/jellyfin   tmpfs defaults,nosuid,nodev,size=64M,mode=0755  0 0
```

Both the storage IP and the export path are overridable as `STORAGE_IP` and
`RECORDINGS_PATH`; the defaults above are what the fleet runs.

**`/etc/fstab` is deliberately not part of the per-device state export.** The state restore
runs after `local-fs.target`, so an fstab arriving from the export would land after systemd
had already read the file — it would appear on disk and do nothing, which is exactly the
`daemon-reload` trap that bites every other unit the export ships. The per-device split is
in the *state* (the library database and `system.xml`), not in the mount table.

Two notes on the recordings mount. `noauto` + `x-systemd.automount` means nothing is
mounted until something touches `/mnt/recordings`, so a powered-off Storage-NAS costs you
the library rather than the boot. And `vers=3,tcp` is correct **here** even though the
same spelling is wrong in `boot.scr` — this is nfs-utils' `mount.nfs`, which understands
`vers=`; the initramfs is klibc's `nfsmount`, which understands only `nfsvers=3` and has
no TCP support at all (docs/08-forensic-lessons.md item 12). Do not "unify" the two.

The mount is `ro`, and it is exported read-only on the NAS side too. The CuBox plan reads
recordings; it never writes to them.

### Jellyfin config (delivered by the state export)

`/etc/jellyfin/system.xml`. **`03-build-state.sh` does not generate this file** — it
preserves whatever the running server has already written. That is deliberate: this file
and `/var/lib/jellyfin` are one artifact split across two restore paths, and they must ship
together or not at all.

The invariant is `IsStartupWizardCompleted` ↔ a populated data directory. `true` against an
empty `/var/lib/jellyfin` is exactly as broken as `false` against a populated one:
Jellyfin's first-start path runs `MigrateActivityLogDb` / `MigrateUserDatabase` against an
empty SQLite database and dies with `SQLite Error 1: 'no such table: ActivityLog'`, which
`Restart=always` turns into a crash loop. The build script must not hold an opinion about
that flag; the server owns it.

For the same reason there is no `<FFmpegPath>` element here. `system.xml` has no such
element, and `encoding.xml` — which does carry `<EncoderPath>` — is rewritten by Jellyfin
with that key dropped. The FFmpeg binary is chosen by `--ffmpeg=` in the systemd override,
above.

`PublishedServerUrl` is the one genuinely per-device value: `http://192.0.2.66:8096` on
cubox-1, `.67` on cubox-2.

`StartupWizardCompleted:false` on the API is correct and intended — the server is up and
the web wizard is the operator's step. The invariant above is about the data directory
being consistent with the flag, not about the flag being `true`.

## VPU Hardware Acceleration

### The driver

The mainline i.MX6 VPU driver is **`coda-vpu`** — V4L2 mem2mem, appearing as `coda_vpu` in
`lsmod`, living in `kernel/drivers/media/platform/chips-media/`. Its OF aliases include
`fsl,imx6q-vpu` and `fsl,imx6dl-vpu`, so it binds the CuBox i4Pro's i.MX6Q.

Do not confuse it with plain **`coda`**, which is the Coda distributed *filesystem*
(`kernel/fs/coda/`) — a different, unrelated module. Naming it loads the wrong thing, or
nothing at all.

`/dev/vpu`, `/dev/v4l2_mem2mem` and `/dev/galcore` **do not exist** on this board and are
not mainline. The VPU surfaces as `/dev/video*`:

| Node | Function |
|---|---|
| `video0` | `coda-jpeg-encoder` |
| `video1` | `coda-jpeg-decoder` |
| `video2` | `coda-video-encoder` |
| `video3` | `coda-video-decoder` |

### Firmware — the VPU does not work without it

`coda` requests an NXP-EULA blob under three names in order, and loads whichever it finds:

```
vpu_fw_imx6q.bin
vpu/vpu_fw_imx6q.bin
v4l-coda960-imx6q.bin
```

It is **not in Debian bookworm** — `firmware-imx` does not exist as a bookworm package, and
the base rootfs is built from `main` only, so `non-free-firmware` is not even enabled. It is
not in mainline linux-firmware either. The fleet vendors it at `configs/firmware/`, wired
through provisioning, `01`'s staging, the worker's verify step and `07`'s upload, with size
guards so a zero-length blob fails the build rather than shipping a VPU-less rootfs.
Provenance, licence and checksums are in `configs/firmware/README.md`.

The same NXP package carries `sdma/sdma-imx6q.bin`, which this kernel requests at
`imx/sdma/sdma-imx6q.bin` — **the two paths differ**, and both are taken from the driver's
own error lines rather than guessed.

### Permissions

`/dev/video*` is `root:video` 660 from devtmpfs. The service reaches it through
`SupplementaryGroups=video` in the systemd override — no `chmod 666`, and no `usermod`
against a rootfs that is read-only anyway.

### Verify — and why the obvious checks are not checks

```bash
# THE authority. These two lines mean the VPU is alive:
dmesg | grep -i coda
#   coda 2040000.vpu: Initialized CODA960.
#   coda 2040000.vpu: Firmware version: 3.1.1

# Corroboration: coda now owns V4L2 nodes (it registers none without firmware).
grep -l coda /sys/class/video4linux/*/name
#   video0  video1  video2  video3
```

Three checks that read green on a box with **no firmware at all**, and must not be used:

- **`ffmpeg -encoders | grep v4l2m2m`** reads a *compile-time table*. It reports what the
  binary was built with, not what the hardware can do.
- **`lsmod | grep coda_vpu`** says the module loaded. Loading is not probing.
- **`ls /dev/video*`** returns the five IPU capture nodes regardless. This board exposes
  `/dev/video4`–`/dev/video8` from the i.MX6 **IPU capture** subsystem — camera input and a
  colour-space scaler, entirely different silicon. Citing them as VPU evidence is exactly
  backwards; the check that separates the two is the `grep -l coda` above, which returns
  **nothing** when the VPU has not probed.

`dmesg` is the only authority, and it needs care in both directions. On a healthy box these
lines are present and **benign**:

```
coda 2040000.vpu: firmware: failed to load vpu_fw_imx6q.bin (-2)
coda 2040000.vpu: Using fallback firmware vpu/vpu_fw_imx6q.bin
```

The first is the driver trying the bare name before the `vpu/`-prefixed one; the second
means "loaded from the second of three candidate paths", not a degraded mode. Grepping
`dmesg` for `failed` finds three hits on a perfectly healthy fleet.

### Codec support

The per-variant codec table is readable straight out of the unstripped module (`coda9_codecs`
in the ELF). For CODA960 it is seven entries:

| Direction | Format | Max |
|---|---|---|
| encode | YU12 → H264 | 1920×1088 |
| encode | YU12 → MPG4 | 1920×1088 |
| encode | YU12 → JPEG | 8192×8192 |
| decode | H264 → YU12 | 1920×1088 |
| decode | MPG2 → YU12 | 1920×1088 |
| decode | MPG4 → YU12 | 1920×1088 |
| decode | JPEG → YU12 | 8192×8192 |

H.264 encode **and** decode at 1080p are supported — which is the whole reason this fleet
exists. Note the ceiling: 1080p sits at 1920×1088, i.e. exactly at the limit, with no
headroom for a stream padded wider.

Do not read the codec table off the `*_ops` symbol names. The coda9-specific entries are all
JPEG (`coda9_jpeg_encode_ops`, `coda9_jpeg_prepare_encode`, …), which looks like "the VPU
only JPEG-encodes". The H.264 encode path is in the **shared** `coda_bit_encode_ops`.

### CMA

The kernel command line carries `cma=256M`, and `dmesg` confirms `cma: Reserved 256 MiB`.
CODA on i.MX6 needs CMA and it has it. **Do not add a second `cma=` parameter** — the kernel
takes the last one, so a duplicate is a silent way to shrink it. The 64M figure that
circulates in older documentation is a floor, not this setting.

**The pool is big enough; contiguity is the constraint.** A second concurrent transcode fails
with ENOMEM on a request of 692 KB while `CmaFree` reads 259 MB — that is fragmentation, not
exhaustion. `cma_alloc` wants a *contiguous* block, and at the moment two transcodes are both
allocating framebuffers there is no free run long enough.

**A reboot does not help, and an earlier revision of this section said it did.** `CmaFree` was
seen at 65872 kB mid-session and read as accumulation, from which "reboot before measuring"
followed. That inference was wrong twice over: the pool was then measured recovering on its
own to **259920 kB before a reboot and 259980 kB after** (99%), and the failure was
**reproduced identically on a freshly booted box** — `CmaFree: 259892 kB`, `rc=[0 244]`,
`frames=858`, `cpu=284.9s`, against a mid-session `rc=0 244` / 858 / 284.5s. The pool is not
leaking and a clean boot is not a different regime; the peak concurrent demand is simply more
contiguous memory than the pool can serve at one instant, and it is transient — `CmaFree`
returned to 259028 kB by the end of the failing run itself. A larger `cma=` does not fix this
and is not the fix to reach for. See Test 4.

**What the ceiling actually is, measured on a clean boot.** It is narrower than "a second
stream fails", and the distinction matters when planning:

| Concurrent load | VPU contexts | Result |
|---|---|---|
| 2× VPU decode only | 2 | both complete, **1.53×** realtime combined, 5.4s CPU |
| 2× (software decode + VPU encode 720p) | 2 | both complete, **0.62×** combined, 372.3s CPU |
| 2× full transcode (VPU decode + scale + VPU encode) | 4 | **one dies at setup**, `rc=[0 244]` |

So two concurrent VPU *sessions* coexist — a decode-only pair and an encode-only pair were
both measured clean. What does not fit is two *transcodes*, because each one holds a decoder
**and** an encoder context at 1080p-in/720p-out at the same time. For capacity planning the
operational rule is therefore **one transcode per box**, which is also what the CPU path
gives you independently: 2× software transcode ran to the 200s cap with **702 of 1500 frames**
done, i.e. both would have needed ~370s. One box carries one transcode either way; the VPU
fails it at setup, and the CPU fails it by being slow rather than by refusing — 0.35× realtime
on the VPU against **0.16×** on software, so ~2.9× short of playback on the VPU and ~6.2× short
on the CPU.

## Jellyfin Web UI Setup

1. Open `http://192.0.2.66:8096` from a browser
2. Complete the initial setup wizard
3. Add libraries. Both boxes are configured to scan the **whole** recordings tree for both
   movies and series — that is an operator choice, not a fleet constraint. Path:
   `/mnt/recordings`
4. Transcoding settings (Dashboard → Playback → Transcoding):
   - Hardware acceleration: **Video4Linux2 (V4L2)**, whose config value is `v4l2m2m`.
     There is no VAAPI on this board — VAAPI is Intel-specific, and the i.MX6 VPU is a V4L2
     mem2mem device.
   - Enable hardware decoding: ON; Enable hardware encoding: ON
   - **Do not set the FFmpeg path here.** The systemd override pins it with `--ffmpeg=`,
     and a value entered in the UI lands in `encoding.xml`, which Jellyfin rewrites with
     that key dropped.

## Verification Tests

These are the manual equivalents of `./scripts/05-verify-boot.sh`, which is the supported
gate and exits non-zero on failure.

### Test 1: Service running, as the right user

```bash
ssh cubox-1 'systemctl is-active jellyfin; systemctl show -p MainPID --value jellyfin'
ssh cubox-1 'ps -o user= -p $(systemctl show -p MainPID --value jellyfin)'
# active, and the user must be `jellyfin` -- not root
```

`is-active`, not `is-enabled`: an enabled unit that fails on every boot reports `enabled`.

### Test 2: Jellyfin is using the VPU FFmpeg build

```bash
ssh cubox-1 'tr "\0" " " < /proc/$(systemctl show -p MainPID --value jellyfin)/cmdline'
# ... --ffmpeg=/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg
```

Read the **process command line**, not `system.xml`. There is no FFmpeg key in
`system.xml`, and the one in `encoding.xml` gets rewritten away.

### Test 3: A real hardware transcode

```bash
ssh cubox-1 '
  /usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg -hide_banner -nostdin \
    -c:v h264_v4l2m2m -ss 600 -t 15 -i /mnt/recordings/<some>.ts \
    -map 0:v:0 -c:v h264_v4l2m2m -b:v 3000k -s 1280x720 -an -f null - 2>&1 |
  tr "\r" "\n" | grep -E "^frame=|^Error|decode failed"
'
```

Then confirm the kernel agreed:

```bash
ssh cubox-1 'dmesg | tail -20'
```

**Measured on cubox-1 (2026-09-22)**, 1080p25 h264 High broadcast source:

| Path | Result |
|---|---|
| VPU decode (no encoder) | 38 fps, 1.52× realtime, 0 errors |
| software decode (control, same file) | 31 fps, 1.23× realtime |
| **VPU decode + VPU encode to 720p** | **0.35× realtime** — see below |

**Decode is fast; the full transcode is not.** Decoding alone runs at 1.52× realtime, but a
complete 1080p → 720p transcode — VPU decode *and* VPU encode, which is what a real playback
session does — runs at **0.35× realtime** and consumes **278 s of CPU for 30 s of content**
(320% of one core, 80% of all four). Measured 2026-09-22, `-ss 600 -t 30`, 1080p25 h264 High
broadcast source:

| Path | wall | realtime | frames | CPU | CPU (of 4 cores) |
|---|---|---|---|---|---|
| VPU decode + VPU encode 720p ×1 | 86.9 s | **0.35×** | 858 | 278.3 s | 80% |
| libx264 (default preset) 720p ×1 | 184.9 s | 0.16× | 750 | 679.7 s | 92% |

So the VPU is roughly **2× faster than software x264** on this source — a real gain, and the
reason the fleet exists — but 0.35× realtime still means **one transcode cannot keep up with
playback**. Direct play, which is what most clients do, is unaffected by any of this.

Two things this table is *not*. It is not a claim about Jellyfin's own presets: `libx264`'s
**default** preset is the CPU's slow end, and a faster preset would narrow the gap, so treat
2× as a loose figure rather than a headline. And it is not a concurrency measurement — see
Test 4, which is where this gets worse.

#### Where the 0.35× goes — and it is not the encoder

Decomposing the same 30 s segment into single-stream runs (video only, `-an`, 200 s cap).
**The surprise is that rescaling to 720p is what costs, not the H.264 encode.**

These rows are **video-only and are not comparable with the tables above**, which map an
audio track as well (a real playback session transcodes both). The audio path is cheap but it
changes both the frame count and the realtime figure — hence 750 frames here against 858 in
Test 4's matrix for the same 30 s. Compare numbers *within* a table, not across.

| Variant | wall | realtime | CPU (user+sys) |
|---|---|---|---|
| VPU decode only | 19.8 s | **1.52×** | **2.4 s** |
| VPU decode + VPU encode, **no scale** (1080p out) | **46.0 s** | **0.65×** | **20.3 s** |
| VPU decode + VPU encode, 720p out | 75.1 s | 0.40× | **233.5 s** |
| VPU decode + VPU encode, 720p out, no `-b:v` | 75.5 s | 0.40× | 233.5 s |
| VPU decode + libx264 `veryfast` 720p | 116.9 s | 0.26× | 429.7 s |
| software decode + libx264 `veryfast` 720p | 96.9 s | 0.31× | 369.2 s |

Read the middle two rows together. Keeping the resolution costs **46 s wall and 20 s of CPU**;
downscaling to 720p costs **75 s wall and 233 s of CPU** — a **10× increase in CPU for a 1.6×
increase in wall time**. Decoding is nearly free (2.4 s of CPU for 750 frames, which is the
hardware decoder doing its job), so essentially all of that 233 s is spent *outside* the VPU.

**The mechanism is not isolated, and it should be before anyone acts on it.** The consistent
reading is that a resolution change breaks the encoder's direct buffer path and forces ffmpeg
through a software scale and an extra frame copy — but that was not measured, and it is worth
measuring because the implication is significant: **a bitrate-only transcode at source
resolution is roughly 1.6× faster and an order of magnitude cheaper in CPU than one that
downscales.** Since the VPU's ceiling is 1920×1088, a client that needs *bandwidth* reduced
rather than resolution changed is served far better by this box than a client that needs
720p.

Note also what the last two rows say: **VPU decode + libx264 is *slower* than software decode
+ libx264** (0.26× vs 0.31×) despite VPU decode being nearly free. The decode time does not
seem to overlap with the encode — VPU dec + x264 ≈ x264 alone + the full 19.8 s decode. Do not
assume that pairing the VPU decoder with a software encoder is a win on this board; measured
here, it is the opposite.

`-b:v 3000k` makes **no measurable difference** (rows 3 and 4 are identical to within noise),
so the bitrate target is not what makes a transcode expensive.

**Caveat — the recordings are not uniformly decodable by the VPU.** TVHeadend recordings
begin mid-GOP with no SPS/PPS at the head. The `coda` decoder issues `SEQ_INIT` once and
never retries, so where the software decoder recovers, the VPU does not:

- starting at the head of a recording that begins mid-GOP: **hangs**, zero frames in 60 s,
  zero `decode failed` messages — it is silent, not noisy;
- `-ss 300`: 34 `decode failed`, zero frames;
- `-ss 600`: rc=0, 375 frames, 0 `decode failed`.

So the failure is **seek-position dependent, not bitstream dependent** — the same file
decodes cleanly from one offset and not from another. When the VPU does fail, the dmesg
signature is `Invalid H264 profile: 0`, `Invalid H264 level: 0`,
`Unknown H264 Profile: 0`, `CODA_COMMAND_SEQ_INIT failed, error code = 0x80000000`.

This is why Jellyfin falls back to software decoding for some titles, and it is a property
of the *recordings*, not of the build.

### Test 4: Concurrent streams — the answer is one

**The fleet cannot run two VPU transcodes at once. The second one fails outright**, and it
fails at session setup rather than by running slowly.

Measured on cubox-1 (2026-09-22), 1080p25 h264 High → 720p 3000k, `-ss 600 -t 30`, 200 s cap
per stream:

| Cell | wall | realtime | frames | CPU | rc |
|---|---|---|---|---|---|
| VPU ×1 | 86.9 s | **0.35×** | 858 | 278.3 s | 0 |
| VPU ×2 | 89.7 s | — | 858 total | 284.5 s | **`0 244`** |
| libx264 ×1 | 184.9 s | **0.16×** | 750 | 679.7 s | 0 |
| libx264 ×2 | 200.1 s (cap) | — | 702 total | — | **`137 137`** |

Read the `rc` column, not the aggregate realtime. In **VPU ×2**, stream 1 died within about
4 s of CPU time while stream 0 completed all 858 frames at the *same* 0.339× speed it
achieves alone — so there is no CPU contention at all. The second session fails at setup:

```
[h264_v4l2m2m @ 0xe11e90] VIDIOC_STREAMON failed on capture context
Error encoding a frame: Cannot allocate memory
Task finished with error code: -12 (Cannot allocate memory)
```

dmesg pins it on the **CMA pool**, not on the VPU being busy:

```
cma: cma_alloc: reserved: alloc failed, req-size: 173 pages, ret: -12
coda 2040000.vpu: dma alloc of size 708608 failed
coda 2040000.vpu: Failed to allocate fb0 buffer of size 1382400
coda 2040000.vpu: failed to allocate framebuffers
```

A 692 KB allocation failing while `/proc/meminfo` reports **`CmaFree: 259892 kB`** is
fragmentation, not exhaustion — the contiguous block it wants is not available at that
instant. CODA960 allocates its framebuffers from the CMA pool (`cma=256M` on the cmdline,
`CmaTotal: 262144 kB`).

The numbers above were re-taken on a **freshly booted** box (`CmaFree: 259892 kB` at start)
and came out identical — `rc=[0 244]`, 858 frames, 284.9 s CPU against the mid-session
284.5 s. So this is not cumulative wear and **a reboot does not clear it**; see the CMA
section above, which retracts an earlier "reboot before measuring" claim.

**libx264 ×2 is worse, and in a different way**: both streams hit the 200 s cap
(`rc=137 137`, SIGKILL from `timeout`) without either finishing. Software transcoding has no
"second session fails" cliff — it just gets slower until nothing completes. So the ×2
software cell has **no valid realtime figure**; its `cpu=` column reads `0.0s` precisely
because the subshell was killed before bash's `time` could print. Do not quote a number
from that row.

**What this means in practice.** One 1080p→720p transcode per CuBox, and even that at 0.35×
realtime — it will not keep up with playback, so a client that needs a transcode will buffer.
Direct play is unaffected. Plan the fleet for direct play; treat transcoding as a
best-effort fallback for one client at a time, not a capacity you can count.

The bound is tighter than "two streams fail", and it is worth knowing which half breaks. Two
concurrent VPU **decode-only** sessions ran clean (1.53× combined, 5.4 s CPU), and two
concurrent **software-decode + VPU-encode** sessions ran clean (0.62× combined). It is the two
full transcodes that break, because each holds a decoder *and* an encoder context at
1080p-in/720p-out at once — four VPU contexts, not two. The ×2 software cell fails
independently and for the opposite reason: 702 of 1500 frames in the 200 s cap, so both would
have needed ~370 s. One box carries one transcode whichever path it takes.

#### Measuring this again — read before writing a harness

**The harness that produced every earlier capacity number on this project was broken, and
its numbers were reading only a header.** It ended:

```bash
{ time {
    ...
    exit $rc                 # <-- terminates the WHOLE harness
} ; } 2>/tmp/vpu-time.$
echo "STREAMS=$STREAMS ENCODER=$VENC REAL=${REAL}s ..."   # never reached
```

`{ ...; }` with only a redirection is a **group, not a subshell**, so `exit` there exits the
enclosing script. The result line never printed, and every cell appeared to have exactly
three lines (`cat -A` confirmed it). If a harness's output line is missing, check for an
`exit` inside a group before suspecting the truncation.

Three more constraints, all of which cost time here:

- **`/usr/bin/time` does not exist** in this rootfs. Use bash's `time` **keyword** wrapped
  around a single ffmpeg in its own subshell, with `TIMEFORMAT` — it goes through `wait4`
  rusage and includes the ffmpeg grandchild behind `timeout`. **Do not use bash's `times`
  builtin** for this: on this box it returns `0m0.000s 0m0.000s` for children even after
  reaping a known CPU hog.
- **Wrap every stream in `timeout -s KILL`.** A VPU decode hang (item 49) is silent and
  blocks forever; `timeout` returns 124 on timeout and 137 on SIGKILL, and a 137 tells you
  the run was cut short rather than finished.
- **Write per-stream logs to files on the box**, then read them back. Do not pipe ffmpeg's
  output over ssh into `tail`/`tr`: `tail` waits for EOF, and if the remote `timeout` fires
  while ffmpeg has already exited, EOF never comes and you get **no output at all**. Count
  frames from the log with `tr '\r' '\n' | sed -n 's/^frame=[ ]*\([0-9]*\).*/\1/p' | sort -n
  | tail -1` — ffmpeg writes progress with `\r`, so a plain `grep` sees one long line.

Note that `/tmp` on this fleet is **tmpfs** (docs/08-forensic-lessons.md item 24), so any harness parked there
is gone at the next reboot. Put it in the repo if it is meant to be re-runnable.

### Test 5: The real library — 0.30× live, and 1.36× if the video is not touched

Everything in Test 3 and Test 4 above was measured on a **synthetic progressive 1080p25**
source. The library is not that, and the difference turns out to be the whole story.

Measured on cubox-1 (2026-09-22) by lifting Jellyfin's exact command line out of
`/var/log/jellyfin/FFmpeg.Transcode-*.log` and running it against the real recording
(`-ss 324 -t 30`), then removing one element at a time:

| Variant | realtime | wall | CPU-seconds |
|---|---|---|---|
| **exactly what Jellyfin ran** | **0.30×** | 100.0 s | **348** |
| minus `yadif` | **0.73×** | 41.1 s | **146** |
| minus `scale` | 0.30× | 98.6 s | 345 |
| minus both | 0.72× | 41.4 s | 146 |
| VPU decode, full filters | — (0 frames) | 150 s cap | — |
| VPU decode, no yadif/scale | — (0 frames) | 150 s cap | — |
| **video `copy` + AAC only** | **1.36×** | 22.0 s | **24** |

The first row is the control and it holds: it produced `speed=0.303x` against the live
server's own logged `speed=0.304x`.

**The deinterlace is 58% of the cost** — 202 of those 348 CPU-seconds — and it is present on
*every* playback, because **the entire library is 1080i**. `ffprobe` reports
`field_order=tt` (top-field-first) on the movie and on the series episodes alike; this is DVB
1080i25 h264 Main L4.0, and Jellyfin therefore inserts `yadif` every time.

**The `scale` filter costs nothing here.** Jellyfin builds
`scale=trunc(min(max(iw\,ih*a)\,min(1920\,1080*a))/64)*64:trunc(min(max(iw/a\,ih)\,min(1920/a\,1080))/2)*2`,
which evaluates to 1920×1080 for a 1920×1080 source — a no-op that is spelled like a resize.
It is worth evaluating a filter chain before costing it. (Test 4's rescale finding is about an
*actual* 720p downscale, which is a different thing.)

**VPU decode cannot help.** Both VPU-decode variants produced zero frames before being killed
at the cap — the silent decoder hang documented in Test 3's caveat, reproducing on live
library content.

**So the fleet's problem is not that the transcode is slow — it is that the transcode happens
at all.** Copying the video and transcoding only the mp2 audio runs at 1.36× on 24
CPU-seconds, a 15× reduction in CPU, with the box otherwise idle. Jellyfin does not choose
that path because the video would need deinterlacing; `InterlacedVideoNotSupported` is a real
member of its `TranscodeReason` enum, and `-codec:v:0 copy` has never once appeared in this
box's logs.

The practical consequences:

- **Live transcode of these recordings is not achievable on a CuBox by tuning.** The cheapest
  useful variant is 0.73× — still below realtime, and it is the one with the deinterlacing
  removed. `DeinterlaceMethod` is already the cheap single-rate yadif, the scale is free, and
  VPU decode hangs.
- **Direct play is cheap and fast**, and that is what these boxes are good at.
- **Every seek restarts the transcode from zero.** Jellyfin's log shows three ffmpeg spawns
  for a watch that lasted ten seconds — 15:21:54, 15:23:24, 15:30:48, stopping at 5:34. This
  is why seeking feels catastrophic rather than merely slow.
- **The browser is the worst client for this library**, because it cannot deinterlace either —
  so Jellyfin is forced to do it. A client that deinterlaces itself (Jellyfin Media Player,
  Kodi, most TV boxes) lets the box direct-stream instead.

Re-derive all of it with `scripts/09-vpu-bench.sh --deint`. Full analysis in docs/08-forensic-lessons.md item 41.

### Test 6: Cross-device verification

```bash
ssh cubox-1 'md5sum /usr/bin/jellyfin'
ssh cubox-2 'md5sum /usr/bin/jellyfin'
# Identical -- shared read-only rootfs

ssh cubox-1 'hostname; cat /etc/hostname'
ssh cubox-2 'hostname; cat /etc/hostname'
# cubox-1 / cubox-2 -- per-device, from the state export

ssh cubox-1 'grep -c address /etc/network/interfaces'
# 0 -- eth0 has no stanza on either box (see Per-Device Configuration)
```

## Troubleshooting

### Jellyfin won't start: "Data directory on NFS"

Symptom, in `journalctl -u jellyfin`:

```
The Data folder (/var/lib/jellyfin) is on a network file system (NFS).
This is unsupported.
```

The shared rootfs's `/etc/fstab` already mounts tmpfs there, so if this appears the mount
is missing rather than the entry:

```bash
ssh cubox-1 'findmnt /var/lib/jellyfin'
# expect: tmpfs ... rw,nosuid,nodev,size=524288k

ssh cubox-1 'systemctl status var-lib-jellyfin.mount'
```

Do **not** "fix" this with `RequiresMountsFor=` in the systemd override. The fstab entry
is sufficient, and the override is delivered by the state export — so a change there lands
on disk *after* systemd has already read the unit, and needs a `daemon-reload` before it
means anything.

### `h264_v4l2m2m` not in FFmpeg — or FFmpeg not running at all

**These are two different faults, and telling them apart is the whole job.** The natural
check collapses them, which is how this cost a session:

```bash
ssh cubox-1 '/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg -encoders 2>&1 | grep v4l2m2m'
```

If that returns **nothing**, do not conclude the build lacks the encoder. Re-run it without
discarding stderr:

```bash
ssh cubox-1 '/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg -encoders 2>&1 | head -3'
```

- `error while loading shared libraries: libavdevice.so.61: cannot open shared object file`
  → the build is **fine** and the loader cannot find its libraries. Confirm with
  `readelf -d /usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg | grep -i rpath` — the path must be
  `/usr/lib/jellyfin-ffmpeg-v4l2/lib`, put there by
  `--extra-ldflags="-Wl,-rpath,..."`. An `/etc/ld.so.conf.d/` entry **cannot** work here:
  `/etc` is a tmpfs seeded from a cpio archive generated *before* FFmpeg installs, so the
  entry would exist in the build chroot and vanish at the next boot — the build would pass
  and the running box would fail.
- `V..... h264_v4l2m2m  V4L2 mem2mem H.264 encoder wrapper` → the encoder is present, and
  the fault is configuration. Go to the next section.

Before rebuilding on suspicion, read the build's own artifacts: `ffbuild/config.mak` should
say `CONFIG_V4L2_M2M=yes` and `config.h` should carry
`CONFIG_H264_V4L2M2M_ENCODER=yes`. The build script exits before deleting its source tree,
so a failed step leaves those files in place to be interrogated. One `grep` there is
cheaper than a rebuild.

### Transcoding still uses CPU

Four different faults, in the order worth checking:

```bash
# 1. Is Jellyfin pointed at the VPU build?
ssh cubox-1 'tr "\0" " " < /proc/$(systemctl show -p MainPID --value jellyfin)/cmdline'
#    must contain --ffmpeg=/usr/lib/jellyfin-ffmpeg-v4l2/bin/ffmpeg
#    NOT the stock /usr/lib/jellyfin-ffmpeg/ffmpeg, which lacks --enable-v4l2-m2m
```

The check that does **not** work here is `grep -i ffmpeg /etc/jellyfin/system.xml`. There
is no FFmpeg key in `system.xml`, and the one in `encoding.xml` is dropped when Jellyfin
rewrites that file.

```bash
# 2. Is the VPU alive? A compile-time encoder table is not evidence.
ssh cubox-1 'dmesg | grep -i coda | grep -E "Initialized CODA960|Firmware version"'

# 3. Does the source use a codec the VPU has at all?
#    The codec table covers H.264, MPEG-2, MPEG-4 and JPEG. HEVC and AV1 always
#    fall back to software, whatever the dashboard is set to.

# 4. Did the decoder fail on seek position? (see Test 3's caveat)
ssh cubox-1 'dmesg | grep -iE "Invalid H264|SEQ_INIT failed"'
```

### Both CuBoxes show the same library but different state

Expected. The rootfs is shared and read-only; the library database, `system.xml` and
`encoding.xml` live in the per-device state export and are restored at boot. Two boxes
scanning the same library path is the intended configuration. Do not try to de-duplicate
the databases, and do not point them at a shared NFS data directory — Jellyfin refuses it.

### The box boots but the root is read-only

If `findmnt /` shows `nfs` with **no** tmpfs over `/etc`, the seed archive failed to
extract and the boot hook deliberately fell back rather than moving an empty tree over the
root. The box is usable in that state, but nothing persists and the cpufreq mask comes only
from the image copy. See `05-troubleshooting.md`.
