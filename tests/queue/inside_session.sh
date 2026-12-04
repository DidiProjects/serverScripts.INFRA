# shellcheck shell=sh
# Run inside a session (same Apptainer call as the job, as the person): what the IDE's terminal
# can and cannot reach (plan: "sessão não vê o servidor"). Prints "confined" when every check holds.
set -u
fail() { echo "CONFINEMENT FAIL: $*"; exit 1; }

[ "$(id -un)" = ana ] || fail "runs as $(id -un)"
# Home is the project's .ide folder (the IDEs' own files); the person works at the project's top.
[ "$HOME" = /home/teste/.ide ] || fail "home is $HOME"
[ "$(pwd)" = /home/teste ] || fail "starts in $(pwd), not the project folder"
[ "${EXEC_PROJECT_DIR:-}" = /home/teste ] || fail "EXEC_PROJECT_DIR is '${EXEC_PROJECT_DIR:-}'"

# Ubuntu images carry an empty /srv of their own; the node's /srv/exec must not be there.
for path in /srv/exec /run/munge /var/run/docker.sock /run/docker.sock /etc/slurm /var/lib/sss; do
  [ ! -e "$path" ] || fail "$path is visible"
done
for cmd in sbatch srun scontrol squeue scancel munge docker; do
  ! command -v "$cmd" >/dev/null 2>&1 || fail "$cmd is available"
done
# Only this project's folder: no other home, no other project.
homes=$(find /home -mindepth 1 -maxdepth 1 | tr '\n' ' ')
[ "$homes" = "/home/teste " ] || fail "other homes visible: $homes"

# Network (roadmap 3.1): the hub's API, which the IDE registers with, and nothing of the node or
# of Slurm, by any address.
reach() { timeout 3 bash -c "</dev/tcp/$1/$2" 2>/dev/null; }
reach jupyterhub 8081 || fail "the hub's API is not reachable"
for target in slurmctld:6817 exec-node:6818 127.0.0.1:6818 jupyterhub:8000; do
  ! reach "${target%:*}" "${target#*:}" || fail "$target is reachable from the session"
done

# A terminal's prompt (notice.bashrc): who and in which project, and the session notices kept in
# PROMPT_COMMAND. Apptainer's own PROMPT_COMMAND set "Apptainer> " and unset itself, notices with it.
prompt=$(bash -i -c 'printf "%s|%s" "$PROMPT_COMMAND" "${PS1@P}"' 2>/dev/null)
[ "${prompt%%|*}" = __exec_notice ] || fail "PROMPT_COMMAND is '${prompt%%|*}'"
case "${prompt#*|}" in *@teste:*) ;; *) fail "the prompt is '${prompt#*|}'" ;; esac
# Home is shared by the project's members: bash's history is one file per person.
[ "$(bash -i -c 'printf %s "$HISTFILE"' 2>/dev/null)" = "$HOME/.bash_history.ana" ] || fail "the history file is not ana's own"
# JupyterLab's and VS Code's terminals start $SHELL: bash, so /etc/bash.bashrc applies.
[ "${SHELL:-}" = /bin/bash ] || fail "SHELL is '${SHELL:-}'"

# Node.js in every image (install.sh), npm from the internal mirror.
case "$(node --version 2>/dev/null)" in v26.*) ;; *) fail "node is '$(node --version 2>&1)'" ;; esac
[ "$(npm config get registry 2>/dev/null)" = http://pacotes:8080/npm/ ] || fail "npm registry is '$(npm config get registry 2>&1)'"

echo data >/home/teste/criado.txt || fail "cannot write in the project"
[ "$(stat -c %g /home/teste/criado.txt)" = 20001 ] || fail "new file group is $(stat -c %g /home/teste/criado.txt)"
[ "$(stat -c %a /home/teste/criado.txt)" = 660 ] || fail "new file mode is $(stat -c %a /home/teste/criado.txt)"

echo confined
