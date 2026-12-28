"""Run /usr/bin/python3 -I -B scripts/test_zhuazhua_mcp.py. No real library access."""

from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import selectors
import stat
import subprocess
import sys
import tempfile
import time
import unittest
import uuid


COMMAND = [sys.executable, "-I", "-B", str(Path(__file__).resolve().with_name("zhuazhua_mcp.py"))]
QUOTE = "zhuazhua_highlight"
DISCUSSION = "zhuazhua_discussion"
THREAD = "01234567-0011-4123-9321-000000000000"


def rpc(method, params=None, request_id=1):
    message = {"jsonrpc": "2.0", "method": method, "params": params or {}}
    if request_id is not None:
        message["id"] = request_id
    return json.dumps(message).encode("ascii") + b"\n"


def call(args, name=QUOTE, request_id=1):
    return rpc("tools/call", {"name": name, "arguments": args}, request_id)


class StdioTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        self.directory = self.home / "Application Support" / "Highlights"
        self.env = dict(os.environ, HOME=str(self.home), CODEX_THREAD_ID=THREAD,
                        ZHUAZHUA_HIGHLIGHTS_DIR=str(self.directory))

    def exchange(self, messages):
        result = subprocess.run(COMMAND, env=self.env, input=messages, capture_output=True,
                                timeout=10, check=True)
        self.assertEqual(result.stderr, b"")
        return [json.loads(line) for line in result.stdout.splitlines()]

    def test_live_handshake(self):
        with subprocess.Popen(COMMAND, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, env=self.env) as server:
            try:
                def request(payload):
                    server.stdin.write(payload)
                    server.stdin.flush()
                    with selectors.DefaultSelector() as selector:
                        selector.register(server.stdout, selectors.EVENT_READ)
                        self.assertTrue(selector.select(5), "server did not flush its response")
                    return json.loads(server.stdout.readline())

                init = request(rpc("initialize", {"protocolVersion": "2025-06-18"}))
                self.assertEqual(init["result"]["protocolVersion"], "2025-06-18")
                self.assertEqual(init["result"]["capabilities"], {"tools": {}})
                listing = request(rpc("notifications/initialized", request_id=None)
                                  + rpc("tools/list", request_id="list"))
                self.assertEqual(listing["id"], "list")
                tools = listing["result"]["tools"]
                self.assertEqual([t["name"] for t in tools], [QUOTE, DISCUSSION])
                for t in tools:
                    self.assertEqual(t["inputSchema"]["required"], ["quote"])
                    self.assertFalse(t["inputSchema"]["additionalProperties"])
                self.assertFalse(self.directory.exists())
                self.assertFalse(request(call({"quote": "原话"}))["result"]["isError"])
                self.assertEqual(request(rpc("ping"))["result"], {})
                server.stdin.close()
                self.assertEqual(server.wait(timeout=5), 0)
                self.assertEqual(server.stderr.read(), b"")
            finally:
                if server.poll() is None:
                    server.kill()

    def test_exact_private_shape_and_distinct_kinds(self):
        args = {"quote": "  逐字 💬\n第二行 \t", "title": "摘录", "note": "我的批注"}
        before = time.time()
        results = self.exchange(call(args) + call(args, DISCUSSION, 2))
        self.assertEqual(len(results), 2)
        for result in results:
            self.assertFalse(result["result"]["isError"])
            self.assertNotIn("我的批注", result["result"]["content"][0]["text"])
        paths = list(self.directory.iterdir())
        self.assertEqual(len(paths), 2)
        self.assertEqual(stat.S_IMODE(self.directory.stat().st_mode), 0o700)
        kinds = set()
        for path in paths:
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
            item = json.loads(path.read_text())
            self.assertEqual(str(uuid.UUID(item["id"])) + ".json", path.name)
            stamp = item.pop("createdAt")
            self.assertIsInstance(stamp, float)
            self.assertTrue(before <= stamp <= time.time())
            kinds.add(item["kind"])
            self.assertEqual(item, {"id": path.stem, "text": args["quote"], "title": "摘录",
                                    "note": "我的批注", "source": "Codex", "fromMCP": True,
                                    "threadID": THREAD, "kind": item["kind"]})
        self.assertEqual(kinds, {"quote", "discussion"})

    def test_validation_and_recovery(self):
        bad = [{}, {"quote": " \t"}, {"quote": 4}, {"quote": "NUL\x00"},
               {"quote": "x", "note": False}, {"quote": "x", "threadID": "forged"},
               {"quote": "x", "title": "标" * 201}, {"quote": "x", "note": "注" * 4001},
               {"quote": "🌱" * 20001}, {"quote": chr(0xD800)}, []]
        results = self.exchange(b"".join(call(args) for args in bad)
                                + call({"quote": "不保存"}, request_id=None)
                                + call({"quote": "不保存"}, "read_all")
                                + rpc("resources/list")
                                + b"oops\n" + b"x" * 600000 + b"\n" + rpc("ping"))
        self.assertEqual(len(results), len(bad) + 5)
        self.assertTrue(all(r["result"]["isError"] for r in results[:len(bad)]))
        self.assertEqual([r["error"]["code"] for r in results[len(bad):-1]],
                         [-32602, -32601, -32700, -32600])
        self.assertEqual(results[-1]["result"], {})
        self.assertFalse(self.directory.exists())
        accepted = self.exchange(call({"quote": "🌱" * 20000, "note": "注" * 4000,
                                       "title": "标" * 200}))
        self.assertFalse(accepted[0]["result"]["isError"])

    def test_parallel_retry_and_conflict(self):
        payload = call({"quote": "相同的片段"})
        with ThreadPoolExecutor(max_workers=4) as pool:
            responses = list(pool.map(self.exchange, [payload] * 8))
        self.assertTrue(all(not r[0]["result"]["isError"] for r in responses))
        self.assertEqual(sum("未重复保存" in r[0]["result"]["content"][0]["text"]
                             for r in responses), 7)
        [path] = list(self.directory.iterdir())
        original = path.read_bytes()
        self.exchange(payload)
        self.assertEqual(original, path.read_bytes())
        path.write_bytes(b"not a valid highlight")
        self.assertTrue(self.exchange(payload)[0]["result"]["isError"])
        self.assertEqual(path.read_bytes(), b"not a valid highlight")
        self.assertEqual(list(self.directory.iterdir()), [path])

    def test_omitted_fields_and_thread_boundaries(self):
        del self.env["CODEX_THREAD_ID"]
        self.exchange(call({"quote": "同句"}))
        [path] = list(self.directory.iterdir())
        record = json.loads(path.read_text())
        self.assertNotIn("threadID", record)
        self.assertEqual((record["note"], record["title"]), ("", ""))
        self.env["CODEX_THREAD_ID"] = THREAD
        self.exchange(call({"quote": "同句"}))
        self.assertEqual(len(list(self.directory.iterdir())), 2)

    def test_refuse_directory_symlink(self):
        self.directory.parent.mkdir(parents=True)
        target = self.home / "target"
        target.mkdir()
        self.directory.symlink_to(target, target_is_directory=True)
        response = self.exchange(call({"quote": "不允许写入"}))[0]
        self.assertTrue(response["result"]["isError"])
        self.assertEqual(list(target.iterdir()), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
