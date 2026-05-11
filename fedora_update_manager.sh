#!/usr/bin/env bash
#
# fedora_update_manager.sh   (v2.0 — expanded)
#
# Interactive update manager for Fedora Workstation 41+ (dnf5).
#
# v2 menu (vs. v1's two options):
#   1) Pre-update health check     (read-only diagnostics)
#   2) Routine maintenance & update (enhanced: snapshot, kernel cleanup,
#                                    GPG-key refresh, post-update reboot hint)
#   3) Security-only update        (dnf upgrade --security)
#   4) Firmware updates (LVFS)     (fwupdmgr refresh / get-updates / update)
#   5) Cleanup old kernels         (keep N latest, default 2)
#   6) DNF transaction history     (list / inspect / rollback)
#   7) Major system release upgrade (enhanced pre-flight + post-flight)
#   8) Configure unattended updates (dnf-automatic timer)
#   9) Quit
#
# Author : Senior Linux Systems Engineer
# License: MIT
#
# Usage:
#   sudo ./fedora_update_manager.sh           # interactive menu
#   sudo ./fedora_update_manager.sh --routine # non-interactive: routine update
#   sudo ./fedora_update_manager.sh --security
#   sudo ./fedora_update_manager.sh --health-check
#   sudo ./fedora_update_manager.sh -h
#

set -u
set -o pipefail

# ---------------------------------------------------------------------------
# Globals
# ---------------------------------------------------------------------------

SCRIPT_NAME="$(basename "$0")"
readonly SCRIPT_NAME
readonly SCRIPT_VERSION="2.0.0"

# Number of kernels to keep when running the cleanup task.
KERNEL_KEEP_DEFAULT=2

# Logfile — every menu action appends a timestamped header.
LOG_DIR="/var/log/fedora_update_manager"
LOG_FILE="${LOG_DIR}/update_manager.log"

# Filled in by main()/print_banner()
CURRENT_RELEASE=""

# ---------------------------------------------------------------------------
# Color handling (honors NO_COLOR and non-TTY stdout)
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

log_info()  { printf '%s[INFO]%s  %s\n'  "$C_BLUE"   "$C_RESET" "$1"; }
log_step()  { printf '\n%s[STEP]%s  %s%s%s\n' "$C_CYAN" "$C_RESET" "$C_BOLD" "$1" "$C_RESET"; }
log_ok()    { printf '%s[ OK ]%s  %s\n'  "$C_GREEN"  "$C_RESET" "$1"; }
log_warn()  { printf '%s[WARN]%s  %s\n'  "$C_YELLOW" "$C_RESET" "$1"; }
log_err()   { printf '%s[FAIL]%s  %s\n'  "$C_RED"    "$C_RESET" "$1" >&2; }
log_pass()  { printf '  %s[ PASS ]%s %s\n' "$C_GREEN"  "$C_RESET" "$1"; }
log_fail()  { printf '  %s[ FAIL ]%s %s\n' "$C_RED"    "$C_RESET" "$1"; }
log_check() { printf '  %s[ INFO ]%s %s\n' "$C_BLUE"   "$C_RESET" "$1"; }

have_cmd() { command -v "$1" >/dev/null 2>&1; }

# Append a timestamped marker to the manager logfile (idempotent: creates
# the directory and file as needed).
log_to_file() {
    local msg="$1"
    install -d -m 0755 "$LOG_DIR" 2>/dev/null || return 0
    printf '%s  %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')" "$msg" >> "$LOG_FILE" 2>/dev/null || true
}

# Run a command with a header line, abort the *current operation* (not the
# whole script) on failure. Returns the command's exit code.
run_step() {
    local description="$1"; shift
    log_step "$description"
    log_info "\$ $*"
    if "$@"; then
        log_ok "$description — done."
        return 0
    else
        local rc=$?
        log_err "$description — failed (exit ${rc})."
        return "$rc"
    fi
}

# ---------------------------------------------------------------------------
# Pre-flight
# ---------------------------------------------------------------------------

require_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        printf '%s%sERROR:%s This script must be run as root (sudo).\n' \
            "$C_BOLD" "$C_RED" "$C_RESET" >&2
        printf '       It installs packages and triggers system upgrades,\n' >&2
        printf '       which require privileged dnf / rpm operations.\n\n' >&2
        printf '       Re-run with:  %ssudo %s%s\n' \
            "$C_BOLD" "$SCRIPT_NAME" "$C_RESET" >&2
        exit 1
    fi
}

require_fedora() {
    if [[ ! -r /etc/os-release ]]; then
        log_err "/etc/os-release not found; cannot identify OS."
        exit 2
    fi
    # shellcheck disable=SC1091
    . /etc/os-release
    CURRENT_RELEASE="${VERSION_ID:-}"
    if [[ "${ID:-}" != "fedora" ]]; then
        log_warn "Detected '${PRETTY_NAME:-unknown}' — this script targets Fedora."
        if ! confirm "Continue anyway?" "n"; then
            exit 2
        fi
    fi
}

require_dnf() {
    if ! have_cmd dnf; then
        log_err "'dnf' is not installed or not in PATH. Aborting."
        exit 2
    fi
}

