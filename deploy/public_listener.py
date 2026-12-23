#!/usr/bin/env python3
"""Open public TCP/443 only for bounded remux sessions or short Reel source leases."""

from __future__ import annotations

import argparse
import ipaddress
import json
import os
import re
import select
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Callable

TABLE = "den_public"
SOCKET = Path("/run/den-public/listener.sock")
# How long a grant survives without being rewritten. It is NOT how long a session may last: a live session
# rewrites every grant every POLL_SECONDS, so this only decides how long an ABANDONED grant lingers — the case
# where this helper dies abruptly and nothing flushes the sets. Three minutes tolerates five missed refreshes,
# so it cannot cut a film short; it just shortens the window in which a dead helper leaves the firewall open.
# Kept global rather than per-grant on purpose: a caller-supplied timeout would mean new state and new
# validation in the one component that runs as root holding the gate, and its safety case is that it is trivial.
TTL = "3m"
POLL_SECONDS = 30
# A Reel activation can only lease its exact source address. The caller cannot choose the firewall scope, port,
# duration or nft timeout. Repeating the same activation refreshes this fixed in-process deadline; after a helper
# crash nft's shorter TTL is the backstop. The cap bounds both Python memory and nft set size under public traffic.
REEL_LEASE_SECONDS = 10 * 60
MAX_REEL_LEASES = 256
# How long the gate is held when den-remux cannot be ASKED how many sessions exist, as opposed to answering
# none. Bounded by den-remux's own SESSION_IDLE_SECS (600): it discards a session after ten minutes of silence,
# so a grant held longer than that can only outlive the session it was protecting. Counted in polls rather than
# read from a clock, since each pass sleeps exactly POLL_SECONDS; a poll that blocks on the metrics timeout
# makes the real hold slightly longer than the nominal ten minutes, which errs towards the viewer.
UNREACHABLE_HOLD_SECONDS = 600
# Inside den-edge's 10 s wait for this helper's answer, with room for the firewall step after it.
LISTEN_WAIT_SECONDS = 8
METRIC = re.compile(r"^remux_public_sessions\s+([0-9]+(?:\.[0-9]+)?)$", re.MULTILINE)
Run = Callable[[list[str], str | None], None]
Action = Callable[[], None]


def nft_run(argv: list[str], stdin: str | None = None) -> None:
    subprocess.run(["nft", *argv], input=stdin, text=True, check=True)


def start_proxy() -> None:
    subprocess.run(["systemctl", "start", "den-public-proxy.service"], check=True)
    # A unit whose ConditionPathExists fails (no certificate yet) starts "successfully" without running, so
    # prove it is up before the firewall opens for a port nothing listens on.
    subprocess.run(["systemctl", "is-active", "--quiet", "den-public-proxy.service"], check=True)
    # `systemctl start` returns before Caddy has bound its port (about 4.7 s on the first start after a pull), so
    # acknowledge the session only once :443 is being listened on.
    deadline = time.monotonic() + LISTEN_WAIT_SECONDS
    while not listening(443):
        if time.monotonic() >= deadline:
            raise TimeoutError("den-public-proxy is not listening on :443")
        time.sleep(0.1)
    # It may have bound and then exited while the loop observed the socket. Do not open nft from a stale sample.
    subprocess.run(["systemctl", "is-active", "--quiet", "den-public-proxy.service"], check=True)


def prove_proxy_inactive() -> None:
    """Return only when systemd says the public proxy is not active."""
    result = subprocess.run(
        ["systemctl", "show", "--property=ActiveState", "--value", "den-public-proxy.service"],
        check=True,
        capture_output=True,
        text=True,
    )
    state = result.stdout.strip()
    if state not in {"inactive", "failed"}:
        raise RuntimeError(f"den-public-proxy is not proven inactive (ActiveState={state or 'unknown'})")


def listening(port: int) -> bool:
    """Whether this network namespace has a TCP listener on `port`; Caddy shares it (host networking)."""
    for table in ("/proc/net/tcp", "/proc/net/tcp6"):
        try:
            lines = Path(table).read_text().splitlines()[1:]
        except OSError:
            continue
        for line in lines:
            fields = line.split()
            if fields[3] == "0A" and int(fields[1].rsplit(":", 1)[1], 16) == port:
                return True
    return False


