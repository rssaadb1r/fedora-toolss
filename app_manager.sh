#!/usr/bin/env bash
# =============================================================================
#  app_manager.sh — User-Application Manager for Fedora Workstation
#
#  PURPOSE
#    Inventory and manage every user-installed application on the system,
#    deliberately *excluding* base OS packages and dnf groups. It collects
#    apps from every source a desktop user actually installs from, presents
#    a unified human-readable view (install date, disk size, permissions,
#    config locations), and provides interactive actions to uninstall,
#    reinstall, edit Flatpak sandbox permissions, and reset per-app config.
#
#  COVERED SOURCES
#    1. dnf-user          (`dnf history userinstalled` — packages explicitly
#                         installed by the user, not pulled in as deps and
#                         not part of the base group)
#    2. flatpak-user      (apps installed via `flatpak install --user`)
#    3. flatpak-system    (apps installed via `flatpak install --system`)
#    4. appimage          (*.AppImage files in ~/Applications, ~/AppImages,
#                         ~/.local/bin, ~/bin)
#    5. pipx              (`pipx list`)
#    6. pip-user          (`pip list --user` — site-packages under ~/.local)
#    7. cargo             (binaries listed in ~/.cargo/.crates2.json)
#    8. npm-global        (npm global prefix under $HOME)
#    9. snap              (`snap list` — only if snapd is installed)
#   10. custom-bin        (executables in ~/.local/bin or ~/bin not owned by
#                         any of the package managers above)
#
#  USAGE
#    ./app_manager.sh                  # interactive menu
#    ./app_manager.sh --list           # plain table of every detected app
#    ./app_manager.sh --list <source>  # filter to one source
#    ./app_manager.sh --show <app>     # detailed view for a single app
#                                       # <app> may be a row number (e.g. 5)
#                                       # from --list, an app name, or
#                                       # SOURCE/NAME (e.g. flatpak-user/org.x)
#    ./app_manager.sh --json           # full inventory as JSON
#    ./app_manager.sh --export <file>  # write JSON inventory to <file>
#    ./app_manager.sh --no-color       # disable ANSI colors
#    ./app_manager.sh --help           # this help
#
#  ENVIRONMENT
#    BATCH_MODE=1   Skip every prompt (use defaults). Useful for cron / Ansible.
#    NO_COLOR=1     Disable ANSI color (same as --no-color).
#
#  EXIT CODES
#     0  Success
#     1  Generic error
#     2  Unsupported OS
#     3  Required tool missing
#
#  SAFETY
#    Read-only operations never modify the system. Destructive actions
#    (uninstall, reinstall, reset-config, edit permissions) always prompt
#    for confirmation when running interactively, and honor BATCH_MODE.
#    Uninstall/reinstall on system-scope sources (dnf, flatpak --system,
#    snap) require root and will re-invoke themselves under sudo when
#    needed.
# =============================================================================

set -euo pipefail

# -----------------------------------------------------------------------------
# Constants & globals
# -----------------------------------------------------------------------------

SCRIPT_NAME="$(basename "$0")"; readonly SCRIPT_NAME
readonly SCRIPT_VERSION="1.0.0"
readonly REAL_USER="${SUDO_USER:-$USER}"
REAL_HOME="$(getent passwd "$REAL_USER" 2>/dev/null | awk -F: '{print $6}')"
[[ -z "$REAL_HOME" ]] && REAL_HOME="$HOME"
readonly REAL_HOME

# Inventory cache: TSV with header
#   SOURCE \t NAME \t VERSION \t INSTALL_EPOCH \t SIZE_BYTES \t PATH \t EXTRA
# EXTRA holds source-specific data (e.g. flatpak ref, rpm release).
INVENTORY=""
INVENTORY_LOADED=0

# CLI parse results
ARG_LIST=0
ARG_LIST_FILTER=""
ARG_SHOW=""
ARG_JSON=0
ARG_EXPORT=""
ARG_NO_COLOR=0

# -----------------------------------------------------------------------------
# Colors
# -----------------------------------------------------------------------------

# Initialised to empty so any error path that fires before setup_colors()
# (e.g. invalid CLI arg) can still call log_*() under 'set -u'.
C_RESET=""; C_BOLD=""; C_DIM=""
C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_MAGENTA=""; C_CYAN=""

setup_colors() {
    # Per https://no-color.org, the presence of any non-empty NO_COLOR
    # value should disable color output — not just NO_COLOR=1. The other
    # scripts in this toolkit already use this convention, so match it
    # for consistency.
    if [[ -n "${NO_COLOR:-}" || "$ARG_NO_COLOR" == "1" || ! -t 1 ]]; then
        :  # Already empty; nothing to do.
    else
        C_RESET=$'\033[0m'
        C_BOLD=$'\033[1m'
        C_DIM=$'\033[2m'
        C_RED=$'\033[31m'
        C_GREEN=$'\033[32m'
        C_YELLOW=$'\033[33m'
        C_BLUE=$'\033[34m'
        C_MAGENTA=$'\033[35m'
        C_CYAN=$'\033[36m'
    fi
}

log_info()   { printf '%s[INFO]%s  %s\n' "$C_BLUE" "$C_RESET" "$1"; }
log_warn()   { printf '%s[WARN]%s  %s\n' "$C_YELLOW" "$C_RESET" "$1" >&2; }
log_err()    { printf '%s[ERROR]%s %s\n' "$C_RED" "$C_RESET" "$1" >&2; }
log_ok()     { printf '%s[ OK ]%s  %s\n' "$C_GREEN" "$C_RESET" "$1"; }
log_section() {
    printf '\n%s%s>> %s%s\n' "$C_BOLD" "$C_CYAN" "$1" "$C_RESET"
    printf '%s%s%s\n' "$C_DIM" "----------------------------------------------------------------" "$C_RESET"
}

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------

have_cmd() { command -v "$1" >/dev/null 2>&1; }

# Run a command as the real (non-root) user, even when the script was invoked
# under sudo. Many user-scope tools (flatpak --user, pipx, cargo) misbehave
# when called as root.
run_as_user() {
    if [[ "${EUID}" -eq 0 && "$REAL_USER" != "root" ]]; then
        runuser -u "$REAL_USER" -- "$@"
    else
        "$@"
    fi
}

# Confirm yes/no. Honors BATCH_MODE and non-TTY stdin (returns the default).
confirm() {
    local prompt="$1" default="${2:-n}" hint reply
    if [[ "${BATCH_MODE:-0}" == "1" || ! -t 0 ]]; then
        [[ "$default" == "y" ]] && return 0 || return 1
    fi
    if [[ "$default" == "y" ]]; then hint="[Y/n]"; else hint="[y/N]"; fi
    while true; do
        printf '%s%s%s %s ' "$C_BOLD" "$prompt" "$C_RESET" "$hint"
        read -r reply || return 1
        reply="${reply:-$default}"
        case "${reply,,}" in
            y|yes) return 0 ;;
            n|no)  return 1 ;;
            *)     printf '  Please answer y or n.\n' ;;
        esac
    done
}

# Convert epoch seconds -> human date "YYYY-MM-DD (X days ago)".
human_date() {
    local epoch="${1:-0}" now diff label
    if ! [[ "$epoch" =~ ^[0-9]+$ ]] || [[ "$epoch" -eq 0 ]]; then
        printf 'unknown'; return
    fi
    now="$(date +%s)"
    diff=$(( now - epoch ))
    (( diff < 0 )) && diff=0
    # Pick the largest unit and pluralise correctly (1 day vs 2 days).
    local unit n
    if   (( diff <    86400 )); then label="today"
    elif (( diff <   172800 )); then label="yesterday"
    elif (( diff <  2592000 )); then n=$(( diff /    86400 )); unit="day"
    elif (( diff < 31536000 )); then n=$(( diff /  2592000 )); unit="month"
    else                              n=$(( diff / 31536000 )); unit="year"
    fi
    if [[ -n "${unit:-}" ]]; then
        (( n == 1 )) && label="${n} ${unit} ago" || label="${n} ${unit}s ago"
    fi
    printf '%s (%s)' "$(date -d "@$epoch" '+%Y-%m-%d')" "$label"
}

