"""The file operations of the storage-gateway, run in a child process already reduced to the person
(setpriv --reuid --regid --groups=<project gid>): the kernel decides what they may touch.

Paths are relative to the project's root and walked one component at a time with O_NOFOLLOW, so a
symbolic link a member made in a session (ln -s / x) is never followed: every operation stays in
the project's tree. There is no operation that returns a file's bytes (CLAUDE.md).

Protocol: one JSON request line on stdin, then, for upload_append, the bytes to append; one JSON
reply on stdout: {"ok": true, ...} or {"ok": false, "error": "<code>"}. Never a stack trace,
never a path in an error: the caller logs codes, and paths may be secret.
"""

import contextlib
import errno
import hashlib
import json
import os
import shutil
import stat
import sys
import uuid

UPLOADS = ".uploads"
MAX_SEGMENT_BYTES = 255
MAX_DEPTH = 64
CHUNK = 1024 * 1024


class OpError(Exception):
    def __init__(self, code: str) -> None:
        super().__init__(code)
        self.code = code


def segments(path: str, allow_root: bool = False) -> list[str]:
    """A project-relative path as its components; refuses absolute paths, '..', '.', empty
    components, control characters, overlong names and the gateway's own folders."""
    if not isinstance(path, str):
        raise OpError("invalid_path")
    if path in ("", "/") and allow_root:
        return []
    if path.startswith("/"):
        raise OpError("invalid_path")
    parts = path.rstrip("/").split("/")
    if not parts or len(parts) > MAX_DEPTH:
        raise OpError("invalid_path")
    for part in parts:
        if part in ("", ".", "..") or len(part.encode()) > MAX_SEGMENT_BYTES:
            raise OpError("invalid_path")
        if any(ord(c) < 32 or ord(c) == 127 for c in part):
            raise OpError("invalid_path")
    if parts[0] == UPLOADS:
        raise OpError("invalid_path")
    return parts


def open_dir(root: str, parts: list[str]) -> int:
    """A descriptor of the directory `parts` inside `root`, never through a symlink."""
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
    fd = os.open(root, flags)
    try:
        for part in parts:
            try:
                child = os.open(part, flags, dir_fd=fd)
            except OSError as error:
                raise OpError("not_found" if error.errno in (errno.ENOENT, errno.ENOTDIR, errno.ELOOP)
                              else "forbidden") from None
            os.close(fd)
            fd = child
        return fd
    except BaseException:
        os.close(fd)
        raise


def parent_and_name(root: str, path: str) -> tuple[int, str]:
    parts = segments(path)
    return open_dir(root, parts[:-1]), parts[-1]


def _entry(fd: int, name: str) -> dict:
    info = os.stat(name, dir_fd=fd, follow_symlinks=False)
    kind = "dir" if stat.S_ISDIR(info.st_mode) else "file" if stat.S_ISREG(info.st_mode) else "other"
    return {"name": name, "type": kind, "size": info.st_size if kind == "file" else None,
            "mtime": int(info.st_mtime), "uid": info.st_uid}


def op_list(root: str, req: dict) -> dict:
    fd = open_dir(root, segments(req.get("path", ""), allow_root=True))
    try:
        entries = [_entry(fd, name) for name in sorted(os.listdir(fd))
                   if not (name == UPLOADS and req.get("path", "") in ("", "/"))]
    finally:
        os.close(fd)
    return {"entries": entries}


def op_mkdir(root: str, req: dict) -> dict:
    fd, name = parent_and_name(root, req["path"])
    try:
        os.mkdir(name, 0o2770, dir_fd=fd)
    except FileExistsError:
        raise OpError("exists") from None
    finally:
        os.close(fd)
    return {}


def op_rename(root: str, req: dict) -> dict:
    """Renames in place (same folder); `move` changes folders."""
    new_name = req["new_name"]
    if segments(new_name) != [new_name]:
        raise OpError("invalid_path")
    fd, name = parent_and_name(root, req["path"])
    try:
        _rename_noreplace(fd, name, fd, new_name)
    finally:
        os.close(fd)
    return {}


def op_move(root: str, req: dict) -> dict:
    target = open_dir(root, segments(req["to"], allow_root=True))
    moved = 0
    try:
        for path in req["paths"]:
            fd, name = parent_and_name(root, path)
            try:
                _rename_noreplace(fd, name, target, name)
                moved += 1
            finally:
                os.close(fd)
    finally:
        os.close(target)
    return {"moved": moved}


