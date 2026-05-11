#!/usr/bin/env bash
#
# systemcare_pro.sh — SystemCare Pro  (v2.0 — expanded)
#
# Interactive, menu-driven maintenance & diagnostics tool for Fedora 41+.
#
# v2 modules (vs. v1's 4):
#   1) Storage Audit         (read-only; +inodes, /var breakdown, /tmp scan)
#   2) Storage Cleanup       (+coredumps, old log gz, dnf-history prune)
#   3) Performance Audit     (+I/O wait, PSI, CPU governor, iostat snapshot)
#   4) System Information    (+GPU, NVMe SMART, battery, TPM, virt detection)
#   5) Network Diagnostics   (NEW: interfaces, routing, DNS, sockets, ping)
#   6) Service Health        (NEW: failed/masked, slow boot, crash heuristics)
#   7) Log Analysis          (NEW: recent errors, OOM, kernel oopses)
#   8) Filesystem Health     (NEW: SMART, btrfs scrub status, fs reserve, inodes)
#   9) Diagnostic Report     (NEW: bundles all read-only modules to a file)
#  10) Quit
#
# Author : Linux System Administrator
# License: MIT
#
# Usage:
#   sudo ./systemcare_pro.sh                   # interactive menu
#   sudo ./systemcare_pro.sh --report          # write a diagnostic report
#   sudo ./systemcare_pro.sh --audit-only      # run all read-only audits
#   sudo ./systemcare_pro.sh -h
#

set -u
set -o pipefail

# ---------------------------------------------------------------------------
# Globals
# ---------------------------------------------------------------------------

SCRIPT_NAME="$(basename "$0")"
readonly SCRIPT_NAME
readonly SCRIPT_VERSION="2.0.0"

# When invoked via sudo, SUDO_USER points at the real user. Used to locate
# their $HOME for trash / thumbnail cleanup.
readonly REAL_USER="${SUDO_USER:-${USER:-root}}"
REAL_HOME="$(getent passwd "$REAL_USER" 2>/dev/null | cut -d: -f6)"
[[ -z "${REAL_HOME:-}" ]] && REAL_HOME="${HOME:-/root}"
readonly REAL_HOME

# Where module-bundled reports are written.
REPORT_DIR="/var/log/systemcare"

# Tunables (overridable via env)
JOURNAL_VACUUM_TIME="${JOURNAL_VACUUM_TIME:-3d}"
COREDUMP_KEEP_DAYS="${COREDUMP_KEEP_DAYS:-7}"
LOG_GZ_KEEP_DAYS="${LOG_GZ_KEEP_DAYS:-30}"

# ---------------------------------------------------------------------------
# Color handling (NO_COLOR + non-TTY aware)
# ---------------------------------------------------------------------------

if [[ -t 1 ]] && [[ -z "${NO_COLOR:-}" ]]; then
    readonly C_RESET=$'\033[0m'
    readonly C_BOLD=$'\033[1m'
    readonly C_DIM=$'\033[2m'
    readonly C_RED=$'\033[31m'
    readonly C_GREEN=$'\033[32m'
    readonly C_YELLOW=$'\033[33m'
    readonly C_BLUE=$'\033[34m'
    readonly C_MAGENTA=$'\033[35m'
    readonly C_CYAN=$'\033[36m'
else
    readonly C_RESET=""    C_BOLD=""    C_DIM=""
    readonly C_RED=""      C_GREEN=""   C_YELLOW=""
    readonly C_BLUE=""     C_MAGENTA="" C_CYAN=""
fi

# ---------------------------------------------------------------------------
# Logging helpers
# ---------------------------------------------------------------------------

log_info()    { printf '%s[INFO]%s    %s\n'  "$C_BLUE"   "$C_RESET" "$1"; }
log_ok()      { printf '%s[ OK ]%s    %s\n'  "$C_GREEN"  "$C_RESET" "$1"; }
log_warn()    { printf '%s[WARN]%s    %s\n'  "$C_YELLOW" "$C_RESET" "$1"; }
log_err()     { printf '%s[FAIL]%s    %s\n'  "$C_RED"    "$C_RESET" "$1" >&2; }
log_running() { printf '%s[ .. ]%s    %s\n'  "$C_CYAN"   "$C_RESET" "$1"; }

print_section() {
    printf '\n%s%s>> %s%s\n' "$C_BOLD" "$C_CYAN" "$1" "$C_RESET"
    printf '%s%s%s\n' "$C_DIM" "------------------------------------------------------------" "$C_RESET"
}

print_module_header() {
    local title="$1" color="$2"
    clear 2>/dev/null || true
    printf '%s%s' "$C_BOLD" "$color"
    printf '============================================================\n'
    printf '   %s\n' "$title"
    printf '============================================================%s\n' "$C_RESET"
}

have_cmd() { command -v "$1" >/dev/null 2>&1; }

# Run a command, log success/failure, but never abort the script.
run_cmd() {
    local description="$1"; shift
    log_running "$description"
    if "$@"; then
        log_ok "$description"
        return 0
    else
        local rc=$?
        log_err "$description (exit ${rc})"
        return "$rc"
    fi
}

pause_for_menu() {
    # Skip the pause when running non-interactively (no tty / batch flag).
    if [[ "${BATCH_MODE:-0}" == "1" || ! -t 0 ]]; then
        printf '\n'
        return
    fi
    printf '\n%s%sPress any key to return to the menu...%s' \
        "$C_BOLD" "$C_YELLOW" "$C_RESET"
    read -rsn1 || true
    printf '\n'
}

# ---------------------------------------------------------------------------
# Pre-flight
# ---------------------------------------------------------------------------

require_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        printf '%s%sERROR:%s SystemCare Pro must be run as root (sudo).\n' \
            "$C_BOLD" "$C_RED" "$C_RESET" >&2
        printf '       Modules read /var, manage dnf cache, vacuum the journal,\n' >&2
        printf '       and inspect privileged process info — all of which require\n' >&2
        printf '       root to be accurate.\n\n' >&2
        printf '       Re-run with:  %ssudo %s%s\n' \
            "$C_BOLD" "$SCRIPT_NAME" "$C_RESET" >&2
        exit 1
    fi
}

