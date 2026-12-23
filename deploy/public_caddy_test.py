#!/usr/bin/env python3

import http.server
import http.client
import json
import os
import re
import shutil
import socket
import ssl
import subprocess
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path


ROOT = Path(__file__).resolve().parent


class PublicCaddyTests(unittest.TestCase):
    def test_reel_fragment_is_imported_inside_the_closed_public_site(self) -> None:
        caddy = (ROOT / "public/Caddyfile").read_text()
        self.assertIn("import /etc/caddy/reel.caddy", caddy)
        self.assertLess(caddy.index("import /etc/caddy/reel.caddy"), caddy.rindex("handle {\n\t\trespond 404"))

    def test_only_signed_server_media_shapes_reach_reel(self) -> None:
        fragment = (ROOT / "public/reel.caddy").read_text()
        self.assertIn("method GET HEAD OPTIONS", fragment)
        self.assertIn(r"^/reel/m/s/[A-Za-z0-9_-]{40,1000}[A-Za-z0-9_-]{0,1000}[A-Za-z0-9_-]{0,48}$", fragment)
        self.assertIn("path /reel/m/s/seg", fragment)
        self.assertEqual(fragment.count("reverse_proxy 127.0.0.1:8092"), 2)
        self.assertEqual(fragment.count("uri strip_prefix /reel"), 2)
        for forbidden in ("/reel/m/n/", "/reel/sources/", "/reel/meta", "/reel/play/"):
            self.assertNotIn(forbidden, fragment)
        for method in ("POST", "PUT", "PATCH", "DELETE"):
            self.assertNotIn(method, fragment)

    def test_reel_blob_path_boundaries_are_narrow(self) -> None:
        fragment = (ROOT / "public/reel.caddy").read_text()
        pattern = re.search(r"path_regexp reel_media (\S+)", fragment).group(1)
        matcher = re.compile(pattern)
        for path in ("/reel/m/s/" + "A" * 40, "/reel/m/s/" + "a-_9" * 512):
            self.assertIsNotNone(matcher.fullmatch(path), path)
        for path in (
            "/reel/m/s/" + "A" * 39,
            "/reel/m/s/" + "A" * 2049,
            "/reel/m/n/" + "A" * 80,
            "/reel/m/s/seg/extra",
            "/reel/m/s/" + "A" * 60 + ".mp4",
            "/reel/sources/video.json",
        ):
            self.assertIsNone(matcher.fullmatch(path), path)

    def test_every_regexp_repeat_fits_go_re2(self) -> None:
        # Caddy compiles matchers with Go's RE2, which refuses any repeat count above 1000 and then
        # fails the whole config; Python's re accepts them, so the other tests can't catch it.
        for name in ("public/Caddyfile", "public/Caddyfile.lan", "public/reel.caddy"):
            text = (ROOT / name).read_text()
            for low, high in re.findall(r"\{(\d+),(\d*)\}", text) + [(n, n) for n in re.findall(r"\{(\d+)\}", text)]:
                self.assertLessEqual(int(low), 1000, name)
                if high:
                    self.assertLessEqual(int(high), 1000, name)

    def test_the_home_network_listener_serves_the_same_reel_routes_ahead_of_remux(self) -> None:
        # At home the public listener is out of reach (no hairpin), so den-edge hands trailers this origin instead.
        lan = (ROOT / "public/Caddyfile.lan").read_text()
        self.assertIn("import /etc/caddy/reel.caddy", lan)
        self.assertLess(lan.index("import /etc/caddy/reel.caddy"), lan.index("handle {\n\t\treverse_proxy 127.0.0.1:8095"))
        # Everything else is still den-remux's, exactly as before: one catch-all, after the reel routes.
        self.assertEqual(lan.count("reverse_proxy 127.0.0.1:8095"), 1)
        self.assertNotIn("8092", lan, "reel is reached only through the fragment the rollout publishes")
        unit = (ROOT / "quadlet/den-lan-proxy.container").read_text()
        self.assertIn("Volume=/etc/den/public/reel.caddy:/etc/caddy/reel.caddy:ro", unit)

    def test_real_lan_caddy_switches_reel_generation_without_losing_remux(self) -> None:
        caddy = shutil.which("caddy")
        if not caddy:
            self.skipTest("caddy is not on PATH; CI installs it for the end-to-end config test")
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            subprocess.run(
                ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                 "-subj", "/CN=lan.test", "-keyout", str(root / "key.pem"),
                 "-out", str(root / "cert.pem")],
                check=True, capture_output=True,
            )
            fragment = root / "reel.caddy"
            log = root / "caddy.log"
            shutil.copy(ROOT / "public/access-log.caddy", root / "access-log.caddy")

            class Remux(http.server.BaseHTTPRequestHandler):
                def do_GET(self) -> None:
                    if self.path == "/health":
                        body = b'{"status":"ok"}'
                        self.send_response(200)
                        self.send_header("content-type", "application/json")
                        self.send_header("content-length", str(len(body)))
                        self.end_headers()
                        self.wfile.write(body)
                    else:
                        self.send_response(404)
                        self.end_headers()

                def log_message(self, *args: object) -> None:
                    pass

            class Reel(http.server.BaseHTTPRequestHandler):
                def do_GET(self) -> None:
                    body = b'{"error":"bad_signature","detail":"This URL is not one this server serves."}'
                    self.send_response(403)
                    self.send_header("content-type", "application/json")
                    self.send_header("content-length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)

                def log_message(self, *args: object) -> None:
                    pass

            remux = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Remux)
            reel = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Reel)
            threading.Thread(target=remux.serve_forever, daemon=True).start()
            threading.Thread(target=reel.serve_forever, daemon=True).start()

            def free_port() -> int:
                with socket.socket() as probe:
                    probe.bind(("127.0.0.1", 0))
                    return probe.getsockname()[1]

            port = free_port()
            config = (
                (ROOT / "public/Caddyfile.lan").read_text()
                .replace(":8449 {", f":{port} {{")
                .replace("bind {$DEN_LAN}\n", "bind 127.0.0.1\n")
                .replace("/cert/fullchain.pem /cert/key.pem", f"{root}/cert.pem {root}/key.pem")
                .replace("/etc/caddy/access-log.caddy", str(root / "access-log.caddy"))
                .replace("/etc/caddy/reel.caddy", str(fragment))
                .replace("127.0.0.1:8095", f"127.0.0.1:{remux.server_address[1]}")
            )
            config_path = root / "Caddyfile"
            config_path.write_text(config)
            capability = "GENERATION-CREDENTIAL-SENTINEL-" + "A" * 40

            def run(generation: str, expected_reel: int) -> None:
                fragment.write_text(
                    (ROOT / "public/reel.caddy").read_text().replace(
                        "127.0.0.1:8092", f"127.0.0.1:{reel.server_address[1]}"
                    ) if generation == "published" else ""
                )
                subprocess.run([caddy, "adapt", "--config", str(config_path), "--adapter", "caddyfile"],
                               check=True, capture_output=True)
                with log.open("ab") as output:
                    server = subprocess.Popen(
                        [caddy, "run", "--config", str(config_path), "--adapter", "caddyfile"],
                        stdout=output, stderr=output,
                    )
                    try:
                        context = ssl._create_unverified_context()
                        for _ in range(50):
                            try:
                                with urllib.request.urlopen(
                                    f"https://127.0.0.1:{port}/health", context=context, timeout=1
                                ) as response:
                                    self.assertEqual(response.status, 200)
                                    self.assertEqual(json.load(response), {"status": "ok"})
                                break
                            except OSError:
                                time.sleep(0.1)
                        else:
                            self.fail(f"LAN Caddy did not start for {generation}")
                        try:
                            urllib.request.urlopen(
                                f"https://127.0.0.1:{port}/reel/m/s/{capability}?s=secret",
                                context=context, timeout=2,
                            )
                            self.fail(f"{generation} Reel route unexpectedly succeeded")
                        except urllib.error.HTTPError as error:
                            self.assertEqual(error.code, expected_reel, generation)
                    finally:
                        server.terminate()
                        server.wait(timeout=10)

            try:
                run("withdrawn", 404)
                run("published", 403)
                run("withdrawn", 404)
            finally:
                remux.shutdown()
                reel.shutdown()
                remux.server_close()
                reel.server_close()
            self.assertNotIn(capability, log.read_text(errors="replace"))

    def test_every_unmatched_public_request_remains_an_empty_404(self) -> None:
        caddy = (ROOT / "public/Caddyfile").read_text()
        tail = caddy[caddy.rindex("handle {") :]
        self.assertEqual(tail, "handle {\n\t\trespond 404\n\t}\n}\n")

    def test_proxy_lifecycle_no_longer_hard_depends_on_remux(self) -> None:
        unit = (ROOT / "quadlet/den-public-proxy.container").read_text()
        unit_header = unit.split("[Container]", 1)[0]
        self.assertNotIn("den-remux.service", unit_header)
        self.assertIn("Requires=den-public-listener.service", unit_header)
        self.assertIn("Volume=/etc/den/public/reel.caddy:/etc/caddy/reel.caddy:ro", unit)

    def test_both_media_listeners_log_requests_anonymized(self) -> None:
        policy = (ROOT / "public/access-log.caddy").read_text()
        for name in ("public/Caddyfile", "public/Caddyfile.lan"):
            caddy = (ROOT / name).read_text()
            self.assertIn("import /etc/caddy/access-log.caddy", caddy, name)
        self.assertIn("request>remote_ip ip_mask 24 48", policy)
        self.assertIn("request>client_ip ip_mask 24 48", policy)
        self.assertIn('request>uri regexp "([/=])[A-Za-z0-9_-]{20,}" "${1}~"', policy)
        credentials = (
            "Authorization", "Proxy-Authorization", "X-Den-Browser-Token", "X-Den-Edge-Secret",
            "X-Den-Remux-Key", "X-Den-Segments-Key", "X-Api-Key",
        )
        for header in ("Cookie", *credentials, "Set-Cookie"):
            self.assertIn(header, policy, header)
        self.assertIn("request>headers delete", policy)
        self.assertIn("resp_headers delete", policy)
        for field in ("request_user_agent", "response_server_timing", "response_den_degraded", "response_retry_after"):
            self.assertIn(f"log_append {field} ", policy, field)
        for unit in ("quadlet/den-public-proxy.container", "quadlet/den-lan-proxy.container"):
            self.assertIn(
                "Volume=/etc/den/public/access-log.caddy:/etc/caddy/access-log.caddy:ro",
                (ROOT / unit).read_text(), unit,
            )
        provision = (ROOT / "provision-podman.sh").read_text()
        access_log_install = (
            'install -m 0644 "$SCRIPT_DIR/public/access-log.caddy" /etc/den/public/access-log.caddy'
        )
        self.assertIn(access_log_install, provision)
        self.assertLess(provision.index(access_log_install), provision.index("den-public-reel-rollout prepare"))

    def test_live_access_logs_never_contain_credentials_and_keep_bounded_diagnostics(self) -> None:
        caddy = shutil.which("caddy")
        if not caddy:
            self.skipTest("caddy is not on PATH; CI installs it for the live access-log test")
        sentinels = {
            "request-authorization": "REQUEST-AUTHORIZATION-SENTINEL-891",
            "request-proxy-authorization": "REQUEST-PROXY-AUTHORIZATION-SENTINEL-891",
            "request-cookie": "REQUEST-COOKIE-SENTINEL-891",
            "request-browser": "REQUEST-BROWSER-SENTINEL-891",
            "request-edge": "REQUEST-EDGE-SENTINEL-891",
            "request-remux": "REQUEST-REMUX-SENTINEL-891",
            "request-segments": "REQUEST-SEGMENTS-SENTINEL-891",
            "request-api": "REQUEST-API-SENTINEL-891",
            "response-cookie": "RESPONSE-COOKIE-SENTINEL-891",
            "response-browser": "RESPONSE-BROWSER-SENTINEL-891",
        }
        request_headers = {
            "aUtHoRiZaTiOn": "Bearer " + sentinels["request-authorization"],
            "pRoXy-AuThOrIzAtIoN": "Bearer " + sentinels["request-proxy-authorization"],
            "cOoKiE": "den_remux=" + sentinels["request-cookie"],
            "x-DeN-bRoWsEr-ToKeN": sentinels["request-browser"],
            "X-dEn-EdGe-SeCrEt": sentinels["request-edge"],
            "x-DEN-remux-KEY": sentinels["request-remux"],
            "X-den-SEGMENTS-key": sentinels["request-segments"],
            "x-API-kEy": sentinels["request-api"],
            "uSeR-aGeNt": "Den-Caddy-Redaction-Test/891",
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            subprocess.run(
                ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                 "-subj", "/CN=media.test", "-keyout", str(root / "key.pem"),
                 "-out", str(root / "cert.pem")],
                check=True, capture_output=True,
            )
            (root / "reel.caddy").write_text("")
            shutil.copy(ROOT / "public/access-log.caddy", root / "access-log.caddy")

            class Remux(http.server.BaseHTTPRequestHandler):
                def do_POST(self) -> None:
                    status = {"/remux/login": 204, "/remux/refused": 401, "/remux/failure": 503}.get(self.path, 404)
                    self.send_response(status)
                    self.send_header("sEt-CoOkIe", f"den_remux={sentinels['response-cookie']}; HttpOnly")
                    self.send_header("x-DeN-bRoWsEr-ToKeN", sentinels["response-browser"])
                    self.send_header("Server-Timing", "remux;dur=7")
                    self.send_header("X-Den-Degraded", "sentinel_test")
                    self.end_headers()

                def log_message(self, *args: object) -> None:
                    pass

            upstream = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Remux)
            threading.Thread(target=upstream.serve_forever, daemon=True).start()

            def free_port() -> int:
                with socket.socket() as probe:
                    probe.bind(("127.0.0.1", 0))
                    return probe.getsockname()[1]

            lan_port, public_port = free_port(), free_port()
            replacements = {
                "/cert/fullchain.pem /cert/key.pem": f"{root}/cert.pem {root}/key.pem",
                "/etc/caddy/access-log.caddy": str(root / "access-log.caddy"),
                "/etc/caddy/reel.caddy": str(root / "reel.caddy"),
                "127.0.0.1:8095": f"127.0.0.1:{upstream.server_address[1]}",
            }

            def write_config(source: str, port: int) -> Path:
                config = (ROOT / source).read_text().replace(":8449 {", f":{port} {{").replace(":443 {", f":{port} {{")
                config = config.replace("bind {$DEN_LAN}\n", "bind 127.0.0.1\n")
                for old, new in replacements.items():
                    config = config.replace(old, new)
                target = root / (Path(source).name + f".{port}")
                target.write_text(config)
                subprocess.run([caddy, "adapt", "--config", str(target), "--adapter", "caddyfile"],
                               check=True, capture_output=True)
                return target

            lan_config = write_config("public/Caddyfile.lan", lan_port)
            public_config = write_config("public/Caddyfile", public_port)
            log_file = root / "caddy.log"

            def request(port: int, path: str) -> int:
                connection = http.client.HTTPSConnection("127.0.0.1", port, context=ssl._create_unverified_context())
                try:
                    connection.request("POST", path, headers=request_headers)
                    response = connection.getresponse()
                    response.read()
                    return response.status
                finally:
                    connection.close()

            def run(config: Path, calls: list[tuple[str, int]]) -> None:
                with log_file.open("ab") as output:
                    server = subprocess.Popen(
                        [caddy, "run", "--config", str(config), "--adapter", "caddyfile"],
                        stdout=output, stderr=output,
                    )
                    try:
                        for _ in range(50):
                            try:
                                request(calls[0][1], "/ready")
                                break
                            except OSError:
                                time.sleep(0.1)
                        else:
                            self.fail(f"Caddy did not start with {config}")
                        for path, port in calls:
                            expected = {
                                "/remux/login": 204, "/remux/refused": 401,
                                "/remux/failure": 503, "/login": 404,
                            }[path]
                            self.assertEqual(request(port, path), expected, path)
                    finally:
                        server.terminate()
                        server.wait(timeout=10)

            try:
                # First LAN process covers success and refusal. A second process proves the same mounted policy is
                # effective after the service restart, including an upstream 5xx; public /login remains closed.
                run(lan_config, [("/remux/login", lan_port), ("/remux/refused", lan_port)])
                run(lan_config, [("/remux/failure", lan_port)])
                run(public_config, [("/login", public_port)])
            finally:
                upstream.shutdown()
                upstream.server_close()

            logged = log_file.read_text(errors="replace")
            for label, sentinel in sentinels.items():
                self.assertNotIn(sentinel, logged, label)
            access = []
            for line in logged.splitlines():
                try:
                    record = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if record.get("logger", "").startswith("http.log.access") \
                        and record.get("request", {}).get("uri") != "/ready":
                    access.append(record)
            statuses = [record["status"] for record in access]
            self.assertEqual(statuses, [204, 401, 503, 404])
            for record in access:
                self.assertIn("duration", record)
                self.assertIn("size", record)
            for record in access[:3]:
                self.assertEqual(record["request_user_agent"], "Den-Caddy-Redaction-Test/891")
                self.assertEqual(record["response_server_timing"], "remux;dur=7")
                self.assertEqual(record["response_den_degraded"], "sentinel_test")

    def test_remux_fallback_route_survives_backend_restart_as_a_proxy_502(self) -> None:
        caddy = (ROOT / "public/Caddyfile").read_text()
        self.assertIn("reverse_proxy 127.0.0.1:8095", caddy)
        self.assertIn(r"^/remux/s/[A-Za-z0-9_-]{22}/[A-Za-z0-9_-]{22}/", caddy)
        self.assertNotIn("handle_errors", caddy, "backend failures must not fall through to another public route")

    def test_the_real_public_listener_passes_every_file_den_remux_serves(self) -> None:
        # The deployed Caddyfile, run by Caddy itself in front of a stand-in den-remux, asked for each file a session
        # names. 2026-10-17: `sub0_0.vtt` (a windowed subtitle piece, Remux's `sub{n}_{i}.vtt`) was an empty 404 here,
        # so no subtitle ever showed on the public address while every pattern test passed.
        caddy = shutil.which("caddy")
        if not caddy:
            self.skipTest("caddy is not on PATH; CI installs it for the end-to-end config test")
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            subprocess.run(
                ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=media.test",
                 "-keyout", str(root / "key.pem"), "-out", str(root / "cert.pem")],
                check=True, capture_output=True,
            )
            (root / "reel.caddy").write_text("")
            shutil.copy(ROOT / "public/access-log.caddy", root / "access-log.caddy")
            heard: list[str] = []

            class Remux(http.server.BaseHTTPRequestHandler):
                def do_GET(self) -> None:
                    heard.append(self.path)
                    self.send_response(200)
                    self.end_headers()

                def log_message(self, *args: object) -> None:
                    pass

            upstream = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Remux)
            threading.Thread(target=upstream.serve_forever, daemon=True).start()
            with socket.socket() as probe:
                probe.bind(("127.0.0.1", 0))
                port = probe.getsockname()[1]
            config = (
                (ROOT / "public/Caddyfile").read_text()
                .replace(":443 {", f":{port} {{")
                .replace("/cert/fullchain.pem /cert/key.pem", f"{root}/cert.pem {root}/key.pem")
                .replace("/etc/caddy/access-log.caddy", str(root / "access-log.caddy"))
                .replace("/etc/caddy/reel.caddy", str(root / "reel.caddy"))
                .replace("127.0.0.1:8095", f"127.0.0.1:{upstream.server_address[1]}")
            )
            (root / "Caddyfile").write_text(config)
            server = subprocess.Popen(
                [caddy, "run", "--config", str(root / "Caddyfile"), "--adapter", "caddyfile"],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
            try:
                session = "/remux/s/" + "A" * 22 + "/" + "B" * 22 + "/"
                insecure = ssl._create_unverified_context()
                files = ["master.m3u8", "media.m3u8", "init.mp4", "seg0.m4s", "seg1570.m4s",
                         "sub0.m3u8", "sub1.vtt", "sub0_0.vtt", "sub1_1234.vtt", "speed"]
                for _ in range(50):
                    try:
                        urllib.request.urlopen(f"https://127.0.0.1:{port}/", context=insecure, timeout=1)
                    except urllib.error.HTTPError:
                        break
                    except OSError:
                        time.sleep(0.1)
                for name in files:
                    with urllib.request.urlopen(f"https://127.0.0.1:{port}{session}{name}", context=insecure) as r:
                        self.assertEqual(r.status, 200, name)
                self.assertEqual(heard, [session + name for name in files])
                # Anything else stays the empty 404, and never reaches den-remux.
                for name in ("sub0_.vtt", "sub0_0.m3u8", "admin", "seg.m4s"):
                    with self.assertRaises(urllib.error.HTTPError, msg=name) as refused:
                        urllib.request.urlopen(f"https://127.0.0.1:{port}{session}{name}", context=insecure)
                    self.assertEqual(refused.exception.code, 404, name)
                self.assertEqual(len(heard), len(files))
            finally:
                server.terminate()
                server.wait(timeout=10)
                upstream.shutdown()
                upstream.server_close()

    def render(self, values: str) -> dict[str, str]:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / ".env"
            output = root / "out"
            source.write_text(values)
            env = os.environ.copy()
            env["DEN_ENV_DIR"] = str(output)
            env["DEN_SECRETS"] = "off"
            subprocess.run(["bash", str(ROOT / "render-env.sh"), str(source)], env=env, check=True, capture_output=True)
            return {path.name: path.read_text() for path in output.iterdir() if path.is_file()}

    def test_reel_signing_secret_is_the_direct_route_precondition(self) -> None:
        disabled = self.render("DEN_PUBLIC_HOST=media.example.test\nMETRICS_TOKEN=metrics\n")
        self.assertIn("REEL_DIRECT_ENABLED=0\n", disabled["den-public-listener.env"])
        enabled = self.render(
            "DEN_PUBLIC_HOST=media.example.test\nMETRICS_TOKEN=metrics\nREEL_PLAY_SECRET=signed\n"
        )
        self.assertIn("REEL_DIRECT_ENABLED=1\n", enabled["den-public-listener.env"])
        self.assertNotIn("signed", enabled["den-public-listener.env"], "the root helper needs a flag, not the key")
        self.assertIn("REEL_PLAY_SECRET=signed\n", enabled["den-hearth.env"])

    def test_secret_alone_does_not_advertise_a_direct_reel_origin(self) -> None:
        rendered = self.render(
            "DEN_LAN=192.0.2.10\nDEN_PUBLIC=example.test\nDEN_PUBLIC_HOST=media.example.test\n"
            "REEL_PLAY_SECRET=signed\n"
        )
        reel = rendered["den-hearth.env"]
        edge = rendered["den-edge.env"]
        self.assertIn("REEL_PUBLIC_BASE_URL=http://192.0.2.10:8092\n", reel)
        self.assertNotIn("media.example.test", reel)
        self.assertNotIn("REEL_DIRECT", edge)
        self.assertNotIn("reel=https://media.example.test", edge)

    def test_provisioning_uses_the_fail_closed_rollout_before_the_general_restart(self) -> None:
        provision = (ROOT / "provision-podman.sh").read_text()
        rollout = (ROOT / "public_reel_rollout.sh").read_text()
        self.assertIn("/usr/local/bin/den-public-reel-rollout", provision)
        self.assertLess(provision.index("den-public-reel-rollout prepare"), provision.index("render-env.sh"))
        self.assertLess(provision.index("den-public-reel-rollout prepare"), provision.index("commit-restart"))
        self.assertIn('install_fragment ""', rollout)
        self.assertLess(rollout.index('install_fragment ""'), rollout.index('restart "$REEL_SERVICE"'))
        self.assertLess(rollout.index('restart "$REEL_SERVICE"'), rollout.index('install_fragment "$SOURCE_FRAGMENT"'))
        self.assertIn("reel-rollout-pending", provision)
        self.assertIn("ConditionPathExists=!/etc/den/public/reel-rollout-pending", (ROOT / "quadlet/den-public-proxy.container").read_text())
        self.assertIn("status\" = 403", rollout)
        self.assertIn("bad_signature", rollout)


if __name__ == "__main__":
    unittest.main()
