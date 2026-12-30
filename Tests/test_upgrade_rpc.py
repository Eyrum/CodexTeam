import json
import subprocess
import unittest
from unittest.mock import patch

from verify_upgrade import run_tool


class UpgradeRPCTests(unittest.TestCase):
    def invoke(self, name="dev_list", text="[]", refused=False, failed=False, **changes):
        reply = dict(jsonrpc="2.0", id=1, result=dict(isError=failed, content=[dict(type="text", text=text)]))
        reply.update(changes)
        packet = dict(id=1, params=dict(name=name))
        with patch("subprocess.check_output", return_value=json.dumps(reply)) as process:
            result = run_tool("/private/app", ".", {}, "b", packet, refused)
            self.assertEqual(process.call_args.kwargs["stderr"], subprocess.DEVNULL)
            return result

    def test_success_and_expected_refusal(self):
        self.assertEqual(self.invoke(), [])
        self.assertEqual(self.invoke("dev_status", '{"syncPending":true}'), {"syncPending": True})
        self.assertEqual(self.invoke("receipt_recover", "未开启", True, True), "未开启")

    def test_wrong_reply_fails_with_side_and_tool(self):
        for changes in [dict(id=True), dict(id=2), dict(error="private"), dict(jsonrpc="1.0"),
                        dict(result=None), dict(result={"isError": False, "content": []}),
                        dict(text="private"), dict(text="[1]"), dict(text="{}"), dict(failed=True)]:
            with self.subTest(changes=changes), self.assertRaisesRegex(ValueError, "b 端 dev_list") as caught:
                self.invoke(**changes)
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