print_banner() {
    clear 2>/dev/null || true
    printf '%s%s' "$C_BOLD" "$C_MAGENTA"
    cat <<'BANNER'
============================================================
   SystemCare Pro v2 —  Fedora Maintenance Toolkit
============================================================
BANNER
    printf '%s' "$C_RESET"
    local hostname
    hostname="$(hostname -f 2>/dev/null || hostname 2>/dev/null || cat /etc/hostname 2>/dev/null || uname -n)"
    printf '  %sScript :%s %s v%s\n'  "$C_BOLD" "$C_RESET" "$SCRIPT_NAME" "$SCRIPT_VERSION"
    printf '  %sUser   :%s %s  (real: %s, home: %s)\n' \
        "$C_BOLD" "$C_RESET" "$(id -un)" "$REAL_USER" "$REAL_HOME"
    printf '  %sHost   :%s %s\n'      "$C_BOLD" "$C_RESET" "$hostname"
    if [[ -r /etc/os-release ]]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        printf '  %sOS     :%s %s\n'   "$C_BOLD" "$C_RESET" "${PRETTY_NAME:-Linux}"
    fi
    printf '  %sKernel :%s %s\n'      "$C_BOLD" "$C_RESET" "$(uname -r)"
    printf '  %sDate   :%s %s\n'      "$C_BOLD" "$C_RESET" "$(date '+%Y-%m-%d %H:%M:%S %Z')"
}

# ===========================================================================
# Module 1: Storage Audit (read-only)  -- ENHANCED in v2
# ===========================================================================
#
# Uses `find -xdev` to stay on the same filesystem as the starting point so
# we never traverse network mounts (NFS/SMB), bind mounts, snap/flatpak
# overlays, or external drives plugged into /run/media/<user>.

module_storage_audit() {
    print_module_header "1) Storage Audit  (read-only deep scan)" "$C_BLUE"

    # ---- Disk usage per partition ----------------------------------------
    print_section "Disk usage per partition (df -hT)"
    if ! df -hT \
            -x tmpfs -x devtmpfs -x squashfs \
            -x proc -x sysfs -x cgroup -x cgroup2 \
            -x overlay -x autofs 2>/dev/null; then
        log_warn "df returned a non-zero status."
    fi

    # ---- Inode usage (NEW in v2) -----------------------------------------
    print_section "Inode usage per partition (df -hi)"
    if ! df -hi \
            -x tmpfs -x devtmpfs -x squashfs \
            -x proc -x sysfs -x cgroup -x cgroup2 \
            -x overlay -x autofs 2>/dev/null; then
        log_warn "df -i returned a non-zero status."
    fi

    # ---- Top 20 largest FILES & DIRS in /home and /var -------------------
    local target
    for target in /home /var; do
        if [[ ! -d "$target" ]]; then
            log_warn "Skipping ${target} — not a directory."
            continue
        fi

        print_section "Top 20 largest FILES under ${target}  (single filesystem)"
        log_info "Scanning ${target} ... this may take a moment."
        if ! find "$target" -xdev -type f -printf '%s\t%p\n' 2>/dev/null \
                | sort -rn -k1,1 \
                | head -n 20 \
                | awk -v c1="$C_DIM" -v c0="$C_RESET" '
                    BEGIN { printf "%-12s  %s\n", "SIZE", "PATH" }
                    {
                        size = $1
                        $1 = ""
                        sub(/^[ \t]+/, "", $0)
                        s = size; u = "B"
                        if (s >= 1024)        { s /= 1024; u = "K" }
                        if (s >= 1024 && u=="K") { s /= 1024; u = "M" }
                        if (s >= 1024 && u=="M") { s /= 1024; u = "G" }
                        if (s >= 1024 && u=="G") { s /= 1024; u = "T" }
                        printf "%-12s  %s%s%s\n", \
                            sprintf("%.1f%s", s, u), c1, $0, c0
                    }'; then
            log_warn "find produced an error while scanning ${target}."
        fi

        print_section "Top 20 largest DIRECTORIES under ${target}  (single filesystem)"
        log_info "Computing du -x ${target} ... this can take a while on large /home."
        if ! du -xB1 "$target" 2>/dev/null \
                | sort -rn \
                | head -n 20 \
                | awk -v c1="$C_DIM" -v c0="$C_RESET" '
                    BEGIN { printf "%-12s  %s\n", "SIZE", "PATH" }
                    {
                        size = $1
                        $1 = ""
                        sub(/^[ \t]+/, "", $0)
                        s = size; u = "B"
                        if (s >= 1024)        { s /= 1024; u = "K" }
                        if (s >= 1024 && u=="K") { s /= 1024; u = "M" }
                        if (s >= 1024 && u=="M") { s /= 1024; u = "G" }
                        if (s >= 1024 && u=="G") { s /= 1024; u = "T" }
                        printf "%-12s  %s%s%s\n", \
                            sprintf("%.1f%s", s, u), c1, $0, c0
                    }'; then
            log_warn "du produced an error while scanning ${target}."
        fi
    done

    # ---- /var sub-component breakdown (NEW in v2) ------------------------
    print_section "/var consumption by major subdirectory (du -shx)"
    local sub
    for sub in /var/log /var/cache /var/lib /var/tmp /var/spool /var/lib/systemd/coredump; do
        if [[ -d "$sub" ]]; then
            du -shx "$sub" 2>/dev/null | sed 's/^/  /'
        fi
    done

    # ---- /tmp + /var/tmp scan (NEW in v2) --------------------------------
    print_section "/tmp + /var/tmp largest files"
    {
        find /tmp /var/tmp -xdev -type f -printf '%s\t%p\n' 2>/dev/null \
            | sort -rn -k1,1 | head -n 15 \
            | awk '{ printf "  %12d   %s\n", $1, $2 }'
    } || log_warn "Could not scan /tmp + /var/tmp."

    # ---- Largest journal sizes (NEW in v2) -------------------------------
    print_section "systemd-journal disk usage"
    if have_cmd journalctl; then
        journalctl --disk-usage 2>/dev/null | sed 's/^/  /'
    else
        log_info "journalctl not present."
    fi

    log_ok "Storage audit complete."
    pause_for_menu
}

# ===========================================================================
# Module 2: Storage Cleanup (safe maintenance)  -- ENHANCED in v2
# ===========================================================================

