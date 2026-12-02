# Shared by every IDE image (/etc/jupyter). JUPYTER_CONFIG_DIR points here too, so a config the
# person writes in the project's ~/.jupyter is never loaded over this one.
import os

c = get_config()  # noqa: F821  (provided by Jupyter when it loads this file)

c.ServerApp.jpserver_extensions = {"exec_guard": True}

# Home is the project's .ide folder, where every IDE keeps its own files (caches, settings,
# history, the project's library .libs); the person's files are the project folder itself, which
# the session's job gives as EXEC_PROJECT_DIR. The IDE opens there.
project_dir = os.environ.get("EXEC_PROJECT_DIR") or os.path.expanduser("~")
c.ServerApp.root_dir = project_dir
# Jupyter keeps a .ipynb_checkpoints beside every notebook; they go under home instead
# (exec_checkpoints), so the project shows only what the person made.
c.ContentsManager.checkpoints_class = "exec_checkpoints.ExecCheckpoints"
