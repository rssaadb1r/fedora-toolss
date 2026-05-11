#!/usr/bin/env bash
#
# hardware_health_audit.sh — Hardware Health Audit  (v2.0 — expanded)
#
# Read-only hardware-health audit for Fedora Workstation 44.
#
# v2 modules (vs. v1's 5):
#   1) Storage Health        (smartctl + nvme; +selftest log, error log, PCIe)
#   2) Thermal Check         (sensors + sysfs; +per-core, GPU, NVMe, fans)
#   3) Battery Health        (upower; +cycle threshold, AC state, charge thr)
#   4) Firmware Updates      (fwupdmgr; +HSI full, BIOS info, Secure Boot, TPM)
#   5) RAM Integrity         (EDAC + dmesg; +per-DIMM dmidecode, speed, slots)
#   6) CPU Health            (NEW: governor, freq, throttle, vulns, microcode)
#   7) GPU Health            (NEW: NVIDIA/AMD/Intel; thermal, util, throttle)
#   8) PCIe & USB Bus        (NEW: link speed/width, AER, USB error counters)
#   9) System Inventory      (NEW: DMI, BIOS, baseboard, chassis, Secure Boot)
#  10) Diagnostic Report     (NEW: bundles all checks to a timestamped file)
#
# Author : Hardware Engineer
# License: MIT
#
# Usage:
#   sudo ./hardware_health_audit.sh                  # interactive (full audit)
#   sudo ./hardware_health_audit.sh --report         # write report to file
#   sudo ./hardware_health_audit.sh --quick          # skip slow checks (LVFS)
#   sudo ./hardware_health_audit.sh --no-install     # never prompt for dnf
#   sudo ./hardware_health_audit.sh -h
#
# Environment:
#   NO_COLOR=1                disable ANSI colors
#   BATCH_MODE=1              never prompt; never install missing tools
#   SMART_SHORT_TEST=1        run smartctl -t short (per disk; opt-in)
#

set -u
set -o pipefail
# 'set -e' intentionally disabled — each check handles its own errors so
# one failing tool does not abort the whole report.

# ---------------------------------------------------------------------------
# Globals
# ---------------------------------------------------------------------------

SCRIPT_NAME="$(basename "$0")"
readonly SCRIPT_NAME
readonly SCRIPT_VERSION="2.0.0"
REPORT_TIMESTAMP="$(date '+%Y-%m-%d %H:%M:%S %Z')"
readonly REPORT_TIMESTAMP

REPORT_DIR="/var/log/hardware_health"

# Counters surfaced in the final summary.
PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0

# Run-mode flags (set in parse_args)
QUICK_MODE=0
REPORT_MODE=0
NO_INSTALL=0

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

log_pass()   { printf '  %s[ PASS ]%s %s\n' "$C_GREEN"  "$C_RESET" "$1"; PASS_COUNT=$((PASS_COUNT+1)); }
log_warn()   { printf '  %s[ WARN ]%s %s\n' "$C_YELLOW" "$C_RESET" "$1"; WARN_COUNT=$((WARN_COUNT+1)); }
log_fail()   { printf '  %s[ FAIL ]%s %s\n' "$C_RED"    "$C_RESET" "$1"; FAIL_COUNT=$((FAIL_COUNT+1)); }
log_info()   { printf '  %s[ INFO ]%s %s\n' "$C_BLUE"   "$C_RESET" "$1"; }
log_detail() { printf '         %s%s%s\n' "$C_DIM" "$1" "$C_RESET"; }

print_section() {
    printf '\n%s%s>> %s%s\n' "$C_BOLD" "$C_CYAN" "$1" "$C_RESET"
    printf '%s%s%s\n' "$C_DIM" "------------------------------------------------------------" "$C_RESET"
}

have_cmd() { command -v "$1" >/dev/null 2>&1; }

confirm() {
    # Yes/no prompt with default. confirm "msg" y|n -> 0=yes, 1=no.
    local prompt="$1" default="${2:-n}" hint reply
    if [[ "${BATCH_MODE:-0}" == "1" || ! -t 0 ]]; then
        # Honor default in batch mode.
        [[ "$default" == "y" ]] && return 0 || return 1
    fi
    [[ "$default" == "y" ]] && hint="[Y/n]" || hint="[y/N]"
    while true; do
        printf '%s%s%s %s ' "$C_BOLD" "$prompt" "$C_RESET" "$hint"
        read -r reply
        reply="${reply:-$default}"
        case "${reply,,}" in
            y|yes) return 0 ;;
            n|no)  return 1 ;;
            *) printf '  Please answer yes or no.\n' ;;
        esac
    done
}

# ---------------------------------------------------------------------------
# Pre-flight
# ---------------------------------------------------------------------------

require_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        printf '%s%sERROR:%s This audit must be run as root (sudo).\n' \
            "$C_BOLD" "$C_RED" "$C_RESET" >&2
        printf '       SMART data, NVMe admin commands, fwupdmgr refresh,\n' >&2
        printf '       dmidecode, full dmesg, and EDAC counters all require\n' >&2
        printf '       root to return accurate results.\n\n' >&2
        printf '       Re-run with:  %ssudo %s%s\n' \
            "$C_BOLD" "$SCRIPT_NAME" "$C_RESET" >&2
        exit 1
    fi
}

# Maps a logical CLI name to the package that provides it on Fedora 44.
pkg_for_cmd() {
    case "$1" in
        smartctl)    echo "smartmontools" ;;
        nvme)        echo "nvme-cli" ;;
        sensors)     echo "lm_sensors" ;;
        upower)      echo "upower" ;;
        fwupdmgr)    echo "fwupd" ;;
        dmidecode)   echo "dmidecode" ;;
        lspci)       echo "pciutils" ;;
        lsusb)       echo "usbutils" ;;
        mokutil)     echo "mokutil" ;;
        *)           echo "" ;;
    esac
}