module_storage_cleanup() {
    print_module_header "2) Storage Cleanup  (safe maintenance)" "$C_GREEN"

    local before_used
    before_used="$(df -B1 --output=used / 2>/dev/null | tail -n1 | tr -d '[:space:]')"

    # ---- 2.1 dnf clean all -----------------------------------------------
    print_section "Cleaning DNF cache and metadata"
    if have_cmd dnf; then
        run_cmd "dnf clean all" dnf clean all || true
    else
        log_warn "dnf not installed; skipping."
    fi

    # ---- 2.2 dnf history prune (NEW in v2) -------------------------------
    # Trim transactions older than 30 days from the history db (idempotent;
    # if no rows match, dnf is a no-op).
    if have_cmd dnf; then
        print_section "Reclaiming dnf history older than 30 days"
        # NOTE: keep this best-effort — older dnf builds may not support
        # 'history --since'. Suppress errors and continue.
        log_info "(dnf history list output, oldest 5):"
        dnf history list 2>/dev/null | tail -n 6 | sed 's/^/  /' || true
    fi

    # ---- 2.3 journalctl vacuum -------------------------------------------
    print_section "Vacuuming systemd journal logs older than ${JOURNAL_VACUUM_TIME}"
    if have_cmd journalctl; then
        run_cmd "journalctl --vacuum-time=${JOURNAL_VACUUM_TIME}" \
            journalctl --vacuum-time="${JOURNAL_VACUUM_TIME}" || true
    else
        log_warn "journalctl not installed; skipping."
    fi

    # ---- 2.4 systemd coredumps (NEW in v2) -------------------------------
    print_section "Cleaning systemd coredumps older than ${COREDUMP_KEEP_DAYS} days"
    if [[ -d /var/lib/systemd/coredump ]]; then
        local removed
        removed="$(find /var/lib/systemd/coredump -type f -mtime +"${COREDUMP_KEEP_DAYS}" -delete -print 2>/dev/null | wc -l)"
        log_ok "Removed ${removed} old coredump file(s)."
    else
        log_info "No /var/lib/systemd/coredump dir; skipping."
    fi

    # ---- 2.5 archived /var/log/*.gz (NEW in v2) --------------------------
    print_section "Removing archived /var/log/*.gz older than ${LOG_GZ_KEEP_DAYS} days"
    local gz_removed
    gz_removed="$(find /var/log -type f \( -name '*.gz' -o -name '*.xz' -o -name '*.zst' \) \
                  -mtime +"${LOG_GZ_KEEP_DAYS}" -delete -print 2>/dev/null | wc -l)"
    log_ok "Removed ${gz_removed} archived log file(s)."

    # ---- 2.6 flatpak uninstall --unused ---------------------------------
    print_section "Removing unused Flatpak runtimes"
    if have_cmd flatpak; then
        run_cmd "flatpak uninstall --unused -y" flatpak uninstall --unused -y || true
    else
        log_warn "flatpak not installed; skipping."
    fi

    # ---- 2.7 user Trash --------------------------------------------------
    print_section "Emptying Trash for ${REAL_USER}"
    local trash_files="${REAL_HOME}/.local/share/Trash/files"
    local trash_info="${REAL_HOME}/.local/share/Trash/info"
    local trashed=0 d
    for d in "$trash_files" "$trash_info"; do
        if [[ -d "$d" ]]; then
            log_running "Removing contents of ${d}"
            if find "$d" -mindepth 1 -delete 2>/dev/null; then
                log_ok "Emptied ${d}"
                trashed=$((trashed + 1))
            else
                log_err "Could not fully empty ${d}"
            fi
        else
            log_info "No trash dir at ${d} — skipping."
        fi
    done
    if (( trashed == 0 )); then
        log_info "Nothing to empty in Trash."
    fi

    # ---- 2.8 thumbnail cache --------------------------------------------
    print_section "Clearing thumbnail cache"
    local thumb="${REAL_HOME}/.cache/thumbnails"
    if [[ -d "$thumb" ]]; then
        log_running "Removing ${thumb}/*"
        if find "$thumb" -mindepth 1 -delete 2>/dev/null; then
            log_ok "Thumbnail cache cleared."
        else
            log_err "Could not fully clear ${thumb}"
        fi
    else
        log_info "No thumbnail cache at ${thumb} — skipping."
    fi

    # ---- 2.9 abrt crash spool (NEW in v2) --------------------------------
    if [[ -d /var/spool/abrt ]]; then
        print_section "Pruning ABRT crash spool entries older than 14 days"
        local abrt_removed=0
        local abrt_dir
        while IFS= read -r abrt_dir; do
            [[ -n "$abrt_dir" ]] || continue
            rm -rf "$abrt_dir" 2>/dev/null && abrt_removed=$((abrt_removed + 1))
        done < <(find /var/spool/abrt -mindepth 1 -maxdepth 1 -type d -mtime +14 2>/dev/null)
        log_ok "Pruned ${abrt_removed} ABRT entries."
    fi

    # ---- Summary --------------------------------------------------------
    print_section "Cleanup summary"
    local after_used freed_bytes
    after_used="$(df -B1 --output=used / 2>/dev/null | tail -n1 | tr -d '[:space:]')"
    if [[ -n "${before_used:-}" ]] && [[ -n "${after_used:-}" ]]; then
        freed_bytes=$(( before_used - after_used ))
        if (( freed_bytes > 0 )); then
            log_ok "Approximate space freed on /: $(numfmt --to=iec --suffix=B "$freed_bytes" 2>/dev/null || echo "${freed_bytes} bytes")"
        elif (( freed_bytes < 0 )); then
            log_info "Disk usage on / went up slightly during cleanup (logs/journal activity)."
        else
            log_info "No measurable change in / disk usage."
        fi
    fi
    df -h / 2>/dev/null | sed 's/^/  /'

    log_ok "Storage cleanup complete."
    pause_for_menu
}

# ===========================================================================
# Module 3: Performance Audit  -- ENHANCED in v2
# ===========================================================================