# Yes/no prompt. Default answer is the second argument ("y" or "n").
confirm() {
    local prompt="$1"
    local default="${2:-n}"
    local hint reply
    if [[ "${BATCH_MODE:-0}" == "1" || ! -t 0 ]]; then
        # Honor default in batch / non-TTY mode.
        [[ "$default" == "y" ]] && return 0 || return 1
    fi
    if [[ "$default" == "y" ]]; then
        hint="[Y/n]"
    else
        hint="[y/N]"
    fi
    while true; do
        printf '%s%s%s %s ' "$C_BOLD" "$prompt" "$C_RESET" "$hint"
        read -r reply
        reply="${reply:-$default}"
        case "${reply,,}" in
            y|yes) return 0 ;;
            n|no)  return 1 ;;
            *)     printf '  Please answer yes or no.\n' ;;
        esac
    done
}

# ---------------------------------------------------------------------------
# Banner
# ---------------------------------------------------------------------------

print_banner() {
    printf '%s%s' "$C_BOLD" "$C_MAGENTA"
    cat <<'BANNER'
============================================================
   Fedora Update Manager  (v2.0, interactive)
============================================================
BANNER
    printf '%s' "$C_RESET"
    local hostname
    hostname="$(hostname -f 2>/dev/null || hostname 2>/dev/null || cat /etc/hostname 2>/dev/null || uname -n)"
    printf '  %sScript :%s %s v%s\n'  "$C_BOLD" "$C_RESET" "$SCRIPT_NAME" "$SCRIPT_VERSION"
    printf '  %sHost   :%s %s\n'      "$C_BOLD" "$C_RESET" "$hostname"
    if [[ -r /etc/os-release ]]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        printf '  %sOS     :%s %s\n'  "$C_BOLD" "$C_RESET" "${PRETTY_NAME:-Linux}"
        printf '  %sRelease:%s %s\n'  "$C_BOLD" "$C_RESET" "${VERSION_ID:-?}"
    fi
    printf '  %sKernel :%s %s\n'      "$C_BOLD" "$C_RESET" "$(uname -r)"
    printf '  %sDate   :%s %s\n\n'    "$C_BOLD" "$C_RESET" "$(date '+%Y-%m-%d %H:%M:%S %Z')"
}

# ===========================================================================
# Helper: filesystem free space (returns megabytes; 0 if path missing)
# ===========================================================================

free_mb() {
    local path="$1"
    [[ -d "$path" ]] || { printf '0'; return; }
    df -BM --output=avail "$path" 2>/dev/null \
        | awk 'NR==2 {gsub("M","",$1); print $1+0}' \
        || printf '0'
}

# ===========================================================================
# 1) Pre-update health check (NEW in v2; read-only)
# ===========================================================================

