#!/usr/bin/env bash
#
# install-steam-game.sh — installer for steam-game.sh and the system changes it
# depends on.
#
# Run it however you like — `./install-steam-game.sh`, `zsh ./install-...`, `sh
# ./install-...`. The guard below re-executes under bash either way. That is
# deliberate rather than making the script shell-agnostic: under zsh this would
# *partly* run (arrays are 1-indexed there, BASH_SOURCE is unset), and a
# half-executed installer that writes to /etc is worse than one that refuses.
#
# What it manages:
#
#   ~/bin/steam-game.sh                               the wrapper
#   /etc/sudoers.d/gaming-services                    passwordless systemctl   (--auth sudoers, default)
#   /etc/polkit-1/rules.d/49-gaming-services.rules    the same grant, polkit   (--auth polkit)
#   ~/.config/systemd/user/steam-game-restore.service failsafe restore
#   ~/.config/systemd/user/steam-game-restore.timer   failsafe watchdog
#
# There is no systemd *unit* that grants a normal user the right to stop a
# service — that is an authorization question, answered by either sudo or
# polkit. Pick one with --auth; installing both would grant the same privilege
# twice, so this script installs exactly one and removes the other.
#
# Every file it writes over is copied into a timestamped backup set first,
# together with a manifest recording the original mode, owner, and — for files
# that did not exist — the fact that they were absent. `restore` replays that
# manifest exactly, deleting files that were absent before.
#
# Usage:
#   ./install-steam-game.sh install [options]
#   ./install-steam-game.sh preview [options]     print the files, install nothing
#   ./install-steam-game.sh uninstall [-y]
#   ./install-steam-game.sh restore [TIMESTAMP] [-y]
#   ./install-steam-game.sh list-backups
#   ./install-steam-game.sh status
#
# Options for `install` and `preview`. Anything not given falls back to the
# last install's saved settings, so re-running `install` to change one thing
# keeps the rest; only on a first install do the defaults below apply.
#
#   --auth sudoers|polkit   authorization mechanism            (default: sudoers)
#   --services a,b          system services to stop            (default: from steam-game.sh)
#   --user-services a,b     user services to stop              (default: from steam-game.sh)
#                           pass "" for none
#   --bindir DIR            where the wrapper goes             (default: ~/bin)
#   --no-failsafe           skip the systemd watchdog units
#   --dry-run               print what would happen, change nothing
#   -y, --yes               do not prompt for confirmation

# Written in syntax every POSIX-ish shell parses, and placed before any bash
# construct, so it is reached no matter what interpreter was forced on us.
if [ -z "${BASH_VERSION:-}" ]; then
    if command -v bash >/dev/null 2>&1; then
        exec bash "$0" "$@"
    fi
    echo "install-steam-game.sh: this script requires bash, which was not found." >&2
    exit 1
fi

set -uo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SRC_WRAPPER="${REPO_DIR}/steam-game.sh"

BOLD=$(tput bold 2>/dev/null || true)
RED=$(tput setaf 1 2>/dev/null || true)
YELLOW=$(tput setaf 3 2>/dev/null || true)
GREEN=$(tput setaf 2 2>/dev/null || true)
RESET=$(tput sgr0 2>/dev/null || true)

STATE_HOME="${XDG_DATA_HOME:-$HOME/.local/share}/steam-game"
BACKUP_ROOT="${STATE_HOME}/backups"
CONFIG_FILE="${STATE_HOME}/install.conf"

SUDOERS_FILE="/etc/sudoers.d/gaming-services"
POLKIT_FILE="/etc/polkit-1/rules.d/49-gaming-services.rules"
UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
SERVICE_UNIT="${UNIT_DIR}/steam-game-restore.service"
TIMER_UNIT="${UNIT_DIR}/steam-game-restore.timer"

# resolve_settings() layers defaults < saved config < flags. Flags land in
# FLAG_* first so "not given" stays distinguishable from "given, and happens to
# equal the default".
AUTH_MODE=sudoers
BINDIR="${HOME}/bin"
SYSTEM_SERVICES=()
USER_SERVICES=()
WITH_FAILSAFE=1
DRY_RUN=0
ASSUME_YES=0

FLAG_AUTH_MODE=""
FLAG_BINDIR=""
FLAG_WITH_FAILSAFE=""
FLAG_SYSTEM_SERVICES=()
FLAG_USER_SERVICES=()
FLAG_SYSTEM_SET=0
FLAG_USER_SET=0

BACKUP_DIR=""
MANIFEST=""
CONFIG_LOADED=0

