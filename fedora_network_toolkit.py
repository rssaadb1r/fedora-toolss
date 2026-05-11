#!/usr/bin/env python3
#
# fedora_network_toolkit.py   (v1.0)
#
# Interactive network engineering CLI for Fedora Workstation.
#
# A menu-driven companion to the Bash scripts in this repo. Lets a network
# engineer quickly:
#
#   1. IP Reachability & Geo/ISP info
#        - ICMP echo (system `ping`) with packet loss + average RTT
#        - GeoIP / ISP / ASN / reverse DNS via http://ip-api.com (free, no key)
#
#   2. BGP Routing Lookup
#        - Routing status (announced / first-seen / last-seen / RIS visibility)
#          via https://stat.ripe.net/data/routing-status
#        - Per-RRC AS paths via https://stat.ripe.net/data/looking-glass
#
#   3. Subnet Calculator
#        - Network / broadcast / netmask / wildcard / total / usable range
#        - Handles IPv4 (incl. /31 RFC 3021 and /32) and IPv6
#
#   4. Exit
#
# Design notes (matches the repo's "well-commented, idempotent, robust" style):
#   - Recurring `while True` menu — never falls back to the shell on bad input.
#   - Session memory: the last IP and last IP/CIDR are remembered so each menu
#     option can prompt "press Enter to reuse <previous>" instead of forcing
#     the user to retype.
#   - Graceful error handling: invalid IPs, API timeouts, and Ctrl+C all return
#     to the menu instead of crashing. A top-level KeyboardInterrupt at the
#     menu prompt cleanly exits.
#   - Stdlib-first: `ipaddress` for all subnet math, `subprocess` for ping.
#     External deps are minimal — `requests` (HTTP) and `rich` (color UI).
#
# Requires:
#   - Python 3.9+
#   - System `ping` binary (provided by `iputils` on Fedora; preinstalled).
#   - `pip install -r requirements.txt` (rich, requests).
#
# Usage:
#   $ python3 fedora_network_toolkit.py
#

from __future__ import annotations

import ipaddress
import re
import shutil
import subprocess
import sys
from dataclasses import dataclass
from typing import Optional, Union

try:
    import requests
except ImportError:  # pragma: no cover - import guard
    sys.stderr.write(
        "error: the 'requests' package is required.\n"
        "       install it with: pip install -r requirements.txt\n"
    )
    sys.exit(1)

try:
    from rich.console import Console
    from rich.panel import Panel
    from rich.prompt import Prompt
    from rich.table import Table
except ImportError:  # pragma: no cover - import guard
    sys.stderr.write(
        "error: the 'rich' package is required.\n"
        "       install it with: pip install -r requirements.txt\n"
    )
    sys.exit(1)


# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

IP_API_URL = "http://ip-api.com/json/{ip}"
IP_API_FIELDS = (
    "status,message,query,country,countryCode,regionName,city,zip,"
    "lat,lon,timezone,isp,org,as,reverse"
)

RIPE_ROUTING_STATUS_URL = "https://stat.ripe.net/data/routing-status/data.json"
RIPE_LOOKING_GLASS_URL = "https://stat.ripe.net/data/looking-glass/data.json"

HTTP_TIMEOUT = 8  # seconds for any external API call
PING_COUNT_DEFAULT = 4
PING_PER_PACKET_TIMEOUT = "2"  # `-W 2` — 2s per packet

# Cap looking-glass output so a single query can't flood the terminal.
LOOKING_GLASS_MAX_RRCS = 5
LOOKING_GLASS_MAX_PEERS_PER_RRC = 5


# ---------------------------------------------------------------------------
# Session state
# ---------------------------------------------------------------------------

@dataclass
class SessionState:
    """Tracks the most recently used IP and IP/CIDR so menu options can
    offer "[Enter] to reuse the previous value" prompts."""

    last_ip: Optional[str] = None
    last_cidr: Optional[str] = None


# Type aliases for readability (the ipaddress module's public types).
IPAddress = Union[ipaddress.IPv4Address, ipaddress.IPv6Address]
IPNetwork = Union[ipaddress.IPv4Network, ipaddress.IPv6Network]


# ---------------------------------------------------------------------------
# UI helpers
# ---------------------------------------------------------------------------

console = Console()


