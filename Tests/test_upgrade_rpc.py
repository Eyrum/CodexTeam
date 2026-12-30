import json
import subprocess
import unittest
from unittest.mock import patch

from verify_upgrade import run_tool


IDENTIFIER = "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"


class UpgradeRPCTests(unittest.TestCase):
    def invoke(self, name="dev_list", text="[]", refused=False, failed=False, raw=None, **changes):
        reply = dict(jsonrpc="2.0", id=1, result=dict(isError=failed, content=[dict(type="text", text=text)]))
        reply.update(changes)
        packet = dict(id=1, params=dict(name=name))
        with patch("subprocess.check_output", return_value=json.dumps(reply) if raw is None else raw) as process:
            result = run_tool("/private/app", ".", {}, "b", packet, refused)
            self.assertEqual(process.call_args.kwargs["stderr"], subprocess.DEVNULL)
            return result

    def test_success_and_expected_refusal(self):
        self.assertEqual(self.invoke(), [])
        state = {"syncPending": True, "text": "original"}
        self.assertEqual(self.invoke("dev_status", json.dumps(state)), state)
        build = {"build": "14"}
        connection = {"online": True, "trusted": False, "local": build, "remote": build}
        self.assertEqual(self.invoke("connection_status", json.dumps(connection)), connection)
        review = f"reviewId={IDENTIFIER}\n评审已发布"
        self.assertEqual(self.invoke("context_publish", review), review)
        self.assertEqual(self.invoke("receipt_recover", "未开启", True, True), "未开启")

    def test_wrong_reply_fails_with_side_and_tool(self):
        for changes in [dict(id=True), dict(id=2), dict(error="private"), dict(jsonrpc="1.0"),
                        dict(result=None), dict(result={"isError": False, "content": []}),
                        dict(text="private"), dict(text="[1]"), dict(text="{}"), dict(failed=True)]:
            with self.subTest(changes=changes), self.assertRaisesRegex(ValueError, "b 端 dev_list") as caught:
                self.invoke(**changes)
            self.assertNotIn("private", str(caught.exception))

    def test_ambiguous_or_incomplete_fields(self):
        cases = [
            ("dev_list", {"raw": '{"jsonrpc":"2.0","id":2,"id":1,'
                                 '"result":{"isError":false,"content":[{"type":"text","text":"[]"}]}}'}),
            ("dev_list", {"text": '[{"taskId":"private","taskId":"' + IDENTIFIER + '","state":"pending"}]'}),
            ("dev_list", {"text": '[{"taskId":"' + IDENTIFIER + '"}]'}),
            ("connection_status", {"text": '{"online":true,"trusted":false,"local":{},"remote":{}}'}),
            ("dev_submit", {"text": "{}"}),
            ("dev_status", {"text": '{"syncPending":1,"text":"private"}'}),
            ("conversation_history", {"text": "[{}]"}),
            ("context_publish", {"text": "private"}),
        ]
        for name, changes in cases:
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, f"b 端 {name} 回执格式异常") as caught:
                self.invoke(name, **changes)
            self.assertNotIn("private", str(caught.exception))

    def test_process_errors_hide_paths_and_output(self):
        packet = dict(id=1, params=dict(name="dev_submit"))
        for error, reason in [(subprocess.TimeoutExpired("/private", 20), "20 秒"),
                              (subprocess.CalledProcessError(7, "/private"), "退出码 7"),
                              (OSError("private"), "无法启动")]:
            with patch("subprocess.check_output", side_effect=error):
                with self.assertRaisesRegex(ValueError, "a 端 dev_submit .*" + reason) as caught:
                    run_tool("/private", ".", {}, "a", packet, False)
                self.assertNotIn("private", str(caught.exception))
