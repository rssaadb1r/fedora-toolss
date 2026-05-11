# fedora-toolkit

A power-user toolkit for **Fedora Workstation 41+ (dnf5)** — five idempotent, well-formatted, interactive Bash scripts that cover the full post-install lifecycle. The four audit / maintenance scripts ship at **v2.0** with deeply expanded checks, non-interactive modes (`--report`, `--audit-only`, `--health-check`, `--quick`), and persistent timestamped report files.

| Script | Version | What it does |
|---|---|---|
| [`fedora_postinstall.sh`](./fedora_postinstall.sh) | v2.0 | "Top 20" post-install best practices in 6 confirm-per-phase blocks: DNF tuning, full upgrade, firmware (LVFS), RPM Fusion, Flathub, full ffmpeg + multimedia codecs, hardware video acceleration (VAAPI), better fonts (MS core, Noto, IBM Plex, JetBrains Mono), modern CLI (ripgrep/fd/bat/eza/fzf/btop/…), `@development-tools`, podman + distrobox + toolbox, network/sysadmin toolkit, GNOME Tweaks + Extension Manager + dconf-editor, fontconfig sub-pixel rendering, sensible GNOME defaults via `gsettings`, inotify watch limit, journal size cap, weekly `fstrim.timer`, faster boot (`NetworkManager-wait-online` off, GRUB timeout 2s), cleanup. |
| [`fedora_security_audit.sh`](./fedora_security_audit.sh) | v2.0 | Read-only security posture audit, **21 sections**: SELinux state + booleans + denials, firewalld zones/services, sysctl kernel hardening (23 knobs), mount-option hardening (nodev/nosuid/noexec on /tmp /var/tmp /home /dev/shm), SSH hardening, account hygiene (UID 0 dups, empty passwords, password aging), brute-force evidence (failed-login parsing), Secure Boot + TPM, audit daemon, AIDE/file-integrity, USBGuard, fail2ban, sudoers/PAM, listening sockets, world-writable & SUID/SGID outliers, Flatpak permission audit, time-sync drift, dnf transaction baseline, available security advisories. |
| [`fedora_update_manager.sh`](./fedora_update_manager.sh) | v2.0 | 9-item menu: full system update with reboot detection, security-only mode, kernel cleanup (`dnf-utils`-aware), flatpak + firmware updates, **`--health-check`** non-interactive 8-section health probe (dnf metadata age, broken deps, retained kernels, journal size, etc.), update-history audit, mirror diagnostics. |
| [`systemcare_pro.sh`](./systemcare_pro.sh) | v2.0 | 9-item menu: storage audit (top files/dirs, inodes, /var breakdown, journal disk usage), storage cleanup (dnf cache, journal vacuum, coredumps, archived logs, ABRT spool, Flatpak orphans, trash, thumbs), performance audit (top RAM/CPU, **PSI**, governor, iostat), system info (GPU, NVMe SMART, battery, TPM, virt detection), **network diagnostics** (interfaces, DNS, ping, ss, firewalld), **service health** (failed/masked, slow boot, recent crashes), **log analysis** (errors, OOM, kernel oopses, noisy units), **filesystem health** (SMART, btrfs scrub, inodes, ext4 reserved %), **diagnostic report** (bundles all read-only modules to a timestamped file). `--report` and `--audit-only` non-interactive modes. |
| [`hardware_health_audit.sh`](./hardware_health_audit.sh) | v2.0 | 9 sections + report bundler: storage (smartctl + nvme-cli; selftest log, error log, reallocated/pending sectors, NVMe `data_units_written`, `power_on_hours`), thermals (lm_sensors + per-core + NVMe hwmon + Intel `core_throttle_count`), battery (upower; **cycle-count grading**: <500 PASS / ≥500 WARN / ≥1000 FAIL, AC online state, vendor charge-stop thresholds), firmware (`fwupdmgr` + **HSI level grading** + BIOS version + Secure Boot + TPM version), RAM (EDAC + dmesg/MCE + **per-DIMM SMBIOS** via `dmidecode -t 17`), **CPU health** (governor, freq, microcode, full vuln matrix, SMT), **GPU health** (NVIDIA via `nvidia-smi`; AMD via `/sys/class/drm`), **PCIe & USB bus** (link speed/width, AER counters, USB error events), **DMI inventory**. `--report`, `--quick`, `--no-install` non-interactive flags. |

## Quick start