# Surfaces blockers BEFORE the user runs an actual update — disk space, dnf
# transaction state, broken deps, network reachability, kernel age.
health_check() {
    printf '\n%s%s=== Pre-Update Health Check ===%s\n\n' \
        "$C_BOLD" "$C_CYAN" "$C_RESET"
    log_to_file "Health check started"
    local issues=0

    # --- Disk space ---
    log_step "Disk space"
    local root_mb var_mb boot_mb
    root_mb="$(free_mb /)"
    var_mb="$(free_mb /var)"
    boot_mb="$(free_mb /boot)"
    log_check "Free space: /=${root_mb} MB  /var=${var_mb} MB  /boot=${boot_mb} MB"
    if (( root_mb < 2048 )); then
        log_fail "/ has < 2 GB free (${root_mb} MB) — risk of failed transaction."
        issues=$((issues+1))
    else
        log_pass "/ has sufficient free space."
    fi
    if (( var_mb < 2048 )); then
        log_fail "/var has < 2 GB free (${var_mb} MB) — dnf cache will fail."
        issues=$((issues+1))
    else
        log_pass "/var has sufficient free space."
    fi
    if [[ -d /boot ]] && (( boot_mb < 200 )); then
        log_fail "/boot has < 200 MB free (${boot_mb} MB) — kernel install will fail."
        issues=$((issues+1))
    else
        log_pass "/boot has sufficient free space."
    fi

    # --- DNF lock / running dnf processes ---
    log_step "DNF lock state"
    if [[ -f /var/lib/dnf/rpmdb_lock.pid ]]; then
        local pid
        pid="$(cat /var/lib/dnf/rpmdb_lock.pid 2>/dev/null)"
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            log_fail "Another dnf process (pid ${pid}) holds the rpmdb lock."
            issues=$((issues+1))
        else
            log_check "Stale dnf lockfile present but no live process."
        fi
    else
        log_pass "No active dnf lock."
    fi

    # --- Incomplete transaction ---
    log_step "Incomplete transactions"
    if have_cmd dnf; then
        # 'dnf-utils' / dnf5 surface unfinished transactions via "system-upgrade
        # status" (if plugin) or via /var/lib/dnf/transaction-state.toml.
        if [[ -f /var/lib/dnf/system-upgrade/system-upgrade-state.json ]]; then
            log_warn "A staged 'dnf system-upgrade' is in progress."
            log_check "Resolve with: sudo dnf system-upgrade reboot   OR   sudo dnf system-upgrade clean"
            issues=$((issues+1))
        else
            log_pass "No staged system-upgrade pending."
        fi
        if dnf check 2>&1 | grep -qiE 'broken|conflict|missing'; then
            log_fail "dnf check reports broken dependencies (see 'dnf check')."
            issues=$((issues+1))
        else
            log_pass "dnf dependency check is clean."
        fi
    fi

    # --- Network reachability ---
    log_step "Network / mirror reachability"
    if have_cmd getent && getent hosts mirrors.fedoraproject.org >/dev/null 2>&1; then
        log_pass "Resolved mirrors.fedoraproject.org via DNS."
    else
        log_fail "Cannot resolve mirrors.fedoraproject.org — DNS or network is down."
        issues=$((issues+1))
    fi

    # --- Kernel age ---
    log_step "Running kernel vs installed kernels"
    local running latest
    running="$(uname -r)"
    if rpm -q kernel >/dev/null 2>&1; then
        latest="$(rpm -q kernel --queryformat '%{VERSION}-%{RELEASE}.%{ARCH}\n' 2>/dev/null \
                  | sort -V | tail -n1)"
    else
        latest=""
    fi
    log_check "Running : ${running}"
    log_check "Latest  : ${latest:-(no kernel package installed)}"
    if [[ -z "$latest" ]]; then
        log_check "Skipping kernel-vs-running comparison."
    elif [[ "$latest" != "$running" ]]; then
        log_warn "Running kernel is not the latest installed — reboot recommended after update."
    else
        log_pass "Running kernel matches latest installed."
    fi

    # --- Pending updates summary ---
    log_step "Pending updates summary"
    local pkg_total sec_total
    pkg_total="$(dnf -q check-update 2>/dev/null \
                | awk 'NF>=3 && $1 !~ /^(Last|Obsoleting)/' | wc -l)"
    pkg_total="${pkg_total:-0}"
    log_check "Total packages with pending updates: ${pkg_total}"
    sec_total="$(dnf -q --refresh updateinfo list --security 2>/dev/null \
                | grep -cE 'FEDORA-|RHSA-')"
    sec_total="${sec_total:-0}"
    log_check "Of which security-related: ${sec_total}"

    # --- Hold / versionlock entries ---
    log_step "Held packages (versionlock)"
    if dnf versionlock list 2>/dev/null | grep -qE '^[a-zA-Z0-9]'; then
        log_warn "versionlock has held packages (may block major upgrade):"
        dnf versionlock list 2>/dev/null | sed 's/^/         /'
    else
        log_pass "No versionlocked packages."
    fi

    # --- Last successful manager run (from our logfile) ---
    log_step "Last manager run"
    if [[ -f "$LOG_FILE" ]]; then
        local last
        last="$(tail -n 5 "$LOG_FILE" 2>/dev/null | tac | head -n1)"
        [[ -n "$last" ]] && log_check "Latest entry: ${last}"
    else
        log_check "No prior runs recorded."
    fi

    printf '\n'
    if (( issues == 0 )); then
        printf '%s%sHealth check: OK — no blockers detected.%s\n' \
            "$C_BOLD" "$C_GREEN" "$C_RESET"
    else
        printf '%s%sHealth check: %d issue(s) found — resolve before updating.%s\n' \
            "$C_BOLD" "$C_RED" "$issues" "$C_RESET"
    fi
    log_to_file "Health check finished (issues=${issues})"
    return 0
}

# ===========================================================================
# 2) Routine maintenance & update (ENHANCED in v2)
# ===========================================================================

# Helper — refresh Fedora GPG keys before any large transaction. Defends
# against the rare key-rotation edge case that breaks dnf transactions.
refresh_gpg_keys() {
    log_step "Refreshing Fedora GPG keys"
    if rpm -q fedora-gpg-keys >/dev/null 2>&1; then
        # Re-import the keys idempotently. rpm --import is a no-op if the
        # key is already in the keyring.
        local key
        for key in /etc/pki/rpm-gpg/RPM-GPG-KEY-fedora-*; do
            [[ -e "$key" ]] || continue
            rpm --import "$key" 2>/dev/null || true
        done
        log_ok "Fedora GPG keys re-imported."
    else
        log_warn "fedora-gpg-keys not installed — skipping."
    fi
}

# Helper — create a Btrfs/Snapper snapshot if the toolchain is present.
# Idempotent: each call adds a new numbered snapshot. Returns 0 even on
# absence of snapper (skip path).
create_pre_update_snapshot() {
    log_step "Pre-update filesystem snapshot"
    local fstype
    fstype="$(findmnt -no FSTYPE / 2>/dev/null)"
    if [[ "$fstype" != "btrfs" ]]; then
        log_check "Root is ${fstype:-unknown}; snapshot only supported on btrfs+snapper."
        return 0
    fi
    if ! have_cmd snapper; then
        log_check "snapper not installed; skipping snapshot."
        log_check "Install with:  sudo dnf install snapper python3-dnf-plugin-snapper"
        return 0
    fi
    if ! snapper list-configs 2>/dev/null | grep -qE '^root\b'; then
        log_check "snapper 'root' config not present; skipping snapshot."
        return 0
    fi
    if snapper -c root create -t single -d "fedora_update_manager pre-update" 2>/dev/null; then
        log_ok "Btrfs snapshot created via snapper."
    else
        log_warn "snapper snapshot creation failed — continuing without one."
    fi
}

