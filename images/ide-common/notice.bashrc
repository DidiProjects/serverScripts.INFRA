
# Session notices (end of session, inactivity) in every terminal of the IDE, once each, at the
# next prompt. Written by the session's job at /run/exec/notice (decision 12.23).
__exec_notice() {
  # A command killed by the kernel for memory ends with 137 and the shell only says "Killed", which
  # tells a person nothing (production, 2026-12-03). Memory comes with the cores asked for.
  local status=$? id message
  if [ "$status" -eq 137 ]; then
    printf '\033[1;33m%s\033[0m\n' "O processo foi encerrado (137): quase sempre é falta de memória. A memória da sessão vem com os núcleos: peça mais núcleos na próxima sessão."
  fi
  { read -r id && read -r message; } 2>/dev/null </run/exec/notice || return 0
  [ -n "$id" ] && [ "$id" != "${__exec_notice_seen:-}" ] || return 0
  __exec_notice_seen=$id
  printf '\n\033[1;33m%s\033[0m\n' "$message"
}
# Apptainer's environment brings a PROMPT_COMMAND that sets PS1 to "Apptainer> " and then unsets
# PROMPT_COMMAND: kept, it took the notices away after the first prompt and showed a prompt that
# says nothing (production, 2026-12-03). The prompt says who and in which project, as on a server.
PROMPT_COMMAND=__exec_notice
__exec_project=${EXEC_PROJECT_DIR:-$HOME}
PS1="\u@${__exec_project##*/}:\w\$ "
# Home is the project's .ide, shared by every member: one history file per person. Bash makes it
# 0600, so a shared one was the first member's alone (production, 2026-12-03).
HISTFILE=$HOME/.bash_history.$(id -un)
