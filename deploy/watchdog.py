#!/usr/bin/env python3
"""Bounded, change-only health observations for the Den host."""

from __future__ import annotations

import concurrent.futures
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Callable


STATE_PATH = Path(os.environ.get("DEN_WATCHDOG_STATE", "/var/lib/den-watchdog/state.json"))
HEALTH = {
    "edge": "http://127.0.0.1:8094/health",
    "hearth": "http://127.0.0.1:8090/health",
    "atlas": "http://127.0.0.1:8081/health",
}
HEALTH_UNITS = {
    "edge": "den-edge.service",
    "hearth": "den-hearth.service",
    "atlas": "den-atlas.service",
}
RESTART_THRESHOLD = 2
DEFAULT_RESTART_COOLDOWN = 1800
STARTUP_GRACE_SECONDS = {
    "den-atlas.service": 600,
}
DEFAULT_STARTUP_GRACE = 120
WORK = {
    "den-update.service": 36 * 3600,
    "atlas-dataset-sync.service": 36 * 3600,
    "den-restic.service": 36 * 3600,
}
ERROR_PATTERNS = {
    "public_listener_unavailable": re.compile(r"public_listener_unavailable", re.I),
    "addon_unreachable": re.compile(r"addon_unreachable", re.I),
    "library_5xx": re.compile(r"(?:\b5\d\d\b.*(?:/lib\b|library)|(?:/lib\b|library).*\b5\d\d\b)", re.I),
}
METRIC_LINE = re.compile(r"^([a-zA-Z_:][a-zA-Z0-9_:]*(?:\{[^}]*\})?)\s+([-+0-9.eE]+)$")


@dataclass(frozen=True)
class Response:
    status: int
    headers: dict[str, str]
    body: str


Runner = Callable[[list[str]], tuple[int, str, str]]
Getter = Callable[[str, str], Response]


def run_command(argv: list[str]) -> tuple[int, str, str]:
    result = subprocess.run(argv, text=True, capture_output=True, check=False)
    return result.returncode, result.stdout, result.stderr


