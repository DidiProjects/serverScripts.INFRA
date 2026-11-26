# Shared by every IDE image (/etc/jupyter). JUPYTER_CONFIG_DIR points here too, so a config the
# person writes in the project's ~/.jupyter is never loaded over this one.
c = get_config()  # noqa: F821  (provided by Jupyter when it loads this file)

c.ServerApp.jpserver_extensions = {"exec_guard": True}
