# Slow boot: reading the report and the fixes behind it

`scripts/boot-diagnostics.sh` dumps everything into
`~/boot-diagnostics/boot-report_<timestamp>.txt` and prints a summary. This
note is the *why* behind the "common fixes" list it prints at the end.

Run it with `sudo` — without root the journal and fstab sections come back
thin.

## Reading the output (in this order)

1. **`systemd-analyze time`** — splits into firmware / loader / kernel /
   initrd / userspace. Fix the biggest number; the rest is noise.
2. **`critical-chain`** — the actual serialized path to the target. This is
   the one to trust.
3. **`blame`** — units sorted by how long they ran. **Frequently
   misleading**: it measures duration, not blocking. A unit can take 60s
   while nothing waits on it, and a unit that blocks everything can look
   cheap. See `bluetooth-mt7927.md` — blame pointed at NVMe `.device` units
   for a stall that was actually the Bluetooth radio.
4. **Silent gaps** — if the time is real but nothing accounts for it, the
   stall is in a phase that isn't narrating. Boot once with
   `rd.udev.log_level=debug systemd.log_level=debug systemd.log_target=kmsg`
   to make the initrd talk.

Rule of thumb: `blame` says what was *slow*, `critical-chain` says what was
*in the way*. Only the second one costs you wall-clock.

## The fixes

### NetworkManager-wait-online

It exists to hold `network-online.target` until the network is actually up,
so units that need connectivity don't start early and fail. It gives up
after ~30s, and on a box with an unplugged NIC or slow DHCP it burns most of
that every boot.

```bash
systemctl disable NetworkManager-wait-online.service
```

Safe on a desktop — nothing there genuinely needs the network before the
login screen. **Don't** disable it if boot-time NFS/CIFS mounts, a VPN unit,
or a network-dependent container stack are in play; they'll start racing the
link and fail intermittently, which is worse than 30s.

### Wrong or missing `resume=`

Hibernation resume needs to know which swap device to check *before* the
root filesystem mounts. If `resume=` points at a UUID that no longer exists
(swap recreated, partition resized, moved to a swapfile), the initrd waits
on a device that never appears — a classic multi-second-to-90s hang for a
feature you may not even use.

Two mechanisms, depending on `HOOKS=` in `/etc/mkinitcpio.conf`:

- **`systemd` hook** (what this box uses) — resume is handled by
  `systemd-hibernate-resume-generator` off the `resume=` cmdline parameter.
  No `resume` hook needed or wanted.
- **busybox hooks** — needs an explicit `resume` hook, placed *after*
  `udev`/`block` and before `filesystems`.

Fix: make `resume=` match `swapon --show` / `blkid`, or drop it entirely if
you don't hibernate. On a swapfile you also need `resume_offset=`. After any
change:

```bash
sudo mkinitcpio -P
```

### Network mounts in fstab

systemd turns every fstab line into a `.mount` unit, and `local-fs.target`
waits for all of them. A dead NFS/CIFS server means the default 90s device
timeout, every boot.

```
//server/share  /mnt/share  cifs  credentials=/etc/samba/creds,nofail,x-systemd.automount  0 0
```

- `nofail` — boot continues if the mount fails instead of dropping to
  emergency mode.
- `x-systemd.automount` — don't mount at boot at all; mount on first access
  to the path. This is the one that actually removes the delay.
- `x-systemd.mount-timeout=10s` — cap the wait if you do want it at boot.

The script flags network mounts missing `nofail` for you.

### Long firmware time

Time before the bootloader — the kernel can't do anything about it. It's
POST: memory training, storage/USB controller enumeration, network boot
ROMs. In BIOS:

- Enable Fast Boot / skip full memory training on warm boot
- Disable unused controllers (extra SATA, onboard audio, PXE/network boot)
- Turn off boot-time RGB/logo animation delays if the board has them

Expect anywhere from 2s to 20s+ on consumer boards; DDR5 memory training on
first boot after a config change is legitimately slow and self-corrects.

### Slow initrd

Two knobs in `/etc/mkinitcpio.conf`:

- **`COMPRESSION="zstd"`** — best decompress-speed-to-size tradeoff. `xz`
  makes a smaller image that takes noticeably longer to unpack.
- **`HOOKS=`** — every hook runs serially. Keep `autodetect` early (it
  restricts modules to hardware actually present, which shrinks the image a
  lot). Drop hooks for things you don't use: `resume` if no hibernation,
  `encrypt`/`sd-encrypt` if no LUKS, `plymouth` if you don't want a splash.

Rebuild with `sudo mkinitcpio -P` and reboot to measure.

**Caveat:** a large initrd time is often not the initrd's fault — it's
whatever the initrd is *waiting on* (a device that never enumerates, a
resume target that doesn't exist). Check the journal for a silent gap before
optimizing compression.

### `systemd-udev-settle`

The script reports its status. It's deprecated and shouldn't be enabled —
it blocks until udev has processed every device, so one slow-probing piece
of hardware stalls the whole boot. Modern units use proper device
dependencies instead. If something still pulls it in, that unit is the
problem, not settle itself.