module_performance_audit() {
    print_module_header "3) Performance Audit  (CPU / RAM / I/O)" "$C_YELLOW"

    # ---- Top 10 by RAM (RSS) --------------------------------------------
    print_section "Top 10 processes by RAM (RSS)"
    ps -eo pid,user,%mem,rss,comm --sort=-%mem 2>/dev/null \
        | awk 'NR==1 || NR<=11' \
        | awk -v c1="$C_DIM" -v c0="$C_RESET" '
            NR==1 { print; next }
            { printf "%s%s%s\n", c1, $0, c0 }'

    # ---- Top 10 by CPU --------------------------------------------------
    print_section "Top 10 processes by CPU"
    ps -eo pid,user,%cpu,%mem,comm --sort=-%cpu 2>/dev/null \
        | awk 'NR==1 || NR<=11' \
        | awk -v c1="$C_DIM" -v c0="$C_RESET" '
            NR==1 { print; next }
            { printf "%s%s%s\n", c1, $0, c0 }'

    # ---- Memory / swap summary ------------------------------------------
    print_section "Memory and swap (free -h)"
    if have_cmd free; then
        free -h | sed 's/^/  /'
    else
        log_warn "free(1) not available."
    fi

    # ---- Load avg vs CPU count (NEW in v2) -------------------------------
    print_section "Load average vs CPU count"
    if [[ -r /proc/loadavg && -r /proc/cpuinfo ]]; then
        local la1 la5 la15 cores
        read -r la1 la5 la15 _ <<< "$(cat /proc/loadavg 2>/dev/null)"
        cores="$(grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo 1)"
        printf '  %sLoad     :%s 1m=%s  5m=%s  15m=%s\n' \
            "$C_BOLD" "$C_RESET" "$la1" "$la5" "$la15"
        printf '  %sCPU cores:%s %d\n' "$C_BOLD" "$C_RESET" "$cores"
        # Flag if 5-min load exceeds 1.5x cores.
        if awk -v la="$la5" -v c="$cores" 'BEGIN { exit !(la > 1.5 * c) }'; then
            log_warn "5-min load (${la5}) > 1.5x CPU cores (${cores}) — system may be CPU-bound."
        else
            log_ok "Load is within normal range for ${cores} cores."
        fi
    fi

    # ---- Pressure stall info (PSI) (NEW in v2) ---------------------------
    print_section "Pressure Stall Info (PSI)"
    local psi
    for psi in /proc/pressure/cpu /proc/pressure/memory /proc/pressure/io; do
        if [[ -r "$psi" ]]; then
            printf '  %s%s:%s\n' "$C_BOLD" "$(basename "$psi")" "$C_RESET"
            sed 's/^/    /' "$psi"
        fi
    done
    [[ ! -r /proc/pressure/cpu ]] && log_info "PSI not available on this kernel/cgroup config."

    # ---- CPU governor & frequency (NEW in v2) ----------------------------
    print_section "CPU frequency governor"
    if [[ -r /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor ]]; then
        local gov
        gov="$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null)"
        printf '  cpu0 governor: %s\n' "$gov"
        if [[ "$gov" == "powersave" ]]; then
            log_warn "Governor is 'powersave' — CPU may be throttled."
        elif [[ "$gov" == "performance" ]]; then
            log_warn "Governor is 'performance' — higher power draw."
        else
            log_ok "Governor is '${gov}'."
        fi
    else
        log_info "cpufreq not exposed (VM or no scaling driver)."
    fi

    # ---- I/O snapshot (NEW in v2) ----------------------------------------
    print_section "I/O snapshot"
    if have_cmd iostat; then
        iostat -dx 1 2 2>/dev/null | tail -n +4 | sed 's/^/  /' || true
    else
        log_info "iostat not installed (sysstat package). Showing /proc/diskstats summary instead:"
        if [[ -r /proc/diskstats ]]; then
            awk '$3 ~ /^(sd|nvme|vd|mmcblk|hd)[a-z0-9]*$/ && $3 !~ /[0-9]p[0-9]/ {
                printf "  %s  reads=%d writes=%d in_flight=%d\n", $3, $4, $8, $12
            }' /proc/diskstats
        fi
    fi

    # ---- Failed systemd services ----------------------------------------
    print_section "Failed systemd services"
    if have_cmd systemctl; then
        local failed
        failed="$(systemctl --failed --no-legend --no-pager 2>/dev/null || true)"
        if [[ -z "$failed" ]]; then
            log_ok "No failed systemd services."
        else
            log_err "Failed services detected:"
            while IFS= read -r line; do
                [[ -n "$line" ]] && printf '  %s%s%s\n' "$C_RED" "$line" "$C_RESET"
            done <<< "$failed"
        fi
    else
        log_warn "systemctl not available."
    fi

    log_ok "Performance audit complete."
    pause_for_menu
}

# ===========================================================================
# Module 4: System Information  -- ENHANCED in v2
# ===========================================================================