# Ensure the listed commands exist; if any are missing, prompt once to
# install all missing packages via dnf.
ensure_tools() {
    local cmds=("$@")
    local missing_cmds=() missing_pkgs=()
    local cmd pkg

    for cmd in "${cmds[@]}"; do
        if ! have_cmd "$cmd"; then
            pkg="$(pkg_for_cmd "$cmd")"
            missing_cmds+=("$cmd")
            [[ -n "$pkg" ]] && missing_pkgs+=("$pkg")
        fi
    done

    if (( ${#missing_cmds[@]} == 0 )); then
        return 0
    fi

    printf '\n%s%sMissing recommended tools:%s %s\n' \
        "$C_BOLD" "$C_YELLOW" "$C_RESET" "${missing_cmds[*]}"

    if (( NO_INSTALL == 1 )) || [[ "${BATCH_MODE:-0}" == "1" ]]; then
        log_info "Skipping auto-install (--no-install or BATCH_MODE). Affected modules will be partial."
        return 0
    fi

    if ! have_cmd dnf; then
        log_warn "dnf is not available; cannot auto-install. Continuing without these tools."
        return 0
    fi

    # De-duplicate package list while preserving order.
    local -A seen=()
    local pkgs_unique=()
    for pkg in "${missing_pkgs[@]}"; do
        if [[ -z "${seen[$pkg]:-}" ]]; then
            seen[$pkg]=1
            pkgs_unique+=("$pkg")
        fi
    done

    if (( ${#pkgs_unique[@]} == 0 )); then
        log_warn "No package mapping known for missing commands; continuing."
        return 0
    fi

    printf '%s%sSuggested packages:%s %s\n\n' \
        "$C_BOLD" "$C_CYAN" "$C_RESET" "${pkgs_unique[*]}"

    if confirm "Install missing packages now via dnf?" "y"; then
        if dnf install -y "${pkgs_unique[@]}"; then
            log_pass "Installed: ${pkgs_unique[*]}"
        else
            log_fail "dnf install failed for: ${pkgs_unique[*]}"
            log_info "Continuing audit; affected modules will be skipped."
        fi
    else
        log_warn "Skipped install — affected modules will report as unavailable."
    fi
}

# ---------------------------------------------------------------------------
# Report header
# ---------------------------------------------------------------------------

print_header() {
    local hostname kernel os product vendor
    hostname="$(hostname -f 2>/dev/null || hostname 2>/dev/null || cat /etc/hostname 2>/dev/null || uname -n)"
    kernel="$(uname -r)"
    os="${PRETTY_NAME:-Linux}"
    product="$(cat /sys/class/dmi/id/product_name 2>/dev/null || echo unknown)"
    vendor="$(cat /sys/class/dmi/id/sys_vendor    2>/dev/null || echo unknown)"

    printf '%s%s' "$C_BOLD" "$C_MAGENTA"
    cat <<'BANNER'
============================================================
   Hardware Health Audit Report  (v2)
============================================================
BANNER
    printf '%s' "$C_RESET"
    printf '  %sScript    :%s %s v%s\n' "$C_BOLD" "$C_RESET" "$SCRIPT_NAME" "$SCRIPT_VERSION"
    printf '  %sTimestamp :%s %s\n'      "$C_BOLD" "$C_RESET" "$REPORT_TIMESTAMP"
    printf '  %sHost      :%s %s\n'      "$C_BOLD" "$C_RESET" "$hostname"
    printf '  %sVendor    :%s %s\n'      "$C_BOLD" "$C_RESET" "$vendor"
    printf '  %sProduct   :%s %s\n'      "$C_BOLD" "$C_RESET" "$product"
    printf '  %sOS        :%s %s\n'      "$C_BOLD" "$C_RESET" "$os"
    printf '  %sKernel    :%s %s\n'      "$C_BOLD" "$C_RESET" "$kernel"
}

# ===========================================================================
# 1) Storage Health  -- ENHANCED in v2
# ===========================================================================

# Returns the list of physical block devices to test (sd*, nvme*n*, vd*).
list_block_devices() {
    lsblk -dnp -o NAME,TYPE 2>/dev/null \
        | awk '$2=="disk" {print $1}' \
        | grep -E '^/dev/(sd[a-z]+|nvme[0-9]+n[0-9]+|hd[a-z]+|vd[a-z]+|mmcblk[0-9]+)$' || true
}

check_storage_health() {
    print_section "1) Storage Health  (smartctl / nvme + selftest log)"

    local devices
    devices="$(list_block_devices)"
    if [[ -z "$devices" ]]; then
        log_warn "No physical block devices detected."
        return
    fi

    local dev model serial size rota
    while IFS= read -r dev; do
        [[ -z "$dev" ]] && continue
        model="$(lsblk -dn  -o MODEL  "$dev" 2>/dev/null | sed 's/^ *//;s/ *$//' | tr -s ' ')"
        serial="$(lsblk -dn -o SERIAL "$dev" 2>/dev/null | sed 's/^ *//;s/ *$//' | tr -s ' ')"
        size="$(lsblk -dn   -o SIZE   "$dev" 2>/dev/null | sed 's/^ *//;s/ *$//')"
        rota="$(lsblk -dn   -o ROTA   "$dev" 2>/dev/null | sed 's/^ *//;s/ *$//')"
        printf '\n  %s── Device: %s%s%s  (%s, %s, %s)\n' \
            "$C_BOLD" "$C_BLUE" "$dev" "$C_RESET" \
            "${size:-?}" \
            "$([[ "$rota" == "1" ]] && echo "rotational" || echo "non-rotational")" \
            "model: ${model:-?}"
        [[ -n "${serial:-}" ]] && log_detail "serial: ${serial}"

        if [[ "$dev" == /dev/nvme* ]]; then
            check_nvme "$dev"
        else
            check_smart_sata "$dev"
        fi

        # Optional smartctl -t short test (opt-in only)
        if [[ "${SMART_SHORT_TEST:-0}" == "1" ]] && have_cmd smartctl; then
            log_info "${dev}: starting short SMART self-test (background; finishes in ~2 min)"
            if smartctl -t short "$dev" >/dev/null 2>&1; then
                log_pass "${dev}: short test queued."
            else
                log_warn "${dev}: short test could not be queued."
            fi
        fi
    done <<< "$devices"
}

check_smart_sata() {
    local dev="$1"
    if ! have_cmd smartctl; then
        log_warn "smartctl missing — install 'smartmontools'. Skipping ${dev}."
        return
    fi

    local out health
    out="$(smartctl -H "$dev" 2>&1)"
    health="$(printf '%s\n' "$out" \
                | grep -Ei 'overall-health|SMART Health Status' \
                | head -n1 \
                | sed -E 's/.*: *//')"

    case "${health^^}" in
        PASSED|OK)
            log_pass "${dev}: SMART overall-health = ${health}"
            ;;
        FAILED*|FAIL*)
            log_fail "${dev}: SMART overall-health = ${health}  (drive is failing)"
            ;;
        "")
            log_warn "${dev}: smartctl returned no health verdict."
            log_detail "Tip: try -d sat or -d scsi if this is a USB enclosure."
            ;;
        *)
            log_warn "${dev}: SMART health = ${health}"
            ;;
    esac

    # Surface key SMART attributes including reallocated/pending.
    local attrs
    attrs="$(smartctl -A "$dev" 2>/dev/null \
             | awk '
                /Reallocated_Sector_Ct|Current_Pending_Sector|Offline_Uncorrectable|Power_On_Hours|Power_Cycle_Count|Temperature_Celsius|Wear_Leveling_Count|Total_LBAs_Written|Reported_Uncorrect|UDMA_CRC_Error_Count/ {
                    printf "  %-28s value=%s worst=%s thresh=%s raw=%s\n", $2, $4, $5, $6, $10
                }')"
    if [[ -n "$attrs" ]]; then
        log_info "${dev}: key SMART attributes:"
        while IFS= read -r line; do
            [[ -n "$line" ]] && log_detail "$line"
        done <<< "$attrs"

        # Hard-fail any reallocation/pending-sector raw count > 0
        local reall pending
        reall="$(printf '%s\n' "$attrs" | awk '/Reallocated_Sector_Ct/ {print $5}' | tr -d 'raw=')"
        pending="$(printf '%s\n' "$attrs" | awk '/Current_Pending_Sector/ {print $5}' | tr -d 'raw=')"
        if [[ -n "${reall:-}" ]] && [[ "$reall" =~ ^[0-9]+$ ]] && (( reall > 0 )); then
            log_fail "${dev}: reallocated sectors = ${reall} (> 0; drive is degrading)"
        fi
        if [[ -n "${pending:-}" ]] && [[ "$pending" =~ ^[0-9]+$ ]] && (( pending > 0 )); then
            log_fail "${dev}: pending sectors = ${pending} (> 0; pending bad blocks)"
        fi
    fi

    # Self-test log — most recent entry
    local selftest
    selftest="$(smartctl -l selftest "$dev" 2>/dev/null \
                | awk '/^# *1/ {print; exit}')"
    if [[ -n "$selftest" ]]; then
        log_info "${dev}: last self-test: ${selftest}"
        if [[ "$selftest" =~ Completed[[:space:]]+without[[:space:]]+error ]]; then
            log_pass "${dev}: most-recent self-test passed."
        elif [[ "$selftest" =~ Self-test[[:space:]]+routine[[:space:]]+in[[:space:]]+progress ]]; then
            log_info "${dev}: self-test in progress."
        elif [[ "$selftest" =~ (Failed|Aborted|Completed:[[:space:]]+(read|servo|electrical)) ]]; then
            log_fail "${dev}: self-test failed: ${selftest}"
        fi
    else
        log_info "${dev}: no SMART self-test log entries (run 'smartctl -t short ${dev}' to seed)."
    fi

    # Error log summary
    local errs
    errs="$(smartctl -l error "$dev" 2>/dev/null \
            | awk '/Error Count|No Errors Logged/ {print; exit}')"
    if [[ -n "$errs" ]]; then
        if [[ "$errs" == *"No Errors Logged"* ]]; then
            log_pass "${dev}: SMART error log empty."
        else
            log_warn "${dev}: ${errs}"
        fi
    fi
}

check_nvme() {
    local dev="$1"

    if have_cmd nvme; then
        local nvme_out
        nvme_out="$(nvme smart-log "$dev" 2>/dev/null || true)"
        if [[ -z "$nvme_out" ]]; then
            log_warn "${dev}: 'nvme smart-log' returned no data."
        else
            local crit pct_used temp spare avail_thr media_err power_on data_w data_r
            crit="$(printf      '%s\n' "$nvme_out" | awk -F: '/critical_warning/      {gsub(/ /,"",$2); print $2; exit}')"
            pct_used="$(printf  '%s\n' "$nvme_out" | awk -F: '/percentage_used/        {gsub(/[ %]/,"",$2); print $2; exit}')"
            temp="$(printf      '%s\n' "$nvme_out" | awk -F: '/^temperature/           {gsub(/[ ]/,"",$2); print $2; exit}')"
            spare="$(printf     '%s\n' "$nvme_out" | awk -F: '/avail_spare[^_]/        {gsub(/[ %]/,"",$2); print $2; exit}')"
            avail_thr="$(printf '%s\n' "$nvme_out" | awk -F: '/spare_thresh/           {gsub(/[ %]/,"",$2); print $2; exit}')"
            media_err="$(printf '%s\n' "$nvme_out" | awk -F: '/media_errors/           {gsub(/[ ,]/,"",$2); print $2; exit}')"
            power_on="$(printf  '%s\n' "$nvme_out" | awk -F: '/power_on_hours/         {gsub(/[ ,]/,"",$2); print $2; exit}')"
            data_w="$(printf    '%s\n' "$nvme_out" | awk -F: '/data_units_written/     {gsub(/[ ,]/,"",$2); print $2; exit}')"
            data_r="$(printf    '%s\n' "$nvme_out" | awk -F: '/data_units_read/        {gsub(/[ ,]/,"",$2); print $2; exit}')"

            case "${crit:-}" in
                0|0x0|0x00) log_pass "${dev}: critical_warning = ${crit} (healthy)" ;;
                "")          log_warn "${dev}: critical_warning not reported." ;;
                *)           log_fail "${dev}: critical_warning = ${crit} (non-zero — investigate!)" ;;
            esac

            if [[ -n "${pct_used:-}" ]] && [[ "$pct_used" =~ ^[0-9]+$ ]]; then
                if (( pct_used >= 90 )); then
                    log_fail "${dev}: percentage_used = ${pct_used}% (drive near end of rated life)"
                elif (( pct_used >= 70 )); then
                    log_warn "${dev}: percentage_used = ${pct_used}%"
                else
                    log_pass "${dev}: percentage_used = ${pct_used}%"
                fi
            fi

            if [[ -n "${spare:-}" ]] && [[ -n "${avail_thr:-}" ]] \
               && [[ "$spare" =~ ^[0-9]+$ ]] && [[ "$avail_thr" =~ ^[0-9]+$ ]]; then
                if (( spare <= avail_thr )); then
                    log_fail "${dev}: avail_spare ${spare}% <= threshold ${avail_thr}%"
                else
                    log_pass "${dev}: avail_spare ${spare}% (threshold ${avail_thr}%)"
                fi
            fi

            [[ -n "${temp:-}" ]]    && log_info "${dev}: composite temperature = ${temp}"
            [[ -n "${power_on:-}" ]] && log_info "${dev}: power_on_hours = ${power_on}"
            [[ -n "${data_w:-}" ]]   && log_info "${dev}: data_units_written = ${data_w}  (× 512K = total bytes written)"
            [[ -n "${data_r:-}" ]]   && log_info "${dev}: data_units_read    = ${data_r}"
            if [[ -n "${media_err:-}" ]] && [[ "$media_err" =~ ^[0-9]+$ ]]; then
                if (( media_err == 0 )); then
                    log_pass "${dev}: media_errors = 0"
                else
                    log_fail "${dev}: media_errors = ${media_err}"
                fi
            fi
        fi

        # NVMe error-log entries (top 1)
        local err_log
        err_log="$(nvme error-log "$dev" 2>/dev/null \
                   | awk '/error_count/ && $0 !~ /0x0|^$/ {print; exit}')"
        if [[ -n "$err_log" ]]; then
            log_info "${dev}: most recent error-log entry: ${err_log}"
        fi
    else
        log_warn "nvme CLI missing — install 'nvme-cli' for detailed NVMe health."
    fi

    # smartctl on NVMe (kernel ioctl driver works for most modern drives).
    if have_cmd smartctl; then
        local out health
        out="$(smartctl -H "$dev" 2>&1)"
        health="$(printf '%s\n' "$out" \
                   | grep -Ei 'overall-health|SMART Health Status|SMART overall' \
                   | head -n1 \
                   | sed -E 's/.*: *//')"
        if [[ -n "$health" ]]; then
            case "${health^^}" in
                PASSED|OK) log_pass "${dev}: smartctl health = ${health}" ;;
                *)         log_warn "${dev}: smartctl health = ${health}" ;;
            esac
        fi
    fi
}