def stop_proxy() -> None:
    subprocess.run(["systemctl", "stop", "den-public-proxy.service"], check=True)
    prove_proxy_inactive()


def home_lan(environ: dict[str, str] | os._Environ[str] = os.environ) -> ipaddress.IPv4Network | None:
    """The home LAN: DEN_LAN_CIDR, else the /24 around DEN_LAN (the box's own address); None when neither is set."""
    cidr = environ.get("DEN_LAN_CIDR", "").strip()
    address = environ.get("DEN_LAN", "").strip()
    if not cidr and not address:
        return None
    try:
        network = ipaddress.ip_network(cidr or f"{address}/24", strict=False)
    except ValueError as error:
        raise SystemExit(f"DEN_LAN_CIDR/DEN_LAN is not an IPv4 network: {error}") from error
    if network.version != 4 or not network.is_private:
        raise SystemExit("DEN_LAN_CIDR/DEN_LAN must be a private IPv4 network")
    return network


def base_rules(lan: ipaddress.IPv4Network | None = None) -> str:
    # The home router loops a LAN browser's request for the public name back in from a LAN address, never from the
    # public one its lease names. Only the home LAN is admitted ahead of the grants, and a NEW connection from it
    # takes the same per-source meter as a public one; any other private address falls through to the drop.
    lan_rules = ""
    if lan is not None:
        lan_rules = f"""    ip saddr {lan} tcp dport 443 ct state established,related accept
    ip saddr {lan} tcp dport 443 ct state new update @rates4 {{ ip saddr timeout 1m limit rate 30/second burst 60 packets }} accept
"""
    return f"""destroy table inet {TABLE}
table inet {TABLE} {{
  set sources4 {{ type ipv4_addr; flags interval,timeout; }}
  set sources6 {{ type ipv6_addr; flags interval,timeout; }}
  set rates4 {{ type ipv4_addr; flags dynamic,timeout; timeout 1m; size 4096; }}
  set rates6 {{ type ipv6_addr; flags dynamic,timeout; timeout 1m; size 4096; }}
  chain input {{
    type filter hook input priority -10; policy accept;
{lan_rules}    ip saddr @sources4 tcp dport 443 ct state established,related accept
    ip6 saddr @sources6 tcp dport 443 ct state established,related accept
    ip saddr @sources4 tcp dport 443 ct state new update @rates4 {{ ip saddr timeout 1m limit rate 30/second burst 60 packets }} accept
    ip6 saddr @sources6 tcp dport 443 ct state new update @rates6 {{ ip6 saddr timeout 1m limit rate 30/second burst 60 packets }} accept
    tcp dport 443 drop
  }}
}}
"""


def normalized_source(value: str, scope: str) -> tuple[str, str]:
    if scope == "cast":
        return "0.0.0.0/0", "::/0"
    if scope != "browser":
        raise ValueError("unknown scope")
    address = ipaddress.ip_address(value)
    if address.is_unspecified or address.is_multicast:
        raise ValueError("invalid source")
    if address.version == 4:
        return f"{address}/32", ""
    # Refused rather than granted, and unreachable in practice: den-edge never asks for "browser" with an IPv6
    # source (den-edge relay.rs:779, `let wide = cast || source.is_ipv6()`). It cannot, because the media base
    # resolves A-only — a visitor Cloudflare saw over IPv6 fetches the video from an IPv4 address this side never
    # sees, so a grant derived from the IPv6 one opens a prefix the session will never arrive on. This used to
    # return that /64, which read like a working narrow grant and would have dropped the fetch it was meant to
    # admit. Failing here instead surfaces as a refused session rather than a silent stall.
    raise ValueError("browser scope needs an IPv4 source; an IPv6 visitor is opened as cast")


def normalized_reel_source(value: str) -> tuple[str, str]:
    """An exact source for the direct Reel origin; never a caller-selected scope."""
    address = ipaddress.ip_address(value)
    if address.version != 4 or not address.is_global or address.is_multicast:
        raise ValueError("reel lease needs a public IPv4 source")
    return "4", f"{address}/32"


