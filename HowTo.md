# HowTo — Granular Option-by-Option Reference

A practical, sysadmin-to-sysadmin breakdown of every menu choice, phase, flag,
and environment toggle in all five scripts of
[`fedora-toolkit`](https://github.com/rssaadb1r/fedora-toolkit). For each option
you get two short blurbs:

- **What it does & how** — the actual commands / mechanics under the hood.
- **Why & when** — the technical benefit and the exact scenario to reach for it.

> Target system: **Fedora Workstation 44 (dnf5)**. All scripts require `sudo`.

## Contents

1. [`fedora_postinstall.sh`](#1-fedora_postinstallsh) — 6 phases, 20 steps
2. [`fedora_security_audit.sh`](#2-fedora_security_auditsh) — 21 sections + flags
3. [`fedora_update_manager.sh`](#3-fedora_update_managersh) — 9-item menu + flags
4. [`systemcare_pro.sh`](#4-systemcare_prosh) — 9 modules + flags
5. [`hardware_health_audit.sh`](#5-hardware_health_auditsh) — 9 modules + flags
6. [Quick command cheatsheet](#quick-command-cheatsheet)

---

## 1. `fedora_postinstall.sh`

```bash
sudo ./fedora_postinstall.sh
```

The script prompts before each of 6 phases. You can answer `n` to any phase
to skip it; everything is idempotent (safe to re-run).

### Phase 1 — System Foundation

#### Step 1/20 — Tune `/etc/dnf/dnf.conf` for speed

- **What it does & how.** Appends (with grep-guards so it only runs once) a
  block to `/etc/dnf/dnf.conf` setting `max_parallel_downloads=10`,
  `fastestmirror=True`, `defaultyes=True`, `keepcache=True`,
  `installonly_limit=3`, `clean_requirements_on_remove=True`. Each line is
  written only if it isn't already present.
- **Why & when.** Default dnf is sequential and slow; `max_parallel_downloads=10`
  alone cuts large upgrade times by 4-5×. Run once on a fresh install. Safe
  to re-run — every line is grep-guarded.

#### Step 2/20 — Full system upgrade (`dnf upgrade --refresh`)

- **What it does & how.** Runs `dnf -y upgrade --refresh`. The `--refresh`
  flag forces a metadata refresh first so you don't upgrade against stale
  mirror data.
- **Why & when.** A fresh ISO is usually 2-6 weeks behind upstream by the
  time you boot it. Bring the system to current before doing anything else.

#### Step 3/20 — Firmware updates (`fwupdmgr`)

- **What it does & how.** Runs `fwupdmgr refresh` (pulls latest LVFS
  metadata) then `fwupdmgr get-updates` and, if there are updates,
  `fwupdmgr update -y`. Skips silently if `fwupdmgr` isn't installed.
- **Why & when.** UEFI / SSD / dock-firmware patches close real CVEs (Intel
  CSME, NVMe firmware bugs). Modern laptops (ThinkPad / Dell / Framework /
  System76) have full LVFS coverage. Run after the big dnf upgrade.

### Phase 2 — Repositories (RPM Fusion + Flathub)

#### Step 4/20 — Enable RPM Fusion (free + nonfree + tainted)

- **What it does & how.** Installs the three release RPMs from
  `download1.rpmfusion.org/free/fedora/rpmfusion-free-release-$(rpm -E %fedora).noarch.rpm`
  and the equivalent nonfree + nonfree-tainted release. Uses `rpm -q` to
  detect already-installed releases and skip.
- **Why & when.** RPM Fusion is *the* third-party repo for codecs, NVIDIA
  drivers, libdvdcss, and any package whose license / patent status keeps
  it out of the official repos. Required before Phase 3.

#### Step 5/20 — Add Flathub remote (Flatpak)

- **What it does & how.** Runs `flatpak remote-add --if-not-exists --user
  flathub https://flathub.org/repo/flathub.flatpakrepo`. The
  `--if-not-exists` is built-in idempotency.
- **Why & when.** Flathub is the de-facto sandboxed-app store on Linux. Add
  it now so users get the curated GNOME Software Flathub catalog without
  manual setup.

### Phase 3 — Multimedia & Hardware Acceleration

#### Step 6/20 — Install full multimedia codecs

- **What it does & how.** Swaps `ffmpeg-free` for full `ffmpeg`
  (`dnf swap ffmpeg-free ffmpeg --allowerasing`), then installs the dnf
  groups `multimedia`, `sound-and-video`, plus `libavcodec-freeworld`,
  `gstreamer1-plugins-{bad-free,bad-freeworld,base-freeworld,good-extras,libav}`
  with `--skip-unavailable` for forward compatibility.
- **Why & when.** Out-of-the-box Fedora can't play H.264 / H.265 / AAC
  reliably because the patent-encumbered codecs are stripped. After this
  step every browser, video player, and Electron app Just Works™.

#### Step 7/20 — Enable hardware video acceleration (VAAPI)

- **What it does & how.** Detects Intel iGPU (`lspci | grep -i 'VGA.*Intel'`)
  and installs `intel-media-driver`. For AMD it swaps
  `mesa-va-drivers` for `mesa-va-drivers-freeworld`. NVIDIA: prints
  guidance only (driver-stack-specific). Idempotent via `rpm -q`.
- **Why & when.** Without VAAPI, a YouTube 4K tab burns CPU and battery; with
  it, the iGPU does the decode. Mandatory for laptop battery life.

#### Step 8/20 — Install better fonts

- **What it does & how.** Installs `cabextract`, `xorg-x11-font-utils`,
  `fontconfig` then runs the canonical
  `rpm -i https://downloads.sourceforge.net/.../msttcore-fonts-installer.noarch.rpm`
  for MS Core fonts (graceful WARN if download fails). Plus
  `google-noto-*-fonts`, `ibm-plex-*-fonts`, `jetbrains-mono-fonts-all`.
- **Why & when.** Web pages and shared documents render correctly only when
  Arial / Times New Roman / Calibri are present; Noto covers every script
  on Earth; JetBrains Mono is the standard programmer font.

### Phase 4 — Power-user CLI Toolkit

#### Step 9/20 — Modern CLI tools

- **What it does & how.** `dnf install` of: `ripgrep`, `fd-find`, `bat`,
  `eza`, `fzf`, `btop`, `htop`, `tmux`, `zoxide`, `tldr`, `jq`, `yq`,
  `git-delta`, `tree`, `ncdu`, `mtr`, `httpie`, `lsd` (some via
  `--skip-unavailable`).
- **Why & when.** These are the modern replacements for `grep` / `find` /
  `cat` / `ls` / `top`. Once installed, your shell becomes 5× faster.
  Install once on every machine you log into.

#### Step 10/20 — Development toolchain

- **What it does & how.** `dnf group install -y development-tools` (note: dnf5
  syntax — `groupinstall` was deleted), then `dnf install -y git gh
  kernel-devel kernel-headers gcc-c++ make cmake autoconf automake
  pkgconf-pkg-config`.
- **Why & when.** Every `pip install` / `cargo build` / `make` will reach
  for these. `kernel-devel` is required by NVIDIA / VirtualBox / out-of-tree
  modules; `gh` is the official GitHub CLI.

#### Step 11/20 — Container & dev-environment tooling

- **What it does & how.** `dnf install -y podman buildah skopeo
  podman-compose distrobox toolbox`. Enables rootless mode out of the box
  (Podman is rootless by default on Fedora).
- **Why & when.** Podman is Fedora's Docker drop-in. Distrobox lets you
  run Ubuntu / Arch / etc. containers with full host integration — perfect
  for testing across distros without a VM.

#### Step 12/20 — Network & sysadmin toolkit

- **What it does & how.** `dnf install -y nmap net-tools bind-utils
  iperf3 traceroute whois socat tcpdump iotop lsof strace ltrace sysstat`
  (with `--skip-unavailable` for any rename).
- **Why & when.** The classic "I need to debug a network thing" toolkit.
  Once installed you can `tcpdump`, `mtr`, `ss`, `dig`, `nmap` your way
  through any incident.

### Phase 5 — Desktop Quality-of-Life

#### Step 13/20 — GNOME tools (Tweaks, Extension Manager, dconf-editor)

- **What it does & how.** `dnf install -y gnome-tweaks gnome-extensions-app
  dconf-editor`. Detects KDE Plasma sessions and skips silently if GNOME
  isn't the active DE.
- **Why & when.** Out-of-the-box GNOME hides settings that power users want
  (titlebar buttons, hot corners, font scaling). Tweaks + Extension Manager
  is mandatory on day 1.

#### Step 14/20 — Improve fontconfig defaults

- **What it does & how.** Writes `~/.config/fontconfig/conf.d/10-rendering.conf`
  with `<edit name="rgba">rgb` + `<edit name="hinting">true` +
  `<edit name="hintstyle">slight`. Idempotent — only writes if the file is
  missing.
- **Why & when.** Default fontconfig on Fedora uses safe-but-blurry
  rendering. Sub-pixel + slight hinting is what every other modern OS does
  and what your retinas expect.

#### Step 15/20 — Sensible GNOME defaults via `gsettings`

- **What it does & how.** Per `gsettings get` checks then `gsettings set`:
  enable tap-to-click, show battery %, show seconds in clock, set Files'
  hidden-files visibility, NumLock on at boot, click-to-minimize on
  taskbar.
- **Why & when.** These are the toggles every GNOME user flips manually
  anyway. The script does them all in 0.2 seconds and only sets values that
  aren't already set.

### Phase 6 — System Tuning & Maintenance

#### Step 16/20 — Increase inotify watch limit

- **What it does & how.** Writes
  `/etc/sysctl.d/99-inotify.conf` with
  `fs.inotify.max_user_watches=524288` (only if not already set), then
  `sysctl --system`.
- **Why & when.** VS Code, IntelliJ, webpack, and other dev tools blow past
  the default 8 192 watches and silently break file-watching. 524 288 is
  the universally recommended dev-machine value.

#### Step 17/20 — Cap systemd journal size

- **What it does & how.** Writes `/etc/systemd/journald.conf.d/00-size.conf`
  with `SystemMaxUse=500M` (only if absent), then `systemctl restart
  systemd-journald`.
- **Why & when.** Default journal can grow to 10% of disk (often >10 GB).
  500 MB is plenty for week-of-history debugging without filling /var.

#### Step 18/20 — Enable weekly SSD TRIM

- **What it does & how.** `systemctl enable --now fstrim.timer`. The timer
  runs `fstrim --all` weekly. Uses `is-enabled` to avoid duplicate enable.
- **Why & when.** SSDs need TRIM for long-term performance. The Fedora
  installer doesn't enable the timer by default (only the service), so this
  step matters.

#### Step 19/20 — Faster boot

- **What it does & how.** `systemctl disable NetworkManager-wait-online.service`
  (cuts ~10 s off boot for stationary machines), and edits `GRUB_TIMEOUT=2`
  in `/etc/default/grub` then runs `grub2-mkconfig -o /boot/grub2/grub.cfg`
  (BIOS) or `/boot/efi/EFI/fedora/grub.cfg` (UEFI). Idempotent via `grep -q`.
- **Why & when.** Cuts ~12 seconds off cold boot. Skip step 19 if you
  routinely use the GRUB menu (e.g. dual-boot).

#### Step 20/20 — Cleanup

- **What it does & how.** `dnf autoremove -y` (drops orphaned deps) and
  `dnf clean all` (purges metadata + package cache).
- **Why & when.** Reclaims 500 MB-2 GB after a heavy install phase. Always
  the last step.

---

## 2. `fedora_security_audit.sh`

```bash
sudo ./fedora_security_audit.sh                  # full audit, color terminal
sudo ./fedora_security_audit.sh -o report.txt    # also save colorless copy
./fedora_security_audit.sh --help
```

The script is **strictly read-only** — it never modifies system state.

### Flags

#### `-o FILE` / `--output FILE`

- **What it does & how.** Tees the full audit through a synchronous
  `tee /dev/fd/3 | sed -E 's/\x1B\[…//g' > FILE` pipeline so the terminal
  still gets colors and the file gets a clean ANSI-stripped copy. Refuses
  to run with exit 64 if FILE is empty/missing.
- **Why & when.** When you want to email the report or diff it against last
  week's. Pipe-safe and `set -e`-safe.

#### `-h` / `--help`

- **What it does & how.** Prints a one-screen usage summary then exits 0.
- **Why & when.** Always your first call when revisiting the script.

### Sections (run unconditionally)

#### 1. SELinux state & policy

- **What it does & how.** `getenforce`, `sestatus`, recent AVC denials via
  `ausearch -m AVC -ts recent` (or `journalctl _COMM=audit` fallback), and
  flags any non-default booleans via `getsebool -a`.
- **Why & when.** SELinux silently dropping to Permissive (botched
  setroubleshoot install, tampered kernel cmdline) is the most common
  silent regression. Run after every kernel / selinux-policy upgrade.

#### 2. Firewall (firewalld)

- **What it does & how.** `firewall-cmd --list-all-zones`, `--get-default-zone`,
  per-zone services + ports + sources. Calls out the default zone if it
  contains overly broad services (`cockpit`, `samba`).
- **Why & when.** Catches "I left port 8080 open after debugging six months
  ago". Mandatory on laptops about to join a public Wi-Fi.

#### 3. Network exposure (listening sockets)

- **What it does & how.** `ss -tunlp` snapshot mapped to PID/process and
  bind address. Specifically separates `127.0.0.1`/`::1` binds from
  `0.0.0.0`/`::` binds.
- **Why & when.** Run after starting any new daemon (Jupyter, Ollama,
  vLLM, ssh dev forwards) to verify it bound only to localhost.

#### 4. SSH hardening

- **What it does & how.** Walks `/etc/ssh/sshd_config` and every drop-in in
  `/etc/ssh/sshd_config.d/*.conf`, checking effective values for
  `PermitRootLogin`, `PasswordAuthentication`, `PermitEmptyPasswords`,
  `X11Forwarding`, `MaxAuthTries`, `LoginGraceTime`, `Protocol`, MAC/cipher
  selection.
- **Why & when.** Drop-ins routinely override the main config silently. Run
  whenever the host accepts inbound SSH.

#### 5. Failed login attempts (last 7 days)

- **What it does & how.** `journalctl _COMM=sshd -p info --since '7 days ago'`
  + `lastb -F` parsed to rank top source IPs and target users; counts >50
  in 24h hit a WARN.
- **Why & when.** Brute-force evidence on any reachable SSH host. Run daily
  on public-facing systems.

#### 6. Privilege escalation paths

- **What it does & how.** Lists `wheel` group members, scans
  `/etc/sudoers` + `/etc/sudoers.d/*` for `NOPASSWD` and `!authenticate`
  entries (filters comments via `^[[:space:]]*[^#].*PATTERN`), and dumps
  any account in `/etc/shadow` with an empty hash field.
- **Why & when.** A single rogue `NOPASSWD: ALL` is full local root. Run
  after restoring sudoers from backup or installing third-party packages.

#### 7. Account hygiene

- **What it does & how.** Detects duplicate UID 0, parses `/etc/passwd`
  for empty fields, runs `chage -l USER` for password aging on real users,
  and reads `lastlog` for stale (never-logged-in or >180 days) accounts.
- **Why & when.** Multi-user / shared hosts most of all. Quarterly review.

#### 8. Sensitive file permissions

- **What it does & how.** `find / -xdev -type f -perm -0002 -not -path
  '/proc/*'` (world-writable files) and `find / -xdev \( -perm -4000 -o
  -perm -2000 \) -type f` (SUID/SGID census). Limits results so it doesn't
  overwhelm the report.
- **Why & when.** Configs accidentally `chmod 0666`'d during debugging
  remain that way for years. Catches `/usr/local`, `/opt`, custom binaries.

#### 9. Pending security updates (dnf)

- **What it does & how.** `dnf updateinfo list --security`, broken down by
  Critical / Important / Moderate / Low. Counts each.
- **Why & when.** Tells you whether a deferred update has security
  implications or is purely cosmetic.

#### 10. Kernel hardening (sysctl)

- **What it does & how.** Reads runtime values for 23 sysctls covering IP
  forwarding, SYN cookies, reverse-path filter, source routing, ICMP
  redirects, `kernel.kptr_restrict`, `dmesg_restrict`, `yama.ptrace_scope`,
  `randomize_va_space`, `kexec_load_disabled`, `unprivileged_bpf_disabled`,
  `fs.protected_*` family. Compares against expected hardened values.
- **Why & when.** Kernel ships server-friendly defaults; workstations can
  tighten further. Run after kernel upgrades or any `sysctl --system` reload.

#### 11. Mount option hardening

- **What it does & how.** `findmnt -no OPTIONS /tmp /var/tmp /home /dev/shm`,
  greps for `nodev`, `nosuid`, `noexec`. Skips mountpoints that aren't
  separate filesystems (logs an info, not a warn).
- **Why & when.** CIS-style hardening; prevents trivial setuid escalation
  via tmpfs. Once after install, then on every fstab change.

#### 12. Boot integrity (Secure Boot / TPM / cmdline)

- **What it does & how.** `mokutil --sb-state` (or directly reads
  `/sys/firmware/efi/efivars/SecureBoot-*`), checks
  `/sys/class/tpm/tpm0/tpm_version_major`, scans `/proc/cmdline` for
  `mitigations=off`, `selinux=0`, `audit=0`, `enforcing=0`.
- **Why & when.** Catches a hand-edited GRUB cmdline that disabled
  mitigations or SELinux. Run after BIOS / kernel updates.

#### 13. Disk encryption (LUKS)

- **What it does & how.** `lsblk -prn -o NAME,FSTYPE | awk '$2 ~ /crypto_LUKS/'`,
  parses `/etc/crypttab`, lists mounted persistent filesystems not under
  LUKS.
- **Why & when.** Laptops most of all — disk theft is a real threat model.

#### 14. System file integrity (`rpm -Va`)

- **What it does & how.** Runs `rpm -Va`, classifies entries (config-only,
  mode-changed, digest-changed, missing). Fires a WARN when a **non-config**
  file's digest has changed (counted via `grep '^..5' | grep -vc ' c '`).
- **Why & when.** Lightweight AIDE substitute. Catches `/usr/bin/<x>`
  drift from manual `cp` overwrites or third-party installers.

#### 15. Audit daemon (auditd)

- **What it does & how.** `systemctl is-active auditd`, `auditctl -l | wc -l`
  for rule count.
- **Why & when.** Compliance regimes (PCI, HIPAA) require auditd; a
  rule-count of 0 is functionally off.

#### 16. Time synchronization

- **What it does & how.** Detects active service of `chronyd` /
  `systemd-timesyncd` / `ntpd`. For chronyd, parses `chronyc tracking` and
  warns if `|System time offset| > 1.0 s`.
- **Why & when.** Significant clock drift breaks Kerberos, TLS, log
  correlation. Run on every audit.

#### 17. Intrusion defense (USBGuard, fail2ban)

- **What it does & how.** Service-state probes for `usbguard`, `fail2ban`,
  AIDE database age at `/var/lib/aide/aide.db` (warns if >30 days old).
- **Why & when.** Confirms opt-in defenses are actually running. Run when
  you've decided to invest in these tools.

#### 18. Flatpak permission audit

- **What it does & how.** `flatpak list --app --columns=application` then
  for each app `flatpak info --show-permissions APP`, flagging
  `--filesystem=host`, `--filesystem=home`, `--share=network`,
  `--device=all`.
- **Why & when.** Flatpak's sandbox is only as strong as the app's
  manifest. Run after installing or updating Flatpak apps.

#### 19. Container runtime exposure

- **What it does & how.** Detects `podman` / `docker`, lists rootful vs
  rootless contexts, flags Docker socket world-writable, warns on
  privileged running containers (`docker ps --filter "is-task=true"`).
- **Why & when.** A `chmod 0666 /var/run/docker.sock` is a full root
  escalation. Run on engineering workstations.

#### 20. Cron / at / systemd timers

- **What it does & how.** `systemctl list-timers --all`, dumps `cron.{d,daily,
  hourly,weekly,monthly}` plus user crontabs and `atq`.
- **Why & when.** Persistence mechanisms hide here. Includes the classic
  "I `curl|sh`'d an updater 3 years ago" trap.

#### 21. Recent activity

- **What it does & how.** `last -n 20`, `journalctl _COMM=sudo -n 30`, `wtmp`
  summary of last 7 days.
- **Why & when.** Quick situational awareness — "who logged in recently?".

---

## 3. `fedora_update_manager.sh`

```bash
sudo ./fedora_update_manager.sh                  # interactive 9-item menu
sudo ./fedora_update_manager.sh --health-check   # non-interactive 8-section probe
./fedora_update_manager.sh --help
```

### Flags

#### `--health-check`

- **What it does & how.** Skips the menu, runs `health_check()` once
  (covers the 8 sections listed in menu option 1), exits 0.
- **Why & when.** Drop into cron / systemd timer for daily-or-weekly
  package-layer summaries. Output is plain text — easy to email.

#### `--routine` / `--security` / `--firmware` / `--kernels`

- **What it does & how.** Non-interactive versions of menu options 2 / 3 /
  4 / 5. Same code paths; bypasses the menu.
- **Why & when.** Cron-driven update pipelines (e.g. `0 3 * * 0 root
  fedora_update_manager.sh --security`). Pair with `BATCH_MODE=1` if you
  don't want any prompts at all.

### Menu options

#### 1. Health Check

- **What it does & how.** 8 read-only probes: dnf metadata age (`dnf check-update`
  with `--cacheonly`), broken deps (`dnf check`), retained kernels
  (`rpm -q kernel | wc -l`), journal size (`journalctl --disk-usage`), recent
  failed transactions (`dnf history list --reverse | head -50`), mirror
  reachability (`curl --head` against the configured mirrors), pending
  count (`dnf list --upgrades`), security advisory count by severity.
- **Why & when.** "Is my package layer healthy *before* I upgrade?" — run
  this first whenever you suspect repo issues. Also great for daily cron.

#### 2. Routine Update

- **What it does & how.** `dnf upgrade --refresh -y`, then prompts to run
  `flatpak update`, then prompts to run `fwupdmgr refresh && fwupdmgr update`.
  Detects reboot-required by scanning the upgrade list for kernel / glibc /
  systemd packages and writes `/run/needs-reboot` if found.
- **Why & when.** The "weekly Tuesday morning patch" workflow. The
  reboot-required signal is the actionable payoff.

#### 3. Security-only Update

- **What it does & how.** `dnf upgrade --security -y`. Installs **only**
  packages that resolve a known security advisory.
- **Why & when.** Catches up Critical / Important advisories without the
  churn of unrelated minor updates. Use when you want to defer a kernel
  upgrade but still patch userland CVEs.

#### 4. Firmware Update

- **What it does & how.** `fwupdmgr refresh`, then `fwupdmgr get-updates`,
  then if updates exist `fwupdmgr update -y --no-reboot-check` and finally
  prompts for reboot.
- **Why & when.** Monthly check on supported hardware (ThinkPad / Dell /
  Framework / System76). Act immediately on Intel CSME / AMD PSP advisories.

#### 5. Cleanup Old Kernels

- **What it does & how.** Uses `dnf-utils` (`dnf repoquery
  --installonly --latest-limit=-3 -q`) to enumerate kernels older than the
  3 most recent, then `dnf remove` them. Refuses to act if `installonly_limit`
  is unset or there's only one kernel.
- **Why & when.** When `df /boot` shows >70%. Default `/boot` is 600 MB —
  6+ kernels will fill it and break the next dnf upgrade.

#### 6. dnf History

- **What it does & how.** Sub-menu: `dnf history list --reverse | head -50`,
  then `history info ID`, then `history undo ID` with confirmation.
- **Why & when.** **Immediately after** something breaks. dnf rollback is
  your fastest path back from a botched update (e.g. NVIDIA after a kernel
  bump).

#### 7. Major Upgrade (Fedora N → N+1)

- **What it does & how.** Walks: pre-flight (`dnf upgrade --refresh -y`),
  `dnf install dnf-plugin-system-upgrade`, `dnf system-upgrade download
  --releasever=N+1`, `dnf system-upgrade reboot` — with safety prompts at
  each step and a forced backup reminder.
- **Why & when.** Once or twice a year, when a new Fedora releases.
  **Always** back up `/home` and copy out a current `dnf history list`
  first.

#### 8. Configure Unattended Updates

- **What it does & how.** `dnf install -y dnf-automatic`, edits
  `/etc/dnf/automatic.conf` via `sed -i -E` to one of three modes (default
  / security-only / download-only-no-install). Sub-menu picks which.
  Enables `dnf-automatic.timer`. Idempotent — re-running is a no-op.
- **Why & when.** Always-on desktops / home servers benefit. **Avoid on
  laptops** where unattended kernel installs can interrupt suspend/resume.

#### 9. Quit

- **What it does & how.** Exits 0 cleanly. Note: the script never modifies
  state at exit — quitting at any prompt is safe.
- **Why & when.** When you're done.

---

## 4. `systemcare_pro.sh`

```bash
sudo ./systemcare_pro.sh                  # interactive 9-module menu
sudo ./systemcare_pro.sh --report         # bundles read-only modules to a file
sudo ./systemcare_pro.sh --audit-only     # same modules to stdout
./systemcare_pro.sh --help
```

Reports land at `/var/log/systemcare/systemcare-report-YYYYMMDD-HHMMSS.txt`.

### Flags

#### `--report`

- **What it does & how.** Forces `BATCH_MODE=1`, runs modules 1, 3, 4, 5,
  6, 7, 8, strips ANSI via `sed -E 's/\x1B\[…//g'`, tees the result to a
  timestamped report file under `/var/log/systemcare/`.
- **Why & when.** Monthly archival baseline; before/after major changes for
  diffing; before opening a vendor support ticket.

#### `--audit-only`

- **What it does & how.** Same module list as `--report` but prints to
  stdout — no file written.
- **Why & when.** When you want to grep / pipe / capture in your own way.

### Menu modules

#### 1. Storage Audit (read-only deep scan)

- **What it does & how.** `df -hT`, top-20 largest files via `find -xdev
  -type f -printf '%s\t%p\n' | sort -rn | head -n20`, top-20 largest
  directories via `du -xB1 | sort -rn | head -n20`, per-FS inode usage,
  `/var` subdirectory breakdown (`du -shx /var/log /var/cache /var/lib
  /var/tmp /var/spool /var/lib/systemd/coredump`), journal disk usage
  (`journalctl --disk-usage`), `/tmp` + `/var/tmp` age scan.
- **Why & when.** When `df` says >80%. Pinpoints the actual culprit (rarely
  user data — usually logs / coredumps / podman volumes / dnf cache).

#### 2. Storage Cleanup (safe maintenance)

- **What it does & how.** `dnf clean all`, `journalctl --vacuum-time=14d
  --vacuum-size=500M`, `coredumpctl list` then prune coredumps older than
  7 days, `find /var/log -name "*.gz" -mtime +30 -delete`, prune
  `/var/spool/abrt/` entries older than 7 days, `flatpak uninstall
  --unused -y`, empty user trash + thumbnail cache.
- **Why & when.** Monthly; immediately when free space < 1 GB. Each action
  is independently safe and idempotent.

#### 3. Performance Audit (CPU / RAM / I/O)

- **What it does & how.** `top -b -n1` snapshot, top-20 by RAM (`ps -eo
  pid,user,%mem,comm --sort=-%mem`), top-20 by CPU (`--sort=-%cpu`), reads
  PSI from `/proc/pressure/{cpu,memory,io}`, dumps CPU governor + frequency
  per core, `vmstat 1 5`, `iostat -xy 1 3` if `sysstat` is installed.
- **Why & when.** When users report lag. PSI is the definitive "is the
  system actually under pressure" signal — much more reliable than load
  average on cgroup-v2 systems.

#### 4. System Information

- **What it does & how.** `uname -a`, `/etc/os-release`, CPU model
  (`/proc/cpuinfo`), RAM total (`/proc/meminfo`), GPU(s) via `lspci | grep
  -E 'VGA|3D'`, NVMe SMART quick view (`smartctl -A` per NVMe device),
  `upower -i` battery summary if present, TPM presence, virt detection
  via `systemd-detect-virt`.
- **Why & when.** Fast inventory before filing a bug; comparing two
  machines; onboarding a new workstation.

#### 5. Network Diagnostics

- **What it does & how.** `ip -br addr`, `ip -br route`, default-gateway
  ping (`ping -c3 -W2`), `resolvectl status`, `getent hosts fedoraproject.org`,
  `ss -tunlp`, `firewall-cmd --get-active-zones`, `nmcli -t connection show
  --active`.
- **Why & when.** First step of any "internet is broken" debugging. Walks
  through link → route → DNS → external resolution → firewall in order.
  Most useful on laptops moving between Wi-Fi networks.

#### 6. Service Health Check

- **What it does & how.** `systemctl list-units --failed`, `systemctl
  list-unit-files --state=masked`, `systemd-analyze blame | head -20`,
  `journalctl -p err -b | head -50`, `coredumpctl list -1`.
- **Why & when.** When something feels off. Surfaces the failed unit
  hiding in `systemctl --failed` that was breaking everything quietly.

#### 7. Log Analysis

- **What it does & how.** Top errors from boot (`journalctl -p err -b`),
  OOM events (`journalctl -k | grep -i 'killed process'`), kernel oopses
  (`journalctl -k -p err`), top-N noisiest units by message count.
- **Why & when.** Hidden OOM kill explains many "system feels slow" reports.
  Run during incident reviews and weekly preventive scans.

#### 8. Filesystem Health

- **What it does & how.** `smartctl -H` quick health per disk, `btrfs
  scrub status -d` per btrfs FS, `tune2fs -l` reserved-blocks % per ext4,
  inode saturation via `df -i`, mount-time of each FS via `findmnt`.
- **Why & when.** Monthly. **Critical** on btrfs-on-root (the Fedora
  default) — btrfs corrupts silently if scrub isn't run; this confirms
  `btrfs.timer` is doing its job.

#### 9. Diagnostic Report (read-only bundle)

- **What it does & how.** Runs modules 1, 3, 4, 5, 6, 7, 8 in
  `BATCH_MODE=1`, strips ANSI, tees to
  `/var/log/systemcare/systemcare-report-DATE-TIME.txt`. Same as the
  `--report` flag but invokable from inside the menu.
- **Why & when.** Single artifact to attach to a support ticket; baseline
  to diff against next week.

---

## 5. `hardware_health_audit.sh`

```bash
sudo ./hardware_health_audit.sh                              # interactive
sudo ./hardware_health_audit.sh --report --no-install        # full audit to file
sudo ./hardware_health_audit.sh --quick                      # skip slow checks
./hardware_health_audit.sh --help
```

Reports land at `/var/log/hardware_health/hardware-health-report-YYYYMMDD-HHMMSS.txt`.

### Flags

#### `--report`

- **What it does & how.** Sets `BATCH_MODE=1`, runs all 9 modules, strips
  ANSI via sed, tees the output to a timestamped file under
  `/var/log/hardware_health/`.
- **Why & when.** Monthly hardware-health archival; before warranty claims;
  baseline to compare against next quarter.

#### `--quick`

- **What it does & how.** Sets `QUICK_MODE=1`, which causes long modules
  (smartctl long self-test queueing, full PCIe AER walk) to skip.
- **Why & when.** When you need a fast hardware sanity check (under 30 s)
  rather than a full diagnostic pass.

#### `--no-install`

- **What it does & how.** Sets `NO_INSTALL=1`. The script will not prompt
  to install missing optional packages (`smartmontools`, `nvme-cli`,
  `lm_sensors`, `upower`, `fwupd`, `dmidecode`); modules degrade
  gracefully when their tool is missing.
- **Why & when.** Pair with `--report` for cron / Ansible. Required when
  running unattended.

#### `BATCH_MODE=1` (env)

- **What it does & how.** Same as `--no-install` plus suppresses every
  Y/n confirmation. Implied by `--report`.
- **Why & when.** Cron / Ansible / pipeline runs.

#### `SMART_SHORT_TEST=1` (env)

- **What it does & how.** Before reading the SMART self-test log, queues a
  fresh `smartctl -t short DEVICE` per disk.
- **Why & when.** When you suspect a drive issue and want a fresh self-test
  result. Adds 3-10 minutes per drive; not for routine runs.

### Menu modules

#### 1. Storage Health (smartctl + nvme + selftest log)

- **What it does & how.** `lsblk -d` size + rotational classification, then
  per disk: `smartctl -H` health, `smartctl -A` attributes, `smartctl -l
  selftest` (parses most-recent self-test result), `smartctl -l error`
  log summary, hard-fails on non-zero `Reallocated_Sector_Ct` /
  `Current_Pending_Sector`. NVMe: `nvme smart-log` (`power_on_hours`,
  `data_units_written`, `data_units_read`, `percentage_used`), `nvme
  error-log` peek.
- **Why & when.** Self-test log is the strongest leading indicator of
  drive failure. NVMe `percentage_used` predicts wear-out. Run monthly;
  run **immediately** when SMART starts flagging.

#### 2. Thermal Check (sensors + per-core + GPU + NVMe)

- **What it does & how.** `sensors` summary, per-core temps, fan RPM count,
  NVMe drive temps from `/sys/class/nvme/nvme*/hwmon*/temp*_input` (warns
  ≥75 °C), Intel CPU thermal-throttle counter from
  `/sys/devices/system/cpu/cpu*/thermal_throttle/core_throttle_count`.
- **Why & when.** When laptop "feels slow" — thermal throttling is usually
  the cause. Hot NVMe throttles writes by 80%. Quarterly baseline.

#### 3. Battery Health (upower; cycle + design vs current)

- **What it does & how.** `upower -i /org/freedesktop/UPower/devices/battery_*`
  parses capacity %, energy-full vs energy-full-design, **cycle-count
  grading** (<500 PASS, ≥500 WARN, ≥1000 FAIL), AC adapter `online` from
  `/sys/class/power_supply/A*/online`, vendor charge-stop threshold,
  time-to-empty / time-to-full from upower.
- **Why & when.** Quarterly battery review. Cycle-count threshold turns
  vague "battery feels worse" into a yes/no replacement decision. Module
  silently degrades on desktops.

#### 4. Firmware Updates (fwupdmgr + HSI + Secure Boot + TPM)

- **What it does & how.** `fwupdmgr refresh`, `fwupdmgr get-devices`,
  `fwupdmgr get-updates`. Full HSI (Host Security ID) parse with per-level
  PASS/WARN/FAIL grading. BIOS vendor / version / date from
  `dmidecode -t bios`. UEFI-vs-Legacy from `/sys/firmware/efi`. Secure Boot
  via `mokutil --sb-state`. TPM version + manufacturer from
  `/sys/class/tpm/tpm0/`.
- **Why & when.** HSI is the modern "is your firmware actually secure?"
  score. Run monthly; act immediately on advisories.

#### 5. RAM Integrity (EDAC + dmesg + per-DIMM SMBIOS)

- **What it does & how.** Walks `/sys/devices/system/edac/mc/mc*/`
  (correctable / uncorrectable counts), `dmesg | grep -iE 'edac|machine check'`
  for recent MCE events, parses `dmidecode -t 17` for per-DIMM SMBIOS
  (locator, size, type, speed, manufacturer, part number; counts populated
  vs total slots).
- **Why & when.** ECC RAM platforms (Threadripper Pro / Xeon / EPYC) — a
  single uncorrectable event triggers replacement. On consumer DDR5,
  `dmidecode -t 17` is still useful as a hardware inventory.

#### 6. CPU Health (governor / freq / vulns / microcode)

- **What it does & how.** `lscpu` model facts, microcode revision from
  `/proc/cpuinfo`, per-core governor from
  `/sys/devices/system/cpu/cpu*/cpufreq/scaling_governor`, min/max/current
  freq, **full vulnerability matrix** from
  `/sys/devices/system/cpu/vulnerabilities/*` (warns on any `Vulnerable*`
  entry), SMT state, load-vs-cores ratio.
- **Why & when.** Surfaces missing microcode updates and silent
  `mitigations=off` regressions. Run after kernel / `microcode_ctl` / BIOS
  updates.

#### 7. GPU Health (NVIDIA / AMD / Intel + thermal + util)

- **What it does & how.** `lspci | grep -E 'VGA|3D'` enumeration. NVIDIA:
  `nvidia-smi --query-gpu=name,driver_version,temperature.gpu,utilization.gpu,
  memory.used,memory.total,power.draw,power.limit --format=csv,noheader`;
  flags GPU temp ≥85 °C as throttling. AMD: per-card hwmon walk under
  `/sys/class/drm/card*/device/hwmon/*` (temp / power / busy_percent / VRAM).
- **Why & when.** When games or CUDA workloads feel slower than expected.
  Definitively answers "drivers or hardware?".

#### 8. PCIe & USB Bus (link speed/width + AER + USB)

- **What it does & how.** Parses `lspci -vv` for `LnkSta:` per device
  (negotiated speed and width), AER `CESta`/`UESta` flag detection via
  glob match `*"CESta"*"+ "*`, PCIe AER counters from
  `/sys/bus/pci/devices/*/aer_dev_*`, USB device tree via `lsusb`, USB
  error events from `dmesg | grep -i usb`.
- **Why & when.** Catches NVMe negotiating Gen 3 x2 instead of Gen 4 x4
  (75% perf loss invisible to all other tools). Run after rearranging
  hardware.

#### 9. System Inventory (DMI / SMBIOS)

- **What it does & how.** `dmidecode -t system`, `dmidecode -t baseboard`,
  `dmidecode -t chassis`, BIOS info, UEFI-vs-Legacy detection.
- **Why & when.** Once after install, plus any time you open a hardware
  support ticket — vendors always ask for these.

#### 10. Diagnostic Report (read-only bundle)

- **What it does & how.** Bundles modules 1-9 in `BATCH_MODE=1`, strips
  ANSI, tees to `/var/log/hardware_health/hardware-health-report-DATE.txt`.
  Same as the `--report` flag.
- **Why & when.** Before warranty claims; monthly archival baseline.

---

## Quick Command Cheatsheet

```bash
# === Daily / Weekly cron-friendly probes ===
sudo ./fedora_update_manager.sh --health-check                        # daily
sudo ./fedora_security_audit.sh -o /var/log/security-$(date +%F).txt  # weekly

# === Monthly archival reports (no prompts, no installs) ===
sudo BATCH_MODE=1 ./systemcare_pro.sh --report
sudo BATCH_MODE=1 ./hardware_health_audit.sh --report --no-install

# === Targeted update workflows ===
sudo ./fedora_update_manager.sh --routine     # full upgrade + flatpak + firmware
sudo ./fedora_update_manager.sh --security    # security-only
sudo ./fedora_update_manager.sh --kernels     # purge kernels older than top-3

# === Diagnostic / triage (interactive) ===
sudo ./systemcare_pro.sh                      # 9-module menu
sudo ./hardware_health_audit.sh               # 9-module menu
sudo ./hardware_health_audit.sh --quick       # fast hardware sanity check
```
