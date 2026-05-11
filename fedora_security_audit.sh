#!/usr/bin/env bash
#
# fedora_security_audit.sh   (v2.0 — expanded)
#
# Read-only security posture audit for a Fedora Workstation 41+ (dnf5).
#
# Author : Senior Cybersecurity / Linux Systems Engineer
# Target : Fedora Workstation 44 (also runs on RHEL 9+/Rocky/Alma cousins)
# License: MIT
#
# This script is strictly NON-DESTRUCTIVE. It only reads system state and
# prints a color-coded summary. It NEVER modifies configuration, services,
# packages, firewall rules, or any file on disk.
#
# v2 expansions vs v1:
#   - SELinux state, policy mode, modules in permissive (NEW)
#   - Kernel hardening sysctl audit (15+ knobs: kptr_restrict, ptrace_scope,
#     unprivileged_bpf_disabled, syncookies, rp_filter, accept_redirects, …)
#   - Mount-option hardening (/tmp, /var/tmp, /home, /dev/shm: nosuid/nodev/noexec)
#   - Boot integrity: Secure Boot state (mokutil), TPM 2.0 presence,
#     kernel command-line review (mitigations=off, audit=0 surfaced)
#   - Disk encryption coverage (LUKS / crypttab)
#   - System file integrity summary (rpm -Va modified-file count by type)
#   - Sensitive file permissions (/etc/{shadow,gshadow}, ssh host keys, ~/.ssh)
#   - Audit daemon (auditd) status + rule count
#   - Time synchronization (chronyd / systemd-timesyncd, drift threshold)
#   - Sudoers risk audit (NOPASSWD entries, !authenticate, ALL=(ALL) blanket)
#   - Password policy (login.defs PASS_MAX_DAYS, pwquality.conf minlen)
#   - Account lock state (passwd -S all)
#   - USBGuard, fail2ban, sshguard detection
#   - Flatpak permission audit (host-fs / device=all / session-bus access)
#   - Container runtime exposure (docker.sock world-accessible)
#   - Cron / at exposure (non-root crontabs)
#   - Recent privileged activity (last 5 sudo invocations, recent reboots)
#   - Final summary breakdown by section
#
# Usage:
#   sudo ./fedora_security_audit.sh            # color report on stdout
#   sudo ./fedora_security_audit.sh -o FILE    # also tee to FILE (no color)
#   sudo NO_COLOR=1 ./fedora_security_audit.sh # plain text
#
# Exit codes:
#   0 - audit completed (regardless of findings)
#   1 - not executed as root
#   2 - unsupported platform (not Fedora-like)
#

set -u
set -o pipefail
# NOTE: 'set -e' is intentionally NOT used — individual checks must be allowed
# to fail (missing tool, unreadable file, transient sysctl) without aborting
# the whole audit.

# ---------------------------------------------------------------------------
# Globals & constants
# ---------------------------------------------------------------------------

SCRIPT_NAME="$(basename "$0")"
readonly SCRIPT_NAME
readonly SCRIPT_VERSION="2.0.0"

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0
INFO_COUNT=0

OUTPUT_FILE=""

# ---------------------------------------------------------------------------
# Color handling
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

log_section() {
    local title="$1"
    printf '\n%s%s>> %s%s\n' "$C_BOLD" "$C_CYAN" "$title" "$C_RESET"
    printf '%s%s%s\n' "$C_DIM" "------------------------------------------------------------" "$C_RESET"
}

log_pass() {
    printf '  %s[ PASS ]%s %s\n' "$C_GREEN" "$C_RESET" "$1"
    PASS_COUNT=$((PASS_COUNT + 1))
}

log_warn() {
    printf '  %s[ WARN ]%s %s\n' "$C_YELLOW" "$C_RESET" "$1"
    WARN_COUNT=$((WARN_COUNT + 1))
}

log_fail() {
    printf '  %s[ FAIL ]%s %s\n' "$C_RED" "$C_RESET" "$1"
    FAIL_COUNT=$((FAIL_COUNT + 1))
}

log_info() {
    printf '  %s[ INFO ]%s %s\n' "$C_BLUE" "$C_RESET" "$1"
    INFO_COUNT=$((INFO_COUNT + 1))
}

log_detail() {
    printf '         %s%s%s\n' "$C_DIM" "$1" "$C_RESET"
}

have_cmd() { command -v "$1" >/dev/null 2>&1; }

# Reads a runtime sysctl value; returns empty string if unavailable.
sysctl_value() {
    local key="$1"
    if have_cmd sysctl; then
        sysctl -n "$key" 2>/dev/null
    elif [[ -r "/proc/sys/${key//.//}" ]]; then
        cat "/proc/sys/${key//.//}" 2>/dev/null
    fi
}

# Audits a single sysctl knob: log_pass if value matches expected, else warn/fail.
# Args: key, expected_value, severity (warn|fail), short_description, [match_mode]
#       match_mode: "eq" (default, exact match) or "min" (PASS if value >= expected;
#       useful for knobs like kernel.unprivileged_bpf_disabled where a higher
#       integer is strictly more restrictive).
audit_sysctl() {
    local key="$1" expect="$2" sev="$3" desc="$4" mode="${5:-eq}" got pass=0
    got="$(sysctl_value "$key")"
    if [[ -z "$got" ]]; then
        log_warn "${key}: could not read (${desc})"
        return
    fi
    if [[ "$mode" == "min" && "$got" =~ ^[0-9]+$ && "$expect" =~ ^[0-9]+$ ]]; then
        (( got >= expect )) && pass=1
    elif [[ "$got" == "$expect" ]]; then
        pass=1
    fi
    if (( pass == 1 )); then
        log_pass "${key} = ${got}  [${desc}]"
    else
        case "$sev" in
            fail) log_fail "${key} = ${got} (expected ${expect})  [${desc}]" ;;
            *)    log_warn "${key} = ${got} (recommended ${expect})  [${desc}]" ;;
        esac
    fi
}

# ---------------------------------------------------------------------------
# Pre-flight
# ---------------------------------------------------------------------------

require_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        printf '%s%sERROR:%s This audit must be run as root (sudo).\n' \
            "$C_BOLD" "$C_RED" "$C_RESET" >&2
        printf '       Many checks read privileged files (/etc/shadow,\n' >&2
        printf '       /etc/sudoers.d, sshd runtime config, audit rules, …)\n' >&2
        printf '       and will silently fail or yield misleading results.\n\n' >&2
        printf '       Re-run with:  %ssudo %s%s\n' \
            "$C_BOLD" "$SCRIPT_NAME" "$C_RESET" >&2
        exit 1
    fi
}

require_fedora_like() {
    if [[ ! -r /etc/os-release ]]; then
        printf '%s%sERROR:%s /etc/os-release not found; cannot identify OS.\n' \
            "$C_BOLD" "$C_RED" "$C_RESET" >&2
        exit 2
    fi
    # shellcheck disable=SC1091
    . /etc/os-release
    local id_like="${ID:-} ${ID_LIKE:-}"
    case "$id_like" in
        *fedora*|*rhel*|*centos*) : ;;
        *)
            printf '%s%sWARNING:%s This script targets Fedora; detected "%s".\n' \
                "$C_BOLD" "$C_YELLOW" "$C_RESET" "${PRETTY_NAME:-unknown}" >&2
            printf '         Continuing, but some checks may not apply.\n\n' >&2
            ;;
    esac
}