def http_get(url: str, token: str = "") -> Response:
    headers = {"User-Agent": "den-watchdog/1"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    request = urllib.request.Request(url, headers=headers)
    try:
        with urllib.request.urlopen(request, timeout=5) as result:
            return Response(result.status, {key.lower(): value for key, value in result.headers.items()},
                            result.read(131_073).decode("utf-8", "replace")[:131_072])
    except urllib.error.HTTPError as error:
        return Response(error.code, {key.lower(): value for key, value in error.headers.items()},
                        error.read(131_073).decode("utf-8", "replace")[:131_072])


def compact(value: str, limit: int = 300) -> str:
    return " ".join(value.split())[:limit]


def parse_metrics(text: str) -> dict[str, float]:
    metrics: dict[str, float] = {}
    for raw in text.splitlines():
        match = METRIC_LINE.match(raw.strip())
        if not match:
            continue
        try:
            metrics[match.group(1)] = float(match.group(2))
        except ValueError:
            pass
    return metrics


def metric_name(key: str) -> str:
    return key.split("{", 1)[0]


def metric_label(key: str, name: str) -> str:
    match = re.search(rf'(?:\{{|,)\s*{re.escape(name)}="([^"]+)"', key)
    return match.group(1) if match else ""


def counter_delta(key: str, value: float, previous: dict[str, float]) -> float:
    old = previous.get(key, value)
    return value - old if value >= old else 0.0


def health_issue(name: str, response: Response) -> str | None:
    degraded = response.headers.get("x-den-degraded", "")
    try:
        body = json.loads(response.body)
    except (json.JSONDecodeError, TypeError):
        body = None
    status = body.get("status") if isinstance(body, dict) else None
    if response.status == 200 and status == "ok" and not degraded:
        return None
    detail = degraded or compact(response.body) or "empty response"
    return f"{name} health is HTTP {response.status}, status={status or 'unknown'}: {detail}"


def failed_units(runner: Runner) -> dict[str, str]:
    issues: dict[str, str] = {}
    code, output, error = runner([
        "systemctl", "list-units", "--state=failed", "--all", "--plain", "--no-legend", "den-*"
    ])
    if code:
        return {"watchdog:systemctl": f"cannot list failed units: {compact(error or output)}"}
    for line in output.splitlines():
        fields = line.split()
        if not fields:
            continue
        unit = fields[0].lstrip("●")
        if unit in {"den-watchdog.service", "den-watchdog.timer"}:
            continue
        _, journal, _ = runner(["journalctl", "-u", unit, "-p", "warning..alert", "-n", "20",
                                "--no-pager", "-o", "cat"])
        explanation = next((compact(item) for item in reversed(journal.splitlines()) if item.strip()), "no warning log")
        issues[f"unit:{unit}"] = f"{unit} failed: {explanation}"
    return issues


def service_properties(unit: str, runner: Runner) -> dict[str, str]:
    code, output, _ = runner([
        "systemctl", "show", unit, "--property=Result", "--property=ExecMainExitTimestampMonotonic",
        "--property=ActiveEnterTimestampMonotonic"
    ])
    if code:
        return {}
    return dict(line.split("=", 1) for line in output.splitlines() if "=" in line)


def observe_work(state: dict, now: float, boottime: float, runner: Runner) -> tuple[dict[str, str], dict[str, float]]:
    issues: dict[str, str] = {}
    successes = {key: float(value) for key, value in state.get("successes", {}).items()}
    started_at = float(state.get("started_at", now))
    for unit, maximum_age in WORK.items():
        props = service_properties(unit, runner)
        try:
            exited = int(props.get("ExecMainExitTimestampMonotonic", "0")) / 1_000_000
        except ValueError:
            exited = 0
        if props.get("Result") == "success" and exited > 0:
            successes[unit] = now - max(0.0, boottime - exited)
        last = successes.get(unit)
        if last is not None and now - last > maximum_age:
            issues[f"stale:{unit}"] = f"{unit} has not succeeded for {int((now - last) / 3600)} hours"
        elif last is None and now - started_at > maximum_age:
            issues[f"stale:{unit}"] = f"{unit} has no successful run recorded in {int(maximum_age / 3600)} hours"
    return issues, successes


def observe_error_bursts(state: dict, now: float, runner: Runner) -> dict[str, str]:
    since = max(float(state.get("last_run", now - 300)), now - 3600)
    code, output, error = runner([
        "journalctl", "-u", "den-edge.service", "--since", f"@{int(since)}", "--until", f"@{int(now)}",
        "-n", "2000", "--no-pager", "-o", "cat"
    ])
    if code:
        return {"watchdog:journal": f"cannot inspect den-edge errors: {compact(error or output)}"}
    threshold = max(1, int(os.environ.get("DEN_WATCHDOG_ERROR_BURST", "5")))
    counts = {name: len(pattern.findall(output)) for name, pattern in ERROR_PATTERNS.items()}
    return {
        f"errors:{name}": f"den-edge logged {count} {name} errors since the previous watchdog run"
        for name, count in counts.items() if count >= threshold
    }


def hearth_metric_issues(metrics: dict[str, float], previous: dict[str, float]) -> dict[str, str]:
    bad: list[str] = []
    threshold = max(1, int(os.environ.get("DEN_WATCHDOG_METRIC_BURST", "5")))
    for key, value in metrics.items():
        name = metric_name(key)
        watched = name in {
            "den_hearth_request_admission_refused_total",
            "den_hearth_request_body_idle_timeouts_total",
            "den_hearth_connection_admission_probation_refused_total",
            "den_hearth_media_refused_total",
            "den_hearth_media_timeouts_total",
        }
        if name == "den_hearth_playback_managed_prepare_total":
            watched = metric_label(key, "outcome") in {"refused", "unavailable", "timeout"}
        if name == "den_hearth_playback_operation_total":
            watched = metric_label(key, "outcome") == "error"
        delta = counter_delta(key, value, previous)
        if watched and delta >= threshold:
            bad.append(f"{key} +{int(delta)}")
    return {"metrics:hearth:burst": "Hearth refusal/timeout burst: " + ", ".join(bad[:8])} if bad else {}


def atlas_metric_issues(metrics: dict[str, float], previous: dict[str, float], now: float,
                        startup_grace: bool) -> dict[str, str]:
    issues: dict[str, str] = {}
    unavailable = [metric_label(key, "authority") for key, value in metrics.items()
                   if metric_name(key) == "atlas_maturity_provider_available" and value == 0]
    if unavailable:
        issues["metrics:atlas:unavailable"] = "Atlas maturity providers unavailable: " + ", ".join(unavailable)
    if metrics.get("atlas_catalog_fresh") == 0:
        issues["metrics:atlas:catalog"] = "Atlas is serving a stale JustWatch catalog after refresh failure"
    old_snapshots = [f"{metric_label(key, 'authority')}={int(value / 3600)}h" for key, value in metrics.items()
                     if not startup_grace and metric_name(key) == "atlas_maturity_provider_snapshot_age_seconds"
                     and value > 48 * 3600]
    if old_snapshots:
        issues["metrics:atlas:snapshot"] = "Atlas maturity snapshots are stale: " + ", ".join(old_snapshots)
    stale_success: list[str] = []
    for key, value in metrics.items():
        if metric_name(key) != "atlas_maturity_provider_last_success_seconds" or value <= 0:
            continue
        authority = metric_label(key, "authority")
        requests = metrics.get(f'atlas_maturity_provider_requests_total{{authority="{authority}"}}', 0)
        if not startup_grace and requests > 0 and now - value > 48 * 3600:
            stale_success.append(f"{authority}={int((now - value) / 3600)}h")
    if stale_success:
        issues["metrics:atlas:success"] = "Atlas maturity refresh success is stale: " + ", ".join(stale_success)
    error_deltas = [f"{metric_label(key, 'authority')} +{int(counter_delta(key, value, previous))}"
                    for key, value in metrics.items()
                    if metric_name(key) == "atlas_maturity_provider_errors_total"
                    and counter_delta(key, value, previous) >= 3]
    if error_deltas:
        issues["metrics:atlas:errors"] = "Atlas maturity provider error burst: " + ", ".join(error_deltas)
    cache_key = "atlas_maturity_cache_write_errors_total"
    if counter_delta(cache_key, metrics.get(cache_key, 0), previous) >= 1:
        issues["metrics:atlas:cache"] = "Atlas failed to persist its maturity cache"
    return issues


def observe_http(state: dict, now: float, getter: Getter,
                 atlas_startup_grace: bool = False) -> tuple[dict[str, str], dict[str, float], dict[str, str]]:
    requests: dict[str, tuple[str, str]] = {f"health:{name}": (url, "") for name, url in HEALTH.items()}
    hearth_token = os.environ.get("DEN_WATCHDOG_HEARTH_METRICS_TOKEN", "")
    atlas_token = os.environ.get("DEN_WATCHDOG_ATLAS_METRICS_TOKEN", "")
    if hearth_token:
        requests["metrics:hearth"] = ("http://127.0.0.1:8090/metrics", hearth_token)
    if atlas_token:
        requests["metrics:atlas"] = ("http://127.0.0.1:8081/metrics", atlas_token)
    responses: dict[str, Response | Exception] = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(requests)) as pool:
        futures = {pool.submit(getter, url, token): key for key, (url, token) in requests.items()}
        for future, key in [(future, futures[future]) for future in futures]:
            try:
                responses[key] = future.result()
            except Exception as error:  # local connection/timeout and malformed test doubles
                responses[key] = error

    issues: dict[str, str] = {}
    unreachable: dict[str, str] = {}
    counters = {key: float(value) for key, value in state.get("counters", {}).items()}
    previous = counters.copy()
    for name in HEALTH:
        result = responses[f"health:{name}"]
        if isinstance(result, Exception):
            detail = compact(str(result)) or type(result).__name__
            issues[f"health:{name}"] = f"{name} health request failed: {detail}"
            unreachable[name] = detail
        elif problem := health_issue(name, result):
            issues[f"health:{name}"] = problem
    for name in ("hearth", "atlas"):
        key = f"metrics:{name}"
        if key not in responses:
            continue
        result = responses[key]
        if isinstance(result, Exception):
            issues[key] = f"{name} metrics request failed: {compact(str(result))}"
            continue
        if result.status != 200:
            issues[key] = f"{name} metrics authentication/configuration failed with HTTP {result.status}"
            continue
        parsed = parse_metrics(result.body)
        if not parsed:
            issues[key] = f"{name} metrics returned no Prometheus samples"
            continue
        issues.update(hearth_metric_issues(parsed, previous) if name == "hearth"
                      else atlas_metric_issues(parsed, previous, now, atlas_startup_grace))
        counters.update(parsed)
    return issues, counters, unreachable