# ===========================================================================
# 2) Thermal Check  -- ENHANCED in v2
# ===========================================================================

check_thermals() {
    print_section "2) Thermal Check  (sensors + per-core + GPU + NVMe)"

    if have_cmd sensors; then
        local raw; raw="$(sensors 2>/dev/null)"
        if [[ -z "$raw" ]]; then
            log_warn "'sensors' produced no output. Try 'sudo sensors-detect --auto'."
        else
            local hot_count=0 warm_count=0 cool_count=0 fan_count=0
            while IFS= read -r line; do
                # Threshold metadata lines: pass through dimmed.
                if [[ "$line" =~ (high\ =|crit\ =) ]] && [[ ! "$line" =~ ^[A-Za-z].*\+[0-9]+\.[0-9]+°C ]]; then
                    printf '         %s%s%s\n' "$C_DIM" "$line" "$C_RESET"
                    continue
                fi

                # Fan RPM line
                if [[ "$line" =~ RPM ]]; then
                    fan_count=$((fan_count+1))
                    printf '         %s\n' "$line"
                    continue
                fi

                # Try to extract the first temp on the line.
                if [[ "$line" =~ \+([0-9]+)\.[0-9]+°C ]]; then
                    local t="${BASH_REMATCH[1]}"
                    local color label
                    if   (( t >= 80 )); then color="$C_RED";    label="HOT";  hot_count=$((hot_count+1))
                    elif (( t >= 70 )); then color="$C_YELLOW"; label="WARM"; warm_count=$((warm_count+1))
                    else                     color="$C_GREEN";  label="OK";   cool_count=$((cool_count+1))
                    fi
                    printf '         %s[%s]%s %s%s%s\n' \
                        "$color" "$label" "$C_RESET" "$color" "$line" "$C_RESET"
                else
                    printf '         %s\n' "$line"
                fi
            done <<< "$raw"

            if (( hot_count > 0 )); then
                log_fail "${hot_count} sensor(s) above 80°C — investigate cooling immediately."
            fi
            if (( warm_count > 0 )); then
                log_warn "${warm_count} sensor(s) between 70-79°C — borderline."
            fi
            if (( hot_count == 0 && warm_count == 0 && cool_count > 0 )); then
                log_pass "All ${cool_count} sensor reading(s) below 70°C."
            fi
            (( fan_count > 0 )) && log_info "${fan_count} fan RPM reading(s) reported."
        fi
    else
        log_warn "'sensors' missing — install 'lm_sensors' and run 'sudo sensors-detect --auto'."
    fi

    # Sysfs thermal zone fallback / supplement.
    if compgen -G "/sys/class/thermal/thermal_zone*/temp" > /dev/null; then
        log_info "thermal_zone sysfs readings:"
        local zone temp_milli temp_c color zone_type
        for zone in /sys/class/thermal/thermal_zone*; do
            [[ -r "${zone}/temp" ]] || continue
            temp_milli="$(cat "${zone}/temp" 2>/dev/null || echo 0)"
            temp_c=$(( temp_milli / 1000 ))
            zone_type="$(cat "${zone}/type" 2>/dev/null || echo unknown)"
            if   (( temp_c >= 80 )); then color="$C_RED"
            elif (( temp_c >= 70 )); then color="$C_YELLOW"
            else                          color="$C_GREEN"
            fi
            printf '         %s%-20s : %d°C  (type: %s)%s\n' \
                "$color" "$(basename "$zone")" "$temp_c" "$zone_type" "$C_RESET"
        done
    fi

    # NVMe drive temperatures via hwmon
    if compgen -G "/sys/class/nvme/nvme*" > /dev/null; then
        local nvme_dev hwmon temp_label temp_input temp_c
        log_info "NVMe drive temperatures:"
        for nvme_dev in /sys/class/nvme/nvme*; do
            [[ -d "$nvme_dev" ]] || continue
            for hwmon in "${nvme_dev}/hwmon"*/; do
                [[ -d "$hwmon" ]] || continue
                for temp_input in "${hwmon}"temp*_input; do
                    [[ -r "$temp_input" ]] || continue
                    temp_label="$(cat "${temp_input%_input}_label" 2>/dev/null || basename "${temp_input%_input}")"
                    temp_c=$(( $(cat "$temp_input" 2>/dev/null || echo 0) / 1000 ))
                    printf '         %s : %s = %d°C\n' "$(basename "$nvme_dev")" "$temp_label" "$temp_c"
                    if (( temp_c >= 75 )); then
                        log_warn "$(basename "$nvme_dev") ${temp_label} = ${temp_c}°C — NVMe getting warm."
                    fi
                done
            done
        done
    fi

    # CPU thermal throttling counter (Intel)
    if compgen -G "/sys/devices/system/cpu/cpu*/thermal_throttle/core_throttle_count" > /dev/null; then
        local total_throttle=0 file
        for file in /sys/devices/system/cpu/cpu*/thermal_throttle/core_throttle_count; do
            total_throttle=$(( total_throttle + $(cat "$file" 2>/dev/null || echo 0) ))
        done
        if (( total_throttle > 0 )); then
            log_warn "CPU thermal-throttle events (total since boot): ${total_throttle}"
        else
            log_pass "No CPU thermal-throttle events since boot."
        fi
    fi
}