# Convert raw bytes -> human-readable size (KiB/MiB/GiB).
human_size() {
    local bytes="${1:-0}"
    if ! [[ "$bytes" =~ ^[0-9]+$ ]]; then printf 'unknown'; return; fi
    if   (( bytes < 1024 ));            then printf '%s B' "$bytes"
    elif (( bytes < 1048576 ));         then printf '%.1f KiB' "$(awk -v b="$bytes" 'BEGIN{print b/1024}')"
    elif (( bytes < 1073741824 ));      then printf '%.1f MiB' "$(awk -v b="$bytes" 'BEGIN{print b/1048576}')"
    else                                     printf '%.2f GiB' "$(awk -v b="$bytes" 'BEGIN{print b/1073741824}')"
    fi
}

# Disk-usage of a directory or file in bytes (apparent size, for consistency).
du_bytes() {
    local target="$1"
    [[ -e "$target" ]] || { printf '0'; return; }
    du -sb "$target" 2>/dev/null | awk '{print $1; exit}'
}

# Original-install epoch for a path. We deliberately prefer birth time
# (`stat -c %W`) over modification time, because mtime gets reset every
# time a package is upgraded — which made the "INSTALLED" column drift
# forward on each `flatpak update` / `npm install -g` / `pipx upgrade`.
# Birth time is recorded by ext4, btrfs, xfs, zfs, etc. on Fedora; on
# filesystems that don't track it, %W returns 0 or '-', and we fall back
# to mtime. Callers should pass the most stable parent dir for the source
# (e.g. ${deploy_root}/app/<id> for flatpak, /snap/<name> for snap), not
# the deploy/active symlink that flatpak rewrites on each update.
file_install_epoch() {
    local target="$1"
    [[ -e "$target" ]] || { printf '0'; return; }
    local btime
    btime="$(stat -c '%W' "$target" 2>/dev/null || echo 0)"
    if [[ "$btime" =~ ^[0-9]+$ ]] && (( btime > 0 )); then
        printf '%s' "$btime"
        return 0
    fi
    stat -c '%Y' "$target" 2>/dev/null || printf '0'
}

# -----------------------------------------------------------------------------
# Pre-flight
# -----------------------------------------------------------------------------

require_fedora_like() {
    [[ -r /etc/os-release ]] || { log_err "/etc/os-release missing"; exit 2; }
    # shellcheck disable=SC1091
    . /etc/os-release
    case "${ID:-} ${ID_LIKE:-}" in
        *fedora*|*rhel*|*centos*) : ;;
        *) log_warn "Not a Fedora-like OS (${PRETTY_NAME:-unknown}); some sources may not apply." ;;
    esac
}

print_banner() {
    printf '%s%s' "$C_BOLD" "$C_MAGENTA"
    cat <<'BANNER'
============================================================
   App Manager — User-Installed Software for Fedora
============================================================
BANNER
    printf '%s' "$C_RESET"
    printf '  Script  : %s v%s\n'        "$SCRIPT_NAME" "$SCRIPT_VERSION"
    printf '  User    : %s (HOME=%s)\n'  "$REAL_USER" "$REAL_HOME"
    if [[ -r /etc/os-release ]]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        printf '  OS      : %s\n' "${PRETTY_NAME:-Linux}"
    fi
    printf '  Date    : %s\n\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"
}

# =============================================================================
# Source detectors
#   Each function emits zero or more TSV records:
#       SOURCE \t NAME \t VERSION \t INSTALL_EPOCH \t SIZE_BYTES \t PATH \t EXTRA
#   on stdout. NAME must be unique within a source.
# =============================================================================

# ---- 1) dnf-user --------------------------------------------------------------
detect_dnf_user() {
    have_cmd dnf || return 0
    have_cmd rpm || return 0

    # Get the list of user-installed packages. The output format differs
    # between dnf4 and dnf5; both print one package per line in the
    # body, with non-package header / footer lines we must skip.
    local raw
    raw="$(dnf history userinstalled 2>/dev/null || true)"
    [[ -z "$raw" ]] && return 0

    # Build a single rpm query covering all candidate names so we issue
    # one fork instead of N — much faster on systems with hundreds of
    # user packages.
    local -a names=()
    local line
    while IFS= read -r line; do
        # Skip blank, banner, and comment lines.
        [[ -z "$line" ]] && continue
        [[ "$line" =~ ^Packages\ installed\ by\ user ]] && continue
        [[ "$line" =~ ^[A-Za-z\ ]+:[[:space:]]*$ ]] && continue
        # Take the first whitespace-delimited token; dnf may emit either
        # 'name' or 'name.arch' or full NEVRA depending on version.
        local tok
        tok="$(awk '{print $1; exit}' <<<"$line")"
        [[ -z "$tok" ]] && continue
        names+=("$tok")
    done <<<"$raw"
    [[ "${#names[@]}" -eq 0 ]] && return 0

    # rpm -q --qf prints one record per matched package; missing names
    # generate a single 'package X is not installed' line on stderr we
    # just discard.
    local rpm_out
    rpm_out="$(rpm -q --qf '%{NAME}\t%{VERSION}-%{RELEASE}\t%{INSTALLTIME}\t%{SIZE}\t%{ARCH}\n' \
               "${names[@]}" 2>/dev/null || true)"

    # Drop the "%{NAME} is not installed" rows rpm emits when a token
    # didn't resolve (dnf-history can list packages that have since
    # been removed).
    local name ver epoch size arch
    while IFS=$'\t' read -r name ver epoch size arch; do
        [[ -z "$name" ]] && continue
        [[ "$name" == *"is not installed"* ]] && continue
        printf 'dnf-user\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$name" "$ver" "${epoch:-0}" "${size:-0}" "" "${arch:-noarch}"
    done <<<"$rpm_out"
}

# ---- 2/3) flatpak (user + system) --------------------------------------------
detect_flatpak() {
    have_cmd flatpak || return 0

    local scope src_label deploy_root
    for scope in user system; do
        src_label="flatpak-${scope}"
        if [[ "$scope" == "user" ]]; then
            deploy_root="${REAL_HOME}/.local/share/flatpak"
        else
            deploy_root="/var/lib/flatpak"
        fi

        # `flatpak list --app` prints app records; --columns gives a
        # stable machine-friendly format. We use --${scope} to scope
        # the listing precisely.
        local raw
        raw="$(run_as_user flatpak list --app --"$scope" \
                  --columns=application,version,branch,arch,installation 2>/dev/null || true)"
        [[ -z "$raw" ]] && continue

        local app_id ver branch arch epoch size deploy
        while IFS=$'\t' read -r app_id ver branch arch _inst; do
            [[ -z "$app_id" ]] && continue
            # Some installations show '-' for empty version; normalise.
            [[ "$ver" == "-" ]] && ver=""
            [[ "$branch" == "-" ]] && branch=""

            deploy="${deploy_root}/app/${app_id}/${arch}/${branch}/active"
            # Use the *parent* app dir's birth time for the install date —
            # flatpak rewrites the active symlink (and adds new commit
            # subdirs) on every update, so the active symlink's mtime
            # would drift forward each time. The .../<app_id>/ dir itself
            # is created on first install and persists.
            epoch="$(file_install_epoch "${deploy_root}/app/${app_id}")"
            size="$(du_bytes "${deploy_root}/app/${app_id}")"

            # EXTRA = "ref|branch|arch" so action handlers can reconstruct
            # the full flatpak ref (app/<id>/<arch>/<branch>).
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                "$src_label" "$app_id" "${ver:-?}" "$epoch" "$size" \
                "$deploy" "${app_id}|${branch}|${arch}"
        done <<<"$raw"
    done
}

