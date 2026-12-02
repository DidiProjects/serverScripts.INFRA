"""Tests of the git-gateway against a local upstream (git http-backend behind a token), run inside
the image by smoke.sh: python -m unittest.
"""

import base64
import json
import os
import socket
import subprocess
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(tempfile.mkdtemp(prefix="git-gateway-test-"))
os.environ.update({
    "GIT_GATEWAY_STATE": str(ROOT / "state"),
    "SESSION_TOKENS": str(ROOT / "tokens"),
    "EGRESS_LOG_SOCKET": str(ROOT / "git.sock"),
    "GIT_AUTHOR_NAME": "Ana", "GIT_AUTHOR_EMAIL": "ana@example.org",
    "GIT_COMMITTER_NAME": "Ana", "GIT_COMMITTER_EMAIL": "ana@example.org",
})

import gateway  # noqa: E402
import upstream  # noqa: E402

UPSTREAM_TOKEN = "upstream-secret"
SESSION_TOKEN = "a" * 48
ADMIN_TOKEN = "admin-secret"


def git(*args, cwd=None, check=True):
    return subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True, check=check)


class Upstream(BaseHTTPRequestHandler):
    """Stands in for GitHub: smart HTTP over its own bare repositories, token required."""

    root = ROOT / "upstream"

    def log_message(self, *args):
        pass

    def do_GET(self):
        self._serve()

    def do_POST(self):
        self._serve()

    def _serve(self):
        expected = "Basic " + base64.b64encode(f"x-access-token:{UPSTREAM_TOKEN}".encode()).decode()
        if self.headers.get("Authorization") != expected:
            self.send_response(401)
            self.send_header("WWW-Authenticate", 'Basic realm="upstream"')
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        path, _, query = self.path.partition("?")
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else b""
        env = {**os.environ, "GIT_PROJECT_ROOT": str(self.root), "PATH_INFO": path,
               "QUERY_STRING": query, "REQUEST_METHOD": self.command, "GIT_HTTP_EXPORT_ALL": "1",
               "CONTENT_TYPE": self.headers.get("Content-Type", ""), "CONTENT_LENGTH": str(length),
               "REMOTE_USER": "platform"}
        if self.headers.get("Git-Protocol"):
            env["GIT_PROTOCOL"] = self.headers["Git-Protocol"]
        out = subprocess.run(["git", "http-backend"], input=body, env=env, capture_output=True).stdout
        head, _, payload = out.partition(b"\r\n\r\n")
        status = 200
        headers = []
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


def start(handler):
    server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def make_upstream(name):
    bare = Upstream.root / f"{name}.git"
    git("init", "--quiet", "--bare", "--initial-branch=main", str(bare))
    git("config", "http.receivepack", "true", cwd=bare)
    work = ROOT / "seed" / name
    git("clone", "--quiet", str(bare), str(work))
    (work / "README.md").write_text("hello\n")
    git("add", ".", cwd=work)
    git("commit", "--quiet", "-m", "first", cwd=work)
    git("push", "--quiet", "origin", "HEAD:main", cwd=work)
    return bare


class GatewayTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        (ROOT / "tokens").mkdir(parents=True)
        (ROOT / "tokens" / "7").write_text(f"{SESSION_TOKEN}\nteste\nana\n")
        (ROOT / "tokens" / "8").write_text(f"{'b' * 48}\noutro\nbia\n")
        cls.records = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
        cls.records.bind(str(ROOT / "git.sock"))
        cls.records.settimeout(5)
        make_upstream("org/app")
        make_upstream("org/ro")
        make_upstream("org/other")
        cls.upstream = start(Upstream)
        base = f"http://127.0.0.1:{cls.upstream.server_port}"
        credential = upstream.Token(base, UPSTREAM_TOKEN)
        (ROOT / "state").mkdir()
        store = gateway.Store(ROOT / "state" / "state.json")
        mirrors = gateway.Mirrors(ROOT / "state" / "mirrors", credential)
        for cls_ in (gateway.GitHandler, gateway.AdminHandler):
            cls_.store, cls_.mirrors = store, mirrors
        gateway.AdminHandler.token = ADMIN_TOKEN
        cls.git_server = start(gateway.GitHandler)
        cls.admin_server = start(gateway.AdminHandler)
        cls.admin = f"http://127.0.0.1:{cls.admin_server.server_port}"
        cls.session = f"http://job7:{SESSION_TOKEN}@127.0.0.1:{cls.git_server.server_port}/github.com"

    def admin_call(self, method, path, body=None, token=ADMIN_TOKEN):
        request = urllib.request.Request(
            self.admin + path, method=method, data=None if body is None else json.dumps(body).encode(),
            headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(request) as response:
                raw = response.read()
                return response.status, json.loads(raw) if raw else None
        except urllib.error.HTTPError as error:
            return error.code, json.loads(error.read() or b"null")

    def next_record(self):
        return json.loads(self.records.recv(65536))

    def drain(self):
        self.records.settimeout(0.2)
        try:
            while True:
                self.records.recv(65536)
        except OSError:
            pass
        finally:
            self.records.settimeout(5)

    def clone(self, repo, name):
        target = ROOT / "work" / name
        return git("clone", f"{self.session}/{repo}.git", str(target), check=False), target

    def test_01_admin_needs_its_token(self):
        self.assertEqual(self.admin_call("GET", "/v1/limits", token="wrong")[0], 401)

    def test_02_link_checks_the_upstream(self):
        self.assertEqual(self.admin_call("PUT", "/v1/links/teste/org/missing", {"mode": "read"})[0], 422)
        self.assertEqual(self.admin_call("PUT", "/v1/links/teste/org/app", {"mode": "read_write"})[0], 200)
        self.assertEqual(self.admin_call("PUT", "/v1/links/teste/org/ro", {"mode": "read"})[0], 200)
        self.assertEqual(self.admin_call("GET", "/v1/links/teste"),
                         (200, {"org/app": "read_write", "org/ro": "read"}))

    def test_03_clone_and_push_reach_the_upstream(self):
        self.drain()
        cloned, work = self.clone("org/app", "app")
        self.assertEqual(cloned.returncode, 0, cloned.stderr)
        self.assertEqual((work / "README.md").read_text(), "hello\n")
        self.assertEqual(self.next_record()["method"], "fetch")
        (work / "analysis.py").write_text("print('ok')\n")
        git("add", ".", cwd=work)
        git("commit", "--quiet", "-m", "analysis", cwd=work)
        pushed = git("push", "origin", "HEAD:main", cwd=work, check=False)
        self.assertEqual(pushed.returncode, 0, pushed.stderr)
        upstream_head = git("rev-parse", "main", cwd=Upstream.root / "org/app.git").stdout
        self.assertEqual(upstream_head, git("rev-parse", "HEAD", cwd=work).stdout)
        record = self.next_record()
        self.assertEqual((record["method"], record["decision"], record["files"], record["commits"],
                          record["job_id"], record["destination"]),
                         ("push", "allowed", 1, 1, 7, "github.com/org/app"))
        self.assertNotIn("analysis.py", json.dumps(record))

    def test_04_data_file_is_refused_and_goes_nowhere(self):
        _, work = self.clone("org/app", "app-data")
        (work / "vendas.csv").write_text("a,b\n1,2\n")
        git("add", ".", cwd=work)
        git("commit", "--quiet", "-m", "data", cwd=work)
        before = git("rev-parse", "main", cwd=Upstream.root / "org/app.git").stdout
        self.drain()
        pushed = git("push", "origin", "HEAD:main", cwd=work, check=False)
        self.assertNotEqual(pushed.returncode, 0)
        self.assertIn("data extension", pushed.stderr)
        self.assertEqual(git("rev-parse", "main", cwd=Upstream.root / "org/app.git").stdout, before)
        mirror = ROOT / "state" / "mirrors" / "teste" / "org" / "app.git"
        self.assertEqual(git("rev-parse", "main", cwd=mirror).stdout, before)
        push = self.next_record()
        self.assertEqual((push["method"], push["decision"], push["block_reason"], push["files"]),
                         ("push", "blocked", "data file", 1))
        self.assertNotIn("vendas", json.dumps(push))

    def test_05_big_file_is_refused(self):
        _, work = self.clone("org/app", "app-big")
        (work / "model.bin").write_bytes(os.urandom(3 * 1024 * 1024))
        git("add", ".", cwd=work)
        git("commit", "--quiet", "-m", "big", cwd=work)
        pushed = git("push", "origin", "HEAD:main", cwd=work, check=False)
        self.assertNotEqual(pushed.returncode, 0)
        self.assertIn("above", pushed.stderr)

    def test_06_read_only_and_unlinked(self):
        cloned, work = self.clone("org/ro", "ro")
        self.assertEqual(cloned.returncode, 0, cloned.stderr)
        (work / "x.py").write_text("x = 1\n")
        git("add", ".", cwd=work)
        git("commit", "--quiet", "-m", "x", cwd=work)
        pushed = git("push", "origin", "HEAD:main", cwd=work, check=False)
        self.assertNotEqual(pushed.returncode, 0)
        self.assertIn("read-only", pushed.stderr)
        cloned, _ = self.clone("org/other", "other")
        self.assertNotEqual(cloned.returncode, 0)
        self.assertIn("not linked", cloned.stderr)

    def test_07_another_project_and_bad_tokens_get_nothing(self):
        port = self.git_server.server_port
        for url in (f"http://job8:{'b' * 48}@127.0.0.1:{port}/github.com/org/app.git",
                    f"http://job7:{'c' * 48}@127.0.0.1:{port}/github.com/org/app.git",
                    f"http://127.0.0.1:{port}/github.com/org/app.git"):
            result = subprocess.run(["git", "ls-remote", url], capture_output=True, text=True,
                                    env={**os.environ, "GIT_TERMINAL_PROMPT": "0"})
            self.assertNotEqual(result.returncode, 0, url)

    def test_08_limits_and_unlink(self):
        status, limits = self.admin_call("PUT", "/v1/limits", {"blocked_extensions": [".CSV", ".rds"]})
        self.assertEqual((status, limits["blocked_extensions"]), (200, [".csv", ".rds"]))
        self.assertEqual(self.admin_call("PUT", "/v1/limits", {"max_file_bytes": -1})[0], 422)
        self.assertEqual(self.admin_call("DELETE", "/v1/links/teste/org/ro")[0], 204)
        self.assertFalse((ROOT / "state" / "mirrors" / "teste" / "org" / "ro.git").exists())
        self.assertEqual(self.admin_call("DELETE", "/v1/links/teste/org/ro")[0], 404)


class GitHubAppTest(unittest.TestCase):
    def test_installation_token_from_a_signed_jwt(self):
        key = ROOT / "app.pem"
        subprocess.run(["openssl", "genrsa", "-out", key, "2048"], capture_output=True, check=True)
        public = subprocess.run(["openssl", "rsa", "-in", key, "-pubout"], capture_output=True, check=True).stdout
        (ROOT / "app.pub").write_bytes(public)
        calls = []

        class Api(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def _reply(self, payload):
                body = json.dumps(payload).encode()
                self.send_response(200 if self.command == "GET" else 201)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):
                calls.append((self.command, self.path, self.headers["Authorization"]))
                self._reply({"id": 99})

            def do_POST(self):
                calls.append((self.command, self.path, self.headers["Authorization"]))
                self._reply({"token": "ghs_installation", "expires_at": "2999-01-01T00:00:00Z"})

        api = start(Api)
        app = upstream.GitHubApp("https://github.com", f"http://127.0.0.1:{api.server_port}", "123", key)
        env = app.git_env("org/app")
        app.git_env("org/app2")  # same owner: cached, no new calls
        self.assertEqual(len(calls), 2)
        self.assertEqual(calls[1][1], "/app/installations/99/access_tokens")
        jwt = calls[0][2].removeprefix("Bearer ")
        header, claims, signature = jwt.split(".")
        self.assertEqual(json.loads(base64.urlsafe_b64decode(claims + "==="))["iss"], "123")
        (ROOT / "jwt.sig").write_bytes(base64.urlsafe_b64decode(signature + "==="))
        verified = subprocess.run(["openssl", "dgst", "-sha256", "-verify", ROOT / "app.pub",
                                   "-signature", ROOT / "jwt.sig"], input=f"{header}.{claims}".encode(),
                                  capture_output=True)
        self.assertEqual(verified.returncode, 0, verified.stdout)
        expected = base64.b64encode(b"x-access-token:ghs_installation").decode()
        self.assertEqual(env["GIT_CONFIG_VALUE_0"], f"Authorization: Basic {expected}")
        api.shutdown()
        api.server_close()


if __name__ == "__main__":
    unittest.main()
