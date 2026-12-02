#!/usr/bin/env python3
"""Answers an AI batch's items (API roadmap 8.2, plan 5.9), inside the batch's job, against the
llama-server that llm-batch.sh started on loopback.

    llm-batch.py <batch folder> <server base URL>

Reads items.jsonl ({"id", "prompt"} per line, written by the scripts-api), skips the ids already in
results.jsonl (a job requeued after a preemption resumes there) and appends one {"id", "response"}
line per answer, flushed and fsynced, so the API reads whole lines only and a preemption loses at
most the item in progress. An item the model fails on gets no line: the batch ends with it missing
rather than with an invented answer. Standard library only: the node's image has no pip.
"""

import json
import os
import sys
import time
import urllib.error
import urllib.request

RETRIES = 3


def answered(path: str) -> set[str]:
    done: set[str] = set()
    try:
        with open(path, encoding="utf-8") as results:
            for line in results:
                try:
                    row = json.loads(line)
                except ValueError:
                    continue
                if isinstance(row, dict) and isinstance(row.get("id"), str):
                    done.add(row["id"])
    except FileNotFoundError:
        pass
    return done


def ask(base: str, prompt: str) -> str:
    body = json.dumps({"messages": [{"role": "user", "content": prompt}], "stream": False}).encode()
    request = urllib.request.Request(
        f"{base.rstrip('/')}/v1/chat/completions", data=body, headers={"Content-Type": "application/json"}
    )
    with urllib.request.urlopen(request, timeout=600) as reply:  # noqa: S310  (loopback only)
        return json.load(reply)["choices"][0]["message"]["content"]


def main(folder: str, base: str) -> int:
    results_path = os.path.join(folder, "results.jsonl")
    done = answered(results_path)
    failed = 0
    # A run cut mid-write leaves a partial last line: the next answer starts on a line of its own.
    if os.path.exists(results_path) and os.path.getsize(results_path):
        with open(results_path, "rb") as previous:
            previous.seek(-1, os.SEEK_END)
            cut = previous.read(1) != b"\n"
        if cut:
            with open(results_path, "a", encoding="utf-8") as results:
                results.write("\n")
    with open(os.path.join(folder, "items.jsonl"), encoding="utf-8") as items, open(
        results_path, "a", encoding="utf-8"
    ) as results:
        for line in items:
            item = json.loads(line)
            if item["id"] in done:
                continue
            for attempt in range(RETRIES):
                try:
                    response = ask(base, item["prompt"])
                    break
                except (urllib.error.URLError, OSError, KeyError, ValueError) as error:
                    print(f"llm-batch: item failed (attempt {attempt + 1}): {type(error).__name__}", file=sys.stderr)
                    time.sleep(2**attempt)
            else:
                failed += 1
                continue
            results.write(json.dumps({"id": item["id"], "response": response}, ensure_ascii=False) + "\n")
            results.flush()
            os.fsync(results.fileno())
            done.add(item["id"])
    print(f"llm-batch: {len(done)} answered, {failed} failed")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], sys.argv[2]))
