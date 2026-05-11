#!/usr/bin/env python3
"""
Passive System State Backup & Restore for Fedora Linux.

Backs up user-selected workstation state into one JSON manifest and restores it
in explicit, confirm-before-run phases.
"""

from __future__ import annotations

import argparse
import datetime as dt
import getpass
import json
import os
import pwd
import shutil
import socket
import subprocess
import sys
from pathlib import Path
from typing import Any


MANIFEST_DEFAULT = "fedora_state_manifest.json"

DOTFILES_DEFAULT = [
    "~/.bashrc",
    "~/.bash_profile",
    "~/.bash_aliases",
    "~/.profile",
    "~/.zshrc",
    "~/.config/fish/config.fish",
    "~/.chromaterm.yml",
    "~/.config/terminator/config",
    "~/.config/starship.toml",
    "~/.gitconfig",
    "~/.tmux.conf",
    "~/.vimrc",
    "~/.config/nvim/init.lua",
    "~/.config/nvim/init.vim",
    "~/.ssh/config",
]


class Color:
    BLUE = "\033[94m"
    GREEN = "\033[92m"
    YELLOW = "\033[93m"
    RED = "\033[91m"
    RESET = "\033[0m"
    BOLD = "\033[1m"


def info(message: str) -> None:
    print(f"{Color.BLUE}[INFO]{Color.RESET} {message}")


def success(message: str) -> None:
    print(f"{Color.GREEN}[OK]{Color.RESET} {message}")


def warning(message: str) -> None:
    print(f"{Color.YELLOW}[WARN]{Color.RESET} {message}")


def error(message: str) -> None:
    print(f"{Color.RED}[ERROR]{Color.RESET} {message}", file=sys.stderr)


def run_command(
    command: list[str],
    *,
    input_text: str | None = None,
    check: bool = False,
    capture: bool = True,
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        command,
        input=input_text,
        text=True,
        capture_output=capture,
        check=check,
    )


def command_exists(command: str) -> bool:
    return shutil.which(command) is not None


def sudo_prefix() -> list[str]:
    if os.geteuid() == 0:
        return []
    return ["sudo"]


def require_command(command: str) -> bool:
    if command_exists(command):
        return True
    warning(f"Command not found: {command}; skipping related operation.")
    return False


def require_sudo() -> bool:
    if os.geteuid() == 0:
        return True
    if not command_exists("sudo"):
        error("sudo is required for DNF operations but is not installed.")
        return False
    info("Checking sudo privileges...")
    try:
        run_command(["sudo", "-v"], check=True, capture=False)
        return True
    except subprocess.CalledProcessError:
        error("Unable to validate sudo privileges.")
        return False


def read_json(path: Path) -> dict[str, Any]:
    with path.open("r", encoding="utf-8") as handle:
        data = json.load(handle)
    if not isinstance(data, dict):
        raise ValueError("Manifest root must be a JSON object.")
    return data


def write_json(path: Path, data: dict[str, Any]) -> None:
    with path.open("w", encoding="utf-8") as handle:
        json.dump(data, handle, indent=2, sort_keys=True)
        handle.write("\n")


def sorted_unique(items: list[str]) -> list[str]:
    return sorted({item.strip() for item in items if item and item.strip()})


def invoking_user_home() -> tuple[str, Path]:
    sudo_user = os.environ.get("SUDO_USER")
    if sudo_user and sudo_user != "root":
        try:
            entry = pwd.getpwnam(sudo_user)
        except KeyError:
            warning(f"SUDO_USER={sudo_user!r} is not a local account; falling back to current user.")
        else:
            return entry.pw_name, Path(entry.pw_dir)

    try:
        entry = pwd.getpwuid(os.getuid())
    except KeyError:
        return getpass.getuser(), Path.home()
    return entry.pw_name, Path(entry.pw_dir)


def expand_user_path(raw_path: str, home: Path) -> Path:
    if raw_path == "~":
        return home
    if raw_path.startswith("~/"):
        return home / raw_path[2:]
    return Path(raw_path).expanduser()