def banner() -> None:
    console.print(
        Panel.fit(
            "[bold cyan]Fedora Network Toolkit[/bold cyan]\n"
            "[dim]Interactive IP / BGP / Subnet utility[/dim]",
            border_style="cyan",
        )
    )


def prompt_value(label: str, previous: Optional[str]) -> Optional[str]:
    """Prompt for a value. If `previous` is set, allow Enter to reuse it.

    Returns the entered (or previous) value, or None if both empty.
    Re-raises KeyboardInterrupt so the caller can decide whether to
    return to the menu or propagate.
    """
    if previous:
        msg = f"{label} [press Enter for previous: [yellow]{previous}[/yellow]]"
    else:
        msg = label
    raw = Prompt.ask(msg, default=previous if previous else "")
    raw = (raw or "").strip()
    if not raw:
        return previous
    return raw


# ---------------------------------------------------------------------------
# Parsing helpers
# ---------------------------------------------------------------------------

def parse_ip(value: str) -> IPAddress:
    return ipaddress.ip_address(value.strip())


def parse_network(value: str, strict: bool = False) -> IPNetwork:
    return ipaddress.ip_network(value.strip(), strict=strict)


# ---------------------------------------------------------------------------
# Option 1 — Reachability + GeoIP
# ---------------------------------------------------------------------------

# Matches both Linux ("rtt min/avg/max/mdev = 0.123/...") and BSD-style
# ("round-trip min/avg/max/stddev = ...") summary lines.
_PING_AVG_RE = re.compile(
    r"min/avg/max/[a-z]+\s*=\s*[\d.]+/([\d.]+)/[\d.]+/[\d.]+",
    re.IGNORECASE,
)
_PING_STATS_RE = re.compile(
    r"(\d+)\s+packets transmitted,\s+(\d+)\s+(?:packets\s+)?received",
    re.IGNORECASE,
)


def ping_host(ip: str, count: int = PING_COUNT_DEFAULT) -> tuple[bool, Optional[float], int, int]:
    """Run `ping -c <count>` and return (alive, avg_rtt_ms, sent, received)."""
    if not shutil.which("ping"):
        console.print("[red]'ping' command not found in PATH.[/red]")
        return (False, None, 0, 0)

    cmd = ["ping", "-c", str(count), "-W", PING_PER_PACKET_TIMEOUT, ip]
    try:
        result = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=count * 3 + 5,
        )
    except subprocess.TimeoutExpired:
        return (False, None, count, 0)

    out = (result.stdout or "") + (result.stderr or "")

    sent = received = 0
    m = _PING_STATS_RE.search(out)
    if m:
        sent, received = int(m.group(1)), int(m.group(2))

    avg = None
    m2 = _PING_AVG_RE.search(out)
    if m2:
        try:
            avg = float(m2.group(1))
        except ValueError:
            avg = None

    return (received > 0, avg, sent, received)


def fetch_geoip(ip: str) -> Optional[dict]:
    """Look up GeoIP / ISP / ASN info from ip-api.com (free tier)."""
    try:
        r = requests.get(
            IP_API_URL.format(ip=ip),
            params={"fields": IP_API_FIELDS},
            timeout=HTTP_TIMEOUT,
        )
        r.raise_for_status()
        data = r.json()
    except requests.Timeout:
        console.print("[red]GeoIP lookup timed out.[/red]")
        return None
    except requests.RequestException as e:
        console.print(f"[red]GeoIP request error: {e}[/red]")
        return None
    except ValueError:
        console.print("[red]GeoIP response was not valid JSON.[/red]")
        return None

    if data.get("status") != "success":
        console.print(
            f"[yellow]GeoIP lookup failed: "
            f"{data.get('message', 'unknown error')}[/yellow]"
        )
        return None
    return data


def show_geoip(data: dict) -> None:
    table = Table(show_header=False, box=None, pad_edge=False)
    table.add_column(style="cyan", no_wrap=True)
    table.add_column(style="white")

    rows: list[tuple[str, str]] = [
        ("IP", str(data.get("query", "-"))),
        (
            "Country",
            f"{data.get('country', '-')} ({data.get('countryCode', '?')})",
        ),
        ("Region", str(data.get("regionName") or "-")),
        ("City", str(data.get("city") or "-")),
        ("ZIP", str(data.get("zip") or "-")),
        ("Lat / Lon", f"{data.get('lat', '?')}, {data.get('lon', '?')}"),
        ("Timezone", str(data.get("timezone") or "-")),
        ("ISP", str(data.get("isp") or "-")),
        ("Organization", str(data.get("org") or "-")),
        ("AS", str(data.get("as") or "-")),
        ("Reverse DNS", str(data.get("reverse") or "-")),
    ]
    for label, val in rows:
        table.add_row(label, val)

    console.print(Panel(table, title="GeoIP / ISP / ASN", border_style="green"))


