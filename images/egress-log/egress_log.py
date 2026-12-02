"""Collects the egress layer's records and posts them to the scripts-api in signed batches.

pkg-proxy (nginx, syslog), egress-proxy (Squid, through log-forward.pl) and git-gateway send
one datagram per request to Unix sockets in SOCKET_DIR. Each becomes an event of POST /internal/egress/events:
domain, method, bytes and decision, never a path. A batch the API does not take stays queued
and is sent again; the queue is bounded, and what falls off it is counted in the log.

Environment: EGRESS_EVENTS_URL (empty: records are read and dropped), SOCKET_DIR,
INTERNAL_HMAC_KEY_FILE.
"""

import hashlib
import hmac
import json
import os
import re
import select
import socket
import sys
import threading
import urllib.request
from collections import deque
from datetime import datetime, timezone
from pathlib import Path

BATCH = 500
FLUSH_SECONDS = 5
QUEUE_MAX = 20000
# The image's egress-log user, owner of the sockets' folder.
UID = 994

_DOMAIN = re.compile(r"^[A-Za-z0-9._:\[\]-]{1,253}$")
_METHOD = re.compile(r"^[A-Z]{1,16}$")


def log(*parts):
    print("egress-log:", *parts, file=sys.stderr, flush=True)


def _at(epoch):
    return datetime.fromtimestamp(float(epoch), timezone.utc).isoformat(timespec="milliseconds")


def _event(at, job_id, source, destination, method, bytes_out, bytes_in, blocked_by,
           files=None, commits=None):
    return {
        "at": _at(at),
        "job_id": job_id,
        "source": source,
        "destination": destination,
        "method": method,
        "bytes_out": int(bytes_out),
        "bytes_in": int(bytes_in),
        "files": files,
        "commits": commits,
        "decision": "blocked" if blocked_by else "allowed",
        "block_reason": blocked_by,
    }


def parse_pkg(line):
    """nginx syslog: '<pri>date pkg: <msec> <method> <destination> <status> <in> <sent>'."""
    _, sep, record = line.partition(" pkg: ")
    fields = record.split()
    if not sep or len(fields) != 6:
        return None
    at, method, destination, status, bytes_out, bytes_in = fields
    if not (_METHOD.match(method) and _DOMAIN.match(destination) and status.isdigit()):
        return None
    # pkg-proxy answers anything but GET and HEAD with 405: an attempt to publish.
    blocked = "method" if status == "405" else None
    # Sessions are not told apart here: they all reach pacotes from the node's address.
    return _event(at, None, "pkg", destination, method, bytes_out, bytes_in, blocked)


def parse_proxy(line):
    """Squid: '<epoch.ms> <user> <method> <domain> <status> <in> <out> <squid status>'."""
    fields = line.split()
    if len(fields) != 8:
        return None
    at, user, method, destination, status, bytes_out, bytes_in, squid_status = fields
    if not (_METHOD.match(method) and _DOMAIN.match(destination)):
        return None
    if status == "407":
        # Without a user, the challenge a client gets before it sends its job's credentials;
        # with one, credentials the proxy refused, so the job they name is not trusted.
        if user == "-":
            return None
        return _event(at, None, "proxy", destination, method, bytes_out, bytes_in, "auth")
    match = re.fullmatch(r"job(\d+)", user)
    blocked = "denied" if squid_status.startswith("TCP_DENIED") or status == "403" else None
    return _event(at, int(match.group(1)) if match else None, "proxy", destination, method,
                  bytes_out, bytes_in, blocked)


_REPO = re.compile(r"^github\.com/[A-Za-z0-9][A-Za-z0-9._-]{0,99}/[A-Za-z0-9][A-Za-z0-9._-]{0,99}$")
_GIT_REASONS = {None, "not linked", "read only", "upstream", "data file", "file size", "push size",
                "rejected"}


_INVALID = object()


def _count(value):
    if value is None or (isinstance(value, int) and not isinstance(value, bool) and value >= 0):
        return value
    return _INVALID


