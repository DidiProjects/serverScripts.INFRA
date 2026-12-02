"""Notebook checkpoints kept under the IDE's home, out of the person's folders.

Jupyter writes a .ipynb_checkpoints beside every notebook it saves. Here they go to
~/checkpoints/<the notebook's folder>/, home being the project's .ide folder: encrypted with the
project, kept between sessions, and never in the file list the person sees.

FileCheckpoints with a root_dir alone is not enough: it falls back to the system temp folder when
the mirrored folder does not exist yet (jupyter_server 2.x, checkpoint_path), and /tmp in a session
is a small in-memory folder that goes with the session. Making the folder first keeps every
checkpoint under home.
"""

import os

from jupyter_server.services.contents.filecheckpoints import AsyncFileCheckpoints


# Async: the single-user server's contents manager is AsyncLargeFileManager, which refuses a
# synchronous checkpoints class (queue test, 2026-12-02: "expected a subclass of AsyncCheckpoints").
class ExecCheckpoints(AsyncFileCheckpoints):
    def _root_dir_default(self):
        return os.path.join(os.path.expanduser("~"), "checkpoints")

    def checkpoint_path(self, checkpoint_id, path):
        parent = ("/" + path.strip("/")).rsplit("/", 1)[0].strip("/")
        os.makedirs(self._get_os_path(path=parent), exist_ok=True)
        return super().checkpoint_path(checkpoint_id, path)
