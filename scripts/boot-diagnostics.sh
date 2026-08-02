#!/usr/bin/env bash
#
# boot-diagnostics.sh — Boot time troubleshooting helper for CachyOS / Arch Linux
#
# Collects everything you need to figure out why boot is slow into a single
# timestamped report, and prints a quick summary with the worst offenders
# highlighted to the terminal.
#
# Usage:
#   chmod +x boot-diagnostics.sh
#   ./boot-diagnostics.sh            # normal run
#   sudo ./boot-diagnostics.sh       # recommended: includes journal + fstab checks
#
set -uo pipefail

REPORT_DIR="${HOME}/boot-diagnostics"
TIMESTAMP="$(date +%Y-%m-%d_%H-%M-%S)"
REPORT="${REPORT_DIR}/boot-report_${TIMESTAMP}.txt"

BOLD=$(tput bold 2>/dev/null || true)
RED=$(tput setaf 1 2>/dev/null || true)
YELLOW=$(tput setaf 3 2>/dev/null || true)
GREEN=$(tput setaf 2 2>/dev/null || true)
RESET=$(tput sgr0 2>/dev/null || true)

mkdir -p "$REPORT_DIR"

log()     { echo -e "$1" | tee -a "$REPORT"; }
section() {
    {
        echo ""
        echo "=============================================================="
        echo "  $1"
        echo "=============================================================="
    } | tee -a "$REPORT"
}
run() {
    # run "description" command args...
    local desc="$1"; shift
    {
        echo ""
        echo "--- $desc"
        echo "\$ $*"
    } >> "$REPORT"
    "$@" >> "$REPORT" 2>&1 || echo "(command failed or returned non-zero)" >> "$REPORT"
}

# ---------------------------------------------------------------------------
# Helpers for the deeper checks. These are shell functions rather than
# `bash -c` one-liners so that run() can call them directly.
# ---------------------------------------------------------------------------

GAP_MIN=1.0     # report journal gaps at least this many seconds long

# Monotonic second past which we stop looking. Gaps after the desktop is up are
# just idle uptime, not boot stalls.
boot_cutoff() {
    local us
    us=$(systemctl show graphical.target -p ActiveEnterTimestampMonotonic --value 2>/dev/null)
    if [[ "$us" =~ ^[0-9]+$ ]] && (( us > 0 )); then
        awk -v u="$us" 'BEGIN { printf "%.0f", (u / 1000000) + 15 }'
    else
        echo 180
    fi
}

# The single most useful check: find stretches where the journal goes quiet.
# A slow boot with no slow *unit* is almost always a silent gap — something
# blocking in a kernel probe or udev worker, which never shows up in `blame`.
silent_gaps() {
    local cutoff; cutoff=$(boot_cutoff)
    echo "Scanning boot journal up to ${cutoff}s, reporting gaps >= ${GAP_MIN}s."
    echo "The lines bracketing a gap are the best clue to what was blocking."
    journalctl -b -o short-monotonic --no-pager 2>/dev/null | awk -v cutoff="$cutoff" -v minlen="$GAP_MIN" '
        match($0, /^\[[ ]*[0-9]+\.[0-9]+\]/) {
            t = substr($0, RSTART + 1, RLENGTH - 2); gsub(/ /, "", t); t += 0
            if (t > cutoff) exit
            if (prev != "" && t - prevt >= minlen) {
                n++
                printf "\nGAP of %.1fs  (%.3fs -> %.3fs)\n", t - prevt, prevt, t
                printf "   last before: %s\n", prev
                printf "   first after: %s\n", $0
            }
            prevt = t; prev = $0
        }
        END {
            if (prevt == 0) print "(no monotonic journal data — is the journal persistent?)"
            else if (n == 0) printf "\nNo gaps >= %ss. The time is going somewhere that logs as it goes.\n", minlen
        }
    '
    return 0    # awk exits early at the cutoff, which trips pipefail
}

# Kernel/udev retry loops repeat the same message with different numbers in it.
# Normalising digits collapses them so the loop becomes visible as a count.
# A high count over a long span is a probe that kept failing and retrying.
repeated_msgs() {
    local cutoff; cutoff=$(boot_cutoff)
    echo "Messages repeated 3+ times over a span of 1s or more, longest span first."
    echo "Sorted by span, not count: a burst of 40 identical PCI lines in 20ms is"
    echo "just enumeration, while 3 lines spread over 10s is a retry loop stalling"
    echo "the boot. Short bursts are filtered out entirely."
    echo ""
    journalctl -b -o short-monotonic --no-pager 2>/dev/null | awk -v cutoff="$cutoff" '
        match($0, /^\[[ ]*[0-9]+\.[0-9]+\]/) {
            t = substr($0, RSTART + 1, RLENGTH - 2); gsub(/ /, "", t); t += 0
            if (t > cutoff) exit
            msg = substr($0, RSTART + RLENGTH + 1)
            sub(/^[^ ]+ /, "", msg)         # drop hostname
            # Only kernel and udev-side messages: this is about hardware probes
            # that stall. systemd condition-checks and daemon chatter repeat
            # across the initrd/rootfs boundary and would bury the real signal.
            if (msg !~ /^kernel:/ && msg !~ /udev/ && msg !~ /probe/) next
            gsub(/[0-9]+/, "N", msg)        # collapse pids, ports, counters
            count[msg]++
            if (!(msg in first)) first[msg] = t
            last[msg] = t
        }
        END {
            for (m in count) {
                span = last[m] - first[m]
                if (count[m] >= 3 && span >= 1.0)
                    printf "%.1f\t%4d x  [%8.3fs -> %8.3fs, span %6.1fs]  %s\n", \
                        span, count[m], first[m], last[m], span, m
            }
        }
    ' | sort -rn | cut -f2- | head -n 20
    return 0    # head closing the pipe trips pipefail; not a real failure
}