def _rename_noreplace(src_fd: int, src: str, dst_fd: int, dst: str) -> None:
    try:
        os.stat(dst, dir_fd=dst_fd, follow_symlinks=False)
        raise OpError("exists")
    except FileNotFoundError:
        pass
    try:
        os.rename(src, dst, src_dir_fd=src_fd, dst_dir_fd=dst_fd)
    except FileNotFoundError:
        raise OpError("not_found") from None
    except OSError as error:
        # EINVAL: a folder moved into itself.
        raise OpError("invalid_path" if error.errno == errno.EINVAL else "forbidden") from None


def op_delete(root: str, req: dict) -> dict:
    deleted = 0
    for path in req["paths"]:
        fd, name = parent_and_name(root, path)
        try:
            info = os.stat(name, dir_fd=fd, follow_symlinks=False)
            if stat.S_ISDIR(info.st_mode):
                # The descriptor-based rmtree never follows a symlink out of the tree.
                shutil.rmtree(name, dir_fd=fd)
            else:
                os.unlink(name, dir_fd=fd)
            deleted += 1
        except FileNotFoundError:
            raise OpError("not_found") from None
        finally:
            os.close(fd)
    return {"deleted": deleted}


def _uploads(root: str, create: bool) -> int:
    fd = open_dir(root, [])
    try:
        if create:
            try:
                os.mkdir(UPLOADS, 0o2770, dir_fd=fd)
            except FileExistsError:
                pass
        return os.open(UPLOADS, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=fd)
    except FileNotFoundError:
        raise OpError("not_found") from None
    finally:
        os.close(fd)


def _upload_id(req: dict) -> str:
    try:
        return str(uuid.UUID(req["upload_id"]))
    except (KeyError, ValueError):
        raise OpError("invalid_upload") from None


def _meta_name(upload_id: str) -> str:
    return f"{upload_id}.meta"


def op_upload_open(root: str, req: dict) -> dict:
    """Starts an upload. With `dest` and `length`, they are kept next to it in the project (the
    upload's .meta): the scripts-api holds no file names (tus gives the name only at creation),
    and the destination is checked now, so a taken name fails before any byte is sent."""
    upload_id = _upload_id(req)
    meta = None
    if "dest" in req:
        if not isinstance(req.get("length"), int) or req["length"] < 0:
            raise OpError("invalid_request")
        fd, name = parent_and_name(root, req["dest"])
        try:
            os.stat(name, dir_fd=fd, follow_symlinks=False)
            raise OpError("exists")
        except FileNotFoundError:
            pass
        finally:
            os.close(fd)
        meta = json.dumps({"dest": req["dest"], "length": req["length"]}).encode()
    fd = _uploads(root, create=True)
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC
    try:
        file = os.open(upload_id, flags, 0o660, dir_fd=fd)
        os.close(file)
        if meta is not None:
            file = os.open(_meta_name(upload_id), flags, 0o660, dir_fd=fd)
            try:
                os.write(file, meta)
            finally:
                os.close(file)
    except FileExistsError:
        raise OpError("exists") from None
    finally:
        os.close(fd)
    return {"offset": 0}


def _meta(uploads: int, upload_id: str) -> dict:
    try:
        file = os.open(_meta_name(upload_id), os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=uploads)
    except FileNotFoundError:
        return {}
    try:
        return json.loads(os.read(file, 65536))
    finally:
        os.close(file)


def op_upload_status(root: str, req: dict) -> dict:
    """How much of an upload has arrived (tus HEAD)."""
    upload_id = _upload_id(req)
    uploads = _uploads(root, create=False)
    try:
        size = os.stat(upload_id, dir_fd=uploads, follow_symlinks=False).st_size
        length = _meta(uploads, upload_id).get("length")
    except FileNotFoundError:
        raise OpError("not_found") from None
    finally:
        os.close(uploads)
    return {"offset": size, "length": length}


def op_upload_append(root: str, req: dict, data) -> dict:
    upload_id = _upload_id(req)
    fd = _uploads(root, create=False)
    try:
        file = os.open(upload_id, os.O_WRONLY | os.O_APPEND | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=fd)
    except FileNotFoundError:
        raise OpError("not_found") from None
    finally:
        os.close(fd)
    try:
        # tus: a part lands only at the offset the file already reached.
        if os.fstat(file).st_size != req["offset"]:
            raise OpError("offset_mismatch")
        while chunk := data.read(CHUNK):
            os.write(file, chunk)
        os.fsync(file)
        return {"offset": os.fstat(file).st_size}
    finally:
        os.close(file)


