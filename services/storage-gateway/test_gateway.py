"""Tests of the storage-gateway, run as root inside its image by smoke.sh: real people and groups
(useradd), real setpriv, real permissions."""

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

ROOT = Path(tempfile.mkdtemp(prefix="gw-"))
os.environ["PROJECTS_ROOT"] = str(ROOT / "projects")
os.environ["SOCKET_PATH"] = str(ROOT / "gw.sock")

import gateway  # noqa: E402


def sh(*args):
    subprocess.run(args, check=True, capture_output=True)


def setup_accounts():
    for name, uid in (("ana", 10001), ("bia", 10002), ("caio", 10003)):
        sh("groupadd", "-g", str(uid), name)
        sh("useradd", "-u", str(uid), "-g", str(uid), "-M", name)
    sh("groupadd", "-g", "20001", "exec-proj-painel")
    sh("groupadd", "-g", "20002", "exec-proj-outro")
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
        os.chown(folder, 0, gid)
        os.chmod(folder, 0o2770)
    # A folder whose group is not a project's: never reachable, even named like one.
    stray = projects / "estranho"
    stray.mkdir()
    os.chmod(stray, 0o2777)


class UnixHTTP(http.client.HTTPConnection):
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.connect(os.environ["SOCKET_PATH"])


def call(op, payload=None, body=None, query=None):
    connection = UnixHTTP("gateway")
    if body is not None:
        connection.request("POST", f"/v1/{op}?{query}", body=body)
    else:
        connection.request("POST", f"/v1/{op}", body=json.dumps(payload or {}))
    response = connection.getresponse()
    try:
        return response.status, json.loads(response.read())
    finally:
        connection.close()


def as_(person, op, **fields):
    return call(op, {"project": "painel", "person": person, **fields})


class GatewayTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        setup_accounts()
        cls.logs = io.StringIO()
        cls.redirect = contextlib.redirect_stderr(cls.logs)
        cls.redirect.__enter__()
        server = gateway.Server(os.environ["SOCKET_PATH"], gateway.Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        cls.server = server

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.redirect.__exit__(None, None, None)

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


if __name__ == "__main__":
    unittest.main()