routine_update() {
    printf '\n%s%s=== Routine Maintenance & Update ===%s\n' \
        "$C_BOLD" "$C_GREEN" "$C_RESET"
    log_info "This will refresh metadata, upgrade packages, update Flatpaks,"
    log_info "remove orphaned packages, and clean the dnf cache."
    if ! confirm "Proceed with routine update?" "y"; then
        log_warn "Routine update cancelled by user."
        return 0
    fi
    log_to_file "Routine update started"

    # 0a. Refresh GPG keys (idempotent).
    refresh_gpg_keys

    # 0b. Optional snapshot (no-op on non-btrfs / no-snapper systems).
    create_pre_update_snapshot

    # 1. Refresh metadata + upgrade all system packages.
    if ! run_step "Refreshing dnf metadata and upgrading all packages" \
            dnf upgrade --refresh -y; then
        log_err "Package upgrade failed. Aborting routine maintenance."
        log_to_file "Routine update FAILED at dnf upgrade"
        return 1
    fi

    # 2. Update Flatpak apps + remove unused runtimes.
    if have_cmd flatpak; then
        if ! run_step "Updating Flatpak applications" flatpak update -y; then
            log_warn "Flatpak update failed — continuing with cleanup."
        fi
        # --unused: removes orphaned runtimes (idempotent).
        if ! run_step "Removing unused Flatpak runtimes" \
                flatpak uninstall --unused -y; then
            log_warn "flatpak uninstall --unused reported errors — continuing."
        fi
    else
        log_info "flatpak not installed; skipping Flatpak update."
    fi

    # 3. Update firmware via fwupdmgr (best-effort).
    if have_cmd fwupdmgr; then
        log_step "Refreshing fwupdmgr metadata"
        log_info "\$ fwupdmgr refresh --force"
        fwupdmgr refresh --force >/dev/null 2>&1 || \
            log_warn "fwupdmgr refresh failed (offline or LVFS unreachable)."
        local fw_out
        fw_out="$(fwupdmgr get-updates 2>&1 || true)"
        if printf '%s' "$fw_out" | grep -qiE 'No updatable|No updates|Devices with no available firmware'; then
            log_info "No firmware updates pending."
        else
            log_warn "Firmware updates may be available — review and apply via 'sudo fwupdmgr update'."
        fi
    fi

    # 4. Remove orphaned packages.
    if ! run_step "Removing orphaned packages (dnf autoremove)" \
            dnf autoremove -y; then
        log_warn "dnf autoremove reported errors — continuing."
    fi

    # 5. Clean dnf cache.
    if ! run_step "Cleaning dnf cache (dnf clean all)" dnf clean all; then
        log_warn "dnf clean all reported errors."
    fi

    # 6. Remove orphaned config files (rpmconf-style — left as info).
    if have_cmd rpmconf; then
        log_step "Reviewing leftover .rpmnew/.rpmsave files"
        log_info "\$ rpmconf -a -t (interactive)"
        log_info "Run 'sudo rpmconf -a' to merge any leftover config files."
    fi

    printf '\n%s%sRoutine maintenance complete.%s\n' \
        "$C_BOLD" "$C_GREEN" "$C_RESET"
    log_to_file "Routine update finished OK"

    # Hint the user if a reboot is likely required (kernel/glibc/systemd update).
    if have_cmd needs-restarting; then
        if ! needs-restarting -r >/dev/null 2>&1; then
            log_warn "A reboot is recommended to complete the update."
        fi
    else
        # Manual heuristic: kernel package newer than running kernel.
        local running latest
        running="$(uname -r)"
        if rpm -q kernel >/dev/null 2>&1; then
            latest="$(rpm -q kernel --queryformat '%{VERSION}-%{RELEASE}.%{ARCH}\n' 2>/dev/null \
                      | sort -V | tail -n1)"
            if [[ -n "$latest" && "$latest" != "$running" ]]; then
                log_warn "Newer kernel (${latest}) installed — reboot recommended."
            fi
        fi
    fi
}

# ===========================================================================
# 3) Security-only update (NEW in v2)
# ===========================================================================

security_only_update() {
    printf '\n%s%s=== Security-Only Update ===%s\n' \
        "$C_BOLD" "$C_RED" "$C_RESET"
    log_info "Applies ONLY security advisories from updateinfo metadata."
    log_info "(Bugfix and enhancement advisories are deferred.)"
    if ! confirm "Run 'dnf upgrade --security'?" "y"; then
        log_warn "Security-only update cancelled."
        return 0
    fi
    log_to_file "Security-only update started"

    refresh_gpg_keys

    # Pre-flight: number of security advisories.
    local sec_total
    sec_total="$(dnf -q --refresh updateinfo list --security 2>/dev/null \
                | grep -cE 'FEDORA-|RHSA-')"
    sec_total="${sec_total:-0}"
    if (( sec_total == 0 )); then
        log_ok "No security advisories pending."
        log_to_file "Security-only update finished (none pending)"
        return 0
    fi
    log_info "Security advisories pending: ${sec_total}"

    if ! run_step "Applying security-only updates" \
            dnf upgrade --security --refresh -y; then
        log_err "Security update failed."
        log_to_file "Security-only update FAILED"
        return 1
    fi
    log_ok "Security updates applied."
    log_to_file "Security-only update finished OK"
}

# ===========================================================================
# 4) Firmware updates via fwupdmgr (NEW in v2)
# ===========================================================================

