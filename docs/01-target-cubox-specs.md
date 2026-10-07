# CuBox i4Pro Hardware Reference

**Source:** SolidRun official specs (https://www.solid-run.com/)
**Date compiled:** 2026-09-17

## CuBox i4Pro Specifications

| Spec | Value |
|------|-------|
| SoC | NXP i.MX6 Quad (i.MX6Q) |
| CPU | ARM Cortex-A9 × 4 @ 1 GHz |
| GPU | Vivante GC2000 (OpenGL ES 3.0, OpenCL 1.2, OpenVG 1.1) |
| VPU | i.MX6 VPU (multi-standard video codec) |
| Codecs (VPU) | H.264 BP/MP/HP up to 1080p60 decode + 1080p30 encode |
| RAM | 2 GB DDR3 |
| Storage | MicroSD slot (up to 64GB; minimum 8MB needed for uBoot) |
| Network | 10/100/1000 Mbps Ethernet |
| USB | 1× USB 2.0 (Host), 1× MicroUSB (Serial debug) |
| Power | 5V/2A DC barrel |
| Form factor | 5.5 × 5.5 × 5.5 cm |
| Cooling | Fanless (passive heatsink) |
| LED | Status LED (top) |

## Critical Hardware Notes for Claude

1. **uBoot on MicroSD is mandatory.** CuBox does not have on-board boot media. If MicroSD is missing, device will not boot.

2. **i.MX6 VPU driver** is `imx_vpu` (or `vpu5` in newer kernels). Loads from `/dev/vpu`. For V4L2 mem2mem interface: `/dev/v4l2_mem2mem`.

3. **Kernel choice:** Debian provides `linux-image-armmp` package which targets ARMv7 multi-platform including i.MX6 boards.

4. **DTB file:** Look for `imx6q-cubox-i.dtb` (or similar variants).

5. **Serial console:** MicroUSB port provides UART at 115200 baud. Use `screen /dev/tty.usbserial-* 115200` from Mac with USB-TTL adapter.

6. **macvlan caveat:** Some i.MX6 Ethernet drivers don't support promiscuous mode well. Fall back to `ipvlan` if macvlan fails.

7. **Bootloader:** SolidRun provides prebuilt SPL + u-boot.img binaries on GitHub. Source: https://github.com/SolidRun/u-boot (v2024.01-cubox-i branch).

## Why CuBox Over Celeron for Transcoding

| Metric | Celeron J1900 | CuBox i4Pro |
|--------|---------------|-------------|
| H.264 HW encoder | ❌ (no QSV/SW-only) | ✅ (VPU) |
| 1080p H.264 encode | ~25-30 fps (80% CPU) | ~60 fps (5-10% CPU) |
| 1080p H.264 decode | ~30 fps software | ~120 fps VPU |
| Power consumption | ~10W | ~3W |
| Noise | Fan | Fanless |
| Concurrent streams | 1 | 2-3 |

## Power and Thermal

- Max draw: 5V × 2A = 10W theoretical (typical: 3-5W)
- No thermal throttling in normal operation
- Suitable for 24/7 operation

## References

- https://www.solid-run.com/nxp-family/cubox-i/
- https://developer.solid-run.com/knowledge-base/cubox-i-quick-start-guide/
- https://github.com/SolidRun/u-boot
- https://www.nxp.com/products/processors-and-microcontrollers/arm-processors/i-mx-applications-processors/i-mx-6-processors:IMX6X

## Required for Boot

1. MicroSD card (32MB minimum, FAT32)
2. SPL (Secondary Program Loader)
3. u-boot.img (main bootloader)
4. boot.scr (compiled uBoot script for network boot)
5. Network connection to DHCP/TFTP/HTTP server
6. 5V DC power supply (barrel, center-positive)

## Recovering from Bad Flash

If SD card has bad uBoot:
1. Power off CuBox
2. Remove SD card
3. Mount SD card on Mac (or any Linux PC)
4. Re-flash with known-good SPL + u-boot.img (see Phase 4)
5. Or overwrite with `dd if=/dev/zero of=/dev/diskN bs=1024 count=1024` to wipe first MB
6. Re-flash
