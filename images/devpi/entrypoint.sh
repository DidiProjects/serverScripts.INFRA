#!/usr/bin/env bash
# First start: the server dir is created with a random root password that is used once, here,
# and never stored, so no index can ever be created or uploaded to; root/pypi stays a read-only
# mirror of PyPI. mirror_no_project_list: a new mirror otherwise first fetches PyPI's whole
# project list (hundreds of thousands of names) and answers "does not exist" until it has it
# (measured: every request timed out after 5 s); each project is fetched when asked for instead.
set -euo pipefail
dir=/var/lib/devpi/server
serve() { exec devpi-server --serverdir "$dir" --host "$1" --port 3141 --restrict-modify root; }

if [ ! -f "$dir/.serverversion" ]; then
  password=$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')
  devpi-init --serverdir "$dir" --root-passwd "$password"
  serve 127.0.0.1 &
  server=$!
  DEVPI_ROOT_PASSWORD=$password python3 - <<'PY'
import base64, json, os, time, urllib.request

base = "http://127.0.0.1:3141"
for _ in range(60):
    try:
        urllib.request.urlopen(base + "/+api", timeout=2)
        break
    except OSError:
        time.sleep(1)

def call(method, path, body, headers=None):
    request = urllib.request.Request(base + path, data=json.dumps(body).encode(), method=method,
                                     headers={"Content-Type": "application/json", "Accept": "application/json", **(headers or {})})
    return json.load(urllib.request.urlopen(request, timeout=30))

login = call("POST", "/+login", {"user": "root", "password": os.environ["DEVPI_ROOT_PASSWORD"]})["result"]
auth = base64.b64encode(f"root:{login['password']}".encode()).decode()
call("PATCH", "/root/pypi", ["mirror_no_project_list=true"], {"X-Devpi-Auth": auth})
PY
  unset password
  kill "$server"
  wait "$server" || true
fi
serve 0.0.0.0
