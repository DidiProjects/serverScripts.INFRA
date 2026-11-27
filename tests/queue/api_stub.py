"""Stands in for the scripts-api's internal routes in the queue test: POST /internal/slurm/events
and POST /internal/egress/events.

Checks each event's signature the way the API does (HMAC-SHA256 of the raw body, hex key from
the secret) and prints one line per event: "event ok <body>" or "event bad-signature <body>".
"""

import hashlib
import hmac
import json
import re
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

KEY = bytes.fromhex(Path("/run/secrets/internal_hmac_key").read_text().strip())


def project_key(slug: str) -> str:
    """The test's key for an encrypted project; run.sh derives the same one to create it."""
    return hmac.new(KEY, f"project-key:{slug}".encode(), hashlib.sha256).hexdigest()


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        expected = "sha256=" + hmac.new(KEY, body, hashlib.sha256).hexdigest()
        signed = hmac.compare_digest(expected, self.headers.get("X-Internal-Signature", ""))
        key_route = re.fullmatch(r"/internal/projects/([a-z0-9-]+)/key", self.path)
        if key_route:
            # The real API answers only for a live job of the project, with the key from OpenBao.
            print("key-request", "ok" if signed else "bad-signature", key_route.group(1), body.decode(), flush=True)
            reply = json.dumps({"key": project_key(key_route.group(1))}).encode() if signed else b"{}"
            self.send_response(200 if signed else 401)
            self.send_header("Content-Length", str(len(reply)))
            self.end_headers()
            self.wfile.write(reply)
            return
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
