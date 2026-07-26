# MT7927 Bluetooth firmware (and the 2-minute boot it caused)

**Hardware:** ASUS ROG Strix X870-F (onboard MediaTek MT7927 WiFi 7 / MT6639
Bluetooth, USB ID `0489:e13a`). Likely applies to any board with this module.

## Symptoms

- Boot takes ~2 minutes; `systemd-analyze` shows a huge initrd time (~68s)
- `systemd-analyze blame` misleadingly points at NVMe `.device` units
- Journal shows a USB device that never enumerates:
  `usb 1-11: device descriptor read/64, error -110` repeating for ~60s
- `journalctl -b | grep -i bluetooth` shows an endless loop of:
  `Direct firmware load for mediatek/mt7927/BT_RAM_CODE_MT6639_2_1_hdr.bin failed with error -2`
- POST shows phantom devices (extra keyboards/mice/hubs)
- A warm reboot does NOT clear it; only a full power cut (PSU switch off,
  hold power button 10s) does — temporarily

## Why

The MT6639 Bluetooth firmware blob has never shipped in `linux-firmware` —
it's stuck in a draft merge request pending MediaTek's redistribution
sign-off (kernel-firmware MR !946). Arch's `linux-firmware-mediatek`
package ships the mt7927 *WiFi* blobs but not the BT one.

Without the blob, `btusb` resets the radio over and over on every boot.
Eventually one of those interrupted init states sticks: the radio wedges on
standby power, garbles USB enumeration, and the kernel burns ~63 seconds
retrying it during early boot — which blocks the initrd's udev shutdown and
stalls the switch-root. Hence the 2-minute boots.

## Fix

Fetch the blob from the MR author's pinned commit, verify, install:

```bash
curl -LO https://gitlab.com/jetm/linux-firmware/-/raw/77ad2a92acf2ac3e5ea47432b43d925ff99db909/mediatek/mt7927/BT_RAM_CODE_MT6639_2_1_hdr.bin
sha256sum BT_RAM_CODE_MT6639_2_1_hdr.bin   # compare against https://pmcdade.org/blog/mt7927-linux/
sudo install -Dm644 BT_RAM_CODE_MT6639_2_1_hdr.bin \
  /usr/lib/firmware/mediatek/mt7927/BT_RAM_CODE_MT6639_2_1_hdr.bin
```

Then do a **full power-off** (not a reboot — the radio may already be
wedged and needs standby power cut to reset), and boot. Verify:

```bash
journalctl -b | grep -iE 'bluetooth|btusb' | head -20   # no more -2 errors, no reset loop
bluetoothctl show                                        # controller powered
```

Boot time returned to ~20s. Bluetooth works (it never had before — this was
a missing firmware problem, not a driver problem; `btusb`/`btmtk` support
this chip fine).

Also enabled **ErP Ready (S4+S5)** in BIOS (Advanced → APM). It cuts
standby power at every shutdown, so if the radio ever wedges again it
self-clears instead of surviving into the next boot.

## Cleanup (future me)

The manually placed file is **unowned by pacman**. When the MR merges and
`linux-firmware-mediatek` finally ships the blob, `pacman -Syu` will fail
with a file-conflict error on it. That error is the signal:

```bash
sudo rm /usr/lib/firmware/mediatek/mt7927/BT_RAM_CODE_MT6639_2_1_hdr.bin
sudo pacman -Syu
```

## Debugging notes (how it was found)

The blame output pointing at NVMe devices was a red herring — the drive
enumerated in 2.9s and benched at 6.1 GB/s. The stall was a silent gap in
the journal during initrd shutdown. Useful techniques:

- Boot once with `rd.udev.log_level=debug systemd.log_level=debug
  systemd.log_target=kmsg` on the kernel cmdline to make the initrd narrate
  the silent section. That surfaced:
  `systemd-udevd: usb1: Worker [N] processing SEQNUM=X is taking a long time`
- `journalctl -b -o short-monotonic | grep -E 'usb 1-[0-9]'` showed the
  `-110` retry loop on a specific port
- The failing port never moved when internal USB headers were rewired →
  onboard device, not a peripheral
- On a healthy boot the same port enumerated as `0489:e13a MediaTek
  Wireless_Device` → the Bluetooth radio

Bonus trivia: with working BT firmware, POST shows an extra keyboard+mouse.
That's the radio's HID proxy mode (BT input devices usable in BIOS), not a
problem.
