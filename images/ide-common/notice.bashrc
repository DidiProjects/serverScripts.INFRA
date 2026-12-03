
# Session notices (end of session, inactivity) in every terminal of the IDE, once each, at the
# next prompt. Written by the session's job at /run/exec/notice (decision 12.23).
__exec_notice() {
  local id message
  { read -r id && read -r message; } </run/exec/notice 2>/dev/null || return 0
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