# Boot loader config. systemd-boot, Limine (CachyOS default) and GRUB all park
# a menu timeout somewhere different, and it lands in the "loader" number that
# systemd-analyze reports.
bootloader_info() {
    local product f found=0
    product=$(bootctl status 2>/dev/null | awk -F': *' '/Product:/ { print $2; exit }')
    echo "Detected boot loader: ${product:-unknown (bootctl reported nothing)}"
    echo ""

    if [[ ! -r /boot ]]; then
        echo "/boot is not readable by the current user — it is commonly vfat"
        echo "mounted umask=0077. Re-run with sudo; this is the one section that"
        echo "genuinely needs root."
        echo ""
    fi

    for f in /boot/limine.conf /boot/limine.cfg /boot/EFI/limine/limine.conf \
             /efi/limine.conf /boot/loader/loader.conf; do
        [[ -r "$f" ]] || continue
        found=1
        echo "--- $f"
        grep -iE '^[[:space:]]*(timeout|default|timeout_style)' "$f" \
            || echo "(no timeout directive — both Limine and systemd-boot default to 5s)"
        echo ""
    done

    if [[ -r /boot/loader/entries ]]; then
        found=1
        echo "--- systemd-boot entries"
        ls /boot/loader/entries/
        echo ""
    fi

    if [[ -r /etc/default/grub ]]; then
        found=1
        echo "--- /etc/default/grub"
        grep -E '^GRUB_TIMEOUT' /etc/default/grub
        echo ""
    fi

    (( found == 0 )) && echo "No readable boot loader config found."
    return 0
}

# ---------------------------------------------------------------------------
echo "${BOLD}CachyOS / Arch Boot Diagnostics${RESET}"
echo "Report will be saved to: ${BOLD}${REPORT}${RESET}"
echo ""

if [[ $EUID -ne 0 ]]; then
    echo "${YELLOW}Note: running without root. Journal errors and some checks may be incomplete."
    echo "Re-run with sudo for a full report.${RESET}"
    echo ""
fi

# ---------------------------------------------------------------------------
section "SYSTEM INFO"
run "OS release"        cat /etc/os-release
run "Kernel"            uname -a
run "Kernel cmdline"    cat /proc/cmdline
run "Uptime / boots"    uptime

# ---------------------------------------------------------------------------
section "BOOT LOADER (menu timeout lands in the 'loader' number)"
run "Boot loader config" bootloader_info

# ---------------------------------------------------------------------------
section "OVERALL BOOT TIME (systemd-analyze)"
run "Total boot time"   systemd-analyze time

# Parse firmware/loader/kernel/userspace for the summary later
ANALYZE_TIME="$(systemd-analyze time 2>/dev/null || true)"

# ---------------------------------------------------------------------------
section "TOP 25 SLOWEST UNITS (systemd-analyze blame)"
run "Slowest units"     bash -c 'systemd-analyze blame | head -n 25'

# ---------------------------------------------------------------------------
section "CRITICAL CHAIN (what actually delays reaching the target)"
run "Critical chain"    systemd-analyze critical-chain
run "Critical chain: graphical.target" systemd-analyze critical-chain graphical.target

# ---------------------------------------------------------------------------
section "FAILED / DEGRADED UNITS"
run "Failed units"      systemctl --failed --no-pager
run "System state"      systemctl is-system-running

# ---------------------------------------------------------------------------
section "JOURNAL: ERRORS AND WARNINGS FROM CURRENT BOOT"
run "Boot errors (priority err and worse)" journalctl -b -p err --no-pager
run "Timeouts / slow messages in journal"  bash -c "journalctl -b --no-pager | grep -iE 'timed out|timeout|taking longer|taking a long time|slow|waiting for|failed to start|unable to retrieve|unable to |retrying|giving up|deferred probe|probe deferred|error -[0-9]+|link is not ready|no carrier|Device setup in|resetting (device|port|link)|failed with error' | head -n 60"

# ---------------------------------------------------------------------------
section "SILENT GAPS (time the journal cannot account for)"
run "Journal gaps during boot" silent_gaps

# ---------------------------------------------------------------------------
section "REPEATED MESSAGES (retry loops)"
run "Repeated kernel/udev messages" repeated_msgs

# ---------------------------------------------------------------------------
section "COMMON SLOW-BOOT CULPRITS"