@dataclass
class GrantMutation:
    """The request-scoped inverse of one grant change.

    The lifecycle thread can expire leases or clear remux while the three-byte acknowledgement is in
    flight. Rolling back a whole snapshot would resurrect that independently removed authority. The
    inverse below removes only what this request added, or restores only the deadline it replaced.
    """

    added_remux: set[tuple[str, str]]
    reel_grant: tuple[str, str] | None = None
    previous_reel_deadline: float | None = None
    applied_reel_deadline: float | None = None


class Gate:
    def __init__(
        self,
        run: Run = nft_run,
        start: Action | None = None,
        stop: Action | None = None,
        inactive: Action | None = None,
        *,
        remux_enabled: bool = True,
        reel_enabled: bool = False,
        clock: Callable[[], float] = time.monotonic,
        lan: ipaddress.IPv4Network | None = None,
    ) -> None:
        self.lan = lan
        self.run = run
        self.start = start
        self.stop = stop
        self.inactive = inactive
        self.remux_enabled = remux_enabled
        self.reel_enabled = reel_enabled
        self.clock = clock
        # Logical state stays purpose-scoped. In particular a temporary all-source Cast interval changes only the
        # effective nft representation; exact Reel leases remain here and are restored when remux becomes idle.
        self.remux_grants: set[tuple[str, str]] = set()
        self.reel_leases: dict[tuple[str, str], float] = {}
        self.grants: set[tuple[str, str]] = set()
        self.proxy_running = False
        self.accepting = True
        self.lock = threading.Lock()
        self.active = threading.Event()

    def initialize(self) -> None:
        # `destroy` is idempotent on modern nft. Older versions get an atomic delete+replacement transaction:
        # if a replacement rule is invalid, nft rolls it all back and preserves the old drop table.
        try:
            self.run(["-f", "-"], base_rules(self.lan))
        except subprocess.CalledProcessError:
            try:
                self.run(["list", "table", "inet", TABLE], None)
            except subprocess.CalledProcessError:
                exists = False
            else:
                exists = True
            replacement = base_rules(self.lan).replace(f"destroy table inet {TABLE}\n", "")
            if exists:
                replacement = f"delete table inet {TABLE}\n{replacement}"
            self.run(["-f", "-"], replacement)

    def snapshot(self) -> tuple[set[tuple[str, str]], dict[tuple[str, str], float]]:
        return self.remux_grants.copy(), self.reel_leases.copy()

    def _desired_grants_locked(self) -> set[tuple[str, str]]:
        if ("4", "0.0.0.0/0") in self.remux_grants:
            return {("4", "0.0.0.0/0"), ("6", "::/0")}
        return self.remux_grants | set(self.reel_leases)

    def _sync_grants_locked(self) -> None:
        desired = self._desired_grants_locked()
        if desired:
            self._write_grants(desired)
        else:
            for family in ("4", "6"):
                self.run(["flush", "set", "inet", TABLE, f"sources{family}"], None)
        self.grants = desired
        if desired:
            self.active.set()
        else:
            self.active.clear()

    def _ensure_proxy_locked(self) -> bool:
        started = False
        if not self.proxy_running and self.start is not None:
            # Starting a service is side-effecting even when its later readiness check raises. Record ownership
            # first, so every exception path either proves it stopped or retains the nft drop table.
            self.proxy_running = True
            try:
                self.start()
                started = True
            except Exception:
                if self.stop is not None:
                    try:
                        self.stop()
                    except Exception:
                        # Unknown/running is the safe state: final cleanup will keep the drop table and retry stop.
                        pass
                    else:
                        self.proxy_running = False
                raise
        return started

    def open(self, source: str, scope: str) -> GrantMutation:
        """Open a legacy remux grant. Its scope remains a fixed two-value protocol with den-edge."""
        v4, v6 = normalized_source(source, scope)
        with self.lock:
            if not self.accepting:
                raise RuntimeError("listener is closing")
            if not self.remux_enabled:
                raise RuntimeError("remux public media is disabled")
            previous = self.snapshot()
            previous_remux = self.remux_grants.copy()
            started = False
            try:
                started = self._ensure_proxy_locked()
                if v4:
                    self.remux_grants.add(("4", v4))
                if v6:
                    self.remux_grants.add(("6", v6))
                self._sync_grants_locked()
            except Exception:
                self.remux_grants, self.reel_leases = previous
                if started and not self._desired_grants_locked() and self.stop is not None:
                    try:
                        self.stop()
                    except Exception:
                        pass
                    else:
                        self.proxy_running = False
                raise
            return GrantMutation(added_remux=self.remux_grants - previous_remux)

    def lease_reel(self, source: str) -> GrantMutation:
        grant = normalized_reel_source(source)
        with self.lock:
            if not self.accepting:
                raise RuntimeError("listener is closing")
            if not self.reel_enabled:
                raise RuntimeError("reel direct media is disabled")
            self._expire_reel_locked()
            previous = self.snapshot()
            if grant not in self.reel_leases and len(self.reel_leases) >= MAX_REEL_LEASES:
                raise RuntimeError("reel lease capacity reached")
            started = False
            previous_deadline = self.reel_leases.get(grant)
            applied_deadline = self.clock() + REEL_LEASE_SECONDS
            try:
                started = self._ensure_proxy_locked()
                self.reel_leases[grant] = applied_deadline
                self._sync_grants_locked()
            except Exception:
                self.remux_grants, self.reel_leases = previous
                if started and not self._desired_grants_locked() and self.stop is not None:
                    try:
                        self.stop()
                    except Exception:
                        pass
                    else:
                        self.proxy_running = False
                raise
            return GrantMutation(
                added_remux=set(),
                reel_grant=grant,
                previous_reel_deadline=previous_deadline,
                applied_reel_deadline=applied_deadline,
            )

    def _write_grants(self, grants: set[tuple[str, str]]) -> None:
        """Make the sets hold exactly `grants`, each with a fresh timeout, in one atomic nft transaction.

        This is the only way to extend a grant: re-adding an element leaves its timeout counting down, and a
        delete followed by an add would leave a gap between the two commands. Applied together there is no moment
        the sets are empty.
        """
        lines = [
            f"flush set inet {TABLE} sources4",
            f"flush set inet {TABLE} sources6",
        ]
        for family, source in sorted(grants):
            lines.append(f"add element inet {TABLE} sources{family} {{ {source} timeout {TTL} }}")
        self.run(["-f", "-"], "\n".join(lines) + "\n")

    def rollback(self, mutation: GrantMutation) -> None:
        """Undo only one unacknowledged request, preserving concurrent lifecycle decisions."""
        with self.lock:
            self.remux_grants.difference_update(mutation.added_remux)
            if mutation.reel_grant is not None:
                current = self.reel_leases.get(mutation.reel_grant)
                # Do not overwrite a later refresh or resurrect a lease the lifecycle thread expired.
                if current == mutation.applied_reel_deadline:
                    previous = mutation.previous_reel_deadline
                    if previous is not None and previous > self.clock():
                        self.reel_leases[mutation.reel_grant] = previous
                    else:
                        self.reel_leases.pop(mutation.reel_grant, None)
            if self._desired_grants_locked():
                self._sync_grants_locked()
            else:
                self.accepting = False
                self._close_all_locked(destroy=True)

    def _expire_reel_locked(self) -> bool:
        now = self.clock()
        expired = [grant for grant, deadline in self.reel_leases.items() if deadline <= now]
        for grant in expired:
            del self.reel_leases[grant]
        return bool(expired)

    def _clear_remux_locked(self) -> None:
        self.remux_grants.clear()
        self._sync_grants_locked()

    def _refresh_locked(self) -> None:
        if self._desired_grants_locked():
            self._sync_grants_locked()

    def refresh(self) -> None:
        with self.lock:
            self._refresh_locked()

    def _close_all_locked(self, destroy: bool = False, force: bool = False) -> None:
        if not self.grants and not self.proxy_running and not destroy and not force:
            return
        errors: list[Exception] = []
        # Try every cleanup step. One broken nft set must not keep Caddy and this helper resident forever.
        for family in ("4", "6"):
            try:
                self.run(["flush", "set", "inet", TABLE, f"sources{family}"], None)
            except Exception as error:
                errors.append(error)
        self.remux_grants.clear()
        self.reel_leases.clear()
        self.grants.clear()
        self.active.clear()
        if self.proxy_running and self.stop is not None:
            try:
                self.stop()
            except Exception as error:
                errors.append(error)
            else:
                self.proxy_running = False
        # At clean idle there is no listener on :443, so remove the hook and its dynamic meters entirely. If
        # stopping Caddy failed, retain the drop table rather than expose the still-running proxy.
        inactive = False
        if destroy and not self.proxy_running and self.inactive is not None:
            try:
                self.inactive()
            except Exception as error:
                errors.append(error)
            else:
                inactive = True
        if destroy and inactive:
            try:
                self.run(["delete", "table", "inet", TABLE], None)
            except Exception as error:
                errors.append(error)
        if errors:
            raise errors[0]

    def close_all(self, final: bool = False) -> None:
        with self.lock:
            if final:
                self.accepting = False
            self._close_all_locked(destroy=final)


