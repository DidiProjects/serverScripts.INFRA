# With JUPYTER_CONFIG_DIR on the read-only /etc/jupyter, JupyterLab's own settings and
# workspaces go back to the person's home (the project folder).
import os

c = get_config()  # noqa: F821  (provided by Jupyter when it loads this file)

c.LabApp.user_settings_dir = os.path.expanduser("~/.jupyter/lab/user-settings")
c.LabApp.workspaces_dir = os.path.expanduser("~/.jupyter/lab/workspaces")