def action_reachability(state: SessionState) -> None:
    raw = prompt_value("Enter an IP address", state.last_ip)
    if not raw:
        console.print("[yellow]No IP provided.[/yellow]")
        return
    try:
        ip_obj = parse_ip(raw)
    except ValueError as e:
        console.print(f"[red]Invalid IP: {e}[/red]")
        return

    ip_str = str(ip_obj)
    state.last_ip = ip_str
    # Default the chained CIDR to a host route so option 3 has something
    # sensible to reuse if the user goes straight to it next.
    state.last_cidr = f"{ip_str}/{ip_obj.max_prefixlen}"

    # ---- Step A: ICMP reachability -------------------------------------
    console.print(f"\n[bold]Pinging[/bold] {ip_str} (count={PING_COUNT_DEFAULT}) ...")
    alive, avg, sent, received = ping_host(ip_str)
    loss_pct = 100 * (1 - received / sent) if sent else 100.0
    status = "[green]ALIVE[/green]" if alive else "[red]NO REPLY[/red]"
    avg_str = f"{avg:.2f} ms" if avg is not None else "n/a"
    console.print(
        f"  status={status}  sent={sent}  received={received}  "
        f"loss={loss_pct:.0f}%  avg_rtt={avg_str}"
    )

    # ---- Step B: GeoIP / ISP / ASN -------------------------------------
    if ip_obj.is_private or ip_obj.is_loopback or ip_obj.is_link_local:
        console.print(
            "\n[yellow]Skipping GeoIP lookup: "
            "address is private / loopback / link-local.[/yellow]"
        )
        return
    console.print(f"\n[bold]Looking up GeoIP[/bold] for {ip_str} ...")
    data = fetch_geoip(ip_str)
    if data:
        show_geoip(data)


# ---------------------------------------------------------------------------
# Option 2 — BGP Routing Lookup (RIPE Stat)
# ---------------------------------------------------------------------------

def _ripe_get(url: str, resource: str) -> Optional[dict]:
    try:
        r = requests.get(
            url,
            params={"resource": resource},
            timeout=HTTP_TIMEOUT,
            headers={"User-Agent": "fedora-network-toolkit/1.0"},
        )
        r.raise_for_status()
        return r.json()
    except requests.Timeout:
        console.print(f"[red]RIPE Stat request timed out: {url}[/red]")
        return None
    except requests.RequestException as e:
        console.print(f"[red]RIPE Stat request error: {e}[/red]")
        return None
    except ValueError:
        console.print(f"[red]RIPE Stat response was not valid JSON: {url}[/red]")
        return None


def _format_seen(entry: object) -> str:
    """Render the first_seen / last_seen sub-object from RIPE routing-status.

    The API returns either ``None`` (never seen) or a dict with at least
    ``time``, ``prefix``, and ``origin``. Render as
    ``<time>  prefix=<prefix>  AS<origin>`` for readability.
    """
    if not isinstance(entry, dict):
        return "-"
    time = entry.get("time") or "-"
    prefix = entry.get("prefix") or "-"
    origin = entry.get("origin") or "-"
    return f"{time}  prefix={prefix}  AS{origin}"


def show_routing_status(payload: dict) -> None:
    data = payload.get("data") or {}
    visibility = data.get("visibility") or {}
    v4 = visibility.get("v4") or {}
    v6 = visibility.get("v6") or {}

    table = Table(show_header=False, box=None)
    table.add_column(style="cyan", no_wrap=True)
    table.add_column(style="white")
    table.add_row("Resource", str(data.get("resource", "-")))
    # NOTE: "announced" reflects the *exact* resource queried — a /32 lookup
    # almost always returns false because nobody announces /32s. The first/
    # last-seen rows show which covering prefix is actually in the RIB.
    table.add_row("Announced (exact)", "yes" if data.get("announced") else "no")
    table.add_row("First seen", _format_seen(data.get("first_seen")))
    table.add_row("Last seen", _format_seen(data.get("last_seen")))
    table.add_row(
        "v4 RIS peers seeing",
        f"{v4.get('ris_peers_seeing', '-')}/{v4.get('total_ris_peers', '-')}",
    )
    table.add_row(
        "v6 RIS peers seeing",
        f"{v6.get('ris_peers_seeing', '-')}/{v6.get('total_ris_peers', '-')}",
    )

    console.print(
        Panel(table, title="BGP Routing Status (RIPE Stat)", border_style="magenta")
    )