def active_sessions(token: str) -> int:
    request = urllib.request.Request(
        "http://127.0.0.1:8095/metrics", headers={"Authorization": f"Bearer {token}"}
    )
    with urllib.request.urlopen(request, timeout=3) as response:
        body = response.read(128_000).decode("utf-8", "replace")
    match = METRIC.search(body)
    if match is None:
        raise ValueError("remux_public_sessions missing")
    return int(float(match.group(1)))


def metrics_loop(gate: Gate, token: str, idle: Action) -> None:
    # "Nobody is watching" and "I cannot ask" are different answers and must not share a counter. The first is a
    # decision and closing on it is right. The second is ignorance, and closing on it cut a healthy viewer off
    # mid-film every time den-remux restarted: three failed polls, ninety seconds, gate flushed, Caddy stopped.
    # Ignorance now holds what it has — refreshing it, because the firewall matches the source address on EVERY
    # packet including one mid-transfer, so letting the timeout lapse ends a film rather than merely refusing a
    # new one — until den-remux would have dropped the session anyway.
    unreachable = 0
    hold_polls = max(1, round(UNREACHABLE_HOLD_SECONDS / POLL_SECONDS))
    while True:
        # No timer at idle: the thread sleeps in the kernel until either purpose has a grant.
        gate.active.wait()
        time.sleep(POLL_SECONDS)
        if not gate.active.is_set():
            continue
        stop = False
        # Hold the same lock as both open paths across observation and decision. Remux reaching zero clears only
        # remux's logical grants; unexpired Reel leases are rewritten exactly and keep Caddy alive.
        with gate.lock:
            gate._expire_reel_locked()
            if gate.remux_grants:
                try:
                    sessions = active_sessions(token)
                except Exception:
                    unreachable += 1
                    if unreachable >= hold_polls:
                        # Long enough that den-remux discarded anything protected by this purpose. Reel is an
                        # independent lease and must neither inherit this hold nor be discarded with it.
                        gate.remux_grants.clear()
                        unreachable = 0
                else:
                    unreachable = 0
                    if sessions == 0:
                        gate.remux_grants.clear()
            else:
                unreachable = 0

            if gate._desired_grants_locked():
                try:
                    gate._sync_grants_locked()
                except Exception as error:
                    print(f"public listener refresh failed: {error}", file=sys.stderr)
            else:
                gate.accepting = False
                stop = True
                try:
                    gate._close_all_locked(destroy=True)
                except Exception as error:
                    print(f"public listener cleanup failed: {error}", file=sys.stderr)
        if stop:
            idle()
            return


