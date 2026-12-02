"""Single-user server extension of the exec platform.

- Closes the download paths (/files, /nbconvert, /view, /proxy). A person sees and can copy what
  is on screen, and editors read files through the contents API, which cannot be closed; what
  goes is the one-click download of a project file.
- Serves the session's notice (end of session, inactivity) at /exec/notice for JupyterLab's
  extension; the session's job writes it at /run/exec/notice (decision 12.23).
"""

import json
from pathlib import Path

from jupyter_server.base.handlers import APIHandler
from jupyter_server.utils import url_path_join
from tornado import web

# /proxy/<port> and /proxy/<host>:<port> (jupyter-server-proxy) would serve the browser anything
# a person starts in the terminal, a file server included. host_allowlist only covers the
# <host>:<port> form (measured: /proxy/<port> still answered 200). RStudio, VS Code and the
# terminal have their own routes (/rstudio/, /vscode/, /terminal/) and stay open.
_CLOSED = ("/files/.*", "/nbconvert/.*", "/view/.*", "/proxy/.*")
NOTICE = Path("/run/exec/notice")


class _Closed(web.RequestHandler):
    def prepare(self):
        raise web.HTTPError(403, "downloads are disabled on this platform")


class _Notice(APIHandler):
    @web.authenticated
    def get(self):
        try:
            lines = NOTICE.read_text(encoding="utf-8").splitlines()
        except OSError:
            lines = []
        notice = {"id": lines[0], "message": lines[1]} if len(lines) >= 2 and lines[0] else {}
        self.finish(json.dumps(notice))


def _jupyter_server_extension_points():
    return [{"module": "exec_guard"}]


def _load_jupyter_server_extension(serverapp):
    base = serverapp.web_app.settings["base_url"]
    handlers = [(url_path_join(base, path), _Closed) for path in _CLOSED]
    handlers.append((url_path_join(base, "/exec/notice"), _Notice))
    # Handlers added by an extension take precedence over the server's own.
    serverapp.web_app.add_handlers(".*$", handlers)
