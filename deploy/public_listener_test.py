#!/usr/bin/env python3

import subprocess
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import patch

import public_listener as listener


class FakeNft:
    def __init__(self) -> None:
        self.calls: list[tuple[list[str], str | None]] = []

    def __call__(self, args: list[str], stdin: str | None = None) -> None:
        self.calls.append((args, stdin))


class Clock:
    def __init__(self) -> None:
        self.now = 0.0

    def __call__(self) -> float:
        return self.now


class Request:
    def __init__(self, body: bytes, fail_ack: bool = False) -> None:
        self.body = body
        self.fail_ack = fail_ack
        self.sent = b""
        self.closed = False

    def settimeout(self, _timeout):
        pass

    def recv(self, _size):
        body, self.body = self.body, b""
        return body

    def sendall(self, data):
        if self.fail_ack and data == b"ok\n":
            raise BrokenPipeError()
        self.sent += data

    def close(self):
        self.closed = True


class TimedNft:
    """The behaviour of nft 1.1.3's timeout sets, as measured on the box: adding an element that is already present
    succeeds and leaves its timeout counting down, and only a flush followed by an add starts a fresh one."""

    # Derived, so shortening listener.TTL cannot leave this fake modelling the old timeout.
    TTL_SECONDS = int(listener.TTL[:-1]) * (60 if listener.TTL.endswith("m") else 1)

    def __init__(self) -> None:
        self.now = 0.0
        self.sets: dict[str, dict[str, float]] = {"sources4": {}, "sources6": {}}
        self.calls: list[tuple[list[str], str | None]] = []

    def alive(self, name: str) -> set[str]:
        return {source for source, expires in self.sets[name].items() if expires > self.now}

    def __call__(self, args: list[str], stdin: str | None = None) -> None:
        self.calls.append((args, stdin))
        if args[:1] == ["-f"]:
            for line in (stdin or "").splitlines():
                self._apply(line.split())
        else:
            self._apply(args)

    def _apply(self, words: list[str]) -> None:
        if words[:2] == ["flush", "set"]:
            self.sets[words[4]] = {}
        elif words[:2] == ["add", "element"]:
            elements = self.sets[words[4]]
            if words[6] not in elements or elements[words[6]] <= self.now:
                elements[words[6]] = self.now + self.TTL_SECONDS