def serve_client(connection: socket.socket, gate: Gate) -> bool:
    granted = False
    opened = False
    mutation: GrantMutation | None = None
    try:
        connection.settimeout(2)
        data = b""
        while len(data) <= 2048 and b"\n" not in data:
            part = connection.recv(2048 - len(data))
            if not part:
                break
            data += part
        message = json.loads(data.split(b"\n", 1)[0])
        if set(message) == {"open", "source", "scope"} and message["open"] is True:
            mutation = gate.open(str(message["source"]), str(message["scope"]))
        elif set(message) == {"lease", "source"} and message["lease"] == "reel":
            # This protocol intentionally has no port, scope or TTL fields. It is accepted only from the local
            # uid-owned socket; a future den-edge activation endpoint may ask for this one fixed lease shape.
            mutation = gate.lease_reel(str(message["source"]))
        else:
            raise ValueError("invalid request")
        opened = True
        connection.sendall(b"ok\n")
        granted = True
    except Exception:
        if opened:
            # The caller never received the acknowledgement, so it cannot use the new capability. Undo only this
            # request: the lifecycle thread may have expired or cleared older authority while the ACK was in flight.
            try:
                assert mutation is not None
                gate.rollback(mutation)
            except Exception as error:
                print(f"public listener acknowledgement rollback failed: {error}", file=sys.stderr)
        try:
            connection.sendall(b"no\n")
        except OSError:
            pass
    finally:
        connection.close()
    return granted