# 1. NetworkManager-wait-online / systemd-networkd-wait-online
run "wait-online services status" bash -c '
for u in NetworkManager-wait-online.service systemd-networkd-wait-online.service; do
    state=$(systemctl is-enabled "$u" 2>/dev/null)
    echo "$u: ${state:-not present}"
done'

# 2. fstab entries that can hang boot (network mounts / missing nofail)
run "fstab review (look for network mounts or devices without nofail)" bash -c '
grep -vE "^\s*#|^\s*$" /etc/fstab | while read -r line; do
    echo "$line"
    if echo "$line" | grep -qE "nfs|cifs|smb|sshfs" && ! echo "$line" | grep -q "nofail"; then
        echo "   ^ WARNING: network mount without nofail/x-systemd.automount — can stall boot"
    fi
done'

# 3. Swap / resume issues (a wrong resume= hook is a classic multi-second hang)
run "Swap devices"      swapon --show
run "resume= in cmdline" bash -c 'grep -o "resume=[^ ]*" /proc/cmdline || echo "no resume parameter set"'
run "mkinitcpio hooks"  bash -c 'grep -E "^HOOKS=" /etc/mkinitcpio.conf 2>/dev/null || echo "mkinitcpio.conf not readable (or using dracut)"'

# 4. Enabled services — anything unusual?
run "All enabled services" bash -c 'systemctl list-unit-files --state=enabled --no-pager | head -n 60'

# 5. udev settle (slow hardware probing)
run "udev settle status" bash -c 'systemctl status systemd-udev-settle.service --no-pager || true'

# 6. TPM / firmware delays show up before systemd — check firmware time
run "Firmware + loader breakdown" bash -c 'systemd-analyze time | tr "," "\n"'

# ---------------------------------------------------------------------------
section "BOOT TIME HISTORY (last 10 boots, needs persistent journal)"
run "Previous boots"    bash -c 'journalctl --list-boots --no-pager | tail -n 10'

# ---------------------------------------------------------------------------
section "SVG BOOT CHART"
if systemd-analyze plot > "${REPORT_DIR}/boot-plot_${TIMESTAMP}.svg" 2>/dev/null; then
    log "Boot chart saved to: ${REPORT_DIR}/boot-plot_${TIMESTAMP}.svg"
    log "Open it in a browser — the longest bars are your bottlenecks."
else
    log "Could not generate boot plot."
fi

# ---------------------------------------------------------------------------
# TERMINAL SUMMARY
# ---------------------------------------------------------------------------
echo ""
echo "${BOLD}=================== QUICK SUMMARY ===================${RESET}"
echo ""
echo "${BOLD}Total boot time:${RESET}"
echo "  ${ANALYZE_TIME:-unavailable}"
echo ""

echo "${BOLD}Top 5 slowest units:${RESET}"
systemd-analyze blame 2>/dev/null | head -n 5 | while read -r line; do
    # Highlight anything over ~5s in red, over ~2s in yellow
    t=$(echo "$line" | awk '{print $1}')
    if echo "$t" | grep -qE '^([1-9][0-9]+(\.[0-9]+)?s|[0-9]+min)'; then
        echo "  ${RED}${line}${RESET}"
    elif echo "$t" | grep -qE '^[5-9](\.[0-9]+)?s'; then
        echo "  ${RED}${line}${RESET}"
    elif echo "$t" | grep -qE '^[2-4](\.[0-9]+)?s'; then
        echo "  ${YELLOW}${line}${RESET}"
    else
        echo "  ${GREEN}${line}${RESET}"
    fi
done
echo ""

echo "${BOLD}Largest silent gap:${RESET}"
TOP_GAP=$(silent_gaps 2>/dev/null | grep '^GAP of' | sort -t' ' -k3 -rn | head -n 1)
if [[ -n "$TOP_GAP" ]]; then
    echo "  ${RED}${TOP_GAP}${RESET}"
    echo "  Nothing logged here — check the SILENT GAPS section for the"
    echo "  lines on either side. This beats 'blame' for finding real stalls."
else
    echo "  ${GREEN}None — no unexplained time during boot.${RESET}"
fi
echo ""

FAILED_COUNT=$(systemctl --failed --no-legend 2>/dev/null | wc -l)
if [[ "$FAILED_COUNT" -gt 0 ]]; then
    echo "${RED}${BOLD}${FAILED_COUNT} failed unit(s) detected${RESET} — see FAILED UNITS section in the report."
else
    echo "${GREEN}No failed units.${RESET}"
fi
echo ""
echo "Full report: ${BOLD}${REPORT}${RESET}"
echo ""
echo "${BOLD}Common fixes to consider (check the report first):${RESET}"
echo "  • NetworkManager-wait-online slow  -> systemctl disable NetworkManager-wait-online.service"
echo "  • Wrong/missing resume= parameter  -> fix kernel cmdline or remove 'resume' hook, rebuild initramfs"
echo "  • Network mounts in fstab          -> add 'nofail,x-systemd.automount' options"
echo "  • Long firmware time               -> check BIOS settings (fast boot, disable unused devices)"
echo "  • Slow initrd                      -> switch mkinitcpio compression to zstd, trim HOOKS"
