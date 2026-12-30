import json
import subprocess
import unittest
from unittest.mock import patch

from Tests import check_inbox as inbox


class InboxRPCTests(unittest.TestCase):
    def query(self, raw, *, name="connection_status", header=None, extra=None, **fields):
        result = dict(isError=False, content=[dict(type="text", text=raw)])
        reply = dict(jsonrpc="2.0", id=1, result=result)
        reply.update(fields)
        init = dict(jsonrpc="2.0", id=0, result={}) if header is None else header
        lines = [init, reply] + (extra or [])
        output = "".join(json.dumps(item, ensure_ascii=False) + "\n" for item in lines)
        with patch("subprocess.check_output", return_value=output):
            return list(inbox.query([(name, {})]))

    def test_valid_and_unicode_line_separator(self):
        legacy = dict(online=True, trusted=False, local={}, remote={})
        self.assertEqual(self.query(json.dumps(legacy)), [legacy])
        current = dict(online=True, trusted=True, local={"build": "72"}, remote={},
                       mcp={"build": "72", "state": "matched"})
        self.assertEqual(self.query(json.dumps(current)), [current])
        self.assertEqual(self.query('[{"repository":"a\u2028b"}]', name="dev_list"), [[dict(repository="a\u2028b")]])
        self.assertEqual(self.query("", name="tools/list", result=dict(tools=[dict(name="dev_list")])),
                         [{"dev_list"}])

    def test_no_ambiguous_status_or_duplicated_fields(self):
        for raw in ('{"online":1,"trusted":true}', '{"online":true,"trusted":"false"}',
                    '{"online":true,"trusted":false,"trusted":true}', '{"online":true}', '[]'):
            with self.subTest(raw=raw), self.assertRaises(ValueError):
                self.query(raw)
        with self.assertRaises(ValueError):
            inbox.parse_json('{"id":0,"id":1}')

    def test_wrong_metadata_types_do_not_reach_legacy_fallback(self):
        for fields in (dict(local={"build": False}), dict(local={"build": 45.9}),
                       dict(local={"build": " 45 "}), dict(local=[]), dict(remote=[]),
                       dict(mcp=[]), dict(mcp={"state": []}), dict(online=False)):
            status = dict(online=True, trusted=True, local={"build": "72"}, remote={})
            status.update(fields)
            with self.subTest(fields=fields), self.assertRaisesRegex(ValueError, "connection_status 回执格式异常"):
                self.query(json.dumps(status))

    def test_invalid_batch_never_returns_partial_rows(self):
        for fields in [dict(id=True), dict(id=1.0), dict(id=0), dict(jsonrpc="1.0"), dict(extra=[{}]),
                       dict(header=dict(jsonrpc="2.0", id=0, error="private")), dict(error="private"),
                       dict(result=dict(isError=0, content=[dict(type="text", text="[]")])),
                       dict(result=dict(isError=False, content=[dict(type="text", text="[]")]*2))]:
            with self.subTest(fields=fields), self.assertRaises(ValueError) as caught:
                self.query("[]", name="dev_list", **fields)
            self.assertNotIn("private", str(caught.exception))

    def test_process_errors_do_not_print_paths(self):
        for failure in (subprocess.TimeoutExpired("/private", 40), OSError("/private"),
                        subprocess.CalledProcessError(1, "/private")):
            with patch("subprocess.check_output", side_effect=failure), self.assertRaises(ValueError) as caught:
                list(inbox.query([("dev_list", {})]))
            self.assertNotIn("private", str(caught.exception))
