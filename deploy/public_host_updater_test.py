#!/usr/bin/env python3

import json
import os
import tempfile
import unittest
import urllib.error
from pathlib import Path
from unittest.mock import patch

import public_host_updater as updater

HOST = "abc123.example.xyz"
LAN_HOST = "lan456.example.xyz"
LAN = "192.168.50.10"
ZONE = "example.xyz"
PROBES = ("https://probe-one.example/trace", "https://probe-two.example/ip")
# The documentation ranges (203.0.113.0/24, 198.51.100.0/24) are not global, so the updater rightly ignores them;
# these are ordinary global addresses.
HOME = "93.184.216.34"
ELSEWHERE = "93.184.216.35"
TRACE = f"fl=1\nh=1.1.1.1\nip={HOME}\nvisit_scheme=https\n"


class FakeInternet:
    """Two probes and the three Cloudflare calls the updater makes."""

    def __init__(self, *, probe_one=TRACE, probe_two=HOME + "\n", record=None, lan_record=None) -> None:
        self.answers = {PROBES[0]: probe_one, PROBES[1]: probe_two}
        self.record = record
        self.lan_record = lan_record
        self.writes: list[tuple[str, str, dict]] = []

    def __call__(self, method, url, headers, body):
        if url in self.answers:
            answer = self.answers[url]
            if isinstance(answer, Exception):
                raise answer
            return 200, answer
        payload = json.loads(body) if body else None
        if url.endswith(f"/zones?name={ZONE}"):
            return 200, json.dumps({"success": True, "result": [{"id": "zone1"}]})
        if url.endswith(f"/dns_records?type=A&name={HOST}"):
            return 200, json.dumps({"success": True, "result": [self.record] if self.record else []})
        if url.endswith(f"/dns_records?type=A&name={LAN_HOST}"):
            return 200, json.dumps({"success": True, "result": [self.lan_record] if self.lan_record else []})
        if method in ("POST", "PATCH"):
            self.writes.append((method, url, payload))
            return 200, json.dumps({"success": True, "result": {}})
        raise AssertionError(f"unexpected call {method} {url}")


def record(content: str, ttl: int = 60, proxied: bool = False) -> dict:
    return {"id": "rec1", "content": content, "ttl": ttl, "proxied": proxied}


