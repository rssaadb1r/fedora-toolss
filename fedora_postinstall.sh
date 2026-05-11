#!/usr/bin/env bash
#
# fedora_postinstall.sh   (v2.0 — patched for Fedora 44 / dnf5)
#
# "Top 20" post-install hardening, optimization, and quality-of-life script
# for a fresh Fedora Workstation. Idempotent — safe to re-run any time.
#
# v2 changes vs v1:
#   - dnf5 group syntax: 'dnf group install/upgrade' (with space)
#   - all bulk installs use --skip-unavailable so missing optional packages
#     (e.g. mesa-vdpau-drivers-freeworld dropped on F44, libdvdcss removed)
#     warn instead of aborting the whole transaction
#   - msttcore-fonts-installer install uses --nogpgcheck (the upstream RPM
#     has no digest and dnf5 rejects it by default)
#   - tlp removed from the package set (conflicts with tuned-ppd which is
#     the modern Fedora default for laptop power management)
#   - tuned-ppd added (the actual default Fedora power-profile daemon)
#   - mesa VA/VDPAU drivers: drop the 'dnf swap' step (mesa-va-drivers and
#     mesa-vdpau-drivers no longer exist as standalone packages on F44 —
#     they're rolled into mesa-libgallium); install -freeworld directly
#   - all SC2015 'A && B || C' patterns replaced with explicit if/then/else
#
# Phases (each gated by [Y/n]):
#   Phase 1 — System foundation
#     1. DNF performance tuning      (parallel downloads, fastest mirror)
#     2. Full system upgrade         (dnf upgrade --refresh)
#     3. Firmware updates            (fwupdmgr refresh + get-updates)
#
#   Phase 2 — Repositories
#     4. RPM Fusion (free + nonfree + tainted)
#     5. Flathub remote
#
#   Phase 3 — Multimedia & hardware acceleration
#     6. Full ffmpeg + sound-and-video group + gstreamer plugins
#     7. Hardware video acceleration (Intel/AMD)
#     8. Better fonts (MS core, Noto, IBM Plex, JetBrains Mono)
#
#   Phase 4 — Power-user CLI toolkit
#     9. Modern CLI tools (ripgrep, fd, bat, eza, fzf, btop, tmux, ...)
#    10. Development toolchain (@development-tools, git, gh, kernel-devel)
#    11. Container & dev environments (podman, distrobox, toolbox)
#    12. Network & sysadmin toolkit (nmap, tcpdump, mtr, ...)
#
#   Phase 5 — Desktop quality-of-life
#    13. GNOME tools (Tweaks, Extension Manager, dconf-editor)
#    14. Better fontconfig defaults (sub-pixel rendering + hinting)
#    15. Sensible GNOME defaults via gsettings
#
#   Phase 6 — System tuning & maintenance
#    16. Increase inotify watch limit
#    17. Cap systemd journal size
#    18. Weekly SSD TRIM (fstrim.timer)
#    19. Faster boot (disable wait-online; shorten GRUB timeout)
#    20. Cleanup (dnf autoremove + dnf clean all)
#
# Usage:
#   sudo ./fedora_postinstall.sh
#
# License: MIT
#

# ---- Strict mode ----------------------------------------------------------
# 'set -E' + 'trap ERR' warns on errors instead of aborting the whole script
# — non-critical failures shouldn't abandon the rest of the work.
set -u
set -o pipefail
set -E

# ---- Globals --------------------------------------------------------------

SCRIPT_NAME="$(basename "$0")"
readonly SCRIPT_NAME
readonly SCRIPT_VERSION="2.0.0"

readonly REAL_USER="${SUDO_USER:-${USER:-root}}"
REAL_HOME="$(getent passwd "$REAL_USER" 2>/dev/null | cut -d: -f6)"
[[ -z "${REAL_HOME:-}" ]] && REAL_HOME="${HOME:-/root}"
readonly REAL_HOME

PHASE_PASS=0
PHASE_FAIL=0
PHASE_SKIP=0

# ---- Color handling -------------------------------------------------------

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

# ---- Logging --------------------------------------------------------------

