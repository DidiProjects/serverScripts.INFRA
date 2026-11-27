"""git-gateway: Git for the sessions, only with the repositories linked to their project.

Sessions (compute_net, port 8082) speak Git's smart HTTP to http://git-gateway:8082/github.com/
<owner>/<repo>.git, as job<id> with their job's token (the node's Prolog writes it, with the
project, to the session_tokens volume). Each linked repository has a mirror per project; every
request first updates it from the upstream with the platform's credential, which the session never
sees, then git http-backend serves it. A push goes through pre_receive.py, which checks it and
sends it upstream before the mirror takes it.

The scripts-api (control_net, port 8083, bearer token) links and unlinks repositories and sets the
limits. Each fetch, push and refusal is a record for the egress layer (egress-log's git.sock):
repository, commits, files and bytes, never a file name.
"""

import base64
import hmac
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import threading
import time
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import upstream

STATE = Path(os.environ.get("GIT_GATEWAY_STATE", "/var/lib/git-gateway"))
TOKENS = Path(os.environ.get("SESSION_TOKENS", "/run/session-tokens"))
RECORDS = os.environ.get("EGRESS_LOG_SOCKET", "/run/egress-log/git.sock")
HOOKS = Path(__file__).with_name("hooks")
UID = 993
# Readers of /run/session-tokens (session-prolog.sh): proxy, 13, in the egress-proxy image.
TOKENS_GID = 13

DEFAULT_LIMITS = {
    "max_file_bytes": 2 * 1024 * 1024,
    "max_push_bytes": 10 * 1024 * 1024,
    "blocked_extensions": [".csv", ".tsv", ".xlsx", ".xls", ".parquet", ".feather", ".rds",
                           ".rdata", ".rda", ".sav", ".dta", ".sas7bdat", ".sqlite", ".db",
                           ".h5", ".hdf5", ".pkl", ".pickle", ".npy", ".npz", ".json.gz",
                           ".zip", ".7z", ".gz", ".tar"],
}

_NAME = r"[A-Za-z0-9][A-Za-z0-9._-]{0,99}"
_PROJECT = re.compile(r"^[a-z0-9][a-z0-9-]{0,62}$")
_GIT_PATH = re.compile(rf"^/github\.com/({_NAME})/({_NAME}?)(?:\.git)?"
                       r"/(info/refs|git-upload-pack|git-receive-pack)$")
_LINK_PATH = re.compile(rf"^/v1/links/([a-z0-9][a-z0-9-]{{0,62}})(?:/({_NAME})/({_NAME}))?$")


def log(*parts):
    print("git-gateway:", *parts, file=sys.stderr, flush=True)


class Store:
    """Links and limits, in one JSON file written whole (the API is the only writer)."""

    def __init__(self, path):
        self.path = path
        self.lock = threading.Lock()
        self.data = json.loads(path.read_text()) if path.exists() else {"links": {}, "limits": {}}

    def _save(self):
        temporary = self.path.with_suffix(".tmp")
        temporary.write_text(json.dumps(self.data, indent=1, sort_keys=True))
        temporary.replace(self.path)

    def mode(self, project, repo):
        return self.data["links"].get(project, {}).get(repo)

    def links(self, project):
        return dict(self.data["links"].get(project, {}))

    def link(self, project, repo, mode):
        with self.lock:
            self.data["links"].setdefault(project, {})[repo] = mode
            self._save()

    def unlink(self, project, repo):
        with self.lock:
            found = self.data["links"].get(project, {}).pop(repo, None) is not None
            if not self.data["links"].get(project, True):
                del self.data["links"][project]
            self._save()
            return found

    def limits(self):
        return {**DEFAULT_LIMITS, **self.data["limits"]}

    def set_limits(self, limits):
        with self.lock:
            self.data["limits"] = limits
            self._save()


def session_of(header):
    """(job id, project) for a valid 'Basic job<id>:<token>', else None."""
    if not header or not header.startswith("Basic "):
        return None
    try:
        user, _, password = base64.b64decode(header[6:]).decode().partition(":")
    except ValueError:
        return None
    match = re.fullmatch(r"job(\d{1,12})", user)
    if not match:
        return None
    try:
        token, project = (TOKENS / match.group(1)).read_text().split("\n")[:2]
    except (OSError, ValueError):
        return None
    if len(token) < 32 or not hmac.compare_digest(token, password) or not _PROJECT.match(project):
        return None
    return int(match.group(1)), project


