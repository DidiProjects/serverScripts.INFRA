"""llm-batch.py against a stand-in for llama-server's OpenAI-compatible endpoint (API roadmap 8.2):
answers appended whole, resumed after a requeue, a failing item left without an answer.

    python3 -m unittest images/slurm/test_llm_batch.py
"""

import importlib.util
import json
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

spec = importlib.util.spec_from_file_location("llm_batch", Path(__file__).with_name("llm-batch.py"))
llm_batch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(llm_batch)
llm_batch.time.sleep = lambda _seconds: None


class Model(BaseHTTPRequestHandler):
    asked: list[str] = []

    def do_POST(self):  # noqa: N802
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        prompt = body["messages"][0]["content"]
        Model.asked.append(prompt)
        if "quebra" in prompt:
            self.send_response(500)
            self.end_headers()
            return
        reply = json.dumps({"choices": [{"message": {"content": f"resposta: {prompt}"}}]}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(reply)))
        self.end_headers()
        self.wfile.write(reply)

    def log_message(self, *_args):
        pass


class LlmBatchTest(unittest.TestCase):
    def setUp(self):
        Model.asked = []
        self.server = HTTPServer(("127.0.0.1", 0), Model)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.base = f"http://127.0.0.1:{self.server.server_port}"
        self.folder = Path(tempfile.mkdtemp())

    def tearDown(self):
        self.server.shutdown()

    def items(self, *prompts):
        lines = [json.dumps({"id": f"i{n}", "prompt": p}, ensure_ascii=False) for n, p in enumerate(prompts)]
        (self.folder / "items.jsonl").write_text("\n".join(lines) + "\n", encoding="utf-8")

    def results(self):
        text = (self.folder / "results.jsonl").read_text(encoding="utf-8")
        return [json.loads(line) for line in text.splitlines()]

    def test_every_item_is_answered_in_order(self):
        self.items("vaga um", "vaga dois")
        self.assertEqual(llm_batch.main(str(self.folder), self.base), 0)
        self.assertEqual(
            self.results(),
            [{"id": "i0", "response": "resposta: vaga um"}, {"id": "i1", "response": "resposta: vaga dois"}],
        )

    def test_a_requeued_job_resumes_after_the_answered_items(self):
        self.items("vaga um", "vaga dois")
        # The previous run answered i0 and was cut in the middle of the next line.
        (self.folder / "results.jsonl").write_text(
            '{"id": "i0", "response": "antes"}\n{"id": "i1", "resp', encoding="utf-8"
        )
        llm_batch.main(str(self.folder), self.base)
        self.assertEqual(Model.asked, ["vaga dois"])
        whole = []
        for line in (self.folder / "results.jsonl").read_text(encoding="utf-8").splitlines():
            try:
                whole.append(json.loads(line))
            except ValueError:
                pass  # the cut line, which readers skip
        self.assertEqual(whole, [{"id": "i0", "response": "antes"}, {"id": "i1", "response": "resposta: vaga dois"}])

    def test_a_failing_item_gets_no_answer_and_the_rest_go_on(self):
        self.items("quebra", "vaga")
        llm_batch.main(str(self.folder), self.base)
        self.assertEqual([r["id"] for r in self.results()], ["i1"])
        self.assertEqual(Model.asked.count("quebra"), llm_batch.RETRIES)


if __name__ == "__main__":
    unittest.main()