log_ok()    { printf '%s[ OK ]%s    %s\n'  "$C_GREEN"  "$C_RESET" "$1"; }
log_info()  { printf '%s[INFO]%s    %s\n'  "$C_BLUE"   "$C_RESET" "$1"; }
log_warn()  { printf '%s[WARN]%s    %s\n'  "$C_YELLOW" "$C_RESET" "$1"; }
log_err()   { printf '%s[FAIL]%s    %s\n'  "$C_RED"    "$C_RESET" "$1" >&2; }
log_step()  { printf '\n%s[STEP]%s    %s%s%s\n' "$C_CYAN" "$C_RESET" "$C_BOLD" "$1" "$C_RESET"; }
log_skip()  { printf '%s[SKIP]%s    %s\n'  "$C_DIM"    "$C_RESET" "$1"; }

phase_header() {
    local n="$1" title="$2"
    printf '\n%s%s' "$C_BOLD" "$C_MAGENTA"
    printf '╔══════════════════════════════════════════════════════════╗\n'
    printf '║  PHASE %s — %-44s║\n' "$n" "$title"
    printf '╚══════════════════════════════════════════════════════════╝%s\n' "$C_RESET"
}

# Trap errors *without* aborting — warn and keep going.
on_error() {
    local rc=$? line=$1 cmd=$2
    log_warn "Non-fatal error at line ${line} (rc=${rc}): ${cmd}"
}
trap 'on_error "${LINENO}" "$BASH_COMMAND"' ERR

err_exit() {
    log_err "$1"
    exit "${2:-1}"
}

# ---- Helpers --------------------------------------------------------------

have_cmd() { command -v "$1" >/dev/null 2>&1; }

