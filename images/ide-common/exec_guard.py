"""Single-user server extension: closes its download paths (/files, /nbconvert, /view).

A person sees and can copy what is on screen, and editors read files through the contents API,
which cannot be closed; what goes is the one-click download of a project file.
"""

from jupyter_server.utils import url_path_join
from tornado import web

# /proxy/<port> and /proxy/<host>:<port> (jupyter-server-proxy) would serve the browser anything
# a person starts in the terminal, a file server included. host_allowlist only covers the
# <host>:<port> form (measured: /proxy/<port> still answered 200). RStudio and VS Code have
# their own routes (/rstudio/, /vscode/) and stay open.
_CLOSED = ("/files/.*", "/nbconvert/.*", "/view/.*", "/proxy/.*")


class _Closed(web.RequestHandler):
    def prepare(self):
        raise web.HTTPError(403, "downloads are disabled on this platform")


def _jupyter_server_extension_points():
    return [{"module": "exec_guard"}]


def _load_jupyter_server_extension(serverapp):
    base = serverapp.web_app.settings["base_url"]
    # Handlers added by an extension take precedence over the server's own.
    serverapp.web_app.add_handlers(
        ".*$", [(url_path_join(base, path), _Closed) for path in _CLOSED]
    )
