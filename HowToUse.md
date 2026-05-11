# HowToUse — Fedora Workstation Power-User Toolkit

A consolidated, opinionated reference manual for the four operational scripts in
[`fedora-toolkit`](https://github.com/rssaadb1r/fedora-toolkit). The scripts are
designed for a **Fedora Workstation 44 (dnf5)** power user / Linux engineer who
wants automated, idempotent, **professional-grade** auditing and maintenance —
not just a collection of one-liners.

> **Scope of this guide.** This manual covers the four **audit / maintenance**
> scripts: `fedora_security_audit.sh`, `fedora_update_manager.sh`,
> `systemcare_pro.sh`, and `hardware_health_audit.sh`. The
> `fedora_postinstall.sh` script (one-time post-install bootstrap) has its own
> in-line documentation — see the README for that.

---

## Table of Contents

1. [Global Prerequisites](#global-prerequisites)
2. [Common Conventions](#common-conventions)
3. [`fedora_security_audit.sh` — Security Posture Audit](#1-fedora_security_auditsh)
4. [`fedora_update_manager.sh` — Full Update Lifecycle](#2-fedora_update_managersh)
5. [`systemcare_pro.sh` — System Care & Maintenance](#3-systemcare_prosh)
6. [`hardware_health_audit.sh` — Hardware Health Diagnostics](#4-hardware_health_auditsh)
7. [Recommended Cadence](#recommended-cadence)
8. [Troubleshooting](#troubleshooting)

---

## Global Prerequisites

| Requirement | Detail |
|---|---|
| **OS** | Fedora Workstation 44 (primary target). Fedora 41+ is also supported (dnf5 syntax). |
| **Privileges** | All four scripts hard-fail without `EUID == 0`. Always invoke with `sudo`. |
| **Shell** | Bash 5.x (default on Fedora). |
| **Network** | Required for `fedora_update_manager.sh`, `fedora_security_audit.sh` (security advisory lookup), and `hardware_health_audit.sh` (LVFS firmware advisories). The other modules are fully offline. |
| **Permissions on scripts** | Mark executable once: `chmod +x *.sh` |
| **Optional tools (auto-installed on demand)** | `smartmontools`, `nvme-cli`, `lm_sensors`, `upower`, `fwupd`, `dmidecode`, `pciutils`, `usbutils`, `iotop`. The hardware-health and systemcare scripts will offer to install missing packages on a single Y/n prompt; pass `--no-install` (hardware) or `BATCH_MODE=1` (any) to suppress. |
| **Disk space for reports** | `/var/log/systemcare/` and `/var/log/hardware_health/` (~50 KB per run, kept indefinitely). |

### One-time setup

```bash
git clone https://github.com/rssaadb1r/fedora-toolkit.git
cd fedora-toolkit
chmod +x *.sh
```

### Verifying script integrity (recommended)

```bash
bash -n *.sh                     # syntax check
shellcheck -S style *.sh         # static analysis (zero warnings expected)
```

---

## Common Conventions

All four scripts share the same idioms so the suite feels cohesive:

- **Idempotent.** Running any script (or any individual menu option) twice is
  safe and is a no-op for work already done. Config edits use `grep -q` guards
  before writing; package installs check `rpm -q` first; systemd state changes
  are gated by `is-enabled` / `is-active`.
- **Non-fatal error handling.** `set -E` + `trap ERR` warns on a failed command
  rather than aborting the whole run; only genuine preconditions (no root,
  wrong distro) hard-fail.
- **Color discipline.** All output respects `NO_COLOR=1` and auto-disables
  colors on a non-TTY for clean log capture.
- **Batch-friendly.** All four scripts honor `BATCH_MODE=1` to skip every
  prompt and disable on-demand package installs — designed for cron / Ansible.
- **Persistent reports.** `systemcare_pro.sh --report` and
  `hardware_health_audit.sh --report` write timestamp-suffixed plaintext copies
  (ANSI stripped) under `/var/log/`, so historical runs are never overwritten.

---

## 1. `fedora_security_audit.sh`

### Overview

A **strictly read-only** Fedora Workstation 44 security posture audit covering
**21 sections** — from SELinux state and kernel hardening sysctls all the way
to brute-force evidence and dnf transaction baselines. The script makes **zero
changes** to the system; its only side-effect (when given `-o`) is writing a
colorless copy of the report to a file you specify.

### Usage

```bash
# Interactive run (colorized, full report on stdout)
sudo ./fedora_security_audit.sh

# Save a colorless copy to a file (terminal still gets colored output)
sudo ./fedora_security_audit.sh -o /var/log/security-$(date +%F).txt

# Help
./fedora_security_audit.sh --help
```

### Exit codes

| Code | Meaning |
|---|---|
| `0` | Audit completed (regardless of how many findings were `WARN`/`FAIL`). |
| `64` | Argument-parsing error (e.g. `-o` without a FILE). |
| `non-zero` | Pre-flight failure (no root, missing `/etc/os-release`). |

### Deep Dive — what each section does

#### 1. SELinux

- **What.** Reads `getenforce`, `sestatus`, recent `setroubleshootd` denials
  (`ausearch -m AVC -ts recent` or `journalctl _COMM=audit`).
- **Why.** A SELinux drop to `Permissive` is the single most common
  **silent regression** after a botched `setroubleshoot` install. Catching it
  before an incident is the entire point.
- **When.** Every audit run (always); especially after kernel upgrades or
  selinux-policy updates.
- **Where.** Any system with SELinux enabled (default on Fedora Workstation).

#### 2. Firewalld

- **What.** Lists active zones, services, and ports per zone via `firewall-cmd
  --list-all-zones`. Flags overly-broad services in the default zone.
- **Why.** Network exposure is invisible without an audit; a stray
  `firewall-cmd --add-service=cockpit` from a debugging session can sit there
  for months.
- **When.** Before connecting a laptop to a public network; after installing
  any new daemon.
- **Where.** All hosts (laptops, desktops, headless workstations).

#### 3. Listening sockets

- **What.** `ss -tunlp` snapshot, mapped to processes and binding addresses
  (`0.0.0.0` vs `127.0.0.1`).
- **Why.** Surfaces accidental binds to all interfaces (the classic
  "I started a Jupyter / Gradio / Ollama listener and forgot it was on `0.0.0.0`").
- **When.** Every run; particularly important for laptops on shared Wi-Fi.
- **Where.** All hosts; most actionable on portable devices.

#### 4. SSH hardening

- **What.** Parses `/etc/ssh/sshd_config` (and `*.d/*.conf` drop-ins) for
  `PermitRootLogin`, `PasswordAuthentication`, `X11Forwarding`,
  `MaxAuthTries`, `LoginGraceTime`, key-only auth, and protocol/cipher
  posture.
- **Why.** SSH defaults are reasonable but **drop-ins** (`/etc/ssh/sshd_config.d/`)
  silently override settings; this audit walks the full effective config.
- **When.** Whenever the host might accept inbound SSH (engineers often enable
  it for `git push` over LAN, then forget).
- **Where.** Workstations that act as remote dev boxes; less relevant on pure
  laptops with `sshd` masked.

#### 5. Failed-login forensics (brute-force evidence) **[v2 NEW]**

- **What.** Parses `journalctl _COMM=sshd` and `lastb` for repeated failures,
  ranks top source IPs and target users, flags counts > 50 in 24h.
- **Why.** A small but non-zero number of attempts on a residential IP is
  normal; a sudden spike from one source is **always** worth investigating.
- **When.** Daily for systems with public SSH; weekly otherwise.
- **Where.** Any reachable SSH host. Useless when sshd is disabled.

#### 6. Privilege escalation paths

- **What.** Lists `wheel` group members, `sudoers` `NOPASSWD` entries,
  `!authenticate` (auth bypass), accounts with empty `/etc/shadow` password
  fields.
- **Why.** A single `NOPASSWD: ALL` for an old account is a full local
  privilege bypass.
- **When.** Every run. Especially after restoring `/etc/sudoers.d/` from a
  backup or installing third-party packages that drop sudoers files.
- **Where.** All multi-user systems.

#### 7. Account hygiene **[v2 NEW]**

- **What.** Detects duplicate UID 0 (anything other than `root`), `/etc/passwd`
  entries with empty fields, password aging via `chage`, and stale accounts
  (no login in N days from `lastlog`).
- **Why.** Duplicate UID 0 is rare but catastrophic; stale accounts compound
  attack surface.
- **When.** Monthly is sufficient on a single-user workstation; weekly on
  shared hosts.
- **Where.** Multi-user / shared-login hosts most of all.

#### 8. Sensitive-file permissions

- **What.** World-writable file scan, SUID/SGID binary census, `find`
  outliers in `/etc`, `/usr/local`, `/opt`.
- **Why.** A config file inadvertently `chmod 0666`'d during debugging can
  remain so for years.
- **When.** Every run. Especially after installing packages from outside the
  Fedora repos (RPM Fusion is fine; random `.rpm` from the web isn't).
- **Where.** All hosts.

#### 9. Security advisories (dnf updateinfo)

- **What.** Pulls `dnf updateinfo list --security` and breaks counts down by
  severity (Critical / Important / Moderate / Low).
- **Why.** Distinguishes "you have updates" from "you have **security**
  updates" — the latter has a much shorter SLA.
- **When.** Whenever you'd consider postponing an update. Critical advisories
  should drive same-day patching.
- **Where.** All hosts. Requires network.

#### 10. Kernel hardening (sysctl) **[v2 NEW]**

- **What.** Runtime audit of 23 sysctls covering IP forwarding, SYN cookies,
  reverse-path filter, source-route rejection, ICMP redirect handling, kernel
  pointer hiding (`kptr_restrict=2`), `dmesg_restrict`, `yama.ptrace_scope`,
  ASLR, `kexec_load_disabled`, `unprivileged_bpf_disabled`, and the
  `fs.protected_*` family.
- **Why.** The kernel ships sane defaults *for servers*; a workstation can
  tighten further (e.g. `kernel.kptr_restrict=2`) without breaking anything.
- **When.** After installing a custom kernel, after `sysctl --system` reload,
  or as part of a hardening review.
- **Where.** All hosts.

#### 11. Mount-option hardening **[v2 NEW]**

- **What.** Verifies `nodev`, `nosuid` (and `noexec` where applicable) on
  `/tmp`, `/var/tmp`, `/home`, `/dev/shm`.
- **Why.** Standard CIS-style hardening; prevents trivial setuid escalation
  via tmpfs and limits exec-from-tmp malware.
- **When.** Once after install, then any time `/etc/fstab` changes.
- **Where.** All hosts. On modern Fedora the defaults are usually OK for
  `/dev/shm` and `/tmp` (tmpfs); `/home` rarely has these by default.

#### 12. Boot integrity (Secure Boot / TPM / kernel cmdline) **[v2 NEW]**

- **What.** `mokutil --sb-state` (or direct EFI variable read), TPM 2.0
  presence at `/sys/class/tpm/tpm0`, kernel cmdline scan for `mitigations=off`,
  `selinux=0`, `audit=0`, `enforcing=0`.
- **Why.** A hand-edited GRUB cmdline (especially `mitigations=off` to claw
  back CPU performance) is a hidden security regression that disappears from
  any other audit.
- **When.** After BIOS updates, after kernel cmdline edits.
- **Where.** Modern hardware (UEFI). Pre-2014 BIOS-only systems lack Secure
  Boot and TPM 2.0.

#### 13. Disk encryption (LUKS) **[v2 NEW]**

- **What.** Enumerates `crypto_LUKS` block devices via `lsblk`, parses
  `/etc/crypttab`, lists mounted persistent filesystems not covered by LUKS.
- **Why.** A laptop with `/home` on LUKS but `/var/log` unencrypted will leak
  history, auth logs, and journal entries to anyone who removes the disk.
- **When.** Once after install; after adding any new disk.
- **Where.** **Laptops most of all.** Less critical for desktops in a secured
  premises.

#### 14. System file integrity (`rpm -Va`) **[v2 NEW]**

- **What.** Runs `rpm -Va`, classifies entries (config-only, mode-changed,
  digest-changed, missing). Specifically warns when a **non-config** file's
  digest has changed (which usually means tampering or manual editing).
- **Why.** A baseline alternative to AIDE; catches `/usr/bin/<x>` digest
  drift caused by manual replacement (e.g. a debugging-session forgotten
  `cp`).
- **When.** Monthly is plenty on a stable system; weekly on systems with heavy
  third-party install activity.
- **Where.** All hosts.

#### 15. Audit daemon (`auditd`) **[v2 NEW]**

- **What.** Confirms `auditd` is active and reports the number of loaded rules
  (`auditctl -l`).
- **Why.** Many compliance regimes (PCI, HIPAA, even casual "I want to know
  what changed") depend on auditd. A 0-rules auditd is functionally off.
- **When.** Every run on regulated systems.
- **Where.** Servers and engineering workstations subject to compliance;
  optional on pure end-user laptops.

#### 16. Time synchronization **[v2 NEW]**

- **What.** Detects active time-sync service (`chronyd` /
  `systemd-timesyncd` / `ntpd`); for `chronyd`, parses `chronyc tracking`
  and warns on `> 1.0 s` system-clock offset.
- **Why.** Significant clock drift breaks Kerberos, TLS validity windows,
  log correlation, and `at` / `cron` semantics.
- **When.** Every run.
- **Where.** All hosts; most acutely felt on VMs and dual-boot setups.

#### 17. Intrusion defense (USBGuard, fail2ban, AIDE)

- **What.** Service-state probes for `usbguard`, `fail2ban`, plus AIDE
  database presence/age at `/var/lib/aide/aide.db`.
- **Why.** These are opt-in defenses; the audit makes their absence visible
  and quantifies it (e.g. "AIDE DB is 380 days old → effectively useless").
- **When.** Quarterly review.
- **Where.** Hosts where you've decided to invest in these tools.

#### 18. Flatpak permission audit **[v2 NEW]**

- **What.** Walks installed Flatpaks (`flatpak list --app`) and inspects each
  manifest for `--filesystem=host`, `--filesystem=home`, `--share=network`,
  `--device=all` overrides.
- **Why.** Flatpak's sandbox is only as good as the manifest; an app that
  asked for `--filesystem=host` is essentially un-sandboxed.
- **When.** After installing or updating Flatpaks.
- **Where.** Workstations that rely on Flathub for daily-driver apps.

#### 19. Container runtime (Podman / Docker)

- **What.** Detects podman / docker presence, lists rootful vs rootless
  contexts, flags Docker socket world-writable.
- **Why.** A `chmod 0666 /var/run/docker.sock` is a full root escalation; a
  rootful Podman container with `--privileged` is the same problem.
- **When.** Whenever you start using containers on the host.
- **Where.** Engineering workstations.

#### 20. Cron / at / systemd timers

- **What.** Lists all enabled timers, all `cron.*` entries (system + user),
  any `atq` queue.
- **Why.** Persistence mechanisms hide here; an old cronjob that
  `curl|sh`-installs an updater is a textbook supply-chain footgun.
- **When.** Every run.
- **Where.** All hosts.

#### 21. Recent activity (last logins, privileged commands)

- **What.** `last -n 20`, `journalctl -u sudo` recent entries, `wtmp` summary.
- **Why.** Quick situational-awareness pass — answers "who else has been on
  this box recently?".
- **When.** Every run.
- **Where.** All hosts; especially shared / remote-accessible ones.

---

## 2. `fedora_update_manager.sh`

### Overview

A unified update-lifecycle controller. Wraps `dnf upgrade`, `flatpak update`,
`fwupdmgr update`, kernel-retention cleanup, dnf history audit, and an
8-section non-interactive **health probe** suitable for cron.

### Usage

```bash
# Interactive 9-item menu
sudo ./fedora_update_manager.sh

# Non-interactive: produce an 8-section health report and exit
sudo ./fedora_update_manager.sh --health-check

# Help
./fedora_update_manager.sh --help
```

### Deep Dive — menu options

#### 1. Health Check (`--health-check`)

- **What.** Eight read-only probes: dnf metadata age, broken dependencies
  (`dnf check`), distro-sync drift, retained-kernel count, journal disk usage,
  recent failed transactions, mirror reachability, and pending update count
  with security breakdown.
- **Why.** Exits cleanly with the full state of the package layer in one shot
  — perfect for a weekly cron summary email.
- **When.** Daily or weekly via cron / systemd timer.
- **Where.** All hosts. The mirror probe is the most useful on portable
  machines that move between geographies.

#### 2. Routine Update

- **What.** `dnf upgrade --refresh`, then offers `flatpak update` and
  `fwupdmgr refresh && fwupdmgr update`. Detects if a reboot is required
  (`/var/run/reboot-required` or kernel/glibc/systemd in upgrade list).
- **Why.** The "Tuesday morning patch" workflow consolidated into one prompt
  chain with reboot detection.
- **When.** Weekly. The reboot-required signal is the actionable payoff.
- **Where.** All hosts.

#### 3. Security-only Update

- **What.** `dnf upgrade --security` — installs **only** packages with a
  security advisory.
- **Why.** Catches up on Critical / Important advisories without the churn of
  unrelated minor updates. Useful when you want to hold your kernel back
  but still patch userland.
- **When.** Whenever a Critical advisory drops and you're not ready for a
  full upgrade.
- **Where.** Production-like workstations where stability matters more than
  feature velocity.

#### 4. Firmware Update

- **What.** `fwupdmgr refresh` then `fwupdmgr get-updates` then optional
  `fwupdmgr update` with reboot.
- **Why.** Vendor-shipped UEFI / SSD / dock firmware updates fix real
  security and stability bugs (Intel ME, NVMe FW, USB-C dock controllers).
- **When.** Monthly check; act immediately when LVFS pushes a CVE-tracked
  firmware (e.g. Intel CSME advisories).
- **Where.** Modern laptops (ThinkPads, Dells, Frameworks). Custom-built
  desktops often have minimal LVFS coverage.

#### 5. Cleanup Old Kernels

- **What.** Uses `dnf-utils` (`dnf repoquery --installonly --latest-limit=-3`)
  to enumerate all but the N most-recent kernels, then `dnf remove` them.
- **Why.** `/boot` is small (often 600 MB on a default partition); 6+
  retained kernels will fill it and break the next dnf upgrade.
- **When.** When `/boot` usage > 70%.
- **Where.** Workstations with a separate `/boot` partition (the default).

#### 6. dnf History (audit & rollback)

- **What.** `dnf history list --reverse` for the last 50 transactions; offers
  `history info ID` and `history undo ID`.
- **Why.** Rollback is one of dnf5's most under-used features. When a kernel
  upgrade breaks NVIDIA, this is your fastest path back.
- **When.** **Immediately after** anything breaks following an update.
- **Where.** All hosts. Use with care: `history undo` of a transaction with
  intervening updates is non-trivial.

#### 7. Major Upgrade (Fedora N → N+1)

- **What.** Walks the full `dnf upgrade --refresh && dnf system-upgrade
  download --releasever=N+1 && dnf system-upgrade reboot` flow with safety
  prompts at each step.
- **Why.** Codifies the canonical upstream upgrade path so you don't
  hand-type commands at 11 pm and get a half-upgraded system.
- **When.** Once per Fedora release (twice a year), and only after backing up
  `/home` and a current `dnf history list`.
- **Where.** Workstations that aren't pinned to a specific release.

#### 8. Configure Unattended Updates (`dnf-automatic`)

- **What.** Installs `dnf-automatic`, edits `/etc/dnf/automatic.conf` to one
  of three modes (default / security-only / download-only-no-install) — all
  via grep-guarded `sed -i -E` so re-running is a no-op — then enables
  `dnf-automatic.timer`.
- **Why.** Headless / always-on workstations benefit from automatic security
  patching; this lets you decide *which* level of automation.
- **When.** Once per host.
- **Where.** Always-on desktops / home servers. **Avoid on laptops** where
  unattended kernel installs can interrupt suspend/resume cycles.

#### 9. Quit

Self-explanatory — but note that the script never modifies state on
script-exit; you can quit at any prompt safely.

---

## 3. `systemcare_pro.sh`

### Overview

The general-purpose **maintenance & diagnostics console**. 9 modules split
between read-only audits (Storage / Performance / System Info / Network /
Services / Logs / FS health) and one safe-cleanup module (Storage Cleanup).
Module 9 bundles all read-only modules into a single timestamped report file.

### Usage

```bash
# Interactive 9-module menu
sudo ./systemcare_pro.sh

# Non-interactive: run all read-only modules and write a timestamped report
sudo ./systemcare_pro.sh --report

# Non-interactive: run all read-only modules to stdout (no file)
sudo ./systemcare_pro.sh --audit-only

# Help
./systemcare_pro.sh --help
```

Reports land at: `/var/log/systemcare/systemcare-report-YYYYMMDD-HHMMSS.txt`
(ANSI stripped, mode 0750).

### Deep Dive — modules

#### 1. Storage Audit (read-only deep scan)

- **What.** `df -hT`, top-20 largest files (`find -xdev -printf '%s\t%p\n'`),
  top-20 largest directories (`du -xB1 | sort -rn | head -n20`), per-FS
  inode usage, `/var` subdirectory breakdown, journal disk consumption,
  `/tmp` & `/var/tmp` age scan.
- **Why.** Disk-full incidents on Fedora are rarely about user data — they're
  about runaway logs, abandoned coredumps, podman volumes, or `/var/cache/dnf`.
  This module pinpoints the actual culprit in seconds.
- **When.** When `df` shows > 80%, or as part of monthly preventive care.
- **Where.** All hosts.

#### 2. Storage Cleanup (safe maintenance)

- **What.** `dnf clean all`, `journalctl --vacuum-time=14d` &
  `--vacuum-size=500M`, coredump prune via `coredumpctl`, archived-log delete
  (`/var/log/*.gz` older than 30 days), ABRT spool prune,
  `flatpak uninstall --unused`, trash + thumbnails clear.
- **Why.** Each operation is individually safe and idempotent; together they
  routinely free 1-5 GB on a typical workstation.
- **When.** Monthly; immediately when `df` < 1 GB free.
- **Where.** All hosts. The trash/thumbnail step is desktop-only by nature.

#### 3. Performance Audit (CPU / RAM / I/O)

- **What.** `top`-equivalent snapshots, top-20 by RAM, top-20 by CPU,
  Pressure Stall Information (`/proc/pressure/{cpu,memory,io}`), CPU
  governor + frequency, `vmstat 1 5`, `iostat -xy 1 3` (if `sysstat`).
- **Why.** PSI is the modern, low-overhead way to quantify "is the system
  actually under pressure right now?" — much more reliable than load average
  on cgroup-v2 systems.
- **When.** When the user reports lag; baseline once a quarter.
- **Where.** All hosts.

#### 4. System Information

- **What.** `uname -a`, `/etc/os-release`, CPU model, RAM total, GPU(s) via
  `lspci`, NVMe SMART quick view, battery summary via `upower`, TPM
  presence, virt-detect (`systemd-detect-virt`).
- **Why.** Fast inventory — useful when filing a bug, comparing two machines,
  or onboarding a new workstation.
- **When.** Anytime; especially before contacting vendor support.
- **Where.** All hosts.

#### 5. Network Diagnostics **[v2 NEW]**

- **What.** Interface status (`ip -br addr`), routing (`ip route`), default
  gateway reachability (`ping -c3`), DNS resolver list (`resolvectl`),
  external resolution (`getent hosts`), open sockets (`ss -tunlp`), firewalld
  zones, NetworkManager active connection summary.
- **Why.** "Internet is broken" is rarely "internet is broken" — it's DNS,
  default route, firewall zone, or a captive portal. This module drills
  through them in order.
- **When.** First step of any connectivity troubleshooting.
- **Where.** All hosts; **most useful on laptops** that move between Wi-Fi
  networks (captive portals, ZTNA agents, VPNs).

#### 6. Service Health Check **[v2 NEW]**

- **What.** `systemctl list-units --failed`, `systemctl list-unit-files
  --state=masked`, `systemd-analyze blame` (top 20 slowest), recent service
  crashes from `journalctl -p err`, `coredumpctl list -1`.
- **Why.** A failed unit lurking in `systemctl --failed` is the classic
  "everything seems fine but X doesn't work" cause; this surfaces them all.
- **When.** Whenever something feels off; weekly.
- **Where.** All hosts.

#### 7. Log Analysis **[v2 NEW]**

- **What.** Top errors of the boot (`journalctl -p err -b`), OOM events
  (`journalctl -k | grep -i 'killed process'`), kernel oopses
  (`journalctl -k -p err`), top noisiest units by message count.
- **Why.** A noisy unit or a hidden OOM kill explains a huge percentage of
  "performance got worse this week" complaints.
- **When.** As part of any incident review; weekly.
- **Where.** All hosts.

#### 8. Filesystem Health **[v2 NEW]**

- **What.** SMART quick check (`smartctl -H` for each disk), btrfs scrub
  status (`btrfs scrub status`), ext4 reserved-blocks percentage, inode
  saturation per FS, mount-time of each FS.
- **Why.** Btrfs corrupts silently if scrub isn't run; ext4 with 0% reserved
  blocks for root will corrupt the moment the disk fills.
- **When.** Monthly. Btrfs scrub itself should be on a weekly timer
  (`btrfs.timer`) — this module confirms that.
- **Where.** All hosts. **Critical** on btrfs-on-root (Fedora's default).

#### 9. Diagnostic Report (read-only bundle)

- **What.** Re-runs modules 1, 3, 4, 5, 6, 7, 8 in `BATCH_MODE=1`, strips
  ANSI, tees the entire result to
  `/var/log/systemcare/systemcare-report-*.txt`. Also runs in
  `--report` non-interactive mode.
- **Why.** A single attachment to send to support; or a baseline you can
  diff against next week.
- **When.** Before opening a vendor ticket; before/after major changes.
- **Where.** All hosts.

---

## 4. `hardware_health_audit.sh`

### Overview

Read-only **hardware diagnostics**. 9 modules covering storage health (SMART
+ NVMe), thermals, battery, firmware advisories, RAM integrity (EDAC + MCE +
per-DIMM SMBIOS), CPU vulnerabilities, GPU, PCIe + USB bus, and DMI
inventory. Module 10 bundles everything to a timestamped report file.

### Usage

```bash
# Interactive run with on-demand tool installation
sudo ./hardware_health_audit.sh

# Non-interactive full audit, write report file, no install prompts
sudo ./hardware_health_audit.sh --report --no-install

# Quick variant: skip slow checks (long SMART self-tests)
sudo ./hardware_health_audit.sh --quick

# Help
./hardware_health_audit.sh --help
```

Reports land at:
`/var/log/hardware_health/hardware-health-report-YYYYMMDD-HHMMSS.txt`.

Optional environment toggle:

| Env var | Effect |
|---|---|
| `BATCH_MODE=1` | Never prompt, never auto-install. |
| `SMART_SHORT_TEST=1` | Queue a `smartctl -t short` per disk before reading the self-test log. |

### Deep Dive — modules

#### 1. Storage Health (SMART + NVMe)

- **What.** `lsblk -d` with rotational classification, full SATA/SAS SMART
  via `smartctl -A`, self-test log via `-l selftest`, error log via
  `-l error`, hard fails on non-zero `Reallocated_Sector_Ct` /
  `Current_Pending_Sector`. NVMe: `nvme smart-log` for `power_on_hours`,
  `data_units_written`, `data_units_read`, `percentage_used`,
  plus `nvme error-log` peek.
- **Why.** A drive's SMART self-test log is the strongest **leading
  indicator** of impending failure — far stronger than current SMART
  attributes alone. NVMe's `percentage_used` (write-endurance counter)
  similarly predicts wear-out.
- **When.** Monthly is fine for healthy drives; immediately when SMART starts
  flagging.
- **Where.** All hosts with persistent storage. The self-test queue
  (`SMART_SHORT_TEST=1`) is laptop-friendly (5-10 min) but skip on busy
  desktops during work hours.

#### 2. Thermal Check (lm_sensors + per-core + NVMe)

- **What.** `sensors` summary, per-CPU-core temps, fan RPM count, NVMe drive
  thermals from `/sys/class/nvme/nvme*/hwmon*/temp*_input` (warns ≥75 °C),
  Intel CPU thermal-throttle counter from `core_throttle_count`.
- **Why.** A consistently throttling CPU is the silent
  "my-laptop-feels-slow" cause; a hot NVMe will throttle write speed by 80%.
- **When.** Whenever performance feels off; quarterly baseline.
- **Where.** All hosts; **laptops most of all** (poor airflow, dust).

#### 3. Battery Health (upower)

- **What.** `upower -i /org/freedesktop/UPower/devices/battery_*` parses
  capacity %, energy-full vs energy-full-design, **cycle count grading**
  (< 500 PASS, ≥ 500 WARN, ≥ 1000 FAIL), AC adapter `online`/`offline`
  state, vendor charge-stop threshold, time-to-empty / time-to-full.
- **Why.** Manufacturers spec battery lifetime in cycle count; surfacing the
  raw cycle number with thresholds turns a vague "battery feels worse" into a
  decision.
- **When.** Quarterly battery health review.
- **Where.** **Laptops only.** Module silently degrades on desktops with no
  battery.

#### 4. Firmware Updates (`fwupdmgr` + HSI grading)

- **What.** `fwupdmgr refresh` + `fwupdmgr get-devices` + `get-updates`,
  full HSI (Host Security ID) parse with per-level pass/warn/fail grading,
  BIOS vendor / version / date from DMI, UEFI-vs-Legacy from
  `/sys/firmware/efi`, Secure Boot via `mokutil --sb-state`, TPM version +
  manufacturer.
- **Why.** HSI is the modern "is your firmware actually secure?" score —
  it's far more honest than vendor marketing claims.
- **When.** Monthly check; act immediately on advisories.
- **Where.** All hosts with LVFS coverage (most modern laptops; some
  custom-built desktops).

#### 5. RAM Integrity (EDAC + MCE + per-DIMM SMBIOS)

- **What.** EDAC counter walk under `/sys/devices/system/edac/mc/mc*/`
  (correctable / uncorrectable counts), recent MCE events from `dmesg`,
  per-DIMM SMBIOS dump via `dmidecode -t 17` (locator, size, type, speed,
  manufacturer, part number; counts populated vs total slots).
- **Why.** A single uncorrectable ECC event is a hardware-replacement
  trigger; even correctable counts > 100/day predict failure.
- **When.** When the system has random crashes; quarterly baseline.
- **Where.** Workstations with ECC RAM (Threadripper Pro, Xeon, EPYC). On
  consumer DDR5 platforms `dmidecode -t 17` still gives a useful inventory
  even without ECC.

#### 6. CPU Health **[v2 NEW]**

- **What.** `lscpu` model facts, microcode revision from
  `/proc/cpuinfo`, per-core governor detection, min/max/current freq from
  cpufreq sysfs, **full vulnerability matrix** from
  `/sys/devices/system/cpu/vulnerabilities/*` (warns on `Vulnerable*`
  entries), SMT state, load-vs-cores ratio.
- **Why.** Surfaces missing microcode updates (a common Fedora-after-firmware
  -update gap), unmitigated Spectre/Meltdown variants, and silent
  performance regressions from `mitigations=off` accidentally landing in
  GRUB.
- **When.** After kernel upgrades, after `microcode_ctl` updates, after BIOS
  updates.
- **Where.** All hosts.

#### 7. GPU Health **[v2 NEW]**

- **What.** `lspci` enumeration of all GPUs, NVIDIA via `nvidia-smi`
  (temp / util / power / throttle reasons / ECC), AMD via
  `/sys/class/drm/card*/device/hwmon/*` (temp, power, busy_percent, VRAM).
- **Why.** GPU thermal throttling is rampant on dust-clogged
  systems; surfacing it definitively saves hours of "is it the drivers or
  the hardware?".
- **When.** When games / CUDA jobs feel slower than they should.
- **Where.** All hosts with discrete GPUs; iGPU paths are also covered for
  Intel/AMD APUs.

#### 8. PCIe & USB Bus **[v2 NEW]**

- **What.** Parses `lspci -vv` for `LnkSta:` per device (link speed and
  width), AER `CESta` / `UESta` flag detection, PCIe AER counters from
  `/sys/bus/pci/devices/*/aer_dev_*`, USB device tree via `lsusb`, USB error
  events from `dmesg`.
- **Why.** A PCIe NVMe negotiating Gen 3 x2 instead of Gen 4 x4 is an
  invisible 75% performance loss; AER errors are invisible until you look.
- **When.** When measured I/O performance doesn't match spec; after
  rearranging hardware.
- **Where.** Workstations and gaming rigs especially; less actionable on
  laptops where slot configuration is fixed.

#### 9. System Inventory (DMI)

- **What.** `dmidecode -t system`, BIOS info, baseboard/chassis info,
  UEFI-vs-Legacy detection.
- **Why.** Human-readable inventory in one place — useful for ticket
  attachments and asset tracking.
- **When.** Once after install; whenever opening a hardware support ticket.
- **Where.** All hosts.

#### 10. Diagnostic Report (`--report`)

- **What.** Bundles modules 1–9 in `BATCH_MODE=1`, strips ANSI, tees to
  `/var/log/hardware_health/hardware-health-report-*.txt`.
- **Why.** A single artifact to send to a vendor or to baseline against the
  next quarterly run.
- **When.** Before warranty claims, after major config changes.
- **Where.** All hosts.

---

## Recommended Cadence

| Cadence | Action |
|---|---|
| **Daily (cron)** | `fedora_update_manager.sh --health-check` |
| **Weekly (cron)** | `fedora_security_audit.sh -o /var/log/security-$(date +%F).txt` |
| **Weekly (manual)** | `fedora_update_manager.sh` (option 2: Routine Update) |
| **Monthly** | `systemcare_pro.sh --report` and `hardware_health_audit.sh --report` |
| **Quarterly** | Full review of all 4 reports; firmware update; clean dust filters |
| **As needed** | `--audit-only`, `--health-check`, individual menu options for triage |

### Example: weekly cron

```cron
# /etc/cron.weekly/fedora-toolkit
0 3 * * 0  root  /usr/local/bin/fedora_security_audit.sh -o /var/log/security-$(date +\%F).txt
0 4 * * 0  root  BATCH_MODE=1 /usr/local/bin/systemcare_pro.sh --report
0 5 1 * *  root  BATCH_MODE=1 /usr/local/bin/hardware_health_audit.sh --report --no-install
```

(or, equivalently, drop a systemd `.service` + `.timer` pair into
`/etc/systemd/system/`).

---

## Troubleshooting

### "This script must be run as root."

All four scripts hard-fail without `EUID == 0`. Use `sudo`.

### "Distribution does not look Fedora-like."

The script reads `/etc/os-release` for `ID=fedora` (or `ID_LIKE=fedora`). On a
strict distro mismatch, the script bails. The `fedora_security_audit.sh`
script will continue with reduced fidelity on RHEL-likes; the others are
dnf5-specific.

### `--report` writes the file but it's empty / truncated

Verified fixed in this release; previously `tee >(sed ... > FILE)` could race.
If you reproduce a truncation, file an issue with the exact invocation.

### `dmidecode` errors on a VM

Expected — VMs often have minimal SMBIOS. The hardware-health and
security-audit scripts both degrade gracefully when `dmidecode` returns
empty.

### Reports keep accumulating

Each `--report` run writes a new timestamped file; old reports are never
deleted automatically. Use `find /var/log/{systemcare,hardware_health} -name
'*.txt' -mtime +90 -delete` if needed.

### `nvidia-smi` not present

Expected on AMD / Intel systems. The GPU module falls through to
`/sys/class/drm/` for AMD/Intel and reports "no NVIDIA tools" as info, not a
warning.

### shellcheck shows warnings on a fork

The shipped scripts pass `shellcheck -S style` (strictest level) with zero
warnings. Custom edits should keep that bar.

---

## License & Source

- **License:** MIT (see `LICENSE`).
- **Repo:** https://github.com/rssaadb1r/fedora-toolkit
- **Issues / PRs:** Welcome — please include the script version (top of each
  file) and Fedora release in any bug report.
