#!/bin/bash
# steam-game.sh — stop resource-hungry services while gaming, restart on exit.
# Install: cp to ~/bin/steam-game.sh && chmod +x
# Steam launch options:
#   PROTON_ENABLE_WAYLAND=1 PROTON_ENABLE_HDR=1 PROTON_USE_NTSYNC=1 ~/bin/steam-game.sh %command%
# Requires: sudoers rule (see notes/sudoers.md), game-performance (CachyOS)

SYSTEM_SERVICES=(ollama)
USER_SERVICES=()

stop_services() {
    for svc in "${SYSTEM_SERVICES[@]}"; do sudo systemctl stop "$svc"; done
    for svc in "${USER_SERVICES[@]}"; do systemctl --user stop "$svc"; done
}

start_services() {
    for svc in "${SYSTEM_SERVICES[@]}"; do sudo systemctl start "$svc"; done
    for svc in "${USER_SERVICES[@]}"; do systemctl --user start "$svc"; done
}

stop_services
trap start_services EXIT

game-performance "$@"
