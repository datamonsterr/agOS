"""Unit tests for nix/agos/mcp.py (agos-mcp JSON-RPC 2.0 MCP server)."""

import io
import json
import pathlib
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "nix/agos"))
import mcp  # noqa: E402


class AgosMcpTests(unittest.TestCase):
    def call(self, payload):
        out = io.StringIO()
        mcp.serve(io.StringIO(json.dumps(payload) + "\n"), out)
        return json.loads(out.getvalue())

    def test_initialize_ping_and_tools_list(self):
        init = self.call({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
        self.assertEqual(init["result"]["serverInfo"]["name"], "agos")
        self.assertIn("tools", init["result"]["capabilities"])

        ping = self.call({"jsonrpc": "2.0", "id": 2, "method": "ping"})
        self.assertEqual(ping["result"], {})

        listed = self.call({"jsonrpc": "2.0", "id": 3, "method": "tools/list"})
        names = {t["name"] for t in listed["result"]["tools"]}
        self.assertEqual(names, {"status", "check", "search", "config_read", "apply", "undo"})

    def test_unknown_method_and_tool(self):
        bad_method = self.call({"jsonrpc": "2.0", "id": 4, "method": "bogus/method"})
        self.assertEqual(bad_method["error"]["code"], -32601)

        bad_tool = self.call({"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "nope"}})
        self.assertTrue(bad_tool["result"]["isError"])
        self.assertIn("no tool nope", bad_tool["result"]["content"][0]["text"])

    def test_config_read_and_traversal_blocked(self):
        with tempfile.TemporaryDirectory() as tmp:
            cfg = pathlib.Path(tmp)
            (cfg / "machines.blood").write_text("namespace fleet\n", encoding="utf-8")
            with mock.patch.object(mcp, "CONFIG_DIR", cfg):
                ok = self.call({"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {"name": "config_read", "arguments": {}}})
                self.assertFalse(ok["result"].get("isError", False))
                self.assertEqual(ok["result"]["content"][0]["text"], "namespace fleet\n")

                for bad in ("../etc/passwd", "/etc/passwd", "machines.txt", "a/b.blood", ".."):
                    res = self.call({"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": "config_read", "arguments": {"file": bad}}})
                    self.assertTrue(res["result"]["isError"], bad)

    def test_search_check_apply_undo_status(self):
        with mock.patch.object(mcp, "run_cmd") as run_cmd:
            run_cmd.return_value = (0, "codex   codex")
            res = self.call({"jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": {"name": "search", "arguments": {"query": "codex", "limit": 10}}})
            self.assertEqual(res["result"]["content"][0]["text"], "codex   codex")
            run_cmd.assert_called_with(["agos-search", "codex"], timeout=20, env={"AGOS_LINES": "10"})

            run_cmd.return_value = (0, "ok S4.1 ssh")
            res = self.call({"jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": {"name": "check"}})
            self.assertFalse(res["result"].get("isError", False))
            self.assertEqual(res["result"]["content"][0]["text"], "ok S4.1 ssh")

            run_cmd.return_value = (1, "failed check")
            res = self.call({"jsonrpc": "2.0", "id": 10, "method": "tools/call", "params": {"name": "check"}})
            self.assertTrue(res["result"]["isError"])

            run_cmd.return_value = (0, "applied")
            res = self.call({"jsonrpc": "2.0", "id": 11, "method": "tools/call", "params": {"name": "apply"}})
            self.assertEqual(res["result"]["content"][0]["text"], "applied")

            for bad_folder in ("/etc", "/tmp", "../other"):
                res = self.call({"jsonrpc": "2.0", "id": 111, "method": "tools/call", "params": {"name": "apply", "arguments": {"folder": bad_folder}}})
                self.assertTrue(res["result"]["isError"], bad_folder)

            run_cmd.return_value = (0, "undone")
            res = self.call({"jsonrpc": "2.0", "id": 12, "method": "tools/call", "params": {"name": "undo"}})
            self.assertEqual(res["result"]["content"][0]["text"], "undone")

            run_cmd.return_value = (0, "agOS 0.1.0 on agos-1")
            res = self.call({"jsonrpc": "2.0", "id": 13, "method": "tools/call", "params": {"name": "status"}})
            self.assertIn("agOS 0.1.0 on agos-1", res["result"]["content"][0]["text"])


if __name__ == "__main__":
    unittest.main()