# ---- 4) AppImage --------------------------------------------------------------
detect_appimage() {
    local d
    local -a roots=(
        "${REAL_HOME}/Applications"
        "${REAL_HOME}/AppImages"
        "${REAL_HOME}/.local/bin"
        "${REAL_HOME}/bin"
    )
    for d in "${roots[@]}"; do
        [[ -d "$d" ]] || continue
        # *.AppImage (case-insensitive) at top level of each root.
        local f
        while IFS= read -r -d '' f; do
            local name epoch size
            name="$(basename "$f")"
            # AppImages are usually overwritten on update, but birth time
            # of the inode (where the FS supports it) survives a `mv -f`
            # download, so prefer it over mtime.
            epoch="$(file_install_epoch "$f")"
            size="$(du_bytes "$f")"
            printf 'appimage\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                "$name" "?" "$epoch" "$size" "$f" ""
        done < <(find "$d" -maxdepth 1 -type f \( -iname '*.AppImage' -o -iname '*.appimage' \) -print0 2>/dev/null)
    done
}

# ---- 5) pipx ------------------------------------------------------------------
detect_pipx() {
    have_cmd pipx || return 0
    local raw venv_root
    venv_root="${REAL_HOME}/.local/share/pipx/venvs"
    [[ -d "$venv_root" ]] || venv_root="${REAL_HOME}/.local/pipx/venvs"
    [[ -d "$venv_root" ]] || return 0

    raw="$(run_as_user pipx list --short 2>/dev/null || true)"
    [[ -z "$raw" ]] && return 0

    # Output format: "pkg-name version" per line.
    local name ver epoch size venv
    while IFS=' ' read -r name ver _; do
        [[ -z "$name" ]] && continue
        venv="${venv_root}/${name}"
        if [[ -d "$venv" ]]; then
            # Birth time of the venv dir = original `pipx install`. mtime
            # would shift on every `pipx upgrade`/`inject`.
            epoch="$(file_install_epoch "$venv")"
            size="$(du_bytes "$venv")"
        else
            epoch=0; size=0
        fi
        printf 'pipx\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$name" "${ver:-?}" "$epoch" "$size" "$venv" ""
    done <<<"$raw"
}

