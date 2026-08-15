#!/bin/bash
# steam-game.sh — stop resource-hungry services while gaming, restart on exit.
#
# Install with scripts/install-steam-game.sh — it places this file, writes the
# authorization rule the privileged systemctl calls need, and sets up the
# failsafe units below. Manual install still works: cp to ~/bin && chmod +x.
#
# Steam launch options:
#   PROTON_ENABLE_WAYLAND=1 PROTON_ENABLE_HDR=1 PROTON_USE_NTSYNC=1 ~/bin/steam-game.sh %command%
#
# Requires: game-performance (CachyOS), and permission to stop/start the system
# services listed below — see notes/sudoers.md.
#
# Failsafe: the EXIT trap covers ordinary exits and SIGTERM/SIGINT. SIGKILL it
# cannot cover, so each run records its identity and the units it stopped in a
# state file; `--restore-check`, run by steam-game-restore.timer, restarts them
# once the wrapper that recorded them is gone.

# Under zsh the service arrays below would be 1-indexed — the wrapper would stop
# nothing and silently report success — so re-exec under bash if the shebang was
# bypassed by an explicit interpreter.
if [ -z "${BASH_VERSION:-}" ]; then
    if command -v bash >/dev/null 2>&1; then
        exec bash "$0" "$@"
    fi
    echo "steam-game.sh: this script requires bash, which was not found." >&2
    exit 1
fi

set -uo pipefail

# --- installer-managed block ------------------------------------------------
SYSTEM_SERVICES=(ollama)
USER_SERVICES=()
# `sudo -n` for the sudoers drop-in, empty when polkit grants the calls. Never
# drop the -n: a password prompt here hangs the launch behind an invisible tty.
PRIV=(sudo -n)
# --- end installer-managed block --------------------------------------------

STATE_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/steam-game"
# Per-process: with one shared file, the first of two concurrent games to exit
# would delete the other's record and leave it with no failsafe.
STATE_FILE="${STATE_DIR}/session.$$"

# Only what this run actually stopped. A service the user had already stopped
# by hand must not be started again on exit.
STOPPED_SYSTEM=()
STOPPED_USER=()

# Field 22 of /proc/PID/stat. PIDs get recycled, so liveness alone cannot tell
# "still running" from "another process now holds that number".
proc_start_time() {  # proc_start_time <pid>
    local stat rest
    [[ -r "/proc/$1/stat" ]] || return 1
    read -r stat < "/proc/$1/stat" || return 1
    # comm (field 2) can contain spaces and parens; what follows the final ') '
    # starts at field 3, putting field 22 at position 20.
    rest="${stat##*') '}"
    # shellcheck disable=SC2086  # deliberate splitting of /proc's field list
    set -- $rest
    [[ $# -ge 20 ]] || return 1
    echo "${20}"
}

init_state() {
    mkdir -p "$STATE_DIR" 2>/dev/null || return 0
    {
        echo "pid=$$"
        echo "started=$(proc_start_time $$)"
    } > "$STATE_FILE"
}

# Called before the stop is attempted, not after: recording afterwards leaves a
# window where a SIGKILL strands the service with nothing on record. Naming a
# unit we then fail to stop is harmless — starting a running service is a no-op.
record_state() {  # record_state system|user <unit>
    [[ -f "$STATE_FILE" ]] || return 0
    echo "$1=$2" >> "$STATE_FILE"
}

stop_services() {
    local svc
    init_state
    for svc in "${SYSTEM_SERVICES[@]}"; do
        systemctl is-active --quiet "$svc" || continue
        record_state system "$svc"
        if "${PRIV[@]}" systemctl stop "$svc"; then
            STOPPED_SYSTEM+=("$svc")
        else
            echo "steam-game: could not stop $svc — is the authorization rule installed?" >&2
        fi
    done
    for svc in "${USER_SERVICES[@]}"; do
        systemctl --user is-active --quiet "$svc" || continue
        record_state user "$svc"
        systemctl --user stop "$svc" && STOPPED_USER+=("$svc")
    done
}

start_services() {
    local svc
    for svc in "${STOPPED_SYSTEM[@]}"; do "${PRIV[@]}" systemctl start "$svc"; done
    for svc in "${STOPPED_USER[@]}"; do systemctl --user start "$svc"; done
    rm -f "$STATE_FILE"
}

wrapper_alive() {  # wrapper_alive <pid> <start_time>
    local pid="$1" started="$2" now
    [[ -n "$pid" ]] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    # Older state files have no start time; fall back to liveness alone rather
    # than restoring services out from under a live game.
    [[ -n "$started" ]] || return 0
    now=$(proc_start_time "$pid") || return 1
    [[ "$now" == "$started" ]]
}

restore_one() {  # restore_one <state_file>
    local file="$1" kind value pid="" started=""
    local -a system=() user=()

    while IFS='=' read -r kind value; do
        case "$kind" in
            pid)     pid="$value" ;;
            started) started="$value" ;;
            system)  system+=("$value") ;;
            user)    user+=("$value") ;;
        esac
    done < "$file"

    wrapper_alive "$pid" "$started" && return 0

    # A wrapper that stopped nothing leaves a header-only file; clear it quietly.
    if [[ ${#system[@]} -eq 0 && ${#user[@]} -eq 0 ]]; then
        rm -f "$file"
        return 0
    fi

    echo "steam-game: wrapper (pid ${pid:-unknown}) exited without restoring services — restoring now."
    for value in "${system[@]}"; do "${PRIV[@]}" systemctl start "$value"; done
    for value in "${user[@]}"; do systemctl --user start "$value"; done
    rm -f "$file"
}

# Run by steam-game-restore.timer. Files are checked independently, so a live
# wrapper's is left alone while a stale one beside it is cleaned up.
restore_check() {
    local f
    shopt -s nullglob
    for f in "${STATE_DIR}"/session.*; do
        restore_one "$f"
    done
    shopt -u nullglob
}

if [[ "${1:-}" == "--restore-check" ]]; then
    restore_check
    exit 0
fi

stop_services
trap start_services EXIT

game-performance "$@"
