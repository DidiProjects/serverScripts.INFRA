#!/usr/bin/env python3
"""Asks the scripts-api for an encrypted project's key, for a job on this node (roadmap 4.2).

    project-key.py <slug> <job id>     (root, from the node's Prolog)

POST <api>/internal/projects/<slug>/key with {"job_id": N}, signed like every internal call
(X-Internal-Signature: HMAC-SHA256 of the body with internal_hmac.key). The API answers only for a
live job of that project, after fetching the key from OpenBao. The key goes to stdout, for
gocryptfs to read from a pipe: never in a file, an environment or a command line, which the
jobs' processes on this node can read. Python, not openssl, for the same reason: openssl takes
the HMAC key on its command line.
"""

import hashlib
import hmac
import json
import sys
import urllib.request
from pathlib import Path

URL_FILE = Path("/etc/slurm/scripts-api.url")
KEY_FILE = Path("/etc/slurm/internal_hmac.key")


def main() -> int:
    slug, job_id = sys.argv[1], int(sys.argv[2])
    base = URL_FILE.read_text().strip()
    secret = bytes.fromhex(KEY_FILE.read_text().strip())
    body = json.dumps({"job_id": job_id}).encode()
    request = urllib.request.Request(
        f"{base.rstrip('/')}/internal/projects/{slug}/key",
        data=body,
        method="POST",
        headers={
            "Content-Type": "application/json",
            "X-Internal-Signature": "sha256=" + hmac.new(secret, body, hashlib.sha256).hexdigest(),
        },
    )
    try:
        with urllib.request.urlopen(request, timeout=10) as response:
            key = json.loads(response.read())["key"]
    except (OSError, ValueError, KeyError) as error:
        print(f"project-key: no key for job {job_id}: {type(error).__name__}", file=sys.stderr)
        return 1
    sys.stdout.write(key)
    return 0


if __name__ == "__main__":
    sys.exit(main())