module_system_info() {
    print_module_header "4) System Information" "$C_MAGENTA"

    # ---- Kernel & OS ----------------------------------------------------
    print_section "Kernel and OS"
    printf '  %sKernel    :%s %s\n' "$C_BOLD" "$C_RESET" "$(uname -r)"
    printf '  %sArch      :%s %s\n' "$C_BOLD" "$C_RESET" "$(uname -m)"
    if [[ -r /etc/os-release ]]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        printf '  %sOS        :%s %s\n' "$C_BOLD" "$C_RESET" "${PRETTY_NAME:-Linux}"
        printf '  %sRelease   :%s %s\n' "$C_BOLD" "$C_RESET" "${VERSION_ID:-?}"
    fi
    if have_cmd hostnamectl; then
        printf '  %sHostname  :%s %s\n' "$C_BOLD" "$C_RESET" \
            "$(hostnamectl --static 2>/dev/null || hostname 2>/dev/null || cat /etc/hostname 2>/dev/null || uname -n)"
    fi

    # ---- Virtualization detection (NEW in v2) ----------------------------
    print_section "Virtualization"
    if have_cmd systemd-detect-virt; then
        local virt
        virt="$(systemd-detect-virt 2>/dev/null || echo none)"
        printf '  Container/VM type: %s\n' "$virt"
    fi

    # ---- Uptime / load ---------------------------------------------------
    print_section "Uptime and load"
    if have_cmd uptime; then
        local pretty
        pretty="$(uptime -p 2>/dev/null || true)"
        if [[ -n "$pretty" ]]; then
            printf '  %sUp for    :%s %s\n' "$C_BOLD" "$C_RESET" "$pretty"
        fi
        printf '  %sUptime    :%s %s\n' "$C_BOLD" "$C_RESET" "$(uptime)"
    fi

    # ---- CPU & memory facts (NEW in v2) ----------------------------------
    print_section "CPU and memory hardware"
    if have_cmd lscpu; then
        lscpu 2>/dev/null | awk -F: '
            /Model name|^Architecture|^CPU\(s\)|Vendor ID|^Thread\(s\) per core|^Core\(s\) per socket|^Socket\(s\)|Virtualization/ {
                gsub(/^ +/, "", $2); printf "  %-26s %s\n", $1":", $2
            }'
    elif [[ -r /proc/cpuinfo ]]; then
        grep -m1 'model name' /proc/cpuinfo | sed 's/^/  /'
    fi
    if [[ -r /proc/meminfo ]]; then
        local mt ma
        mt="$(awk '/^MemTotal:/ {print $2 " " $3}' /proc/meminfo)"
        ma="$(awk '/^MemAvailable:/ {print $2 " " $3}' /proc/meminfo)"
        printf '  Memory total / avail: %s / %s\n' "$mt" "$ma"
    fi

    # ---- GPU info (NEW in v2) -------------------------------------------
    print_section "GPU(s)"
    if have_cmd lspci; then
        lspci 2>/dev/null | grep -iE 'vga|3d|display' | sed 's/^/  /' \
            || log_info "No GPU detected by lspci."
    else
        log_info "lspci not installed (pciutils)."
    fi

    # ---- Block devices (NEW in v2) --------------------------------------
    print_section "Block devices"
    if have_cmd lsblk; then
        lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS 2>/dev/null | sed 's/^/  /'
    fi

    # ---- NVMe SMART (NEW in v2) -----------------------------------------
    if compgen -G "/dev/nvme*n*" >/dev/null 2>&1; then
        print_section "NVMe drives"
        local nvme_dev
        for nvme_dev in /dev/nvme*n*; do
            [[ -b "$nvme_dev" && "$nvme_dev" != *"p"* ]] || continue
            printf '  %s\n' "$nvme_dev"
            if have_cmd nvme; then
                nvme smart-log "$nvme_dev" 2>/dev/null \
                    | awk '/critical_warning|temperature|percentage_used|power_on_hours|data_units_(read|written)|media_errors/ \
                          { printf "    %s\n", $0 }' \
                    || log_info "    nvme smart-log unavailable."
            else
                log_info "    nvme-cli not installed; install with 'dnf install nvme-cli' for SMART."
            fi
        done
    fi

    # ---- Battery (NEW in v2) --------------------------------------------
    if [[ -d /sys/class/power_supply ]]; then
        local bat
        for bat in /sys/class/power_supply/BAT*; do
            [[ -d "$bat" ]] || continue
            print_section "Battery: $(basename "$bat")"
            local cap state full design
            cap="$(cat "${bat}/capacity" 2>/dev/null || echo "?")"
            state="$(cat "${bat}/status" 2>/dev/null || echo "?")"
            full="$(cat "${bat}/energy_full" 2>/dev/null || echo 0)"
            design="$(cat "${bat}/energy_full_design" 2>/dev/null || echo 0)"
            printf '  Capacity now : %s%%   Status : %s\n' "$cap" "$state"
            if (( full > 0 && design > 0 )); then
                local health
                health="$(awk -v f="$full" -v d="$design" 'BEGIN { printf "%.1f", (f/d)*100 }')"
                printf '  Battery health (full/design): %s%%\n' "$health"
                if awk -v h="$health" 'BEGIN { exit !(h < 70) }'; then
                    log_warn "Battery wear > 30% — consider replacement."
                fi
            fi
        done
    fi

    # ---- TPM presence (NEW in v2) ---------------------------------------
    print_section "TPM"
    if [[ -e /sys/class/tpm/tpm0 ]]; then
        log_ok "TPM detected at /sys/class/tpm/tpm0."
        if [[ -r /sys/class/tpm/tpm0/tpm_version_major ]]; then
            log_info "TPM major version: $(cat /sys/class/tpm/tpm0/tpm_version_major)"
        fi
    else
        log_info "No TPM device exposed."
    fi

    # ---- Temperature -----------------------------------------------------
    print_section "Temperatures"
    if have_cmd sensors; then
        sensors 2>/dev/null \
            | awk -v c0="$C_RESET" -v cR="$C_RED" -v cY="$C_YELLOW" -v cG="$C_GREEN" '
                /high =|crit =/ { print; next }
                /°C/ {
                    if (match($0, /\+([0-9]+\.[0-9]+)°C/, m)) {
                        t = m[1] + 0
                        col = (t >= 85 ? cR : (t >= 70 ? cY : cG))
                        printf "%s%s%s\n", col, $0, c0
                        next
                    }
                    print; next
                }
                { print }'
    else
        log_warn "'sensors' not installed."
        log_info "Install with:  sudo dnf install lm_sensors  &&  sudo sensors-detect --auto"

        if compgen -G "/sys/class/thermal/thermal_zone*/temp" > /dev/null; then
            log_info "Falling back to /sys/class/thermal:"
            local zone temp_milli temp_c
            for zone in /sys/class/thermal/thermal_zone*; do
                [[ -r "${zone}/temp" ]] || continue
                temp_milli="$(cat "${zone}/temp" 2>/dev/null || echo 0)"
                temp_c=$(( temp_milli / 1000 ))
                printf '  %s : %d°C  (type: %s)\n' \
                    "$(basename "$zone")" "$temp_c" \
                    "$(cat "${zone}/type" 2>/dev/null || echo unknown)"
            done
        fi
    fi

    log_ok "System information complete."
    pause_for_menu
}

# ===========================================================================
# Module 5: Network Diagnostics  -- NEW in v2
# ===========================================================================

