#!/usr/bin/env python3
"""LAN log collector for Den field diagnosis.

Den's `RemoteLogSink` POSTs batched, already-redacted log lines to `/log` when a build sets
`DEN_REMOTE_LOG_HOST` (gitignored App/Config/Secrets.xcconfig) or the `den.remoteLogURL` default. This
prints them to stdout, so a failure on the Apple TV can be read as it happens rather than reconstructed
from what the screen did.

    python3 deploy/log-collector.py [--port 8787]          # in a terminal (| tee den-device.log to keep it)

On a deployed box it runs as den-log-collector.service (provision-podman.sh), so stdout is its own journald
namespace, in RAM and capped: `journalctl --namespace=den-device -f` on the box. Plaintext, like the addons:
LAN only. With LOG_TOKEN set in its environment it takes only a POST carrying
`Authorization: Bearer <LOG_TOKEN>` (a build sets DEN_REMOTE_LOG_TOKEN), so another device on the LAN
cannot write lines into the journal that read as the TV's; unset, it takes any POST. A request body is
capped, and a client that stops sending mid-request is dropped after a timeout rather than holding a
thread.
"""
import argparse
import hmac
import os
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# RemoteLogSink sends at most 500 lines a second; a megabyte is far past any real batch.
MAX_BODY = 1_000_000
# One batch at a time, so two devices' batches cannot interleave mid-line.
_out = threading.Lock()
TOKEN = os.environ.get("LOG_TOKEN", "")


class Handler(BaseHTTPRequestHandler):
    # Seconds a socket read may block. The sink posts one small batch with a 5s client timeout, so
    # anything slower is not the TV.
    timeout = 10

    def do_POST(self):
        presented = self.headers.get("Authorization") or ""
        if TOKEN and not hmac.compare_digest(presented.encode(), f"Bearer {TOKEN}".encode()):
            self.send_response(401)
            self.end_headers()
            return
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = -1
        if not 0 < length <= MAX_BODY:
            self.send_response(413 if length > MAX_BODY else 400)
            self.end_headers()
            return
        body = self.rfile.read(length).decode("utf-8", "replace")
        self.send_response(204)
        self.end_headers()
        lines = [line for line in body.splitlines() if line.strip()]
        if lines:
            with _out:
                sys.stdout.write("\n".join(lines) + "\n")
                sys.stdout.flush()

    def log_message(self, *args):
        pass   # the device's lines are the output; the server's own chatter is noise


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8787)
    args = ap.parse_args()
    print(f"den-log-collector listening on :{args.port} (token {'required' if TOKEN else 'off'})", flush=True)
    # poll_interval=None blocks in select until a request arrives. The default wakes twice a second to
    # check for shutdown(), which nothing here calls — SIGTERM ends the process, and every batch is
    # already flushed.
    ThreadingHTTPServer(("0.0.0.0", args.port), Handler).serve_forever(poll_interval=None)


if __name__ == "__main__":
    main()
