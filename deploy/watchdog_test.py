#!/usr/bin/env python3
import importlib.util
import os
import sys
import tempfile
import unittest
from pathlib import Path

MODULE_PATH = Path(__file__).with_name("watchdog.py")
SPEC = importlib.util.spec_from_file_location("den_watchdog", MODULE_PATH)
watchdog = importlib.util.module_from_spec(SPEC)
assert SPEC.loader
sys.modules[SPEC.name] = watchdog
SPEC.loader.exec_module(watchdog)


class FakeRunner:
    def __init__(self):
        self.failed = ""
        self.edge_log = ""
        self.warning = "first explaining failure"
        self.properties = {unit: ("success", 9_900_000_000) for unit in watchdog.WORK}
        for unit in watchdog.HEALTH_UNITS.values():
            self.properties[unit] = ("success", 9_000_000_000)
        self.restarted = []
        self.restart_rc = 0

    def __call__(self, argv):
        if argv[:2] == ["systemctl", "list-units"]:
            return 0, self.failed, ""
        if argv[0] == "journalctl" and "den-edge.service" in argv:
            return 0, self.edge_log, ""
        if argv[0] == "journalctl":
            return 0, self.warning + "\n", ""
        if argv[:2] == ["systemctl", "show"]:
            result, exited = self.properties[argv[2]]
            return 0, (f"Result={result}\nExecMainExitTimestampMonotonic={exited}\n"
                       f"ActiveEnterTimestampMonotonic={exited}\n"), ""
        if argv[:2] == ["systemctl", "restart"]:
            self.restarted.append(argv[2])
            return self.restart_rc, "", ("restart denied" if self.restart_rc else "")
        return 1, "", "unexpected command"


class FakeHTTP:
    def __init__(self):
        self.responses = {}

    def __call__(self, url, token=""):
        answer = self.responses.get(url, watchdog.Response(200, {}, '{"status":"ok"}'))
        if isinstance(answer, Exception):
            raise answer
        return answer