def op_upload_commit(root: str, req: dict) -> dict:
    """Moves a finished upload to its destination when its size (and the sha256, when given)
    match; never over an existing file. Destination and size come from the request or from what
    upload_open kept. Answers the size and the sha256 it computed."""
    upload_id = _upload_id(req)
    uploads = _uploads(root, create=False)
    meta = _meta(uploads, upload_id)
    req = {**meta, **{k: v for k, v in req.items() if k in ("dest", "length", "sha256")}}
    if "dest" not in req or "length" not in req:
        os.close(uploads)
        raise OpError("invalid_request")
    try:
        file = os.open(upload_id, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=uploads)
    except FileNotFoundError:
        os.close(uploads)
        raise OpError("not_found") from None
    try:
        digest = hashlib.sha256()
        size = 0
        while chunk := os.read(file, CHUNK):
            digest.update(chunk)
            size += len(chunk)
    finally:
        os.close(file)
    try:
        if size != req["length"]:
            raise OpError("length_mismatch")
        if req.get("sha256") is not None and digest.hexdigest() != req["sha256"]:
            raise OpError("checksum_mismatch")
        fd, name = parent_and_name(root, req["dest"])
        try:
            _rename_noreplace(uploads, upload_id, fd, name)
        finally:
            os.close(fd)
        with contextlib.suppress(FileNotFoundError):
            os.unlink(_meta_name(upload_id), dir_fd=uploads)
    finally:
        os.close(uploads)
    return {"size": size, "sha256": digest.hexdigest()}


def op_upload_abort(root: str, req: dict) -> dict:
    upload_id = _upload_id(req)
    fd = _uploads(root, create=False)
    try:
        for name in (upload_id, _meta_name(upload_id)):
            with contextlib.suppress(FileNotFoundError):
                os.unlink(name, dir_fd=fd)
    finally:
        os.close(fd)
    return {}


def op_usage(root: str, req: dict) -> dict:
    """Bytes used by the project, without following links (what the quota counts)."""
    total = 0
    for folder, dirs, files in os.walk(root, followlinks=False):
        for name in files:
            try:
                total += os.lstat(os.path.join(folder, name)).st_blocks * 512
            except OSError:
                pass
        dirs[:] = [d for d in dirs if not os.path.islink(os.path.join(folder, d))]
    return {"bytes": total}


def op_destroy(root: str, req: dict) -> dict:
    """Everything in the project, without listing it (closing a project). Run as root."""
    # No folder is nothing to destroy, which the scripts-api takes as done. As io_error it retried
    # every minute without end (project qa-tres, 2026-12-07).
    try:
        fd = open_dir(root, [])
    except FileNotFoundError:
        raise OpError("not_found") from None
    try:
        for name in os.listdir(fd):
            if os.path.isdir(os.path.join(root, name)) and not os.path.islink(os.path.join(root, name)):
                shutil.rmtree(name, dir_fd=fd)
            else:
                os.unlink(name, dir_fd=fd)
    finally:
        os.close(fd)
    return {}


OPS = {
    "list": op_list,
    "mkdir": op_mkdir,
    "rename": op_rename,
    "move": op_move,
    "delete": op_delete,
    "upload_open": op_upload_open,
    "upload_status": op_upload_status,
    "upload_commit": op_upload_commit,
    "upload_abort": op_upload_abort,
    "usage": op_usage,
    "destroy": op_destroy,
}


def main() -> None:
    stdin = sys.stdin.buffer
    req = json.loads(stdin.readline())
    root = req["root"]
    os.umask(0o007)
    try:
        if req["op"] == "upload_append":
            reply = op_upload_append(root, req, stdin)
        else:
            reply = OPS[req["op"]](root, req)
        reply = {"ok": True, **reply}
    except OpError as error:
        reply = {"ok": False, "error": error.code}
    except PermissionError:
        reply = {"ok": False, "error": "forbidden"}
    except (KeyError, TypeError, ValueError):
        reply = {"ok": False, "error": "invalid_request"}
    except OSError as error:
        reply = {"ok": False, "error": "no_space" if error.errno in (errno.ENOSPC, errno.EDQUOT) else "io_error"}
    sys.stdout.write(json.dumps(reply))


if __name__ == "__main__":
    main()