def unit_uptime_seconds(unit: str, boottime: float, runner: Runner) -> float | None:
    props = service_properties(unit, runner)
    try:
        started = int(props.get("ActiveEnterTimestampMonotonic", "0")) / 1_000_000
    except ValueError:
        return None
    return max(0.0, boottime - started) if started > 0 else None


def heal_unreachable(state: dict, now: float, boottime: float, unreachable: dict[str, str],
                     runner: Runner) -> tuple[dict[str, int], dict[str, float], list[str]]:
    previous_failures = {key: int(value) for key, value in state.get("health_failures", {}).items()}
    failures: dict[str, int] = {}
    restarts = {key: float(value) for key, value in state.get("restarts", {}).items()}
    actions: list[str] = []
    cooldown = max(60, int(os.environ.get("DEN_WATCHDOG_RESTART_COOLDOWN", str(DEFAULT_RESTART_COOLDOWN))))
    for name in HEALTH:
        reason = unreachable.get(name)
        if reason is None:
            continue
        count = previous_failures.get(name, 0) + 1
        failures[name] = count
        if count < RESTART_THRESHOLD:
            continue
        unit = HEALTH_UNITS[name]
        uptime = unit_uptime_seconds(unit, boottime, runner)
        grace = STARTUP_GRACE_SECONDS.get(unit, DEFAULT_STARTUP_GRACE)
        if uptime is not None and uptime < grace:
            continue
        last_restart = restarts.get(unit)
        if last_restart is not None and now - last_restart < cooldown:
            continue
        code, output, error = runner(["systemctl", "restart", unit])
        restarts[unit] = now
        failures.pop(name, None)
        if code == 0:
            actions.append(f"RESTARTED: {unit} after {count} consecutive unreachable health probes ({reason})")
        else:
            detail = compact(error or output) or f"exit {code}"
            actions.append(f"RESTART FAILED: {unit}: {detail}")
    return failures, restarts, actions


