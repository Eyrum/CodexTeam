from contextlib import redirect_stdout
from io import StringIO
import subprocess
import sys
import unittest
from unittest.mock import patch
from uuid import uuid4

from Tests import check_inbox


class TestInboxCheck(unittest.TestCase):
    def setUp(self):
        self.status = dict(online=True, trusted=True, local={"build": "46"}, remote={})
        self.sync = dict(state="ready", revision=str(uuid4()), pending=0, conflicts=0, overlap=0)

    def audit(self, before, after, rows=None, trusted=True, **options):
        status = dict(self.status, trusted=trusted)
        rows = rows or []
        values = (status, before, rows, [], rows, [], rows, after, status)
        out = StringIO()
        with patch.object(check_inbox, "read_lists", return_value=values), redirect_stdout(out):
            check_inbox.check("fixture", "inbox", **options)
        return out.getvalue()

    def test_build_baseline_requires_matching_local_tool_and_expected_remote(self):
        local = dict(version="0.9.0-alpha.40", build="72")
        tool = dict(local, state="matched")
        self.status.update(local=local, remote=dict(build="69"), mcp=tool)
        options = dict(require_ready=True, expect_builds=["72", "69"], expect=[0, 0, 0, 0])
        self.assertIn("双方应用构建号符合预期", self.audit(self.sync, self.sync, **options))
        for fields, reason in [(dict(local=dict(local, build="69")), "本机应用构建号"),
                               (dict(remote={}), "对端应用构建号"), (dict(remote=local), "对端应用构建号"),
                               (dict(mcp={}), "MCP"), (dict(mcp=dict(tool, state="different")), "MCP"),
                               (dict(mcp=dict(tool, build="71")), "MCP"),
                               (dict(mcp=dict(tool, version="0.9.0")), "MCP")]:
            with self.subTest(fields=fields), patch.dict(self.status, fields), self.assertRaisesRegex(ValueError, reason):
                self.audit(self.sync, self.sync, **options)

    def test_invalid_build_baselines_stop_before_query(self):
        for values in (["0", "72"], ["072", "72"], ["72", "７２"], ["72", "1234567890"],
                       ["72", "69", "--expect-builds", "72", "72"]):
            result = subprocess.run([sys.executable, "-B", check_inbox.__file__, "fixture", "inbox",
                                     "--expect-builds", *values], capture_output=True, text=True, timeout=5)
            self.assertEqual(result.returncode, 2)
            self.assertEqual(result.stdout, "")

    def test_require_ready(self):
        self.assertIn("PASS", self.audit(self.sync, self.sync, require_ready=True))
        for state in ("waiting", "unsupported", "invitation", None):
            snapshot = dict(self.sync, state=state) if state else None
            with self.subTest(state=state), self.assertRaisesRegex(ValueError, "就绪"):
                self.audit(snapshot, snapshot, trusted=state != "invitation", require_ready=True)

    def test_closed_intake_and_six_closed_orders_only_probe_local_status(self):
        status = dict(self.status, local={"build": "72"})
        intake = dict(text=False, review=False, development=False, revision=str(uuid4()).upper())
        probe = dict(self.sync, intake=intake)
        rows = [dict(taskId=str(uuid4()), direction="incoming", state="completed", closed="true")
                for _ in range(6)]
        topic = dict(projectId="fixture", conversationId="inbox")
        for required in (True, False):
            snapshot = probe if required else self.sync
            replies = [snapshot, rows, [], [], rows, rows, snapshot, status]
            with self.subTest(required=required), patch.object(check_inbox, "query", side_effect=[
                    ({"dev_sync_status"}, status), replies]) as query, redirect_stdout(StringIO()) as out:
                if required:
                    check_inbox.check("fixture", "inbox", require_intake_closed=True, expect=[6, 0, 0, 6])
                else:
                    check_inbox.check("fixture", "inbox", require_ready=True, expect=[6, 0, 0, 6])
                self.assertIn("PASS", out.getvalue())
                self.assertEqual("本机三项接收均关闭" in out.getvalue(), required)
                self.assertNotIn(intake["revision"], out.getvalue())
                calls = [call for batch in query.call_args_list for call in batch.args[0]]
                expected = dict(topic, includeIntake="true") if required else topic
                self.assertEqual([args for name, args in calls if name == "dev_sync_status"], [expected] * 2)
                self.assertFalse(any("includeIntake" in args for name, args in calls if name != "dev_sync_status"))
                self.assertTrue(all(name in ("tools/list", "connection_status", "dev_sync_status", "dev_list")
                                    for name, _ in calls))

    def test_closed_intake_requires_ready_stable_strict_snapshots(self):
        intake = dict(text=False, review=False, development=False, revision=str(uuid4()))
        ready = dict(self.sync, intake=intake)

        def rejected(before, after, trusted=True):
            status = dict(self.status, trusted=trusted)
            values = (status, before, [], [], [], [], [], after, status)
            with patch.object(check_inbox, "read_lists", return_value=values), redirect_stdout(StringIO()) as out:
                with self.assertRaises(ValueError) as error:
                    check_inbox.check("fixture", "inbox", require_intake_closed=True)
                for private in ("PASS", "private", self.sync["revision"], intake["revision"]):
                    self.assertNotIn(private, out.getvalue() + str(error.exception))

        rejected(None, None)
        rejected(self.sync, self.sync)
        rejected(ready, ready, trusted=False)
        for state in ("waiting", "unsupported", "invitation"):
            snapshot = dict(ready, state=state)
            rejected(snapshot, snapshot, trusted=state != "invitation")
        # The switches may have been opened and closed again between reads.
        rejected(ready, dict(ready, intake=dict(intake, revision=str(uuid4()))))
        for value in (None, [], dict(intake, extra="private"), dict(intake, revision=0),
                      dict(intake, revision="private"),
                      dict(intake, revision=intake["revision"].replace("-", ""))):
            snapshot = dict(ready, intake=value)
            rejected(snapshot, snapshot)
        for key in intake:
            missing = dict(ready, intake={k: v for k, v in intake.items() if k != key})
            rejected(missing, missing)
        for key in ("text", "review", "development"):
            for value in (True, "false", None, 0, 0.0):
                with self.subTest(key=key, value=value):
                    snapshot = dict(ready, intake={**intake, key: value})
                    rejected(snapshot, snapshot)
                    # Python dict equality alone accepts 0 and 0.0 as False.
                    rejected(snapshot, ready)
                    rejected(ready, snapshot)

    def test_uuid_identity_before_counting(self):
        task = "abcdef12-1234-4567-8000-000000000001"
        for invalid in (None, 1, "private", task.replace("-", ""), task + " ", task.upper()):
            rows = [dict(taskId=value) for value in (task, invalid)]
            values = (self.status, self.sync, rows, [], [], [], rows, self.sync, self.status)
            with patch.object(check_inbox, "read_lists", return_value=values), redirect_stdout(StringIO()) as out:
                reason = "重复任务" if invalid == task.upper() else "任务 ID 格式无效"
                with self.assertRaisesRegex(ValueError, reason):
                    check_inbox.check("fixture", "inbox", expect=[2, 0, 0, 0])
                self.assertEqual(out.getvalue(), "")

    def test_prefix_collision_uses_local_row_numbers_in_both_sections(self):
        tasks = ["abcdef12-1234-4567-8000-000000000001", "12345678-1234-4567-8000-000000000002",
                 "ABCDEF12-1234-4567-8000-000000000003"]
        rows = [dict(taskId=task, direction="incoming", state="completed") for task in tasks]
        rows[-1]["questionCount"] = "2"
        values = (self.status, self.sync, rows, [], [], [], rows, self.sync, self.status)
        with patch.object(check_inbox, "read_lists", return_value=values), redirect_stdout(StringIO()) as out:
            check_inbox.check("fixture", "inbox", expect=[3, 0, 0, 0])
        report = out.getvalue()
        self.assertIn("本次本机清单行号", report)
        self.assertIn("abcdef12#1 incoming", report)
        self.assertIn("12345678 incoming", report)
        self.assertIn("ABCDEF12#3 · 提问 2 轮", report)
        self.assertIn("ABCDEF12#3 incoming", report)
        self.assertNotIn("-1234-", report)

    def test_expected_counts(self):
        rows = [dict(taskId=str(uuid4()), direction="incoming", state="completed", closed="true")
                for _ in range(6)]
        values = (self.status, self.sync, rows, [], [], rows, rows, self.sync, self.status)
        with patch.object(check_inbox, "read_lists", return_value=values), redirect_stdout(StringIO()) as out:
            check_inbox.check("fixture", "inbox", require_ready=True, expect=[6, 0, 0, 6])
            for counts in ([5, 0, 0, 6], [6, 1, 0, 6], [6, 0, 1, 6], [6, 0, 0, 5]):
                with self.subTest(counts=counts), self.assertRaisesRegex(ValueError, "计数不符"):
                    check_inbox.check("fixture", "inbox", expect=counts)
        self.assertEqual(out.getvalue().count("PASS"), 1)

    def test_duplicate_baseline_is_rejected_before_reading_mcp(self):
        result = subprocess.run([sys.executable, "-B", check_inbox.__file__, "fixture", "inbox",
                                 "--expect", "6", "0", "0", "6", "--expect", "5", "0", "0", "5"],
                                capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode, 2)
        self.assertIn("--expect 重复", result.stderr)
        self.assertEqual(result.stdout, "")

    def test_empty_list_rebind_and_changed_readiness(self):
        for changed in (dict(revision=str(uuid4())), dict(state="waiting"), dict(pending=1),
                        dict(deliveries={"changed": {}})):
            with self.subTest(changed=changed), self.assertRaisesRegex(ValueError, "主题绑定"):
                self.audit(self.sync, dict(self.sync, **changed))

    def test_mcp_version_is_local_to_this_query(self):
        self.status.update(local=dict(version="0.9.0", build="53"), remote=dict(version="0.8.0", build="32"))
        missing = self.audit(self.sync, self.sync)
        self.assertIn("本次脚本 MCP 未知 未知 版本信息不全", missing)
        self.status["mcp"] = dict(version="0.9.0", build="53", state="matched")
        matched = self.audit(self.sync, self.sync)
        self.assertIn("本次脚本 MCP 0.9.0 53 与本机应用一致", matched)
        self.assertIn("对端 0.8.0 32", matched)
        self.status["mcp"].update(build="54", state="different", hint="private")
        changed = self.audit(self.sync, self.sync)
        self.assertIn("本次脚本 MCP 0.9.0 54 与本机应用不同", changed)
        self.assertNotIn("private", changed)

    def test_scope_states_and_legacy_do_not_claim_acceptance(self):
        for state, label in (("ready","双方已绑定"), ("waiting","等待对方"),
                             ("invitation","普通邀请"), ("unsupported","未协商"), (None,"旧版")):
            snapshot = dict(self.sync, state=state) if state else None
            text = self.audit(snapshot, snapshot, trusted=state != "invitation")
            self.assertIn(label, text)
            self.assertIn("双机仍需独立核对", text)
            self.assertNotIn(self.sync["revision"], text)
            if state != "ready":
                self.assertNotIn("双方已绑定", text)

    def test_overlap_counts_once_and_redacts_details(self):
        snapshot = dict(self.sync, pending=2, conflicts=1, overlap=1)
        rows = [dict(taskId=str(uuid4()), direction="outgoing", state="submitted",
                     repository="private/repo", sync=flag) for flag in ("conflict","pending")]
        text = self.audit(snapshot, snapshot, rows)
        self.assertIn("待发 2 · 冲突 1 · 两项重叠 1", text)
        self.assertIn("待同步 2", text)
        self.assertNotIn("private", text)
        self.assertNotIn(rows[0]["taskId"], text)

    def test_bad_counts_revision_or_mode_fail_closed(self):
        for fields in (dict(pending=True), dict(pending=-1), dict(conflicts=1), dict(overlap=1),
                       dict(state="invitation"), dict(state="unknown"), dict(revision="bad")):
            snapshot = dict(self.sync, **fields)
            with self.subTest(fields=fields), self.assertRaises(ValueError):
                self.audit(snapshot, snapshot)

    def test_disconnected_or_missing_new_probe_never_falls_back(self):
        header = ({"dev_sync_status"}, self.status)
        with patch.object(check_inbox, "query", side_effect=[(header[0], dict(self.status, online=False))]) as query:
            with self.assertRaisesRegex(ValueError, "尚未连接"):
                check_inbox.read_lists("fixture", "inbox")
            self.assertEqual(query.call_count, 1)
        missing = [None, [], [], [], [], [], None, self.status]
        with patch.object(check_inbox, "query", side_effect=[header, missing]):
            with self.assertRaisesRegex(ValueError, "回执无效"):
                check_inbox.read_lists("fixture", "inbox")

    def test_round_only_goes_to_both_scoped_probes(self):
        run = str(uuid4())
        status = dict(self.status, local={"build": "48"})
        topic = dict(projectId="fixture", conversationId="inbox")
        header = ({"dev_sync_status"}, status)
        replies = [self.sync, [], [], [], [], [], self.sync, status]
        with patch.object(check_inbox, "query", side_effect=[header, replies]) as query:
            check_inbox.read_lists("fixture", "inbox", run)
            calls = query.call_args.args[0]
            self.assertEqual([fields for name, fields in calls if name == "dev_sync_status"],
                             [dict(topic, roundId=run)] * 2)
            self.assertFalse(any("roundId" in fields for name, fields in calls if name != "dev_sync_status"))
        old = ({"dev_sync_status"}, dict(status, local={"build": "47"}))
        with patch.object(check_inbox, "query", side_effect=[old]) as query:
            with self.assertRaisesRegex(ValueError, "构建 48"):
                check_inbox.read_lists("fixture", "inbox", run)
            self.assertEqual(query.call_count, 1)

    def test_both_processes_must_support_scoped_checks(self):
        for tools, build in ((set(), "46"), ({"dev_sync_status"}, "45"), ({"dev_sync_status"}, "46")):
            status = dict(self.status, local={"build": build})
            scoped = bool(tools) and build == "46"
            topic = dict(projectId="fixture", conversationId="inbox")
            def query(calls):
                if calls[0][0] == "tools/list":
                    return tools, status
                probes = [args for name, args in calls if name == "dev_sync_status"]
                self.assertEqual(probes, [topic, topic] if scoped else [])
                return [self.sync if name == "dev_sync_status" else status if name == "connection_status" else []
                        for name, args in calls]
            with patch.object(check_inbox, "query", side_effect=query):
                snapshot = check_inbox.read_lists("fixture", "inbox")
            self.assertEqual(snapshot[1], self.sync if scoped else None)
            self.assertEqual(snapshot[-2], snapshot[1])

    def test_rejects_unstable_or_inconsistent_lists(self):
        status = dict(online=True, trusted=True, local={}, remote={})
        first = dict(taskId=str(uuid4()), attention="conflict", sync="conflict", closed="true")
        second = dict(taskId=str(uuid4()), attention="claim")
        rows = [first, second]
        for name, snapshot in {
            "changed status": (status, rows, rows, [first], [first], rows, dict(status, online=False)),
            "changed list": (status, rows, rows, [first], [first], [first], status),
            "duplicate": (status, rows * 2, rows * 2, [first] * 2, [first] * 2, rows * 2, status),
            "wrong order": (status, rows, rows[::-1], [first], [first], rows, status),
            "missing conflict": (status, rows, rows, [], [first], rows, status),
            "wrong closed": (status, rows, rows, [first], [second], rows, status),
        }.items():
            probe = dict(self.sync, conflicts=1)
            scoped = (snapshot[0], probe, *snapshot[1:-1], probe, snapshot[-1])
            with self.subTest(name=name), patch.object(check_inbox,"read_lists",return_value=scoped):
                with self.assertRaises(ValueError):
                    check_inbox.check("fixture", "inbox")
