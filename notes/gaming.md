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

## game-performance vs gamemode

CachyOS recommends its own `game-performance` wrapper (power profile switching)
over GameMode — they overlap and can fight. If using `gamemoderun` anyway:
install via pacman (`gamemode` **and** `lib32-gamemode` — missing lib32 silently
kills game launches), test with `gamemoded -t`.

## Debugging launch failures

Strip launch options down to `%command%`, confirm clean launch, then re-add
one group at a time.
