"""storage-gateway (roadmap 4.1): the scripts-api's only way to a project's files.

HTTP over a Unix socket (SOCKET_PATH), which only the scripts-api's container mounts. Every
operation names the project and the person; the gateway checks, through NSS (sssd, the same
accounts the node has), that the person is in the project's group exec-proj-<slug> and that the
project folder belongs to that group, then runs the operation in a child process reduced to the
person with setpriv (ops.py): what they may touch is the kernel's decision, as in a session.
`destroy` (closing a project) is the one operation run as root, and needs the slug twice.
`create` and `quota` also run as root: the project's XFS quota (roadmap 4.4, quota.py).

There is no read: no operation returns a file's bytes. Logs carry the operation, project, uid,
size and the sha256 of each path ("<slug>/<path>"), never a name.

    POST /v1/<op>                       JSON {"project", "person", ...the operation's fields}
    POST /v1/upload_append?project=&person=&upload_id=&offset=    the bytes as the body
"""

import grp
import hashlib
import json
import os
import pwd
import re
import contextlib
import shutil
import socketserver
import subprocess
import sys
import tempfile
from http.server import BaseHTTPRequestHandler
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

# python3 -I (the image's entrypoint) leaves the script's own folder off sys.path; the folder is
# root's, in the image (CI, 2026-12-01: "No module named 'quota'").
sys.path.insert(0, str(Path(__file__).parent))
import quota  # noqa: E402

PROJECTS = Path(os.environ.get("PROJECTS_ROOT", "/srv/exec/projects"))
SOCKET_PATH = os.environ.get("SOCKET_PATH", "/run/storage-gateway/gw.sock")
OPS_SCRIPT = str(Path(__file__).with_name("ops.py"))
# Where encrypted projects are opened for one operation: the gateway's own tmpfs, never the
# socket's volume, which the scripts-api mounts too.
MOUNTS = Path(os.environ.get("MOUNT_ROOT", "/run/gw-mnt"))
CONF = "gocryptfs.conf"
GROUP_PREFIX = "exec-proj-"
MAX_JSON = 1024 * 1024
MAX_APPEND = 64 * 1024 * 1024
TIMEOUT = 600
# Off only where the projects folder is not XFS with prjquota (the queue test stack); in
# production a project without its quota would silently have no limit, so create refuses instead.
QUOTAS = os.environ.get("PROJECT_QUOTAS", "on") != "off"

_SLUG = re.compile(r"^[a-z0-9][a-z0-9-]{1,62}$")
_USER = re.compile(r"^[A-Za-z0-9._][A-Za-z0-9._-]{0,63}$")
PERSON_OPS = {"list", "mkdir", "rename", "move", "delete", "upload_open", "upload_status", "upload_append",
              "upload_commit", "upload_abort", "usage"}
STATUS = {"ok": 200, "not_found": 404, "forbidden": 403, "not_member": 403, "exists": 409,
          "offset_mismatch": 409, "invalid_path": 422, "invalid_request": 422, "invalid_upload": 422,
          "length_mismatch": 422, "checksum_mismatch": 422, "too_large": 413, "no_space": 507,
          "bad_key": 403, "key_required": 422, "quotas_off": 409, "io_error": 500}
# Operations that never need the plaintext: sizes and removal work on the ciphertext.
CIPHERTEXT_OPS = {"usage"}


def log(**fields) -> None:
    print(json.dumps({"service": "storage-gateway", **fields}), file=sys.stderr, flush=True)


def path_hash(slug: str, path: str) -> str:
    return hashlib.sha256(f"{slug}/{path}".encode()).hexdigest()


class Refused(Exception):
    def __init__(self, code: str) -> None:
        super().__init__(code)
        self.code = code


def member(slug: str, username: str) -> tuple[int, int, int]:
    """(uid, gid, the project's gid) of a member of the project, or Refused. Membership is the
    group's, through NSS; the folder must be the group's too, so a stray folder never becomes
    reachable."""
    if not _SLUG.match(slug or "") or not _USER.match(username or ""):
        raise Refused("invalid_request")
    try:
        person = pwd.getpwnam(username)
        group = grp.getgrnam(GROUP_PREFIX + slug)
    except KeyError:
        raise Refused("not_member") from None
    if username not in group.gr_mem and person.pw_gid != group.gr_gid:
        raise Refused("not_member")
    try:
        folder = os.lstat(PROJECTS / slug)
    except FileNotFoundError:
        raise Refused("not_found") from None
    if folder.st_gid != group.gr_gid or not os.path.isdir(PROJECTS / slug) or os.path.islink(PROJECTS / slug):
        raise Refused("not_found")
    return person.pw_uid, person.pw_gid, group.gr_gid


