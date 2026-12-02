"""Unit tests of egress_log, run inside the image by smoke.sh (python -m unittest)."""

import hashlib
import hmac
import json
import socket
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer

import egress_log

KEY = bytes(range(32))


class ParseTest(unittest.TestCase):
    def test_pkg_download(self):
        event = egress_log.parse_pkg("<190>Nov 26 12:00:00 pkg: 1764158400.250 GET pypi.org 200 310 52000")
        self.assertEqual(event, {
            "at": "2025-11-26T12:00:00.250+00:00", "job_id": None, "source": "pkg",
            "destination": "pypi.org", "method": "GET", "bytes_out": 310, "bytes_in": 52000,
            "files": None, "commits": None, "decision": "allowed", "block_reason": None,
        })

    def test_pkg_publish_is_blocked(self):
        event = egress_log.parse_pkg("<190>Nov 26 12:00:00 pkg: 1764158400.000 PUT registry.npmjs.org 405 900 150")
        self.assertEqual((event["decision"], event["block_reason"]), ("blocked", "method"))

    def test_proxy_tunnel_of_a_job(self):
        event = egress_log.parse_proxy("1764158400.010 job42 CONNECT example.com 200 800 4100 TCP_TUNNEL")
        self.assertEqual((event["job_id"], event["destination"], event["bytes_out"], event["bytes_in"],
                          event["decision"]), (42, "example.com", 800, 4100, "allowed"))

    def test_proxy_denied(self):
        event = egress_log.parse_proxy("1764158400.010 job7 CONNECT example.com 403 300 0 TCP_DENIED")
        self.assertEqual((event["decision"], event["block_reason"]), ("blocked", "denied"))

    def test_proxy_auth_challenge_is_not_a_record(self):
        self.assertIsNone(egress_log.parse_proxy("1764158400.010 - CONNECT example.com 407 200 0 TCP_DENIED"))

    def test_proxy_refused_credentials_name_no_job(self):
        event = egress_log.parse_proxy("1764158400.010 job7 CONNECT example.com 407 200 0 TCP_DENIED")
        self.assertEqual((event["job_id"], event["decision"], event["block_reason"]), (None, "blocked", "auth"))

    def test_git_push(self):
        event = egress_log.parse_git(json.dumps({
            "at": "2025-11-26T12:00:00.000+00:00", "job_id": 5, "source": "git",
            "destination": "github.com/org/app", "method": "push", "bytes_out": 900, "bytes_in": 0,
            "files": 3, "commits": 2, "decision": "blocked", "block_reason": "data file"}))
        self.assertEqual((event["source"], event["job_id"], event["files"], event["commits"],
                          event["decision"], event["block_reason"]), ("git", 5, 3, 2, "blocked", "data file"))

    def test_git_records_outside_the_contract_are_dropped(self):
        good = {"at": "2025-11-26T12:00:00+00:00", "job_id": 5, "destination": "github.com/org/app",
                "method": "fetch", "bytes_out": 1, "bytes_in": 2, "files": None, "commits": None,
                "decision": "allowed", "block_reason": None}
        self.assertIsNotNone(egress_log.parse_git(json.dumps(good)))
        for bad in ({"destination": "github.com/org/app/data.csv"}, {"method": "delete"},
                    {"files": -1}, {"decision": "blocked"}, {"block_reason": "free text"}):
            self.assertIsNone(egress_log.parse_git(json.dumps({**good, **bad})), bad)
        self.assertIsNone(egress_log.parse_git("not json"))

    def test_garbage_is_ignored(self):
        self.assertIsNone(egress_log.parse_pkg("<190>Nov 26 12:00:00 pkg: GET"))
        self.assertIsNone(egress_log.parse_proxy("1 job1 CONNECT exa mple.com 200 1 1 TCP_TUNNEL"))
        self.assertIsNone(egress_log.parse_proxy("1 job1 get example.com/a?b 200 1 1 TCP_MISS x"))


class Api:
    """A scripts-api that checks the signature; refuses the first `fail` batches."""

    def __init__(self, fail=0):
        self.batches = []
        self.fail = fail
        api = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                body = self.rfile.read(int(self.headers["Content-Length"]))
                expected = "sha256=" + hmac.new(KEY, body, hashlib.sha256).hexdigest()
                assert hmac.compare_digest(expected, self.headers["X-Internal-Signature"])
                if api.fail:
                    api.fail -= 1
                    self.send_response(503)
                else:
                    api.batches.append(json.loads(body)["events"])
                    self.send_response(202)
                self.end_headers()

            def log_message(self, *args):
                pass

        self.server = HTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.server_port}/internal/egress/events"


class ShipperTest(unittest.TestCase):
    def test_batches_are_signed_and_kept_until_taken(self):
        api = Api(fail=1)
        shipper = egress_log.Shipper(api.url, KEY)
        for n in range(egress_log.BATCH + 3):
            shipper.add({"n": n})
        self.assertFalse(shipper.flush())
        self.assertEqual(len(shipper.queue), egress_log.BATCH + 3)
        self.assertTrue(shipper.flush())
        self.assertEqual([len(b) for b in api.batches], [egress_log.BATCH, 3])
        self.assertEqual(api.batches[0][0], {"n": 0})
        api.server.shutdown()
        api.server.server_close()

    def test_api_down_keeps_the_queue(self):
        shipper = egress_log.Shipper("http://127.0.0.1:9/internal/egress/events", KEY)
        shipper.add({"n": 1})
        self.assertFalse(shipper.flush())
        self.assertEqual(list(shipper.queue), [{"n": 1}])

    def test_full_queue_drops_the_oldest(self):
        shipper = egress_log.Shipper("http://unused", KEY)
        for n in range(egress_log.QUEUE_MAX + 2):
            shipper.add({"n": n})
        self.assertEqual(shipper.queue[0], {"n": 2})
        self.assertEqual(shipper.dropped, 2)


class SocketTest(unittest.TestCase):
    def test_datagrams_become_events(self):
        with tempfile.TemporaryDirectory() as directory:
            sockets = egress_log.open_sockets(directory)
            got, stop = [], threading.Event()
            thread = threading.Thread(target=egress_log.receive, args=(sockets, got.append, stop))
            thread.start()
            sender = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
            sender.sendto(b"<190>Nov 26 12:00:00 pkg: 1764158400.0 GET p3m.dev 200 1 2", f"{directory}/pkg.sock")
            sender.sendto(b"1764158400.0 job9 CONNECT github.com 200 3 4 TCP_TUNNEL\n", f"{directory}/proxy.sock")
            sender.sendto(json.dumps({"at": "2025-11-26T12:00:00+00:00", "job_id": 9, "destination": "github.com/o/r",
                                      "method": "fetch", "decision": "allowed", "block_reason": None}).encode(),
                          f"{directory}/git.sock")
            for _ in range(50):
                if len(got) == 3:
                    break
                stop.wait(0.1)
            stop.set()
            thread.join()
            sender.close()
            for sock in sockets:
                sock.close()
        self.assertEqual(sorted(e["destination"] for e in got), ["github.com", "github.com/o/r", "p3m.dev"])


if __name__ == "__main__":
    unittest.main()