def collect(state: dict, now: float, boottime: float, runner: Runner = run_command,
            getter: Getter = http_get) -> dict:
    issues = failed_units(runner)
    work_issues, successes = observe_work(state, now, boottime, runner)
    issues.update(work_issues)
    issues.update(observe_error_bursts(state, now, runner))
    atlas_uptime = unit_uptime_seconds("den-atlas.service", boottime, runner)
    atlas_startup_grace = atlas_uptime is not None and atlas_uptime < STARTUP_GRACE_SECONDS["den-atlas.service"]
    http_issues, counters, unreachable = observe_http(state, now, getter, atlas_startup_grace)
    issues.update(http_issues)
    health_failures, restarts, actions = heal_unreachable(state, now, boottime, unreachable, runner)
    return {
        "version": 1,
        "started_at": float(state.get("started_at", now)),
        "last_run": now,
        "issues": issues,
        "successes": successes,
        "counters": counters,
        "health_failures": health_failures,
        "restarts": restarts,
        "actions": actions,
    }


def change_message(old: dict[str, str], new: dict[str, str], actions: list[str] | tuple[str, ...] = ()) -> str:
    opened = sorted(set(new) - set(old))
    recovered = sorted(set(old) - set(new))
    if not opened and not recovered and not actions:
        return ""
    lines = ["Den watchdog state changed"]
    lines.extend(f"ALERT: {new[key]}" for key in opened)
    lines.extend(f"RECOVERED: {old[key]}" for key in recovered)
    lines.extend(actions)
    return "\n".join(lines)


def deliver(message: str) -> None:
    print(message, flush=True)
    url = os.environ.get("DEN_WATCHDOG_NTFY_URL", "")
    if not url:
        return
    headers = {"Title": "Den watchdog", "Tags": "warning", "Priority": "high",
               "User-Agent": "den-watchdog/1"}
    token = os.environ.get("DEN_WATCHDOG_NTFY_TOKEN", "")
    if token:
        headers["Authorization"] = f"Bearer {token}"
    request = urllib.request.Request(url, data=message.encode(), headers=headers, method="POST")
    with urllib.request.urlopen(request, timeout=10) as response:
        if not 200 <= response.status < 300:
            raise RuntimeError(f"ntfy returned HTTP {response.status}")


def load_state(path: Path) -> dict:
    try:
        value = json.loads(path.read_text())
        return value if isinstance(value, dict) else {}
    except (OSError, json.JSONDecodeError):
        return {}


def save_state(path: Path, state: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile("w", dir=path.parent, prefix=".state.", delete=False) as output:
        json.dump(state, output, sort_keys=True, separators=(",", ":"))
        output.write("\n")
        staged = Path(output.name)
    staged.chmod(0o600)
    os.replace(staged, path)


def main() -> int:
    old = load_state(STATE_PATH)
    try:
        boottime = float(Path("/proc/uptime").read_text().split()[0])
        new = collect(old, time.time(), boottime)
        message = change_message(old.get("issues", {}), new["issues"], new.get("actions", ()))
        if message:
            deliver(message)
        persisted = {key: value for key, value in new.items() if key != "actions"}
        save_state(STATE_PATH, persisted)
        return 0
    except Exception as error:
        print(f"den-watchdog: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