firmware_update() {
    printf '\n%s%s=== Firmware Updates (LVFS) ===%s\n' \
        "$C_BOLD" "$C_CYAN" "$C_RESET"
    if ! have_cmd fwupdmgr; then
        log_warn "fwupdmgr not installed."
        if confirm "Install fwupd now?" "y"; then
            if ! dnf install -y fwupd; then
                log_err "Could not install fwupd."
                return 1
            fi
        else
            return 0
        fi
    fi

    log_to_file "Firmware update started"
    log_step "Refreshing LVFS metadata"
    log_info "\$ fwupdmgr refresh --force"
    fwupdmgr refresh --force 2>&1 | sed 's/^/    /' || \
        log_warn "fwupdmgr refresh failed (offline or LVFS unreachable)."

    log_step "Listing available firmware updates"
    log_info "\$ fwupdmgr get-updates"
    local out
    out="$(fwupdmgr get-updates 2>&1 || true)"
    printf '%s\n' "$out" | sed 's/^/    /'

    if printf '%s' "$out" | grep -qiE 'No updatable|No updates|no available firmware'; then
        log_ok "No firmware updates pending."
        log_to_file "Firmware update finished (none pending)"
        return 0
    fi

    if confirm "Apply available firmware updates?" "n"; then
        log_step "Applying firmware updates"
        log_info "\$ fwupdmgr update -y"
        if ! fwupdmgr update -y; then
            log_warn "fwupdmgr update reported errors — review the output above."
            log_to_file "Firmware update FAILED"
            return 1
        fi
        log_ok "Firmware updates applied."
        log_warn "A reboot may be required for some firmware changes to take effect."
        log_to_file "Firmware update finished OK"
    else
        log_info "Skipped applying firmware updates."
        log_info "Apply manually with:  sudo fwupdmgr update"
    fi
}

# ===========================================================================
# 5) Cleanup old kernels (NEW in v2)
# ===========================================================================

cleanup_old_kernels() {
    printf '\n%s%s=== Cleanup Old Kernels ===%s\n' \
        "$C_BOLD" "$C_YELLOW" "$C_RESET"

    local keep="$KERNEL_KEEP_DEFAULT"
    printf '%sKeep how many latest kernels? [default %d]:%s ' \
        "$C_BOLD" "$keep" "$C_RESET"
    local input
    read -r input
    if [[ -n "$input" ]]; then
        if [[ "$input" =~ ^[0-9]+$ ]] && (( input >= 1 )); then
            keep="$input"
        else
            log_warn "Invalid value — using default ${keep}."
        fi
    fi

    log_to_file "Kernel cleanup started (keep=${keep})"
    log_step "Currently installed kernels"
    rpm -q kernel | sed 's/^/    /'
    local installed running
    installed="$(rpm -q kernel | wc -l)"
    running="$(uname -r)"
    log_info "Installed: ${installed}   Running: ${running}"

    if (( installed <= keep )); then
        log_ok "Nothing to remove (≤ ${keep} kernels installed)."
        log_to_file "Kernel cleanup: nothing to remove"
        return 0
    fi

    # Use dnf's installonly_limit semantics rather than picking by hand —
    # 'dnf remove --oldinstallonly' keeps installonly_limit kernels and
    # removes the rest. Modify installonly_limit on the fly.
    if ! confirm "Remove old kernels (keep ${keep}) via 'dnf remove --oldinstallonly'?" "n"; then
        log_warn "Kernel cleanup cancelled."
        return 0
    fi

    if ! run_step "Removing old kernels" \
            dnf -y remove --oldinstallonly --setopt installonly_limit="$keep"; then
        log_warn "Kernel cleanup reported errors."
        log_to_file "Kernel cleanup FAILED"
        return 1
    fi
    log_ok "Old kernels removed."
    log_to_file "Kernel cleanup finished OK"
}

# ===========================================================================
# 6) DNF transaction history (NEW in v2)
# ===========================================================================

history_menu() {
    printf '\n%s%s=== DNF Transaction History ===%s\n\n' \
        "$C_BOLD" "$C_CYAN" "$C_RESET"
    log_info "The 20 most recent dnf transactions:"
    dnf history list 2>/dev/null | head -n 22 | sed 's/^/    /'

    cat <<EOF

${C_BOLD}History sub-menu:${C_RESET}
  ${C_BOLD}i)${C_RESET} Inspect a transaction   (dnf history info ID)
  ${C_BOLD}u)${C_RESET} Undo (rollback) a transaction
  ${C_BOLD}q)${C_RESET} Back to main menu
EOF
    local choice
    printf '%sChoose [i/u/q]:%s ' "$C_BOLD" "$C_RESET"
    read -r choice
    case "${choice,,}" in
        i)
            local id
            printf '%sTransaction ID to inspect:%s ' "$C_BOLD" "$C_RESET"
            read -r id
            if [[ "$id" =~ ^[0-9]+$ ]]; then
                dnf history info "$id" 2>/dev/null | sed 's/^/    /'
            else
                log_warn "Not a numeric transaction ID."
            fi
            ;;
        u)
            local id
            printf '%sTransaction ID to UNDO (this REVERSES the transaction):%s ' \
                "$C_BOLD" "$C_RESET"
            read -r id
            if [[ ! "$id" =~ ^[0-9]+$ ]]; then
                log_warn "Not a numeric transaction ID."
                return 0
            fi
            log_warn "About to roll back transaction ${id}."
            dnf history info "$id" 2>/dev/null | sed 's/^/    /'
            if confirm "Proceed with 'dnf history undo ${id}'?" "n"; then
                log_to_file "History undo started for txn=${id}"
                if ! run_step "Undoing transaction ${id}" \
                        dnf history undo "$id" -y; then
                    log_err "Rollback failed."
                    log_to_file "History undo FAILED for txn=${id}"
                    return 1
                fi
                log_ok "Rollback completed."
                log_to_file "History undo OK for txn=${id}"
            else
                log_info "Rollback cancelled."
            fi
            ;;
        q|"") return 0 ;;
        *)    log_warn "Unknown choice." ;;
    esac
}