# ===========================================================================
# 3) Battery Health  -- ENHANCED in v2
# ===========================================================================

check_battery() {
    print_section "3) Battery Health  (upower; cycle + design vs current)"

    # AC adapter state
    if compgen -G "/sys/class/power_supply/A*/online" > /dev/null \
       || compgen -G "/sys/class/power_supply/AC*/online" > /dev/null; then
        local ac
        for ac in /sys/class/power_supply/A*/online /sys/class/power_supply/AC*/online; do
            [[ -r "$ac" ]] || continue
            local state
            state="$(cat "$ac" 2>/dev/null || echo 0)"
            if (( state == 1 )); then
                log_info "AC adapter ($(basename "$(dirname "$ac")")): ONLINE"
            else
                log_info "AC adapter ($(basename "$(dirname "$ac")")): OFFLINE (running on battery)"
            fi
        done
    fi

    if ! have_cmd upower; then
        log_warn "'upower' missing — install 'upower' to compute battery wear."
        return
    fi

    local batteries
    batteries="$(upower -e 2>/dev/null | grep -i 'battery_BAT' || true)"
    if [[ -z "$batteries" ]]; then
        log_info "No battery devices found (upower lists none). Likely a desktop."
        return
    fi

    local bat info design current state percent vendor model tech cycles wear time_to_empty time_to_full
    while IFS= read -r bat; do
        [[ -z "$bat" ]] && continue
        info="$(upower -i "$bat" 2>/dev/null || true)"
        if [[ -z "$info" ]]; then
            log_warn "Could not read info for ${bat}."
            continue
        fi

        design="$(printf       '%s\n' "$info" | awk -F: '/energy-full-design/ {gsub(/ Wh| /,"",$2); print $2; exit}')"
        current="$(printf      '%s\n' "$info" | awk -F: '/energy-full[^-]/    {gsub(/ Wh| /,"",$2); print $2; exit}')"
        state="$(printf        '%s\n' "$info" | awk -F: '/^[[:space:]]+state/      {gsub(/^ +| +$/,"",$2); print $2; exit}')"
        percent="$(printf      '%s\n' "$info" | awk -F: '/^[[:space:]]+percentage/ {gsub(/[ %]/,"",$2); print $2; exit}')"
        vendor="$(printf       '%s\n' "$info" | awk -F: '/^[[:space:]]+vendor/     {gsub(/^ +| +$/,"",$2); print $2; exit}')"
        model="$(printf        '%s\n' "$info" | awk -F: '/^[[:space:]]+model/      {gsub(/^ +| +$/,"",$2); print $2; exit}')"
        tech="$(printf         '%s\n' "$info" | awk -F: '/^[[:space:]]+technology/ {gsub(/^ +| +$/,"",$2); print $2; exit}')"
        cycles="$(printf       '%s\n' "$info" | awk -F: '/charge-cycles/           {gsub(/^ +| +$/,"",$2); print $2; exit}')"
        time_to_empty="$(printf '%s\n' "$info" | awk -F: '/time to empty/          {gsub(/^ +| +$/,"",$2); print $2; exit}')"
        time_to_full="$(printf  '%s\n' "$info" | awk -F: '/time to full/           {gsub(/^ +| +$/,"",$2); print $2; exit}')"

        printf '\n  %s── %s%s%s  (vendor: %s, model: %s, tech: %s)\n' \
            "$C_BOLD" "$C_BLUE" "$bat" "$C_RESET" \
            "${vendor:-?}" "${model:-?}" "${tech:-?}"

        log_info "State: ${state:-unknown}, charge: ${percent:-?}%, cycles: ${cycles:-?}"
        log_info "Energy-full (current): ${current:-?} Wh"
        log_info "Energy-full (design) : ${design:-?} Wh"
        [[ -n "${time_to_empty:-}" ]] && log_info "Time to empty: ${time_to_empty}"
        [[ -n "${time_to_full:-}"  ]] && log_info "Time to full : ${time_to_full}"

        # Cycle-count thresholds
        if [[ -n "${cycles:-}" ]] && [[ "$cycles" =~ ^[0-9]+$ ]]; then
            if (( cycles >= 1000 )); then
                log_fail "Charge cycles: ${cycles} (>=1000 — battery near end of design life)"
            elif (( cycles >= 500 )); then
                log_warn "Charge cycles: ${cycles} (>=500 — moderate wear expected)"
            else
                log_pass "Charge cycles: ${cycles}"
            fi
        fi

        # Charge-stop threshold (vendor-specific; e.g. Lenovo)
        local chg_stop="${bat#/org/freedesktop/UPower/devices/}"
        local sysfs_bat="/sys/class/power_supply/${chg_stop##*battery_}"
        if [[ -d "$sysfs_bat" ]]; then
            local stop_val
            for stop_val in "${sysfs_bat}/charge_control_end_threshold" \
                            "${sysfs_bat}/charge_stop_threshold"; do
                if [[ -r "$stop_val" ]]; then
                    log_info "Charge-stop threshold: $(cat "$stop_val")%"
                    break
                fi
            done
        fi

        if [[ -n "${design:-}" ]] && [[ -n "${current:-}" ]] \
           && awk "BEGIN{exit !($design > 0)}" 2>/dev/null; then
            wear="$(awk -v d="$design" -v c="$current" 'BEGIN{printf "%.1f", (1 - c/d) * 100}')"
            if   awk -v w="$wear" 'BEGIN{exit !(w >= 30)}'; then
                log_fail "Battery wear: ${wear}% (>=30% — replacement recommended)"
            elif awk -v w="$wear" 'BEGIN{exit !(w >= 15)}'; then
                log_warn "Battery wear: ${wear}% (>=15% — moderate)"
            elif awk -v w="$wear" 'BEGIN{exit !(w < 0)}'; then
                log_info "Battery wear: ${wear}% (current capacity reported above design)"
            else
                log_pass "Battery wear: ${wear}% (healthy)"
            fi
        else
            log_warn "Cannot compute wear: design=${design:-?}, current=${current:-?}"
        fi
    done <<< "$batteries"
}