def collect_dnf_userinstalled() -> list[str]:
    if not require_command("dnf"):
        return []

    commands = [
        ["dnf", "repoquery", "--userinstalled", "--qf", "%{name}"],
        ["dnf", "repoquery", "--userinstalled", "--queryformat", "%{name}"],
        ["dnf", "repoquery", "--userinstalled"],
    ]

    for command in commands:
        try:
            result = run_command(command)
        except OSError as exc:
            warning(f"Failed to run {' '.join(command)}: {exc}")
            continue

        if result.returncode != 0:
            stderr = result.stderr.strip()
            warning(f"DNF query failed: {' '.join(command)}{f' ({stderr})' if stderr else ''}")
            continue

        packages: list[str] = []
        for line in result.stdout.splitlines():
            value = line.strip()
            if not value:
                continue
            # Fallback repoquery output may be NEVRA-ish. Keep a package-ish token.
            value = value.split()[0]
            packages.append(value)

        packages = sorted_unique(packages)
        success(f"Collected {len(packages)} explicitly user-installed DNF packages.")
        return packages

    error("Could not collect DNF user-installed packages.")
    return []


def collect_flatpak_apps() -> list[str]:
    if not require_command("flatpak"):
        return []

    result = run_command(["flatpak", "list", "--app", "--columns=application"])
    if result.returncode != 0:
        warning(f"Flatpak list failed: {result.stderr.strip()}")
        return []

    apps = sorted_unique(result.stdout.splitlines())
    success(f"Collected {len(apps)} Flatpak applications.")
    return apps


def collect_pipx_apps() -> list[str]:
    if not require_command("pipx"):
        return []

    result = run_command(["pipx", "list", "--json"])
    if result.returncode != 0:
        warning(f"pipx list failed: {result.stderr.strip()}")
        return []

    try:
        data = json.loads(result.stdout or "{}")
    except json.JSONDecodeError as exc:
        warning(f"Could not parse pipx JSON output: {exc}")
        return []

    venvs = data.get("venvs", {})
    if not isinstance(venvs, dict):
        warning("Unexpected pipx JSON format; expected a 'venvs' object.")
        return []

    apps: list[str] = []
    for name, details in venvs.items():
        package_or_url = None
        if isinstance(details, dict):
            package_or_url = details.get("package_or_url")
            metadata = details.get("metadata")
            if package_or_url is None and isinstance(metadata, dict):
                main_package = metadata.get("main_package")
                if isinstance(main_package, dict):
                    package_or_url = main_package.get("package_or_url")
        apps.append(str(package_or_url or name))

    apps = sorted_unique(apps)
    success(f"Collected {len(apps)} pipx applications.")
    return apps


def collect_dconf_dump() -> str:
    if not require_command("dconf"):
        return ""

    result = run_command(["dconf", "dump", "/"])
    if result.returncode != 0:
        warning(f"dconf dump failed: {result.stderr.strip()}")
        return ""

    success("Collected dconf dump.")
    return result.stdout


def collect_dotfiles(paths: list[str], home: Path) -> dict[str, str]:
    dotfiles: dict[str, str] = {}
    for raw_path in paths:
        path = expand_user_path(raw_path, home)
        display_path = raw_path
        if not raw_path.startswith("~"):
            try:
                display_path = f"~/{path.relative_to(home)}"
            except ValueError:
                display_path = raw_path
        if not path.exists():
            warning(f"Dotfile does not exist; skipping: {display_path}")
            continue
        if not path.is_file():
            warning(f"Dotfile path is not a regular file; skipping: {display_path}")
            continue
        try:
            dotfiles[display_path] = path.read_text(encoding="utf-8")
            success(f"Collected dotfile: {display_path}")
        except UnicodeDecodeError:
            warning(f"Dotfile is not valid UTF-8; skipping: {display_path}")
        except OSError as exc:
            warning(f"Could not read dotfile {display_path}: {exc}")
    return dotfiles


def backup(manifest_path: Path, dotfiles: list[str]) -> None:
    username, home = invoking_user_home()
    info(f"Writing Fedora state manifest to: {manifest_path}")
    if os.geteuid() == 0 and username != "root":
        info(f"Collecting user dotfiles from {home} for sudo-invoking user: {username}")
    manifest = {
        "manifest_version": 1,
        "created_at_utc": dt.datetime.now(dt.timezone.utc).isoformat(),
        "hostname": socket.gethostname(),
        "user": username,
        "home": str(home),
        "dnf_userinstalled_packages": collect_dnf_userinstalled(),
        "flatpak_apps": collect_flatpak_apps(),
        "pipx_apps": collect_pipx_apps(),
        "gnome": {
            "dconf_dump": collect_dconf_dump(),
        },
        "dotfiles": collect_dotfiles(dotfiles, home),
    }
    write_json(manifest_path, manifest)
    success(f"Backup complete: {manifest_path}")