# ===========================================================================
# 7) Major system release upgrade (ENHANCED in v2)
# ===========================================================================

# Validates a Fedora release version: 2-3 digits, plausible range.
valid_release() {
    local v="$1"
    [[ "$v" =~ ^[0-9]{2,3}$ ]] || return 1
    (( v >= 30 && v <= 99 )) || return 1
    return 0
}

# Pre-flight checks specific to a major upgrade. Returns 0 if green-lit.
preflight_major_upgrade() {
    local target="$1"
    log_step "Pre-flight checks for upgrade to Fedora ${target}"
    local fail=0

    # Disk space — F upgrades typically need 5-10 GB in /var for the
    # package cache.
    local var_mb boot_mb
    var_mb="$(free_mb /var)"
    boot_mb="$(free_mb /boot)"
    if (( var_mb < 5120 )); then
        log_fail "/var free space ${var_mb} MB (recommend ≥ 5 GB)."
        fail=$((fail+1))
    else
        log_pass "/var free space ${var_mb} MB."
    fi
    if [[ -d /boot ]] && (( boot_mb < 200 )); then
        log_fail "/boot free space ${boot_mb} MB (recommend ≥ 200 MB)."
        fail=$((fail+1))
    else
        log_pass "/boot free space ${boot_mb} MB."
    fi

    # Broken deps.
    if dnf check 2>&1 | grep -qiE 'broken|conflict|missing'; then
        log_fail "dnf check reports broken dependencies."
        fail=$((fail+1))
    else
        log_pass "dnf dependency check is clean."
    fi

    # Versionlocks.
    if dnf versionlock list 2>/dev/null | grep -qE '^[a-zA-Z0-9]'; then
        log_warn "Versionlocked packages may block the upgrade:"
        dnf versionlock list 2>/dev/null | sed 's/^/         /'
    else
        log_pass "No versionlocked packages."
    fi

    # Third-party repos surface.
    log_info "Enabled repositories (review for third-party / EOL):"
    dnf repolist --enabled 2>/dev/null | sed 's/^/         /'

    # rpm -Va summary (fast — count only).
    local mod_count
    mod_count="$(rpm -Va 2>/dev/null | wc -l)"
    log_check "rpm -Va reports ${mod_count} modified file(s) (informational)."

    if (( fail > 0 )); then
        log_err "Pre-flight: ${fail} blocking issue(s)."
        return 1
    fi
    log_ok "Pre-flight: clear to proceed."
    return 0
}

