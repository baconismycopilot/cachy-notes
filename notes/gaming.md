# Gaming on CachyOS

## Installing the wrapper

```bash
scripts/install-steam-game.sh preview     # read the files it would write
scripts/install-steam-game.sh install     # wrapper + auth rule + failsafe units
scripts/install-steam-game.sh status      # what is installed, what is running
```

It installs `~/bin/steam-game.sh`, the authorization rule that lets it stop
services (`notes/sudoers.md`), and a systemd user timer that restarts those
services if the wrapper dies without running its EXIT trap. Ordinary exits are
already covered, and so are SIGTERM and SIGINT — bash runs the EXIT trap for
those. The gap is SIGKILL: an OOM kill or `kill -9` would otherwise leave
`ollama` stopped until you noticed.

Each wrapper run records itself separately, so two games at once do not
interfere — the one that quits first restores only what it stopped.

Everything it overwrites is backed up first:

```bash
scripts/install-steam-game.sh list-backups
scripts/install-steam-game.sh restore [TIMESTAMP]   # newest if omitted
scripts/install-steam-game.sh uninstall
```

`restore` is itself backed up, so restoring the wrong set is undoable — run it
twice to get back where you started.

## Steam launch options (HDR + Wayland + NTSYNC)

```
PROTON_ENABLE_WAYLAND=1 PROTON_ENABLE_HDR=1 PROTON_USE_NTSYNC=1 ~/bin/steam-game.sh %command%
```

- `PROTON_ENABLE_WAYLAND=1` — native Wayland; required for Proton HDR (no XWayland)
- `PROTON_ENABLE_HDR=1` — current HDR switch (Proton 10+, GE-Proton, proton-cachyos)
- `PROTON_USE_NTSYNC=1` — kernel ntsync; toggle off first if a game misbehaves

**Dropped / obsolete:** `DXVK_HDR=1` (old gamescope-era flag), `ENABLE_HDR_WSI=1`
(vk_hdr_layer stopgap — can conflict with native Proton HDR and kill launches).

Requirements: HDR enabled in compositor (Plasma 6 display settings), HDR-capable
game, recent Proton.

## Where Steam lives

The Steam client is split across two drives. The full storage layout and the
reason for it are in `~/repos/baconismycopilot/local-ai/docs/storage.md`.

| Path | Drive | Holds |
|---|---|---|
| `~/.local/share/Steam` | btrfs RAID1 root (9100 Pros) | client, runtime, `config`, `userdata`; library 0, empty |
| `~/.local/share/steam-compatdata` | btrfs RAID1 root | Proton prefixes, so local game saves |
| `/scratch/steam` | `scratch` 980 Pro, no redundancy | library 1: `steamapps` (games, shader cache) |
| `/scratch/steam/steamapps/compatdata` | symlink | points to `~/.local/share/steam-compatdata` |

Games are kept off the mirror because RAID1 halves capacity and games can be
downloaded again. The client, settings and saves stay on the mirror because they
are small and cannot be downloaded again.

If the scratch drive is missing, `nofail` in fstab lets the system boot, Steam
starts normally, and the games on library 1 show as not installed. Do not
reinstall them: plug the drive back in and restart Steam.

### History

Until 2026-12-28 all of `~/.local/share/Steam` was a symlink to `/scratch/steam`
(from `local-ai/setup/06-migrate-to-980.sh`). That moved the client and the saves
along with the games, so Steam could not start without the 980 Pro. No fstab
option fixes that, because the missing files are the client itself.
`local-ai/setup/10-steam-client-to-mirror.sh` undid it. It also re-pointed the
absolute symlinks inside the Proton prefixes, which link into
`compatibilitytools.d` and into the official Proton folders under `steamapps/common`.

### Cleanup after the move

When Steam and a few games have run fine, delete the rollback copies on the
scratch drive:

```bash
rm -rf /scratch/steam/.client-old /scratch/steam/steamapps/compatdata.old
rm /scratch/steam/steamapps/libraryfolders.vdf.old ~/.steam/registry.vdf.bak
```

Optional: stop writes into the empty mountpoint folder on the root filesystem
when the drive is missing. Run this once with the drive unmounted:

```bash
sudo umount /scratch/steam && sudo chattr +i /scratch/steam && sudo mount /scratch/steam
```

## game-performance vs gamemode

CachyOS recommends its own `game-performance` wrapper (power profile switching)
over GameMode — they overlap and can fight. If using `gamemoderun` anyway:
install via pacman (`gamemode` **and** `lib32-gamemode` — missing lib32 silently
kills game launches), test with `gamemoded -t`.

## Debugging launch failures

Strip launch options down to `%command%`, confirm clean launch, then re-add
one group at a time.