# ===========================================================================
# 4) Firmware Updates  -- ENHANCED in v2
# ===========================================================================

check_firmware() {
    print_section "4) Firmware Updates  (fwupdmgr + HSI + Secure Boot + TPM)"

    # BIOS / UEFI info from DMI
    if [[ -r /sys/class/dmi/id/bios_vendor ]]; then
        local bios_vendor bios_version bios_date
        bios_vendor="$(cat /sys/class/dmi/id/bios_vendor 2>/dev/null || echo unknown)"
        bios_version="$(cat /sys/class/dmi/id/bios_version 2>/dev/null || echo unknown)"
        bios_date="$(cat /sys/class/dmi/id/bios_date 2>/dev/null || echo unknown)"
        log_info "BIOS: ${bios_vendor}  v${bios_version}  (${bios_date})"
    fi

    # Boot mode: UEFI vs Legacy
    if [[ -d /sys/firmware/efi ]]; then
        log_pass "Boot mode: UEFI"
    else
        log_warn "Boot mode: Legacy BIOS (consider switching to UEFI for Secure Boot/HSI)"
    fi

    # Secure Boot status
    if have_cmd mokutil; then
        local sb
        sb="$(mokutil --sb-state 2>/dev/null || true)"
        if [[ "$sb" == *"SecureBoot enabled"* ]]; then
            log_pass "Secure Boot: enabled"
        elif [[ "$sb" == *"SecureBoot disabled"* ]]; then
            log_warn "Secure Boot: disabled"
        else
            log_info "Secure Boot state unknown (mokutil: ${sb:-no output})"
        fi
    else
        log_info "mokutil not installed — install for Secure Boot status."
    fi

    # TPM presence + version
    if [[ -e /sys/class/tpm/tpm0 ]]; then
        local tpm_major tpm_minor tpm_manufacturer
        tpm_major="$(cat /sys/class/tpm/tpm0/tpm_version_major 2>/dev/null || echo "?")"
        tpm_minor="$(cat /sys/class/tpm/tpm0/tpm_version_minor 2>/dev/null || echo "?")"
        tpm_manufacturer="$(cat /sys/class/tpm/tpm0/tpm_vendor 2>/dev/null \
                            || cat /sys/class/tpm/tpm0/manufacturer 2>/dev/null \
                            || echo "?")"
        log_pass "TPM detected (version ${tpm_major}.${tpm_minor}, manufacturer: ${tpm_manufacturer})"
    else
        log_warn "No TPM device exposed at /sys/class/tpm/tpm0."
    fi

    if ! have_cmd fwupdmgr; then
        log_warn "'fwupdmgr' missing — install 'fwupd'."
        return
    fi

    if (( QUICK_MODE == 1 )); then
        log_info "--quick: skipping LVFS metadata refresh."
    else
        log_info "Refreshing firmware metadata (fwupdmgr refresh --force)..."
        if ! fwupdmgr refresh --force >/dev/null 2>&1; then
            log_warn "fwupdmgr refresh failed (offline or LVFS unreachable). Continuing with cached data."
        fi
    fi

    local updates rc
    updates="$(fwupdmgr get-updates 2>&1)"; rc=$?
    if [[ $rc -eq 0 ]] && printf '%s\n' "$updates" | grep -qiE 'No updatable|No updates|Devices with no available firmware updates'; then
        log_pass "No firmware updates pending."
    else
        if printf '%s\n' "$updates" | grep -qE '\b[Uu]pdate available'; then
            log_warn "Firmware updates available:"
        else
            log_info "fwupdmgr output:"
        fi
        while IFS= read -r line; do
            [[ -n "$line" ]] && log_detail "$line"
        done <<< "$updates"
    fi

    local sec
    sec="$(printf '%s\n' "$updates" | grep -iE 'security|cve-' || true)"
    if [[ -n "$sec" ]]; then
        log_warn "Firmware items mentioning security/CVE:"
        while IFS= read -r line; do
            [[ -n "$line" ]] && log_detail "$line"
        done <<< "$sec"
    fi

    # Full HSI report
    if fwupdmgr security --help >/dev/null 2>&1; then
        local hsi
        hsi="$(fwupdmgr security --no-authenticate 2>/dev/null \
               || fwupdmgr security 2>/dev/null \
               || true)"
        if [[ -n "$hsi" ]]; then
            local hsi_level
            hsi_level="$(printf '%s\n' "$hsi" | awk '/Host Security ID:/ {print $4; exit}')"
            if [[ -n "${hsi_level:-}" ]]; then
                case "$hsi_level" in
                    HSI:0|HSI:1) log_warn "Host Security ID: ${hsi_level} (low — UEFI hardening recommended)" ;;
                    HSI:2)        log_info "Host Security ID: ${hsi_level} (acceptable)" ;;
                    HSI:3|HSI:4|HSI:5) log_pass "Host Security ID: ${hsi_level}" ;;
                    *)            log_info "Host Security ID: ${hsi_level}" ;;
                esac
            fi
            log_info "Full HSI report:"
            while IFS= read -r line; do
                [[ -n "$line" ]] && log_detail "$line"
            done <<< "$hsi"
        fi
    fi
}

# ===========================================================================
# 5) RAM Integrity  -- ENHANCED in v2
# ===========================================================================

