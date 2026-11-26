"""Stands in for the scripts-api's internal routes in the queue test: POST /internal/slurm/events
and POST /internal/egress/events.

Checks each event's signature the way the API does (HMAC-SHA256 of the raw body, hex key from
the secret) and prints one line per event: "event ok <body>" or "event bad-signature <body>".
"""

import hashlib
import hmac
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

KEY = bytes.fromhex(Path("/run/secrets/internal_hmac_key").read_text().strip())


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        expected = "sha256=" + hmac.new(KEY, body, hashlib.sha256).hexdigest()
        ok = self.path in ("/internal/slurm/events", "/internal/egress/events") and hmac.compare_digest(
            expected, self.headers.get("X-Internal-Signature", "")
        )
        print("event", "ok" if ok else "bad-signature", body.decode(), flush=True)
        self.send_response(202 if ok else 401)
        self.end_headers()

    def log_message(self, *args):
        pass


print("api-stub listening", flush=True)
sys.stdout.flush()
HTTPServer(("0.0.0.0", 8000), Handler).serve_forever()
