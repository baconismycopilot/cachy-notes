# Gaming on CachyOS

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