class WatchdogTests(unittest.TestCase):
    def setUp(self):
        self.runner = FakeRunner()
        self.http = FakeHTTP()
        self.now = 10_000.0
        self.boottime = 10_000.0
        os.environ["DEN_WATCHDOG_ERROR_BURST"] = "5"
        os.environ.pop("DEN_WATCHDOG_RESTART_COOLDOWN", None)
        os.environ.pop("DEN_WATCHDOG_HEARTH_METRICS_TOKEN", None)
        os.environ.pop("DEN_WATCHDOG_ATLAS_METRICS_TOKEN", None)

    def collect(self, state=None):
        return watchdog.collect(state or {}, self.now, self.boottime, self.runner, self.http)

    def test_healthy_first_run_establishes_success_without_alert(self):
        state = self.collect()
        self.assertEqual(state["issues"], {})
        self.assertEqual(set(state["successes"]), set(watchdog.WORK))
        self.assertEqual(watchdog.change_message({}, state["issues"]), "")

    def test_failed_unit_carries_explanation_and_recovers_once(self):
        self.runner.failed = "den-restic.service loaded failed failed backup\n"
        broken = self.collect()
        self.assertIn("unit:den-restic.service", broken["issues"])
        message = watchdog.change_message({}, broken["issues"])
        self.assertIn("first explaining failure", message)
        self.runner.failed = ""
        healthy = self.collect(broken)
        self.assertIn("RECOVERED:", watchdog.change_message(broken["issues"], healthy["issues"]))
        self.assertEqual(watchdog.change_message(healthy["issues"], healthy["issues"]), "")

    def test_degraded_health_includes_structured_reason(self):
        self.http.responses[watchdog.HEALTH["hearth"]] = watchdog.Response(
            200, {"x-den-degraded": "debrid_unavailable"}, '{"status":"degraded"}'
        )
        state = self.collect()
        self.assertIn("debrid_unavailable", state["issues"]["health:hearth"])

    def test_stale_work_uses_last_success_across_a_later_failure(self):
        state = self.collect()
        self.runner.properties["den-update.service"] = ("exit-code", 9_950_000_000)
        self.now += 37 * 3600
        stale = self.collect(state)
        self.assertIn("stale:den-update.service", stale["issues"])

    def test_error_burst_threshold_and_quiet_recovery(self):
        self.runner.edge_log = "public_listener_unavailable\n" * 5
        broken = self.collect()
        self.assertIn("errors:public_listener_unavailable", broken["issues"])
        self.runner.edge_log = ""
        healthy = self.collect(broken)
        self.assertNotIn("errors:public_listener_unavailable", healthy["issues"])

    def test_hearth_metric_counter_uses_delta_not_lifetime_total(self):
        os.environ["DEN_WATCHDOG_HEARTH_METRICS_TOKEN"] = "configured"
        url = "http://127.0.0.1:8090/metrics"
        self.http.responses[url] = watchdog.Response(
            200, {}, 'den_hearth_media_refused_total{class="remux"} 100\n'
        )
        baseline = self.collect()
        self.assertNotIn("metrics:hearth:burst", baseline["issues"])
        self.http.responses[url] = watchdog.Response(
            200, {}, 'den_hearth_media_refused_total{class="remux"} 105\n'
        )
        burst = self.collect(baseline)
        self.assertIn("metrics:hearth:burst", burst["issues"])

    def test_atlas_provider_and_cache_failures_are_bounded_metrics(self):
        os.environ["DEN_WATCHDOG_ATLAS_METRICS_TOKEN"] = "configured"
        url = "http://127.0.0.1:8081/metrics"
        self.http.responses[url] = watchdog.Response(200, {}, "\n".join([
            'atlas_maturity_provider_available{authority="KAVI"} 0',
            "atlas_maturity_cache_write_errors_total 1",
        ]))
        baseline = self.collect()
        self.assertIn("metrics:atlas:unavailable", baseline["issues"])
        self.assertNotIn("metrics:atlas:cache", baseline["issues"])
        self.http.responses[url] = watchdog.Response(200, {}, "\n".join([
            'atlas_maturity_provider_available{authority="KAVI"} 1',
            "atlas_maturity_cache_write_errors_total 2",
        ]))
        changed = self.collect(baseline)
        self.assertIn("metrics:atlas:cache", changed["issues"])

    def test_wrong_metrics_auth_is_configuration_failure(self):
        os.environ["DEN_WATCHDOG_ATLAS_METRICS_TOKEN"] = "wrong"
        self.http.responses["http://127.0.0.1:8081/metrics"] = watchdog.Response(404, {}, "")
        state = self.collect()
        self.assertIn("authentication/configuration", state["issues"]["metrics:atlas"])

    def test_state_write_is_atomic_and_private(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "state.json"
            watchdog.save_state(path, {"issues": {"a": "b"}})
            self.assertEqual(watchdog.load_state(path)["issues"], {"a": "b"})
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)

    def test_prometheus_parser_ignores_comments_and_malformed_samples(self):
        parsed = watchdog.parse_metrics("# HELP x y\nmetric{label=\"ok\"} 2\nbad value\n")
        self.assertEqual(parsed, {'metric{label="ok"}': 2.0})
        self.assertEqual(watchdog.metric_label('metric{label="ok"}', "label"), "ok")

    def test_atlas_stale_provider_age_observes_startup_grace(self):
        now = 200_000.0
        metrics = {
            'atlas_maturity_provider_requests_total{authority="KAVI"}': 1,
            'atlas_maturity_provider_last_success_seconds{authority="KAVI"}': now - 49 * 3600,
        }
        self.assertNotIn("metrics:atlas:success", watchdog.atlas_metric_issues(metrics, {}, now, True))
        self.assertIn("metrics:atlas:success", watchdog.atlas_metric_issues(metrics, {}, now, False))

    def test_consecutive_unreachable_health_restarts_with_cooldown_and_never_on_degraded(self):
        # HTTP 200 degraded (e.g. upstream service down) must never trigger a restart, even across runs.
        self.http.responses[watchdog.HEALTH["hearth"]] = watchdog.Response(
            200, {"x-den-degraded": "debrid_unavailable"}, '{"status":"degraded"}'
        )
        first_degraded = self.collect()
        self.now += 300
        self.boottime += 300
        second_degraded = self.collect(first_degraded)
        self.assertEqual(self.runner.restarted, [])
        self.assertEqual(second_degraded["actions"], [])

        # A single unreachable timeout alerts but waits for a second consecutive failure before restarting.
        self.http.responses[watchdog.HEALTH["hearth"]] = TimeoutError("timed out")
        self.now += 300
        self.boottime += 300
        first_timeout = self.collect(second_degraded)
        self.assertEqual(self.runner.restarted, [])
        self.assertEqual(first_timeout["health_failures"], {"hearth": 1})

        # Second consecutive unreachable timeout restarts the wedged unit and emits an action line.
        self.now += 300
        self.boottime += 300
        second_timeout = self.collect(first_timeout)
        self.assertEqual(self.runner.restarted, ["den-hearth.service"])
        self.assertEqual(len(second_timeout["actions"]), 1)
        self.assertIn("RESTARTED: den-hearth.service", second_timeout["actions"][0])
        message = watchdog.change_message(
            first_timeout["issues"], second_timeout["issues"], second_timeout["actions"]
        )
        self.assertIn("RESTARTED: den-hearth.service", message)

        # Cooldown suppresses repeated restarts within 30 minutes even if probes keep timing out.
        self.now += 300
        self.boottime += 300
        during_cooldown_1 = self.collect(second_timeout)
        self.now += 300
        self.boottime += 300
        during_cooldown_2 = self.collect(during_cooldown_1)
        self.assertEqual(self.runner.restarted, ["den-hearth.service"])
        self.assertEqual(during_cooldown_2["actions"], [])

        # Once the cooldown passes, another unreachable tick restarts again.
        self.now += watchdog.DEFAULT_RESTART_COOLDOWN
        self.boottime += watchdog.DEFAULT_RESTART_COOLDOWN
        after_cooldown = self.collect(during_cooldown_2)
        self.assertEqual(self.runner.restarted, ["den-hearth.service", "den-hearth.service"])
        self.assertIn("RESTARTED: den-hearth.service", after_cooldown["actions"][0])

    def test_startup_grace_prevents_restarting_freshly_started_service(self):
        self.runner.properties["den-hearth.service"] = ("success", int((self.boottime - 30) * 1_000_000))
        self.http.responses[watchdog.HEALTH["hearth"]] = TimeoutError("timed out")
        first = self.collect()
        self.now += 30
        self.boottime += 30
        second = self.collect(first)
        self.assertEqual(self.runner.restarted, [])
        self.assertEqual(second["actions"], [])

    def test_watchdog_timer_stays_five_minutes(self):
        provision = Path(__file__).with_name("provision-podman.sh").read_text()
        self.assertIn("OnUnitActiveSec=5min", provision)


if __name__ == "__main__":
    unittest.main()