# ---- 6) pip --user ------------------------------------------------------------
detect_pip_user() {
    have_cmd python3 || return 0
    # Use python3 -m pip rather than the 'pip' binary because pip is
    # often installed *as* a pip-user package itself — invoking the
    # module form sidesteps shebang ambiguity.
    local raw site
    site="${REAL_HOME}/.local/lib"
    [[ -d "$site" ]] || return 0

    raw="$(run_as_user python3 -m pip list --user --format=freeze 2>/dev/null || true)"
    [[ -z "$raw" ]] && return 0

    local line name ver dist epoch size py
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        name="${line%%==*}"
        ver="${line#*==}"
        # Locate the *.dist-info directory across any python version.
        dist=""
        for py in "$site"/python*/site-packages; do
            [[ -d "$py" ]] || continue
            local cand
            cand="$(find "$py" -maxdepth 1 -type d -iname "${name//-/_}-${ver}.dist-info" -print -quit 2>/dev/null)"
            [[ -z "$cand" ]] && \
                cand="$(find "$py" -maxdepth 1 -type d -iname "${name}-${ver}.dist-info" -print -quit 2>/dev/null)"
            [[ -n "$cand" ]] && { dist="$cand"; break; }
        done
        if [[ -n "$dist" ]]; then
            # pip recreates dist-info on every upgrade, so birth time
            # tracks last upgrade not first install. Best-effort: still
            # prefer it over mtime since the directory's inode at least
            # corresponds to *this* version's install moment.
            epoch="$(file_install_epoch "$dist")"
            size="$(du_bytes "$(dirname "$dist")/${name//-/_}")"
            [[ "$size" -eq 0 ]] && size="$(du_bytes "$(dirname "$dist")/${name}")"
        else
            epoch=0; size=0
        fi
        printf 'pip-user\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$name" "$ver" "$epoch" "${size:-0}" "${dist:-}" ""
    done <<<"$raw"
}

# ---- 7) Cargo -----------------------------------------------------------------
detect_cargo() {
    local crates="${REAL_HOME}/.cargo/.crates2.json"
    [[ -r "$crates" ]] || return 0
    have_cmd python3 || { log_warn "python3 missing; cargo crates parsed minimally."; }

    if have_cmd python3; then
        # Parse crates2.json with python; one TSV record per crate.
        run_as_user python3 - "$crates" "${REAL_HOME}/.cargo/bin" <<'PY'
import json, os, sys, time
crates_path, bin_dir = sys.argv[1], sys.argv[2]
try:
    with open(crates_path, "r", encoding="utf-8") as f:
        data = json.load(f)
except Exception:
    sys.exit(0)
installs = data.get("installs", {}) if isinstance(data, dict) else {}
for spec, info in installs.items():
    # spec like: "ripgrep 14.1.0 (registry+...)" — name is first token.
    name = spec.split()[0] if spec else ""
    ver  = spec.split()[1] if len(spec.split()) > 1 else "?"
    bins = info.get("bins") or [name]
    epoch = 0
    size  = 0
    for b in bins:
        p = os.path.join(bin_dir, b)
        if os.path.exists(p):
            try:
                st = os.stat(p)
                # Prefer st_birthtime where the platform/FS records it,
                # since `cargo install --force` rewrites the binary
                # (resetting mtime). Linux exposes it as st_birthtime
                # only on Python 3.12+; older interpreters fall back to
                # mtime. (We could shell out to `stat -c %W`, but that
                # adds an exec per crate.)
                bt = getattr(st, "st_birthtime", None)
                t  = int(bt) if bt and bt > 0 else int(st.st_mtime)
                epoch = max(epoch, t)
                size += st.st_size
            except OSError:
                pass
    extra = ",".join(bins)
    print(f"cargo\t{name}\t{ver}\t{epoch}\t{size}\t{bin_dir}\t{extra}")
PY
    else
        # Fallback: just enumerate ~/.cargo/bin executables.
        local f
        for f in "${REAL_HOME}/.cargo/bin"/*; do
            [[ -x "$f" && -f "$f" ]] || continue
            printf 'cargo\t%s\t?\t%s\t%s\t%s\t%s\n' \
                "$(basename "$f")" \
                "$(file_install_epoch "$f")" \
                "$(du_bytes "$f")" \
                "$f" ""
        done
    fi
}

# ---- 8) NPM global (per-user prefix) -----------------------------------------
detect_npm_global() {
    have_cmd npm || return 0
    local prefix
    prefix="$(run_as_user npm config get prefix 2>/dev/null || true)"
    [[ -z "$prefix" || "$prefix" == "undefined" ]] && return 0

    # Skip if the global prefix lives outside $HOME — those packages are
    # system-wide (root-owned) and not "user-installed" in the sense of
    # this script.
    case "$prefix" in
        "$REAL_HOME"/*) : ;;
        *) return 0 ;;
    esac

    local mods="${prefix}/lib/node_modules"
    [[ -d "$mods" ]] || return 0

    local d name ver pkgjson epoch size
    for d in "$mods"/*; do
        [[ -d "$d" ]] || continue
        name="$(basename "$d")"
        # Skip npm itself if installed there.
        [[ "$name" == ".bin" || "$name" == ".staging" ]] && continue
        pkgjson="$d/package.json"
        if [[ -r "$pkgjson" ]] && have_cmd python3; then
            ver="$(run_as_user python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('version','?'))" "$pkgjson" 2>/dev/null || echo '?')"
        else
            ver='?'
        fi
        # Birth time of the package dir = original `npm install -g`.
        # `npm update -g <pkg>` updates files in place but doesn't
        # recreate the directory, so birth time stays accurate.
        epoch="$(file_install_epoch "$d")"
        size="$(du_bytes "$d")"
        printf 'npm-global\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$name" "$ver" "$epoch" "$size" "$d" ""
    done
}

# ---- 9) Snap ------------------------------------------------------------------
detect_snap() {
    have_cmd snap || return 0
    # If snapd isn't running, `snap list` errors; suppress quietly.
    local raw
    raw="$(snap list --color=never 2>/dev/null || true)"
    [[ -z "$raw" ]] && return 0

    # Header: Name  Version  Rev  Tracking  Publisher  Notes
    local name ver rev _track _pub _notes epoch size
    local first=1
    while read -r name ver rev _track _pub _notes; do
        if (( first == 1 )); then first=0; continue; fi
        [[ -z "$name" ]] && continue
        local snap_dir="/snap/${name}/current"
        if [[ -e "$snap_dir" ]]; then
            # /snap/<name>/current is a symlink that gets repointed on
            # `snap refresh`. Use birth time of the parent /snap/<name>
            # directory, which persists across revisions.
            epoch="$(file_install_epoch "/snap/${name}")"
            size="$(du_bytes "/snap/${name}")"
        else
            epoch=0; size=0
        fi
        printf 'snap\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$name" "$ver" "$epoch" "$size" "$snap_dir" "rev=$rev"
    done <<<"$raw"
}

# ---- 10) Custom binaries (anything in ~/.local/bin / ~/bin not owned above) --
#
# The dedup logic must handle two non-symlink cases that an earlier
# implementation got wrong:
#
#   1. pip-user installs regular (non-symlink) script wrappers directly into
#      ~/.local/bin, so a "[[ -L "$f" ]]"-only check leaves pip-installed
#      console scripts looking like custom binaries.
#   2. npm-global, when its prefix is under $HOME, creates symlinks in
#      ~/.local/bin pointing at <prefix>/lib/node_modules/<pkg>/...; that
#      target path was missing from the original `known` set.
#
# Fix: in addition to the known-prefix symlink check, build a set of
# *binary basenames* already claimed by earlier detectors (pip-user, pipx,
# cargo, npm-global) from the rows collected so far, and skip any
# basename that appears in it. This works regardless of whether the entry
# is a symlink or a regular file. Detector argument $1 is the
# already-collected inventory (TSV) used to seed that set.
detect_custom_bin() {
    local prior_rows="${1:-}"

    # Symlink-target prefixes we already account for elsewhere.
    local npm_prefix=""
    if have_cmd npm; then
        npm_prefix="$(run_as_user npm config get prefix 2>/dev/null || true)"
        [[ "$npm_prefix" == "undefined" ]] && npm_prefix=""
    fi
    local known
    known="$(printf '%s\n' \
        "${REAL_HOME}/.cargo/bin" \
        "${REAL_HOME}/.local/share/pipx" \
        "${REAL_HOME}/.local/pipx" \
        "${REAL_HOME}/Applications" \
        "${REAL_HOME}/AppImages" \
        "${REAL_HOME}/.local/lib" \
        "${npm_prefix:+$npm_prefix/lib/node_modules}" \
        "${npm_prefix:+$npm_prefix/bin}")"

    # Basenames already claimed by package-manager detectors. NPM packages
    # may install scripts whose name differs from the package name — for
    # those we still rely on the symlink-target check, which now includes
    # the npm lib path, so this set focuses on pip-user / pipx / cargo
    # where script name == package name in the common case.
    local claimed_names=""
    if [[ -n "$prior_rows" ]]; then
        claimed_names="$(awk -F'\t' '
            $1 == "pip-user" || $1 == "pipx" || $1 == "cargo" || $1 == "npm-global" { print $2 }
        ' <<<"$prior_rows")"
    fi

    local d f name epoch size
    for d in "${REAL_HOME}/.local/bin" "${REAL_HOME}/bin"; do
        [[ -d "$d" ]] || continue
        for f in "$d"/*; do
            [[ -x "$f" && -f "$f" ]] || continue
            name="$(basename "$f")"

            # 1) Skip if basename was already emitted by another detector.
            if [[ -n "$claimed_names" ]] && \
                grep -qxF "$name" <<<"$claimed_names"; then
                continue
            fi

            # 2) Skip via known-prefix check on the resolved symlink target.
            local target=""
            [[ -L "$f" ]] && target="$(readlink -f "$f" 2>/dev/null || true)"
            local skip=0 prefix
            while IFS= read -r prefix; do
                [[ -z "$prefix" ]] && continue
                [[ -n "$target" && "$target" == "$prefix"/* ]] && { skip=1; break; }
            done <<<"$known"
            (( skip == 1 )) && continue

            # 3) Skip *.AppImage (already listed by detect_appimage).
            case "$f" in
                *.AppImage|*.appimage) continue ;;
            esac

            epoch="$(file_install_epoch "$f")"
            size="$(du_bytes "$f")"
            printf 'custom-bin\t%s\t?\t%s\t%s\t%s\t%s\n' \
                "$name" "$epoch" "$size" "$f" ""
        done
    done
}

# =============================================================================
# Inventory aggregation
# =============================================================================

build_inventory() {
    (( INVENTORY_LOADED == 1 )) && return 0
    # Run the package-manager detectors first, then feed their output into
    # detect_custom_bin so it can deduplicate by claimed basename (this is
    # what catches non-symlink pip-user wrappers and npm-global packages
    # whose lib path isn't in the static known-prefix set).
    local prior
    prior="$( {
        detect_dnf_user
        detect_flatpak
        detect_appimage
        detect_pipx
        detect_pip_user
        detect_cargo
        detect_npm_global
        detect_snap
    } 2>/dev/null )"
    local custom
    custom="$(detect_custom_bin "$prior" 2>/dev/null)"
    local raw
    if [[ -n "$prior" && -n "$custom" ]]; then
        raw="${prior}"$'\n'"${custom}"
    else
        raw="${prior}${custom}"
    fi
    # Sort by disk size descending so the biggest apps surface first in
    # the table — and the row numbers users see in `--list` / option 1
    # always start at #1 = "the largest thing on disk". Empty/whitespace
    # rows are stripped first so they don't end up at the top after sort.
    if [[ -n "${raw//[[:space:]]/}" ]]; then
        INVENTORY="$(awk -F'\t' '$1 != ""' <<<"$raw" | sort -t$'\t' -k5,5 -nr)"
    else
        INVENTORY=""
    fi
    INVENTORY_LOADED=1
}

# Return one TSV record matching the given source/name (first hit) on stdout.
inventory_lookup() {
    local needle="$1"
    [[ -z "$needle" ]] && return 1
    awk -F'\t' -v n="$needle" '
        $1 == n || $2 == n || ($1 "/" $2) == n { print; exit }
    ' <<<"$INVENTORY"
}

# Return *all* TSV records whose source matches $1 ("" for all).
inventory_filter() {
    local src="$1"
    if [[ -z "$src" ]]; then
        printf '%s\n' "$INVENTORY"
    else
        awk -F'\t' -v s="$src" '$1 == s' <<<"$INVENTORY"
    fi
}

# =============================================================================
# Renderers
# =============================================================================

render_table() {
    local filter="${1:-}"
    # $2 = "no-summary" suppresses the "By source" totals block. The picker
    # (prompt_pick_app) uses this — those totals are useful when the user
    # is reviewing the inventory, but pure noise when they're about to type
    # a row number to select one app.
    local mode="${2:-}"
    local rows
    rows="$(inventory_filter "$filter")"
    if [[ -z "${rows//[[:space:]]/}" ]]; then
        local suffix=""
        [[ -n "$filter" ]] && suffix=" for source \"$filter\""
        log_info "No applications found${suffix}."
        return 0
    fi
    # Header — #-column lets users pick by index in interactive flows
    # (prompt_pick_app accepts a bare number or source/name).
    printf '%s%4s  %-14s  %-32s  %-14s  %-22s  %-10s%s\n' \
        "$C_BOLD" "#" "SOURCE" "NAME" "VERSION" "INSTALLED" "SIZE" "$C_RESET"
    printf '%s%s%s\n' "$C_DIM" "----------------------------------------------------------------------------------------------------" "$C_RESET"
    # Body
    local idx=0
    local source name version epoch size _path _extra
    while IFS=$'\t' read -r source name version epoch size _path _extra; do
        [[ -z "$source" ]] && continue
        idx=$(( idx + 1 ))
        # Truncate name/version for column width.
        local n="$name" v="$version"
        (( ${#n} > 32 )) && n="${n:0:29}..."
        (( ${#v} > 14 )) && v="${v:0:11}..."
        printf '%4d  %-14s  %-32s  %-14s  %-22s  %-10s\n' \
            "$idx" "$source" "$n" "$v" "$(human_date "$epoch")" "$(human_size "$size")"
    done <<<"$rows"
    [[ "$mode" == "no-summary" ]] && return 0
    printf '\n'
    # Summary by source
    printf '%sBy source:%s\n' "$C_BOLD" "$C_RESET"
    awk -F'\t' '
        $1 != "" { c[$1]++; s[$1]+=$5 }
        END { for (k in c) printf "  %-14s  %4d apps   %12.2f MiB\n", k, c[k], s[k]/1048576 }
    ' <<<"$rows" | sort
}

# JSON inventory (full, no truncation).
render_json() {
    local rows
    rows="$INVENTORY"
    if [[ -z "${rows//[[:space:]]/}" ]]; then
        printf '[]\n'; return
    fi
    # Use python3 for safe escaping; fall back to awk-emulated JSON if absent.
    if have_cmd python3; then
        # Pipe rows on stdin; the python script reads them line by line.
        printf '%s\n' "$rows" | python3 -c '
import json, sys
out = []
for line in sys.stdin:
    line = line.rstrip("\n")
    if not line:
        continue
    parts = line.split("\t")
    while len(parts) < 7:
        parts.append("")
    src, name, ver, epoch, size, path, extra = parts[:7]
    try:    epoch_i = int(epoch)
    except Exception: epoch_i = 0
    try:    size_i  = int(size)
    except Exception: size_i  = 0
    out.append({
        "source": src, "name": name, "version": ver,
        "install_epoch": epoch_i, "size_bytes": size_i,
        "path": path, "extra": extra,
    })
print(json.dumps(out, indent=2, ensure_ascii=False))
'
    else
        # Minimal JSON without escaping niceties.
        printf '[\n'
        local first=1
        local source name version epoch size path extra
        while IFS=$'\t' read -r source name version epoch size path extra; do
            [[ -z "$source" ]] && continue
            (( first == 0 )) && printf ',\n'
            first=0
            printf '  {"source":"%s","name":"%s","version":"%s","install_epoch":%s,"size_bytes":%s,"path":"%s","extra":"%s"}' \
                "$source" "$name" "$version" "${epoch:-0}" "${size:-0}" "$path" "$extra"
        done <<<"$rows"
        printf '\n]\n'
    fi
}

# =============================================================================
# Permissions parsers
# =============================================================================

# Parse `flatpak info --show-permissions <ref>` output and emit a
# human-readable description, one bullet per significant permission.
flatpak_perms_human() {
    local app_id="$1" scope="${2:-user}"
    local raw
    raw="$(run_as_user flatpak info --show-permissions --"$scope" "$app_id" 2>/dev/null || true)"
    [[ -z "$raw" ]] && { printf '  (no permissions reported)\n'; return; }

    # Walk the INI-style sections and pretty-print each meaningful key.
    local section="" key val
    while IFS= read -r line; do
        if [[ "$line" =~ ^\[(.+)\]$ ]]; then
            section="${BASH_REMATCH[1]:-}"
            continue
        fi
        # Include '.' in the key character class so D-Bus well-known
        # names (e.g. org.freedesktop.Notifications=talk under
        # [Session Bus Policy]) are captured. Without it the entire
        # Session/System Bus Policy sections were silently dropped, and
        # the case branches below for those sections never fired.
        [[ "$line" =~ ^([A-Za-z0-9._-]+)=(.*)$ ]] || continue
        key="${BASH_REMATCH[1]:-}"
        val="${BASH_REMATCH[2]:-}"
        [[ -z "$val" ]] && continue
        case "$section/$key" in
            "Context/shared")
                printf '  %s•%s shared namespaces: %s\n' "$C_CYAN" "$C_RESET" "$val" ;;
            "Context/sockets")
                local s; for s in ${val//;/ }; do
                    case "$s" in
                        x11)            printf '  %s•%s X11 display\n' "$C_YELLOW" "$C_RESET" ;;
                        fallback-x11)   printf '  %s•%s X11 fallback (only if no Wayland)\n' "$C_CYAN" "$C_RESET" ;;
                        wayland)        printf '  %s•%s Wayland display\n' "$C_CYAN" "$C_RESET" ;;
                        pulseaudio)     printf '  %s•%s PulseAudio (audio)\n' "$C_CYAN" "$C_RESET" ;;
                        session-bus)    printf '  %s•%s Session D-Bus (UNRESTRICTED)\n' "$C_RED"    "$C_RESET" ;;
                        system-bus)     printf '  %s•%s System D-Bus (UNRESTRICTED)\n'  "$C_RED"    "$C_RESET" ;;
                        ssh-auth)       printf '  %s•%s SSH agent\n'                     "$C_YELLOW" "$C_RESET" ;;
                        cups)           printf '  %s•%s Printing (CUPS)\n'               "$C_CYAN"   "$C_RESET" ;;
                        gpg-agent)      printf '  %s•%s GPG agent\n'                     "$C_YELLOW" "$C_RESET" ;;
                        pcsc)           printf '  %s•%s Smartcards (PCSC)\n'             "$C_CYAN"   "$C_RESET" ;;
                        *)              printf '  %s•%s socket: %s\n'                    "$C_CYAN"   "$C_RESET" "$s" ;;
                    esac
                done ;;
            "Context/devices")
                local d; for d in ${val//;/ }; do
                    case "$d" in
                        all)            printf '  %s•%s ALL DEVICES (USB, webcam, etc.)\n' "$C_RED"    "$C_RESET" ;;
                        dri)            printf '  %s•%s GPU acceleration\n'                "$C_CYAN"   "$C_RESET" ;;
                        kvm)            printf '  %s•%s KVM (hardware virtualisation)\n'   "$C_YELLOW" "$C_RESET" ;;
                        shm)            printf '  %s•%s Shared memory\n'                   "$C_CYAN"   "$C_RESET" ;;
                        input)          printf '  %s•%s Input devices (keyboard, mouse)\n' "$C_YELLOW" "$C_RESET" ;;
                        usb)            printf '  %s•%s USB devices\n'                     "$C_YELLOW" "$C_RESET" ;;
                        *)              printf '  %s•%s device: %s\n'                      "$C_CYAN"   "$C_RESET" "$d" ;;
                    esac
                done ;;
            "Context/features")
                local fe; for fe in ${val//;/ }; do
                    case "$fe" in
                        bluetooth)      printf '  %s•%s Bluetooth\n'                "$C_YELLOW" "$C_RESET" ;;
                        devel)          printf '  %s•%s Developer syscalls (ptrace, perf)\n' "$C_RED" "$C_RESET" ;;
                        multiarch)      printf '  %s•%s Multiarch (run 32-bit on 64-bit)\n'  "$C_CYAN" "$C_RESET" ;;
                        per-app-dev-shm) printf '  %s•%s Per-app /dev/shm\n'          "$C_CYAN"   "$C_RESET" ;;
                        canbus)         printf '  %s•%s CAN bus\n'                   "$C_CYAN"   "$C_RESET" ;;
                        *)              printf '  %s•%s feature: %s\n'               "$C_CYAN"   "$C_RESET" "$fe" ;;
                    esac
                done ;;
            "Context/filesystems")
                local fs; for fs in ${val//;/ }; do
                    case "$fs" in
                        host)           printf '  %s•%s ENTIRE HOST FILESYSTEM (read+write)\n' "$C_RED" "$C_RESET" ;;
                        host-os)        printf '  %s•%s Host /usr,/etc (read+write)\n'   "$C_RED"    "$C_RESET" ;;
                        host-etc)       printf '  %s•%s Host /etc (read+write)\n'         "$C_RED"    "$C_RESET" ;;
                        home)           printf '  %s•%s User HOME directory (read+write)\n' "$C_YELLOW" "$C_RESET" ;;
                        home:ro)        printf '  %s•%s User HOME directory (read-only)\n'  "$C_CYAN"   "$C_RESET" ;;
                        xdg-*)          printf '  %s•%s %s\n'                            "$C_CYAN" "$C_RESET" "$fs" ;;
                        *:ro)           printf '  %s•%s %s (read-only)\n'                "$C_CYAN" "$C_RESET" "${fs%:ro}" ;;
                        *)              printf '  %s•%s filesystem: %s\n'                "$C_YELLOW" "$C_RESET" "$fs" ;;
                    esac
                done ;;
            "Session Bus Policy/"*) [[ "$val" == "talk" || "$val" == "own" ]] && \
                                     printf '  %s•%s D-Bus %s name on session bus: %s\n' "$C_CYAN" "$C_RESET" "$val" "${key}" ;;
            "System Bus Policy/"*)  [[ "$val" == "talk" || "$val" == "own" ]] && \
                                     printf '  %s•%s D-Bus %s name on SYSTEM bus: %s\n' "$C_YELLOW" "$C_RESET" "$val" "${key}" ;;
            "Environment/"*)        printf '  %s•%s env: %s=%s\n' "$C_DIM" "$C_RESET" "$key" "$val" ;;
        esac
    done <<<"$raw"
    return 0
}

# Show file capabilities + setuid/setgid bits for a binary path or rpm package.
binary_perms_human() {
    local target="$1"
    if [[ -e "$target" ]]; then
        local mode caps
        mode="$(stat -c '%A %a %U:%G' "$target" 2>/dev/null)"
        printf '  %sFile mode%s: %s\n' "$C_CYAN" "$C_RESET" "$mode"
        # owner is implicit in the %U:%G fragment above; no separate var needed.
        if [[ -u "$target" ]]; then
            printf '  %s•%s setuid bit set (runs as file owner)\n' "$C_RED" "$C_RESET"
        fi
        if [[ -g "$target" && -x "$target" ]]; then
            printf '  %s•%s setgid bit set (runs in file group)\n' "$C_YELLOW" "$C_RESET"
        fi
        if have_cmd getcap; then
            caps="$(getcap "$target" 2>/dev/null || true)"
            [[ -n "$caps" ]] && printf '  %s•%s capabilities: %s\n' "$C_YELLOW" "$C_RESET" "${caps#*= }"
        fi
    fi
    # Don't let a trailing empty-test propagate as a function-level non-zero
    # exit under 'set -e'.
    return 0
}

# Show RPM-package-level perms: list any setuid/setgid/cap-bearing files in the
# package, plus systemd unit User=/Group= directives.
rpm_perms_human() {
    local pkg="$1"
    have_cmd rpm || return 0
    local files line
    files="$(rpm -ql "$pkg" 2>/dev/null || true)"
    local found_special=0
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        if [[ -u "$line" || ( -g "$line" && -x "$line" ) ]]; then
            local mode
            mode="$(stat -c '%A' "$line" 2>/dev/null)"
            printf '  %s•%s special-bit file: %s (%s)\n' "$C_RED" "$C_RESET" "$line" "$mode"
            found_special=1
        fi
        if have_cmd getcap; then
            local cap
            cap="$(getcap "$line" 2>/dev/null || true)"
            [[ -n "$cap" ]] && {
                printf '  %s•%s capabilities: %s\n' "$C_YELLOW" "$C_RESET" "${cap#*= }"
                found_special=1
            }
        fi
        # systemd units installed by the package — surface User=/Group=.
        case "$line" in
            *.service|*.socket|*.timer)
                if [[ -r "$line" ]]; then
                    local u g
                    u="$(awk -F= '/^User=/   {print $2; exit}' "$line" 2>/dev/null || true)"
                    g="$(awk -F= '/^Group=/  {print $2; exit}' "$line" 2>/dev/null || true)"
                    [[ -n "$u" || -n "$g" ]] && \
                        printf '  %s•%s unit %s runs as User=%s Group=%s\n' \
                            "$C_CYAN" "$C_RESET" "$(basename "$line")" "${u:-(default)}" "${g:-(default)}"
                fi ;;
        esac
    done <<<"$files"
    (( found_special == 0 )) && printf '  (no setuid/setgid/cap-bearing files)\n'
    return 0
}

# =============================================================================
# Inspect (per-app detail view)
# =============================================================================

# Resolve a candidate name string to a single inventory record. Accepts any of:
#   - row number (1-based) matching the position in `render_table`
#   - exact NAME
#   - SOURCE/NAME (e.g. "flatpak-user/org.gnome.Calendar")
#   - case-insensitive NAME match (first hit)
resolve_record() {
    local needle="$1"
    # 1) Pure-digits → look up by row index. The numbering must match
    # render_table exactly, which iterates `inventory_filter ""` and skips
    # blank lines — INVENTORY itself does the same when awk filters $1!="".
    if [[ "$needle" =~ ^[0-9]+$ ]]; then
        awk -F'\t' -v want="$needle" '
            $1 != "" { idx++; if (idx == want) { print; exit } }
        ' <<<"$INVENTORY"
        return 0
    fi
    awk -F'\t' -v n="$needle" '
        BEGIN{IGNORECASE=1}
        $1 == n || $2 == n || ($1 "/" $2) == n { print; exit }
    ' <<<"$INVENTORY"
}

show_detail() {
    local needle="$1" rec
    rec="$(resolve_record "$needle")"
    if [[ -z "$rec" ]]; then
        log_err "No application matching '$needle' was found."
        return 1
    fi
    local source name version epoch size path extra
    IFS=$'\t' read -r source name version epoch size path extra <<<"$rec"

    log_section "${source} / ${name}"
    printf '  %sVersion%s     : %s\n'  "$C_BOLD" "$C_RESET" "${version:-?}"
    printf '  %sInstalled%s   : %s\n'  "$C_BOLD" "$C_RESET" "$(human_date "$epoch")"
    printf '  %sDisk size%s   : %s\n'  "$C_BOLD" "$C_RESET" "$(human_size "$size")"
    [[ -n "$path"  ]] && printf '  %sPath%s        : %s\n' "$C_BOLD" "$C_RESET" "$path"
    [[ -n "$extra" ]] && printf '  %sExtra%s       : %s\n' "$C_BOLD" "$C_RESET" "$extra"

    # Source-specific config locations
    local cfg
    case "$source" in
        flatpak-user|flatpak-system)
            cfg="${REAL_HOME}/.var/app/${name}" ;;
        dnf-user|snap)
            cfg="${REAL_HOME}/.config/${name}" ;;
        appimage|custom-bin|cargo|npm-global|pipx|pip-user)
            cfg="${REAL_HOME}/.config/${name}" ;;
        *)
            cfg="" ;;
    esac
    if [[ -n "$cfg" && -e "$cfg" ]]; then
        printf '  %sConfig dir%s  : %s (%s)\n' "$C_BOLD" "$C_RESET" "$cfg" "$(human_size "$(du_bytes "$cfg")")"
    fi

    # Permissions section
    printf '\n  %sPermissions%s\n' "$C_BOLD" "$C_RESET"
    case "$source" in
        flatpak-user)   flatpak_perms_human "$name" user   ;;
        flatpak-system) flatpak_perms_human "$name" system ;;
        dnf-user)       rpm_perms_human "$name"            ;;
        appimage|custom-bin|cargo|npm-global|pipx|pip-user|snap)
            binary_perms_human "$path" ;;
    esac
    printf '\n'
}

# =============================================================================
# Action handlers
# =============================================================================

action_uninstall() {
    local rec="$1"
    local source name _v _e _s path extra
    IFS=$'\t' read -r source name _v _e _s path extra <<<"$rec"

    confirm "Uninstall ${source}/${name}? This is destructive." n || { log_info "Cancelled."; return; }

    case "$source" in
        dnf-user)        sudo dnf remove -y "$name" ;;
        flatpak-user)    run_as_user flatpak uninstall --user -y "$name" ;;
        flatpak-system)  sudo flatpak uninstall --system -y "$name" ;;
        appimage|custom-bin)
            [[ -e "$path" ]] && rm -i -- "$path"
            ;;
        pipx)            run_as_user pipx uninstall "$name" ;;
        # `pip uninstall` does not accept --user; pip removes the package
        # from wherever it's installed (it'll find the user-site copy).
        pip-user)        run_as_user python3 -m pip uninstall -y "$name" ;;
        cargo)           run_as_user cargo uninstall "$name" ;;
        npm-global)      run_as_user npm uninstall -g "$name" ;;
        snap)            sudo snap remove "$name" ;;
        *)               log_err "No uninstall handler for source '$source'."; return 1 ;;
    esac
    INVENTORY_LOADED=0
    log_ok "Uninstall completed (source: $source)."
}

action_reinstall() {
    local rec="$1"
    local source name version _e _s path extra
    IFS=$'\t' read -r source name version _e _s path extra <<<"$rec"

    # detect_cargo and detect_npm_global may emit "?" as the version when
    # they can't determine it (cargo without python3 on PATH, npm without
    # a parseable package.json). The plain ${version:+@$version} expansion
    # treats "?" as a non-empty string and produces invalid specifiers
    # like `cargo install name@?` / `npm install -g name@?`. Normalise
    # the placeholder to empty so reinstall picks up the latest version
    # for the package instead of failing on a bogus pin.
    [[ "$version" == "?" ]] && version=""

    confirm "Reinstall ${source}/${name}? Existing config will be preserved." n || { log_info "Cancelled."; return; }

    case "$source" in
        dnf-user)        sudo dnf reinstall -y "$name" ;;
        flatpak-user)    run_as_user flatpak install --user -y --reinstall "$name" ;;
        flatpak-system)  sudo flatpak install --system -y --reinstall "$name" ;;
        pipx)            run_as_user pipx reinstall "$name" ;;
        pip-user)        run_as_user python3 -m pip install --user --force-reinstall "$name${version:+==$version}" ;;
        cargo)           run_as_user cargo install --force "$name${version:+@$version}" ;;
        npm-global)      run_as_user npm install -g "$name${version:+@$version}" ;;
        snap)            sudo snap refresh "$name" || sudo snap install "$name" ;;
        appimage|custom-bin)
            # No automated reinstall for these — return early so we don't
            # print a misleading "Reinstall completed" success line and don't
            # needlessly invalidate the inventory cache.
            log_warn "Reinstall not automated for '$source'; AppImages/custom binaries must be re-downloaded manually."
            return 0
            ;;
        *) log_err "No reinstall handler for source '$source'."; return 1 ;;
    esac
    INVENTORY_LOADED=0
    log_ok "Reinstall completed (source: $source)."
}

# Interactive Flatpak permission editor — toggle the most security-relevant
# overrides via `flatpak override --user`. Only applies to user-scope flatpaks
# by default; system overrides need root and are gated behind sudo.
action_flatpak_permissions() {
    local rec="$1"
    local source name _v _e _s _p _x
    IFS=$'\t' read -r source name _v _e _s _p _x <<<"$rec"

    case "$source" in
        flatpak-user|flatpak-system) : ;;
        *) log_err "Permission editing is only meaningful for Flatpak apps."; return 1 ;;
    esac

    local scope="user"
    [[ "$source" == "flatpak-system" ]] && scope="system"

    # Dispatch helper: user-scope overrides run as the real user (no root
    # needed); system-scope overrides need root. Composing `sudo` with the
    # `run_as_user` shell function does NOT work — sudo executes a binary,
    # so it can't see shell functions. Branch by scope instead.
    fp_override() {
        if [[ "$scope" == "system" ]]; then
            sudo flatpak override --system "$@"
        else
            run_as_user flatpak override --user "$@"
        fi
    }

    log_section "Flatpak permission editor — $name ($scope scope)"
    printf '  Current effective permissions:\n'
    flatpak_perms_human "$name" "$scope"
    printf '\n'

    if [[ "${BATCH_MODE:-0}" == "1" || ! -t 0 ]]; then
        log_warn "BATCH_MODE / non-TTY: skipping interactive editor."
        return 0
    fi

    while true; do
        printf '%sChoose a toggle:%s\n' "$C_BOLD" "$C_RESET"
        printf '  %s1)%s Revoke filesystem=host                (recommended)\n' "$C_GREEN"  "$C_RESET"
        printf '  %s2)%s Revoke filesystem=home\n'                              "$C_GREEN"  "$C_RESET"
        printf '  %s3)%s Revoke socket=session-bus              (UNRESTRICTED)\n' "$C_GREEN" "$C_RESET"
        printf '  %s4)%s Revoke device=all\n'                                   "$C_GREEN"  "$C_RESET"
        printf '  %s5)%s Allow share=network                    (re-enable)\n'  "$C_BLUE"   "$C_RESET"
        printf '  %s6)%s Reset all overrides for this app\n'                    "$C_YELLOW" "$C_RESET"
        printf '  %s7)%s Show effective permissions again\n'                    "$C_CYAN"   "$C_RESET"
        printf '  %s0)%s Done\n'                                                "$C_DIM"    "$C_RESET"
        printf 'Select [0-7]: '
        local choice
        read -r choice || break
        case "${choice}" in
            1) fp_override --nofilesystem=host "$name" ;;
            2) fp_override --nofilesystem=home "$name" ;;
            # session-bus is a *socket*, not an unshare target. The correct
            # revoke is --nosocket=session-bus; always pass "$name" so the
            # override is scoped to the target app, never global.
            3) fp_override --nosocket=session-bus "$name" ;;
            4) fp_override --nodevice=all "$name" ;;
            5) fp_override --share=network "$name" ;;
            6) fp_override --reset "$name" ;;
            7) flatpak_perms_human "$name" "$scope" ;;
            0|"") break ;;
            *) printf '  Unknown choice.\n' ;;
        esac
    done
}

# Move per-app config + data dirs to a timestamped backup; lets the user
# re-launch the app with a clean profile without losing old state.
action_reset_config() {
    local rec="$1"
    local source name _v _e _s _p _x
    IFS=$'\t' read -r source name _v _e _s _p _x <<<"$rec"

    local -a candidates=()
    case "$source" in
        flatpak-user|flatpak-system)
            candidates+=("${REAL_HOME}/.var/app/${name}")
            ;;
        *)
            candidates+=("${REAL_HOME}/.config/${name}"
                         "${REAL_HOME}/.local/share/${name}"
                         "${REAL_HOME}/.cache/${name}")
            ;;
    esac

    local existing=()
    local p
    for p in "${candidates[@]}"; do
        [[ -e "$p" ]] && existing+=("$p")
    done
    if [[ ${#existing[@]} -eq 0 ]]; then
        log_info "No config or data directory found for '$name' (checked: ${candidates[*]})."
        return 0
    fi

    printf '  Will move the following directories to a backup:\n'
    for p in "${existing[@]}"; do
        printf '    - %s  (%s)\n' "$p" "$(human_size "$(du_bytes "$p")")"
    done
    confirm "Proceed with backup + reset?" n || { log_info "Cancelled."; return; }

    local stamp
    stamp="$(date '+%Y%m%d-%H%M%S')"
    local backup_root="${REAL_HOME}/.app-manager-backups/${name}-${stamp}"
    mkdir -p "$backup_root"
    for p in "${existing[@]}"; do
        mv -v "$p" "$backup_root/" 2>&1 | sed 's/^/    /'
    done
    log_ok "Backup placed at: $backup_root"
}

# =============================================================================
# Interactive menus
# =============================================================================

prompt_pick_app() {
    local rows
    rows="$(inventory_filter "")"
    [[ -z "${rows//[[:space:]]/}" ]] && { log_warn "Inventory is empty."; return 1; }

    # The caller invokes this function via command substitution
    # (rec="$(prompt_pick_app)") to capture the resolved TSV record on
    # stdout. So the prompt — and any error logging — must go to stderr;
    # otherwise the text gets concatenated into $rec and corrupts the
    # first TSV field, breaking every downstream `case "$source" in ...`.
    #
    # Don't re-render the inventory table here. The user has already
    # browsed it via option 1 (List all) / --list before reaching this
    # picker, and they can refer back to those row numbers without us
    # spamming the table every time they pick something.
    printf '%sEnter # or <source>/<name> (or just <name>) [option 1 lists all]: %s' \
        "$C_BOLD" "$C_RESET" >&2
    local input
    read -r input || return 1
    [[ -z "$input" ]] && return 1
    local rec
    rec="$(resolve_record "$input")"
    if [[ -z "$rec" ]]; then
        log_err "No match for '$input'."
        return 1
    fi
    printf '%s\n' "$rec"
}

main_menu() {
    while true; do
        printf '\n%s========================  MENU  ========================%s\n' "$C_BOLD" "$C_RESET"
        printf '  1) List all user-installed apps           (table)\n'
        printf '  2) Filter by source\n'
        printf '  3) Inspect one app                        (full detail)\n'
        printf '  4) Uninstall an app\n'
        printf '  5) Reinstall an app\n'
        printf '  6) Edit Flatpak permissions               (interactive)\n'
        printf '  7) Reset an app'\''s config / data        (with backup)\n'
        printf '  8) Export inventory                       (JSON)\n'
        printf '  9) Refresh inventory cache\n'
        printf '  0) Quit\n'
        printf '%s========================================================%s\n' "$C_BOLD" "$C_RESET"
        printf 'Select [0-9]: '
        local choice
        read -r choice || break
        case "$choice" in
            1) build_inventory; render_table ;;
            2)
                printf 'Source [dnf-user|flatpak-user|flatpak-system|appimage|pipx|pip-user|cargo|npm-global|snap|custom-bin]: '
                local s; read -r s
                build_inventory; render_table "$s"
                ;;
            3)
                build_inventory
                local rec; rec="$(prompt_pick_app)" || continue
                local _src _n _v _e _sz _p _x
                IFS=$'\t' read -r _src _n _v _e _sz _p _x <<<"$rec"
                show_detail "${_src}/${_n}"
                ;;
            4)
                build_inventory
                local rec; rec="$(prompt_pick_app)" || continue
                action_uninstall "$rec"
                ;;
            5)
                build_inventory
                local rec; rec="$(prompt_pick_app)" || continue
                action_reinstall "$rec"
                ;;
            6)
                build_inventory
                local rec; rec="$(prompt_pick_app)" || continue
                action_flatpak_permissions "$rec"
                ;;
            7)
                build_inventory
                local rec; rec="$(prompt_pick_app)" || continue
                action_reset_config "$rec"
                ;;
            8)
                build_inventory
                printf 'Output file path (blank = stdout): '
                local f; read -r f
                if [[ -z "$f" ]]; then
                    render_json
                else
                    render_json > "$f"
                    log_ok "Wrote JSON inventory to $f"
                fi
                ;;
            9)
                INVENTORY_LOADED=0
                build_inventory
                log_ok "Inventory refreshed."
                ;;
            0|q|Q|"") log_info "Goodbye."; return 0 ;;
            *) log_warn "Unknown choice: $choice" ;;
        esac
    done
}

# =============================================================================
# CLI flag dispatch
# =============================================================================

usage() {
    sed -n '2,/^# =\{20\}/p' "$0" | sed 's/^# \{0,1\}//'
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --list)
                ARG_LIST=1
                # Optional filter argument that does NOT start with '-'.
                if [[ -n "${2:-}" && "${2:-}" != -* ]]; then
                    ARG_LIST_FILTER="$2"; shift
                fi
                ;;
            --json)         ARG_JSON=1 ;;
            --show)
                # Validate the value-bearing arg up-front so a missing value
                # produces a clean error rather than tripping `set -e` on a
                # subsequent shift when no positionals remain.
                if [[ -z "${2:-}" || "${2:-}" == -* ]]; then
                    log_err "--show requires an app name (e.g. --show firefox)"
                    exit 1
                fi
                ARG_SHOW="$2"; shift
                ;;
            --export)
                if [[ -z "${2:-}" || "${2:-}" == -* ]]; then
                    log_err "--export requires an output file path"
                    exit 1
                fi
                ARG_EXPORT="$2"; shift
                ;;
            --no-color)     ARG_NO_COLOR=1 ;;
            -h|--help)      usage; exit 0 ;;
            -V|--version)   printf '%s %s\n' "$SCRIPT_NAME" "$SCRIPT_VERSION"; exit 0 ;;
            *) log_err "Unknown argument: $1"; usage; exit 1 ;;
        esac
        shift
    done
}

main() {
    parse_args "$@"
    setup_colors
    require_fedora_like

    # Non-interactive paths short-circuit the menu.
    if (( ARG_JSON == 1 )); then
        build_inventory
        render_json
        return 0
    fi
    if [[ -n "$ARG_EXPORT" ]]; then
        build_inventory
        render_json > "$ARG_EXPORT"
        log_ok "Wrote JSON inventory to $ARG_EXPORT"
        return 0
    fi
    if [[ -n "$ARG_SHOW" ]]; then
        build_inventory
        show_detail "$ARG_SHOW"
        return 0
    fi
    if (( ARG_LIST == 1 )); then
        build_inventory
        render_table "$ARG_LIST_FILTER"
        return 0
    fi

    # Default: interactive menu.
    print_banner
    build_inventory
    main_menu
}

main "$@"