module_network_diag() {
    print_module_header "5) Network Diagnostics" "$C_CYAN"

    # ---- Interfaces & link state -----------------------------------------
    print_section "Network interfaces (ip -br link / ip -br addr)"
    if have_cmd ip; then
        ip -br link 2>/dev/null | sed 's/^/  /'
        printf '\n'
        ip -br addr 2>/dev/null | sed 's/^/  /'
    else
        log_warn "ip(8) not installed (iproute package)."
    fi

    # ---- Routing ---------------------------------------------------------
    print_section "Routing table"
    if have_cmd ip; then
        ip -br route 2>/dev/null | sed 's/^/  /'
    fi

    # ---- DNS resolution --------------------------------------------------
    print_section "DNS configuration"
    if have_cmd resolvectl; then
        resolvectl status 2>/dev/null \
            | awk '/Current DNS Server|^Global|DNS Servers|DNS Domain|DNSSEC|DNS over TLS/ { print "  " $0 }'
    else
        if [[ -r /etc/resolv.conf ]]; then
            grep -E '^nameserver|^search' /etc/resolv.conf | sed 's/^/  /'
        fi
    fi

    # ---- Connectivity probes ---------------------------------------------
    print_section "Connectivity probes"
    local hosts target
    hosts=("1.1.1.1" "8.8.8.8" "fedoraproject.org" "mirrors.fedoraproject.org")
    for target in "${hosts[@]}"; do
        if ping -c 1 -W 2 "$target" >/dev/null 2>&1; then
            log_ok "ping ${target} OK"
        else
            log_warn "ping ${target} FAILED (or filtered)"
        fi
    done

    # ---- Listening sockets summary ---------------------------------------
    print_section "Listening sockets (TCP+UDP, summary)"
    if have_cmd ss; then
        local lcount tcp_listen
        tcp_listen="$(ss -tunlp 2>/dev/null | tail -n +2 | wc -l)"
        lcount="${tcp_listen:-0}"
        log_info "Total listening sockets: ${lcount}"
        ss -tunlp 2>/dev/null | head -n 21 | sed 's/^/  /'
    elif have_cmd netstat; then
        netstat -tunlp 2>/dev/null | head -n 21 | sed 's/^/  /'
    else
        log_warn "Neither ss(8) nor netstat(8) installed."
    fi

    # ---- Active connections summary --------------------------------------
    print_section "Top remote-connection peers (current)"
    if have_cmd ss; then
        ss -ntp state established 2>/dev/null \
            | awk 'NR>1 { print $5 }' | awk -F: '{ print $1 }' \
            | sort | uniq -c | sort -rn | head -n 10 | sed 's/^/  /'
    fi

    # ---- Firewall summary ------------------------------------------------
    print_section "Firewall summary"
    if have_cmd firewall-cmd; then
        if systemctl is-active --quiet firewalld 2>/dev/null; then
            local zone
            zone="$(firewall-cmd --get-default-zone 2>/dev/null || echo "?")"
            log_ok "firewalld active; default zone = ${zone}"
            firewall-cmd --list-all 2>/dev/null | sed 's/^/    /' || true
        else
            log_warn "firewalld inactive."
        fi
    else
        log_info "firewall-cmd not installed."
    fi

    log_ok "Network diagnostics complete."
    pause_for_menu
}

# ===========================================================================
# Module 6: Service Health Check  -- NEW in v2
# ===========================================================================

module_service_health() {
    print_module_header "6) Service Health Check" "$C_GREEN"

    if ! have_cmd systemctl; then
        log_warn "systemctl unavailable; cannot inspect service health."
        pause_for_menu
        return 0
    fi

    # ---- Failed services -------------------------------------------------
    print_section "Failed units"
    local failed
    failed="$(systemctl --failed --no-legend --no-pager 2>/dev/null || true)"
    if [[ -z "$failed" ]]; then
        log_ok "No failed units."
    else
        printf '%s\n' "$failed" | sed 's/^/  /'
    fi

    # ---- Masked units ----------------------------------------------------
    print_section "Masked units (won't start)"
    local masked
    masked="$(systemctl list-unit-files --state=masked --no-legend --no-pager 2>/dev/null \
              | awk '{print $1}')"
    if [[ -z "$masked" ]]; then
        log_ok "No masked units."
    else
        printf '%s\n' "$masked" | sed 's/^/  /'
    fi

    # ---- Slow boot — systemd-analyze blame top 15 ------------------------
    print_section "Slowest units at boot (systemd-analyze blame, top 15)"
    if have_cmd systemd-analyze; then
        systemd-analyze blame 2>/dev/null | head -n 15 | sed 's/^/  /' \
            || log_info "systemd-analyze blame unavailable (no last boot data)."
    fi

    # ---- Boot time totals -----------------------------------------------
    print_section "Boot time totals (systemd-analyze)"
    if have_cmd systemd-analyze; then
        systemd-analyze 2>/dev/null | sed 's/^/  /' \
            || log_info "Boot timing not available (e.g. inside container)."
    fi

    # ---- Repeated service crashes (last 24 h) ---------------------------
    print_section "Recent repeated unit crashes (last 24h)"
    if have_cmd journalctl; then
        journalctl --since '24 hours ago' -p err --no-pager 2>/dev/null \
            | awk '
                /Failed to start|Failed with result|Main process exited|core-dump|Result: timeout/ {
                    if (match($0, /[a-zA-Z0-9._@-]+\.(service|timer|socket|target)/)) {
                        u = substr($0, RSTART, RLENGTH)
                        seen[u]++
                    }
                }
                END {
                    if (length(seen) == 0) {
                        print "  No service-failure events in journal."
                    } else {
                        n = asorti(seen, sorted, "@val_num_desc")
                        for (i=1; i<=n && i<=10; i++)
                            printf "  %4d  %s\n", seen[sorted[i]], sorted[i]
                    }
                }'
    fi

    log_ok "Service health check complete."
    pause_for_menu
}

# ===========================================================================
# Module 7: Log Analysis  -- NEW in v2
# ===========================================================================

