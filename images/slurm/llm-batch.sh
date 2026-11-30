#!/usr/bin/env bash
# An AI batch's job (API roadmap 8.2, plan 5.9): what the scripts-api submits as scripts-llm to
# partition llm, QoS fundo (preemptible, requeued). Starts llama-server from the llm image with the
# model read-only, listening on loopback only, with no project folder and no network beyond the
# node's (the session firewall applies to scripts-llm's uid), then answers the batch's items
# (llm-batch.py). A requeued job starts over here and resumes where the last run stopped.
#
# From the job's environment:
#   LLM_BATCH  the batch's id: its folder is /srv/exec/llm/<id> (items.jsonl, results.jsonl)
# Node settings, with defaults:
#   LLM_IMAGE  /srv/exec/images/llm.sif     LLM_MODEL  /srv/exec/models/model.gguf
set -euo pipefail

fail() { echo "llm-batch: $*" >&2; exit 1; }
[[ ${LLM_BATCH:-} =~ ^[0-9a-f-]{36}$ ]] || fail "bad LLM_BATCH"
folder=/srv/exec/llm/$LLM_BATCH
image=${LLM_IMAGE:-/srv/exec/images/llm.sif}
model=${LLM_MODEL:-/srv/exec/models/model.gguf}
[ -f "$folder/items.jsonl" ] || fail "no items for this batch"
[ -f "$model" ] || fail "model missing"

# One port per job, away from the sessions' and the Slurm daemons' (loopback is per node).
port=$((30000 + ${SLURM_JOB_ID:?} % 20000))
apptainer exec --containall --cleanenv --no-home \
  --bind "$model:/model.gguf:ro" "$image" \
  llama-server --host 127.0.0.1 --port "$port" --model /model.gguf \
  --threads "${SLURM_CPUS_PER_TASK:-1}" --ctx-size 8192 >"$folder/server.log" 2>&1 &
server=$!
trap 'kill "$server" 2>/dev/null || true; wait "$server" 2>/dev/null || true' EXIT

# Loading the model takes a while; /health answers 200 once it can serve.
for _ in $(seq 1 600); do
  curl -fsS "http://127.0.0.1:$port/health" >/dev/null 2>&1 && break
  kill -0 "$server" 2>/dev/null || fail "llama-server stopped while loading (see server.log)"
  sleep 1
done
curl -fsS "http://127.0.0.1:$port/health" >/dev/null || fail "llama-server not ready"

# Not exec: the trap must stop llama-server when the answers are done.
/usr/local/libexec/exec/llm-batch.py "$folder" "http://127.0.0.1:$port"
