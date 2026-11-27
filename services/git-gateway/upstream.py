"""The platform's credential for the upstream (GitHub), which sessions never see.

GIT_UPSTREAM_MODE:
  github-app  a GitHub App (GITHUB_APP_ID, private key in GIT_UPSTREAM_CREDENTIAL_FILE): for each
              repository, an installation token, minted with a JWT signed by the key and cached
              until shortly before it expires;
  token       one fixed token (GIT_UPSTREAM_CREDENTIAL_FILE): a fine-grained token or a deploy key's
              equivalent; also what the tests use against their own upstream.
GIT_UPSTREAM_URL is https://github.com (tests point it elsewhere); GITHUB_API_URL likewise.

Git gets the credential as an Authorization header through GIT_CONFIG_* variables, never on a
command line or in a URL.
"""

import base64
import json
import os
import subprocess
import tempfile
import threading
import time
import urllib.request
from datetime import datetime
from pathlib import Path


def _b64(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def _header_env(user, password):
    basic = base64.b64encode(f"{user}:{password}".encode()).decode()
    return {"GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "http.extraHeader",
            "GIT_CONFIG_VALUE_0": f"Authorization: Basic {basic}", "GIT_TERMINAL_PROMPT": "0"}


class Token:
    def __init__(self, base, token):
        self.base = base.rstrip("/")
        self.token = token

    def url(self, repo):
        return f"{self.base}/{repo}.git"

    def git_env(self, repo):
        return _header_env("x-access-token", self.token)

    def describe(self):
        return f"{self.base} with a fixed token"


class GitHubApp(Token):
    REFRESH_BEFORE = 300

    def __init__(self, base, api, app_id, key_path):
        super().__init__(base, None)
        self.api = api.rstrip("/")
        self.app_id = app_id
        self.key = Path(key_path).read_bytes()
        self.cache = {}
        self.lock = threading.Lock()

    def jwt(self, now=None):
        now = int(now or time.time())
        header = _b64(json.dumps({"alg": "RS256", "typ": "JWT"}).encode())
        claims = _b64(json.dumps({"iat": now - 60, "exp": now + 540, "iss": self.app_id}).encode())
        signing_input = f"{header}.{claims}".encode()
        # The key goes to openssl through a private temporary file, never on its command line.
        with tempfile.NamedTemporaryFile() as key:
            key.write(self.key)
            key.flush()
            signature = subprocess.run(["openssl", "dgst", "-sha256", "-sign", key.name],
                                       input=signing_input, capture_output=True, check=True).stdout
        return f"{header}.{claims}.{_b64(signature)}"

    def _api(self, method, path, bearer):
        request = urllib.request.Request(f"{self.api}{path}", method=method, headers={
            "Authorization": f"Bearer {bearer}", "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28"})
        with urllib.request.urlopen(request, timeout=30) as response:
            return json.loads(response.read())

    def installation_token(self, repo):
        owner = repo.split("/")[0]
        with self.lock:
            cached = self.cache.get(owner)
            if cached and cached[1] - self.REFRESH_BEFORE > time.time():
                return cached[0]
        jwt = self.jwt()
        installation = self._api("GET", f"/repos/{repo}/installation", jwt)["id"]
        minted = self._api("POST", f"/app/installations/{installation}/access_tokens", jwt)
        expires = datetime.fromisoformat(minted["expires_at"].replace("Z", "+00:00")).timestamp()
        with self.lock:
            self.cache[owner] = (minted["token"], expires)
        return minted["token"]

    def git_env(self, repo):
        try:
            return _header_env("x-access-token", self.installation_token(repo))
        except (OSError, KeyError, ValueError, subprocess.CalledProcessError):
            # No installation for this owner, or GitHub unreachable: git then fails to fetch.
            return {"GIT_TERMINAL_PROMPT": "0"}

    def describe(self):
        return f"{self.base} as GitHub App {self.app_id}"


def from_environment():
    mode = os.environ.get("GIT_UPSTREAM_MODE", "github-app")
    base = os.environ.get("GIT_UPSTREAM_URL", "https://github.com")
    credential = os.environ.get("GIT_UPSTREAM_CREDENTIAL_FILE", "/run/secrets/git_upstream_credential")
    if mode == "token":
        return Token(base, Path(credential).read_text().strip())
    if mode == "github-app":
        return GitHubApp(base, os.environ.get("GITHUB_API_URL", "https://api.github.com"),
                         os.environ["GITHUB_APP_ID"], credential)
    raise SystemExit(f"unknown GIT_UPSTREAM_MODE: {mode}")
