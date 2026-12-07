"""Tests of the storage-gateway, run as root inside its image by smoke.sh: real people and groups
(useradd), real setpriv, real permissions, and the projects on a real XFS with prjquota
(GW_TEST_ROOT, mounted by smoke.sh), as on the VM's data disk."""

import contextlib
import hashlib
import http.client
import io
import json
import os
import socket
import subprocess
import tempfile
import threading
import unittest
import uuid
from pathlib import Path

if not os.environ.get("GW_TEST_ROOT"):
    raise SystemExit("GW_TEST_ROOT (an XFS mounted with prjquota) is required: run smoke.sh")
ROOT = Path(tempfile.mkdtemp(prefix="gw-", dir=os.environ["GW_TEST_ROOT"]))
os.environ["PROJECT_QUOTAS"] = "on"
os.environ["PROJECTS_ROOT"] = str(ROOT / "projects")
os.environ["SOCKET_PATH"] = str(ROOT / "gw.sock")
os.environ["MOUNT_ROOT"] = str(ROOT / "mnt")

import gateway  # noqa: E402


def sh(*args):
    subprocess.run(args, check=True, capture_output=True)


def setup_accounts():
    for name, uid in (("ana", 10001), ("bia", 10002), ("caio", 10003)):
        sh("groupadd", "-g", str(uid), name)
        sh("useradd", "-u", str(uid), "-g", str(uid), "-M", name)
    sh("groupadd", "-g", "20001", "exec-proj-painel")
    sh("groupadd", "-g", "20002", "exec-proj-outro")
    sh("groupadd", "-g", "20003", "exec-proj-cifra")
    sh("groupadd", "-g", "20004", "exec-proj-cota")
    sh("usermod", "-aG", "exec-proj-cifra", "ana")
    sh("usermod", "-aG", "exec-proj-cota", "ana")
    sh("usermod", "-aG", "exec-proj-painel", "ana")
    sh("usermod", "-aG", "exec-proj-painel", "bia")
    sh("usermod", "-aG", "exec-proj-outro", "caio")
    # On the VM, /srv/exec/projects lets everyone through (0755) and each project folder decides.
    os.chmod(ROOT, 0o755)
    projects = ROOT / "projects"
    projects.mkdir()
    os.chmod(projects, 0o755)
    for slug, gid in (("painel", 20001), ("outro", 20002)):
        folder = projects / slug
        folder.mkdir()
        # Mode before group: without CAP_FSETID (Compose's set) the other order drops setgid.
        os.chmod(folder, 0o2770)
        os.chown(folder, 0, gid)
    # A folder whose group is not a project's: never reachable, even named like one.
    stray = projects / "estranho"
    stray.mkdir()
    os.chmod(stray, 0o2777)


class UnixHTTP(http.client.HTTPConnection):
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.connect(os.environ["SOCKET_PATH"])


def call(op, payload=None, body=None, query=None, key=None):
    connection = UnixHTTP("gateway")
    headers = {"X-Project-Key": key} if key else {}
    if body is not None:
        connection.request("POST", f"/v1/{op}?{query}", body=body, headers=headers)
    else:
        connection.request("POST", f"/v1/{op}", body=json.dumps(payload or {}), headers=headers)
    response = connection.getresponse()
    try:
        return response.status, json.loads(response.read())
    finally:
        connection.close()


def as_(person, op, **fields):
    return call(op, {"project": "painel", "person": person, **fields})


LOGS = io.StringIO()
_REDIRECT = contextlib.redirect_stderr(LOGS)
_SERVER = None


def setUpModule():  # noqa: N802  (unittest's name)
    global _SERVER
    setup_accounts()
    _REDIRECT.__enter__()
    _SERVER = gateway.Server(os.environ["SOCKET_PATH"], gateway.Handler)
    threading.Thread(target=_SERVER.serve_forever, daemon=True).start()


def tearDownModule():  # noqa: N802
    _SERVER.shutdown()
    _REDIRECT.__exit__(None, None, None)