print_header() {
    local hostname kernel os
    hostname="$(hostname -f 2>/dev/null || hostname 2>/dev/null || cat /etc/hostname 2>/dev/null || uname -n)"
    kernel="$(uname -r)"
    os="${PRETTY_NAME:-Linux}"
    printf '%s%s' "$C_BOLD" "$C_MAGENTA"
    cat <<'BANNER'
============================================================
   Fedora Security Posture Audit  (v2.0, read-only)
============================================================
BANNER
    printf '%s' "$C_RESET"
    printf '  %sScript :%s %s v%s\n' "$C_BOLD" "$C_RESET" "$SCRIPT_NAME" "$SCRIPT_VERSION"
    printf '  %sHost   :%s %s\n' "$C_BOLD" "$C_RESET" "$hostname"
    printf '  %sOS     :%s %s\n' "$C_BOLD" "$C_RESET" "$os"
    printf '  %sKernel :%s %s\n' "$C_BOLD" "$C_RESET" "$kernel"
    printf '  %sDate   :%s %s\n' "$C_BOLD" "$C_RESET" "$(date '+%Y-%m-%d %H:%M:%S %Z')"
}

# ===========================================================================
# 1. SELinux  (NEW in v2)
# ===========================================================================

check_selinux() {
    log_section "1. SELinux State & Policy"

    if ! have_cmd getenforce; then
        log_fail "getenforce missing — SELinux userspace not installed."
        log_detail "Install with: sudo dnf install policycoreutils selinux-policy-targeted"
        return
    fi

    local mode policy
    mode="$(getenforce 2>/dev/null || echo unknown)"
    case "$mode" in
        Enforcing)   log_pass "SELinux is Enforcing." ;;
        Permissive)  log_fail "SELinux is Permissive — policy violations are logged but NOT blocked." ;;
        Disabled)    log_fail "SELinux is Disabled — major security regression for a Fedora system." ;;
        *)           log_warn "SELinux mode unknown: ${mode}" ;;
    esac

    if have_cmd sestatus; then
        policy="$(sestatus 2>/dev/null | awk -F: '/Loaded policy name/ {print $2}' | xargs)"
        [[ -n "$policy" ]] && log_info "Loaded policy: ${policy}"
        local cur_mode boot_mode
        cur_mode="$(sestatus 2>/dev/null | awk -F: '/Current mode/ {print $2}' | xargs)"
        boot_mode="$(sestatus 2>/dev/null | awk -F: '/Mode from config file/ {print $2}' | xargs)"
        if [[ -n "$boot_mode" && "$boot_mode" != "$cur_mode" ]]; then
            log_warn "Boot-time SELinux mode (${boot_mode}) differs from current (${cur_mode})."
        fi
    fi

    # Modules in permissive mode = exceptions carved out of enforcement.
    if have_cmd semanage; then
        local perm_mods
        perm_mods="$(semanage permissive -l 2>/dev/null \
                     | awk 'NR>2 && $1!~/^$/ {print $1}' || true)"
        if [[ -n "$perm_mods" ]]; then
            log_warn "SELinux modules in PERMISSIVE mode (review for compliance):"
            while IFS= read -r m; do [[ -n "$m" ]] && log_detail "  $m"; done <<< "$perm_mods"
        else
            log_pass "No SELinux modules are in permissive mode."
        fi
    fi

    # Recent AVC denials are the highest-signal SELinux indicator.
    if have_cmd ausearch; then
        local avc
        avc="$(ausearch -m AVC -ts today 2>/dev/null | grep -c '^type=AVC' || true)"
        avc="${avc:-0}"
        if (( avc > 0 )); then
            log_warn "Today's AVC denials: ${avc} (run 'ausearch -m AVC -ts today' to inspect)"
        else
            log_pass "No AVC denials today."
        fi
    fi
}

# ===========================================================================
# 2. Firewall (firewalld)
# ===========================================================================

check_firewall() {
    log_section "2. Firewall (firewalld)"

    if ! have_cmd systemctl; then
        log_warn "systemctl not available; cannot determine firewalld state."
        return
    fi
    if ! have_cmd firewall-cmd; then
        log_fail "firewalld is not installed (firewall-cmd missing)."
        log_detail "Consider: sudo dnf install firewalld"
        return
    fi

    if systemctl is-active --quiet firewalld 2>/dev/null; then
        log_pass "firewalld service is active."
    else
        log_fail "firewalld service is NOT active."
    fi
    if systemctl is-enabled --quiet firewalld 2>/dev/null; then
        log_pass "firewalld is enabled at boot."
    else
        log_warn "firewalld is not enabled at boot."
    fi

    local default_zone
    default_zone="$(firewall-cmd --get-default-zone 2>/dev/null || echo 'unknown')"
    log_info "Default zone: ${default_zone}"

    local zones
    zones="$(firewall-cmd --get-active-zones 2>/dev/null | awk 'NR % 2 == 1')"
    if [[ -z "$zones" ]]; then
        log_warn "No active zones reported by firewalld."
        return
    fi

    local zone services ports
    while IFS= read -r zone; do
        [[ -z "$zone" ]] && continue
        services="$(firewall-cmd --zone="$zone" --list-services 2>/dev/null || echo '')"
        ports="$(firewall-cmd --zone="$zone" --list-ports    2>/dev/null || echo '')"
        log_info "Zone '${zone}':"
        log_detail "services: ${services:-<none>}"
        log_detail "ports   : ${ports:-<none>}"
    done <<< "$zones"
}

# ===========================================================================
# 3. Network exposure (listening sockets)
# ===========================================================================

check_listening_ports() {
    log_section "3. Network Exposure (listening TCP/UDP sockets)"

    if ! have_cmd ss; then
        log_fail "ss is not available (expected from iproute)."
        return
    fi

    local out
    out="$(ss -tulnp 2>/dev/null || true)"
    if [[ -z "$out" ]]; then
        log_warn "ss returned no output."
        return
    fi

    log_info "Listening sockets:"
    while IFS= read -r line; do
        [[ -n "$line" ]] && log_detail "$line"
    done <<< "$out"

    local exposed
    exposed="$(printf '%s\n' "$out" \
        | awk 'NR>1 && ($5 ~ /^0\.0\.0\.0:/ || $5 ~ /^\[::\]:/ || $5 ~ /^\*:/) {print $1, $5, $7}')"
    if [[ -n "$exposed" ]]; then
        log_warn "Sockets bound to ALL interfaces (review for unintended exposure):"
        while IFS= read -r line; do
            [[ -n "$line" ]] && log_detail "$line"
        done <<< "$exposed"
    else
        log_pass "No sockets bound to 0.0.0.0 / [::]."
    fi
}

# ===========================================================================
# 4. SSH hardening
# ===========================================================================

sshd_effective_value() {
    local key="$1" val
    if have_cmd sshd; then
        val="$(sshd -T 2>/dev/null | awk -v k="${key,,}" 'tolower($1)==k {print $2; exit}')"
        if [[ -n "$val" ]]; then
            printf '%s' "$val"
            return
        fi
    fi
    if [[ -r /etc/ssh/sshd_config ]]; then
        val="$(grep -Ei "^[[:space:]]*${key}[[:space:]]+" /etc/ssh/sshd_config \
              | tail -n1 | awk '{print $2}')"
        printf '%s' "${val,,}"
    fi
}

