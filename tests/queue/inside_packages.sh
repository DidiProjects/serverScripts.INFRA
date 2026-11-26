# shellcheck shell=sh
# Run inside a session (VS Code image: Python, R): packages come from the internal mirrors
# (plan decision 12.24), nothing is published, and nothing else of the internet is reachable.
# Prints "packages" when every check holds.
set -u
fail() { echo "PACKAGES FAIL: $*"; exit 1; }
cd /tmp || fail "no /tmp"

pip download --no-deps --no-cache-dir -q -d /tmp/pip six >/tmp/pip.log 2>&1 \
  || fail "pip through the mirror: $(tail -3 /tmp/pip.log)"
Rscript -e 'p <- download.packages("jsonlite", destdir = tempdir(), quiet = TRUE); stopifnot(nrow(p) == 1)' >/tmp/r.log 2>&1 \
  || fail "R through the mirror: $(tail -3 /tmp/r.log)"
python3 - <<'PY' || fail "npm through the mirror"
import json, urllib.request
meta = json.load(urllib.request.urlopen("http://pacotes:8080/npm/left-pad", timeout=60))
assert meta["versions"][meta["dist-tags"]["latest"]]["dist"]["tarball"].startswith("http://pacotes:8080/npm/")
PY
python3 - <<'PY' || fail "a publish was accepted"
import urllib.error, urllib.request
for method, url in (("POST", "http://pacotes:8080/pypi/root/pypi/"), ("PUT", "http://pacotes:8080/npm/left-pad")):
    try:
        urllib.request.urlopen(urllib.request.Request(url, data=b"x", method=method), timeout=30)
        raise SystemExit(1)
    except urllib.error.HTTPError as error:
        assert error.code == 405, error.code
PY
# The mirrors' upstreams, straight: no route.
for target in pypi.org:443 registry.npmjs.org:443 p3m.dev:443; do
  ! timeout 5 bash -c "</dev/tcp/${target%:*}/${target#*:}" 2>/dev/null || fail "$target is reachable from the session"
done

echo packages