die()  { echo "${RED}error:${RESET} $*" >&2; exit 1; }
warn() { echo "${YELLOW}warning:${RESET} $*" >&2; }
info() { echo "  $*"; }
step() { echo "${BOLD}$*${RESET}"; }

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------

# Files under /etc are root-owned and often unreadable to us (sudoers drop-ins
# live in a 0750 root:root directory), so those reads and writes go through sudo.
priv() {
    local path="$1"; shift
    if [[ "$path" == /etc/* ]]; then sudo "$@"; else "$@"; fi
}

# Existence check that never prompts: 0 = present, 1 = absent, 2 = unknown.
# `status` and `--dry-run` change nothing, so neither should cost a password.
path_exists() {
    local path="$1"
    if [[ "$path" != /etc/* ]]; then
        [[ -e "$path" ]] && return 0 || return 1
    fi
    sudo -n true 2>/dev/null || return 2
    sudo -n test -e "$path" && return 0 || return 1
}

describe_exists() {
    case "$(path_exists "$1"; echo $?)" in
        0) echo present ;;
        1) echo absent ;;
        *) echo "unknown (needs sudo)" ;;
    esac
}

confirm() {
    (( ASSUME_YES )) && return 0
    if [[ ! -t 0 ]]; then
        die "not running on a terminal and -y was not given; refusing to proceed unprompted"
    fi
    local reply
    read -r -p "$1 [y/N] " reply
    [[ "$reply" =~ ^[Yy] ]]
}

# Normalise "ollama" -> "ollama.service"; polkit matches full unit names.
unit_name() {
    case "$1" in
        *.service|*.socket|*.timer|*.target|*.mount|*.path) echo "$1" ;;
        *) echo "$1.service" ;;
    esac
}

# Whitespace is dropped: a stray space becomes part of the unit name in the
# generated sudoers and polkit files, which then validate but never match.
# Empty fields are dropped too, so `--services ""` means "none".
split_csv() {  # split_csv "a, b ,c" -> REPLY_ARRAY=(a b c)
    local IFS=',' item
    local -a raw
    read -r -a raw <<< "$1"
    REPLY_ARRAY=()
    for item in "${raw[@]}"; do
        item="${item#"${item%%[![:space:]]*}"}"
        item="${item%"${item##*[![:space:]]}"}"
        [[ -n "$item" ]] && REPLY_ARRAY+=("$item")
    done
    return 0
}

# Read the current SYSTEM_SERVICES=(...) / USER_SERVICES=(...) out of the
# wrapper so the installer defaults match the script it is installing.
services_from_wrapper() {  # services_from_wrapper <VAR_NAME> <file>
    local line
    line=$(grep -m1 "^$1=(" "$2" 2>/dev/null) || return 0
    line="${line#*\(}"
    line="${line%%)*}"
    # shellcheck disable=SC2206  # deliberate word-splitting of a bash array literal
    REPLY_ARRAY=($line)
}

# ---------------------------------------------------------------------------
# Backups
# ---------------------------------------------------------------------------

start_backup_set() {  # start_backup_set <reason>
    local stamp base n=1
    base="${BACKUP_ROOT}/$(date -u +%Y%m%dT%H%M%SZ)"
    stamp="$base"
    # Second-resolution timestamps collide when two commands run back to back
    # (install then restore). Reusing a directory would truncate the manifest
    # of an existing backup set, so never reuse one.
    while [[ -e "$stamp" ]]; do
        stamp="${base}-$((++n))"
    done

    BACKUP_DIR="$stamp"
    MANIFEST="${BACKUP_DIR}/manifest.tsv"
    if (( DRY_RUN )); then
        info "would create backup set ${BACKUP_DIR}"
        return 0
    fi
    mkdir -p "$BACKUP_DIR" || die "cannot create backup directory $BACKUP_DIR"
    chmod 700 "$STATE_HOME" "$BACKUP_ROOT" "$BACKUP_DIR"
    : > "$MANIFEST"
    printf '# %s\n' "$1" > "${BACKUP_DIR}/reason.txt"
    info "backup set: ${BACKUP_DIR}"
}

# Record a path's current state. Called for every file before it is written or
# removed, including files that do not exist yet — "absent" is what lets
# restore and uninstall delete a file the installer created.
backup_path() {  # backup_path <abs_path>
    local path="$1" dest mode owner

    if (( DRY_RUN )); then
        info "would back up ${path} — currently $(describe_exists "$path")"
        return 0
    fi

    if ! priv "$path" test -e "$path"; then
        printf '%s\t%s\t%s\t%s\n' "$path" absent - - >> "$MANIFEST"
        return 0
    fi

    mode=$(priv "$path" stat -c '%a' "$path" 2>/dev/null) || mode=644
    owner=$(priv "$path" stat -c '%U:%G' "$path" 2>/dev/null) || owner="$(id -un):$(id -gn)"

    dest="${BACKUP_DIR}/files${path}"
    mkdir -p "$(dirname "$dest")" || die "cannot create $(dirname "$dest")"
    priv "$path" cat "$path" > "$dest" || die "cannot read $path for backup"
    chmod 600 "$dest"

    printf '%s\t%s\t%s\t%s\n' "$path" present "$mode" "$owner" >> "$MANIFEST"
    info "backed up ${path} (${mode} ${owner})"
}

# ---------------------------------------------------------------------------
# Writing managed files
# ---------------------------------------------------------------------------

write_file() {  # write_file <src_tmp> <dest> <mode> [owner:group]
    local src="$1" dest="$2" mode="$3" owner="${4:-}"

    if (( DRY_RUN )); then
        info "would write ${dest} (mode ${mode}${owner:+, owner ${owner}})"
        return 0
    fi

    if [[ "$dest" == /etc/* ]]; then
        owner="${owner:-root:root}"
        sudo install -D -m "$mode" -o "${owner%%:*}" -g "${owner##*:}" "$src" "$dest" \
            || die "failed to install $dest"
    else
        install -D -m "$mode" "$src" "$dest" || die "failed to install $dest"
    fi
    info "wrote ${dest}"
}

remove_file() {  # remove_file <abs_path>
    if (( DRY_RUN )); then
        path_exists "$1" && info "would remove $1"
        return 0
    fi
    priv "$1" test -e "$1" || return 0
    priv "$1" rm -f "$1" && info "removed $1"
}

# ---------------------------------------------------------------------------
# Content generators — each writes to a path given by the caller.
#
# They take an output path rather than echoing one because a generator invoked
# as $(gen_x) runs in a subshell: its `die` would only kill the subshell, and a
# cleanup trap registered there would fire immediately.
# ---------------------------------------------------------------------------

TMPDIR_SELF=$(mktemp -d) || { echo "mktemp failed" >&2; exit 1; }
trap 'rm -rf "$TMPDIR_SELF"' EXIT

tmpfile() { mktemp "${TMPDIR_SELF}/XXXXXX"; }

gen_wrapper() {  # gen_wrapper <out>
    local out="$1" priv_line sys_list user_list

    sys_list="${SYSTEM_SERVICES[*]}"
    user_list="${USER_SERVICES[*]}"
    if [[ "$AUTH_MODE" == polkit ]]; then
        priv_line='PRIV=()'
    else
        priv_line='PRIV=(sudo -n)'
    fi

    # Rewrite only the three installer-managed lines; everything else in the
    # wrapper is copied through verbatim.
    sed \
        -e "s|^SYSTEM_SERVICES=(.*)|SYSTEM_SERVICES=(${sys_list})|" \
        -e "s|^USER_SERVICES=(.*)|USER_SERVICES=(${user_list})|" \
        -e "s|^PRIV=(.*)|${priv_line}|" \
        "$SRC_WRAPPER" > "$out" || return 1
}

gen_sudoers() {  # gen_sudoers <out>
    local out="$1" systemctl_bin svc user
    systemctl_bin=$(command -v systemctl) || return 1
    user=$(id -un)

    {
        echo "# Managed by install-steam-game.sh — see notes/sudoers.md"
        echo "# Lets ${user} stop/start exactly these units without a password."
        echo "# A password prompt inside a Steam launch hangs the game, so the"
        echo "# wrapper calls sudo with -n and these rules must match exactly."
        for svc in "${SYSTEM_SERVICES[@]}"; do
            # The wrapper may be invoked with either spelling, so allow both.
            echo "${user} ALL=(root) NOPASSWD: ${systemctl_bin} stop ${svc}, ${systemctl_bin} start ${svc}"
            if [[ "$(unit_name "$svc")" != "$svc" ]]; then
                echo "${user} ALL=(root) NOPASSWD: ${systemctl_bin} stop $(unit_name "$svc"), ${systemctl_bin} start $(unit_name "$svc")"
            fi
        done
    } > "$out"

    # Never install an unvalidated sudoers file — a syntax error here can lock
    # you out of sudo entirely. `visudo -c` on a named file needs no privileges.
    if ! visudo -cqf "$out" 2>/dev/null; then
        echo "--- generated file ---" >&2
        cat "$out" >&2
        warn "generated sudoers file failed validation"
        return 1
    fi
}

gen_polkit() {  # gen_polkit <out>
    local out="$1" svc units=""

    for svc in "${SYSTEM_SERVICES[@]}"; do
        units+="${units:+, }\"$(unit_name "$svc")\""
    done

    cat > "$out" <<EOF
// Managed by install-steam-game.sh
// Lets $(id -un) start/stop exactly these units without authenticating, so the
// Steam wrapper never blocks on a polkit prompt mid-launch.
polkit.addRule(function(action, subject) {
    var units = [${units}];
    if (action.id !== "org.freedesktop.systemd1.manage-units") return;
    if (subject.user !== "$(id -un)") return;
    if (units.indexOf(action.lookup("unit")) < 0) return;

    var verb = action.lookup("verb");
    if (verb === "start" || verb === "stop" || verb === "restart") {
        return polkit.Result.YES;
    }
});
EOF
}

gen_service_unit() {  # gen_service_unit <out>
    local out="$1"
    cat > "$out" <<EOF
[Unit]
Description=Restore services stopped by steam-game.sh
Documentation=https://github.com/baconismycopilot/cachy-notes

[Service]
Type=oneshot
ExecStart=${BINDIR}/steam-game.sh --restore-check
EOF
}

gen_timer_unit() {  # gen_timer_unit <out>
    local out="$1"
    # The wrapper's EXIT trap handles every ordinary exit; this only catches the
    # case where the trap never ran. A minute of stale state is a fine trade for
    # a watchdog that costs nothing while idle.
    cat > "$out" <<EOF
[Unit]
Description=Watchdog for services stopped by steam-game.sh

[Timer]
OnBootSec=1min
OnUnitActiveSec=1min
AccuracySec=15s

[Install]
WantedBy=timers.target
EOF
}

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------

preflight() {
    local svc missing=0

    [[ $EUID -ne 0 ]] || die "run this as your normal user, not root — it installs into \$HOME and calls sudo where needed"
    [[ -f "$SRC_WRAPPER" ]] || die "cannot find $SRC_WRAPPER"

    command -v systemctl >/dev/null || die "systemctl not found"

    if ! command -v game-performance >/dev/null; then
        warn "game-performance is not installed — the wrapper will fail at launch."
        warn "On CachyOS: sudo pacman -S cachyos-gaming-meta"
    fi

    for svc in "${SYSTEM_SERVICES[@]}"; do
        if ! systemctl list-unit-files "$(unit_name "$svc")" --no-legend 2>/dev/null | grep -q .; then
            warn "system unit '$(unit_name "$svc")' does not exist on this machine"
            missing=1
        fi
    done
    for svc in "${USER_SERVICES[@]}"; do
        if ! systemctl --user list-unit-files "$(unit_name "$svc")" --no-legend 2>/dev/null | grep -q .; then
            warn "user unit '$(unit_name "$svc")' does not exist on this machine"
            missing=1
        fi
    done

    if (( missing )) && ! (( ASSUME_YES )); then
        confirm "Continue with unknown units?" || die "aborted"
    fi

    if [[ "$AUTH_MODE" == polkit ]]; then
        local ver
        ver=$(pkaction --version 2>/dev/null | grep -oE '[0-9]+' | head -1)
        if [[ -n "$ver" ]] && (( ver < 106 )); then
            die "polkit $ver is too old for JavaScript rules; use --auth sudoers"
        fi
    fi
}

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------

cmd_install() {
    preflight

    step "Installing steam-game.sh"
    info "wrapper:        ${BINDIR}/steam-game.sh"
    info "authorization:  ${AUTH_MODE}"
    info "system services: ${SYSTEM_SERVICES[*]:-(none)}"
    info "user services:   ${USER_SERVICES[*]:-(none)}"
    info "failsafe units:  $( (( WITH_FAILSAFE )) && echo yes || echo no )"
    echo

    (( DRY_RUN )) || confirm "Proceed?" || die "aborted"
    echo

    # Generate and validate everything first. A bad sudoers file then aborts
    # the run with the machine still completely untouched.
    step "Generating files"
    local t_wrapper t_auth t_service t_timer
    t_wrapper=$(tmpfile); t_auth=$(tmpfile); t_service=$(tmpfile); t_timer=$(tmpfile)

    gen_wrapper "$t_wrapper" || die "failed to generate the wrapper"
    if [[ "$AUTH_MODE" == sudoers ]]; then
        gen_sudoers "$t_auth" || die "refusing to install an invalid sudoers file; nothing was changed"
        info "sudoers rules validated by visudo"
    else
        gen_polkit "$t_auth" || die "failed to generate the polkit rule"
        info "polkit rule generated"
    fi
    gen_service_unit "$t_service" || die "failed to generate the service unit"
    gen_timer_unit "$t_timer" || die "failed to generate the timer unit"
    echo

    step "Backing up current state"
    start_backup_set "install (auth=${AUTH_MODE})"
    backup_path "${BINDIR}/steam-game.sh"
    backup_path "$SUDOERS_FILE"
    backup_path "$POLKIT_FILE"
    backup_path "$SERVICE_UNIT"
    backup_path "$TIMER_UNIT"
    echo

    step "Installing files"
    write_file "$t_wrapper" "${BINDIR}/steam-game.sh" 755

    if [[ "$AUTH_MODE" == sudoers ]]; then
        write_file "$t_auth" "$SUDOERS_FILE" 440 root:root
        remove_file "$POLKIT_FILE"
    else
        write_file "$t_auth" "$POLKIT_FILE" 644 root:root
        remove_file "$SUDOERS_FILE"
    fi

    if (( WITH_FAILSAFE )); then
        write_file "$t_service" "$SERVICE_UNIT" 644
        write_file "$t_timer" "$TIMER_UNIT" 644
        if (( DRY_RUN )); then
            info "would enable steam-game-restore.timer"
        else
            systemctl --user daemon-reload
            systemctl --user enable --now steam-game-restore.timer >/dev/null 2>&1 \
                && info "enabled steam-game-restore.timer" \
                || warn "could not enable steam-game-restore.timer"
        fi
    else
        # Deleting the unit files behind systemd's back would leave the
        # timers.target.wants symlink dangling and the loaded timer still firing.
        if ! (( DRY_RUN )); then
            systemctl --user disable --now steam-game-restore.timer >/dev/null 2>&1 \
                && info "disabled steam-game-restore.timer"
        fi
        remove_file "$TIMER_UNIT"
        remove_file "$SERVICE_UNIT"
        (( DRY_RUN )) || systemctl --user daemon-reload
    fi
    echo

    if (( DRY_RUN )); then
        step "Dry run — nothing was changed."
        return 0
    fi

    save_config
    verify
    echo
    step "Done."
    echo "Steam launch options:"
    echo "  ${BOLD}PROTON_ENABLE_WAYLAND=1 PROTON_ENABLE_HDR=1 PROTON_USE_NTSYNC=1 ${BINDIR}/steam-game.sh %command%${RESET}"
    echo
    echo "Roll back with: $0 restore"
}

save_config() {
    mkdir -p "$STATE_HOME"
    {
        echo "AUTH_MODE=${AUTH_MODE}"
        echo "BINDIR=${BINDIR}"
        echo "SYSTEM_SERVICES=${SYSTEM_SERVICES[*]}"
        echo "USER_SERVICES=${USER_SERVICES[*]}"
        echo "WITH_FAILSAFE=${WITH_FAILSAFE}"
    } > "$CONFIG_FILE"
    chmod 600 "$CONFIG_FILE"
}

load_config() {
    [[ -r "$CONFIG_FILE" ]] || return 1
    local key value
    while IFS='=' read -r key value; do
        case "$key" in
            AUTH_MODE)       AUTH_MODE="$value" ;;
            BINDIR)          BINDIR="$value" ;;
            SYSTEM_SERVICES) read -r -a SYSTEM_SERVICES <<< "$value" ;;
            USER_SERVICES)   read -r -a USER_SERVICES <<< "$value" ;;
            WITH_FAILSAFE)   WITH_FAILSAFE="$value" ;;
        esac
    done < "$CONFIG_FILE"
    SERVICE_UNIT="${UNIT_DIR}/steam-game-restore.service"
    TIMER_UNIT="${UNIT_DIR}/steam-game-restore.timer"
    return 0
}

verify() {
    step "Verifying"
    local svc ok=1

    [[ -x "${BINDIR}/steam-game.sh" ]] \
        && info "${GREEN}ok${RESET}   wrapper is executable" \
        || { info "${RED}fail${RESET} wrapper is not executable"; ok=0; }

    case ":$PATH:" in
        *":${BINDIR}:"*) ;;
        *) warn "${BINDIR} is not on your PATH — fine for Steam (it uses the full path), but you cannot call steam-game.sh by name" ;;
    esac

    if [[ "$AUTH_MODE" == sudoers ]]; then
        for svc in "${SYSTEM_SERVICES[@]}"; do
            if sudo -n -l "$(command -v systemctl)" stop "$svc" >/dev/null 2>&1; then
                info "${GREEN}ok${RESET}   passwordless 'systemctl stop ${svc}'"
            else
                info "${RED}fail${RESET} sudo still wants a password for 'systemctl stop ${svc}'"
                ok=0
            fi
        done
    else
        sudo test -f "$POLKIT_FILE" \
            && info "${GREEN}ok${RESET}   polkit rule installed (start/stop a service to confirm it takes effect)" \
            || { info "${RED}fail${RESET} polkit rule missing"; ok=0; }
    fi

    if (( WITH_FAILSAFE )); then
        systemctl --user is-active --quiet steam-game-restore.timer \
            && info "${GREEN}ok${RESET}   steam-game-restore.timer is active" \
            || { info "${RED}fail${RESET} steam-game-restore.timer is not active"; ok=0; }
    fi

    (( ok )) || warn "some checks failed — see above before launching a game"
}

cmd_uninstall() {
    (( CONFIG_LOADED )) || warn "no install config found; using defaults for cleanup"

    step "Uninstalling steam-game.sh"
    info "will remove: ${BINDIR}/steam-game.sh, ${SUDOERS_FILE}, ${POLKIT_FILE},"
    info "             ${SERVICE_UNIT}, ${TIMER_UNIT}"
    echo
    (( DRY_RUN )) || confirm "Proceed?" || die "aborted"
    echo

    # If a wrapper died mid-game, put those services back before tearing down
    # the machinery that would have done it.
    if [[ -x "${BINDIR}/steam-game.sh" ]] && ! (( DRY_RUN )); then
        "${BINDIR}/steam-game.sh" --restore-check || true
    fi

    step "Backing up current state"
    start_backup_set "uninstall"
    backup_path "${BINDIR}/steam-game.sh"
    backup_path "$SUDOERS_FILE"
    backup_path "$POLKIT_FILE"
    backup_path "$SERVICE_UNIT"
    backup_path "$TIMER_UNIT"
    echo

    step "Removing files"
    if ! (( DRY_RUN )); then
        systemctl --user disable --now steam-game-restore.timer >/dev/null 2>&1 \
            && info "disabled steam-game-restore.timer"
    fi
    remove_file "$TIMER_UNIT"
    remove_file "$SERVICE_UNIT"
    remove_file "$SUDOERS_FILE"
    remove_file "$POLKIT_FILE"
    remove_file "${BINDIR}/steam-game.sh"
    (( DRY_RUN )) || systemctl --user daemon-reload
    echo

    if (( DRY_RUN )); then
        step "Dry run — nothing was changed."
        return 0
    fi

    rm -f "$CONFIG_FILE"
    step "Done."
    echo "Backups were kept. If any of these files existed before you first"
    echo "installed, restore that state with:"
    echo "  $0 list-backups"
    echo "  $0 restore <TIMESTAMP>"
    echo
    echo "Remember to drop ${BINDIR}/steam-game.sh from your Steam launch options."
}

cmd_restore() {
    local stamp="${1:-}" dir manifest path state mode owner src count=0

    [[ -d "$BACKUP_ROOT" ]] || die "no backups found under $BACKUP_ROOT"

    if [[ -z "$stamp" ]]; then
        dir=$(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d | sort | tail -n1)
        [[ -n "$dir" ]] || die "no backup sets found"
    else
        dir="${BACKUP_ROOT}/${stamp}"
        [[ -d "$dir" ]] || die "no backup set named '${stamp}' (try: $0 list-backups)"
    fi

    manifest="${dir}/manifest.tsv"
    [[ -r "$manifest" ]] || die "backup set $dir has no manifest"

    step "Restoring from $(basename "$dir")"
    [[ -r "${dir}/reason.txt" ]] && info "taken before: $(sed 's/^# //' "${dir}/reason.txt")"
    echo
    while IFS=$'\t' read -r path state mode owner; do
        [[ -n "$path" ]] || continue
        if [[ "$state" == present ]]; then
            info "restore ${path} (${mode} ${owner})"
        else
            info "delete  ${path} (did not exist before)"
        fi
    done < "$manifest"
    echo

    (( DRY_RUN )) || confirm "Proceed?" || die "aborted"
    echo

    # A restore overwrites live files, so it needs a backup of its own —
    # otherwise rolling back to the wrong set would be a one-way trip.
    step "Backing up current state first"
    # Reads the source manifest ($manifest) but writes a new set ($MANIFEST),
    # so the set being restored from is never touched.
    start_backup_set "restore from $(basename "$dir")"
    while IFS=$'\t' read -r path state mode owner; do
        [[ -n "$path" ]] && backup_path "$path"
    done < "$manifest"
    echo

    step "Applying"
    # Stop the timer first so a watchdog tick cannot race the file swap.
    if ! (( DRY_RUN )); then
        systemctl --user stop steam-game-restore.timer >/dev/null 2>&1 || true
    fi

    while IFS=$'\t' read -r path state mode owner; do
        [[ -n "$path" ]] || continue
        if [[ "$state" == present ]]; then
            src="${dir}/files${path}"
            [[ -r "$src" ]] || { warn "backup content missing for ${path}; skipping"; continue; }
            # A restored sudoers file is only as safe as the day it was saved.
            if [[ "$path" == /etc/sudoers.d/* ]] && ! visudo -cqf "$src" 2>/dev/null; then
                warn "backed-up ${path} does not validate; skipping rather than breaking sudo"
                continue
            fi
            write_file "$src" "$path" "$mode" "$owner"
        else
            remove_file "$path"
        fi
        count=$((count + 1))
    done < "$manifest"

    if (( DRY_RUN )); then
        echo; step "Dry run — nothing was changed."
        return 0
    fi

    systemctl --user daemon-reload
    if [[ -f "$TIMER_UNIT" ]]; then
        systemctl --user enable --now steam-game-restore.timer >/dev/null 2>&1 \
            && info "re-enabled steam-game-restore.timer"
    else
        systemctl --user disable steam-game-restore.timer >/dev/null 2>&1 || true
    fi

    echo
    step "Restored ${count} path(s) from $(basename "$dir")."
}

# Print exactly what `install` would write. Worth reading before handing a file
# to sudo on trust.
cmd_preview() {
    local t
    t=$(tmpfile)

    step "${BINDIR}/steam-game.sh"
    gen_wrapper "$t" || die "failed to generate the wrapper"
    sed -n '/^# --- installer-managed block/,/^# --- end installer-managed block/p' "$t" | sed 's/^/  /'
    info "(remainder copied verbatim from ${SRC_WRAPPER})"
    echo

    if [[ "$AUTH_MODE" == sudoers ]]; then
        step "$SUDOERS_FILE"
        if gen_sudoers "$t"; then
            sed 's/^/  /' "$t"
            echo
            info "${GREEN}validated by visudo${RESET}"
        fi
    else
        step "$POLKIT_FILE"
        gen_polkit "$t" && sed 's/^/  /' "$t"
    fi
    echo

    if (( WITH_FAILSAFE )); then
        step "$SERVICE_UNIT"
        gen_service_unit "$t" && sed 's/^/  /' "$t"
        echo
        step "$TIMER_UNIT"
        gen_timer_unit "$t" && sed 's/^/  /' "$t"
    fi
}

cmd_list_backups() {
    [[ -d "$BACKUP_ROOT" ]] || { echo "No backups under $BACKUP_ROOT"; return 0; }
    local dir n reason
    step "Backup sets in $BACKUP_ROOT"
    find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d | sort | while read -r dir; do
        n=$(grep -c . "${dir}/manifest.tsv" 2>/dev/null); n="${n:-0}"
        reason=$(sed 's/^# //' "${dir}/reason.txt" 2>/dev/null); reason="${reason:-unknown}"
        printf '  %-22s  %2s path(s)  %s\n' "$(basename "$dir")" "$n" "$reason"
    done
    echo
    echo "Restore the newest with:  $0 restore"
    echo "Or a specific one with:   $0 restore <TIMESTAMP>"
}

cmd_status() {
    local path svc

    if (( CONFIG_LOADED )); then
        step "Installed configuration"
        info "authorization:   ${AUTH_MODE}"
        info "system services: ${SYSTEM_SERVICES[*]:-(none)}"
        info "user services:   ${USER_SERVICES[*]:-(none)}"
    else
        step "No install config found — showing raw file state"
    fi
    echo

    step "Managed files"
    for path in "${BINDIR}/steam-game.sh" "$SUDOERS_FILE" "$POLKIT_FILE" "$SERVICE_UNIT" "$TIMER_UNIT"; do
        path_exists "$path"
        case $? in
            0) printf '  %s%-20s%s %s\n' "$GREEN" present "$RESET" "$path" ;;
            1) printf '  %s%-20s%s %s\n' "$YELLOW" absent "$RESET" "$path" ;;
            *) printf '  %-20s %s\n' "unknown (needs sudo)" "$path" ;;
        esac
    done
    echo

    step "Failsafe timer"
    if systemctl --user is-active --quiet steam-game-restore.timer; then
        info "${GREEN}active${RESET}"
        # OnBootSec/OnUnitActiveSec are monotonic, so the realtime "next elapse"
        # property is empty; list-timers resolves it properly.
        systemctl --user list-timers steam-game-restore.timer --no-pager --no-legend 2>/dev/null \
            | sed 's/^/    /'
    else
        info "${YELLOW}inactive${RESET}"
    fi
    echo

    step "Service state"
    for svc in "${SYSTEM_SERVICES[@]}"; do
        info "system ${svc}: $(systemctl is-active "$svc" 2>/dev/null)"
    done
    for svc in "${USER_SERVICES[@]}"; do
        info "user ${svc}: $(systemctl --user is-active "$svc" 2>/dev/null)"
    done

    # One file per running wrapper, so there may be several.
    local state_file
    shopt -s nullglob
    for state_file in "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/steam-game"/session.*; do
        echo
        warn "game session state file $(basename "$state_file") — services stopped by that wrapper:"
        sed 's/^/    /' "$state_file"
    done
    shopt -u nullglob
}

usage() {
    # The header comment block is the help text: print from line 3 until the
    # first line that is not a comment.
    awk 'NR < 3 { next } !/^#/ { exit } { sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

COMMAND="${1:-install}"
[[ $# -gt 0 ]] && shift

case "$COMMAND" in
    -h|--help|help) usage; exit 0 ;;
esac

# `shift 2` with one argument left fails and leaves the positional parameters
# untouched, spinning the parse loop forever. Check before shifting.
require_arg() {  # require_arg <flag> <remaining_count>
    (( $2 >= 2 )) || die "$1 requires an argument"
}

RESTORE_STAMP=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --auth)          require_arg "$1" $#; FLAG_AUTH_MODE="$2"; shift 2 ;;
        --services)      require_arg "$1" $#; split_csv "$2"
                         FLAG_SYSTEM_SERVICES=("${REPLY_ARRAY[@]}"); FLAG_SYSTEM_SET=1; shift 2 ;;
        --user-services) require_arg "$1" $#; split_csv "$2"
                         FLAG_USER_SERVICES=("${REPLY_ARRAY[@]}"); FLAG_USER_SET=1; shift 2 ;;
        --bindir)        require_arg "$1" $#; FLAG_BINDIR="$2"; shift 2 ;;
        --no-failsafe)   FLAG_WITH_FAILSAFE=0; shift ;;
        --dry-run)       DRY_RUN=1; shift ;;
        -y|--yes)        ASSUME_YES=1; shift ;;
        -h|--help)       usage; exit 0 ;;
        -*)              die "unknown option: $1" ;;
        *)               RESTORE_STAMP="$1"; shift ;;
    esac
done

# Defaults < saved config < flags. Without the saved config, `install --auth
# polkit` after `install --services ollama,jellyfin` would quietly revert the
# service list to the wrapper's default and persist that.
resolve_settings() {
    load_config && CONFIG_LOADED=1

    [[ -n "$FLAG_AUTH_MODE" ]]     && AUTH_MODE="$FLAG_AUTH_MODE"
    [[ -n "$FLAG_BINDIR" ]]        && BINDIR="$FLAG_BINDIR"
    [[ -n "$FLAG_WITH_FAILSAFE" ]] && WITH_FAILSAFE="$FLAG_WITH_FAILSAFE"
    (( FLAG_SYSTEM_SET )) && SYSTEM_SERVICES=("${FLAG_SYSTEM_SERVICES[@]}")
    (( FLAG_USER_SET ))   && USER_SERVICES=("${FLAG_USER_SERVICES[@]}")

    case "$AUTH_MODE" in
        sudoers|polkit) ;;
        *) die "--auth must be 'sudoers' or 'polkit', got '${AUTH_MODE}'" ;;
    esac

    # systemd requires an absolute ExecStart; a relative --bindir would produce
    # a unit that refuses to load while install still reported success.
    [[ "$BINDIR" == /* ]] || BINDIR="${PWD%/}/${BINDIR#./}"
    BINDIR="${BINDIR%/}"

    # Nothing saved and nothing asked for: take the wrapper's own declarations.
    # An explicit `--services ""` is empty, not unset, so it is left alone.
    if ! (( FLAG_SYSTEM_SET )) && [[ ${#SYSTEM_SERVICES[@]} -eq 0 ]]; then
        REPLY_ARRAY=()
        services_from_wrapper SYSTEM_SERVICES "$SRC_WRAPPER"
        SYSTEM_SERVICES=("${REPLY_ARRAY[@]}")
    fi
    if ! (( FLAG_USER_SET )) && [[ ${#USER_SERVICES[@]} -eq 0 ]]; then
        REPLY_ARRAY=()
        services_from_wrapper USER_SERVICES "$SRC_WRAPPER"
        USER_SERVICES=("${REPLY_ARRAY[@]}")
    fi
    return 0
}

resolve_settings

case "$COMMAND" in
    install)      cmd_install ;;
    preview)      cmd_preview ;;
    uninstall)    cmd_uninstall ;;
    restore)      cmd_restore "$RESTORE_STAMP" ;;
    list-backups) cmd_list_backups ;;
    status)       cmd_status ;;
    *)            die "unknown command '${COMMAND}' (try: $0 --help)" ;;
esac
