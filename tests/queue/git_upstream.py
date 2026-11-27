"""Stands in for GitHub in the queue test: smart HTTP over its own bare repositories (org/app,
org/other, seeded at start), only with the platform's token, as the git-gateway sends it.
"""

import base64
import os
import subprocess
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path("/srv/upstream")
TOKEN = Path("/run/secrets/git_upstream_credential").read_text().strip()
EXPECTED = "Basic " + base64.b64encode(f"x-access-token:{TOKEN}".encode()).decode()


def seed(repo):
    bare = ROOT / f"{repo}.git"
    if bare.exists():
        return
    env = {**os.environ, "GIT_AUTHOR_NAME": "seed", "GIT_AUTHOR_EMAIL": "seed@example.org",
           "GIT_COMMITTER_NAME": "seed", "GIT_COMMITTER_EMAIL": "seed@example.org"}
    subprocess.run(["git", "init", "-q", "--bare", "--initial-branch=main", bare], check=True)
    subprocess.run(["git", "-C", bare, "config", "http.receivepack", "true"], check=True)
    work = ROOT / "seed" / repo
    subprocess.run(["git", "init", "-q", "--initial-branch=main", work], check=True)
    (work / "README.md").write_text("seed\n")
    subprocess.run(["git", "-C", work, "add", "."], check=True)
    subprocess.run(["git", "-C", work, "commit", "-qm", "seed"], check=True, env=env)
    subprocess.run(["git", "-C", work, "push", "-q", bare, "main"], check=True)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        self.serve()

    def do_POST(self):
        self.serve()

    def serve(self):
        if self.headers.get("Authorization") != EXPECTED:
            self.send_response(401)
            self.send_header("WWW-Authenticate", 'Basic realm="fake-github"')
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        path, _, query = self.path.partition("?")
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else b""
        env = {**os.environ, "GIT_PROJECT_ROOT": str(ROOT), "PATH_INFO": path, "QUERY_STRING": query,
               "REQUEST_METHOD": self.command, "GIT_HTTP_EXPORT_ALL": "1", "REMOTE_USER": "platform",
               "CONTENT_TYPE": self.headers.get("Content-Type", ""), "CONTENT_LENGTH": str(length)}
        if self.headers.get("Git-Protocol"):
            env["GIT_PROTOCOL"] = self.headers["Git-Protocol"]
        out = subprocess.run(["git", "http-backend"], input=body, env=env, capture_output=True).stdout
        head, _, payload = out.partition(b"\r\n\r\n")
        status, headers = 200, []
        for line in head.decode().split("\r\n"):
            key, _, value = line.partition(": ")
            if key.lower() == "status":
                status = int(value.split()[0])
            elif key:
                headers.append((key, value))
        self.send_response(status)
        for key, value in headers:
            self.send_header(key, value)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


for name in ("org/app", "org/other"):
    seed(name)
print("fake-github listening", flush=True)
ThreadingHTTPServer(("0.0.0.0", 8000), Handler).serve_forever()
