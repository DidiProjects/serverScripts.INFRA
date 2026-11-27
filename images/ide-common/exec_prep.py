"""Installs a session's package list into the project's library, before the session opens.

Runs inside the IDE's own image (so packages match the session's R, Python and system
libraries), started by the node's prep.sh with no project data mounted: home is empty but for
~/.libs, the project's library (plan 5.3). Lists come from the environment, space separated:
PREP_R, PREP_PYTHON, PREP_NODE; the IDE in PREP_IDE.

Each package is installed on its own, so a failure is that package's alone; what is already in
the library is kept. The status file (argument) is rewritten after each package, for the
scripts-api: {"state", "total", "installed", "failed": [{"runtime", "package", "reason"}]}.
state is "running", then "done", "partial" (some failed) or "failed" (none installed).
Installer output goes to stdout, the job's log: package names and installer messages only.
"""

import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

HOME = Path.home()
LIBS = HOME / ".libs"
PYTHON_VERSION = f"{sys.version_info[0]}.{sys.version_info[1]}"
VENV = LIBS / "python" / PYTHON_VERSION
NODE_PREFIX = LIBS / "node"

# Names as each ecosystem allows them, and never anything an installer would read as an option.
NAMES = {
    "r": re.compile(r"^[A-Za-z][A-Za-z0-9.]*[A-Za-z0-9]$"),
    "python": re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*(\[[A-Za-z0-9,._-]+\])?((==|~=|>=|<=|!=)[A-Za-z0-9.*+!-]+)?$"),
    "node": re.compile(r"^(@[a-z0-9][a-z0-9._-]*/)?[a-z0-9][a-z0-9._-]*(@[A-Za-z0-9.^~*+-]+)?$"),
}
INSTALL_TIMEOUT = 600


def run(args, **kwargs):
    print("$", " ".join(str(a) for a in args), flush=True)
    return subprocess.run(args, stdout=sys.stdout, stderr=subprocess.STDOUT,
                          timeout=INSTALL_TIMEOUT, **kwargs).returncode == 0


def r_installer():
    if not shutil.which("Rscript"):
        return None
    # The image's Renviron.site points R_LIBS_USER into ~/.libs (repos.Rprofile creates it).
    script = (
        'p <- commandArgs(TRUE)[1]; lib <- .libPaths()[1]; '
        'if (!(p %in% rownames(installed.packages(lib.loc = lib)))) install.packages(p, lib = lib); '
        'quit(status = if (requireNamespace(p, lib.loc = lib, quietly = TRUE)) 0 else 1)'
    )
    return lambda name: run(["Rscript", "-e", script, name])


def python_installer():
    if not (VENV / "bin" / "python").exists() and not run(["/usr/bin/python3", "-m", "venv", VENV]):
        return None
    # /etc/pip.conf sends pip to the internal mirror, inside the venv too.
    return lambda name: run([VENV / "bin" / "pip", "install", "--disable-pip-version-check", name])


def node_installer():
    if not shutil.which("npm"):
        return None
    def install(name):
        pinned = "@" in name.lstrip("@")
        if not pinned and (NODE_PREFIX / "lib" / "node_modules" / name).is_dir():
            return True
        return run(["npm", "install", "--global", "--prefix", NODE_PREFIX, name])
    return install


INSTALLERS = {"r": r_installer, "python": python_installer, "node": node_installer}
MISSING = {"r": "R is not in this IDE", "python": "the project's Python environment could not be made",
           "node": "npm is not in this IDE"}


def requested():
    lists = {runtime: os.environ.get(f"PREP_{runtime.upper()}", "").split() for runtime in INSTALLERS}
    # JupyterLab's project kernel runs from the project's venv.
    if os.environ.get("PREP_IDE") == "jupyter" and "ipykernel" not in lists["python"]:
        lists["python"].insert(0, "ipykernel")
    return [(runtime, name) for runtime, names in lists.items() for name in dict.fromkeys(names)]


class Status:
    def __init__(self, path, total):
        self.path = Path(path)
        self.data = {"state": "running", "total": total, "installed": 0, "failed": []}
        self.write()

    def write(self):
        temporary = self.path.with_name(f".{self.path.name}.tmp")
        temporary.write_text(json.dumps(self.data))
        temporary.replace(self.path)

    def installed(self):
        self.data["installed"] += 1
        self.write()

    def failed(self, runtime, package, reason):
        print(f"!! {runtime} {package}: {reason}", flush=True)
        self.data["failed"].append({"runtime": runtime, "package": package, "reason": reason})
        self.write()

    def finish(self):
        failed, installed = len(self.data["failed"]), self.data["installed"]
        self.data["state"] = "done" if not failed else ("partial" if installed else "failed")
        self.write()
        return self.data["state"]


def main(status_path):
    LIBS.mkdir(exist_ok=True)
    packages = requested()
    status = Status(status_path, len(packages))
    installers = {}
    for runtime, name in packages:
        print(f"== {runtime} {name}", flush=True)
        if not NAMES[runtime].match(name):
            status.failed(runtime, name, "invalid name")
            continue
        if runtime not in installers:
            installers[runtime] = INSTALLERS[runtime]()
        install = installers[runtime]
        if install is None:
            status.failed(runtime, name, MISSING[runtime])
            continue
        try:
            ok = install(name)
        except subprocess.TimeoutExpired:
            status.failed(runtime, name, "timed out")
            continue
        if ok:
            status.installed()
        else:
            status.failed(runtime, name, "installer failed")
    close_to_others(LIBS)
    print("prep:", status.finish(), flush=True)


def close_to_others(root):
    """R installs a binary package with the modes in its archive, whatever the umask (CI,
    2026-11-27: jsonlite came out 755): the project's library is closed to others here."""
    for folder, dirs, files in os.walk(root):
        for name in [folder, *(os.path.join(folder, f) for f in files)]:
            if not os.path.islink(name):
                mode = os.lstat(name).st_mode
                if mode & 0o007:
                    os.chmod(name, mode & ~0o007 & 0o7777)


if __name__ == "__main__":
    main(sys.argv[1])