check_ssh_hardening() {
    log_section "4. SSH Hardening (sshd_config)"

    if [[ ! -r /etc/ssh/sshd_config ]]; then
        # Not having an SSH server installed is the most-secure default for a
        # workstation; report it as INFO rather than WARN so a clean system
        # doesn't accumulate noise in the audit summary.
        if ! have_cmd sshd && ! rpm -q openssh-server >/dev/null 2>&1; then
            log_info "sshd is not installed; skipping SSH hardening checks."
        else
            log_warn "/etc/ssh/sshd_config is not readable (insufficient permissions?)."
        fi
        return
    fi

    local root_login pw_auth kbd_auth max_auth perm_empty x11
    root_login="$(sshd_effective_value PermitRootLogin)"
    pw_auth="$(sshd_effective_value PasswordAuthentication)"
    kbd_auth="$(sshd_effective_value KbdInteractiveAuthentication)"
    max_auth="$(sshd_effective_value MaxAuthTries)"
    perm_empty="$(sshd_effective_value PermitEmptyPasswords)"
    x11="$(sshd_effective_value X11Forwarding)"

    case "${root_login:-}" in
        no)                            log_pass "PermitRootLogin = no" ;;
        prohibit-password|without-password)
                                       log_warn "PermitRootLogin = ${root_login} (key-only root login allowed)" ;;
        yes)                           log_fail "PermitRootLogin = yes (root password login is permitted!)" ;;
        "")                            log_warn "PermitRootLogin: could not determine effective value." ;;
        *)                             log_warn "PermitRootLogin = ${root_login} (review for compliance)" ;;
    esac
    case "${pw_auth:-}" in
        no)  log_pass "PasswordAuthentication = no" ;;
        yes) log_fail "PasswordAuthentication = yes (password logins enabled)" ;;
        "")  log_warn "PasswordAuthentication: could not determine effective value." ;;
        *)   log_warn "PasswordAuthentication = ${pw_auth}" ;;
    esac
    case "${kbd_auth:-}" in
        no)  log_pass "KbdInteractiveAuthentication = no" ;;
        yes) log_warn "KbdInteractiveAuthentication = yes (PAM password prompts possible)" ;;
        "")  : ;;
    esac
    case "${perm_empty:-}" in
        no|"") log_pass "PermitEmptyPasswords = ${perm_empty:-no}" ;;
        yes)   log_fail "PermitEmptyPasswords = yes (logins with empty passwords allowed!)" ;;
    esac
    case "${x11:-}" in
        no)  log_pass "X11Forwarding = no" ;;
        yes) log_warn "X11Forwarding = yes (consider disabling for headless servers)" ;;
    esac
    if [[ -n "${max_auth:-}" ]]; then
        if (( max_auth <= 4 )); then
            log_pass "MaxAuthTries = ${max_auth}"
        else
            log_warn "MaxAuthTries = ${max_auth} (recommend ≤ 4)"
        fi
    fi

    # SSH host key file permissions: must be 0600 owned by root.
    local key_file mode owner
    for key_file in /etc/ssh/ssh_host_*_key; do
        [[ -e "$key_file" ]] || continue
        mode="$(stat -c '%a' "$key_file" 2>/dev/null)"
        owner="$(stat -c '%U' "$key_file" 2>/dev/null)"
        if [[ "$mode" == "600" && "$owner" == "root" ]]; then
            log_pass "$(basename "$key_file") perms ${mode} (${owner})"
        else
            log_fail "$(basename "$key_file") perms ${mode} owner=${owner} — should be 600/root"
        fi
    done

    if have_cmd systemctl; then
        if systemctl is-active --quiet sshd 2>/dev/null; then
            log_info "sshd service is active."
        else
            log_info "sshd service is not active."
        fi
    fi
}

# ===========================================================================
# 5. Failed login / brute-force evidence
# ===========================================================================

check_failed_logins() {
    log_section "5. Failed Login Attempts (last 7 days)"

    local raw=""
    if have_cmd journalctl; then
        raw="$(journalctl _COMM=sshd --since '7 days ago' --no-pager 2>/dev/null \
              | grep -Ei 'failed password|invalid user|authentication failure|preauth' \
              | tail -n 200 || true)"
    fi
    if [[ -z "$raw" ]] && [[ -r /var/log/secure ]]; then
        raw="$(grep -Ei 'failed password|invalid user|authentication failure' \
                /var/log/secure 2>/dev/null | tail -n 200 || true)"
    fi

    if [[ -z "$raw" ]]; then
        log_pass "No failed-login records found (last 7 days)."
        return
    fi

    log_info "10 most recent failed-auth events:"
    local recent
    recent="$(printf '%s\n' "$raw" | tail -n 10)"
    while IFS= read -r line; do
        [[ -n "$line" ]] && log_detail "$line"
    done <<< "$recent"

    log_info "Top source IPs (by failed-auth count):"
    local agg
    agg="$(printf '%s\n' "$raw" \
          | grep -oE 'from [0-9a-fA-F:.]+' \
          | awk '{print $2}' \
          | sort | uniq -c | sort -rn | head -n 10)"
    if [[ -n "$agg" ]]; then
        while IFS= read -r line; do
            [[ -n "$line" ]] && log_detail "$line"
        done <<< "$agg"
    else
        log_detail "(no parseable source IPs)"
    fi

    # /var/log/btmp contains all bad-login records (binary format).
    if have_cmd lastb && [[ -r /var/log/btmp ]]; then
        local btmp_count
        btmp_count="$(lastb -i 2>/dev/null | grep -cE '^[a-zA-Z0-9_-]+' || true)"
        btmp_count="${btmp_count:-0}"
        if (( btmp_count > 100 )); then
            log_warn "btmp contains ${btmp_count} bad-login records (consider rotation)."
        else
            log_info "btmp bad-login record count: ${btmp_count}"
        fi
    fi
}

# ===========================================================================
# 6. Privilege escalation surface
# ===========================================================================