class GatewayTest(unittest.TestCase):
    logs = LOGS

    def upload(self, person, dest, data):
        upload_id = str(uuid.uuid4())
        self.assertEqual(as_(person, "upload_open", upload_id=upload_id)[0], 200)
        half = len(data) // 2
        for offset, part in ((0, data[:half]), (half, data[half:])):
            status, reply = call("upload_append", body=part,
                                 query=f"project=painel&person={person}&upload_id={upload_id}&offset={offset}")
            self.assertEqual(status, 200, reply)
        return as_(person, "upload_commit", upload_id=upload_id, dest=dest, length=len(data),
                   sha256=hashlib.sha256(data).hexdigest())

    def test_01_members_organize_files_as_themselves(self):
        self.assertEqual(as_("ana", "mkdir", path="dados")[0], 200)
        status, reply = self.upload("ana", "dados/vendas.csv", b"a,b\n1,2\n" * 1000)
        self.assertEqual(status, 200, reply)
        info = os.stat(ROOT / "projects/painel/dados/vendas.csv")
        self.assertEqual((info.st_uid, info.st_gid, info.st_mode & 0o777), (10001, 20001, 0o660))
        self.assertEqual(os.stat(ROOT / "projects/painel/dados").st_mode & 0o7777, 0o2770)
        status, listing = as_("bia", "list", path="dados")
        self.assertEqual([(e["name"], e["type"], e["uid"]) for e in listing["entries"]], [("vendas.csv", "file", 10001)])
        self.assertEqual(as_("bia", "rename", path="dados/vendas.csv", new_name="vendas-2026.csv")[0], 200)
        self.assertEqual(as_("bia", "mkdir", path="brutos")[0], 200)
        self.assertEqual(as_("bia", "move", paths=["dados/vendas-2026.csv"], to="brutos")[1], {"ok": True, "moved": 1})
        self.assertGreater(as_("ana", "usage")[1]["bytes"], 0)
        self.assertEqual(as_("ana", "delete", paths=["brutos"])[1], {"ok": True, "deleted": 1})
        self.assertFalse((ROOT / "projects/painel/brutos").exists())

    def test_02_uploads_check_offset_size_and_sum_and_never_overwrite(self):
        upload_id = str(uuid.uuid4())
        as_("ana", "upload_open", upload_id=upload_id)
        status, reply = call("upload_append", body=b"abc",
                             query=f"project=painel&person=ana&upload_id={upload_id}&offset=5")
        self.assertEqual((status, reply["error"]), (409, "offset_mismatch"))
        call("upload_append", body=b"abc", query=f"project=painel&person=ana&upload_id={upload_id}&offset=0")
        bad_sum = as_("ana", "upload_commit", upload_id=upload_id, dest="x.txt", length=3, sha256="0" * 64)
        self.assertEqual(bad_sum[1]["error"], "checksum_mismatch")
        self.assertEqual(self.upload("ana", "same.txt", b"one")[0], 200)
        status, reply = self.upload("ana", "same.txt", b"two")
        self.assertEqual((status, reply["error"]), (409, "exists"))
        self.assertEqual((ROOT / "projects/painel/same.txt").read_bytes(), b"one")
        self.assertEqual(as_("ana", "upload_abort", upload_id=upload_id)[0], 200)
        names = [e["name"] for e in as_("ana", "list", path="")[1]["entries"]]
        self.assertNotIn(".uploads", names)

    def test_02b_the_destination_is_kept_in_the_project_not_by_the_caller(self):
        upload_id = str(uuid.uuid4())
        status, reply = as_("ana", "upload_open", upload_id=upload_id, dest="tus.bin", length=6)
        self.assertEqual(status, 200, reply)
        self.assertEqual(as_("ana", "upload_open", upload_id=str(uuid.uuid4()), dest="same.txt", length=1)[1]["error"],
                         "exists")
        call("upload_append", body=b"abc", query=f"project=painel&person=ana&upload_id={upload_id}&offset=0")
        self.assertEqual(as_("ana", "upload_status", upload_id=upload_id)[1], {"ok": True, "offset": 3, "length": 6})
        call("upload_append", body=b"def", query=f"project=painel&person=ana&upload_id={upload_id}&offset=3")
        status, reply = as_("ana", "upload_commit", upload_id=upload_id)
        self.assertEqual((status, reply["size"], reply["sha256"]), (200, 6, hashlib.sha256(b"abcdef").hexdigest()))
        self.assertEqual((ROOT / "projects/painel/tus.bin").read_bytes(), b"abcdef")
        left = os.listdir(ROOT / "projects/painel/.uploads")
        self.assertNotIn(upload_id, left)
        self.assertNotIn(f"{upload_id}.meta", left)

    def test_03_outsiders_and_other_projects_are_refused(self):
        self.assertEqual(as_("caio", "list", path="")[0], 403)
        self.assertEqual(call("list", {"project": "outro", "person": "ana", "path": ""})[0], 403)
        self.assertEqual(call("list", {"project": "nada", "person": "ana", "path": ""})[0], 403)
        self.assertEqual(call("list", {"project": "estranho", "person": "ana", "path": ""})[0], 403)
        self.assertEqual(call("list", {"project": "painel", "person": "ninguem", "path": ""})[0], 403)

    def test_04_paths_stay_inside_the_project(self):
        for path in ("../outro", "/etc", "//etc", "a/../../outro", "dados/./x", "a//b", "a\x00b", ".uploads/x",
                     "x" * 300):
            status, reply = as_("ana", "mkdir", path=path)
            self.assertEqual((status, reply.get("error")), (422, "invalid_path"), path)
        self.assertFalse((ROOT / "projects/painel/etc").exists())

    def test_05_symlinks_made_in_a_session_are_never_followed(self):
        project = ROOT / "projects/painel"
        os.symlink(ROOT / "projects/outro", project / "atalho")
        os.symlink("/etc", project / "etc")
        self.assertEqual(as_("ana", "list", path="atalho")[1]["error"], "not_found")
        self.assertEqual(as_("ana", "mkdir", path="etc/pwned")[1]["error"], "not_found")
        status, reply = self.upload("ana", "atalho/vazou.txt", b"x")
        self.assertEqual(reply["error"], "not_found")
        self.assertFalse((ROOT / "projects/outro/vazou.txt").exists())
        self.assertEqual(as_("ana", "delete", paths=["etc"])[0], 200)
        self.assertTrue(Path("/etc/passwd").exists())
        os.unlink(project / "atalho")

    def test_06_the_kernel_decides_what_a_person_may_touch(self):
        locked = ROOT / "projects/painel/so-root"
        locked.mkdir()
        os.chmod(locked, 0o700)
        status, reply = as_("ana", "mkdir", path="so-root/x")
        self.assertEqual((status, reply["error"]), (403, "forbidden"))
        self.assertFalse((locked / "x").exists())
        os.rmdir(locked)

    def test_07_there_is_no_read_and_logs_carry_no_names(self):
        self.assertEqual(call("read", {"project": "painel", "person": "ana", "path": "same.txt"})[0], 404)
        self.assertEqual(call("download", {"project": "painel", "person": "ana", "path": "same.txt"})[0], 404)
        # The gateway's own lines only (Python's warnings quote this file's source).
        logged = "\n".join(line for line in self.logs.getvalue().splitlines() if line.startswith('{"service"'))
        for name in ("vendas", "same.txt", "brutos", "atalho"):
            self.assertNotIn(name, logged)
        self.assertIn(gateway.path_hash("painel", "dados/vendas.csv"), logged)

    def test_08_destroy_needs_the_slug_twice_and_follows_no_link(self):
        project = ROOT / "projects/outro"
        (project / "keep-outside").mkdir()
        os.symlink("/etc", ROOT / "projects/painel/etc2")
        self.assertEqual(call("destroy", {"project": "painel"})[0], 422)
        self.assertEqual(call("destroy", {"project": "painel", "confirm": "painel"})[0], 200)
        self.assertEqual(list((ROOT / "projects/painel").iterdir()), [])
        self.assertTrue(Path("/etc/passwd").exists())
        self.assertTrue((project / "keep-outside").exists())

    def test_09_destroying_a_project_without_folder_is_not_found(self):
        self.assertEqual(call("destroy", {"project": "sumido", "confirm": "sumido"}), (404, {"ok": False, "error": "not_found"}))


