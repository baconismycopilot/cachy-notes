# cachy-notes

Personal knowledge base for my CachyOS setup — configs, scripts, and the
"how did I fix that again?" stuff.

## Layout

```
cachy-notes/
├── scripts/        # Executable helpers (wrappers, automation)
│   ├── boot-diagnostics.sh
│   ├── install-steam-game.sh
│   └── steam-game.sh
├── notes/          # Markdown docs, one topic per file
│   ├── aw3225qf-refresh-rate.md
│   ├── bluetooth-mt7927.md
│   ├── boot.md
│   ├── gaming.md
│   └── sudoers.md
├── .gitignore
└── README.md
```

## Quick reference

| Topic | Where |
|---|---|
| Steam launch wrapper (stop services while gaming) | `scripts/steam-game.sh` |
| Installer for the wrapper (backup / restore / uninstall) | `scripts/install-steam-game.sh` |
| Proton HDR/Wayland/NTSYNC launch options | `notes/gaming.md` |
| Steam client on the mirror, games on a separate drive (Steam starts with the drive missing) | `notes/gaming.md` |
| Letting the wrapper stop services (sudoers or polkit) | `notes/sudoers.md` |
| MT7927 Bluetooth firmware / slow boot fix         | `notes/bluetooth-mt7927.md` |
| Slow boot diagnostics report (systemd-analyze, journal, fstab) | `scripts/boot-diagnostics.sh` |
| Reading the boot report + why each common fix works | `notes/boot.md` |
| AW3225QF refresh rates on NVIDIA Wayland (239.99 / 119.88 Hz explained) | `notes/aw3225qf-refresh-rate.md` |

## Conventions

- Scripts are self-contained and commented — copy to `~/bin/` and `chmod +x`.
  Where a script needs system changes to work, an `install-*.sh` next to it
  makes them, backs up whatever it overwrites, and can undo itself.
- Scripts are **bash**, and re-exec themselves under bash if started any other
  way. The interactive shell here is zsh, but zsh arrays are 1-indexed and a
  bash script run under it *half-works* rather than failing — which is the
  worst outcome for anything that writes to `/etc`. Call them normally
  (`./script.sh`) from zsh and the shebang does the right thing regardless.
- Notes explain *why*, scripts show *how*.
- One topic per note file; keep them short enough to skim.
