#!/usr/bin/env python3
"""
range-server.py - serve ONE media file over HTTP the way a debrid CDN does, and
misbehave the way a debrid CDN does, one fault per run.

A plain `python3 -m http.server` answers every GET with 200 and the whole body,
so it can only ever model the `ignore-range` fault. This server answers
`Range: bytes=a-b` with `206 Partial Content` and a correct `Content-Range`
(`416` for an unsatisfiable range), keeps HTTP/1.1 keep-alive framing, and then
injects exactly one of these faults:

  ok              no fault; the control run.
  ratelimit       429 + Retry-After for the first --count GETs, then normal.
                  (A debrid host metering a burst of parallel range probes.)
  drop-mid-range  --count times, close the socket after --at-bytes of a body.
                  (The CDN edge resetting a long-lived range connection.)
  silence         once, stop sending for --stall seconds after --at-bytes of a
                  body, then resume; other connections are served normally.
                  (The edge going quiet on one socket while it fetches an
                  uncached chunk from the torrent swarm.)
  first-400       400 for the first --count GETs, then normal. (A cold link:
                  the CDN has not warmed the file yet on the first hit.)
  expire-403      from --after seconds after the first request, cut any body
                  still in flight and answer every request 403. (A signed link
                  reaching its expiry: the session is revoked, so the transfer
                  dies and the reconnect meets the refusal.)
  ignore-range    always 200 + the whole body, no Accept-Ranges. (An origin
                  that does not honour Range at all.)

Faults count GETs only; HEAD is always answered normally.

--redirect puts a resolver in front of the file, the way a debrid stream URL
answers with a 302 to a freshly signed CDN link: `/<file>` redirects to a newly
minted `/edge/<n>/<file>`. With `expire-403` each edge link then expires --after
seconds after it was minted, while the resolver keeps minting working ones, so a
client that re-resolves recovers and one that retries the dead link does not.

Every request is logged to stderr as one line, `t=<s> <METHOD> <range> -> <status>
[<action>]`, so a run can be read against what the engine did.

    usage: range-server.py --file F --portfile P [--fault MODE] [--rate B/s]
                           [--count N] [--at-bytes N] [--stall S] [--after S]
                           [--retry-after S] [--redirect]
"""

import argparse
import os
import re
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

FAULTS = ("ok", "ratelimit", "drop-mid-range", "silence", "first-400",
          "expire-403", "ignore-range")

parser = argparse.ArgumentParser()
parser.add_argument("--file", required=True)
parser.add_argument("--portfile", required=True)
parser.add_argument("--bind", default="127.0.0.1")
parser.add_argument("--fault", default="ok", choices=FAULTS)
parser.add_argument("--rate", type=int, default=0,
                    help="pace bodies at this many bytes/s (0 = unpaced)")
parser.add_argument("--count", type=int, default=1,
                    help="ratelimit/first-400: refused GETs; drop-mid-range: drops")
parser.add_argument("--at-bytes", type=int, default=1024 * 1024,
                    help="drop-mid-range/silence: body bytes sent before the fault")
parser.add_argument("--stall", type=float, default=20.0,
                    help="silence: seconds of silence")
parser.add_argument("--after", type=float, default=10.0,
                    help="expire-403: seconds after the first request")
parser.add_argument("--retry-after", default="1",
                    help="ratelimit: Retry-After header value")
parser.add_argument("--redirect", action="store_true",
                    help="302 the file path to a freshly minted /edge/<n> link")
ARGS = parser.parse_args()

PATH = os.path.abspath(ARGS.file)
NAME = "/" + os.path.basename(PATH)
SIZE = os.path.getsize(PATH)
# Small blocks so pacing is fine-grained and a mid-body fault lands near --at-bytes.
CHUNK = 64 * 1024

STATE = {"gets": 0, "faults": 0, "first": None}
MINTED = {}  # --redirect: edge token -> monotonic time it was minted
LOCK = threading.Lock()
STARTED = time.monotonic()


def log(line):
    sys.stderr.write("t=%.2f %s\n" % (time.monotonic() - STARTED, line))
    sys.stderr.flush()


def link_expired(minted):
    """expire-403: has this link expired? `minted` is the edge link's mint time under
    --redirect; without it the one direct link counts from the first request."""
    born = STATE["first"] if minted is None else minted
    return born is not None and time.monotonic() - born > ARGS.after


class RangeHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass  # one line per request comes from `log`, with the fault decision on it

    def _parse_range(self):
        """None = no/ignored range; 'unsat' = 416; (start, end) inclusive otherwise."""
        header = self.headers.get("Range")
        if not header:
            return None
        match = re.fullmatch(r"bytes=(\d*)-(\d*)", header.strip())
        if not match or (match.group(1) == "" and match.group(2) == ""):
            return None
        raw_start, raw_end = match.group(1), match.group(2)
        if raw_start == "":
            count = int(raw_end)
            return "unsat" if count == 0 else (max(0, SIZE - count), SIZE - 1)
        start = int(raw_start)
        if start >= SIZE:
            return "unsat"
        end = min(int(raw_end) if raw_end else SIZE - 1, SIZE - 1)
        return "unsat" if end < start else (start, end)

    def _refuse(self, status, desc, extra=None):
        body = ("%d %s\n" % (status, desc)).encode()
        self.send_response(status)
        for key, value in (extra or {}).items():
            self.send_header(key, value)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _decide(self, is_get, minted):
        """Pick this request's fault action under the lock. `minted` is when the
        requested edge link was minted (None without --redirect)."""
        with LOCK:
            now = time.monotonic()
            if STATE["first"] is None:
                STATE["first"] = now
            if not is_get:
                return "none"
            STATE["gets"] += 1
            fault = ARGS.fault
            if fault == "ratelimit" and STATE["gets"] <= ARGS.count:
                return "429"
            if fault == "first-400" and STATE["gets"] <= ARGS.count:
                return "400"
            if fault == "expire-403" and link_expired(minted):
                return "403"
            if fault in ("drop-mid-range", "silence"):
                budget = ARGS.count if fault == "drop-mid-range" else 1
                if STATE["faults"] < budget:
                    return fault  # claimed only if the body gets that far
            return "none"

    def _claim_body_fault(self):
        with LOCK:
            budget = ARGS.count if ARGS.fault == "drop-mid-range" else 1
            if STATE["faults"] >= budget:
                return False
            STATE["faults"] += 1
            return True

    def _serve(self, with_body):
        path = self.path.split("?")[0]
        if ARGS.redirect and path == NAME:
            with LOCK:
                token = len(MINTED) + 1
                MINTED[token] = time.monotonic()
            self.send_response(302)
            self.send_header("Location", "/edge/%d%s" % (token, NAME))
            self.send_header("Content-Length", "0")
            self.end_headers()
            log("%s %s -> 302 /edge/%d" % (self.command, self.headers.get("Range", "-"), token))
            return
        minted = None
        edge = re.fullmatch(r"/edge/(\d+)" + re.escape(NAME), path) if ARGS.redirect else None
        if edge:
            with LOCK:
                minted = MINTED.get(int(edge.group(1)))
        if (ARGS.redirect and minted is None) or (not ARGS.redirect and path != NAME):
            self._refuse(404, "not found")
            log("%s %s -> 404" % (self.command, self.path))
            return
        rng_header = self.headers.get("Range", "-")
        if edge:
            rng_header = "edge/%s %s" % (edge.group(1), rng_header)
        action = self._decide(with_body, minted)
        if action == "429":
            self._refuse(429, "Too Many Requests", {"Retry-After": ARGS.retry_after})
            log("GET %s -> 429 [ratelimit]" % rng_header)
            return
        if action == "400":
            self._refuse(400, "Bad Request")
            log("GET %s -> 400 [first-400]" % rng_header)
            return
        if action == "403":
            self._refuse(403, "Forbidden")
            log("GET %s -> 403 [expired]" % rng_header)
            return

        rng = None if ARGS.fault == "ignore-range" else self._parse_range()
        if rng == "unsat":
            self.send_response(416)
            self.send_header("Content-Range", "bytes */%d" % SIZE)
            self.send_header("Content-Length", "0")
            self.end_headers()
            log("%s %s -> 416" % (self.command, rng_header))
            return
        if rng:
            start, end = rng
            length = end - start + 1
            self.send_response(206)
            self.send_header("Content-Range", "bytes %d-%d/%d" % (start, end, SIZE))
            status = 206
        else:
            start, length = 0, SIZE
            self.send_response(200)
            status = 200
        if ARGS.fault != "ignore-range":
            self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Type", "video/x-matroska")
        self.send_header("Content-Length", str(length))
        self.end_headers()
        if not with_body:
            log("HEAD %s -> %d" % (rng_header, status))
            return

        note = ""
        began = time.monotonic()
        sent = 0
        try:
            with open(PATH, "rb") as handle:
                handle.seek(start)
                remaining = length
                while remaining > 0:
                    if action in ("drop-mid-range", "silence") and sent >= ARGS.at_bytes \
                            and self._claim_body_fault():
                        if action == "drop-mid-range":
                            note = " [dropped after %d B]" % sent
                            log("GET %s -> %d%s" % (rng_header, status, note))
                            # Hard close: no more bytes, Content-Length unmet.
                            self.close_connection = True
                            self.connection.shutdown(2)
                            return
                        log("GET %s -> %d [silent for %.0fs after %d B]"
                            % (rng_header, status, ARGS.stall, sent))
                        time.sleep(ARGS.stall)
                        began = time.monotonic() - sent / ARGS.rate if ARGS.rate else began
                        note = " [resumed after silence]"
                        action = "none"
                    if ARGS.fault == "expire-403" and link_expired(minted):
                        log("GET %s -> %d [cut at link expiry after %d B]" % (rng_header, status, sent))
                        self.close_connection = True
                        self.connection.shutdown(2)
                        return
                    block = handle.read(min(CHUNK, remaining))
                    if not block:
                        break
                    self.wfile.write(block)
                    remaining -= len(block)
                    sent += len(block)
                    if ARGS.rate > 0:
                        slack = began + sent / ARGS.rate - time.monotonic()
                        if slack > 0:
                            time.sleep(slack)
        except (BrokenPipeError, ConnectionResetError, OSError):
            # The player closing a range it no longer needs is normal.
            note += " [client closed after %d B]" % sent
        log("GET %s -> %d%s" % (rng_header, status, note))

    def do_GET(self):
        self._serve(True)

    def do_HEAD(self):
        self._serve(False)


class Server(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def handle_error(self, request, client_address):
        # A player resetting an idle keep-alive socket is normal, not a traceback.
        if isinstance(sys.exc_info()[1], (ConnectionResetError, BrokenPipeError)):
            return
        super().handle_error(request, client_address)


server = Server((ARGS.bind, 0), RangeHandler)
with open(ARGS.portfile, "w") as portfile:
    portfile.write(str(server.server_address[1]))
log("serving %s (%d B) on %s:%d fault=%s rate=%d"
    % (NAME, SIZE, ARGS.bind, server.server_address[1], ARGS.fault, ARGS.rate))
try:
    server.serve_forever()
except KeyboardInterrupt:
    pass