def confirm_phase(phase_name: str, plan_lines: list[str]) -> bool:
    print()
    print(f"{Color.YELLOW}{Color.BOLD}{phase_name}{Color.RESET}")
    print(f"{Color.YELLOW}About to perform:{Color.RESET}")
    for line in plan_lines:
        print(f"  - {line}")

    while True:
        answer = input(f"{Color.YELLOW}Proceed with {phase_name}? (y/n): {Color.RESET}").strip().lower()
        if answer in {"y", "yes"}:
            return True
        if answer in {"n", "no"}:
            warning(f"Skipped {phase_name}.")
            return False
        warning("Please answer y or n.")


def install_one(command: list[str], label: str) -> bool:
    try:
        result = run_command(command)
    except OSError as exc:
        error(f"{label} failed to start: {exc}")
        return False

    if result.returncode == 0:
        success(f"{label} completed.")
        return True

    stderr = result.stderr.strip()
    stdout = result.stdout.strip()
    error(f"{label} failed with exit code {result.returncode}.")
    if stderr:
        print(stderr, file=sys.stderr)
    elif stdout:
        print(stdout)
    return False


def phase_environment_setup() -> None:
    if not confirm_phase(
        "Phase 1: Environment Setup",
        [
            "Run Fedora system update: dnf upgrade -y",
            "This requires sudo/root privileges.",
        ],
    ):
        return

    if not require_sudo():
        return
    install_one(sudo_prefix() + ["dnf", "upgrade", "-y"], "DNF system upgrade")


def phase_dnf_packages(packages: list[str]) -> None:
    if not packages:
        warning("No DNF packages found in manifest.")
    preview = ", ".join(packages[:20])
    if len(packages) > 20:
        preview += f", ... ({len(packages)} total)"

    if not confirm_phase(
        "Phase 2: DNF Packages",
        [
            f"Install {len(packages)} explicitly listed DNF package(s).",
            f"Packages: {preview or '(none)'}",
            "Each package will be installed independently so failures can be reported and restore can continue.",
        ],
    ):
        return

    if not packages:
        return
    if not require_sudo():
        return

    for package in packages:
        install_one(sudo_prefix() + ["dnf", "install", "-y", package], f"DNF install {package}")


def flatpak_remote_args() -> list[str]:
    result = run_command(["flatpak", "remotes", "--columns=name"])
    remotes = {line.strip() for line in result.stdout.splitlines() if line.strip()} if result.returncode == 0 else set()
    return ["flathub"] if "flathub" in remotes else []


def phase_sandboxed_apps(flatpak_apps: list[str], pipx_apps: list[str]) -> None:
    flatpak_preview = ", ".join(flatpak_apps[:20])
    pipx_preview = ", ".join(pipx_apps[:20])
    if len(flatpak_apps) > 20:
        flatpak_preview += f", ... ({len(flatpak_apps)} total)"
    if len(pipx_apps) > 20:
        pipx_preview += f", ... ({len(pipx_apps)} total)"

    if not confirm_phase(
        "Phase 3: Sandboxed Apps",
        [
            f"Install {len(flatpak_apps)} Flatpak app(s): {flatpak_preview or '(none)'}",
            f"Install {len(pipx_apps)} pipx app(s): {pipx_preview or '(none)'}",
            "Each app will be installed independently so failures can be reported and restore can continue.",
        ],
    ):
        return

    if flatpak_apps:
        if require_command("flatpak"):
            remote = flatpak_remote_args()
            for app in flatpak_apps:
                install_one(["flatpak", "install", "-y"] + remote + [app], f"Flatpak install {app}")
        else:
            warning("Skipping Flatpak restores because flatpak is unavailable.")

    if pipx_apps:
        if require_command("pipx"):
            for app in pipx_apps:
                install_one(["pipx", "install", app], f"pipx install {app}")
        else:
            warning("Skipping pipx restores because pipx is unavailable.")


