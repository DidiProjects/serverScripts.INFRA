# code-server under the single-user server at <server>/vscode/. The hub authenticates the
# person; code-server itself has no login and listens only on a socket in a private directory.
import os

c = get_config()  # noqa: F821  (provided by Jupyter when it loads this file)

c.ServerProxy.servers = {
    "vscode": {
        "command": [
            "code-server",
            "--socket={unix_socket}",
            "--auth=none",
            "--disable-telemetry",
            "--disable-update-check",
            "--disable-workspace-trust",
            "--disable-getting-started-override",
            "--disable-file-downloads",
            # Reconnecting hours later finds terminals and editors as they were: the session's
            # end is the scripts-api's decision, not code-server's (default 3 h).
            "--reconnection-grace-time=86400",
            "--ignore-last-opened",
            # The project folder (the session's job gives it); home is its .ide, where code-server
            # keeps its own files.
            os.environ.get("EXEC_PROJECT_DIR") or os.path.expanduser("~"),
        ],
        "unix_socket": True,
        "timeout": 60,
        "launcher_entry": {"title": "VS Code"},
    },
}
