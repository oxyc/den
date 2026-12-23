#!/usr/bin/env python3
"""Keep the public media host's one A record on the home address.

Two independent probes must name the same global IPv4 address before anything is written: a wrong answer would
publish a broken record. Writes are spaced apart, so a flapping address cannot hammer the API.
"""

from __future__ import annotations

import ipaddress
import json
import os
import sys
import time
import urllib.request
from pathlib import Path
from typing import Callable

API = "https://api.cloudflare.com/client/v4"
# Cloudflare already hosts this zone and sees the address, so a probe there tells it nothing new.
DEFAULT_PROBES = ("https://1.1.1.1/cdn-cgi/trace", "https://api.ipify.org")
TTL = 60
MIN_WRITE_SECONDS = 300
STATE = Path(os.environ.get("STATE_DIRECTORY", "/var/lib/den-public-host")) / "last-write"

# (method, url, headers, body) -> (status, text)
Http = Callable[[str, str, dict[str, str], bytes | None], tuple[int, str]]


def http(method: str, url: str, headers: dict[str, str], body: bytes | None) -> tuple[int, str]:
    request = urllib.request.Request(url, data=body, headers=headers, method=method)
    with urllib.request.urlopen(request, timeout=10) as response:
        return response.status, response.read(200_000).decode("utf-8", "replace")


def parse_ip(text: str) -> str | None:
    """A global IPv4 address from a bare answer or a `key=value` trace, and nothing else: junk is not evidence."""
    for line in text.replace("\r", "").split("\n"):
        candidate = line.split("=", 1)[1] if line.startswith("ip=") else line
        try:
            address = ipaddress.IPv4Address(candidate.strip())
        except ValueError:
            continue
        if address.is_global:
            return str(address)
    return None


def observed_address(probes: tuple[str, ...], fetch: Http) -> str | None:
    answers = []
    for url in probes:
        try:
            status, text = fetch("GET", url, {}, None)
        except OSError:
            return None
        answers.append(parse_ip(text) if status == 200 else None)
    if len(answers) < 2 or None in answers or len(set(answers)) != 1:
        return None
    return answers[0]


class Cloudflare:
    def __init__(self, token: str, fetch: Http) -> None:
        self.headers = {"Authorization": f"Bearer {token}", "Content-Type": "application/json"}
        self.fetch = fetch

    def call(self, method: str, path: str, body: dict | None = None) -> dict:
        status, text = self.fetch(method, f"{API}{path}", self.headers, json.dumps(body).encode() if body else None)
        answer = json.loads(text)
        if status >= 300 or not answer.get("success"):
            raise RuntimeError(f"cloudflare {method} {path} failed with {status}")
        return answer

    def zone_id(self, zone: str) -> str:
        results = self.call("GET", f"/zones?name={zone}")["result"]
        if len(results) != 1:
            raise RuntimeError(f"zone {zone} not found")
        return results[0]["id"]

    def record(self, zone_id: str, host: str) -> dict | None:
        results = self.call("GET", f"/zones/{zone_id}/dns_records?type=A&name={host}")["result"]
        return results[0] if results else None


def ensure_record(
    cloudflare: Cloudflare, zone_id: str, host: str, address: str, state: Path, now: Callable[[], float]
) -> str:
    """Make `host` an A record for `address` (TTL 60, DNS only), writing at most once per MIN_WRITE_SECONDS."""
    record = cloudflare.record(zone_id, host)
    if record and record["content"] == address and record.get("ttl") == TTL and record.get("proxied") is False:
        return f"{host} already points at {address}"
    if state.exists() and now() - float(state.read_text() or 0) < MIN_WRITE_SECONDS:
        return f"{host} should move to {address} but the last write was under {MIN_WRITE_SECONDS} s ago"
    body = {"type": "A", "name": host, "content": address, "ttl": TTL, "proxied": False}
    if record:
        cloudflare.call("PATCH", f"/zones/{zone_id}/dns_records/{record['id']}", body)
    else:
        cloudflare.call("POST", f"/zones/{zone_id}/dns_records", body)
    state.parent.mkdir(parents=True, exist_ok=True)
    state.write_text(str(now()))
    return f"{host} now points at {address}"


def private_address(value: str) -> str:
    """The LAN address, and only if it is one: this name is published in public DNS, so it must never carry anything
    but a private address, whatever a mistyped .env says."""
    address = ipaddress.IPv4Address(value.strip())
    if not address.is_private or address.is_loopback or address.is_unspecified:
        raise ValueError(f"{value!r} is not a private LAN address")
    return str(address)


def sync(
    host: str,
    zone: str,
    cloudflare: Cloudflare,
    fetch: Http,
    probes: tuple[str, ...] = DEFAULT_PROBES,
    state: Path = STATE,
    now: Callable[[], float] = time.time,
    zone_id: str = "",
    lan: tuple[str, str] | None = None,
) -> str:
    # A token scoped to DNS Edit on one zone may not be allowed to list zones, so the zone id can be given outright.
    zone_id = zone_id or cloudflare.zone_id(zone)
    results = []
    # The public record first: it is the one that must never go stale (it is what the certificate-less media base
    # resolves through), so nothing about the LAN record, a mistyped DEN_LAN included, may keep it from being maintained.
    address = observed_address(probes, fetch)
    if address is None:
        results.append("probes did not agree on an address: nothing written")
    else:
        results.append(ensure_record(cloudflare, zone_id, host, address, state, now))
    if lan:
        # The home-network name points at a constant, so it needs no probe and is reconciled every tick: after a move it
        # heals on the next one, instead of every LAN client trying a stale private address first and waiting it out.
        # A bad address raises here, after the public record has been dealt with, and fails the run visibly.
        lan_host, lan_address = lan
        lan_state = state.with_name(state.name + "-lan")
        results.append(ensure_record(cloudflare, zone_id, lan_host, private_address(lan_address), lan_state, now))
    return "; ".join(results)


def main() -> int:
    host = os.environ.get("DEN_PUBLIC_HOST", "")
    token = os.environ.get("CF_Token", "")
    if not host or not token:
        print("DEN_PUBLIC_HOST and CF_Token are required", file=sys.stderr)
        return 2
    zone = os.environ.get("DEN_PUBLIC_ZONE") or host.split(".", 1)[1]
    probes = tuple(os.environ.get("PUBLIC_IP_PROBES", "").split()) or DEFAULT_PROBES
    # Two probes must agree, so fewer would leave the record silently never updated: refuse it out loud instead.
    if len(probes) < 2:
        print("PUBLIC_IP_PROBES needs at least two URLs", file=sys.stderr)
        return 2
    zone_id = os.environ.get("CF_Zone_ID", "")
    if not zone_id:
        print("CF_Zone_ID is required in /etc/den/cloudflare-dns.env", file=sys.stderr)
        return 2
    lan_host = os.environ.get("DEN_LAN_HOST", "")
    lan_address = os.environ.get("DEN_LAN", "")
    lan = (lan_host, lan_address) if lan_host and lan_address else None
    try:
        print(sync(host, zone, Cloudflare(token, http), http, probes, zone_id=zone_id, lan=lan))
    except (OSError, RuntimeError, ValueError) as error:
        print(f"public host update failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
