# AW3225QF Refresh Rate on Linux

2026-11-13

The refresh rates KDE shows for the Alienware AW3225QF are correct. The panel runs at 240 Hz on both DisplayPort and HDMI. The odd-looking numbers (239.99 Hz, 119.88 Hz) come from the monitor's EDID and from how the NVIDIA driver lists modes, not from a fault. The monitor's own on-screen refresh counter is the one thing that is actually inaccurate.

## Setup

| Component | Version |
| --- | --- |
| Monitor | Dell Alienware AW3225QF, firmware 65.7 (per DDC/CI) |
| GPU | NVIDIA GeForce RTX 5090 |
| Driver | NVIDIA open kernel module 620.70.06 |
| Kernel | 7.3.4-1-cachyos |
| Desktop | KDE Plasma 6.8.2, KWin 6.8.2, Wayland |
| Connections tested | DisplayPort 1.4 (DP-4) and HDMI 2.1 (HDMI-A-2) |

Both connections need Display Stream Compression (DSC) for 4K at 240 Hz. DP 1.4 tops out at 25.92 Gbit/s and HDMI 2.1 at 48 Gbit/s. Uncompressed 4K 240 Hz at 10 bits per channel needs about 70 Gbit/s.

## What KDE shows and where each number comes from

The monitor sends a different EDID on each port, and each port defines its own 4K 240 Hz timing. KDE prints the exact rate of that timing to two decimals. Windows and the monitor's OSD round to a whole number, so you never see this difference there.

| Port | 4K 240 Hz timing in EDID | Exact rate | KDE shows |
| --- | --- | --- | --- |
| DisplayPort | 2331.75 MHz pixel clock, 4000 × 2429 total | 239.9907 Hz | 239.99 Hz |
| HDMI 2.1 | 2427.96 MHz pixel clock, 4224 × 2395 total | 240.0005 Hz | 240.00 Hz |

Both are real 240 Hz modes. A vsynced test loop (vkcube in FIFO mode, 4800 frames) ran at 240.1 Hz on DisplayPort and 239.95 Hz on HDMI. The panel is not running slower on DisplayPort.

The full list KDE offers at 3840 × 2160 is the same on both ports apart from the top entry: 240 Hz, 119.88, 60.00, 59.94, 50.00, 29.97, 25.00 and 23.98 Hz.

## Why 120 Hz shows as 119.88 Hz

The EDID on both ports lists CTA-861 video code 118, which is 3840 × 2160 at exactly 120.000 Hz with a 1188 MHz pixel clock. The CTA standard allows every such mode to also run at 1000/1001 of its rate, which gives 119.88 Hz at 1186.81 MHz. The NVIDIA driver exposes only the 1000/1001 variant and drops the exact one. The kernel mode list contains 1186810 kHz and no 1188000 kHz entry.

The same rule explains the rest of the list:

- 60.00 Hz survives only because the monitor's preferred detailed timing happens to be 594 MHz at exactly 60.000 Hz. The 59.94 Hz next to it is the 1000/1001 variant of CTA code 97.
- 30 Hz and 24 Hz appear only as 29.97 and 23.98 Hz. No detailed timing duplicates them.
- 50 Hz and 25 Hz have no 1000/1001 variant in the standard, so they appear as 50.00 and 25.00.

This is driver behaviour, not KDE. KDE lists whatever the kernel driver reports. The practical effect is a 0.1 % mismatch if you run 120 fps content at the 119.88 Hz mode: about one dropped or repeated frame every 8 seconds. At 240 Hz nothing is affected.

## The monitor's own refresh counter is wrong in DSC modes

The monitor reports its measured vertical frequency over DDC/CI (VCP code 0xAE). This is the same value the OSD's Display Info page shows. It is exact without DSC and drifts by up to 2 % with DSC. Do not use the OSD number to judge whether a mode is working.

| Mode set in KDE | DSC needed | Monitor reports | Error |
| --- | --- | --- | --- |
| 3840 × 2160 @ 59.99 Hz (DP) | No | 59.99 Hz | 0 % |
| 1920 × 1080 @ 240.00 Hz (DP) | No | 240.6 Hz | +0.25 % |
| 2560 × 1440 @ 239.97 Hz (DP) | Yes | 239.1 Hz | −0.4 % |
| 3840 × 2160 @ 119.88 Hz (DP) | Yes | 121.2 Hz | +1.1 % |
| 3840 × 2160 @ 239.99 Hz (DP) | Yes | 235.24 Hz | −2.0 % |
| 3840 × 2160 @ 240.00 Hz (HDMI) | Yes | 238.58 Hz | −0.6 % |

The reported value does not change with adaptive sync on or off, and it stays fixed to the second decimal across repeated reads, so it is not a live frame-rate readout. Meanwhile the compositor's actual flip rate, measured independently, stayed at 240 Hz in the 4K 240 Hz modes.

## What did not work

- **KDE custom modes.** Plasma 6.8 can add a custom mode with `kscreen-doctor output.DP-4.addCustomMode.3840.2160.120000.reduced`. KDE generates a CVT timing (1097.25 MHz, 4000 × 2287, which rounds to 119.94 Hz rather than 120.00). Switching to it fails with `applying config failed! The driver rejected the output configuration`. The full-blanking variant fails the same way. The NVIDIA driver only accepts timings that exist in the EDID.
- **Kernel `video=` parameter.** Not tested here. It also builds a CVT timing, so the same rejection is expected.
- **EDID override via `drm.edid_firmware`.** Not tested here. The NVIDIA driver parses the EDID itself and is widely reported to ignore the kernel override.
- **Switching cable.** HDMI 2.1 changes the top entry from 239.99 to 240.00 Hz because that port's EDID has a different timing. The 119.88 Hz entry stays.

There is currently no way on NVIDIA Wayland to get an exact 120.00 Hz mode from this monitor. If exact 120 Hz matters, the untested options are a monitor firmware that adds a 120 Hz detailed timing, or an AMD or Intel GPU, where the kernel's EDID override is honoured.

## How to check this yourself

The tools are `kscreen-doctor` (part of Plasma), `modetest` (package `libdrm`), `edid-decode` (package `edid-decode`), `ddcutil` and `vkcube` (package `vulkan-tools`).

See what KDE thinks the current mode is:

```
kscreen-doctor -o
```

See the exact timings the NVIDIA driver exposes, including pixel clock and total pixels:

```
modetest -M nvidia-drm -c | grep 3840x2160
```

See what the monitor's EDID actually contains (replace the connector name with yours):

```
edid-decode /sys/class/drm/card2-DP-4/edid | grep -iE '3840x2160|VIC 118'
```

Read the monitor's own refresh counter, the same value the OSD shows:

```
ddcutil getvcp 0xae
```

Measure the real flip rate from the compositor side. Run it once with a small frame count to learn the startup overhead, then with a large count. Frames divided by (elapsed time minus overhead) is the refresh rate:

```
time vkcube --wsi wayland --present_mode 2 --c 4800
```

If you want to try the custom mode anyway, add it, switch, and remove it afterwards:

```
kscreen-doctor output.DP-4.addCustomMode.3840.2160.120000.reduced
kscreen-doctor output.DP-4.mode.3840x2160@120
kscreen-doctor output.DP-4.removeCustomMode.0
```