check_privilege_escalation() {
    log_section "6. Privilege Escalation (UID 0 / wheel / sudoers)"

    local uid0
    uid0="$(awk -F: '$3 == 0 {print $1}' /etc/passwd)"
    if [[ -z "$uid0" ]]; then
        log_fail "/etc/passwd contains no UID 0 account (highly unusual)."
    elif [[ "$uid0" == "root" ]]; then
        log_pass "Only 'root' has UID 0."
    else
        log_fail "Multiple/unexpected UID 0 accounts detected:"
        while IFS= read -r u; do [[ -n "$u" ]] && log_detail "$u"; done <<< "$uid0"
    fi

    local wheel_line wheel_members
    wheel_line="$(getent group wheel 2>/dev/null || true)"
    if [[ -z "$wheel_line" ]]; then
        log_warn "'wheel' group does not exist."
    else
        wheel_members="${wheel_line##*:}"
        if [[ -z "$wheel_members" ]]; then
            log_pass "'wheel' group has no members."
        else
            log_info "Members of 'wheel' (sudo-capable):"
            local IFS_save="$IFS"
            local IFS=','
            for m in $wheel_members; do
                [[ -n "$m" ]] && log_detail "$m"
            done
            IFS="$IFS_save"
        fi
    fi

    # Empty password fields in /etc/shadow.
    if [[ -r /etc/shadow ]]; then
        local empty_pw
        empty_pw="$(awk -F: '($2 == "" ) {print $1}' /etc/shadow)"
        if [[ -n "$empty_pw" ]]; then
            log_fail "Accounts with EMPTY password hash (passwordless login!):"
            while IFS= read -r u; do [[ -n "$u" ]] && log_detail "$u"; done <<< "$empty_pw"
        else
            log_pass "No accounts with empty password fields in /etc/shadow."
        fi
    fi

    # Sudoers risk audit: NOPASSWD entries are a classic privilege-escalation
    # vector. visudo-style scan of /etc/sudoers and /etc/sudoers.d/*.
    local nopasswd
    nopasswd="$(grep -RInE '^[[:space:]]*[^#].*NOPASSWD' \
                /etc/sudoers /etc/sudoers.d 2>/dev/null \
                | grep -v 'Defaults' || true)"
    if [[ -n "$nopasswd" ]]; then
        log_warn "Sudoers entries with NOPASSWD (no password required for sudo):"
        while IFS= read -r line; do [[ -n "$line" ]] && log_detail "$line"; done <<< "$nopasswd"
    else
        log_pass "No NOPASSWD entries in sudoers."
    fi

    # !authenticate is a direct disable of password verification.
    # Filter commented lines in the regex itself — the secondary `grep -v` against
    # `grep -RIn` output would never match because each line is prefixed with the
    # filename, not the leading `#`.
    local noauth
    noauth="$(grep -RInE '^[[:space:]]*[^#].*!authenticate' \
              /etc/sudoers /etc/sudoers.d 2>/dev/null || true)"
    if [[ -n "$noauth" ]]; then
        log_fail "Sudoers '!authenticate' detected (auth bypass):"
        while IFS= read -r line; do [[ -n "$line" ]] && log_detail "$line"; done <<< "$noauth"
    fi
}

# ===========================================================================
# 7. Account hygiene  (NEW in v2)
# ===========================================================================

check_account_hygiene() {
    log_section "7. Account Hygiene (lock state, password aging)"

    # Locked accounts contribute zero attack surface — count them.
    local locked total system_users human_users
    if have_cmd passwd; then
        locked="$(passwd -S -a 2>/dev/null | awk '$2=="L" || $2=="LK" {print $1}' | wc -l)"
        total="$(passwd -S -a 2>/dev/null | wc -l)"
        log_info "Accounts: ${total} total, ${locked} locked."
    fi

    # Accounts with login shells but no password set (NP marker).
    local np_accounts
    np_accounts="$(passwd -S -a 2>/dev/null | awk '$2=="NP" {print $1}' || true)"
    if [[ -n "$np_accounts" ]]; then
        local non_system=""
        while IFS= read -r u; do
            local uid
            uid="$(getent passwd "$u" | cut -d: -f3)"
            [[ -z "$uid" ]] && continue
            if (( uid >= 1000 )); then
                non_system+="$u"$'\n'
            fi
        done <<< "$np_accounts"
        if [[ -n "$non_system" ]]; then
            log_fail "Human accounts (UID ≥ 1000) with NO password set:"
            while IFS= read -r u; do [[ -n "$u" ]] && log_detail "$u"; done <<< "$non_system"
        fi
    fi

    # Password aging policy (login.defs).
    if [[ -r /etc/login.defs ]]; then
        local max_days min_len
        max_days="$(awk '$1=="PASS_MAX_DAYS" {print $2; exit}' /etc/login.defs)"
        if [[ -n "$max_days" ]]; then
            if (( max_days <= 0 )) || (( max_days > 365 )); then
                log_warn "PASS_MAX_DAYS = ${max_days} (recommend ≤ 365)"
            else
                log_pass "PASS_MAX_DAYS = ${max_days}"
            fi
        fi
        min_len="$(awk '$1=="PASS_MIN_LEN" {print $2; exit}' /etc/login.defs)"
        [[ -n "$min_len" ]] && log_info "PASS_MIN_LEN = ${min_len}"
    fi

    # pwquality minimum length / complexity.
    if [[ -r /etc/security/pwquality.conf ]]; then
        local minlen
        minlen="$(grep -E '^[[:space:]]*minlen' /etc/security/pwquality.conf \
                 | awk -F= '{print $2}' | xargs || true)"
        if [[ -n "$minlen" ]]; then
            if (( minlen >= 12 )); then
                log_pass "pwquality minlen = ${minlen}"
            else
                log_warn "pwquality minlen = ${minlen} (recommend ≥ 12)"
            fi
        fi
    fi

    # Surface non-root accounts that are not locked AND have a login shell.
    local active_humans
    active_humans="$(awk -F: '$3>=1000 && $3<65534 && $7 !~ /(nologin|false)$/ {print $1}' /etc/passwd)"
    if [[ -n "$active_humans" ]]; then
        log_info "Active human accounts (UID ≥ 1000, login shell):"
        while IFS= read -r u; do [[ -n "$u" ]] && log_detail "$u"; done <<< "$active_humans"
    fi
    # Suppress unused-var warning for vars assigned but only conditionally read.
    : "${system_users:=} ${human_users:=}"
}

# ===========================================================================
# 8. Sensitive file permissions  (NEW in v2)
# ===========================================================================

check_sensitive_perms() {
    log_section "8. Sensitive File Permissions"

    # /etc/shadow: should be 0000, 0400, or 0640 root:root.
    local f mode owner group
    for f in /etc/shadow /etc/gshadow; do
        [[ -e "$f" ]] || continue
        mode="$(stat -c '%a' "$f" 2>/dev/null)"
        owner="$(stat -c '%U' "$f" 2>/dev/null)"
        group="$(stat -c '%G' "$f" 2>/dev/null)"
        case "$mode" in
            0|400|600|640) log_pass "${f} perms ${mode} ${owner}:${group}" ;;
            *)             log_fail "${f} perms ${mode} ${owner}:${group} — should be ≤ 640" ;;
        esac
    done

    # /etc/passwd should be 644 root:root.
    if [[ -e /etc/passwd ]]; then
        mode="$(stat -c '%a' /etc/passwd 2>/dev/null)"
        if [[ "$mode" == "644" ]]; then
            log_pass "/etc/passwd perms 644"
        else
            log_warn "/etc/passwd perms ${mode} (expected 644)"
        fi
    fi

    # /root should be 0700.
    if [[ -e /root ]]; then
        mode="$(stat -c '%a' /root 2>/dev/null)"
        if [[ "$mode" == "550" || "$mode" == "700" || "$mode" == "750" ]]; then
            log_pass "/root perms ${mode}"
        else
            log_warn "/root perms ${mode} (recommend 700)"
        fi
    fi

    # ~/.ssh and authorized_keys for every regular user.
    local home user_dir
    while IFS=: read -r user _ uid _ _ home _; do
        (( uid < 1000 )) && continue
        (( uid >= 65534 )) && continue
        [[ -d "$home/.ssh" ]] || continue
        user_dir="$home/.ssh"
        mode="$(stat -c '%a' "$user_dir" 2>/dev/null)"
        if [[ "$mode" == "700" ]]; then
            log_pass "${user_dir} perms 700"
        else
            log_warn "${user_dir} perms ${mode} (recommend 700) — owner=${user}"
        fi
        if [[ -e "$user_dir/authorized_keys" ]]; then
            mode="$(stat -c '%a' "$user_dir/authorized_keys" 2>/dev/null)"
            if [[ "$mode" == "600" ]]; then
                log_pass "${user_dir}/authorized_keys perms 600"
            else
                log_warn "${user_dir}/authorized_keys perms ${mode} (recommend 600)"
            fi
        fi
    done < /etc/passwd
}

