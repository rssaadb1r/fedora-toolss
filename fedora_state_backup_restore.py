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


def run_command_as_user(
    command: list[str],
    username: str,
    home: Path,
    *,
    input_text: str | None = None,
) -> subprocess.CompletedProcess[str]:
    if os.geteuid() == 0 and username != "root" and command_exists("runuser"):
        env = [
            "env",
            f"HOME={home}",
            f"USER={username}",
            f"LOGNAME={username}",
            f"PATH={os.environ.get('PATH', '/usr/local/bin:/usr/bin:/bin')}",
        ]
        return run_command(["runuser", "-u", username, "--", *env, *command], input_text=input_text)
    return run_command(command, input_text=input_text)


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


def user_display_path(path: Path, home: Path) -> str:
    try:
        return f"~/{path.relative_to(home)}"
    except ValueError:
        return str(path)


def record_value(record: dict[str, str], *keys: str) -> str:
    for key in keys:
        value = record.get(key, "")
        if value:
            return value
    return ""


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


def collect_flatpak_apps(username: str, home: Path) -> list[str]:
    if not require_command("flatpak"):
        return []

    apps: list[str] = []
    for scope in ("user", "system"):
        result = run_command_as_user(
            ["flatpak", "list", "--app", f"--{scope}", "--columns=application"],
            username,
            home,
        )
        if result.returncode != 0:
            warning(f"Flatpak {scope} list failed: {result.stderr.strip()}")
            continue
        apps.extend(result.stdout.splitlines())

    apps = sorted_unique(apps)
    success(f"Collected {len(apps)} Flatpak applications.")
    return apps


def collect_pipx_apps(username: str, home: Path) -> list[str]:
    if not require_command("pipx"):
        return []

    result = run_command_as_user(["pipx", "list", "--json"], username, home)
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


def collect_pip_user_apps(username: str, home: Path) -> list[str]:
    if not require_command("python3"):
        return []
    if not (home / ".local" / "lib").exists():
        return []

    result = run_command_as_user(
        ["python3", "-m", "pip", "list", "--user", "--format=freeze"],
        username,
        home,
    )
    if result.returncode != 0:
        warning(f"pip user package list failed: {result.stderr.strip()}")
        return []

    packages: list[str] = []
    for line in result.stdout.splitlines():
        value = line.strip()
        if value and "==" in value:
            packages.append(value)
    packages = sorted_unique(packages)
    success(f"Collected {len(packages)} user pip packages.")
    return packages


