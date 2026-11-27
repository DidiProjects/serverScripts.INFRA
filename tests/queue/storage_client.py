"""Runs inside the storage-gateway container in the queue test: calls the gateway on its socket as
the scripts-api would, and prints one JSON line per call: [status, reply]."""

import http.client
import json
import socket
import sys


class UnixHTTP(http.client.HTTPConnection):
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.connect("/run/storage-gateway/gw.sock")


for line in sys.stdin:
    op, payload = json.loads(line)
    connection = UnixHTTP("gateway")
    if op == "upload_append":
        body = payload.pop("data").encode()
        query = "&".join(f"{k}={v}" for k, v in payload.items())
        connection.request("POST", f"/v1/{op}?{query}", body=body)
    else:
        connection.request("POST", f"/v1/{op}", body=json.dumps(payload))
    response = connection.getresponse()
    print(json.dumps([response.status, json.loads(response.read())]), flush=True)
    connection.close()