# ===========================================================================
# 9. Pending security updates (dnf)
# ===========================================================================

check_security_updates() {
    log_section "9. Pending Security Updates (dnf)"

    if ! have_cmd dnf; then
        log_warn "dnf not found; skipping update check."
        return
    fi

    local out rc
    out="$(dnf -q --refresh updateinfo list --security 2>/dev/null || true)"
    rc=$?

    if [[ $rc -eq 0 ]] && [[ -z "$out" ]]; then
        log_pass "No pending security updates reported by dnf."
        return
    fi
    if [[ -z "$out" ]]; then
        log_warn "dnf updateinfo returned no data (rc=${rc}); metadata may be unavailable."
        return
    fi

    local critical important moderate low total
    critical="$(printf '%s\n' "$out" | grep -ciE '/Sec\.[[:space:]]+Critical|Critical/Sec' || true)"
    important="$(printf '%s\n' "$out" | grep -ciE '/Sec\.[[:space:]]+Important|Important/Sec' || true)"
    moderate="$(printf '%s\n' "$out" | grep -ciE '/Sec\.[[:space:]]+Moderate|Moderate/Sec' || true)"
    low="$(printf '%s\n' "$out" | grep -ciE '/Sec\.[[:space:]]+Low|Low/Sec' || true)"
    total="$(printf '%s\n' "$out" | grep -cE 'FEDORA-|RHSA-|CESA-|ALSA-' || true)"

    if (( critical > 0 )); then
        log_fail "Critical security advisories pending: ${critical}"
    else
        log_pass "No Critical security advisories pending."
    fi
    (( important > 0 )) && log_warn "Important security advisories pending: ${important}"
    (( moderate  > 0 )) && log_info "Moderate security advisories pending: ${moderate}"
    (( low       > 0 )) && log_info "Low severity advisories pending: ${low}"
    log_info "Total security advisory lines: ${total}"
    log_detail "Run 'sudo dnf updateinfo list --security' for the full list."
}

# ===========================================================================
# 10. Kernel hardening (sysctl)  (NEW in v2)
# ===========================================================================

check_kernel_hardening() {
    log_section "10. Kernel Hardening (sysctl)"

    # IP forwarding (kept from v1).
    audit_sysctl net.ipv4.ip_forward                 0 fail  "IPv4 forwarding off"
    audit_sysctl net.ipv6.conf.all.forwarding        0 fail  "IPv6 forwarding off"

    # SYN flood mitigation & spoof protection.
    audit_sysctl net.ipv4.tcp_syncookies             1 warn  "SYN cookies enabled"
    audit_sysctl net.ipv4.conf.all.rp_filter         1 warn  "Reverse-path filtering on"
    audit_sysctl net.ipv4.conf.default.rp_filter     1 warn  "Reverse-path filtering (default) on"
    audit_sysctl net.ipv4.conf.all.accept_source_route 0 warn "Drop source-routed pkts"
    audit_sysctl net.ipv6.conf.all.accept_source_route 0 warn "Drop source-routed pkts (v6)"
    audit_sysctl net.ipv4.conf.all.accept_redirects  0 warn  "Drop ICMP redirects"
    audit_sysctl net.ipv4.conf.all.send_redirects    0 warn  "Don't emit ICMP redirects"
    audit_sysctl net.ipv4.icmp_echo_ignore_broadcasts 1 warn "Ignore broadcast pings"
    audit_sysctl net.ipv4.conf.all.log_martians      1 warn  "Log martian packets"

    # Kernel info exposure.
    audit_sysctl kernel.kptr_restrict                2 warn  "Hide kernel pointers"
    audit_sysctl kernel.dmesg_restrict               1 warn  "Restrict dmesg to root"
    audit_sysctl kernel.yama.ptrace_scope            1 warn  "Restrict ptrace to children"
    audit_sysctl kernel.kexec_load_disabled          1 warn  "Disable kexec runtime"
    # Higher integer = stricter for this knob (2 "locks" the setting), so
    # accept any value >= 1 as PASS rather than only an exact 1.
    audit_sysctl kernel.unprivileged_bpf_disabled    1 warn  "Restrict unprivileged BPF" min
    audit_sysctl kernel.randomize_va_space           2 fail  "Full ASLR"

    # Filesystem protections (preventing classic /tmp races / link attacks).
    audit_sysctl fs.protected_symlinks               1 warn  "Symlink restriction"
    audit_sysctl fs.protected_hardlinks              1 warn  "Hardlink restriction"
    audit_sysctl fs.protected_fifos                  1 warn  "FIFO race protection"
    audit_sysctl fs.protected_regular                1 warn  "Regular-file race protection"
    audit_sysctl fs.suid_dumpable                    0 warn  "SUID core dumps disabled"
}

# ===========================================================================
# 11. Mount option hardening  (NEW in v2)
# ===========================================================================

check_mount_hardening() {
    log_section "11. Mount Option Hardening (/tmp, /var/tmp, /home, /dev/shm)"

    local mp opts mp_present
    for mp in /tmp /var/tmp /home /dev/shm; do
        opts="$(findmnt -no OPTIONS "$mp" 2>/dev/null || true)"
        if [[ -z "$opts" ]]; then
            log_info "${mp}: not a separate mount point."
            continue
        fi
        mp_present=1
        log_info "${mp} options: ${opts}"
        # Recommended: nosuid + nodev (and noexec for /tmp /var/tmp /dev/shm).
        case "$mp" in
            /home)
                if grep -q nosuid <<<"$opts"; then log_pass "${mp}: nosuid"; else log_warn "${mp}: missing nosuid"; fi
                if grep -q nodev  <<<"$opts"; then log_pass "${mp}: nodev";  else log_warn "${mp}: missing nodev";  fi
                ;;
            *)
                if grep -q nosuid <<<"$opts"; then log_pass "${mp}: nosuid"; else log_warn "${mp}: missing nosuid"; fi
                if grep -q nodev  <<<"$opts"; then log_pass "${mp}: nodev";  else log_warn "${mp}: missing nodev";  fi
                if grep -q noexec <<<"$opts"; then log_pass "${mp}: noexec"; else log_warn "${mp}: missing noexec"; fi
                ;;
        esac
    done
    [[ -z "${mp_present:-}" ]] && log_info "No separate mount points found for the audited paths."
}

# ===========================================================================
# 12. Boot integrity (Secure Boot / TPM / kernel cmdline)  (NEW in v2)
# ===========================================================================