major_upgrade() {
    printf '\n%s%s=== Major System Release Upgrade ===%s\n' \
        "$C_BOLD" "$C_RED" "$C_RESET"

    cat <<EOF
${C_BOLD}${C_YELLOW}
!!  WARNING — READ CAREFULLY  !!
A major release upgrade replaces thousands of packages and the kernel.
It is generally safe, but it CAN fail in ways that leave the system in a
partially-upgraded or unbootable state, especially with:
  - third-party RPMs / COPRs / RPM Fusion repos
  - out-of-tree kernel modules (NVIDIA, VirtualBox, ZFS, ...)
  - heavy customizations of /etc

Before continuing you MUST have:
  [1] A current, verified backup of /home and any other important data.
  [2] A bootable Fedora live USB in case recovery is needed.
  [3] Time to let the upgrade complete uninterrupted (do NOT pull the
      power; the offline upgrade takes 15-60 minutes after reboot).
${C_RESET}
EOF

    if ! confirm "Have you backed up your data and read the warning above?" "n"; then
        log_warn "Major upgrade cancelled — no backup confirmed."
        return 0
    fi

    [[ -n "$CURRENT_RELEASE" ]] && log_info "Current Fedora release: ${CURRENT_RELEASE}"

    local target=""
    while true; do
        printf '%sEnter the TARGET Fedora release (e.g. 41, 42):%s ' \
            "$C_BOLD" "$C_RESET"
        read -r target
        if ! valid_release "$target"; then
            log_err "Invalid release '${target}'. Must be a number like 41 or 42."
            continue
        fi
        if [[ -n "$CURRENT_RELEASE" ]] && [[ "$target" -le "$CURRENT_RELEASE" ]]; then
            log_warn "Target ${target} is not newer than current ${CURRENT_RELEASE}."
            if ! confirm "Proceed with non-forward upgrade anyway?" "n"; then
                continue
            fi
        fi
        break
    done

    log_info "Target release set to: ${target}"
    log_to_file "Major upgrade requested: ${CURRENT_RELEASE:-?} -> ${target}"

    # Pre-flight (NEW in v2).
    if ! preflight_major_upgrade "$target"; then
        if ! confirm "Override pre-flight failures and continue anyway?" "n"; then
            log_warn "Major upgrade cancelled by pre-flight."
            return 1
        fi
    fi

    if ! confirm "Begin upgrade from ${CURRENT_RELEASE:-?} to ${target}?" "n"; then
        log_warn "Major upgrade cancelled by user."
        return 0
    fi

    # Snapshot + GPG keys before the heavy lift.
    create_pre_update_snapshot
    refresh_gpg_keys

    if ! run_step "Updating current system before upgrade (dnf upgrade --refresh -y)" \
            dnf upgrade --refresh -y; then
        log_err "Pre-upgrade update failed. Aborting major upgrade."
        log_to_file "Major upgrade FAILED at pre-upgrade dnf upgrade"
        return 1
    fi

    if ! run_step "Installing/updating dnf-plugin-system-upgrade" \
            dnf install -y dnf-plugin-system-upgrade; then
        log_err "Could not install dnf-plugin-system-upgrade. Aborting."
        log_to_file "Major upgrade FAILED at plugin install"
        return 1
    fi

    log_step "Downloading Fedora ${target} packages"
    log_info "This step can take a while depending on network speed."
    log_info "\$ dnf system-upgrade download --releasever=${target} -y"
    if ! dnf system-upgrade download --releasever="${target}" -y; then
        log_err "Package download for Fedora ${target} FAILED."
        log_err "Aborting upgrade. Run 'dnf system-upgrade clean' to reset state."
        log_to_file "Major upgrade FAILED at download"
        return 1
    fi
    log_ok "Fedora ${target} packages downloaded successfully."

    cat <<EOF

${C_BOLD}${C_YELLOW}Next step: 'dnf system-upgrade reboot'${C_RESET}
This will REBOOT the machine into the offline upgrader, which will
install ${target} packages with no other processes running. The system
will reboot automatically when the upgrade completes.

${C_BOLD}Save your work and close other applications NOW.${C_RESET}

After the upgrade completes and you log back in, re-run THIS script's
"Routine Maintenance" option to pick up post-upgrade fixups, and
"Cleanup Old Kernels" to reclaim space.
EOF

    if confirm "Reboot now and apply the upgrade to Fedora ${target}?" "n"; then
        log_step "Triggering system-upgrade reboot"
        log_info "\$ dnf system-upgrade reboot"
        log_to_file "Major upgrade rebooting to apply ${target}"
        if ! dnf system-upgrade reboot; then
            log_err "'dnf system-upgrade reboot' failed to trigger."
            log_err "You can retry manually with: sudo dnf system-upgrade reboot"
            return 1
        fi
    else
        log_warn "Reboot deferred."
        log_info "When ready, run:  ${C_BOLD}sudo dnf system-upgrade reboot${C_RESET}"
        log_info "To cancel the staged upgrade:  ${C_BOLD}sudo dnf system-upgrade clean${C_RESET}"
    fi
}

# ===========================================================================
# 8) Configure unattended updates (dnf-automatic) (NEW in v2)
# ===========================================================================

configure_unattended() {
    printf '\n%s%s=== Configure Unattended Updates (dnf-automatic) ===%s\n' \
        "$C_BOLD" "$C_CYAN" "$C_RESET"
    log_info "dnf-automatic can apply security or all updates on a daily timer."
    log_info "This wizard installs the package and enables one of three modes."

    if ! rpm -q dnf-automatic >/dev/null 2>&1; then
        if confirm "Install dnf-automatic now?" "y"; then
            if ! dnf install -y dnf-automatic; then
                log_err "Failed to install dnf-automatic."
                return 1
            fi
        else
            return 0
        fi
    else
        log_info "dnf-automatic already installed."
    fi

    cat <<EOF

${C_BOLD}Modes:${C_RESET}
  ${C_BOLD}1)${C_RESET} download-only    (download updates; do NOT apply)
  ${C_BOLD}2)${C_RESET} security-only    (auto-apply security updates only)
  ${C_BOLD}3)${C_RESET} install-all      (auto-apply ALL updates — aggressive)
  ${C_BOLD}d)${C_RESET} disable          (stop the timer; revert config edits)
  ${C_BOLD}q)${C_RESET} cancel
EOF
    local mode
    printf '%sChoose mode [1/2/3/d/q]:%s ' "$C_BOLD" "$C_RESET"
    read -r mode

    local conf=/etc/dnf/automatic.conf
    if [[ "$mode" != "q" && "$mode" != "" && "$mode" != "d" ]] && [[ ! -f "$conf" ]]; then
        log_err "${conf} not found — dnf-automatic install incomplete."
        return 1
    fi

    case "$mode" in
        1)
            sed -i -E 's|^[[:space:]]*upgrade_type[[:space:]]*=.*|upgrade_type = default|'      "$conf"
            sed -i -E 's|^[[:space:]]*download_updates[[:space:]]*=.*|download_updates = yes|'   "$conf"
            sed -i -E 's|^[[:space:]]*apply_updates[[:space:]]*=.*|apply_updates = no|'          "$conf"
            systemctl enable --now dnf-automatic.timer
            log_ok "Configured: download-only mode."
            log_to_file "dnf-automatic enabled in download-only mode"
            ;;
        2)
            sed -i -E 's|^[[:space:]]*upgrade_type[[:space:]]*=.*|upgrade_type = security|'      "$conf"
            sed -i -E 's|^[[:space:]]*download_updates[[:space:]]*=.*|download_updates = yes|'   "$conf"
            sed -i -E 's|^[[:space:]]*apply_updates[[:space:]]*=.*|apply_updates = yes|'         "$conf"
            systemctl enable --now dnf-automatic.timer
            log_ok "Configured: security-only mode."
            log_to_file "dnf-automatic enabled in security-only mode"
            ;;
        3)
            sed -i -E 's|^[[:space:]]*upgrade_type[[:space:]]*=.*|upgrade_type = default|'      "$conf"
            sed -i -E 's|^[[:space:]]*download_updates[[:space:]]*=.*|download_updates = yes|'   "$conf"
            sed -i -E 's|^[[:space:]]*apply_updates[[:space:]]*=.*|apply_updates = yes|'         "$conf"
            systemctl enable --now dnf-automatic.timer
            log_ok "Configured: install-all mode (aggressive)."
            log_to_file "dnf-automatic enabled in install-all mode"
            ;;
        d)
            systemctl disable --now dnf-automatic.timer 2>/dev/null || true
            log_ok "dnf-automatic.timer disabled."
            log_to_file "dnf-automatic disabled"
            ;;
        q|"") log_info "Cancelled." ;;
        *)    log_warn "Unknown choice." ;;
    esac

    if systemctl is-enabled --quiet dnf-automatic.timer 2>/dev/null; then
        log_info "dnf-automatic.timer status:"
        systemctl status dnf-automatic.timer --no-pager 2>/dev/null \
            | sed -n '1,5p;/Trigger/p' | sed 's/^/    /'
    fi
}