def show_looking_glass(payload: dict) -> None:
    rrcs = (payload.get("data") or {}).get("rrcs") or []
    if not rrcs:
        console.print(
            "[yellow]No RRC data returned by RIPE looking-glass.[/yellow]"
        )
        return

    table = Table(title="AS Paths from RIPE Looking Glass", show_lines=False)
    table.add_column("RRC", style="cyan", no_wrap=True)
    table.add_column("Peer", style="white")
    table.add_column("Origin AS", style="green", no_wrap=True)
    table.add_column("AS Path", style="yellow")

    shown = 0
    for rrc in rrcs[:LOOKING_GLASS_MAX_RRCS]:
        rrc_label = f"{rrc.get('rrc', '-')} ({rrc.get('location', '-')})"
        for peer in (rrc.get("peers") or [])[:LOOKING_GLASS_MAX_PEERS_PER_RRC]:
            table.add_row(
                rrc_label,
                str(peer.get("peer", "-")),
                str(peer.get("asn_origin", "-")),
                str(peer.get("as_path", "-")),
            )
            shown += 1

    if shown == 0:
        console.print(
            "[yellow]Looking-glass returned RRCs but no peer entries.[/yellow]"
        )
        return

    console.print(table)
    console.print(
        f"[dim](showing up to {LOOKING_GLASS_MAX_RRCS} RRCs × "
        f"{LOOKING_GLASS_MAX_PEERS_PER_RRC} peers — "
        f"{len(rrcs)} RRC(s) returned in total)[/dim]"
    )


def action_bgp(state: SessionState) -> None:
    # Prefer last_cidr so a previously-entered prefix length is reused
    # verbatim — RIPE routing-status / looking-glass results differ
    # significantly between e.g. 192.0.2.0/24 and 192.0.2.0/32.
    raw = prompt_value("Enter an IP or IP/CIDR for BGP lookup", state.last_cidr)
    if not raw:
        console.print("[yellow]No IP/CIDR provided.[/yellow]")
        return
    try:
        net = parse_network(raw)
    except ValueError as e:
        console.print(f"[red]Invalid IP/CIDR: {e}[/red]")
        return

    # RIPE Stat accepts either a bare address or a prefix.
    if net.prefixlen == net.max_prefixlen:
        resource = str(net.network_address)
    else:
        resource = str(net)

    state.last_ip = str(net.network_address)
    state.last_cidr = str(net)

    addr = net.network_address
    if addr.is_private or addr.is_loopback or addr.is_link_local:
        console.print(
            "[yellow]This address is private / loopback / link-local; "
            "no public BGP info will be available.[/yellow]"
        )
        return

    console.print(
        f"\n[bold]Querying RIPE Stat[/bold] for [yellow]{resource}[/yellow] ..."
    )

    rs = _ripe_get(RIPE_ROUTING_STATUS_URL, resource)
    if rs:
        show_routing_status(rs)

    lg = _ripe_get(RIPE_LOOKING_GLASS_URL, resource)
    if lg:
        show_looking_glass(lg)


# ---------------------------------------------------------------------------
# Option 3 — Subnet Calculator
# ---------------------------------------------------------------------------

def _format_usable_range(net: IPNetwork) -> tuple[str, Optional[int]]:
    """Return (range_text, usable_count) for a network."""
    if isinstance(net, ipaddress.IPv4Network):
        if net.prefixlen == 32:
            return (f"{net.network_address} (single host)", 1)
        if net.prefixlen == 31:
            # RFC 3021 — both addresses are usable in point-to-point links.
            return (
                f"{net.network_address} - {net.broadcast_address} "
                f"(point-to-point, RFC 3021)",
                2,
            )
        first = net.network_address + 1
        last = net.broadcast_address - 1
        return (f"{first} - {last}", net.num_addresses - 2)

    # IPv6
    if net.prefixlen == 128:
        return (f"{net.network_address} (single host)", 1)
    return (
        f"{net.network_address + 1} - {net[-1]}",
        None,  # usable count not interesting for IPv6 sizes
    )


