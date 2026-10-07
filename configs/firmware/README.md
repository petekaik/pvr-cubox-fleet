# Vendor firmware — i.MX6 CuBox i4Pro

These binary blobs are installed into the shared rootfs at
`/usr/lib/firmware/` by `configs/rootfs/provision-rootfs.sh`. They are
**vendored into the repo on purpose**, rather than fetched during the build:

- the build stays deterministic and works with no network access to nxp.com;
- the exact bytes are recorded here by checksum, so a rebuild is reproducible;
- NXP's download URL is not versioned for us — `firmware-imx-8.24` and later
  return `404` on the only open path, so a build-time fetch would break the
  day NXP prunes 8.23.

Nothing in Debian provides these. `firmware-imx` **does not exist as a Debian
package** — there is only an unfulfilled ITP (Debian bug #1035055) — and
`scripts/01-build-rootfs.sh` debootstraps from `main` only, with no
`non-free-firmware` component enabled. They are not in mainline
`linux-firmware` either; the VPU blob is Chips & Media proprietary, shipped by
NXP under the NXP Software License.

## Provenance

| | |
|---|---|
| Package | `firmware-imx-8.23.bin` |
| URL | `https://www.nxp.com/lgfiles/NMG/MAD/YOCTO/firmware-imx-8.23.bin` |
| Retrieved | 2026-09-19 |
| Size | 1,836,091 bytes (self-extracting POSIX shell archive) |
| Extraction | `sh firmware-imx-8.23.bin --auto-accept` → `firmware-imx-8.23/` |
| License | `LA_OPT_NXP_Software_License v53` — see `COPYING` in this directory |
| Owner | VPU: Chips & Media, Inc. (proprietary). Origin: NXP (proprietary) |

That URL path is **open** — it needs no NXP login and no EULA click-through.
The `--auto-accept` flag is NXP's own documented mechanism for unattended
extraction. Newer versions (`8.24`+) are not present on it; `8.23` is the
newest that resolves.

## Files, and why each path is what it is

| File | Installed to | Requested by |
|---|---|---|
| `vpu/vpu_fw_imx6q.bin` | `/usr/lib/firmware/vpu/vpu_fw_imx6q.bin` | `coda` (CODA960 VPU) |
| `imx/sdma/sdma-imx6q.bin` | `/usr/lib/firmware/imx/sdma/sdma-imx6q.bin` | `imx-sdma` |

```
b5aef13ff5c9ec0b65c742dd2447f4115cd45b3f66d0afa1b3e9de3240eea311  vpu/vpu_fw_imx6q.bin      253952 B
8295b3a4e1aa7b41cabca166da2357848fd172203893e94ecb84fe42143f495e  imx/sdma/sdma-imx6q.bin     2970 B
```

**The two destination paths are not the same shape as the source package.**
NXP ships SDMA at `firmware/sdma/sdma-imx6q.bin`, but this kernel asks for
`imx/sdma/sdma-imx6q.bin` — measured from `dmesg`, not assumed:

```
coda 2040000.vpu: firmware: failed to load vpu_fw_imx6q.bin (-2)
coda 2040000.vpu: firmware: failed to load vpu/vpu_fw_imx6q.bin (-2)
coda 2040000.vpu: firmware: failed to load v4l-coda960-imx6q.bin (-2)
imx-sdma 20ec000.dma-controller: firmware: failed to load imx/sdma/sdma-imx6q.bin (-2)
```

So the directory layout here mirrors the **kernel's** expectations, and
provisioning copies it verbatim. The driver accepts any one of the three VPU
names above, so if NXP ever renames it, either of the other two works.

## Verifying it actually took effect

`dmesg` is the only authority. Everything else that looks like a VPU check
passes on a box with no firmware — see docs/08-forensic-lessons.md item 35.

```
dmesg | grep -i coda                # want: "Initialized CODA960" + "Firmware version: 3.1.1"
dmesg | grep -i sdma                # want: no "failed to load"
grep -l coda /sys/class/video4linux/*/name   # coda must own a video node
```

Do **not** verify with `ffmpeg -encoders | grep v4l2m2m`: that reads a
compile-time table and prints `h264_v4l2m2m` whether or not the hardware can
do anything.

## Updating

Replace the files in place and update the checksums above. Nothing else
changes — provisioning copies whatever is here. The version that matters is
the one in the *driver's* success line, not the package name; 8.23 ships VPU
firmware `3.1.1 r570363`, which is the same firmware version NXP has shipped
since the 3.10.17 BSP.