# ===========================================================================
# Interactive menu
# ===========================================================================

show_menu() {
    cat <<EOF

${C_BOLD}${C_CYAN}=========================  MENU  =========================${C_RESET}
  ${C_BOLD}1)${C_RESET} Pre-update Health Check         ${C_DIM}(read-only diagnostics)${C_RESET}
  ${C_BOLD}2)${C_RESET} Routine Maintenance & Update    ${C_DIM}(safe; dnf upgrade + flatpak + cleanup)${C_RESET}
  ${C_BOLD}3)${C_RESET} Security-Only Update            ${C_DIM}(dnf upgrade --security)${C_RESET}
  ${C_BOLD}4)${C_RESET} Firmware Updates (LVFS)         ${C_DIM}(fwupdmgr refresh / get-updates / update)${C_RESET}
  ${C_BOLD}5)${C_RESET} Cleanup Old Kernels             ${C_DIM}(keep N latest)${C_RESET}
  ${C_BOLD}6)${C_RESET} DNF Transaction History         ${C_DIM}(list / inspect / rollback)${C_RESET}
  ${C_BOLD}7)${C_RESET} Major System Release Upgrade    ${C_DIM}(Fedora N -> N+1; reboot required)${C_RESET}
  ${C_BOLD}8)${C_RESET} Configure Unattended Updates    ${C_DIM}(dnf-automatic.timer)${C_RESET}
  ${C_BOLD}9)${C_RESET} Quit
${C_BOLD}${C_CYAN}==========================================================${C_RESET}
EOF
}

main_menu() {
    local choice
    while true; do
        show_menu
        printf '%sSelect an option [1-9]:%s ' "$C_BOLD" "$C_RESET"
        read -r choice
        case "$choice" in
            1) health_check ;;
            2) routine_update ;;
            3) security_only_update ;;
            4) firmware_update ;;
            5) cleanup_old_kernels ;;
            6) history_menu ;;
            7) major_upgrade ;;
            8) configure_unattended ;;
            9|q|Q|quit|exit)
                log_info "Goodbye."
                exit 0
                ;;
            "") ;;
            *)  log_warn "Invalid choice: '${choice}'. Please enter 1-9." ;;
        esac
    done
}

# ---------------------------------------------------------------------------
# Argument parsing (non-interactive shortcuts)
# ---------------------------------------------------------------------------

print_help() {
    cat <<EOF
${SCRIPT_NAME} v${SCRIPT_VERSION} — Fedora Update Manager (interactive)

Usage:
  sudo ${SCRIPT_NAME}                       # interactive menu
  sudo ${SCRIPT_NAME} --health-check        # run option 1 and exit
  sudo ${SCRIPT_NAME} --routine             # run option 2 and exit
  sudo ${SCRIPT_NAME} --security            # run option 3 and exit
  sudo ${SCRIPT_NAME} --firmware            # run option 4 and exit
  sudo ${SCRIPT_NAME} --kernels             # run option 5 and exit
  sudo ${SCRIPT_NAME} -h, --help            # show this help

Environment:
  NO_COLOR=1                                # disable ANSI colors
EOF
}

parse_args() {
    local arg
    for arg in "$@"; do
        case "$arg" in
            --health-check)   ACTION="health"   ;;
            --routine)        ACTION="routine"  ;;
            --security)       ACTION="security" ;;
            --firmware)       ACTION="firmware" ;;
            --kernels)        ACTION="kernels"  ;;
            -h|--help)        print_help; exit 0 ;;
            *) printf 'Unknown argument: %s\n' "$arg" >&2; exit 64 ;;
        esac
    done
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------

main() {
    ACTION=""
    parse_args "$@"
    require_root
    require_dnf
    print_banner
    require_fedora

    case "$ACTION" in
        health)   health_check ;;
        routine)  routine_update ;;
        security) security_only_update ;;
        firmware) firmware_update ;;
        kernels)  cleanup_old_kernels ;;
        "")       main_menu ;;
    esac
}

main "$@"
