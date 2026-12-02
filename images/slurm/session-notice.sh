#!/usr/bin/env bash
# Writes the notice a session shows its person, from what Slurm knows of the session's job:
# its end time (time limit, extensions included) and the inactivity warning the scripts-api
# leaves in the job's comment ("exec-idle:<epoch of the shutdown>").
#
#   session-notice.sh <job id> <file>
#
# Run every 30 s by slurmd's entrypoint, as root on the node, for each job's folder made by
# session-prolog.sh; the folder is bound read-only into the session at /run/exec. The person never
# queries Slurm (roadmap 3.1). Format, read by every IDE: first line
# an id (a new id is a new notice), second line the message. Empty file: nothing to say.
set -u

job=${1:?job id}
file=${2:?notice file}

line=$(scontrol show job "$job" -o 2>/dev/null) || exit 0
now=$(date +%s)
id=""
message=""

end=$(grep -oE 'EndTime=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}' <<<"$line" | cut -d= -f2)
if [ -n "$end" ] && end_at=$(date -d "$end" +%s 2>/dev/null); then
  left=$(( (end_at - now + 59) / 60 ))
  if [ "$left" -le 30 ] && [ "$left" -gt 5 ]; then
    id="end30-$end_at"
    message="A sessão termina em $left minutos. Salve seu trabalho: o que estiver salvo fica na pasta do projeto."
  fi
fi

idle_at=$(grep -oE 'Comment=exec-idle:[0-9]+' <<<"$line" | cut -d: -f2)
if [ -n "$idle_at" ] && [ "$idle_at" -gt "$now" ]; then
  id="idle-$idle_at"
  message="Sessão sem atividade: ela será encerrada em $(( (idle_at - now + 59) / 60 )) minutos se continuar assim."
fi

# The last minutes win over everything else.
if [ -n "$end" ] && [ -n "${left:-}" ] && [ "$left" -le 5 ]; then
  id="end5-$end_at"
  message="A sessão termina em $left minutos. Salve agora o que estiver aberto."
fi

tmp=$(mktemp "$file.XXXXXX") || exit 0
if [ -n "$id" ]; then printf '%s\n%s\n' "$id" "$message" >"$tmp"; fi
chmod 0644 "$tmp"
mv -f "$tmp" "$file"