check_ram_integrity() {
    print_section "5) RAM Integrity  (EDAC + dmesg + per-DIMM SMBIOS)"

    if ! have_cmd dmesg; then
        log_warn "dmesg not available; skipping memory-error scan."
    else
        local edac mce
        # Match memory-related dmesg lines, but exclude EDAC/RAS init banners
        # ("EDAC MC: Ver: 3.0.0", "RAS: Correctable Errors collector
        # initialized.", "EDAC sbridge: registered", etc.) which are not
        # errors and previously triggered a noisy WARN on every boot.
        edac="$(dmesg --ctime 2>/dev/null \
                | grep -iE 'edac|memory error|correctable|uncorrectable' \
                | grep -ivE '(^|[^a-z])(ver:|initialized|registered|enabled at|reload of|collector|loaded)' \
                || true)"
        mce="$(dmesg --ctime 2>/dev/null \
               | grep -iE 'mce: .* (memory|dimm|channel)' \
               || true)"

        local total_ce=0 total_ue=0 found=0 ce_file ue_file
        if compgen -G "/sys/devices/system/edac/mc/mc*/ce_count" > /dev/null; then
            for ce_file in /sys/devices/system/edac/mc/mc*/ce_count; do
                ue_file="${ce_file%ce_count}ue_count"
                local ce ue
                ce="$(cat "$ce_file" 2>/dev/null || echo 0)"
                ue="$(cat "$ue_file" 2>/dev/null || echo 0)"
                total_ce=$(( total_ce + ce ))
                total_ue=$(( total_ue + ue ))
                found=1
                log_info "$(dirname "$ce_file" | xargs basename): correctable=${ce}, uncorrectable=${ue}"
            done
        fi

        if (( found == 1 )); then
            if (( total_ue > 0 )); then
                log_fail "EDAC reports ${total_ue} uncorrectable memory error(s) — replace affected DIMMs."
            elif (( total_ce > 0 )); then
                log_warn "EDAC reports ${total_ce} correctable memory error(s) — monitor."
            else
                log_pass "EDAC reports 0 correctable / 0 uncorrectable memory errors."
            fi
        else
            log_info "EDAC sysfs counters not available (driver may not be loaded for this CPU/RAM)."
        fi

        if [[ -n "$edac" ]]; then
            log_warn "Memory-related dmesg lines:"
            while IFS= read -r line; do
                [[ -n "$line" ]] && log_detail "$line"
            done <<< "$edac"
        else
            log_pass "No memory/EDAC errors in dmesg."
        fi

        if [[ -n "$mce" ]]; then
            log_warn "MCE memory-related lines in dmesg:"
            while IFS= read -r line; do
                [[ -n "$line" ]] && log_detail "$line"
            done <<< "$mce"
        fi
    fi

    # /proc/meminfo summary
    if [[ -r /proc/meminfo ]]; then
        local mt ma sw
        mt="$(awk '/^MemTotal:/      {print $2 " " $3}' /proc/meminfo)"
        ma="$(awk '/^MemAvailable:/  {print $2 " " $3}' /proc/meminfo)"
        sw="$(awk '/^SwapTotal:/     {print $2 " " $3}' /proc/meminfo)"
        log_info "Memory total / avail: ${mt} / ${ma}"
        log_info "Swap total: ${sw}"
    fi

    # Per-DIMM via dmidecode (type 17)
    if have_cmd dmidecode; then
        local dimm_total=0 dimm_populated=0
        local dmi_out
        dmi_out="$(dmidecode -t 17 2>/dev/null || true)"
        if [[ -n "$dmi_out" ]]; then
            log_info "Per-DIMM inventory (dmidecode -t 17):"
            # Walk handles
            local locator size speed manufacturer part type
            while IFS= read -r line; do
                if [[ "$line" =~ ^Handle ]]; then
                    if [[ -n "${locator:-}" ]]; then
                        dimm_total=$((dimm_total+1))
                        if [[ "${size:-}" != "No Module Installed" ]] && [[ -n "${size:-}" ]]; then
                            dimm_populated=$((dimm_populated+1))
                            log_detail "${locator}: ${size}, ${type:-?}, ${speed:-?}, ${manufacturer:-?} ${part:-?}"
                        else
                            log_detail "${locator}: empty"
                        fi
                    fi
                    locator=""; size=""; speed=""; manufacturer=""; part=""; type=""
                elif [[ "$line" != *Bank* && "$line" =~ Locator:[[:space:]]+(.*)$ ]]; then
                    # Skip "Bank Locator" lines via plain glob first; the
                    # second '=~' would clobber BASH_REMATCH if the order
                    # were swapped (set -u would then trip on
                    # BASH_REMATCH[1] when Bank doesn't match).
                    locator="${BASH_REMATCH[1]:-}"
                elif [[ "$line" =~ ^[[:space:]]*Size:[[:space:]]+(.*)$ ]]; then
                    size="${BASH_REMATCH[1]:-}"
                elif [[ "$line" =~ Configured\ Memory\ Speed:[[:space:]]+(.*)$ ]]; then
                    speed="${BASH_REMATCH[1]:-}"
                elif [[ -z "${speed:-}" && "$line" =~ ^[[:space:]]*Speed:[[:space:]]+(.*)$ ]]; then
                    speed="${BASH_REMATCH[1]:-}"
                elif [[ "$line" =~ Manufacturer:[[:space:]]+(.*)$ ]]; then
                    manufacturer="${BASH_REMATCH[1]:-}"
                elif [[ "$line" =~ Part\ Number:[[:space:]]+(.*)$ ]]; then
                    part="${BASH_REMATCH[1]:-}"
                elif [[ "$line" =~ ^[[:space:]]*Type:[[:space:]]+(DDR[0-9]+|LPDDR[0-9]+|DRAM|SDRAM|Unknown) ]]; then
                    type="${BASH_REMATCH[1]:-}"
                fi
            done <<< "$dmi_out"
            # last record
            if [[ -n "${locator:-}" ]]; then
                dimm_total=$((dimm_total+1))
                if [[ "${size:-}" != "No Module Installed" ]] && [[ -n "${size:-}" ]]; then
                    dimm_populated=$((dimm_populated+1))
                    log_detail "${locator}: ${size}, ${type:-?}, ${speed:-?}, ${manufacturer:-?} ${part:-?}"
                else
                    log_detail "${locator}: empty"
                fi
            fi
            log_info "DIMM slots populated: ${dimm_populated} / ${dimm_total}"
        fi
    else
        log_info "dmidecode not installed — per-DIMM inventory unavailable."
    fi
}

# ===========================================================================
# 6) CPU Health  -- NEW in v2
# ===========================================================================