KEY = "chave-do-projeto-cifra-0123456789abcdef"


class EncryptedProjectTest(unittest.TestCase):
    """Projects encrypted with gocryptfs (roadmap 4.2): opened only for each operation, with the
    key the scripts-api sends; never readable on disk."""

    def test_10_an_encrypted_project_from_creation_to_files(self):
        def cifra(op, key=KEY, **fields):
            return call(op, {"project": "cifra", "person": "ana", **fields}, key=key)

        self.assertEqual(call("create", {"project": "cifra", "quota_bytes": GIB}, key=KEY)[0], 200)
        self.assertEqual(call("create", {"project": "cifra", "quota_bytes": GIB}, key=KEY)[1]["error"], "exists")
        folder = ROOT / "projects/cifra"
        self.assertTrue((folder / "gocryptfs.conf").is_file())
        self.assertEqual((folder.stat().st_gid, folder.stat().st_mode & 0o7777), (20003, 0o2770))

        self.assertEqual(cifra("list", key=None, path="")[1]["error"], "key_required")
        self.assertEqual(cifra("list", key="errada", path="")[1]["error"], "bad_key")
        self.assertEqual(cifra("mkdir", path="contratos")[0], 200)
        upload_id = str(uuid.uuid4())
        cifra("upload_open", upload_id=upload_id, dest="contratos/acordo-secreto.txt", length=5)
        status, reply = call("upload_append", body=b"12345", key=KEY,
                             query=f"project=cifra&person=ana&upload_id={upload_id}&offset=0")
        self.assertEqual(status, 200, reply)
        self.assertEqual(cifra("upload_commit", upload_id=upload_id)[0], 200)
        listing = cifra("list", path="contratos")[1]["entries"]
        self.assertEqual([(e["name"], e["uid"]) for e in listing], [("acordo-secreto.txt", 10001)])

        on_disk = [str(p) for p in folder.rglob("*")]
        self.assertFalse(any("contratos" in p or "acordo" in p for p in on_disk), on_disk)
        self.assertFalse(any(b"12345" in p.read_bytes() for p in folder.rglob("*") if p.is_file()))
        self.assertGreater(cifra("usage", key=None)[1]["bytes"], 0)
        # Every operation unmounted what it opened.
        self.assertEqual(os.listdir(ROOT / "mnt"), [])
        self.assertNotIn(str(ROOT / "mnt"), Path("/proc/mounts").read_text())
        self.assertEqual(call("list", {"project": "cifra", "person": "bia", "path": ""}, key=KEY)[0], 403)
        self.assertEqual(call("destroy", {"project": "cifra", "confirm": "cifra"})[0], 200)