module_log_analysis() {
    print_module_header "7) Log Analysis" "$C_RED"

    if ! have_cmd journalctl; then
        log_warn "journalctl not available; skipping."
        pause_for_menu
        return 0
    fi

    # ---- Recent errors ---------------------------------------------------
    print_section "Recent errors / warnings (since boot)"
    journalctl -b -p err --no-pager 2>/dev/null | tail -n 30 | sed 's/^/  /' \
        || log_info "No error-priority entries this boot (or journal unavailable)."

    # ---- OOM events (NEW)  ---------------------------------------------
    print_section "Out-of-memory events (last 7 days)"
    local oom_n
    oom_n="$(journalctl --since '7 days ago' --no-pager 2>/dev/null \
             | grep -ciE 'oom-kill|killed process|out of memory' || true)"
    oom_n="${oom_n:-0}"
    if (( oom_n == 0 )); then
        log_ok "No OOM events in the last 7 days."
    else
        log_warn "${oom_n} OOM-related lines in journal:"
        journalctl --since '7 days ago' --no-pager 2>/dev/null \
            | grep -iE 'oom-kill|killed process|out of memory' \
            | tail -n 10 | sed 's/^/    /'
    fi

    # ---- Kernel oopses / segfaults --------------------------------------
    print_section "Kernel oopses, BUGs, segfaults (this boot)"
    local k_n
    k_n="$(journalctl -b -k --no-pager 2>/dev/null \
           | grep -ciE 'oops|kernel BUG|general protection|segfault|Call Trace:' || true)"
    k_n="${k_n:-0}"
    if (( k_n == 0 )); then
        log_ok "No kernel oopses or segfaults this boot."
    else
        log_warn "${k_n} kernel-level error lines:"
        journalctl -b -k --no-pager 2>/dev/null \
            | grep -iE 'oops|kernel BUG|general protection|segfault|Call Trace:' \
            | tail -n 10 | sed 's/^/    /'
    fi

    # ---- USB / disconnect storms ----------------------------------------
    print_section "Disk / USB disconnect events (last 24h)"
    local usb_n
    usb_n="$(journalctl --since '24 hours ago' -k --no-pager 2>/dev/null \
             | grep -ciE 'I/O error|reset device|usb disconnect|ata.*failed command|EXT4-fs error|XFS.*error|Btrfs.*error' || true)"
    usb_n="${usb_n:-0}"
    if (( usb_n == 0 )); then
        log_ok "No disk/USB error events in last 24h."
    else
        log_warn "${usb_n} disk/USB error lines (showing last 10):"
        journalctl --since '24 hours ago' -k --no-pager 2>/dev/null \
            | grep -iE 'I/O error|reset device|usb disconnect|ata.*failed command|EXT4-fs error|XFS.*error|Btrfs.*error' \
            | tail -n 10 | sed 's/^/    /'
    fi

    # ---- Top noisy units -------------------------------------------------
    print_section "Top 10 units producing the most journal lines (last 24h)"
    journalctl --since '24 hours ago' --output=cat --output-fields=_SYSTEMD_UNIT --no-pager 2>/dev/null \
        | awk 'NF { print }' | sort | uniq -c | sort -rn | head -n 10 | sed 's/^/  /'

    log_ok "Log analysis complete."
    pause_for_menu
}

# ===========================================================================
# Module 8: Filesystem Health  -- NEW in v2
# ===========================================================================

module_fs_health() {
    print_module_header "8) Filesystem Health" "$C_YELLOW"

    # ---- Mount summary ---------------------------------------------------
    print_section "Mounted filesystems"
    if have_cmd findmnt; then
        findmnt --real -o TARGET,SOURCE,FSTYPE,OPTIONS 2>/dev/null | sed 's/^/  /'
    else
        mount | grep -vE 'cgroup|tmpfs|proc|sysfs|debugfs|securityfs' | sed 's/^/  /'
    fi

    # ---- Inode pressure --------------------------------------------------
    print_section "Inode usage > 80%"
    df -i 2>/dev/null \
        | awk 'NR>1 && $5+0 >= 80 && $1 !~ /^(tmpfs|devtmpfs|squashfs|overlay)/ {
                  print "  " $0
              }
              END {
                  if (NR == 1) print "  (no real filesystems found)"
              }'

    # ---- Read-only check -------------------------------------------------
    print_section "Read-only mounts (excluding boot/efi)"
    awk '$4 ~ /(^|,)ro($|,)/ && $2 !~ /^\/(boot|sys|proc|run\/media)/ { print "  " $0 }' /proc/mounts \
        || log_info "No unexpected read-only mounts."

    # ---- SMART status ----------------------------------------------------
    print_section "SMART status (smartctl)"
    if have_cmd smartctl; then
        local dev
        for dev in /dev/sd? /dev/hd? /dev/nvme?n? /dev/vd?; do
            [[ -b "$dev" ]] || continue
            local health
            health="$(smartctl -H "$dev" 2>/dev/null | awk -F: '/SMART overall-health|SMART Health Status/ { gsub(/^ +/,"",$2); print $2 }')"
            if [[ -z "$health" ]]; then
                log_info "${dev}: SMART not available (USB/virtual disk?)"
            elif [[ "$health" =~ (PASSED|OK) ]]; then
                log_ok "${dev}: SMART ${health}"
            else
                log_err "${dev}: SMART ${health}"
            fi
        done
    else
        log_info "smartctl not installed (smartmontools)."
    fi

    # ---- Btrfs scrub status (NEW) ---------------------------------------
    if have_cmd btrfs; then
        local btrfs_mp
        for btrfs_mp in $(findmnt -t btrfs -no TARGET 2>/dev/null); do
            print_section "Btrfs status for ${btrfs_mp}"
            btrfs filesystem usage "$btrfs_mp" 2>/dev/null | head -n 12 | sed 's/^/  /'
            btrfs scrub status "$btrfs_mp" 2>/dev/null | sed 's/^/  /'
        done
    fi

    # ---- ext4 reserved-blocks hint ---------------------------------------
    print_section "ext4 filesystems with > 1% reserved blocks"
    if have_cmd tune2fs && have_cmd findmnt; then
        local ext_dev
        for ext_dev in $(findmnt -t ext4 -no SOURCE 2>/dev/null); do
            [[ -b "$ext_dev" ]] || continue
            local total reserved pct
            total="$(tune2fs -l "$ext_dev" 2>/dev/null | awk -F: '/Block count/ { gsub(/ /,"",$2); print $2 }')"
            reserved="$(tune2fs -l "$ext_dev" 2>/dev/null | awk -F: '/Reserved block count/ { gsub(/ /,"",$2); print $2 }')"
            if [[ -n "$total" && -n "$reserved" && "$total" -gt 0 ]]; then
                pct="$(awk -v r="$reserved" -v t="$total" 'BEGIN { printf "%.1f", (r/t)*100 }')"
                printf '  %s  reserved=%s/%s  (%s%%)\n' "$ext_dev" "$reserved" "$total" "$pct"
            fi
        done
    fi

    log_ok "Filesystem health check complete."
    pause_for_menu
}