def serve(gate: Gate, token: str, path: Path = SOCKET) -> None:
    activated = os.environ.get("LISTEN_PID") == str(os.getpid()) and int(os.environ.get("LISTEN_FDS", "0")) >= 1
    if activated:
        server = socket.socket(fileno=3)
    else:
        path.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
        path.unlink(missing_ok=True)
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        server.bind(str(path))
        os.chmod(path, 0o660)
        try:
            os.chown(path, 65532, 65532)
        except PermissionError:
            if os.geteuid() == 0:
                raise
        server.listen(16)

    stopping = threading.Event()

    def idle() -> None:
        # Do not shutdown an activation socket: systemd retains another descriptor for the same socket, and
        # shutdown would poison that copy too. The active-only select timeout below notices this flag promptly.
        stopping.set()

    previous_handlers: dict[int, object] = {}
    if threading.current_thread() is threading.main_thread():
        for signum in (signal.SIGTERM, signal.SIGINT):
            previous_handlers[signum] = signal.getsignal(signum)
            signal.signal(signum, lambda _signum, _frame: stopping.set())

    threading.Thread(target=metrics_loop, args=(gate, token, idle), daemon=True).start()
    try:
        while not stopping.is_set():
            readable, _, _ = select.select([server], [], [], 1.0)
            if not readable:
                continue
            connection, _ = server.accept()
            # One fixed local client (den-edge), one tiny message. Sequential handling plus a short timeout keeps
            # memory bounded even if that client is compromised or wedged.
            if not serve_client(connection, gate) and not gate.active.is_set():
                # A refused activation must return to zero baseline too; systemd keeps the socket for a retry.
                try:
                    gate.close_all(final=True)
                except Exception as error:
                    print(f"public listener cleanup failed: {error}", file=sys.stderr)
                stopping.set()
    except OSError:
        pass
    finally:
        server.close()
        if gate.grants or gate.proxy_running:
            try:
                gate.close_all(final=True)
            except Exception as error:
                print(f"public listener shutdown cleanup failed: {error}", file=sys.stderr)
        for signum, handler in previous_handlers.items():
            signal.signal(signum, handler)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("command", nargs="?", choices=("serve",), default="serve")
    parser.add_argument("--socket", type=Path, default=SOCKET)
    args = parser.parse_args()
    token = os.environ.get("METRICS_TOKEN", "")
    reel_enabled = os.environ.get("REEL_DIRECT_ENABLED") == "1"
    if not token and not reel_enabled:
        raise SystemExit("METRICS_TOKEN or REEL_DIRECT_ENABLED=1 is required")
    stop_proxy()
    gate = Gate(
        start=start_proxy,
        stop=stop_proxy,
        inactive=prove_proxy_inactive,
        remux_enabled=bool(token),
        reel_enabled=reel_enabled,
        lan=home_lan(),
    )
    gate.initialize()
    serve(gate, token, args.socket)


if __name__ == "__main__":
    main()