def restore_dconf(dconf_dump: str) -> None:
    if not dconf_dump:
        warning("No dconf dump found in manifest.")
        return
    if not require_command("dconf"):
        return

    result = run_command(["dconf", "load", "/"], input_text=dconf_dump)
    if result.returncode == 0:
        success("dconf settings restored.")
    else:
        error(f"dconf restore failed: {result.stderr.strip()}")


def restore_dotfiles(dotfiles: dict[str, str]) -> None:
    if os.geteuid() == 0:
        error("Refusing to recreate dotfiles as root. Re-run restore as your normal user; DNF operations will prompt for sudo.")
        return

    home = Path.home()
    for raw_path, content in dotfiles.items():
        path = expand_user_path(raw_path, home)
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(content, encoding="utf-8")
            success(f"Restored dotfile: {raw_path}")
        except OSError as exc:
            error(f"Could not restore dotfile {raw_path}: {exc}")


def phase_settings_and_dotfiles(manifest: dict[str, Any]) -> None:
    gnome = manifest.get("gnome", {})
    dconf_dump = gnome.get("dconf_dump", "") if isinstance(gnome, dict) else ""
    dotfiles = manifest.get("dotfiles", {})
    if not isinstance(dotfiles, dict):
        warning("Manifest dotfiles entry is not an object; skipping dotfiles.")
        dotfiles = {}

    dotfile_paths = sorted(dotfiles.keys())
    if not confirm_phase(
        "Phase 4: Settings & Dotfiles",
        [
            f"Restore GNOME dconf state with: dconf load / ({len(dconf_dump)} characters).",
            f"Recreate {len(dotfile_paths)} dotfile(s): {', '.join(dotfile_paths) or '(none)'}",
            "Dotfiles will be written as the current non-root user to preserve ownership.",
        ],
    ):
        return

    restore_dconf(str(dconf_dump))
    restore_dotfiles({str(path): str(content) for path, content in dotfiles.items()})


def restore(manifest_path: Path) -> None:
    if os.geteuid() == 0:
        error("Do not run restore with sudo/root. Run as your normal user; the script will call sudo only for DNF phases.")
        sys.exit(1)

    if not manifest_path.exists():
        error(f"Manifest not found: {manifest_path}")
        sys.exit(1)

    try:
        manifest = read_json(manifest_path)
    except (OSError, json.JSONDecodeError, ValueError) as exc:
        error(f"Could not read manifest {manifest_path}: {exc}")
        sys.exit(1)

    packages = manifest.get("dnf_userinstalled_packages", [])
    flatpak_apps = manifest.get("flatpak_apps", [])
    pipx_apps = manifest.get("pipx_apps", [])

    if not isinstance(packages, list):
        warning("Manifest DNF package list is invalid; treating as empty.")
        packages = []
    if not isinstance(flatpak_apps, list):
        warning("Manifest Flatpak app list is invalid; treating as empty.")
        flatpak_apps = []
    if not isinstance(pipx_apps, list):
        warning("Manifest pipx app list is invalid; treating as empty.")
        pipx_apps = []

    info(f"Loaded manifest: {manifest_path}")
    phase_environment_setup()
    phase_dnf_packages([str(item) for item in packages])
    phase_sandboxed_apps([str(item) for item in flatpak_apps], [str(item) for item in pipx_apps])
    phase_settings_and_dotfiles(manifest)
    success("Restore workflow finished.")


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Backup and restore Fedora workstation state using one JSON manifest.",
    )
    parser.add_argument(
        "mode",
        choices=["backup", "export", "restore", "import"],
        help="backup/export writes a manifest; restore/import applies a manifest in confirmed phases.",
    )
    parser.add_argument(
        "-m",
        "--manifest",
        default=MANIFEST_DEFAULT,
        help=f"Manifest JSON path. Default: {MANIFEST_DEFAULT}",
    )
    parser.add_argument(
        "--dotfile",
        action="append",
        dest="dotfiles",
        help="Dotfile path to include during backup. May be specified multiple times. Defaults to common shell/tool config files.",
    )
    return parser.parse_args()


def main() -> None:
    args = parse_args()
    manifest_path = Path(args.manifest).expanduser()

    if args.mode in {"backup", "export"}:
        backup(manifest_path, args.dotfiles or DOTFILES_DEFAULT)
    else:
        restore(manifest_path)


if __name__ == "__main__":
    main()