def collect_cargo_apps(home: Path) -> list[str]:
    crates_path = home / ".cargo" / ".crates2.json"
    if not crates_path.is_file():
        return []

    try:
        data = json.loads(crates_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        warning(f"Could not parse cargo installs from {crates_path}: {exc}")
        return []

    installs = data.get("installs", {}) if isinstance(data, dict) else {}
    if not isinstance(installs, dict):
        warning("Unexpected cargo .crates2.json format; expected an 'installs' object.")
        return []

    crates: list[str] = []
    for spec in installs:
        name = str(spec).split()[0] if str(spec).split() else ""
        if name:
            crates.append(name)
    crates = sorted_unique(crates)
    success(f"Collected {len(crates)} cargo-installed applications.")
    return crates


def collect_npm_global_apps(username: str, home: Path) -> list[str]:
    if not require_command("npm"):
        return []

    prefix_result = run_command_as_user(["npm", "config", "get", "prefix"], username, home)
    if prefix_result.returncode != 0:
        warning(f"npm prefix lookup failed: {prefix_result.stderr.strip()}")
        return []

    prefix = prefix_result.stdout.strip()
    if not prefix or prefix == "undefined":
        return []

    prefix_path = Path(prefix).expanduser()
    try:
        prefix_path.relative_to(home)
    except ValueError:
        warning(f"Skipping npm global packages outside the user home: {prefix}")
        return []

    list_result = run_command_as_user(["npm", "list", "-g", "--depth=0", "--json"], username, home)
    if list_result.returncode != 0 and not list_result.stdout.strip():
        warning(f"npm global package list failed: {list_result.stderr.strip()}")
        return []

    try:
        data = json.loads(list_result.stdout or "{}")
    except json.JSONDecodeError as exc:
        warning(f"Could not parse npm global package list: {exc}")
        return []

    dependencies = data.get("dependencies", {}) if isinstance(data, dict) else {}
    if not isinstance(dependencies, dict):
        return []

    packages = sorted_unique([name for name in dependencies if name != "npm"])
    success(f"Collected {len(packages)} npm global packages.")
    return packages


def collect_snap_apps() -> list[str]:
    if not require_command("snap"):
        return []

    result = run_command(["snap", "list", "--color=never"])
    if result.returncode != 0:
        warning(f"snap list failed: {result.stderr.strip()}")
        return []

    apps: list[str] = []
    for index, line in enumerate(result.stdout.splitlines()):
        if index == 0:
            continue
        fields = line.split()
        if fields:
            apps.append(fields[0])
    apps = sorted_unique(apps)
    success(f"Collected {len(apps)} Snap applications.")
    return apps


def collect_appimages(home: Path) -> list[dict[str, str]]:
    appimages: list[dict[str, str]] = []
    for root in [
        home / "Applications",
        home / "AppImages",
        home / ".local" / "bin",
        home / "bin",
    ]:
        if not root.is_dir():
            continue
        for path in sorted(root.iterdir()):
            if path.is_file() and path.suffix.lower() == ".appimage":
                appimages.append({"name": path.name, "path": user_display_path(path, home)})

    success(f"Collected {len(appimages)} AppImage applications.")
    return appimages


def collect_custom_bins(home: Path) -> list[dict[str, str]]:
    custom_bins: list[dict[str, str]] = []
    for root in [home / ".local" / "bin", home / "bin"]:
        if not root.is_dir():
            continue
        for path in sorted(root.iterdir()):
            if path.is_file() and os.access(path, os.X_OK) and path.suffix.lower() != ".appimage":
                custom_bins.append({"name": path.name, "path": user_display_path(path, home)})

    success(f"Collected {len(custom_bins)} custom user binaries.")
    return custom_bins


def collect_user_applications(username: str, home: Path) -> dict[str, list[str] | list[dict[str, str]]]:
    applications = {
        "dnf": collect_dnf_userinstalled(),
        "flatpak": collect_flatpak_apps(username, home),
        "pipx": collect_pipx_apps(username, home),
        "pip_user": collect_pip_user_apps(username, home),
        "cargo": collect_cargo_apps(home),
        "npm_global": collect_npm_global_apps(username, home),
        "snap": collect_snap_apps(),
        "appimages": collect_appimages(home),
        "custom_bins": collect_custom_bins(home),
    }
    count = sum(len(items) for items in applications.values())
    success(f"Collected {count} user application entries.")
    return applications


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
    applications = collect_user_applications(username, home)
    manifest = {
        "manifest_version": 1,
        "created_at_utc": dt.datetime.now(dt.timezone.utc).isoformat(),
        "hostname": socket.gethostname(),
        "user": username,
        "home": str(home),
        "applications": applications,
        "dnf_userinstalled_packages": applications["dnf"],
        "flatpak_apps": applications["flatpak"],
        "pipx_apps": applications["pipx"],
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


def restore_packages_from_manifest(manifest: dict[str, Any], key: str, legacy_key: str) -> list[str]:
    applications = manifest.get("applications", {})
    values = applications.get(key, []) if isinstance(applications, dict) else []
    if not values:
        values = manifest.get(legacy_key, [])
    if not isinstance(values, list):
        warning(f"Manifest {key} application list is invalid; treating as empty.")
        return []
    return [str(item) for item in values]


def restore_records_from_manifest(manifest: dict[str, Any], key: str) -> list[dict[str, str]]:
    applications = manifest.get("applications", {})
    values = applications.get(key, []) if isinstance(applications, dict) else []
    if not isinstance(values, list):
        warning(f"Manifest {key} application list is invalid; treating as empty.")
        return []

    records: list[dict[str, str]] = []
    for item in values:
        if isinstance(item, dict):
            records.append({str(k): str(v) for k, v in item.items()})
        else:
            records.append({"name": str(item)})
    return records


def flatpak_remote_args() -> list[str]:
    result = run_command(["flatpak", "remotes", "--columns=name"])
    remotes = {line.strip() for line in result.stdout.splitlines() if line.strip()} if result.returncode == 0 else set()
    return ["flathub"] if "flathub" in remotes else []


def preview_list(items: list[str]) -> str:
    preview = ", ".join(items[:20])
    if len(items) > 20:
        preview += f", ... ({len(items)} total)"
    return preview or "(none)"


def phase_user_applications(
    flatpak_apps: list[str],
    pipx_apps: list[str],
    pip_user_apps: list[str],
    cargo_apps: list[str],
    npm_global_apps: list[str],
    snap_apps: list[str],
    appimages: list[dict[str, str]],
    custom_bins: list[dict[str, str]],
) -> None:
    appimage_paths = [record_value(record, "path", "name") for record in appimages]
    custom_bin_paths = [record_value(record, "path", "name") for record in custom_bins]

    if not confirm_phase(
        "Phase 3: User Applications",
        [
            f"Install {len(flatpak_apps)} Flatpak app(s): {preview_list(flatpak_apps)}",
            f"Install {len(pipx_apps)} pipx app(s): {preview_list(pipx_apps)}",
            f"Install {len(pip_user_apps)} user pip package(s): {preview_list(pip_user_apps)}",
            f"Install {len(cargo_apps)} cargo package(s): {preview_list(cargo_apps)}",
            f"Install {len(npm_global_apps)} npm global package(s): {preview_list(npm_global_apps)}",
            f"Install {len(snap_apps)} Snap app(s): {preview_list(snap_apps)}",
            f"Reference {len(appimage_paths)} AppImage file(s): {preview_list(appimage_paths)}",
            f"Reference {len(custom_bin_paths)} custom user binary file(s): {preview_list(custom_bin_paths)}",
            "Package-manager apps will be installed independently; local binary/AppImage paths are reported for manual copy.",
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

    if pip_user_apps:
        if require_command("python3"):
            for package in pip_user_apps:
                install_one(["python3", "-m", "pip", "install", "--user", package], f"pip user install {package}")
        else:
            warning("Skipping user pip package restores because python3 is unavailable.")

    if cargo_apps:
        if require_command("cargo"):
            for app in cargo_apps:
                install_one(["cargo", "install", app], f"cargo install {app}")
        else:
            warning("Skipping cargo restores because cargo is unavailable.")

    if npm_global_apps:
        if require_command("npm"):
            for package in npm_global_apps:
                install_one(["npm", "install", "-g", package], f"npm global install {package}")
        else:
            warning("Skipping npm global restores because npm is unavailable.")

    if snap_apps:
        if require_command("snap"):
            for app in snap_apps:
                install_one(sudo_prefix() + ["snap", "install", app], f"Snap install {app}")
        else:
            warning("Skipping Snap restores because snap is unavailable.")

    for path in appimage_paths:
        warning(f"AppImage must be copied manually: {path}")
    for path in custom_bin_paths:
        warning(f"Custom user binary must be copied manually: {path}")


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

    packages = restore_packages_from_manifest(manifest, "dnf", "dnf_userinstalled_packages")
    flatpak_apps = restore_packages_from_manifest(manifest, "flatpak", "flatpak_apps")
    pipx_apps = restore_packages_from_manifest(manifest, "pipx", "pipx_apps")
    pip_user_apps = restore_packages_from_manifest(manifest, "pip_user", "pip_user_apps")
    cargo_apps = restore_packages_from_manifest(manifest, "cargo", "cargo_apps")
    npm_global_apps = restore_packages_from_manifest(manifest, "npm_global", "npm_global_apps")
    snap_apps = restore_packages_from_manifest(manifest, "snap", "snap_apps")
    appimages = restore_records_from_manifest(manifest, "appimages")
    custom_bins = restore_records_from_manifest(manifest, "custom_bins")

    info(f"Loaded manifest: {manifest_path}")
    phase_environment_setup()
    phase_dnf_packages(packages)
    phase_user_applications(
        flatpak_apps,
        pipx_apps,
        pip_user_apps,
        cargo_apps,
        npm_global_apps,
        snap_apps,
        appimages,
        custom_bins,
    )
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