class PublicHostUpdaterTests(unittest.TestCase):
    def sync(self, internet: FakeInternet, state: Path, now: float = 1000.0) -> str:
        return updater.sync(
            HOST, ZONE, updater.Cloudflare("token", internet), internet, PROBES, state, lambda: now
        )

    def sync_with_lan(self, internet: FakeInternet, state: Path, now: float = 1000.0) -> str:
        return updater.sync(
            HOST, ZONE, updater.Cloudflare("token", internet), internet, PROBES, state, lambda: now,
            lan=(LAN_HOST, LAN),
        )

    def test_the_lan_name_is_created_pointing_at_the_private_address(self) -> None:
        internet = FakeInternet(record=record(HOME))
        with tempfile.TemporaryDirectory() as directory:
            self.sync_with_lan(internet, Path(directory) / "last-write")
        self.assertEqual(len(internet.writes), 1)
        method, url, body = internet.writes[0]
        self.assertEqual(method, "POST")
        self.assertEqual(body, {"type": "A", "name": LAN_HOST, "content": LAN, "ttl": 60, "proxied": False})

    def test_the_lan_name_is_reconciled_even_when_the_probes_disagree(self) -> None:
        # A constant target needs no probe: after a move it heals on the next tick whatever the internet says.
        internet = FakeInternet(probe_two=ELSEWHERE, lan_record=record("192.0.2.10"))
        with tempfile.TemporaryDirectory() as directory:
            result = self.sync_with_lan(internet, Path(directory) / "last-write")
        self.assertIn("nothing written", result)
        self.assertEqual([(m, b["content"]) for m, _, b in internet.writes], [("PATCH", LAN)])

    def test_the_lan_name_and_the_public_name_are_spaced_apart_separately(self) -> None:
        internet = FakeInternet(record=record(ELSEWHERE), lan_record=record("192.0.2.10"))
        with tempfile.TemporaryDirectory() as directory:
            self.sync_with_lan(internet, Path(directory) / "last-write")
        self.assertEqual(len(internet.writes), 2, "one write must not hold the other back")

    def test_the_lan_name_never_carries_anything_but_a_private_address(self) -> None:
        for wrong in (HOME, "8.8.8.8", "127.0.0.1", "0.0.0.0", "not an address", "2001:db8::1"):
            internet = FakeInternet()
            with tempfile.TemporaryDirectory() as directory:
                with self.assertRaises(ValueError, msg=wrong):
                    updater.sync(
                        HOST, ZONE, updater.Cloudflare("t", internet), internet, PROBES,
                        Path(directory) / "s", lambda: 1.0, lan=(LAN_HOST, wrong),
                    )
            written = [body["name"] for _, _, body in internet.writes]
            self.assertNotIn(LAN_HOST, written, wrong)
            # The public record is the one that must never go stale: a mistyped LAN address fails the run visibly
            # but only AFTER the public record was reconciled, so it cannot stop the dynamic address being kept.
            self.assertIn(HOST, written, wrong)
        for right in ("192.0.2.10", "10.0.0.5", "172.16.4.9"):
            self.assertEqual(updater.private_address(right), right)

    def test_parse_ip_takes_only_a_global_ipv4(self) -> None:
        self.assertEqual(updater.parse_ip(TRACE), HOME)
        self.assertEqual(updater.parse_ip(f" {HOME} \r\n"), HOME)
        for junk in ("<html>Blocked</html>", "", "192.168.1.5", "10.0.0.1", "2001:db8::1", "999.1.1.1", "ip=oops"):
            self.assertIsNone(updater.parse_ip(junk), junk)

    def test_creates_the_record_when_there_is_none(self) -> None:
        internet = FakeInternet()
        with tempfile.TemporaryDirectory() as directory:
            result = self.sync(internet, Path(directory) / "last-write")
        self.assertIn(f"now points at {HOME}", result)
        method, url, body = internet.writes[0]
        self.assertEqual(method, "POST")
        self.assertEqual(body, {"type": "A", "name": HOST, "content": HOME, "ttl": 60, "proxied": False})

    def test_changes_only_the_content_of_a_record_that_moved(self) -> None:
        internet = FakeInternet(record=record(ELSEWHERE))
        with tempfile.TemporaryDirectory() as directory:
            self.sync(internet, Path(directory) / "last-write")
        method, url, body = internet.writes[0]
        self.assertEqual(method, "PATCH")
        self.assertTrue(url.endswith("/zones/zone1/dns_records/rec1"))
        self.assertEqual(body["content"], HOME)

    def test_writes_nothing_when_the_record_is_already_right(self) -> None:
        internet = FakeInternet(record=record(HOME))
        with tempfile.TemporaryDirectory() as directory:
            self.assertIn("already points", self.sync(internet, Path(directory) / "last-write"))
        self.assertEqual(internet.writes, [])

    def test_a_proxied_or_wrong_ttl_record_is_put_right(self) -> None:
        for wrong in (record(HOME, ttl=1), record(HOME, proxied=True)):
            internet = FakeInternet(record=wrong)
            with tempfile.TemporaryDirectory() as directory:
                self.sync(internet, Path(directory) / "last-write")
            self.assertEqual(len(internet.writes), 1, wrong)

    def test_probes_that_disagree_or_fail_write_nothing(self) -> None:
        cases = {
            "disagree": FakeInternet(probe_two=ELSEWHERE),
            "garbage": FakeInternet(probe_two="<html>Captive portal</html>"),
            "unreachable": FakeInternet(probe_two=urllib.error.URLError("down")),
        }
        for name, internet in cases.items():
            with tempfile.TemporaryDirectory() as directory:
                self.assertIn("nothing written", self.sync(internet, Path(directory) / "last-write"), name)
            self.assertEqual(internet.writes, [], name)

    def test_a_given_zone_id_skips_the_zone_lookup(self) -> None:
        internet = FakeInternet()
        lookups = []
        inner = internet.__call__

        def spy(method, url, headers, body):
            if "/zones?name=" in url:
                lookups.append(url)
            return inner(method, url, headers, body)

        with tempfile.TemporaryDirectory() as directory:
            updater.sync(
                HOST, ZONE, updater.Cloudflare("t", spy), spy, PROBES, Path(directory) / "s", lambda: 1.0, "zone1"
            )
        self.assertEqual(lookups, [])
        self.assertEqual(len(internet.writes), 1)

    def test_main_refuses_one_probe_or_a_missing_zone_id_instead_of_never_updating(self) -> None:
        base = {"DEN_PUBLIC_HOST": HOST, "CF_Token": "t", "CF_Zone_ID": "zone1"}
        with patch.dict(os.environ, {**base, "PUBLIC_IP_PROBES": PROBES[0]}, clear=True):
            self.assertEqual(updater.main(), 2)
        without_zone = {key: value for key, value in base.items() if key != "CF_Zone_ID"}
        with patch.dict(os.environ, without_zone, clear=True):
            self.assertEqual(updater.main(), 2)

    def test_one_probe_is_not_enough(self) -> None:
        internet = FakeInternet()
        with tempfile.TemporaryDirectory() as directory:
            result = updater.sync(
                HOST, ZONE, updater.Cloudflare("t", internet), internet, PROBES[:1], Path(directory) / "s", lambda: 1.0
            )
        self.assertIn("nothing written", result)

    def test_writes_are_spaced_apart(self) -> None:
        internet = FakeInternet(record=record(ELSEWHERE))
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory) / "last-write"
            self.sync(internet, state, now=1000.0)
            self.assertEqual(len(internet.writes), 1)
            self.assertIn("last write was under", self.sync(internet, state, now=1100.0))
            self.assertEqual(len(internet.writes), 1)
            self.sync(internet, state, now=1000.0 + updater.MIN_WRITE_SECONDS + 1)
            self.assertEqual(len(internet.writes), 2)


if __name__ == "__main__":
    unittest.main()