check_cpu_health() {
    print_section "6) CPU Health  (governor / freq / vulns / microcode)"

    # CPU model + arch
    if have_cmd lscpu; then
        lscpu 2>/dev/null | awk -F: '
            /Model name|^Architecture|^CPU\(s\)|Vendor ID|^Thread\(s\) per core|^Core\(s\) per socket|^Socket\(s\)|^CPU max MHz|^CPU min MHz|Virtualization/ {
                gsub(/^ +/, "", $2); printf "         %-26s %s\n", $1":", $2
            }'
    elif [[ -r /proc/cpuinfo ]]; then
        grep -m1 'model name' /proc/cpuinfo | sed 's/^/         /'
    fi

    # Microcode revision
    if [[ -r /proc/cpuinfo ]]; then
        local microcode
        microcode="$(awk '/microcode/ {print $3; exit}' /proc/cpuinfo)"
        if [[ -n "${microcode:-}" ]]; then
            log_info "Microcode revision: ${microcode}"
        fi
    fi

    # CPU governor + frequency state
    if compgen -G "/sys/devices/system/cpu/cpu*/cpufreq/scaling_governor" > /dev/null; then
        local gov_set govs all_gov
        govs="$(awk 'FNR==1' /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor 2>/dev/null \
                | sort -u)"
        # Number of distinct governors
        gov_set="$(printf '%s\n' "$govs" | wc -l)"
        all_gov="$(printf '%s' "$govs" | tr '\n' ',' | sed 's/,$//')"
        log_info "CPU governor(s): ${all_gov}"
        # Determine AC state so we can grade the 'powersave' governor
        # appropriately: it's correct on battery, suspect on AC.
        local on_ac=0 ac_file ac_state
        for ac_file in /sys/class/power_supply/A*/online; do
            [[ -r "$ac_file" ]] || continue
            ac_state="$(cat "$ac_file" 2>/dev/null || echo 0)"
            [[ "$ac_state" == "1" ]] && on_ac=1
        done
        if [[ "$govs" == "powersave" ]]; then
            if (( on_ac == 1 )); then
                log_warn "All cores using 'powersave' on AC — CPU will be throttled in benchmarks."
            else
                log_info "All cores using 'powersave' (expected on battery)."
            fi
        elif [[ "$govs" == "performance" ]]; then
            log_warn "All cores using 'performance' — higher idle power draw."
        elif (( gov_set > 1 )); then
            log_warn "Mixed governors across cores — verify cpupower setup."
        else
            log_pass "Governor: ${all_gov}"
        fi
    fi

    # Min/max freq
    if [[ -r /sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq ]]; then
        local max_freq min_freq cur_freq
        max_freq="$(cat /sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq 2>/dev/null)"
        min_freq="$(cat /sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_min_freq 2>/dev/null)"
        cur_freq="$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq 2>/dev/null)"
        if [[ -n "${max_freq:-}" ]]; then
            log_info "cpu0 freq: cur=$(( cur_freq / 1000 ))MHz min=$(( min_freq / 1000 ))MHz max=$(( max_freq / 1000 ))MHz"
        fi
    fi

    # CPU vulnerabilities
    if compgen -G "/sys/devices/system/cpu/vulnerabilities/*" > /dev/null; then
        log_info "CPU vulnerability mitigations:"
        local vfile vname vval
        for vfile in /sys/devices/system/cpu/vulnerabilities/*; do
            [[ -r "$vfile" ]] || continue
            vname="$(basename "$vfile")"
            vval="$(cat "$vfile" 2>/dev/null)"
            if [[ "$vval" == "Not affected" ]]; then
                log_detail "$(printf "%-22s %s" "$vname" "$vval")"
            elif [[ "$vval" == Vulnerable* ]]; then
                log_warn "${vname}: ${vval}"
            else
                log_detail "$(printf "%-22s %s" "$vname" "$vval")"
            fi
        done
    fi

    # SMT / Hyper-threading
    if [[ -r /sys/devices/system/cpu/smt/active ]]; then
        local smt
        smt="$(cat /sys/devices/system/cpu/smt/active 2>/dev/null)"
        if [[ "$smt" == "1" ]]; then
            log_info "SMT (Hyper-Threading): enabled"
        else
            log_info "SMT (Hyper-Threading): disabled"
        fi
    fi

    # Load average vs cores
    if [[ -r /proc/loadavg && -r /proc/cpuinfo ]]; then
        local la1 la5 la15 cores
        read -r la1 la5 la15 _ <<< "$(cat /proc/loadavg)"
        cores="$(grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo 1)"
        log_info "Load: 1m=${la1}  5m=${la5}  15m=${la15}  cores=${cores}"
    fi
}

# ===========================================================================
# 7) GPU Health  -- NEW in v2
# ===========================================================================

check_gpu_health() {
    print_section "7) GPU Health  (NVIDIA / AMD / Intel + thermal + util)"

    # Enumerate GPUs via lspci
    if have_cmd lspci; then
        local gpus
        gpus="$(lspci 2>/dev/null | grep -iE 'vga|3d|display' || true)"
        if [[ -z "$gpus" ]]; then
            log_info "No GPU detected by lspci."
            return
        fi
        log_info "GPU(s) detected:"
        while IFS= read -r line; do
            [[ -n "$line" ]] && log_detail "$line"
        done <<< "$gpus"
    else
        log_info "lspci not installed (pciutils)."
    fi

    # NVIDIA via nvidia-smi
    if have_cmd nvidia-smi; then
        local nv_out
        nv_out="$(nvidia-smi --query-gpu=name,driver_version,temperature.gpu,utilization.gpu,memory.used,memory.total,power.draw,power.limit --format=csv,noheader 2>/dev/null || true)"
        if [[ -n "$nv_out" ]]; then
            log_info "NVIDIA GPU(s):"
            while IFS= read -r line; do
                [[ -n "$line" ]] && log_detail "$line"
            done <<< "$nv_out"

            # Throttle reasons
            local nv_throttle
            nv_throttle="$(nvidia-smi --query-gpu=clocks_throttle_reasons.active --format=csv,noheader 2>/dev/null || true)"
            if [[ -n "$nv_throttle" ]] && [[ "$nv_throttle" != "0x0000000000000000" ]]; then
                log_warn "NVIDIA throttle reasons active: ${nv_throttle}"
            fi

            # Temperature thresholds
            local nv_temp
            nv_temp="$(nvidia-smi --query-gpu=temperature.gpu --format=csv,noheader,nounits 2>/dev/null | head -n1)"
            if [[ "${nv_temp:-}" =~ ^[0-9]+$ ]]; then
                if (( nv_temp >= 85 )); then
                    log_fail "NVIDIA GPU temp = ${nv_temp}°C (>=85°C — likely throttling)"
                elif (( nv_temp >= 75 )); then
                    log_warn "NVIDIA GPU temp = ${nv_temp}°C"
                else
                    log_pass "NVIDIA GPU temp = ${nv_temp}°C"
                fi
            fi

            # ECC errors (server-class cards)
            local nv_ecc
            nv_ecc="$(nvidia-smi --query-gpu=ecc.errors.uncorrected.aggregate.total --format=csv,noheader,nounits 2>/dev/null || true)"
            if [[ "${nv_ecc:-}" =~ ^[0-9]+$ ]] && (( nv_ecc > 0 )); then
                log_fail "NVIDIA aggregate uncorrected ECC errors: ${nv_ecc}"
            fi
        fi
    fi

    # AMD via /sys/class/drm (radeon/amdgpu)
    local card
    for card in /sys/class/drm/card*; do
        [[ -d "$card" ]] || continue
        # Skip render nodes etc; only "cardN" with numeric suffix
        local cn; cn="$(basename "$card")"
        if [[ "$cn" =~ ^card[0-9]+$ ]]; then
            local hwmon
            for hwmon in "${card}/device/hwmon"/hwmon*/; do
                [[ -d "$hwmon" ]] || continue
                local name temp_milli temp_c
                name="$(cat "${hwmon}name" 2>/dev/null || echo "?")"
                if [[ -r "${hwmon}temp1_input" ]]; then
                    temp_milli="$(cat "${hwmon}temp1_input" 2>/dev/null || echo 0)"
                    temp_c=$(( temp_milli / 1000 ))
                    log_info "${cn} (${name}): GPU temp = ${temp_c}°C"
                    if (( temp_c >= 85 )); then
                        log_fail "${cn} GPU temp = ${temp_c}°C (>=85°C)"
                    elif (( temp_c >= 75 )); then
                        log_warn "${cn} GPU temp = ${temp_c}°C"
                    fi
                fi
                # GPU power
                if [[ -r "${hwmon}power1_average" ]]; then
                    local power_uW
                    power_uW="$(cat "${hwmon}power1_average" 2>/dev/null || echo 0)"
                    log_info "${cn}: avg power = $(awk -v p="$power_uW" 'BEGIN{printf "%.1f", p/1000000}') W"
                fi
            done
            # GPU busy %
            if [[ -r "${card}/device/gpu_busy_percent" ]]; then
                log_info "${cn}: gpu_busy_percent = $(cat "${card}/device/gpu_busy_percent")%"
            fi
            # VRAM info
            if [[ -r "${card}/device/mem_info_vram_total" ]]; then
                local total_b used_b
                total_b="$(cat "${card}/device/mem_info_vram_total" 2>/dev/null || echo 0)"
                used_b="$(cat "${card}/device/mem_info_vram_used" 2>/dev/null || echo 0)"
                if (( total_b > 0 )); then
                    log_info "${cn}: VRAM $(numfmt --to=iec --suffix=B "$used_b" 2>/dev/null || echo "${used_b}B") / $(numfmt --to=iec --suffix=B "$total_b" 2>/dev/null || echo "${total_b}B")"
                fi
            fi
        fi
    done

    if ! have_cmd nvidia-smi && ! compgen -G "/sys/class/drm/card*" >/dev/null; then
        log_info "No NVIDIA tools and no /sys/class/drm — likely a headless/container environment."
    fi
}

# ===========================================================================
# 8) PCIe & USB Bus  -- NEW in v2
# ===========================================================================