def record(job_id, destination, method, decision, reason=None, bytes_out=0, bytes_in=0,
           files=None, commits=None):
    event = {
        "at": datetime.now(timezone.utc).isoformat(timespec="milliseconds"),
        "job_id": job_id, "source": "git", "destination": destination, "method": method,
        "bytes_out": bytes_out, "bytes_in": bytes_in, "files": files, "commits": commits,
        "decision": decision, "block_reason": reason,
    }
    log(f"{method} {destination} job={job_id} {decision}{' ' + reason if reason else ''}")
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as sock:
            sock.sendto(json.dumps(event).encode(), RECORDS)
    except OSError:
        pass  # egress-log down: the log line above stays


class Mirrors:
    def __init__(self, root, credential):
        self.root = root
        self.credential = credential
        self.locks = {}
        self.guard = threading.Lock()

    def path(self, project, repo):
        return self.root / project / f"{repo}.git"

    def _lock(self, path):
        with self.guard:
            return self.locks.setdefault(path, threading.Lock())

    def sync(self, project, repo):
        """Creates or updates the project's mirror from upstream; False if upstream failed."""
        path = self.path(project, repo)
        env = {**os.environ, **self.credential.git_env(repo)}
        with self._lock(path):
            if not (path / "HEAD").exists():
                path.parent.mkdir(parents=True, exist_ok=True)
                subprocess.run(["git", "init", "--quiet", "--bare", path], check=True)
                for key, value in (("http.receivepack", "true"), ("core.hooksPath", str(HOOKS)),
                                   ("receive.fsckObjects", "true"), ("gc.auto", "0")):
                    subprocess.run(["git", "-C", path, "config", key, value], check=True)
            fetched = subprocess.run(
                ["git", "-C", path, "fetch", "--quiet", "--prune", "--no-tags",
                 self.credential.url(repo), "+refs/heads/*:refs/heads/*", "+refs/tags/*:refs/tags/*"],
                env=env, capture_output=True, timeout=300)
            if fetched.returncode != 0:
                log(f"fetch of {repo} for {project} failed: {fetched.stderr.decode(errors='replace')[-300:]}")
                return False
            # The default branch, so clones check it out.
            head = subprocess.run(["git", "ls-remote", "--symref", self.credential.url(repo), "HEAD"],
                                  env=env, capture_output=True, text=True, timeout=60)
            symref = re.search(r"^ref: (refs/heads/\S+)\tHEAD$", head.stdout, re.M)
            if symref:
                subprocess.run(["git", "-C", path, "symbolic-ref", "HEAD", symref.group(1)], check=True)
            return True

    def reachable(self, repo):
        env = {**os.environ, **self.credential.git_env(repo)}
        return subprocess.run(["git", "ls-remote", "--heads", self.credential.url(repo)],
                              env=env, capture_output=True, timeout=60).returncode == 0

    def remove(self, project, repo):
        shutil.rmtree(self.path(project, repo), ignore_errors=True)


