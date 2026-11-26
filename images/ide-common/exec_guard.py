"""Single-user server extension: closes its download paths (/files, /nbconvert, /view).

A person sees and can copy what is on screen, and editors read files through the contents API,
which cannot be closed; what goes is the one-click download of a project file.
"""

from jupyter_server.utils import url_path_join
from tornado import web


class _Closed(web.RequestHandler):
    def prepare(self):
        raise web.HTTPError(403, "downloads are disabled on this platform")


def _jupyter_server_extension_points():
    return [{"module": "exec_guard"}]


def _load_jupyter_server_extension(serverapp):
    base = serverapp.web_app.settings["base_url"]
    # Handlers added by an extension take precedence over the server's own.
    serverapp.web_app.add_handlers(
        ".*$", [(url_path_join(base, path), _Closed) for path in ("/files/.*", "/nbconvert/.*", "/view/.*")]
    )