MIB = 1024 * 1024
GIB = 1024 * MIB


class QuotaTest(unittest.TestCase):
    """XFS project quotas (roadmap 4.4): what is written through gocryptfs, as in a session or an
    upload, stops at the project's limit."""

    def upload(self, name, data):
        upload_id = str(uuid.uuid4())
        status, reply = call("upload_open", {"project": "cota", "person": "ana", "upload_id": upload_id,
                                             "dest": name, "length": len(data)}, key=KEY)
        self.assertEqual(status, 200, reply)
        status, reply = call("upload_append", body=data, key=KEY,
                             query=f"project=cota&person=ana&upload_id={upload_id}&offset=0")
        if status != 200:
            call("upload_abort", {"project": "cota", "person": "ana", "upload_id": upload_id}, key=KEY)
            return status, reply
        return call("upload_commit", {"project": "cota", "person": "ana", "upload_id": upload_id}, key=KEY)

    def test_11_writes_stop_at_the_quota_and_the_admin_can_change_it(self):
        self.assertEqual(call("create", {"project": "cota"}, key=KEY)[1]["error"], "invalid_request")
        self.assertEqual(call("create", {"project": "cota", "quota_bytes": -1}, key=KEY)[1]["error"], "invalid_request")
        self.assertEqual(call("create", {"project": "cota", "quota_bytes": 8 * MIB}, key=KEY)[0], 200)
        status, reply = call("quota", {"project": "cota"})
        self.assertEqual((status, reply["limit"]), (200, 8 * MIB), reply)
        self.assertLess(reply["used"], MIB)

        self.assertEqual(self.upload("primeiro.bin", os.urandom(5 * MIB))[0], 200)
        status, reply = self.upload("segundo.bin", os.urandom(5 * MIB))
        self.assertEqual((status, reply["error"]), (507, "no_space"))
        used = call("quota", {"project": "cota"})[1]["used"]
        self.assertGreater(used, 5 * MIB)
        self.assertLessEqual(used, 8 * MIB)

        status, reply = call("quota", {"project": "cota", "quota_bytes": 32 * MIB})
        self.assertEqual((status, reply["limit"]), (200, 32 * MIB))
        self.assertEqual(self.upload("segundo.bin", os.urandom(5 * MIB))[0], 200)
        self.assertEqual(call("quota", {"project": "cota", "quota_bytes": 0})[1]["error"], "invalid_request")
        self.assertEqual(call("quota", {"project": "nada"})[1]["error"], "not_found")
        self.assertEqual(call("quota", {"project": "estranho"})[1]["error"], "not_found")
        self.assertEqual(call("destroy", {"project": "cota", "confirm": "cota"})[0], 200)


if __name__ == "__main__":
    unittest.main()