class PublicListenerTests(unittest.TestCase):
    def test_a_refreshed_grant_outlives_its_own_timeout(self) -> None:
        # Re-adding an element does not extend it, so a refresh that only re-adds lets the grant expire one TTL
        # after it opened. The next poll adds it back, but until then the source's packets, an established stream
        # included, are dropped: a stall of up to a poll, every TTL, for as long as the film lasts.
        nft = TimedNft()
        gate = listener.Gate(nft)
        gate.open("203.0.113.7", "browser")
        for _ in range(40):  # twenty minutes of the helper's 30 s polling
            nft.now += listener.POLL_SECONDS
            self.assertEqual(nft.alive("sources4"), {"203.0.113.7/32"}, f"the grant lapsed at {nft.now:.0f} s")
            gate.refresh()
        self.assertEqual(nft.calls[-1][0], ["-f", "-"], "one atomic transaction, so the set is never empty")

    def test_an_unrefreshed_grant_does_expire(self) -> None:
        nft = TimedNft()
        gate = listener.Gate(nft)
        gate.open("203.0.113.7", "browser")
        nft.now += TimedNft.TTL_SECONDS + 1
        self.assertEqual(nft.alive("sources4"), set())

    def test_browser_scopes_ipv4_exactly(self) -> None:
        self.assertEqual(listener.normalized_source("203.0.113.7", "browser"), ("203.0.113.7/32", ""))

    def test_browser_refuses_an_ipv6_source_rather_than_granting_a_prefix_it_cannot_arrive_on(self) -> None:
        # den-edge sends "cast" for any IPv6 visitor (relay.rs:779) precisely because the media base is A-only.
        # If that ever changes, this must fail the open rather than grant a /64 the fetch will never come from.
        with self.assertRaises(ValueError):
            listener.normalized_source("2001:db8:abcd:12::7", "browser")

    def test_cast_opens_both_families(self) -> None:
        fake = FakeNft()
        gate = listener.Gate(fake)
        gate.open("203.0.113.7", "cast")
        self.assertEqual(gate.grants, {("4", "0.0.0.0/0"), ("6", "::/0")})
        self.assertEqual(len(fake.calls), 1)
        self.assertEqual(fake.calls[0][0], ["-f", "-"])
        self.assertIn(f"0.0.0.0/0 timeout {listener.TTL}", fake.calls[0][1])
        self.assertIn(f"::/0 timeout {listener.TTL}", fake.calls[0][1])

    def test_the_grant_timeout_survives_missed_refreshes_without_outliving_a_dead_helper(self) -> None:
        """The arithmetic behind listener.TTL, asserted rather than left in a comment.

        A live session rewrites every grant each POLL_SECONDS, so the timeout only governs a grant nobody is
        refreshing — the helper died abruptly and nothing flushed the sets. It has to clear several missed polls
        so a hiccup cannot cut a film short, and it has to be short enough that an abandoned grant is not an open
        firewall for long. It deliberately says nothing about how long the helper holds an unreachable den-remux:
        that hold refreshes the grants, so the timeout never governs it.
        """
        seconds = TimedNft.TTL_SECONDS
        self.assertGreaterEqual(seconds, 3 * listener.POLL_SECONDS, "a transient miss must not drop a live grant")
        self.assertLessEqual(seconds, 300, "an abandoned grant should not hold the firewall open for long")

    def test_every_command_the_helper_emits_is_a_verb_nft_has(self) -> None:
        # The fake accepts any text, which is how `update element` (a rule statement, not a CLI command) shipped and
        # made every session fail on the box with "syntax error, unexpected update".
        fake = FakeNft()
        gate = listener.Gate(fake, start=lambda: None, stop=lambda: None)
        gate.open("203.0.113.7", "browser")
        mutation = gate.open("203.0.113.8", "browser")
        gate.refresh()
        gate.rollback(mutation)
        gate.open("203.0.113.9", "cast")
        gate.refresh()
        gate.close_all(final=True)
        verbs = {args[0] for args, _ in fake.calls}
        self.assertLessEqual(verbs, {"add", "create", "delete", "destroy", "flush", "list", "-f"})
        self.assertNotIn("update", verbs)
        for _, stdin in fake.calls:
            self.assertNotIn("update element", stdin or "")

    def test_refresh_keeps_only_known_grants_and_close_flushes(self) -> None:
        fake = FakeNft()
        gate = listener.Gate(fake)
        gate.open("203.0.113.7", "browser")
        gate.refresh()
        gate.close_all()
        self.assertEqual(len(fake.calls), 4)
        self.assertFalse(gate.grants)
        self.assertEqual(fake.calls[-1][0][:2], ["flush", "set"])

    def test_cast_supersedes_exact_addresses_without_overlapping_intervals(self) -> None:
        fake = FakeNft()
        gate = listener.Gate(fake)
        gate.open("203.0.113.7", "browser")
        gate.open("203.0.113.8", "cast")
        before = len(fake.calls)
        gate.open("203.0.113.9", "browser")
        self.assertEqual(gate.grants, {("4", "0.0.0.0/0"), ("6", "::/0")})
        self.assertGreater(len(fake.calls), before, "opening also refreshes the fixed nft timeout")
        self.assertIn(("4", "203.0.113.7/32"), gate.remux_grants)
        self.assertIn(("4", "203.0.113.9/32"), gate.remux_grants)

    def test_reel_lease_is_exact_fixed_and_server_timed(self) -> None:
        clock = Clock()
        fake = FakeNft()
        gate = listener.Gate(fake, reel_enabled=True, clock=clock)
        gate.lease_reel("8.8.8.70")
        grant = ("4", "8.8.8.70/32")
        self.assertEqual(gate.grants, {grant})
        self.assertEqual(gate.reel_leases, {grant: listener.REEL_LEASE_SECONDS})
        self.assertIn(f"8.8.8.70/32 timeout {listener.TTL}", fake.calls[-1][1])

    def test_reel_lease_refreshes_its_fixed_deadline_even_at_capacity(self) -> None:
        clock = Clock()
        gate = listener.Gate(FakeNft(), reel_enabled=True, clock=clock)
        with patch.object(listener, "MAX_REEL_LEASES", 2):
            gate.lease_reel("8.8.8.70")
            gate.lease_reel("8.8.8.71")
            with self.assertRaises(RuntimeError):
                gate.lease_reel("8.8.8.72")
            clock.now = 90
            gate.lease_reel("8.8.8.70")
        self.assertEqual(len(gate.reel_leases), 2)
        self.assertEqual(gate.reel_leases[("4", "8.8.8.70/32")], 90 + listener.REEL_LEASE_SECONDS)

    def test_expired_reel_lease_frees_capacity_before_the_next_poll(self) -> None:
        clock = Clock()
        gate = listener.Gate(FakeNft(), reel_enabled=True, clock=clock)
        with patch.object(listener, "MAX_REEL_LEASES", 1):
            gate.lease_reel("8.8.8.70")
            clock.now = listener.REEL_LEASE_SECONDS
            gate.lease_reel("8.8.8.71")
        self.assertEqual(set(gate.reel_leases), {("4", "8.8.8.71/32")})

    def test_reel_rejects_disabled_or_invalid_sources(self) -> None:
        with self.assertRaises(RuntimeError):
            listener.Gate(FakeNft()).lease_reel("8.8.8.70")
        gate = listener.Gate(FakeNft(), reel_enabled=True)
        for source in ("::1", "2001:db8::7", "0.0.0.0", "10.0.0.1", "127.0.0.1", "224.0.0.1", "not-an-ip"):
            with self.subTest(source=source), self.assertRaises(ValueError):
                gate.lease_reel(source)

    def test_cast_wide_representation_preserves_and_restores_exact_reel_lease(self) -> None:
        gate = listener.Gate(FakeNft(), reel_enabled=True)
        reel = ("4", "8.8.8.70/32")
        gate.lease_reel("8.8.8.70")
        gate.open("203.0.113.8", "browser")
        gate.open("203.0.113.9", "cast")
        self.assertEqual(gate.grants, {("4", "0.0.0.0/0"), ("6", "::/0")})
        self.assertIn(reel, gate.reel_leases)
        with gate.lock:
            gate._clear_remux_locked()
        self.assertEqual(gate.grants, {reel})
        self.assertTrue(gate.active.is_set())

    def test_failed_cast_ack_restores_both_purposes_exactly(self) -> None:
        gate = listener.Gate(FakeNft(), reel_enabled=True)
        gate.lease_reel("8.8.8.70")
        gate.open("203.0.113.7", "browser")
        before = gate.snapshot()
        request = Request(b'{"open":true,"source":"203.0.113.8","scope":"cast"}\n', fail_ack=True)
        self.assertFalse(listener.serve_client(request, gate))
        self.assertEqual(gate.snapshot(), before)
        self.assertEqual(gate.grants, {("4", "203.0.113.7/32"), ("4", "8.8.8.70/32")})

    def test_failed_ack_does_not_resurrect_remux_cleared_while_ack_was_in_flight(self) -> None:
        gate = listener.Gate(FakeNft(), reel_enabled=True)
        gate.open("203.0.113.9", "cast")

        class RacingAck(Request):
            def sendall(self, data):
                if data == b"ok\n":
                    with gate.lock:
                        gate.remux_grants.clear()
                        gate._sync_grants_locked()
                    raise BrokenPipeError()
                super().sendall(data)

        request = RacingAck(b'{"lease":"reel","source":"8.8.8.70"}\n')
        self.assertFalse(listener.serve_client(request, gate))
        self.assertFalse(gate.remux_grants, "rollback must not resurrect the lifecycle-cleared Cast grant")
        self.assertFalse(gate.reel_leases, "the unacknowledged Reel lease itself is removed")

    def test_failed_ack_preserves_unrelated_expiry_while_removing_its_own_grant(self) -> None:
        clock = Clock()
        gate = listener.Gate(FakeNft(), reel_enabled=True, clock=clock)
        gate.lease_reel("8.8.8.70")

        class RacingAck(Request):
            def sendall(self, data):
                if data == b"ok\n":
                    clock.now = listener.REEL_LEASE_SECONDS
                    with gate.lock:
                        gate._expire_reel_locked()
                    raise BrokenPipeError()
                super().sendall(data)

        request = RacingAck(b'{"open":true,"source":"203.0.113.8","scope":"browser"}\n')
        self.assertFalse(listener.serve_client(request, gate))
        self.assertFalse(gate.remux_grants)
        self.assertFalse(gate.reel_leases, "rollback must not restore the independently expired Reel lease")

    def test_reel_socket_message_has_no_caller_chosen_firewall_parameters(self) -> None:
        gate = listener.Gate(FakeNft(), reel_enabled=True)
        request = Request(b'{"lease":"reel","source":"8.8.8.70"}\n')
        self.assertTrue(listener.serve_client(request, gate))
        self.assertEqual(request.sent, b"ok\n")
        for field in ("scope", "ttl", "port", "purpose"):
            body = ('{"lease":"reel","source":"8.8.8.71","%s":"bad"}\n' % field).encode()
            refused = Request(body)
            self.assertFalse(listener.serve_client(refused, gate), field)
            self.assertEqual(refused.sent, b"no\n")
        self.assertNotIn(("4", "8.8.8.71/32"), gate.reel_leases)

    def test_reel_only_mode_refuses_legacy_remux_grants(self) -> None:
        gate = listener.Gate(FakeNft(), remux_enabled=False, reel_enabled=True)
        gate.lease_reel("8.8.8.70")
        with self.assertRaises(RuntimeError):
            gate.open("203.0.113.7", "browser")

    def test_reel_only_expiry_never_queries_the_remux_gauge(self) -> None:
        clock = Clock()
        stopped = []
        idled = []
        gate = listener.Gate(
            FakeNft(), start=lambda: None, stop=lambda: stopped.append(True), reel_enabled=True, clock=clock
        )
        gate.lease_reel("8.8.8.70")
        clock.now = listener.REEL_LEASE_SECONDS
        with (
            patch.object(listener.time, "sleep", return_value=None),
            patch.object(listener, "active_sessions") as asked,
        ):
            listener.metrics_loop(gate, "", lambda: idled.append(True))
        asked.assert_not_called()
        self.assertEqual(idled, [True])
        self.assertEqual(stopped, [True])

    def test_remux_zero_restores_reel_then_reel_expiry_stops_proxy(self) -> None:
        clock = Clock()
        stopped = []
        idled = []
        fake = FakeNft()
        gate = listener.Gate(
            fake, start=lambda: None, stop=lambda: stopped.append(True), reel_enabled=True, clock=clock
        )
        gate.lease_reel("8.8.8.70")
        gate.open("203.0.113.9", "cast")
        moments = iter((30, listener.REEL_LEASE_SECONDS))

        def advance(_seconds):
            clock.now = next(moments)

        with (
            patch.object(listener.time, "sleep", side_effect=advance),
            patch.object(listener, "active_sessions", return_value=0) as asked,
        ):
            listener.metrics_loop(gate, "token", lambda: idled.append(True))
        asked.assert_called_once_with("token")
        self.assertEqual(idled, [True])
        self.assertEqual(stopped, [True])
        writes = [stdin for args, stdin in fake.calls if args == ["-f", "-"]]
        self.assertTrue(any("8.8.8.70/32" in (body or "") and "0.0.0.0/0" not in (body or "") for body in writes))

    def test_shutdown_clears_both_purposes_and_stops_once(self) -> None:
        stopped = []
        gate = listener.Gate(FakeNft(), start=lambda: None, stop=lambda: stopped.append(True), reel_enabled=True)
        gate.lease_reel("8.8.8.70")
        gate.open("203.0.113.7", "browser")
        gate.close_all(final=True)
        self.assertFalse(gate.grants)
        self.assertFalse(gate.remux_grants)
        self.assertFalse(gate.reel_leases)
        self.assertEqual(stopped, [True])
        with self.assertRaises(RuntimeError):
            gate.lease_reel("8.8.8.71")

    def test_restart_initialization_flushes_abandoned_in_process_leases(self) -> None:
        fake = FakeNft()
        old = listener.Gate(fake, reel_enabled=True)
        old.lease_reel("8.8.8.70")
        restarted = listener.Gate(fake, reel_enabled=True)
        restarted.initialize()
        self.assertFalse(restarted.reel_leases)
        self.assertIn("destroy table inet den_public", fake.calls[-1][1])

    def test_bad_scope_and_unspecified_source_fail(self) -> None:
        with self.assertRaises(ValueError):
            listener.normalized_source("203.0.113.7", "house")
        with self.assertRaises(ValueError):
            listener.normalized_source("0.0.0.0", "browser")

    def test_final_close_refuses_late_grants(self) -> None:
        gate = listener.Gate(FakeNft())
        gate.open("203.0.113.7", "browser")
        gate.close_all(final=True)
        with self.assertRaises(RuntimeError):
            gate.open("203.0.113.8", "browser")

    def test_failed_firewall_open_rolls_back_a_new_proxy(self) -> None:
        stopped = []

        def fail(_args, _stdin=None):
            raise subprocess.CalledProcessError(1, "nft")

        gate = listener.Gate(fail, start=lambda: None, stop=lambda: stopped.append(True))
        with self.assertRaises(subprocess.CalledProcessError):
            gate.open("203.0.113.7", "browser")
        self.assertEqual(stopped, [True])
        self.assertFalse(gate.proxy_running)

    def test_started_but_unready_proxy_is_stopped_or_keeps_the_drop_table(self) -> None:
        fake = FakeNft()
        stopped = []

        def started_but_unready():
            raise TimeoutError("Caddy started but did not bind in time")

        def stop_failed():
            stopped.append(True)
            raise RuntimeError("systemd could not stop Caddy")

        gate = listener.Gate(
            fake,
            start=started_but_unready,
            stop=stop_failed,
            inactive=lambda: (_ for _ in ()).throw(RuntimeError("still active")),
            reel_enabled=True,
            remux_enabled=False,
        )
        gate.initialize()
        with self.assertRaises(TimeoutError):
            gate.lease_reel("8.8.8.8")
        self.assertTrue(gate.proxy_running, "unknown service state must be represented as potentially running")
        with self.assertRaises(RuntimeError):
            gate.close_all(final=True)
        self.assertTrue(stopped)
        self.assertFalse(any(args[:2] == ["delete", "table"] for args, _ in fake.calls))

    def test_final_cleanup_removes_the_drop_table_only_after_inactivity_is_proved(self) -> None:
        fake = FakeNft()
        proved = []
        gate = listener.Gate(fake, inactive=lambda: proved.append(True))
        gate.initialize()
        gate.close_all(final=True)
        self.assertEqual(proved, [True])
        self.assertTrue(any(args[:2] == ["delete", "table"] for args, _ in fake.calls))

    def test_failed_cast_widening_preserves_an_existing_proxy_and_exact_grant(self) -> None:
        calls = []
        stopped = []

        def fail_ipv6(args, stdin=None):
            calls.append((args, stdin))
            if args == ["-f", "-"] and "sources6 { ::/0" in (stdin or ""):
                raise subprocess.CalledProcessError(1, "nft")

        gate = listener.Gate(fail_ipv6, start=lambda: None, stop=lambda: stopped.append(True))
        gate.open("203.0.113.7", "browser")
        with self.assertRaises(subprocess.CalledProcessError):
            gate.open("203.0.113.8", "cast")
        self.assertEqual(stopped, [])
        self.assertTrue(gate.proxy_running)
        self.assertEqual(gate.grants, {("4", "203.0.113.7/32")})
        self.assertEqual(gate.remux_grants, {("4", "203.0.113.7/32")})

    def test_failed_acknowledgement_rolls_the_grant_back_immediately(self) -> None:
        class FailedAck:
            def settimeout(self, _timeout):
                pass

            def recv(self, _size):
                return b'{"open":true,"source":"203.0.113.7","scope":"browser"}\n'

            def sendall(self, _data):
                raise BrokenPipeError()

            def close(self):
                pass

        stopped = []
        gate = listener.Gate(FakeNft(), start=lambda: None, stop=lambda: stopped.append(True))
        self.assertFalse(listener.serve_client(FailedAck(), gate))
        self.assertEqual(stopped, [True])
        self.assertFalse(gate.grants)
        self.assertFalse(gate.active.is_set())
        self.assertFalse(gate.accepting)

    def test_failed_later_acknowledgement_does_not_interrupt_an_active_session(self) -> None:
        class FailedAck:
            def settimeout(self, _timeout):
                pass

            def recv(self, _size):
                return b'{"open":true,"source":"203.0.113.8","scope":"browser"}\n'

            def sendall(self, _data):
                raise BrokenPipeError()

            def close(self):
                pass

        stopped = []
        gate = listener.Gate(FakeNft(), start=lambda: None, stop=lambda: stopped.append(True))
        gate.open("203.0.113.7", "browser")
        self.assertFalse(listener.serve_client(FailedAck(), gate))
        self.assertEqual(stopped, [])
        self.assertTrue(gate.proxy_running)
        self.assertTrue(gate.active.is_set())
        self.assertTrue(gate.accepting)
        self.assertEqual(gate.grants, {("4", "203.0.113.7/32")})

    def test_base_rules_rate_limit_new_tls_connections_per_source(self) -> None:
        rules = listener.base_rules()
        self.assertIn("set rates4 { type ipv4_addr; flags dynamic,timeout", rules)
        self.assertIn("timeout 1m; size 4096", rules)
        self.assertIn("limit rate 30/second burst 60 packets", rules)
        self.assertIn("ip saddr @sources4 tcp dport 443 ct state established,related accept", rules)
        self.assertIn("ip6 saddr @sources6 tcp dport 443 ct state established,related accept", rules)
        self.assertIn("update @rates6", rules)

    def test_base_rules_admit_only_the_home_lan_and_meter_its_new_connections(self) -> None:
        lan = listener.home_lan({"DEN_LAN": "192.0.2.10"})
        rules = listener.base_rules(lan)
        self.assertEqual(str(lan), "192.0.2.0/24")
        established = "ip saddr 192.0.2.0/24 tcp dport 443 ct state established,related accept"
        new = (
            "ip saddr 192.0.2.0/24 tcp dport 443 ct state new update @rates4 "
            "{ ip saddr timeout 1m limit rate 30/second burst 60 packets } accept"
        )
        for rule in (established, new):
            self.assertIn(rule, rules)
            self.assertLess(rules.index(rule), rules.index("tcp dport 443 drop"))
        # No blanket RFC1918 accept, and no unmetered accept of the LAN either.
        for private in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"):
            self.assertNotIn(private, rules)
        self.assertNotIn("192.0.2.0/24 tcp dport 443 accept", rules)

    def test_base_rules_without_a_lan_admit_no_private_source(self) -> None:
        rules = listener.base_rules()
        self.assertNotIn("saddr 10.", rules)
        self.assertNotIn("saddr 192.168", rules)
        self.assertIn("tcp dport 443 drop", rules)

    def test_home_lan_comes_from_the_configured_cidr_or_the_box_address(self) -> None:
        self.assertIsNone(listener.home_lan({}))
        self.assertEqual(str(listener.home_lan({"DEN_LAN": "10.1.2.3"})), "10.1.2.0/24")
        self.assertEqual(str(listener.home_lan({"DEN_LAN": "10.1.2.3", "DEN_LAN_CIDR": "10.1.0.0/16"})), "10.1.0.0/16")
        for bad in ({"DEN_LAN": "not-an-ip"}, {"DEN_LAN_CIDR": "8.8.8.0/24"}, {"DEN_LAN_CIDR": "fd00::/64"}):
            with self.assertRaises(SystemExit):
                listener.home_lan(bad)

    def test_gate_installs_the_lan_rules_it_was_given(self) -> None:
        fake = FakeNft()
        listener.Gate(fake, lan=listener.home_lan({"DEN_LAN": "192.0.2.10"})).initialize()
        self.assertIn("ip saddr 192.0.2.0/24", fake.calls[0][1])

    def run_metrics_loop(self, gate: "listener.Gate", answers: list) -> list:
        """Drive metrics_loop with a scripted sequence of what den-remux said, or raised, each poll."""
        idled: list = []
        with (
            patch.object(listener.time, "sleep", return_value=None),
            patch.object(listener, "active_sessions", side_effect=answers),
        ):
            listener.metrics_loop(gate, "token", lambda: idled.append(True))
        return idled

    def test_a_reachable_den_remux_reporting_no_sessions_closes_at_once(self) -> None:
        """An answer, not a silence: nobody is watching, so the gate has no business staying open."""
        fake = FakeNft()
        gate = listener.Gate(fake)
        gate.open("203.0.113.7", "browser")
        self.assertEqual(self.run_metrics_loop(gate, [0]), [True])
        self.assertFalse(gate.grants)
        self.assertFalse(gate.accepting)

    def test_an_unreachable_den_remux_holds_and_keeps_refreshing_the_grants(self) -> None:
        """Two minutes of not being able to ask must not end a film.

        This is the case that cut viewers off in practice: den-remux restarts, three polls fail, the gate is
        flushed and Caddy stopped while someone is watching. The grants must also be REWRITTEN while holding —
        the firewall matches the source address on every packet, so a lapsed timeout ends a transfer in flight.
        """
        polls = 4  # 4 x POLL_SECONDS = 120 s
        fake = FakeNft()
        gate = listener.Gate(fake)
        gate.open("203.0.113.7", "browser")
        before = len(fake.calls)
        self.assertEqual(self.run_metrics_loop(gate, [OSError("metrics down")] * polls + [0]), [True])
        refreshes = [args for args, _ in fake.calls[before:] if args[:1] == ["-f"]]
        self.assertEqual(len(refreshes), polls, "every held poll must rewrite the grants, not merely skip")

    def test_an_unreachable_den_remux_closes_once_the_session_would_be_gone(self) -> None:
        """Held, not held forever: past the bound den-remux has dropped the session this gate protected."""
        expected = max(1, round(listener.UNREACHABLE_HOLD_SECONDS / listener.POLL_SECONDS))
        fake = FakeNft()
        gate = listener.Gate(fake)
        gate.open("203.0.113.7", "browser")
        answers = [OSError("metrics down")] * (expected + 5)
        with (
            patch.object(listener.time, "sleep", return_value=None),
            patch.object(listener, "active_sessions", side_effect=answers) as asked,
        ):
            listener.metrics_loop(gate, "token", lambda: None)
        self.assertEqual(asked.call_count, expected, "closes on the bound, neither earlier nor later")
        self.assertFalse(gate.grants)
        self.assertFalse(gate.accepting)

    def test_the_hold_is_bounded_by_den_remux_dropping_the_session(self) -> None:
        """The number itself: den-remux's SESSION_IDLE_SECS is 600, and holding past it protects nothing."""
        self.assertLessEqual(listener.UNREACHABLE_HOLD_SECONDS, 600)
        self.assertGreater(
            listener.UNREACHABLE_HOLD_SECONDS,
            3 * listener.POLL_SECONDS,
            "must outlast an ordinary restart, which is what the old three-poll limit failed to do",
        )

    def test_zero_session_decision_cannot_acknowledge_a_late_grant(self) -> None:
        gate = listener.Gate(FakeNft())
        gate.open("203.0.113.7", "browser")
        observing = threading.Event()
        release = threading.Event()
        attempted = threading.Event()
        finished = threading.Event()
        errors = []

        def count(_token):
            observing.set()
            release.wait(1)
            return 0

        def late_open():
            attempted.set()
            try:
                gate.open("203.0.113.8", "browser")
            except Exception as error:
                errors.append(error)
            finally:
                finished.set()

        with (
            patch.object(listener.time, "sleep", return_value=None),
            patch.object(listener, "active_sessions", side_effect=count),
        ):
            monitor = threading.Thread(target=listener.metrics_loop, args=(gate, "token", lambda: None))
            monitor.start()
            self.assertTrue(observing.wait(1))
            opener = threading.Thread(target=late_open)
            opener.start()
            self.assertTrue(attempted.wait(1))
            self.assertFalse(finished.wait(0.05), "open waits behind the zero-session decision")
            release.set()
            self.assertTrue(finished.wait(1))
            monitor.join(1)
            opener.join(1)
        self.assertEqual(len(errors), 1)
        self.assertIsInstance(errors[0], RuntimeError)

    def test_initialize_falls_back_when_destroy_is_unsupported(self) -> None:
        calls = []

        def run(args, stdin=None):
            calls.append((args, stdin))
            if len(calls) == 1:
                raise subprocess.CalledProcessError(1, args)

        listener.Gate(run).initialize()
        self.assertEqual(calls[1][0][:3], ["list", "table", "inet"])
        self.assertNotIn("destroy table", calls[2][1])
        self.assertIn("delete table", calls[2][1])

    def test_listening_reads_a_tcp_listener_on_the_port(self) -> None:
        header = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n"
        row = "   0: 00000000:01BB 00000000:0000 {state} 00000000:00000000 00:00000000 00000000     0        0 1 1\n"
        with tempfile.TemporaryDirectory() as directory:
            table = Path(directory) / "tcp"
            for state, expected in (("0A", True), ("01", False)):
                table.write_text(header + row.format(state=state))
                with patch.object(listener, "Path", lambda _name, table=table: table):
                    self.assertEqual(listener.listening(443), expected)
                    self.assertFalse(listener.listening(8443))

    def test_start_proxy_waits_for_the_port_and_gives_up(self) -> None:
        polls = iter([False, False, True])
        with (
            patch.object(listener.subprocess, "run"),
            patch.object(listener, "listening", side_effect=lambda _port: next(polls)),
            patch.object(listener.time, "sleep"),
        ):
            listener.start_proxy()
        with (
            patch.object(listener.subprocess, "run"),
            patch.object(listener, "listening", return_value=False),
            patch.object(listener.time, "sleep"),
            patch.object(listener.time, "monotonic", side_effect=[0, 1, 99]),
        ):
            with self.assertRaises(TimeoutError):
                listener.start_proxy()

    def test_start_proxy_fails_when_the_unit_did_not_stay_active(self) -> None:
        # A unit whose certificate condition fails "starts" with exit 0 and never runs.
        def run(args, **_kwargs):
            if args[1] == "is-active":
                raise subprocess.CalledProcessError(3, args)

        with patch.object(listener.subprocess, "run", side_effect=run):
            with self.assertRaises(subprocess.CalledProcessError):
                listener.start_proxy()

    def test_stop_proxy_proves_the_unit_is_inactive(self) -> None:
        active = subprocess.CompletedProcess([], 0, stdout="active\n")
        inactive = subprocess.CompletedProcess([], 0, stdout="inactive\n")
        with patch.object(listener.subprocess, "run", side_effect=[subprocess.CompletedProcess([], 0), inactive]):
            listener.stop_proxy()
        with patch.object(listener.subprocess, "run", side_effect=[subprocess.CompletedProcess([], 0), active]):
            with self.assertRaises(RuntimeError):
                listener.stop_proxy()

    def test_inactivity_proof_rejects_transitional_or_unknown_states(self) -> None:
        for state in ("active", "activating", "deactivating", "reloading", ""):
            with self.subTest(state=state):
                result = subprocess.CompletedProcess([], 0, stdout=state + "\n")
                with patch.object(listener.subprocess, "run", return_value=result):
                    with self.assertRaises(RuntimeError):
                        listener.prove_proxy_inactive()

    def test_inactivity_proof_accepts_only_terminal_stopped_states(self) -> None:
        for state in ("inactive", "failed"):
            with self.subTest(state=state):
                result = subprocess.CompletedProcess([], 0, stdout=state + "\n")
                with patch.object(listener.subprocess, "run", return_value=result):
                    listener.prove_proxy_inactive()

    def test_inactivity_proof_rejects_systemctl_errors(self) -> None:
        failure = subprocess.CalledProcessError(1, ["systemctl", "show"])
        with patch.object(listener.subprocess, "run", side_effect=failure):
            with self.assertRaises(subprocess.CalledProcessError):
                listener.prove_proxy_inactive()


if __name__ == "__main__":
    unittest.main()