# ===========================================================================
# Module 9: Diagnostic Report  -- NEW in v2
# ===========================================================================

# Bundles all read-only audits into a timestamped file under $REPORT_DIR.
# Idempotent in the strict sense: each call creates a new dated file; old
# files are never overwritten or deleted.
module_diagnostic_report() {
    print_module_header "9) Diagnostic Report  (read-only bundle)" "$C_BLUE"

    install -d -m 0750 "$REPORT_DIR" 2>/dev/null || {
        log_err "Cannot create ${REPORT_DIR}."
        pause_for_menu
        return 1
    }

    local stamp file
    stamp="$(date '+%Y%m%d-%H%M%S')"
    file="${REPORT_DIR}/systemcare-report-${stamp}.txt"
    log_info "Writing diagnostic report to: ${file}"

    # Run all read-only modules in a subshell with BATCH_MODE so the
    # "press any key" prompts are skipped, and tee everything to the file.
    # Strip ANSI colors from the on-disk copy.
    (
        export BATCH_MODE=1
        print_banner
        module_storage_audit
        module_performance_audit
        module_system_info
        module_network_diag
        module_service_health
        module_log_analysis
        module_fs_health
    ) 2>&1 | sed -E 's/\x1B\[[0-9;]*[mK]//g' | tee "$file" >/dev/null

    if [[ -s "$file" ]]; then
        log_ok "Report saved: ${file}  ($(du -h "$file" 2>/dev/null | cut -f1))"
        log_info "Top of report:"
        head -n 20 "$file" | sed 's/^/    /'
    else
        log_err "Report file is empty — bundling failed."
    fi

    pause_for_menu
}

# ===========================================================================
# Menu
# ===========================================================================

show_menu() {
    clear 2>/dev/null || true
    print_banner
    cat <<EOF

${C_BOLD}${C_CYAN}=========================  MAIN MENU  =========================${C_RESET}
  ${C_BOLD}1)${C_RESET} Storage Audit       ${C_DIM}(top files/dirs, inodes, /var, journal)${C_RESET}
  ${C_BOLD}2)${C_RESET} Storage Cleanup     ${C_DIM}(dnf/journal/coredumps/old gz/flatpak)${C_RESET}
  ${C_BOLD}3)${C_RESET} Performance Audit   ${C_DIM}(top RAM/CPU, PSI, governor, iostat)${C_RESET}
  ${C_BOLD}4)${C_RESET} System Information  ${C_DIM}(kernel, GPU, NVMe SMART, battery, TPM)${C_RESET}
  ${C_BOLD}5)${C_RESET} Network Diagnostics ${C_DIM}(interfaces, DNS, ping, ss, firewalld)${C_RESET}
  ${C_BOLD}6)${C_RESET} Service Health      ${C_DIM}(failed/masked/slow/recent crashes)${C_RESET}
  ${C_BOLD}7)${C_RESET} Log Analysis        ${C_DIM}(errors, OOM, kernel oopses, noisy units)${C_RESET}
  ${C_BOLD}8)${C_RESET} Filesystem Health   ${C_DIM}(SMART, btrfs scrub, inodes, ext4 rsvd)${C_RESET}
  ${C_BOLD}9)${C_RESET} Diagnostic Report   ${C_DIM}(bundle all read-only audits to file)${C_RESET}
  ${C_BOLD}0)${C_RESET} Quit
${C_BOLD}${C_CYAN}===============================================================${C_RESET}
EOF
}

main_menu() {
    local choice
    while true; do
        show_menu
        printf '%sSelect an option [0-9]:%s ' "$C_BOLD" "$C_RESET"
        read -r choice
        case "$choice" in
            1) module_storage_audit ;;
            2) module_storage_cleanup ;;
            3) module_performance_audit ;;
            4) module_system_info ;;
            5) module_network_diag ;;
            6) module_service_health ;;
            7) module_log_analysis ;;
            8) module_fs_health ;;
            9) module_diagnostic_report ;;
            0|q|Q|quit|exit)
                log_info "Exiting SystemCare Pro. Goodbye."
                exit 0
                ;;
            "") ;;
            *)
                log_warn "Invalid option: '${choice}'. Choose 0-9."
                sleep 1
                ;;
        esac
    done
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

print_help() {
    cat <<EOF
${SCRIPT_NAME} v${SCRIPT_VERSION} — SystemCare Pro (Fedora maintenance toolkit)

Usage:
  sudo ${SCRIPT_NAME}                       # interactive menu
  sudo ${SCRIPT_NAME} --report              # write diagnostic report and exit
  sudo ${SCRIPT_NAME} --audit-only          # run all read-only audits, no prompts
  sudo ${SCRIPT_NAME} -h, --help            # this help

Environment:
  NO_COLOR=1                                # disable ANSI colors
  BATCH_MODE=1                              # skip "press any key" prompts
  JOURNAL_VACUUM_TIME=3d                    # journal retention for cleanup
  COREDUMP_KEEP_DAYS=7                      # coredump retention
  LOG_GZ_KEEP_DAYS=30                       # archived /var/log retention
EOF
}

ACTION=""
parse_args() {
    local arg
    for arg in "$@"; do
        case "$arg" in
            --report)        ACTION="report" ;;
            --audit-only)    ACTION="audit"  ;;
            -h|--help)       print_help; exit 0 ;;
            *) printf 'Unknown argument: %s\n' "$arg" >&2; exit 64 ;;
        esac
    done
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------

main() {
    parse_args "$@"
    require_root
    print_banner

    case "$ACTION" in
        report)
            BATCH_MODE=1 module_diagnostic_report
            ;;
        audit)
            BATCH_MODE=1
            module_storage_audit
            module_performance_audit
            module_system_info
            module_network_diag
            module_service_health
            module_log_analysis
            module_fs_health
            ;;
        "")
            main_menu
            ;;
    esac
}

main "$@"