def parse_git(line):
    """git-gateway: one JSON record per fetch, push or refusal (counts, never file names)."""
    try:
        record = json.loads(line)
        at = datetime.fromisoformat(record["at"]).timestamp()
    except (ValueError, KeyError, TypeError):
        return None
    if not (isinstance(record.get("destination"), str) and _REPO.match(record["destination"])
            and record.get("method") in ("fetch", "push")
            and record.get("decision") in ("allowed", "blocked")
            and record.get("block_reason") in _GIT_REASONS
            and (record["decision"] == "blocked") == (record["block_reason"] is not None)):
        return None
    job_id = record.get("job_id")
    counts = [_count(record.get(k)) for k in ("bytes_out", "bytes_in", "files", "commits")]
    if not (job_id is None or isinstance(job_id, int)) or any(c is _INVALID for c in counts):
        return None
    return _event(at, job_id, "git", record["destination"], record["method"], counts[0] or 0,
                  counts[1] or 0, record["block_reason"], files=counts[2], commits=counts[3])


PARSERS = {"pkg.sock": parse_pkg, "proxy.sock": parse_proxy, "git.sock": parse_git}


def sign(key, body):
    return "sha256=" + hmac.new(key, body, hashlib.sha256).hexdigest()


class Shipper:
    def __init__(self, url, key):
        self.url = url
        self.key = key
        self.queue = deque()
        self.lock = threading.Lock()
        self.dropped = 0

    def add(self, event):
        with self.lock:
            if len(self.queue) >= QUEUE_MAX:
                self.queue.popleft()
                self.dropped += 1
            self.queue.append(event)

    def post(self, events):
        body = json.dumps({"events": events}, separators=(",", ":")).encode()
        request = urllib.request.Request(self.url, data=body, method="POST", headers={
            "Content-Type": "application/json",
            "X-Internal-Signature": sign(self.key, body),
        })
        with urllib.request.urlopen(request, timeout=10) as response:
            return 200 <= response.status < 300

    def flush(self):
        """Sends what is queued, a batch at a time; stops at the first batch not taken."""
        while True:
            with self.lock:
                events = [self.queue.popleft() for _ in range(min(BATCH, len(self.queue)))]
                dropped, self.dropped = self.dropped, 0
            if dropped:
                log(f"{dropped} records dropped: the queue was full")
            if not events:
                return True
            try:
                ok = self.post(events)
            except OSError as error:
                ok = False
                log(f"batch not sent, kept for the next round: {error}")
            if not ok:
                with self.lock:
                    self.queue.extendleft(reversed(events))
                    while len(self.queue) > QUEUE_MAX:
                        self.queue.pop()
                        self.dropped += 1
                return False

    def run(self, stop):
        while not stop.wait(FLUSH_SECONDS):
            self.flush()


def open_sockets(directory):
    sockets = {}
    for name in PARSERS:
        path = Path(directory, name)
        path.unlink(missing_ok=True)
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
        sock.bind(str(path))
        # nginx's workers and Squid's log daemon run as their own users.
        path.chmod(0o666)
        sockets[sock] = PARSERS[name]
    return sockets


def receive(sockets, handle, stop):
    while not stop.is_set():
        ready, _, _ = select.select(list(sockets), [], [], 1)
        for sock in ready:
            data = sock.recv(65536)
            for line in data.decode("utf-8", "replace").splitlines():
                event = sockets[sock](line.strip())
                if event:
                    handle(event)


def drop_privileges():
    # Compose bind-mounts each secret with the host file's owner and mode (root, 0400 on the VM),
    # so the key is read as root; nothing after that needs root.
    if os.getuid() == 0:
        os.setgroups([])
        os.setgid(UID)
        os.setuid(UID)


def main():
    url = os.environ.get("EGRESS_EVENTS_URL", "")
    directory = os.environ.get("SOCKET_DIR", "/run/egress-log")
    key = None
    if url:
        key_file = os.environ.get("INTERNAL_HMAC_KEY_FILE", "/run/secrets/internal_hmac_key")
        key = bytes.fromhex(Path(key_file).read_text().strip())
    drop_privileges()
    sockets = open_sockets(directory)
    stop = threading.Event()
    if url:
        shipper = Shipper(url, key)
        threading.Thread(target=shipper.run, args=(stop,), daemon=True).start()
        handle = shipper.add
        log(f"listening in {directory}, sending to {url}")
    else:
        handle = lambda event: None  # noqa: E731
        log(f"listening in {directory}; no EGRESS_EVENTS_URL, records are dropped")
    receive(sockets, handle, stop)


if __name__ == "__main__":
    main()