confirm() {
    local prompt="$1" default="${2:-y}" hint reply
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

# Idempotent bulk install with --skip-unavailable so a single dropped/renamed
# package never sinks the whole transaction.
dnf_install_missing() {
    local to_install=() pkg
    for pkg in "$@"; do
        if rpm -q "$pkg" >/dev/null 2>&1; then
            log_skip "${pkg} already installed."
        else
            to_install+=("$pkg")
        fi
    done
    if (( ${#to_install[@]} == 0 )); then
        return 0
    fi
    log_info "Installing: ${to_install[*]}"
    if dnf install -y --skip-unavailable "${to_install[@]}"; then
        return 0
    else
        log_warn "Some packages may have been skipped (unavailable on this Fedora release)."
        return 0
    fi
}

# Backup a file once before editing.
backup_once() {
    local f="$1"
    [[ -e "$f" ]] || return 0
    [[ -e "${f}.bak" ]] && return 0
    cp -a "$f" "${f}.bak"
    log_info "Backed up ${f} -> ${f}.bak"
}

# ---- Pre-flight -----------------------------------------------------------

require_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        printf '%s%sERROR:%s This script must be run as root.\n' \
            "$C_BOLD" "$C_RED" "$C_RESET" >&2
        printf '       Re-run with:  %ssudo %s%s\n' \
            "$C_BOLD" "$SCRIPT_NAME" "$C_RESET" >&2
        exit 1
    fi
}

require_fedora() {
    [[ -r /etc/os-release ]] || err_exit "/etc/os-release not found." 2
    # shellcheck disable=SC1091
    . /etc/os-release
    if [[ "${ID:-}" != "fedora" ]]; then
        log_warn "Detected '${PRETTY_NAME:-unknown}' — this script targets Fedora."
        confirm "Continue anyway?" "n" || exit 2
    fi
    log_info "Fedora release: ${VERSION_ID:-?} (${VARIANT:-Workstation})"
}

print_banner() {
    printf '%s%s' "$C_BOLD" "$C_MAGENTA"
    cat <<'BANNER'
============================================================
   Fedora Workstation — Top 20 Post-Install Best Practices
============================================================
BANNER
    printf '%s' "$C_RESET"
    printf '  %sScript :%s %s v%s\n' "$C_BOLD" "$C_RESET" "$SCRIPT_NAME" "$SCRIPT_VERSION"
    printf '  %sUser   :%s real=%s, home=%s\n' "$C_BOLD" "$C_RESET" "$REAL_USER" "$REAL_HOME"
    printf '  %sDate   :%s %s\n\n' "$C_BOLD" "$C_RESET" "$(date '+%Y-%m-%d %H:%M:%S %Z')"
    cat <<EOF
${C_DIM}This script is idempotent — re-running it is safe and will skip work
that is already done. Each of the 6 phases is gated by a [Y/n] prompt.${C_RESET}
EOF
}

# ===========================================================================
# PHASE 1 — System foundation
# ===========================================================================

# (1) Tune DNF for speed. Fedora's defaults are conservative; bumping
# parallel downloads and enabling fastestmirror is a dramatic speedup.
phase1_dnf_tuning() {
    log_step "1/20  Tune /etc/dnf/dnf.conf for speed"

    local conf=/etc/dnf/dnf.conf
    backup_once "$conf"
    touch "$conf"

    local kv key
    for kv in \
        "max_parallel_downloads=10" \
        "fastestmirror=True" \
        "defaultyes=True" \
        "deltarpm=True" \
        "keepcache=False"
    do
        key="${kv%%=*}"
        if grep -qE "^[[:space:]]*${key}[[:space:]]*=" "$conf"; then
            sed -i -E "s|^[[:space:]]*${key}[[:space:]]*=.*|${kv}|" "$conf"
        else
            printf '%s\n' "$kv" >> "$conf"
        fi
    done
    log_ok "DNF tuned: parallel=10, fastestmirror=on, defaultyes=on."
}

# (2) Full upgrade FIRST so RPM Fusion adds don't cause dep mismatches.
phase1_full_upgrade() {
    log_step "2/20  Full system upgrade (dnf upgrade --refresh)"
    if dnf upgrade --refresh -y; then
        log_ok "System fully upgraded."
    else
        log_warn "dnf upgrade reported errors — review above."
    fi
}

# (3) Firmware (UEFI / SSD / dock) updates via LVFS.
phase1_firmware() {
    log_step "3/20  Firmware updates (fwupdmgr)"
    if ! have_cmd fwupdmgr; then
        dnf_install_missing fwupd
    fi
    if ! have_cmd fwupdmgr; then
        log_warn "fwupdmgr unavailable; skipping firmware check."
        return
    fi
    if ! fwupdmgr refresh --force >/dev/null 2>&1; then
        log_warn "fwupdmgr refresh failed (offline or LVFS unreachable)."
    fi
    local out
    # fwupdmgr returns rc=2 when updates are pending — || true normalises that.
    out="$(fwupdmgr get-updates 2>&1 || true)"
    printf '%s\n' "$out" | sed 's/^/    /'
    if printf '%s\n' "$out" | grep -qiE 'No updatable|No updates|no available firmware'; then
        log_ok "No firmware updates pending."
    else
        log_info "Firmware updates may be available — review the list above."
        log_info "Apply with:  sudo fwupdmgr update"
    fi
}

run_phase1() {
    phase_header 1 "System Foundation"
    if ! confirm "Run Phase 1 (DNF tuning, full upgrade, firmware)?" "y"; then
        PHASE_SKIP=$((PHASE_SKIP+1)); log_skip "Phase 1 skipped."; return
    fi
    phase1_dnf_tuning
    phase1_full_upgrade
    phase1_firmware
    PHASE_PASS=$((PHASE_PASS+1))
}

# ===========================================================================
# PHASE 2 — Repositories
# ===========================================================================

# (4) RPM Fusion — patent-encumbered codecs, NVIDIA drivers, etc.
phase2_rpmfusion() {
    log_step "4/20  Enable RPM Fusion (free + nonfree + tainted)"

    local relver
    relver="$(rpm -E %fedora)"

    if rpm -q rpmfusion-free-release    >/dev/null 2>&1 \
    && rpm -q rpmfusion-nonfree-release >/dev/null 2>&1; then
        log_skip "RPM Fusion already enabled."
    else
        if dnf install -y \
            "https://mirrors.rpmfusion.org/free/fedora/rpmfusion-free-release-${relver}.noarch.rpm" \
            "https://mirrors.rpmfusion.org/nonfree/fedora/rpmfusion-nonfree-release-${relver}.noarch.rpm"; then
            log_ok "RPM Fusion free + nonfree enabled."
        else
            log_warn "Failed to add RPM Fusion."
        fi
    fi

    # Tainted subrepos provide extra firmware/codecs (e.g. libdvdcss).
    dnf_install_missing rpmfusion-free-release-tainted rpmfusion-nonfree-release-tainted

    dnf makecache -y >/dev/null 2>&1 || true
    log_ok "RPM Fusion repositories ready."
}

# (5) Flathub system-wide remote.
phase2_flathub() {
    log_step "5/20  Add Flathub remote (Flatpak)"
    if ! have_cmd flatpak; then
        dnf_install_missing flatpak
    fi
    if ! have_cmd flatpak; then
        log_warn "flatpak unavailable; skipping Flathub setup."
        return
    fi
    if flatpak remote-list --columns=name 2>/dev/null | grep -qx flathub; then
        log_skip "Flathub remote already configured."
    else
        if flatpak remote-add --if-not-exists flathub \
                https://dl.flathub.org/repo/flathub.flatpakrepo; then
            log_ok "Flathub remote added."
        else
            log_warn "Could not add Flathub remote."
        fi
    fi
}

run_phase2() {
    phase_header 2 "Repositories (RPM Fusion + Flathub)"
    if ! confirm "Run Phase 2 (enable RPM Fusion + Flathub)?" "y"; then
        PHASE_SKIP=$((PHASE_SKIP+1)); log_skip "Phase 2 skipped."; return
    fi
    phase2_rpmfusion
    phase2_flathub
    PHASE_PASS=$((PHASE_PASS+1))
}

# ===========================================================================
# PHASE 3 — Multimedia & hardware acceleration
# ===========================================================================

# (6) Fedora ships ffmpeg-free (no proprietary codecs). Swap to RPM
# Fusion's full ffmpeg, plus the sound-and-video group + gstreamer extras.
# Note: dnf5 syntax is 'dnf group install' (with space).
phase3_codecs() {
    log_step "6/20  Install full multimedia codecs"

    if rpm -q ffmpeg >/dev/null 2>&1; then
        log_skip "Full ffmpeg already installed."
    else
        if ! dnf swap -y ffmpeg-free ffmpeg --allowerasing 2>/dev/null; then
            # Workstation may not have ffmpeg-free pre-installed (e.g. Server,
            # Silverblue, container) — fall back to direct install.
            if ! dnf install -y --skip-unavailable --allowerasing ffmpeg; then
                log_warn "Failed to install full ffmpeg."
            fi
        fi
    fi

    # The 'multimedia' meta-group exists on some Fedora releases but not all.
    # Run with --skip-unavailable so it's a no-op if missing.
    dnf group install -y --skip-unavailable multimedia \
        --setopt="install_weak_deps=False" \
        --exclude=PackageKit-gstreamer-plugin 2>/dev/null || true
    dnf group install -y --skip-unavailable sound-and-video 2>/dev/null || true

    dnf_install_missing \
        gstreamer1-plugins-bad-free \
        gstreamer1-plugins-bad-free-extras \
        gstreamer1-plugins-good \
        gstreamer1-plugins-base \
        gstreamer1-plugin-openh264 \
        mozilla-openh264 \
        lame

    # libdvdcss was dropped from RPM Fusion's F44 repos; install separately
    # so its absence doesn't fail the whole codec block.
    dnf install -y --skip-unavailable libdvdcss 2>/dev/null || \
        log_info "libdvdcss not available on this release — skipping."

    log_ok "Multimedia codecs installed."
}

# (7) Hardware-accelerated video decode. F44 reorganised mesa packaging:
# the standalone 'mesa-va-drivers' package no longer exists (rolled into
# mesa-libgallium), so 'dnf swap mesa-va-drivers …' fails. Just install
# the freeworld package directly. Same story for vdpau (dropped entirely).
phase3_hwaccel() {
    log_step "7/20  Enable hardware video acceleration"

    if rpm -q mesa-va-drivers-freeworld >/dev/null 2>&1; then
        log_skip "mesa-va-drivers-freeworld already installed."
    else
        if dnf install -y --skip-unavailable --allowerasing mesa-va-drivers-freeworld; then
            log_ok "mesa-va-drivers-freeworld installed."
        else
            log_warn "mesa-va-drivers-freeworld unavailable (RPM Fusion enabled?)."
        fi
    fi

    # vdpau-freeworld may or may not exist on a given release — skip-soft.
    if ! rpm -q mesa-vdpau-drivers-freeworld >/dev/null 2>&1; then
        dnf install -y --skip-unavailable --allowerasing mesa-vdpau-drivers-freeworld 2>/dev/null \
            || log_info "mesa-vdpau-drivers-freeworld not available on this release."
    fi

    if grep -qi 'GenuineIntel' /proc/cpuinfo 2>/dev/null; then
        # libva-intel-driver is for older (pre-Broadwell) iGPUs. On modern
        # Intel CPUs intel-media-driver is preferred but harmless to include.
        dnf_install_missing intel-media-driver libva-utils libva-intel-driver
    fi

    if grep -qi 'AuthenticAMD' /proc/cpuinfo 2>/dev/null; then
        dnf_install_missing libva-utils
    fi

    log_ok "Hardware video acceleration drivers installed (run 'vainfo' to verify)."
}

# (8) Better fonts. MS core fonts come from a SourceForge installer RPM
# that lacks an OpenPGP digest, so dnf5 needs --nogpgcheck for that one.
phase3_fonts() {
    log_step "8/20  Install better fonts (MS core, Noto, IBM Plex, JetBrains Mono)"

    if rpm -q mscore-fonts-all >/dev/null 2>&1 \
    || rpm -q msttcore-fonts-installer >/dev/null 2>&1; then
        log_skip "MS core fonts already installed."
    else
        dnf_install_missing cabextract xorg-x11-font-utils fontconfig
        if ! dnf install -y --nogpgcheck \
                https://downloads.sourceforge.net/project/mscorefonts2/rpms/msttcore-fonts-installer-2.6-1.noarch.rpm \
                2>/dev/null; then
            log_warn "Could not install MS core fonts (network or upstream issue). Skipping."
        fi
    fi

    dnf_install_missing \
        google-noto-fonts-common \
        google-noto-sans-fonts \
        google-noto-serif-fonts \
        google-noto-emoji-fonts \
        google-noto-color-emoji-fonts \
        ibm-plex-mono-fonts \
        ibm-plex-sans-fonts \
        ibm-plex-serif-fonts \
        jetbrains-mono-fonts-all \
        fira-code-fonts \
        cascadia-code-fonts \
        adobe-source-code-pro-fonts

    fc-cache -f >/dev/null 2>&1 || true
    log_ok "Font catalog expanded; fontconfig cache rebuilt."
}

run_phase3() {
    phase_header 3 "Multimedia & Hardware Acceleration"
    if ! confirm "Run Phase 3 (codecs + VAAPI + fonts)?" "y"; then
        PHASE_SKIP=$((PHASE_SKIP+1)); log_skip "Phase 3 skipped."; return
    fi
    phase3_codecs
    phase3_hwaccel
    phase3_fonts
    PHASE_PASS=$((PHASE_PASS+1))
}

# ===========================================================================
# PHASE 4 — Power-user CLI toolkit
# ===========================================================================

# (9) Modern CLI tools. ripgrep, fd, bat, eza, fzf are objectively faster
# / nicer than grep/find/cat/ls. btop = beautiful resource monitor;
# tmux = session multiplexer; neovim = the modern vim default.
phase4_modern_cli() {
    log_step "9/20  Modern CLI tools (ripgrep, fd, bat, eza, fzf, btop, tmux, ...)"
    dnf_install_missing \
        ripgrep fd-find bat eza fzf \
        jq yq \
        htop btop tmux neovim tree ncdu zsh \
        the_silver_searcher moreutils \
        zip unzip xz p7zip p7zip-plugins \
        tldr
    log_ok "Modern CLI toolkit installed."
}

# (10) Development toolchain. dnf5 uses 'dnf group install' (with space).
phase4_dev_toolchain() {
    log_step "10/20  Development toolchain (@development-tools, git, gh, kernel-devel)"

    # F44 dnf5: legacy 'groupinstall' is gone — use 'group install'.
    dnf group install -y --skip-unavailable "Development Tools" "Development Libraries" 2>/dev/null \
        || dnf group install -y --skip-unavailable development-tools 2>/dev/null \
        || log_warn "Could not install Development Tools group."

    dnf_install_missing \
        git git-lfs gh \
        gcc gcc-c++ clang clang-tools-extra \
        make cmake ninja-build \
        kernel-headers kernel-devel \
        python3-pip python3-virtualenv python3-devel \
        nodejs npm \
        cargo rustfmt \
        ShellCheck shfmt
    log_ok "Development toolchain installed."
}

# (11) Containers — Podman is rootless by default and a drop-in for docker
# (via podman-docker shim). distrobox/toolbox give per-distro userspaces
# without leaving Fedora.
phase4_containers() {
    log_step "11/20  Container & dev-environment tooling (podman, distrobox, toolbox)"
    dnf_install_missing \
        podman podman-compose podman-docker \
        buildah skopeo \
        distrobox toolbox \
        container-selinux

    # Add the user to systemd-journal so they can read podman logs without sudo.
    if [[ "$REAL_USER" != "root" ]]; then
        if id -nG "$REAL_USER" | grep -qw systemd-journal; then
            log_skip "${REAL_USER} already in systemd-journal group."
        else
            if gpasswd -a "$REAL_USER" systemd-journal >/dev/null 2>&1; then
                log_ok "Added ${REAL_USER} to systemd-journal group."
            else
                log_warn "Could not add ${REAL_USER} to systemd-journal group."
            fi
        fi
    fi

    log_ok "Container tooling installed (podman is rootless by default)."
}

# (12) Network/sysadmin toolkit. Note: tlp is intentionally omitted; on
# Fedora 41+ tuned-ppd replaces power-profiles-daemon as the default and
# tlp would conflict with the GNOME power-profile UI.
phase4_netadmin_tools() {
    log_step "12/20  Network & sysadmin toolkit"
    dnf_install_missing \
        nmap nmap-ncat \
        tcpdump wireshark-cli \
        mtr traceroute whois \
        bind-utils \
        iotop sysstat \
        strace ltrace \
        lsof \
        net-tools iproute iputils \
        wget curl httpie \
        rsync openssh-clients \
        smartmontools nvme-cli \
        lm_sensors \
        powertop tuned tuned-ppd \
        usbutils pciutils dmidecode hwinfo \
        vim-enhanced
    log_ok "Network/sysadmin toolkit installed."
}

run_phase4() {
    phase_header 4 "Power-user CLI Toolkit"
    if ! confirm "Run Phase 4 (modern CLI + dev + containers + sysadmin tools)?" "y"; then
        PHASE_SKIP=$((PHASE_SKIP+1)); log_skip "Phase 4 skipped."; return
    fi
    phase4_modern_cli
    phase4_dev_toolchain
    phase4_containers
    phase4_netadmin_tools
    PHASE_PASS=$((PHASE_PASS+1))
}

# ===========================================================================
# PHASE 5 — Desktop quality-of-life
# ===========================================================================

# (13) GNOME Tweaks + Extension Manager + dconf-editor — the trio every
# GNOME power user wants. Extension Manager is a Flatpak (modern
# replacement for the old GNOME extensions browser plugin).
phase5_gnome_tools() {
    log_step "13/20  GNOME tools (Tweaks, Extension Manager, dconf-editor)"
    dnf_install_missing \
        gnome-tweaks \
        gnome-extensions-app \
        dconf-editor \
        gnome-shell-extension-appindicator \
        gnome-shell-extension-dash-to-dock

    if have_cmd flatpak \
    && flatpak remote-list --columns=name | grep -qx flathub; then
        if flatpak list --app --columns=application 2>/dev/null \
                | grep -qx com.mattjakeman.ExtensionManager; then
            log_skip "Extension Manager (Flatpak) already installed."
        else
            if flatpak install -y --noninteractive flathub com.mattjakeman.ExtensionManager; then
                log_ok "Extension Manager installed via Flatpak."
            else
                log_warn "Could not install Extension Manager Flatpak."
            fi
        fi
    fi
    log_ok "GNOME power-user tools installed."
}

# (14) Better default font rendering. Fedora ships with sub-pixel rendering
# disabled (legal/IP). Enabling RGB sub-pixel + slight hinting makes fonts
# dramatically sharper on most LCDs.
phase5_font_rendering() {
    log_step "14/20  Improve fontconfig defaults (sub-pixel + hinting)"
    local conf=/etc/fonts/local.conf
    if [[ -f "$conf" ]] && grep -q 'rgba.*rgb' "$conf" && grep -q 'hintslight' "$conf"; then
        log_skip "Fontconfig already tuned (${conf} has rgb + hintslight)."
    else
        backup_once "$conf"
        cat > "$conf" <<'EOF'
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "fonts.dtd">
<fontconfig>
  <!-- Sub-pixel rendering (RGB on most LCDs) + slight hinting -->
  <match target="font">
    <edit name="rgba"      mode="assign"><const>rgb</const></edit>
    <edit name="hinting"   mode="assign"><bool>true</bool></edit>
    <edit name="hintstyle" mode="assign"><const>hintslight</const></edit>
    <edit name="antialias" mode="assign"><bool>true</bool></edit>
    <edit name="lcdfilter" mode="assign"><const>lcddefault</const></edit>
  </match>
</fontconfig>
EOF
        fc-cache -f >/dev/null 2>&1 || true
        log_ok "Wrote ${conf} (RGB sub-pixel + slight hinting). Log out & back in to apply."
    fi
}

# (15) Sensible GNOME defaults via gsettings. User-scope (dconf), so we
# run them as the real user. gsettings set is inherently idempotent.
phase5_gnome_defaults() {
    log_step "15/20  Sensible GNOME defaults via gsettings (tap-to-click, battery %, ...)"
    if [[ "$REAL_USER" == "root" ]]; then
        log_skip "Running as root with no SUDO_USER — skipping per-user gsettings."
        return
    fi
    if ! have_cmd gsettings; then
        log_skip "gsettings not available — not a GNOME session."
        return
    fi

    local uid; uid="$(id -u "$REAL_USER")"
    gset() {
        sudo -u "$REAL_USER" \
            DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${uid}/bus" \
            gsettings "$@" 2>/dev/null || true
    }

    gset set org.gnome.desktop.peripherals.touchpad tap-to-click            true
    gset set org.gnome.desktop.peripherals.touchpad natural-scroll          true
    gset set org.gnome.desktop.interface             show-battery-percentage true
    gset set org.gnome.desktop.interface             clock-show-weekday      true
    gset set org.gnome.desktop.interface             clock-show-seconds      false
    gset set org.gnome.desktop.calendar              show-weekdate           true
    gset set org.gnome.mutter                        center-new-windows      true
    gset set org.gnome.mutter                        edge-tiling             true
    gset set org.gnome.shell                         remember-mount-password true
    gset set org.gnome.nautilus.preferences          show-hidden-files       false
    gset set org.gnome.nautilus.list-view            use-tree-view           true
    gset set org.gnome.desktop.privacy               remove-old-temp-files   true
    gset set org.gnome.desktop.privacy               remove-old-trash-files  true
    log_ok "GNOME defaults applied for ${REAL_USER}."
}

run_phase5() {
    phase_header 5 "Desktop Quality-of-Life"
    if ! confirm "Run Phase 5 (GNOME Tweaks + font rendering + GNOME defaults)?" "y"; then
        PHASE_SKIP=$((PHASE_SKIP+1)); log_skip "Phase 5 skipped."; return
    fi
    phase5_gnome_tools
    phase5_font_rendering
    phase5_gnome_defaults
    PHASE_PASS=$((PHASE_PASS+1))
}

# ===========================================================================
# PHASE 6 — System tuning & maintenance
# ===========================================================================

# (16) Modern IDEs (VSCode, IntelliJ) and dev tools (webpack, jest) hit
# the default inotify watch limit (8192) on big repos. 524288 is the
# canonical "no more silent file-watcher failures" value.
phase6_inotify() {
    log_step "16/20  Increase inotify watch limit (fs.inotify.max_user_watches)"
    local conf=/etc/sysctl.d/99-inotify-max.conf
    if [[ -f "$conf" ]] && grep -q '^fs.inotify.max_user_watches=524288' "$conf"; then
        log_skip "inotify limit already configured at ${conf}."
    else
        cat > "$conf" <<'EOF'
# Raised by fedora_postinstall.sh — large repos / IDEs / file watchers.
fs.inotify.max_user_watches=524288
fs.inotify.max_user_instances=1024
fs.inotify.max_queued_events=32768
EOF
        sysctl --system >/dev/null 2>&1 || true
        log_ok "inotify limits raised (max_user_watches=524288)."
    fi
}

# (17) Cap journal size. Default is 10% of /var (= 100GB on a 1TB SSD of
# logs nobody reads). 500M is plenty for debugging the recent past.
phase6_journal_cap() {
    log_step "17/20  Cap systemd journal size (SystemMaxUse=500M)"
    local conf=/etc/systemd/journald.conf.d/00-size-cap.conf
    install -d /etc/systemd/journald.conf.d
    if [[ -f "$conf" ]] && grep -q '^SystemMaxUse=500M' "$conf"; then
        log_skip "Journal size cap already configured."
    else
        cat > "$conf" <<'EOF'
# Set by fedora_postinstall.sh — keep journal disk usage bounded.
[Journal]
SystemMaxUse=500M
SystemKeepFree=1G
SystemMaxFileSize=50M
MaxRetentionSec=1month
EOF
        systemctl restart systemd-journald 2>/dev/null || true
        log_ok "Journal capped at 500M (max retention 1 month)."
    fi
}

# (18) Weekly TRIM for SSDs. Fedora ships fstrim.timer disabled.
phase6_fstrim() {
    log_step "18/20  Enable weekly SSD TRIM (fstrim.timer)"
    if systemctl is-enabled fstrim.timer >/dev/null 2>&1 \
    && systemctl is-active  fstrim.timer >/dev/null 2>&1; then
        log_skip "fstrim.timer already enabled and active."
    else
        if systemctl enable --now fstrim.timer 2>/dev/null; then
            log_ok "fstrim.timer enabled (runs weekly)."
        else
            log_warn "Could not enable fstrim.timer."
        fi
    fi
}

# (19) Faster boot. NetworkManager-wait-online.service often sits 30+
# seconds at boot waiting for network — pointless for a workstation.
# GRUB timeout 2s; rescue menu still reachable by holding Shift.
phase6_fast_boot() {
    log_step "19/20  Faster boot (disable wait-online; shorten GRUB timeout)"

    if systemctl is-enabled NetworkManager-wait-online.service >/dev/null 2>&1; then
        if systemctl disable NetworkManager-wait-online.service >/dev/null 2>&1; then
            log_ok "Disabled NetworkManager-wait-online.service."
        else
            log_warn "Could not disable NetworkManager-wait-online.service."
        fi
    else
        log_skip "NetworkManager-wait-online already disabled."
    fi

    local grub=/etc/default/grub
    if [[ -f "$grub" ]]; then
        backup_once "$grub"
        if grep -qE '^GRUB_TIMEOUT=2$' "$grub"; then
            log_skip "GRUB_TIMEOUT already set to 2."
        else
            if grep -qE '^GRUB_TIMEOUT=' "$grub"; then
                sed -i -E 's|^GRUB_TIMEOUT=.*|GRUB_TIMEOUT=2|' "$grub"
            else
                printf 'GRUB_TIMEOUT=2\n' >> "$grub"
            fi
            if [[ -d /boot/grub2 ]] && have_cmd grub2-mkconfig; then
                grub2-mkconfig -o /boot/grub2/grub.cfg >/dev/null 2>&1 || true
            fi
            if [[ -d /boot/efi/EFI/fedora ]] && have_cmd grub2-mkconfig; then
                grub2-mkconfig -o /boot/efi/EFI/fedora/grub.cfg >/dev/null 2>&1 || true
            fi
            log_ok "GRUB timeout set to 2 seconds."
        fi
    fi
}

# (20) Final cleanup. autoremove drops orphans; clean all reclaims metadata.
phase6_cleanup() {
    log_step "20/20  Cleanup (dnf autoremove + dnf clean all)"
    dnf autoremove -y || log_warn "dnf autoremove had issues."
    dnf clean all     || log_warn "dnf clean all had issues."
    log_ok "System cleaned up."
}

run_phase6() {
    phase_header 6 "System Tuning & Maintenance"
    if ! confirm "Run Phase 6 (inotify + journal cap + TRIM + fast boot + cleanup)?" "y"; then
        PHASE_SKIP=$((PHASE_SKIP+1)); log_skip "Phase 6 skipped."; return
    fi
    phase6_inotify
    phase6_journal_cap
    phase6_fstrim
    phase6_fast_boot
    phase6_cleanup
    PHASE_PASS=$((PHASE_PASS+1))
}

# ===========================================================================
# Final summary
# ===========================================================================

print_summary() {
    printf '\n%s%s' "$C_BOLD" "$C_MAGENTA"
    printf '╔══════════════════════════════════════════════════════════╗\n'
    printf '║                     FINAL SUMMARY                        ║\n'
    printf '╚══════════════════════════════════════════════════════════╝%s\n' "$C_RESET"
    printf '  %sPhases completed :%s %d\n' "$C_GREEN"  "$C_RESET" "$PHASE_PASS"
    printf '  %sPhases skipped   :%s %d\n' "$C_YELLOW" "$C_RESET" "$PHASE_SKIP"
    printf '  %sPhases failed    :%s %d\n' "$C_RED"    "$C_RESET" "$PHASE_FAIL"
    printf '\n%s%sNext steps:%s\n' "$C_BOLD" "$C_CYAN" "$C_RESET"
    cat <<EOF
    - Reboot to pick up new kernel, microcode, GRUB timeout, journal config.
    - Run 'sudo fwupdmgr update' if firmware updates were listed.
    - Run 'vainfo' to verify hardware video acceleration is active.
    - Open GNOME Tweaks / Extension Manager to customize the desktop.
    - Run 'sudo sensors-detect --auto' once if you want temperature monitoring.
EOF
    printf '\n%s%sFedora post-install complete.%s\n\n' "$C_BOLD" "$C_GREEN" "$C_RESET"
}

# ===========================================================================
# main
# ===========================================================================

main() {
    require_root
    require_fedora
    print_banner

    run_phase1
    run_phase2
    run_phase3
    run_phase4
    run_phase5
    run_phase6

    print_summary
}

main "$@"