check_pcie_usb() {
    print_section "8) PCIe & USB Bus  (link speed/width + AER + USB devices)"

    if have_cmd lspci; then
        log_info "PCIe link speed/width per device:"
        # -vv requires root and is huge; parse just the LnkSta lines
        local lspci_out
        lspci_out="$(lspci -vv 2>/dev/null || true)"
        if [[ -n "$lspci_out" ]]; then
            local current_dev=""
            while IFS= read -r line; do
                if [[ "$line" =~ ^[0-9a-f]{2}:[0-9a-f]{2}\.[0-9a-f] ]]; then
                    current_dev="$(printf '%s' "$line" | sed 's/^\([0-9a-f:.]\+\) \([^[]*\) \[.*$/\1 \2/' | cut -c 1-72)"
                fi
                if [[ "$line" =~ LnkSta:[[:space:]]+Speed[[:space:]]+([^,]+),[[:space:]]+Width[[:space:]]+(x[0-9]+) ]]; then
                    log_detail "  ${current_dev}  ->  ${BASH_REMATCH[1]} ${BASH_REMATCH[2]}"
                fi
                # Capture any AER (CESta/UESta) error lines
                if [[ "$line" == *"CESta"*"+ "* || "$line" == *"UESta"*"+ "* ]]; then
                    log_warn "PCIe AER on ${current_dev}: ${line}"
                fi
            done <<< "$lspci_out"
        fi
    else
        log_info "lspci not installed; skipping PCIe link audit."
    fi

    # PCIe AER counters via sysfs
    if compgen -G "/sys/bus/pci/devices/*/aer_dev_correctable" > /dev/null; then
        local aer_total_ce=0 aer_total_ue=0 dev
        for dev in /sys/bus/pci/devices/*/aer_dev_correctable; do
            local ce ue dpath
            dpath="$(dirname "$dev")"
            ce="$(awk '{s+=$2} END {print s+0}' "$dev" 2>/dev/null || echo 0)"
            ue="$(awk '{s+=$2} END {print s+0}' "${dpath}/aer_dev_uncorrectable" 2>/dev/null || echo 0)"
            if (( ce > 0 || ue > 0 )); then
                log_warn "$(basename "$dpath"): AER correctable=${ce}  uncorrectable=${ue}"
            fi
            aer_total_ce=$(( aer_total_ce + ce ))
            aer_total_ue=$(( aer_total_ue + ue ))
        done
        if (( aer_total_ue > 0 )); then
            log_fail "Total PCIe uncorrectable AER errors: ${aer_total_ue}"
        elif (( aer_total_ce > 0 )); then
            log_warn "Total PCIe correctable AER errors: ${aer_total_ce}"
        else
            log_pass "PCIe AER: 0 correctable / 0 uncorrectable."
        fi
    fi

    # USB devices
    if have_cmd lsusb; then
        local usb_count
        usb_count="$(lsusb 2>/dev/null | wc -l)"
        log_info "USB devices: ${usb_count} attached."
        lsusb 2>/dev/null | sed 's/^/         /'
    fi

    # USB error events in dmesg.
    # Match only genuine error/warning keywords; the previous broad
    # 'xhci_hcd' match captured every boot-time enumeration line
    # ("xHCI Host Controller", "new USB bus registered", "Host supports
    # USB 3.0 SuperSpeed", etc.) and produced a false-positive WARN on
    # every healthy system.
    if have_cmd dmesg; then
        local usb_errs
        usb_errs="$(dmesg --ctime 2>/dev/null \
                    | grep -iE '(usb|xhci).*\b(error|fail|failed|cannot|unable|disconnect|reset|timeout|stall|halted|babble|over.?current|not responding|descriptor read.*error|device not accepting)\b' \
                    | tail -n 5 || true)"
        if [[ -n "$usb_errs" ]]; then
            log_warn "Recent USB error events (last 5):"
            while IFS= read -r line; do
                [[ -n "$line" ]] && log_detail "$line"
            done <<< "$usb_errs"
        else
            log_pass "No recent USB error events in dmesg."
        fi
    fi
}

# ===========================================================================
# 9) System Inventory (DMI)  -- NEW in v2
# ===========================================================================

check_system_inventory() {
    print_section "9) System Inventory  (DMI / SMBIOS)"

    if [[ -d /sys/class/dmi/id ]]; then
        local field
        for field in sys_vendor product_name product_version product_serial \
                     board_vendor board_name board_version \
                     chassis_vendor chassis_type chassis_serial \
                     bios_vendor bios_version bios_date bios_release; do
            if [[ -r "/sys/class/dmi/id/${field}" ]]; then
                local val
                val="$(cat "/sys/class/dmi/id/${field}" 2>/dev/null)"
                [[ -n "$val" ]] && printf '         %-20s %s\n' "${field}:" "$val"
            fi
        done
    fi

    if have_cmd dmidecode && (( QUICK_MODE == 0 )); then
        local sysinfo
        sysinfo="$(dmidecode -t system 2>/dev/null | head -n 30 || true)"
        if [[ -n "$sysinfo" ]]; then
            log_info "dmidecode -t system (top):"
            while IFS= read -r line; do
                [[ -n "$line" ]] && log_detail "$line"
            done <<< "$sysinfo"
        fi
    fi

    # Boot mode / Secure Boot recap (cross-checked with module 4)
    if [[ -d /sys/firmware/efi ]]; then
        log_info "Firmware: UEFI"
    else
        log_info "Firmware: Legacy BIOS"
    fi
}

# ===========================================================================
# 10) Diagnostic Report  -- NEW in v2
# ===========================================================================

run_diagnostic_report() {
    install -d -m 0750 "$REPORT_DIR" 2>/dev/null || {
        log_fail "Cannot create ${REPORT_DIR}."
        return 1
    }

    local stamp file
    stamp="$(date '+%Y%m%d-%H%M%S')"
    file="${REPORT_DIR}/hardware-health-report-${stamp}.txt"
    log_info "Writing diagnostic report to: ${file}"

    (
        export BATCH_MODE=1
        run_full_audit
    ) 2>&1 | sed -E 's/\x1B\[[0-9;]*[mK]//g' | tee "$file" >/dev/null

    if [[ -s "$file" ]]; then
        log_pass "Report saved: ${file}  ($(du -h "$file" 2>/dev/null | cut -f1))"
    else
        log_fail "Report file is empty — bundling failed."
    fi
}

# ---------------------------------------------------------------------------
# Final summary
# ---------------------------------------------------------------------------

print_summary() {
    print_section "Audit Summary"
    printf '  %sPASS :%s %d\n' "$C_GREEN"  "$C_RESET" "$PASS_COUNT"
    printf '  %sWARN :%s %d\n' "$C_YELLOW" "$C_RESET" "$WARN_COUNT"
    printf '  %sFAIL :%s %d\n' "$C_RED"    "$C_RESET" "$FAIL_COUNT"
    printf '\n'

    if (( FAIL_COUNT > 0 )); then
        printf '%s%sResult: HARDWARE ATTENTION REQUIRED — %d failing check(s).%s\n' \
            "$C_BOLD" "$C_RED" "$FAIL_COUNT" "$C_RESET"
    elif (( WARN_COUNT > 0 )); then
        printf '%s%sResult: REVIEW RECOMMENDED — %d warning(s).%s\n' \
            "$C_BOLD" "$C_YELLOW" "$WARN_COUNT" "$C_RESET"
    else
        printf '%s%sResult: OK — hardware appears healthy.%s\n' \
            "$C_BOLD" "$C_GREEN" "$C_RESET"
    fi
    printf '\n  %sReport generated:%s %s\n\n' \
        "$C_BOLD" "$C_RESET" "$REPORT_TIMESTAMP"
}

# ---------------------------------------------------------------------------
# Audit driver (used both interactively and by --report)
# ---------------------------------------------------------------------------

run_full_audit() {
    print_header

    if (( REPORT_MODE == 0 )); then
        ensure_tools smartctl nvme sensors upower fwupdmgr dmidecode lspci lsusb mokutil
    fi

    check_storage_health
    check_thermals
    check_battery
    check_firmware
    check_ram_integrity
    check_cpu_health
    check_gpu_health
    check_pcie_usb
    check_system_inventory

    print_summary
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

print_help() {
    cat <<EOF
${SCRIPT_NAME} v${SCRIPT_VERSION} — Hardware Health Audit (Fedora 44)

Usage:
  sudo ${SCRIPT_NAME}                      # full audit, interactive prompts
  sudo ${SCRIPT_NAME} --report             # write timestamped report to file
  sudo ${SCRIPT_NAME} --quick              # skip slow checks (LVFS refresh, dmidecode -t system)
  sudo ${SCRIPT_NAME} --no-install         # never auto-install missing tools
  sudo ${SCRIPT_NAME} -h, --help           # this help

Environment:
  NO_COLOR=1                               # disable ANSI colors
  BATCH_MODE=1                             # never prompt; never install missing tools
  SMART_SHORT_TEST=1                       # queue smartctl -t short on each disk
EOF
}

parse_args() {
    local arg
    for arg in "$@"; do
        case "$arg" in
            --report)        REPORT_MODE=1 ;;
            --quick)         QUICK_MODE=1 ;;
            --no-install)    NO_INSTALL=1 ;;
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

    if [[ -r /etc/os-release ]]; then
        # shellcheck disable=SC1091
        . /etc/os-release
    fi

    if (( REPORT_MODE == 1 )); then
        run_diagnostic_report
    else
        run_full_audit
    fi
}

main "$@"