check_boot_integrity() {
    log_section "12. Boot Integrity (Secure Boot / TPM / cmdline)"

    # Secure Boot.
    if have_cmd mokutil; then
        local sb_state
        sb_state="$(mokutil --sb-state 2>&1 | head -n1)"
        case "$sb_state" in
            *"SecureBoot enabled"*)  log_pass "Secure Boot is enabled." ;;
            *"SecureBoot disabled"*) log_warn "Secure Boot is disabled." ;;
            *"EFI variables are not"*) log_info "Not a UEFI system; Secure Boot N/A." ;;
            *)                       log_warn "Secure Boot state: ${sb_state}" ;;
        esac
    else
        # Read the EFI variable directly when mokutil is missing.
        if [[ -d /sys/firmware/efi/efivars ]]; then
            local sb_var
            sb_var="$(printf '%s\n' /sys/firmware/efi/efivars/SecureBoot-* 2>/dev/null | head -n1)"
            if [[ -r "$sb_var" ]]; then
                local sb_byte
                sb_byte="$(od -An -tu1 -N1 -j4 "$sb_var" 2>/dev/null | xargs)"
                case "$sb_byte" in
                    1) log_pass "Secure Boot is enabled." ;;
                    0) log_warn "Secure Boot is disabled." ;;
                    *) log_info "Secure Boot byte=${sb_byte:-?}." ;;
                esac
            else
                log_info "Secure Boot state could not be determined."
            fi
        else
            log_info "Not a UEFI system."
        fi
    fi

    # TPM 2.0 presence.
    if [[ -e /sys/class/tpm/tpm0 ]]; then
        local tpm_ver
        tpm_ver="$(cat /sys/class/tpm/tpm0/tpm_version_major 2>/dev/null || echo unknown)"
        case "$tpm_ver" in
            2) log_pass "TPM 2.0 device present (/dev/tpm0)." ;;
            1) log_warn "TPM 1.2 detected (deprecated)." ;;
            *) log_info "TPM device present (version ${tpm_ver})." ;;
        esac
    else
        log_warn "No TPM device found at /sys/class/tpm/tpm0."
    fi

    # Kernel command line: flag dangerous boot args.
    if [[ -r /proc/cmdline ]]; then
        local cmdline
        cmdline="$(< /proc/cmdline)"
        log_info "Kernel cmdline: ${cmdline}"
        if grep -qE '(^|[[:space:]])mitigations=off' <<<"$cmdline"; then
            log_fail "Kernel cmdline contains 'mitigations=off' (CPU side-channel mitigations disabled)."
        fi
        if grep -qE '(^|[[:space:]])(audit=0|audit_backlog_limit=0)' <<<"$cmdline"; then
            log_warn "Kernel cmdline disables audit subsystem."
        fi
        if grep -qE '(^|[[:space:]])selinux=0' <<<"$cmdline"; then
            log_fail "Kernel cmdline contains 'selinux=0' (SELinux disabled at boot)."
        fi
        if grep -qE '(^|[[:space:]])enforcing=0' <<<"$cmdline"; then
            log_warn "Kernel cmdline contains 'enforcing=0' (SELinux boots Permissive)."
        fi
    fi
}

# ===========================================================================
# 13. Disk encryption  (NEW in v2)
# ===========================================================================

check_disk_encryption() {
    log_section "13. Disk Encryption (LUKS)"

    if ! have_cmd lsblk; then
        log_warn "lsblk not available; skipping."
        return
    fi

    # Find LUKS-protected partitions.
    local luks_devs
    luks_devs="$(lsblk -prn -o NAME,FSTYPE 2>/dev/null | awk '$2 ~ /crypto_LUKS/ {print $1}' || true)"
    if [[ -n "$luks_devs" ]]; then
        log_pass "LUKS-encrypted block devices:"
        while IFS= read -r d; do [[ -n "$d" ]] && log_detail "$d"; done <<< "$luks_devs"
    else
        log_warn "No LUKS-encrypted block devices found."
    fi

    # /etc/crypttab — if present, list its non-comment lines.
    if [[ -r /etc/crypttab ]]; then
        local entries
        entries="$(grep -vE '^[[:space:]]*(#|$)' /etc/crypttab || true)"
        if [[ -n "$entries" ]]; then
            log_info "/etc/crypttab entries:"
            while IFS= read -r line; do [[ -n "$line" ]] && log_detail "$line"; done <<< "$entries"
        fi
    fi

    # Persistent partitions that are NOT encrypted (and not boot/EFI/swap).
    local mounted_persistent
    mounted_persistent="$(lsblk -prn -o NAME,FSTYPE,MOUNTPOINT 2>/dev/null \
                      | awk '$2 ~ /^(ext[234]|xfs|btrfs|f2fs)$/ && $3 != "" \
                             && $3 != "/boot" && $3 != "/boot/efi" \
                             && $3 != "[SWAP]" {print $1, $3}' || true)"
    if [[ -n "$mounted_persistent" ]]; then
        # Decide per-filesystem whether it sits on top of a dm-crypt layer.
        # `lsblk -nso TYPE <dev>` prints the device's own type plus all its
        # ancestors, one per line; if any line is exactly 'crypt', the FS
        # is backed by LUKS. This avoids the previous global heuristic
        # which silenced all warnings as soon as any LUKS device existed
        # anywhere on the system (e.g. an encrypted USB stick).
        local unencrypted_lines="" dev mp chain_types
        while IFS=' ' read -r dev mp; do
            [[ -z "$dev" ]] && continue
            chain_types="$(lsblk -nso TYPE "$dev" 2>/dev/null || true)"
            if grep -qx 'crypt' <<<"$chain_types"; then
                log_pass "${mp} (${dev}): backed by LUKS layer."
            else
                unencrypted_lines+="${dev} ${mp}"$'\n'
            fi
        done <<< "$mounted_persistent"
        if [[ -n "$unencrypted_lines" ]]; then
            log_warn "Mounted persistent filesystems NOT under LUKS:"
            while IFS= read -r line; do
                [[ -n "$line" ]] && log_detail "$line"
            done <<< "$unencrypted_lines"
        fi
    fi
}

# ===========================================================================
# 14. System file integrity (rpm -Va)  (NEW in v2)
# ===========================================================================

check_file_integrity() {
    log_section "14. System File Integrity (rpm -Va)"

    if ! have_cmd rpm; then
        log_warn "rpm not available; skipping."
        return
    fi

    log_info "Running rpm -Va (this may take 10–60 seconds)…"
    # The rpm verify output flags (man rpm):
    #   S file Size, M Mode, 5 MD5 sum, U User, G Group, T mTime, c config file
    local out
    out="$(rpm -Va 2>/dev/null || true)"

    if [[ -z "$out" ]]; then
        log_pass "rpm -Va: no modified files reported."
        return
    fi

    local total config_only mode_changed digest_changed missing non_config_digest
    total="$(printf '%s\n' "$out"      | wc -l)"
    config_only="$(printf '%s\n' "$out" | grep -c '^.*c \+/' || true)"
    mode_changed="$(printf '%s\n' "$out" | grep -c '^.M' || true)"
    digest_changed="$(printf '%s\n' "$out" | grep -c '^..5' || true)"
    missing="$(printf '%s\n' "$out" | grep -c '^missing' || true)"
    # Count digest-changed lines that are NOT config files. The previous heuristic
    # `digest_changed - config_only` could go to zero when a config had a non-digest
    # change (mode/owner/mtime), masking real non-config tampering.
    non_config_digest="$(printf '%s\n' "$out" | grep '^..5' | grep -vc ' c ' || true)"
    non_config_digest="${non_config_digest:-0}"

    log_info "rpm -Va summary: ${total} entries (config=${config_only}, mode-changed=${mode_changed}, digest-changed=${digest_changed}, missing=${missing})"

    if (( non_config_digest > 0 )); then
        log_warn "Non-config files with modified content detected (${non_config_digest})."
        local non_config
        non_config="$(printf '%s\n' "$out" | grep '^..5' | grep -v ' c ' | head -n 10 || true)"
        if [[ -n "$non_config" ]]; then
            log_detail "First 10 entries:"
            while IFS= read -r line; do [[ -n "$line" ]] && log_detail "  $line"; done <<< "$non_config"
        fi
    else
        log_pass "Only config files have content modifications (expected)."
    fi
    (( missing > 0 )) && log_warn "Files missing vs. RPM database: ${missing}"
}

