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
run "Boot loader entries (if systemd-boot)" bash -c 'ls /boot/loader/entries/ 2>/dev/null || echo "not using systemd-boot or /boot not readable"'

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
run "Timeouts / slow messages in journal"  bash -c "journalctl -b --no-pager | grep -iE 'timed out|timeout|taking longer|slow|waiting for|failed to start' | head -n 40"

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
run "udev settle status" systemctl status systemd-udev-settle.service --no-pager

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