def encrypted(slug: str) -> bool:
    return (PROJECTS / slug / CONF).is_file()


@contextlib.contextmanager
def plaintext(slug: str, key: str | None):
    """The project opened with gocryptfs for one operation (plan, section 5: the key comes with
    the request from the scripts-api, which fetched it from OpenBao, and only lives in memory).
    -sharedstorage: a session of the project may have it open at the same time. An unencrypted
    folder (tests, stacks without OpenBao) is used as it is."""
    if not encrypted(slug):
        yield PROJECTS / slug
        return
    if not key:
        raise Refused("key_required")
    MOUNTS.mkdir(mode=0o711, parents=True, exist_ok=True)
    point = Path(tempfile.mkdtemp(dir=MOUNTS))
    point.chmod(0o711)
    try:
        opened = subprocess.run(
            ["gocryptfs", "-q", "-nosyslog", "-allow_other", "-sharedstorage", "-passfile", "/dev/stdin",
             str(PROJECTS / slug), str(point)],
            # Not captured: the mount stays as a daemon holding the pipes, and run() would wait on
            # them until its timeout (measured). The exit code says it all.
            input=key.encode(), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60, check=False,
        )
        if opened.returncode != 0:
            # 12: wrong password (gocryptfs' exit codes); anything else is the platform's.
            raise Refused("bad_key" if opened.returncode == 12 else "io_error")
        try:
            yield point
        finally:
            # umount, not fusermount3: with Compose's capabilities fusermount3 is refused even as
            # root (as in slurmd's Epilog, measured in the queue test), leaving plaintext mounted.
            for command in (["umount", str(point)], ["umount", "-l", str(point)]):
                if subprocess.run(command, capture_output=True, timeout=60, check=False).returncode == 0:
                    break
    finally:
        with contextlib.suppress(OSError):
            point.rmdir()


def create(slug: str, key: str, limit_bytes: int | None) -> None:
    """A new project: the folder of the group exec-proj-<slug>, under an XFS project quota whose id
    is the group's gid, encrypted with its key, its plaintext root closed to everyone but the
    group (2770). The quota is set before gocryptfs writes anything, so every file inherits it."""
    try:
        gid = grp.getgrnam(GROUP_PREFIX + slug).gr_gid
    except KeyError:
        raise Refused("not_member") from None
    folder = PROJECTS / slug
    try:
        folder.mkdir(mode=0o700)
    except FileExistsError:
        raise Refused("exists") from None
    try:
        # Order matters without CAP_FSETID (Compose): XFS clears setgid when the project id is set,
        # and so does a chmod 2770 by root once the folder belongs to a group root is not in; a
        # chown keeps a directory's setgid. So: project id, then the mode, then the group.
        if QUOTAS:
            try:
                quota.assign(str(folder), gid)
                quota.set_limit(str(folder), gid, limit_bytes)
            except OSError as error:
                log(op="create", project=slug, outcome="io_error", quota_errno=error.errno)
                raise Refused("io_error") from None
        folder.chmod(0o2770)
        os.chown(folder, 0, gid)
        made = subprocess.run(["gocryptfs", "-init", "-q", "-nosyslog", "-passfile", "/dev/stdin", str(folder)],
                              input=key.encode(), capture_output=True, timeout=60, check=False)
        if made.returncode != 0:
            raise Refused("io_error")
        # The plaintext root is this same folder seen through gocryptfs, so it is already 2770 of
        # the group; changing it through the mount would clear setgid again.
        for name in os.listdir(folder):
            os.chown(folder / name, 0, gid)
    except BaseException:
        shutil.rmtree(folder, ignore_errors=True)
        raise


def project_quota(slug: str, limit_bytes: int | None) -> dict:
    """Used bytes and limit of a project as XFS counts them; with `limit_bytes`, the new limit
    first (an admin changing the quota). Writes already past a lowered limit stay; new ones fail."""
    if not QUOTAS:
        raise Refused("quotas_off")
    folder = PROJECTS / slug
    try:
        info = os.lstat(folder)
        gid = grp.getgrnam(GROUP_PREFIX + slug).gr_gid
    except (FileNotFoundError, KeyError):
        raise Refused("not_found") from None
    if info.st_gid != gid or not os.path.isdir(folder) or os.path.islink(folder):
        raise Refused("not_found")
    try:
        if limit_bytes is not None:
            quota.set_limit(str(folder), gid, limit_bytes)
        return quota.usage(str(folder), gid)
    except OSError as error:
        log(op="quota", project=slug, outcome="io_error", quota_errno=error.errno)
        raise Refused("io_error") from None


def _limit(request: dict, required: bool) -> int | None:
    value = request.get("quota_bytes")
    if value is None and not required:
        return None
    if isinstance(value, bool) or not isinstance(value, int) or value <= 0:
        raise Refused("invalid_request")
    return value