class GitHandler(BaseHTTPRequestHandler):
    """Git smart HTTP for the sessions."""

    protocol_version = "HTTP/1.1"
    store: Store
    mirrors: Mirrors

    def log_message(self, *args):
        pass

    def _deny(self, code, message, challenge=False):
        body = (message + "\n").encode()
        self.send_response(code)
        if challenge:
            self.send_header("WWW-Authenticate", 'Basic realm="git-gateway"')
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self._git()

    def do_POST(self):
        self._git()

    def _git(self):
        path, _, query = self.path.partition("?")
        match = _GIT_PATH.match(path)
        if not match or not match.group(2):
            return self._deny(404, "not a repository of this gateway")
        owner, name, action = match.groups()
        repo = f"{owner}/{name}"
        destination = f"github.com/{repo}"
        session = session_of(self.headers.get("Authorization"))
        if not session:
            return self._deny(401, "a session's credentials are required", challenge=True)
        job_id, project = session
        service = query.removeprefix("service=") if action == "info/refs" else action
        pushing = service == "git-receive-pack"
        method = "push" if pushing else "fetch"
        if service not in ("git-upload-pack", "git-receive-pack"):
            return self._deny(403, "only smart HTTP is served")
        mode = self.store.mode(project, repo)
        if mode is None:
            if action == "info/refs":
                record(job_id, destination, method, "blocked", "not linked")
            return self._deny(403, f"{destination} is not linked to this project")
        if pushing and mode != "read_write":
            if action == "info/refs":
                record(job_id, destination, method, "blocked", "read only")
            return self._deny(403, f"{destination} is linked read-only to this project")
        if action == "info/refs" and not self.mirrors.sync(project, repo):
            record(job_id, destination, method, "blocked", "upstream")
            return self._deny(502, f"{destination} could not be reached")
        self._backend(project, repo, job_id, destination, method, action, query)

    def _body(self):
        # Git sends packs above http.postBuffer (1 MiB) chunked, with no Content-Length.
        if "chunked" in self.headers.get("Transfer-Encoding", "").lower():
            parts = []
            while True:
                size = int(self.rfile.readline().split(b";")[0].strip(), 16)
                if size == 0:
                    while self.rfile.readline() not in (b"\r\n", b"\n", b""):
                        pass
                    return b"".join(parts)
                parts.append(self.rfile.read(size))
                self.rfile.readline()
        length = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(length) if length else b""

    def _backend(self, project, repo, job_id, destination, method, action, query):
        body = self._body()
        length = len(body)
        mirror = self.mirrors.path(project, repo)
        result = Path(STATE, "results", f"{threading.get_ident()}-{time.monotonic_ns()}.json")
        result.parent.mkdir(exist_ok=True)
        env = {
            **os.environ,
            **self.mirrors.credential.git_env(repo),
            "GIT_PROJECT_ROOT": str(mirror.parent),
            "PATH_INFO": f"/{mirror.name}/{action}",
            "QUERY_STRING": query,
            "REQUEST_METHOD": self.command,
            "CONTENT_TYPE": self.headers.get("Content-Type", ""),
            "CONTENT_LENGTH": str(length),
            "GIT_HTTP_EXPORT_ALL": "1",
            "REMOTE_USER": f"job{job_id}",
            "REMOTE_ADDR": self.client_address[0],
            # For pre_receive.py: where the push goes and how big it may be.
            "EXEC_UPSTREAM_URL": self.mirrors.credential.url(repo),
            "EXEC_LIMITS": json.dumps(self.store.limits()),
            "EXEC_PUSH_RESULT": str(result),
        }
        if self.headers.get("Content-Encoding"):
            env["HTTP_CONTENT_ENCODING"] = self.headers["Content-Encoding"]
        if self.headers.get("Git-Protocol"):
            env["GIT_PROTOCOL"] = self.headers["Git-Protocol"]
        backend = subprocess.run(["git", "http-backend"], input=body, env=env,
                                 capture_output=True, timeout=900)
        head, _, payload = backend.stdout.partition(b"\r\n\r\n")
        status = 200
        headers = []
        for line in head.decode(errors="replace").split("\r\n"):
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
        if action == "info/refs":
            return
        if method == "fetch":
            # Protocol v2 lists the refs in a POST of its own before fetching: one record per fetch.
            if b"command=ls-refs" not in body[:64]:
                record(job_id, destination, "fetch", "allowed", bytes_out=length, bytes_in=len(payload))
            return
        try:
            outcome = json.loads(result.read_text())
            result.unlink()
        except (OSError, ValueError):
            outcome = {"decision": "blocked", "reason": "rejected"}
        record(job_id, destination, "push", outcome["decision"], outcome.get("reason"),
               bytes_out=outcome.get("bytes", length), files=outcome.get("files"),
               commits=outcome.get("commits"))


