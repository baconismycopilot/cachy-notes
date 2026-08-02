# cachy-notes

Personal knowledge base for my CachyOS setup — configs, scripts, and the
"how did I fix that again?" stuff.

## Layout

```
cachy-notes/
├── scripts/        # Executable helpers (wrappers, automation)
│   ├── boot-diagnostics.sh
│   └── steam-game.sh
├── notes/          # Markdown docs, one topic per file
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
| Proton HDR/Wayland/NTSYNC launch options | `notes/gaming.md` |
| Passwordless systemctl for the wrapper | `notes/sudoers.md` |
| MT7927 Bluetooth firmware / slow boot fix         | `notes/bluetooth-mt7927.md` |
| Slow boot diagnostics report (systemd-analyze, journal, fstab) | `scripts/boot-diagnostics.sh` |
| Reading the boot report + why each common fix works | `notes/boot.md` |

## Conventions

- Scripts are self-contained and commented — copy to `~/bin/` and `chmod +x`.
- Notes explain *why*, scripts show *how*.
- One topic per note file; keep them short enough to skim.