def run(op: str, request: dict, as_person: tuple[int, int, int] | None, body: bytes = b"") -> dict:
    """Runs one operation in a child: as the person (setpriv), or as root for destroy."""
    command = [sys.executable, "-I", OPS_SCRIPT]
    if as_person is not None:
        uid, gid, project_gid = as_person
        # Only the project's group, just checked by member(); --init-groups read the person's
        # groups from sssd's memory cache, up to 5 min old, and refused a new project's member
        # (production, 2026-12-03). It also kept the person's other projects reachable here.
        command = ["setpriv", f"--reuid={uid}", f"--regid={gid}", f"--groups={project_gid}",
                   "--reset-env", "--no-new-privs", "--", *command]
    line = json.dumps({"op": op, **request}).encode() + b"\n"
    done = subprocess.run(command, input=line + body, capture_output=True, timeout=TIMEOUT, check=False)
    try:
        return json.loads(done.stdout)
    except ValueError:
        return {"ok": False, "error": "io_error"}


def _hashes(slug: str, request: dict) -> list[str]:
    paths = [request.get(k) for k in ("path", "dest", "to") if isinstance(request.get(k), str)]
    paths += [p for p in request.get("paths") or [] if isinstance(p, str)]
    return [path_hash(slug, p) for p in paths]


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args) -> None:
        pass

    def address_string(self) -> str:  # Unix sockets have no client address
        return "unix"

    def _reply(self, status: int, payload: dict) -> None:
        body = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self) -> None:
        url = urlsplit(self.path)
        op = url.path.removeprefix("/v1/")
        length = int(self.headers.get("Content-Length") or 0)
        slug = None
        try:
            if op == "upload_append":
                if length > MAX_APPEND:
                    raise Refused("too_large")
                query = {k: v[0] for k, v in parse_qs(url.query).items()}
                request = {"upload_id": query.get("upload_id"), "offset": int(query.get("offset", "-1"))}
                slug, username, body = query.get("project"), query.get("person"), self.rfile.read(length)
            else:
                if length > MAX_JSON:
                    raise Refused("too_large")
                request = json.loads(self.rfile.read(length) or b"{}")
                if not isinstance(request, dict):
                    raise Refused("invalid_request")
                slug, username, body = request.pop("project", None), request.pop("person", None), b""
            # The project's key, for encrypted projects; a header, so it is never in a body that
            # could be logged or echoed.
            key = self.headers.get("X-Project-Key")
            if op in PERSON_OPS:
                uid, gid, project_gid = member(slug, username)
                if op in CIPHERTEXT_OPS:
                    reply = run(op, {**request, "root": str(PROJECTS / slug)}, (uid, gid, project_gid), body)
                else:
                    with plaintext(slug, key) as root:
                        reply = run(op, {**request, "root": str(root)}, (uid, gid, project_gid), body)
            elif op == "create":
                if not _SLUG.match(slug or "") or not key:
                    raise Refused("invalid_request")
                uid = 0
                create(slug, key, _limit(request, required=QUOTAS))
                reply = {"ok": True}
            elif op == "quota":
                if not _SLUG.match(slug or ""):
                    raise Refused("invalid_request")
                uid = 0
                reply = {"ok": True, **project_quota(slug, _limit(request, required=False))}
            elif op == "destroy":
                if not _SLUG.match(slug or "") or request.get("confirm") != slug:
                    raise Refused("invalid_request")
                uid = 0
                reply = run(op, {"root": str(PROJECTS / slug)}, None)
            else:
                raise Refused("not_found")
        except Refused as refused:
            log(op=op, project=slug if _SLUG.match(str(slug or "")) else None, outcome=refused.code)
            return self._reply(STATUS[refused.code], {"ok": False, "error": refused.code})
        except (ValueError, TypeError):
            return self._reply(422, {"ok": False, "error": "invalid_request"})
        code = "ok" if reply.get("ok") else reply.get("error", "io_error")
        log(op=op, project=slug, uid=uid, outcome=code, bytes=len(body) or reply.get("size") or reply.get("bytes"),
            paths=_hashes(slug, request))
        self._reply(STATUS.get(code, 500), reply)


class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True


def main() -> None:
    Path(SOCKET_PATH).unlink(missing_ok=True)
    server = Server(SOCKET_PATH, Handler)
    # Only the scripts-api's container mounts the socket's folder.
    os.chmod(SOCKET_PATH, int(os.environ.get("SOCKET_MODE", "0666"), 8))
    log(event="listening", socket=SOCKET_PATH)
    server.serve_forever()


if __name__ == "__main__":
    main()