class AdminHandler(BaseHTTPRequestHandler):
    """The scripts-api's side: links and limits."""

    protocol_version = "HTTP/1.1"
    store: Store
    mirrors: Mirrors
    token: str

    def log_message(self, *args):
        pass

    def _send(self, code, payload=None):
        body = b"" if payload is None else json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _authorized(self):
        given = self.headers.get("Authorization", "")
        if hmac.compare_digest(given.encode(), f"Bearer {self.token}".encode()):
            return True
        self._send(401, {"error": "unauthorized"})
        return False

    def _json(self):
        length = int(self.headers.get("Content-Length") or 0)
        try:
            return json.loads(self.rfile.read(length) or b"{}")
        except ValueError:
            return None

    def do_GET(self):
        if not self._authorized():
            return
        if self.path == "/v1/limits":
            return self._send(200, self.store.limits())
        match = _LINK_PATH.match(self.path)
        if match and not match.group(2):
            return self._send(200, self.store.links(match.group(1)))
        self._send(404, {"error": "not found"})

    def do_PUT(self):
        if not self._authorized():
            return
        body = self._json()
        if self.path == "/v1/limits":
            limits = {**DEFAULT_LIMITS, **(body or {})}
            valid = (isinstance(limits["max_file_bytes"], int) and limits["max_file_bytes"] > 0
                     and isinstance(limits["max_push_bytes"], int) and limits["max_push_bytes"] > 0
                     and isinstance(limits["blocked_extensions"], list)
                     and all(isinstance(e, str) and e.startswith(".") for e in limits["blocked_extensions"]))
            if not valid or set(limits) != set(DEFAULT_LIMITS):
                return self._send(422, {"error": "invalid limits"})
            limits["blocked_extensions"] = sorted({e.lower() for e in limits["blocked_extensions"]})
            self.store.set_limits(limits)
            return self._send(200, self.store.limits())
        match = _LINK_PATH.match(self.path)
        if not match or not match.group(2) or not body or body.get("mode") not in ("read", "read_write"):
            return self._send(422, {"error": "expected /v1/links/<project>/<owner>/<repo> and a mode"})
        project, repo = match.group(1), f"{match.group(2)}/{match.group(3)}"
        # The platform's credential must reach it: what the link promises the session.
        if not self.mirrors.reachable(repo):
            return self._send(422, {"error": "unreachable",
                                    "detail": "the platform's credential cannot reach this repository"})
        self.store.link(project, repo, body["mode"])
        self._send(200, {"project": project, "repo": repo, "mode": body["mode"]})

    def do_DELETE(self):
        if not self._authorized():
            return
        match = _LINK_PATH.match(self.path)
        if not match or not match.group(2):
            return self._send(404, {"error": "not found"})
        project, repo = match.group(1), f"{match.group(2)}/{match.group(3)}"
        if not self.store.unlink(project, repo):
            return self._send(404, {"error": "not linked"})
        self.mirrors.remove(project, repo)
        self._send(204)


def drop_privileges():
    # Compose bind-mounts secrets with the host file's root:0400: read them as root first. The
    # state folder is a host folder, made by root; group 13 reads the session tokens.
    if os.getuid() == 0:
        STATE.mkdir(parents=True, exist_ok=True)
        os.chown(STATE, UID, UID)
        os.setgroups([TOKENS_GID])
        os.setgid(UID)
        os.setuid(UID)


def serve(handler, port):
    server = ThreadingHTTPServer(("0.0.0.0", port), handler)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def main():
    token = Path(os.environ.get("GIT_GATEWAY_TOKEN_FILE", "/run/secrets/git_gateway_token")).read_text().strip()
    credential = upstream.from_environment()
    drop_privileges()
    STATE.mkdir(parents=True, exist_ok=True)
    store = Store(STATE / "state.json")
    mirrors = Mirrors(STATE / "mirrors", credential)
    for cls in (GitHandler, AdminHandler):
        cls.store, cls.mirrors = store, mirrors
    AdminHandler.token = token
    serve(GitHandler, int(os.environ.get("GIT_PORT", "8082")))
    serve(AdminHandler, int(os.environ.get("ADMIN_PORT", "8083")))
    log(f"serving sessions on 8082 and the API on 8083; upstream {credential.describe()}")
    threading.Event().wait()


if __name__ == "__main__":
    main()