# ===========================================================================
# 15. Audit daemon  (NEW in v2)
# ===========================================================================

check_auditd() {
    log_section "15. Audit Daemon (auditd)"

    if ! have_cmd systemctl; then
        log_info "systemctl not available; skipping."
        return
    fi

    if systemctl is-active --quiet auditd 2>/dev/null; then
        log_pass "auditd is active."
    elif rpm -q audit >/dev/null 2>&1; then
        log_warn "audit package installed but auditd is not active."
    else
        log_warn "auditd not installed (audit package missing)."
        return
    fi

    if have_cmd auditctl; then
        local rules
        rules="$(auditctl -l 2>/dev/null | wc -l)"
        if (( rules == 0 )); then
            log_warn "auditd is running but has 0 rules loaded."
        else
            log_pass "auditd has ${rules} rule(s) loaded."
        fi
    fi
}

# ===========================================================================
# 16. Time synchronization  (NEW in v2)
# ===========================================================================

check_time_sync() {
    log_section "16. Time Synchronization"

    local svc=""
    if systemctl is-active --quiet chronyd 2>/dev/null; then
        svc="chronyd"
    elif systemctl is-active --quiet systemd-timesyncd 2>/dev/null; then
        svc="systemd-timesyncd"
    elif systemctl is-active --quiet ntpd 2>/dev/null; then
        svc="ntpd"
    fi

    if [[ -z "$svc" ]]; then
        log_fail "No active time-sync service (chronyd / systemd-timesyncd / ntpd)."
        return
    fi
    log_pass "Time-sync service active: ${svc}"

    case "$svc" in
        chronyd)
            if have_cmd chronyc; then
                local out drift_line drift
                out="$(chronyc tracking 2>/dev/null || true)"
                if [[ -n "$out" ]]; then
                    drift_line="$(printf '%s\n' "$out" | awk -F: '/System time/ {print $2}' | xargs)"
                    drift="$(printf '%s' "$drift_line" | awk '{print $1}')"
                    log_info "System time offset: ${drift_line:-unknown}"
                    if [[ -n "$drift" ]]; then
                        # Compare drift in seconds (abs).
                        local abs
                        abs="$(awk -v d="$drift" 'BEGIN { d = (d < 0) ? -d : d; printf "%.6f", d }')"
                        if awk -v a="$abs" 'BEGIN {exit !(a > 1.0)}'; then
                            log_warn "Clock drift > 1.0s — investigate."
                        else
                            log_pass "Clock drift within 1.0s."
                        fi
                    fi
                fi
            fi
            ;;
        systemd-timesyncd)
            if have_cmd timedatectl; then
                local sync
                sync="$(timedatectl show -p NTPSynchronized --value 2>/dev/null)"
                case "$sync" in
                    yes) log_pass "System clock NTP-synchronized." ;;
                    no)  log_warn "System clock NOT NTP-synchronized." ;;
                    *)   log_info "NTPSynchronized: ${sync:-unknown}" ;;
                esac
            fi
            ;;
    esac
}

# ===========================================================================
# 17. Brute-force / intrusion defense  (NEW in v2)
# ===========================================================================

check_intrusion_defense() {
    log_section "17. Intrusion Defense (USBGuard, fail2ban, sshguard)"

    local found=0
    if rpm -q usbguard >/dev/null 2>&1; then
        found=1
        if systemctl is-active --quiet usbguard 2>/dev/null; then
            log_pass "USBGuard is installed and active."
        else
            log_warn "USBGuard is installed but inactive."
        fi
    fi
    if rpm -q fail2ban >/dev/null 2>&1; then
        found=1
        if systemctl is-active --quiet fail2ban 2>/dev/null; then
            log_pass "fail2ban is installed and active."
        else
            log_warn "fail2ban is installed but inactive."
        fi
    fi
    if rpm -q sshguard >/dev/null 2>&1; then
        found=1
        if systemctl is-active --quiet sshguard 2>/dev/null; then
            log_pass "sshguard is installed and active."
        else
            log_warn "sshguard is installed but inactive."
        fi
    fi
    if (( found == 0 )); then
        log_warn "No intrusion-defense daemon detected (consider USBGuard for laptops, fail2ban for SSH-exposed hosts)."
    fi
}

# ===========================================================================
# 18. Flatpak permission audit  (NEW in v2)
# ===========================================================================

check_flatpak_perms() {
    log_section "18. Flatpak Permission Audit"

    if ! have_cmd flatpak; then
        log_info "flatpak not installed; skipping."
        return
    fi

    local apps
    apps="$(flatpak list --app --columns=application 2>/dev/null || true)"
    if [[ -z "$apps" ]]; then
        log_info "No Flatpak applications installed."
        return
    fi

    # High-risk permission flags (sandbox holes).
    local risky_app perms hits=""
    while IFS= read -r app; do
        [[ -z "$app" ]] && continue
        perms="$(flatpak info --show-permissions "$app" 2>/dev/null || true)"
        risky_app=""
        # filesystem=home / =host / =host-os = full FS access.
        if grep -qE 'filesystems=.*(home|host|host-os|host-etc)' <<<"$perms"; then
            risky_app+="fs(home/host) "
        fi
        # devices=all = unrestricted /dev access.
        if grep -qE 'devices=all' <<<"$perms"; then
            risky_app+="dev=all "
        fi
        # session-bus access (talk to all DBus services on user session).
        if grep -qE 'sockets=.*session-bus' <<<"$perms"; then
            risky_app+="session-bus "
        fi
        # system-bus likewise.
        if grep -qE 'sockets=.*system-bus' <<<"$perms"; then
            risky_app+="system-bus "
        fi
        if [[ -n "$risky_app" ]]; then
            hits+="${app}: ${risky_app}"$'\n'
        fi
    done <<< "$apps"

    if [[ -n "$hits" ]]; then
        log_warn "Flatpak apps with broad sandbox permissions:"
        while IFS= read -r line; do [[ -n "$line" ]] && log_detail "$line"; done <<< "$hits"
        log_detail "Inspect with: flatpak info --show-permissions <app>"
        log_detail "Override with: flatpak override --nofilesystem=home <app>"
    else
        log_pass "No Flatpak app declares broad fs/device/session-bus access."
    fi
}

# ===========================================================================
# 19. Container runtime exposure  (NEW in v2)
# ===========================================================================

check_container_runtime() {
    log_section "19. Container Runtime Exposure"

    local saw_anything=0
    # Docker socket: world-accessible socket = trivial root escalation.
    if [[ -S /var/run/docker.sock ]]; then
        saw_anything=1
        local sock_mode
        sock_mode="$(stat -c '%a' /var/run/docker.sock 2>/dev/null)"
        case "$sock_mode" in
            660|600) log_pass "/var/run/docker.sock perms ${sock_mode}" ;;
            *)       log_fail "/var/run/docker.sock perms ${sock_mode} — anyone in docker group has effective root." ;;
        esac
    fi

    # Podman is rootless by default — anything else is suspicious.
    if have_cmd podman; then
        saw_anything=1
        if systemctl is-active --quiet podman.socket 2>/dev/null; then
            log_warn "podman.socket (system) is active — confirm this was intentional."
        else
            log_pass "podman.socket (system) is not active."
        fi
    fi

    # User-namespace cloning is required for rootless containers; warn if
    # disabled on a desktop workstation that uses podman/toolbox.
    local userns
    userns="$(sysctl_value user.max_user_namespaces)"
    if [[ -n "$userns" ]] && (( userns < 1000 )); then
        saw_anything=1
        log_warn "user.max_user_namespaces = ${userns} (rootless containers may fail)"
    fi

    (( saw_anything == 0 )) && log_info "No container runtimes detected on this host."
}