```bash
git clone https://github.com/rssaadb1r/fedora-toolkit.git
cd fedora-toolkit
chmod +x *.sh

# Recommended order on a fresh install:
sudo ./fedora_postinstall.sh        # one-time: bring the system up to spec
sudo ./hardware_health_audit.sh     # one-time: verify hardware is healthy
sudo ./fedora_security_audit.sh     # periodic: read-only posture report

# Routine maintenance:
sudo ./fedora_update_manager.sh     # weekly: upgrade + flatpak + firmware
sudo ./systemcare_pro.sh            # monthly: cache/log cleanup
```

## Design principles

All five scripts follow the same conventions so the suite feels cohesive:

- **Idempotent.** Re-running any script is safe and is a no-op for work already done. Config edits use grep-guards before writing; package installs use `rpm -q` checks; systemd state changes use `is-enabled`/`is-active` checks.
- **Non-fatal error handling.** `set -E` + `trap ERR` warns on a failed command instead of aborting the whole run, so a single missing optional package never sinks the rest of the work. Genuinely critical preconditions (no root, wrong distro) hard-fail with a clear message.
- **Interactive but scriptable.** Every destructive phase is gated by a `[Y/n]` prompt; declining a phase logs `[SKIP]` and continues. Output respects `NO_COLOR=1` and auto-disables colors on non-TTY for clean log capture.
- **Real-Fedora-44 verified.** The post-install script in particular was tested inside a `fedora:latest` (F44, dnf5) container — all dnf group syntax, RPM Fusion package names, and mesa/codec paths reflect the current state of Fedora 44.
- **Well-commented.** Every step explains *why* it exists, not just *what* it does — useful for learning Fedora internals and for adapting the scripts to your own taste.

## Compatibility

| | Fedora 40 (dnf4) | Fedora 41+ (dnf5) | Other distros |
|---|---|---|---|
| Post-install | ⚠️ partial — F41+ syntax | ✅ tested on F44 | ❌ Fedora-only |
| Security audit | ✅ | ✅ | ⚠️ may work on RHEL/Alma/Rocky |
| Update manager | ✅ | ✅ | ❌ dnf-specific |
| System care | ✅ | ✅ | ⚠️ paths may differ |
| Hardware audit | ✅ | ✅ | ✅ (no dnf dependencies for the audit itself) |

## Requirements

- Fedora Workstation 41+ (Fedora 44 is the primary test target).
- Root privileges (each script self-checks via `EUID == 0`).
- Internet access for package installs and LVFS firmware refresh.

## Validation

All five scripts pass:

- `bash -n` (syntax check) — clean.
- `shellcheck -S style` (strictest level) — zero warnings.
- **Fedora 44 container test** (`fedora:latest`, confirmed `Fedora release 44 (Forty Four)`) — every script was executed end-to-end inside a `fedora:44` container; each module degrades gracefully when system tools are missing, and overall exit code is 0.
- **Idempotency review** — every state-changing operation (config edits, package installs, journal vacuum, find-delete) converges to a fixed point on the second run.

### v2 size growth

| Script | v1 lines | v2 lines | New / expanded modules |
|---|---:|---:|---|
| `fedora_postinstall.sh` | 871 | 863 | F44/dnf5 patches; SC2015 cleanup |
| `fedora_security_audit.sh` | 637 | 1399 | 7 → 21 sections (kernel hardening, mount opts, brute-force, Secure Boot/TPM, audit daemon, Flatpak perms, time drift, more) |
| `fedora_update_manager.sh` | 407 | 1084 | 2-item → 9-item menu (`--health-check`, mirrors, journal, kernel retention) |
| `systemcare_pro.sh` | 518 | 1161 | 4-item → 9-item menu (network, services, logs, FS health, diagnostic report) |
| `hardware_health_audit.sh` | 699 | 1380 | 5 → 9 modules + report bundler (CPU vulns, GPU, PCIe AER, per-DIMM SMBIOS) |

### Persistent reports

Non-interactive modes write timestamped, ANSI-stripped plaintext reports to:

- `fedora_security_audit.sh` → stdout (pipe-capturable)
- `fedora_update_manager.sh --health-check` → stdout
- `systemcare_pro.sh --report` → `/var/log/systemcare/systemcare-report-YYYYMMDD-HHMMSS.txt`
- `hardware_health_audit.sh --report` → `/var/log/hardware_health/hardware-health-report-YYYYMMDD-HHMMSS.txt`

All four audit/maintenance scripts honor `BATCH_MODE=1` (skip prompts, never auto-install) and `NO_COLOR=1`.

## License

MIT — see [`LICENSE`](./LICENSE).