def action_subnet(state: SessionState) -> None:
    raw = prompt_value(
        "Enter an IP/CIDR (e.g. 192.0.2.10/24)",
        state.last_cidr,
    )
    if not raw:
        console.print("[yellow]No IP/CIDR provided.[/yellow]")
        return
    raw = raw.strip()

    # If the user provided a bare IP, ask for a prefix length, defaulting
    # to a host route (/32 or /128) per the spec.
    if "/" not in raw:
        try:
            ip_obj = parse_ip(raw)
        except ValueError as e:
            console.print(f"[red]Invalid IP: {e}[/red]")
            return
        default_prefix = ip_obj.max_prefixlen
        prefix_in = Prompt.ask(
            "No prefix length supplied. Enter prefix",
            default=str(default_prefix),
        )
        try:
            prefix = int(prefix_in)
        except ValueError:
            console.print("[red]Invalid prefix length (must be an integer).[/red]")
            return
        if prefix < 0 or prefix > ip_obj.max_prefixlen:
            console.print(
                f"[red]Prefix must be between 0 and "
                f"{ip_obj.max_prefixlen} for this address family.[/red]"
            )
            return
        raw = f"{ip_obj}/{prefix}"

    try:
        net = parse_network(raw, strict=False)
    except ValueError as e:
        console.print(f"[red]Invalid IP/CIDR: {e}[/red]")
        return

    state.last_ip = str(net.network_address)
    state.last_cidr = str(net)

    is_v4 = isinstance(net, ipaddress.IPv4Network)
    usable_range, usable_count = _format_usable_range(net)

    table = Table(show_header=False, box=None)
    table.add_column(style="cyan", no_wrap=True)
    table.add_column(style="white")
    table.add_row("Input", raw)
    table.add_row("Address family", "IPv4" if is_v4 else "IPv6")
    table.add_row("Network address", str(net.network_address))
    table.add_row(
        "Broadcast address",
        str(net.broadcast_address) if is_v4 else "n/a (IPv6 has no broadcast)",
    )
    table.add_row("Subnet mask", str(net.netmask))
    table.add_row("Wildcard mask", str(net.hostmask))
    table.add_row("Prefix length", f"/{net.prefixlen}")
    table.add_row("Total addresses", f"{net.num_addresses}")
    table.add_row("Usable host range", usable_range)
    if usable_count is not None:
        table.add_row("Usable hosts", str(usable_count))

    console.print(Panel(table, title="Subnet Calculator", border_style="blue"))


# ---------------------------------------------------------------------------
# Main menu loop
# ---------------------------------------------------------------------------

MENU = """\
[bold cyan]Network Toolkit Menu[/bold cyan]
  [bold]1[/bold]) IP Reachability & Geo / ISP info
  [bold]2[/bold]) BGP Routing Lookup (RIPE Stat)
  [bold]3[/bold]) Subnet Calculator
  [bold]4[/bold]) Exit"""


def main() -> int:
    state = SessionState()
    banner()

    while True:
        console.print()
        console.print(MENU)

        try:
            choice = Prompt.ask(
                "Select an option",
                choices=["1", "2", "3", "4"],
                default="1",
            )
        except (KeyboardInterrupt, EOFError):
            console.print("\n[cyan]Goodbye.[/cyan]")
            return 0

        try:
            if choice == "1":
                action_reachability(state)
            elif choice == "2":
                action_bgp(state)
            elif choice == "3":
                action_subnet(state)
            elif choice == "4":
                console.print("[cyan]Exiting. Stay safe out there.[/cyan]")
                return 0
        except KeyboardInterrupt:
            # Cancel the current action and fall back to the menu.
            console.print("\n[yellow]Action cancelled — returning to menu.[/yellow]")
            continue
        except EOFError:
            console.print("\n[cyan]Input closed. Goodbye.[/cyan]")
            return 0
        except Exception as e:  # safety net so the menu is always reachable
            console.print(f"[red]Unexpected error: {e}[/red]")
            continue


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