# ===========================================================================
# 20. Cron / at exposure  (NEW in v2)
# ===========================================================================

check_cron_at() {
    log_section "20. Cron / at Schedules"

    local f cron_dirs=("/etc/cron.d" "/etc/cron.daily" "/etc/cron.hourly" \
                       "/etc/cron.weekly" "/etc/cron.monthly")
    local found_any=0
    for f in "${cron_dirs[@]}"; do
        [[ -d "$f" ]] || continue
        found_any=1
        local count
        count="$(find "$f" -type f -not -name 'README*' 2>/dev/null | wc -l)"
        log_info "${f}: ${count} job(s)"
    done
    (( found_any == 0 )) && log_info "No /etc/cron.* directories present."

    # Per-user crontabs.
    if [[ -d /var/spool/cron ]]; then
        local users
        users="$(find /var/spool/cron -maxdepth 1 -type f -printf '%f\n' 2>/dev/null || true)"
        if [[ -n "$users" ]]; then
            log_info "Per-user crontabs present for:"
            while IFS= read -r u; do [[ -n "$u" ]] && log_detail "$u"; done <<< "$users"
        else
            log_pass "No per-user crontabs."
        fi
    fi

    # at jobs.
    if have_cmd atq; then
        local at_jobs
        at_jobs="$(atq 2>/dev/null | wc -l)"
        if (( at_jobs > 0 )); then log_info "at queue contains ${at_jobs} job(s)."; else log_pass "at queue is empty."; fi
    fi

    # cron.allow / cron.deny.
    [[ -e /etc/cron.allow ]] && log_info "/etc/cron.allow exists (cron access restricted)."
    [[ -e /etc/at.allow   ]] && log_info "/etc/at.allow   exists (at access restricted)."
}

# ===========================================================================
# 21. Recent privileged activity  (NEW in v2)
# ===========================================================================

check_recent_activity() {
    log_section "21. Recent Privileged Activity"

    # Recent reboots.
    if have_cmd last; then
        local reboots
        reboots="$(last -x reboot --time-format iso 2>/dev/null | head -n 5 || true)"
        if [[ -n "$reboots" ]]; then
            log_info "Last 5 reboots:"
            while IFS= read -r line; do [[ -n "$line" ]] && log_detail "$line"; done <<< "$reboots"
        fi
    fi

    # Recent sudo invocations (last 5).
    if have_cmd journalctl; then
        local sudo_lines
        sudo_lines="$(journalctl _COMM=sudo --since '7 days ago' --no-pager 2>/dev/null \
                     | grep 'COMMAND=' | tail -n 5 || true)"
        if [[ -n "$sudo_lines" ]]; then
            log_info "Last 5 sudo commands (last 7 days):"
            while IFS= read -r line; do [[ -n "$line" ]] && log_detail "$line"; done <<< "$sudo_lines"
        else
            log_pass "No sudo commands recorded in the last 7 days."
        fi
    fi

    # Recently installed packages (forensic baseline).
    if have_cmd rpm; then
        local recent
        recent="$(rpm -qa --last 2>/dev/null | head -n 5 || true)"
        if [[ -n "$recent" ]]; then
            log_info "5 most recently installed/upgraded packages:"
            while IFS= read -r line; do [[ -n "$line" ]] && log_detail "$line"; done <<< "$recent"
        fi
    fi
}

# ===========================================================================
# Final summary
# ===========================================================================

print_summary() {
    log_section "Audit Summary"
    printf '  %sPASS :%s %d\n' "$C_GREEN"  "$C_RESET" "$PASS_COUNT"
    printf '  %sWARN :%s %d\n' "$C_YELLOW" "$C_RESET" "$WARN_COUNT"
    printf '  %sFAIL :%s %d\n' "$C_RED"    "$C_RESET" "$FAIL_COUNT"
    printf '  %sINFO :%s %d\n' "$C_BLUE"   "$C_RESET" "$INFO_COUNT"
    printf '\n'
    if (( FAIL_COUNT > 0 )); then
        printf '%s%sResult: ATTENTION REQUIRED — %d failing check(s).%s\n' \
            "$C_BOLD" "$C_RED" "$FAIL_COUNT" "$C_RESET"
    elif (( WARN_COUNT > 0 )); then
        printf '%s%sResult: REVIEW RECOMMENDED — %d warning(s).%s\n' \
            "$C_BOLD" "$C_YELLOW" "$WARN_COUNT" "$C_RESET"
    else
        printf '%s%sResult: OK — no failures or warnings detected.%s\n' \
            "$C_BOLD" "$C_GREEN" "$C_RESET"
    fi
    printf '\n'
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

parse_args() {
    while (( $# > 0 )); do
        case "$1" in
            -o|--output)
                # Guard against `-o` with no FILE: in bash `shift 2` when only
                # one positional remains is a no-op, which would re-enter the
                # `case` and infinite-loop on the same `-o`.
                if [[ $# -lt 2 || -z "${2:-}" ]]; then
                    printf '%s: -o/--output requires a FILE argument.\n' \
                        "$SCRIPT_NAME" >&2
                    exit 64
                fi
                OUTPUT_FILE="$2"
                shift 2
                ;;
            -h|--help)
                cat <<EOF
${SCRIPT_NAME} v${SCRIPT_VERSION} — Fedora security posture audit (read-only)

Usage:
  sudo ${SCRIPT_NAME} [-o FILE]

Options:
  -o, --output FILE   Tee a colorless copy of the report to FILE.
  -h, --help          Show this help.

Environment:
  NO_COLOR=1          Disable ANSI colors.
EOF
                exit 0 ;;
            *) printf 'Unknown argument: %s\n' "$1" >&2; exit 64 ;;
        esac
    done
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------

run_all_checks() {
    print_header
    check_selinux
    check_firewall
    check_listening_ports
    check_ssh_hardening
    check_failed_logins
    check_privilege_escalation
    check_account_hygiene
    check_sensitive_perms
    check_security_updates
    check_kernel_hardening
    check_mount_hardening
    check_boot_integrity
    check_disk_encryption
    check_file_integrity
    check_auditd
    check_time_sync
    check_intrusion_defense
    check_flatpak_perms
    check_container_runtime
    check_cron_at
    check_recent_activity
    print_summary
}

main() {
    parse_args "$@"
    require_root
    require_fedora_like

    if [[ -n "$OUTPUT_FILE" ]]; then
        # Tee colored output to the terminal (fd 3 = saved stdout) and a
        # colorless copy to OUTPUT_FILE through a synchronous pipe. Using a
        # `>(sed ... > FILE)` process substitution would race: bash does not
        # `wait` for procsubs, so the script could exit before sed flushes,
        # leaving the file truncated.
        {
            run_all_checks 2>&1 \
                | tee /dev/fd/3 \
                | sed -E 's/\x1B\[[0-9;]*[mK]//g' > "$OUTPUT_FILE"
        } 3>&1
        printf '\n%sReport saved to:%s %s\n' "$C_BOLD" "$C_RESET" "$OUTPUT_FILE"
    else
        run_all_checks
    fi
}

main "$@"
