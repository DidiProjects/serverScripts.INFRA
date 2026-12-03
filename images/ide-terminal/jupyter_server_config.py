# ttyd under the single-user server at <server>/terminal/. The hub authenticates the person; ttyd
# itself has no login and listens only on a socket in a private directory.
import os
import tempfile

# ttyd binds a Unix socket only when the path ends in .sock (src/server.c), and the proxy's own
# path ends in /socket: so a path of ours, in a private (0700) directory like the proxy's.
_SOCKET = os.path.join(tempfile.mkdtemp(prefix="exec-terminal-"), "ttyd.sock")

c = get_config()  # noqa: F821  (provided by Jupyter when it loads this file)

c.ServerProxy.servers = {
    "terminal": {
        "command": [
            "ttyd",
            "--interface={unix_socket}",
            # ttyd is read-only unless told otherwise.
            "--writable",
            # The project folder (the session's job gives it); home is its .ide.
            "--cwd",
            os.environ.get("EXEC_PROJECT_DIR") or os.path.expanduser("~"),
            # No file transfer through the browser (ttyd's trzsz and zmodem stay off), and the
            # tab title is fixed instead of following the running command.
            "--client-option",
            "titleFixed=Terminal",
            # Closing the tab loses nothing (tmux keeps the shell), so no "Leave site?" dialog.
            "--client-option",
            "disableLeaveAlert=true",
            # One tmux session per server: a new tab, or the same tab after closing it,
            # attaches to it, and what was running is still there.
            "tmux",
            "new-session",
            "-A",
            "-s",
            "main",
        ],
        "unix_socket": _SOCKET,
        "timeout": 60,
        "launcher_entry": {"title": "Terminal"},
    },
}
