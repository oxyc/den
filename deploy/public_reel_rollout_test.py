#!/usr/bin/env python3

import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent
SCRIPT = ROOT / "public_reel_rollout.sh"


class PublicReelRolloutTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.live = self.root / "reel.caddy"
        self.source = self.root / "enabled.caddy"
        self.source.write_text("enabled-direct-routes\n")
        self.listener = self.root / "listener.env"
        self.lan_env = self.root / "lan.env"
        self.lan_env.write_text("DEN_LAN=192.0.2.10\n")
        self.host_env = self.root / "host.env"
        self.host_env.write_text("DEN_LAN_HOST=lan.example.test\n")
        self.pending = self.root / "rollout-pending"
        self.backup = self.root / "rollout-previous"
        self.log = self.root / "calls.log"
        self.state = self.root / "state"
        self.state.mkdir()
        self._fake_systemctl()
        self._fake_curl()
        self._fake_validator()
        self._fake_lan_probe()
        self._fake_sync()
        self._fake_flock()

    def tearDown(self) -> None:
        self.temp.cleanup()

    def _fake_systemctl(self) -> None:
        path = self.bin / "systemctl"
        path.write_text(
            """#!/usr/bin/env bash
set -eu
command=$1; service=${2:-}
case "$command" in
  show)
    service=$4
    [ ! -f "$STATE/show-fails-$service" ] || exit 1
    if [ -f "$STATE/activate-after-show-$service" ]; then
      rm -f "$STATE/activate-after-show-$service"
      echo active > "$STATE/state-$service"
      echo inactive
      exit 0
    fi
    if [ -f "$STATE/state-$service" ]; then cat "$STATE/state-$service"; else echo inactive; fi ;;
  stop) printf 'stop %s\n' "$service" >> "$CALL_LOG"; rm -f "$STATE/state-$service" ;;
  restart)
    printf 'restart %s\n' "$service" >> "$CALL_LOG"
    if [ -f "$STATE/restart-fails-once-$service" ]; then
      rm -f "$STATE/restart-fails-once-$service"
      echo failed > "$STATE/state-$service"
      exit 1
    fi
    if [ -f "$STATE/restart-fails-$service" ]; then
      echo failed > "$STATE/state-$service"
      exit 1
    fi
    echo active > "$STATE/state-$service" ;;
  try-restart)
    printf 'try-restart %s\n' "$service" >> "$CALL_LOG"
    [ ! -f "$STATE/restart-fails-$service" ] || exit 1 ;;
  *) exit 2 ;;
esac
"""
        )
        path.chmod(0o755)

    def _fake_lan_probe(self) -> None:
        path = self.bin / "probe-lan"
        path.write_text(
            """#!/usr/bin/env bash
set -eu
desired=$1
printf 'prove-lan %s\n' "$desired" >> "$CALL_LOG"
[ ! -f "$STATE/lan-probe-fails-once" ] || { rm -f "$STATE/lan-probe-fails-once"; exit 1; }
[ ! -f "$STATE/lan-probe-fails" ] || exit 1
case "$desired" in
  published) [ -s "$LIVE_FRAGMENT" ] ;;
  withdrawn) [ ! -s "$LIVE_FRAGMENT" ] ;;
  *) exit 2 ;;
esac
"""
        )
        path.chmod(0o755)

    def _fake_curl(self) -> None:
        path = self.bin / "curl"
        path.write_text(
            """#!/usr/bin/env bash
set -eu
output=
url=
while [ "$#" -gt 0 ]; do
  if [ "$1" = -o ]; then output=$2; shift 2; continue; fi
  if [ "$1" = --resolve ] || [ "$1" = -m ] || [ "$1" = -w ]; then shift 2; continue; fi
  case "$1" in -*) shift ;; *) url=$1; shift ;; esac
done
case "$url" in
  https://*/remux/health)
    if [ -f "$STATE/lan-health-fails-once" ]; then
      rm -f "$STATE/lan-health-fails-once"; : > "$output"; status=000
    else
      printf '%s' '{"status":"ok"}' > "$output"; status=200
    fi
    label=lan-health ;;
  https://*/reel/m/s/*)
    if [ -s "$LIVE_FRAGMENT" ]; then
      printf '%s' '{"error":"bad_signature","detail":"This URL is not one this server serves."}' > "$output"
      status=403
    else
      printf '%s' 'not found' > "$output"; status=404
    fi
    label=lan-reel ;;
  *)
    if [ -n "${READY_BODY:-}" ]; then
      printf '%s' "$READY_BODY" > "$output"
    else
      printf '%s' '{"error":"bad_signature","detail":"This URL is not one this server serves."}' > "$output"
    fi
    status=${READY_STATUS:-403}; label=probe ;;
esac
printf '%s' "$status"
printf '%s %s\n' "$label" "$status" >> "$CALL_LOG"
"""
        )
        path.chmod(0o755)

    def _fake_validator(self) -> None:
        path = self.bin / "validate"
        path.write_text(
            """#!/usr/bin/env bash
set -eu
printf 'validate %s\n' "$(cat "$1")" >> "$CALL_LOG"
[ ! -f "$STATE/validation-fails" ]
"""
        )
        path.chmod(0o755)

    def _fake_sync(self) -> None:
        path = self.bin / "sync"
        path.write_text("#!/bin/sh\nexit 0\n")
        path.chmod(0o755)

    def _fake_flock(self) -> None:
        path = self.bin / "flock"
        path.write_text(
            """#!/usr/bin/env python3
import fcntl
import os

fcntl.flock(int(os.sys.argv[1]), fcntl.LOCK_EX)
with open(os.environ["CALL_LOG"], "a") as log:
    log.write("lock-acquired\\n")
"""
        )
        path.chmod(0o755)

    def run_rollout(self, mode: str, enabled: bool, **extra: str) -> subprocess.CompletedProcess[str]:
        self.listener.write_text(f"REEL_DIRECT_ENABLED={int(enabled)}\n")
        env = os.environ.copy()
        env.update(
            {
                "DEN_PUBLIC_LISTENER_ENV": str(self.listener),
                "DEN_PUBLIC_REEL_FRAGMENT": str(self.live),
                "DEN_PUBLIC_REEL_SOURCE": str(self.source),
                "DEN_PUBLIC_REEL_PENDING": str(self.pending),
                "DEN_PUBLIC_REEL_BACKUP": str(self.backup),
                "DEN_SYSTEMCTL": str(self.bin / "systemctl"),
                "DEN_CURL": str(self.bin / "curl"),
                "DEN_CADDY_VALIDATE": str(self.bin / "validate"),
                "DEN_SYNC": str(self.bin / "sync"),
                "DEN_FLOCK": str(self.bin / "flock"),
                "DEN_REEL_READY_ATTEMPTS": "1",
                "DEN_REEL_READY_DELAY": "0",
                "DEN_LAN_READY_DELAY": "0",
                "DEN_PUBLIC_PROXY_SERVICE": "proxy.service",
                "DEN_PUBLIC_LISTENER_SERVICE": "listener.service",
                "DEN_REEL_SERVICE": "reel.service",
                "DEN_LAN_PROXY_SERVICE": "lan.service",
                "DEN_LAN_PROXY_ENV": str(self.lan_env),
                "DEN_PUBLIC_HOST_ENV": str(self.host_env),
                "DEN_LAN_PROVE": str(self.bin / "probe-lan"),
                "CALL_LOG": str(self.log),
                "STATE": str(self.state),
                "LIVE_FRAGMENT": str(self.live),
                "SOURCE_FRAGMENT": str(self.source),
            }
        )
        env.update(extra)
        return subprocess.run(["bash", str(SCRIPT), mode], env=env, text=True, capture_output=True)

    def calls(self) -> list[str]:
        return [
            call for call in self.log.read_text().splitlines() if call != "lock-acquired"
        ] if self.log.exists() else []

    def lock_count(self) -> int:
        return self.log.read_text().splitlines().count("lock-acquired") if self.log.exists() else 0

    def prepare(self, enabled: bool = True) -> None:
        self.live.write_text("previous-routes\n")
        (self.state / "state-proxy.service").write_text("active\n")
        (self.state / "state-listener.service").write_text("active\n")
        (self.state / "state-lan.service").write_text("active\n")
        result = self.run_rollout("prepare", enabled)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_prepare_persists_gate_stops_both_services_and_withdraws(self) -> None:
        self.prepare()
        self.assertTrue(self.pending.exists())
        self.assertTrue(self.backup.exists())
        self.assertIn("desired=withdrawn", self.pending.read_text())
        self.assertIn("previous=published", self.pending.read_text())
        self.assertEqual(self.live.read_text(), "")
        self.assertFalse((self.state / "state-proxy.service").exists())
        self.assertEqual(
            self.calls(),
            ["stop listener.service", "stop proxy.service", "validate ",
             "restart lan.service", "prove-lan withdrawn"],
        )

    def test_production_lan_probe_uses_remux_health_route(self) -> None:
        self.live.write_text("previous-routes\n")
        (self.state / "state-lan.service").write_text("active\n")
        (self.state / "lan-health-fails-once").touch()
        result = self.run_rollout("prepare", True, DEN_LAN_PROVE="")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([call for call in self.calls() if call.startswith("lan-health")],
                         ["lan-health 000", "lan-health 200"])

    def test_overlapping_rollouts_serialize_the_durable_generation(self) -> None:
        self.live.write_text("previous-routes\n")
        (self.state / "state-proxy.service").write_text("active\n")
        (self.state / "state-listener.service").write_text("active\n")
        (self.state / "state-lan.service").write_text("active\n")
        hold = self.bin / "hold-validator"
        hold.write_text(
            """#!/usr/bin/env bash
set -eu
touch "$STATE/validator-entered"
while [ ! -f "$STATE/validator-release" ]; do sleep 0.02; done
"""
        )
        hold.chmod(0o755)
        first_env = {"DEN_CADDY_VALIDATE": str(hold)}

        def command(extra: dict[str, str]) -> tuple[list[str], dict[str, str]]:
            self.listener.write_text("REEL_DIRECT_ENABLED=1\n")
            env = os.environ.copy()
            env.update({
                "DEN_PUBLIC_LISTENER_ENV": str(self.listener),
                "DEN_PUBLIC_REEL_FRAGMENT": str(self.live),
                "DEN_PUBLIC_REEL_SOURCE": str(self.source),
                "DEN_PUBLIC_REEL_PENDING": str(self.pending),
                "DEN_PUBLIC_REEL_BACKUP": str(self.backup),
                "DEN_SYSTEMCTL": str(self.bin / "systemctl"),
                "DEN_CURL": str(self.bin / "curl"),
                "DEN_CADDY_VALIDATE": str(self.bin / "validate"),
                "DEN_SYNC": str(self.bin / "sync"),
                "DEN_FLOCK": str(self.bin / "flock"),
                "DEN_PUBLIC_PROXY_SERVICE": "proxy.service",
                "DEN_PUBLIC_LISTENER_SERVICE": "listener.service",
                "DEN_REEL_SERVICE": "reel.service",
                "DEN_LAN_PROXY_SERVICE": "lan.service",
                "DEN_LAN_PROXY_ENV": str(self.lan_env),
                "DEN_PUBLIC_HOST_ENV": str(self.host_env),
                "DEN_LAN_PROVE": str(self.bin / "probe-lan"),
                "CALL_LOG": str(self.log),
                "STATE": str(self.state),
                "LIVE_FRAGMENT": str(self.live),
            })
            env.update(extra)
            return ["bash", str(SCRIPT), "prepare"], env

        first_command, first_process_env = command(first_env)
        first = subprocess.Popen(
            first_command, env=first_process_env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE
        )
        for _ in range(100):
            if (self.state / "validator-entered").exists():
                break
            time.sleep(0.02)
        else:
            self.fail("first rollout did not reach its held transaction")
        second_command, second_process_env = command({})
        second = subprocess.Popen(
            second_command, env=second_process_env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE
        )
        time.sleep(0.1)
        self.assertEqual(self.lock_count(), 1, "second rollout entered before the first released its lock")
        (self.state / "validator-release").touch()
        first_stderr = first.communicate(timeout=5)[1]
        second_stderr = second.communicate(timeout=5)[1]
        self.assertEqual(first.returncode, 0, first_stderr)
        self.assertEqual(second.returncode, 0, second_stderr)
        self.assertEqual(self.lock_count(), 2)
        self.assertIn("proved=1", self.pending.read_text())

    def test_enable_proves_backend_and_config_before_clearing_gate(self) -> None:
        self.prepare()
        result = self.run_rollout("commit-restart", True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.pending.exists())
        self.assertFalse(self.backup.exists())
        self.assertEqual(self.live.read_text(), self.source.read_text())
        self.assertEqual(
            self.calls()[-5:],
            ["restart reel.service", "probe 403", "validate enabled-direct-routes",
             "restart lan.service", "prove-lan published"],
        )

    def test_a_one_time_lan_publish_failure_restores_withdrawn_routes_and_keeps_the_gate(self) -> None:
        self.prepare()
        (self.state / "restart-fails-once-lan.service").touch()
        result = self.run_rollout("commit-restart", True)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(self.pending.exists())
        self.assertEqual(self.live.read_text(), "")
        self.assertEqual(
            self.calls()[-4:],
            ["restart lan.service", "validate ", "restart lan.service", "prove-lan withdrawn"],
        )

    def test_a_persistent_lan_failure_is_stopped_fail_closed_and_keeps_the_gate(self) -> None:
        self.prepare()
        (self.state / "restart-fails-lan.service").touch()
        result = self.run_rollout("commit-restart", True)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(self.pending.exists())
        self.assertEqual(self.live.read_text(), "")
        self.assertFalse((self.state / "state-lan.service").exists())

    def test_prepare_failure_restores_the_previous_signed_generation(self) -> None:
        self.live.write_text("previous-routes\n")
        (self.state / "state-proxy.service").write_text("active\n")
        (self.state / "state-listener.service").write_text("active\n")
        (self.state / "state-lan.service").write_text("active\n")
        (self.state / "restart-fails-once-lan.service").touch()
        result = self.run_rollout("prepare", True)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(self.pending.exists())
        self.assertEqual(self.live.read_text(), "previous-routes\n")
        self.assertEqual((self.state / "state-lan.service").read_text(), "active\n")
        self.assertEqual(self.calls()[-3:], ["validate previous-routes", "restart lan.service", "prove-lan published"])

    def test_disabled_commit_failure_restores_signed_lan_and_keeps_gate(self) -> None:
        self.prepare(False)
        self.pending.write_text(self.pending.read_text().replace("proved=1", "proved=0"))
        (self.state / "restart-fails-once-lan.service").touch()
        result = self.run_rollout("commit", False)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(self.pending.exists())
        self.assertEqual(self.live.read_text(), "previous-routes\n")
        self.assertEqual(self.calls()[-3:], ["validate previous-routes", "restart lan.service", "prove-lan published"])

    def test_stopped_lan_is_a_proved_fail_closed_outcome(self) -> None:
        self.live.write_text("previous-routes\n")
        (self.state / "state-proxy.service").write_text("active\n")
        (self.state / "state-listener.service").write_text("active\n")
        result = self.run_rollout("prepare", True)
        self.assertEqual(result.returncode, 0, result.stderr)
        result = self.run_rollout("commit-restart", True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.pending.exists())
        self.assertEqual(self.live.read_text(), self.source.read_text())
        self.assertNotIn("restart lan.service", self.calls())

    def test_transitional_lan_is_stopped_fail_closed_and_keeps_gate(self) -> None:
        self.live.write_text("previous-routes\n")
        (self.state / "state-proxy.service").write_text("active\n")
        (self.state / "state-listener.service").write_text("active\n")
        (self.state / "state-lan.service").write_text("activating\n")
        result = self.run_rollout("prepare", True)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(self.pending.exists())
        self.assertFalse((self.state / "state-lan.service").exists())

    def test_empty_legacy_marker_is_upgraded_without_inventing_a_live_generation(self) -> None:
        self.pending.touch()
        self.live.write_text("previous-routes\n")
        (self.state / "state-lan.service").write_text("active\n")
        result = self.run_rollout("prepare", True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.backup.read_text(), "previous-routes\n")
        self.assertIn("desired=withdrawn", self.pending.read_text())
        self.assertIn("previous=unknown", self.pending.read_text())
        self.assertEqual(self.live.read_text(), "")

    def test_retry_reconciles_a_crash_after_empty_install_before_lan_restart(self) -> None:
        self.live.write_text("previous-routes\n")
        (self.state / "state-proxy.service").write_text("active\n")
        (self.state / "state-listener.service").write_text("active\n")
        (self.state / "state-lan.service").write_text("active\n")
        result = self.run_rollout("prepare", True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.pending.write_text(self.pending.read_text().replace("proved=1", "proved=0"))
        self.log.unlink(missing_ok=True)
        result = self.run_rollout("prepare", True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("proved=1", self.pending.read_text())
        self.assertEqual(self.calls()[-2:], ["restart lan.service", "prove-lan withdrawn"])

    def test_retry_reconciles_a_crash_after_published_install_before_lan_restart(self) -> None:
        self.prepare()
        self.live.write_text(self.source.read_text())
        digest = subprocess.run(
            ["sha256sum", str(self.source)], text=True, check=True, capture_output=True
        ).stdout.split()[0]
        marker = self.pending.read_text()
        marker = marker.replace("desired=withdrawn", "desired=published")
        marker = marker.replace(next(line for line in marker.splitlines() if line.startswith("digest=")), f"digest={digest}")
        marker = marker.replace("proved=1", "proved=0")
        self.pending.write_text(marker)
        self.log.unlink(missing_ok=True)
        result = self.run_rollout("commit-restart", True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.pending.exists())
        self.assertEqual(self.calls()[-2:], ["restart lan.service", "prove-lan published"])

    def test_publish_probe_failure_restores_withdrawn_generation(self) -> None:
        self.prepare()
        (self.state / "lan-probe-fails-once").touch()
        result = self.run_rollout("commit-restart", True)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(self.pending.exists())
        self.assertEqual(self.live.read_text(), "")
        self.assertEqual(self.calls()[-3:], ["validate ", "restart lan.service", "prove-lan withdrawn"])

    def test_production_tls_probe_proves_remux_and_both_reel_generations(self) -> None:
        self.live.write_text("previous-routes\n")
        (self.state / "state-proxy.service").write_text("active\n")
        (self.state / "state-listener.service").write_text("active\n")
        (self.state / "state-lan.service").write_text("active\n")
        result = self.run_rollout("prepare", True, DEN_LAN_PROVE="")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls()[-3:], ["restart lan.service", "lan-health 200", "lan-reel 404"])
        result = self.run_rollout("commit-restart", True, DEN_LAN_PROVE="")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls()[-3:], ["restart lan.service", "lan-health 200", "lan-reel 403"])

    def test_a_failed_enable_leaves_the_lan_listener_on_the_withdrawn_routes(self) -> None:
        self.prepare()
        (self.state / "validation-fails").touch()
        self.log.unlink(missing_ok=True)
        result = self.run_rollout("commit-restart", True)
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("try-restart lan.service", self.calls())

    def test_unsigned_old_or_generic_backend_stays_closed_and_gated(self) -> None:
        for status, body in (("503", '{"error":"signing_unavailable"}'), ("404", "not found"), ("403", '{"error":"forbidden"}')):
            with self.subTest(status=status, body=body):
                self.prepare()
                result = self.run_rollout("commit-restart", True, READY_STATUS=status, READY_BODY=body)
                self.assertNotEqual(result.returncode, 0)
                self.assertTrue(self.pending.exists())
                self.assertEqual(self.live.read_text(), "")
                self.log.unlink(missing_ok=True)

    def test_invalid_caddy_stays_closed_and_gated(self) -> None:
        self.prepare()
        (self.state / "validation-fails").touch()
        result = self.run_rollout("commit-restart", True)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(self.pending.exists())
        self.assertEqual(self.live.read_text(), "")

    def test_commit_rejects_transitional_proxy_states(self) -> None:
        for state in ("active", "activating", "deactivating", "reloading", ""):
            with self.subTest(state=state):
                self.prepare()
                (self.state / "state-proxy.service").write_text(state + "\n")
                result = self.run_rollout("commit-restart", True)
                self.assertNotEqual(result.returncode, 0)
                self.assertTrue(self.pending.exists())
                self.assertEqual(self.live.read_text(), "")
                self.log.unlink(missing_ok=True)

    def test_commit_rejects_systemctl_state_query_failure(self) -> None:
        self.prepare()
        (self.state / "show-fails-proxy.service").touch()
        result = self.run_rollout("commit-restart", True)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(self.pending.exists())
        self.assertEqual(self.live.read_text(), "")

    def test_proxy_becoming_active_during_publish_restores_empty_fragment(self) -> None:
        self.prepare()
        (self.state / "activate-after-show-proxy.service").touch()
        result = self.run_rollout("commit-restart", True)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(self.pending.exists())
        self.assertEqual(self.live.read_text(), "")

    def test_commit_accepts_only_terminal_inactive_or_failed(self) -> None:
        for state in ("inactive", "failed"):
            with self.subTest(state=state):
                self.prepare()
                (self.state / "state-proxy.service").write_text(state + "\n")
                result = self.run_rollout("commit-restart", True)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertFalse(self.pending.exists())
                self.log.unlink(missing_ok=True)

    def test_disable_commits_only_an_empty_validated_fragment(self) -> None:
        self.prepare(False)
        prepared_calls = self.calls()
        result = self.run_rollout("commit", False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.pending.exists())
        self.assertFalse(self.backup.exists())
        self.assertEqual(self.live.read_text(), "")
        self.assertIn("validate ", self.calls())
        self.assertEqual(self.calls(), prepared_calls + ["validate "])

    def test_commit_refuses_without_durable_prepare(self) -> None:
        self.live.write_text("")
        result = self.run_rollout("commit", True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no durable prepare marker", result.stderr)


if __name__ == "__main__":
    unittest.main()
