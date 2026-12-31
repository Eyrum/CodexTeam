from contextlib import redirect_stderr, redirect_stdout
import base64
import io
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import history_snapshot as snapshot
import rollback_diff


TASK = "AAAAAAAA-1234-4321-8000-000000000001"
NEXT = "AAAAAAAA-1234-4321-8000-000000000002"
REVISION = "BBBBBBBB-1234-4321-8000-000000000003"


class RollbackDiffTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.source = self.root / "private.sqlite"
        self.db = sqlite3.connect(self.source)
        self.addCleanup(self.db.close)
        self.db.execute("PRAGMA user_version=1")
        for name, columns in snapshot.TABLES.items():
            self.db.execute(f"CREATE TABLE {name} ({','.join(columns)})")
        self.db.execute("CREATE TABLE development_inbound_conflict(s,i)")
        self.job = dict(taskId=TASK, state="claimed", text="private-text",
                        progress=dict(seq=1, phase="testing", message="private-summary", updatedAt=1))
        self.db.execute("INSERT INTO development VALUES('private-scope',?,?)", (TASK, json.dumps(self.job)))
        self.before = self.save("before")

    def save(self, name):
        self.db.commit()
        path = self.root / name
        snapshot.backup(self.source, path)
        return path

    def report(self, after, code):
        with redirect_stdout(io.StringIO()) as out, redirect_stderr(io.StringIO()) as err:
            self.assertEqual(rollback_diff.main([str(self.before), str(after)]), code)
        result = out.getvalue() + err.getvalue()
        self.assertNotIn("private", result)
        self.assertNotIn(str(self.root), result)
        self.assertNotIn(TASK, result)
        self.assertNotIn(REVISION, result)
        return result

    def run_cli(self, args):
        return subprocess.run([sys.executable, "-B", rollback_diff.__file__, *args],
                              capture_output=True, text=True, timeout=20)

    def test_remembered_topics_by_device(self):
        first, second = [base64.b64encode(bytes([i]) * 32).decode() for i in (1, 2)]
        topic = dict(projectId="private-project", conversationId="private-inbox")
        self.db.execute("INSERT INTO remembered_topic VALUES(?,?)", (first, json.dumps(topic)))
        saved = self.save("bound")
        self.assertIn("记忆主题新增 1 台", self.report(saved, 1))
        self.before = saved
        self.db.execute("UPDATE remembered_topic SET j=?", (json.dumps(topic, sort_keys=True),))
        self.assertIn("记录一致", self.report(self.save("reordered"), 0))
        self.db.execute("UPDATE remembered_topic SET device=?", (second,))
        result = self.report(self.save("different-device"), 1)
        self.assertIn("记忆主题新增 1 台 · 缺少 1 台 · 变化 0 台", result)
        self.assertNotIn(first, result)
        self.assertNotIn(second, result)
        topic["conversationId"] = "private-other"
        self.db.execute("UPDATE remembered_topic SET device=?,j=?", (first, json.dumps(topic)))
        result = self.report(self.save("rebound"), 1)
        self.assertIn("记忆主题新增 0 台 · 缺少 0 台 · 变化 1 台", result)
        self.assertIn("原单变化 0 单", result)

    def test_member_aliases_follow_devices_without_disclosing_names(self):
        first, second, third = [base64.b64encode(bytes([i]) * 32).decode() for i in (1, 2, 3)]
        left, right = "private-后端", "private-前端"

        def save_aliases(label, rows):
            self.db.execute("DELETE FROM member_alias")
            self.db.executemany("INSERT INTO member_alias VALUES(?,?)", rows)
            return self.save(label)

        self.before = save_aliases("named", [(first, left), (second, right)])
        reordered = save_aliases("reordered", [(second, right), (first, left)])
        self.assertIn("记录一致", self.report(reordered, 0))
        for label, rows, counts in [
            ("renamed", [(first, left), (second, left)], (0, 0, 1)),
            ("swapped", [(first, right), (second, left)], (0, 0, 2)),
            ("replaced", [(third, left), (second, right)], (1, 1, 0)),
            ("removed", [], (0, 2, 0)),
        ]:
            with self.subTest(label=label):
                result = self.report(save_aliases(label, rows), 1)
                added, missing, changed = counts
                self.assertIn(f"成员备注新增 {added} 台 · 缺少 {missing} 台 · 变化 {changed} 台", result)
                self.assertIn("原单变化 0 单", result)
                self.assertNotIn("记录一致", result)
                for device in (first, second, third):
                    self.assertNotIn(device, result)

    def help_job(self):
        self.job.update(incoming=False, questions=[
            dict(questionId=q, kind="help", text="private-question") for q in (REVISION, NEXT)],
            answers=[dict(questionId=REVISION, kind="advice", text="private-answer")])
        self.db.execute("UPDATE development SET j=?", (json.dumps(self.job),))

    def test_attempt_change_without_answer_change(self):
        self.help_job()
        self.before = self.save("before-draft")
        self.db.execute("INSERT INTO help_draft_attempt VALUES('private-scope',?,?)", (TASK, REVISION))
        after = self.save("attempted")
        self.assertIn("求助起草尝试新增 1 条 · 缺少 0 条", self.report(after, 1))
        self.before = after
        self.assertIn("记录一致", self.report(self.save("same"), 0))
        self.db.execute("UPDATE help_draft_attempt SET q=?", (NEXT,))
        report = self.report(self.save("substituted"), 1)
        self.assertIn("求助起草尝试新增 1 条 · 缺少 1 条 · 涉及原单 1 单", report)
        self.assertIn("原单变化 1 单", report)
        self.assertNotIn("问答变化", report)
        self.assertNotIn(NEXT, report)
        self.db.execute("DELETE FROM help_draft_attempt")
        self.assertIn("求助起草尝试新增 0 条 · 缺少 1 条", self.report(self.save("removed"), 1))

    def test_attempt_scope_and_other_changes_count_once(self):
        self.help_job()
        self.db.execute("INSERT INTO development SELECT 'other',i,j FROM development")
        self.db.execute("INSERT INTO help_draft_attempt VALUES('private-scope',?,?)", (TASK, REVISION))
        self.before = self.save("first-device")
        self.db.execute("UPDATE help_draft_attempt SET s='other'")
        self.job["progress"]["seq"] = 2
        self.db.execute("UPDATE development SET j=? WHERE s='other'", (json.dumps(self.job),))
        report = self.report(self.save("second-device"), 1)
        self.assertIn("原单变化 2 单", report)
        self.assertIn("涉及原单 2 单", report)
        self.assertIn("进度变化 1 单", report)

    def test_key_order_and_read_only(self):
        self.db.execute("UPDATE development SET j=?", (json.dumps(self.job, sort_keys=True),))
        after = self.save("after")
        files = list(self.before.iterdir()) + list(after.iterdir())
        stamps = [(path.read_bytes(), path.stat().st_mtime_ns) for path in files]
        self.assertIn("记录一致", self.report(after, 0))
        self.assertEqual(stamps, [(path.read_bytes(), path.stat().st_mtime_ns) for path in files])

    def test_changes_count_once_without_disclosing_content(self):
        self.job["progress"]["seq"] = 2
        self.job["questions"] = [dict(questionId="aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", text="private-question")]
        self.db.execute("UPDATE development SET j=?", (json.dumps(self.job),))
        self.db.execute("INSERT INTO development_pending VALUES('private-scope',?,?)", (TASK, REVISION))
        self.db.execute("INSERT INTO development_inbound_conflict VALUES('private-scope',?)", (TASK,))
        result = self.report(self.save("after"), 1)
        for label in ("原单", "进度", "问答", "待发版本", "接收冲突"):
            self.assertIn(label + "变化 1 单", result)

    def test_unchanged_outstanding_receipts_still_require_review(self):
        self.db.execute("INSERT INTO development_pending VALUES('private-scope',?,?)", (TASK, REVISION))
        self.before = self.save("pending")
        result = self.report(self.save("pending-again"), 1)
        self.assertIn("原单变化 0 单", result)
        self.assertIn("升级前待发 1 单", result)
        self.assertIn("升级后待发 1 单", result)
        self.assertNotIn("记录一致", result)

    def test_conflict_and_pending_overlap_counted_once(self):
        self.db.execute("INSERT INTO development_pending VALUES('private-scope',?,?)", (TASK, REVISION))
        self.db.execute("INSERT INTO development_inbound_conflict VALUES('private-scope',?)", (TASK,))
        self.before = self.save("both")
        result = self.report(self.save("both-again"), 1)
        self.assertEqual(result.count("接收冲突 1 单 · 重叠 1 单 · 合计 1 单"), 2)
        self.db.execute("DELETE FROM development_pending")
        self.before = self.save("conflict")
        self.assertIn("升级后待发 0 单 · 接收冲突 1 单", self.report(self.save("conflict-again"), 1))

    def test_event_order_is_local_to_each_scope(self):
        self.db.executemany("INSERT INTO e VALUES(?,?,'private-content',0)",
                            [(scope, event) for scope in ("private-a", "private-b")
                             for event in ("first", "second", "third")])
        self.before = self.save("ordered")
        self.db.execute("UPDATE e SET rowid=rowid+20 WHERE s='private-a'")
        self.report(self.save("interleaved"), 0)
        self.db.execute("UPDATE e SET rowid=rowid+50 WHERE i='first'")
        result = self.report(self.save("reversed"), 1)
        self.assertIn("原有共享事件相对顺序变化 2 个分区", result)
        self.assertIn("存储内容或确认标记变化 0 条", result)
        self.db.execute("DELETE FROM e WHERE i='first' AND s='private-a'")
        self.assertIn("相对顺序变化 1 个分区", self.report(self.save("partial"), 1))
        self.db.execute("DELETE FROM e WHERE i='first'")
        self.db.execute("INSERT INTO e VALUES('private-a','new','private-content',0)")
        self.assertNotIn("相对顺序变化", self.report(self.save("replacement"), 1))

    def test_confirmed_event_content_and_scope_changes(self):
        self.db.execute("INSERT INTO e VALUES('private-scope','private-id','private-event',0)")
        self.before = self.save("original-events")
        self.db.execute("UPDATE e SET j='private-replacement'")
        self.assertIn("存储内容或确认标记变化 1 条", self.report(self.save("edited"), 1))
        self.db.execute("UPDATE e SET s='private-other'")
        self.assertIn("共享事件新增 1 条 · 缺少 1 条", self.report(self.save("moved"), 1))

    def test_duplicate_event_or_invalid_flag_blocks_comparison(self):
        # Reproduce old snapshots with valid checksums and invalid receipts.
        with patch.object(snapshot, "check_event_receipts"):
            self.db.execute("INSERT INTO e VALUES('private-scope','private-id','private-event',2)")
            invalid = self.save("bad-flag")
            self.db.execute("UPDATE e SET p=0")
            self.db.execute("INSERT INTO e SELECT * FROM e")
            duplicate = self.save("duplicate")
        for path in (invalid, duplicate):
            self.report(path, 2)
            with self.assertRaisesRegex(ValueError, "共享事件"):
                snapshot.restore(path, self.root / "restore")
            self.assertFalse((self.root / "restore").exists())

    def test_unconfirmed_events_require_review_even_without_job_changes(self):
        self.db.execute("INSERT INTO e VALUES('private-scope','private-event','private-content',1)")
        pending = self.save("pending")
        self.assertIn("未确认共享事件 · 升级前 0 条 · 升级后 1 条", self.report(pending, 1))
        self.before = pending
        self.assertIn("升级前 1 条 · 升级后 1 条", self.report(self.save("same"), 1))
        self.db.execute("UPDATE e SET p=0")
        confirmed = self.save("confirmed")
        self.assertIn("升级前 1 条 · 升级后 0 条", self.report(confirmed, 1))
        self.before = confirmed
        self.assertNotIn("未确认共享事件", self.report(self.save("same-confirmed"), 0))

    def test_plan_and_member_reassignment_without_job_change(self):
        self.job.update(incoming=False)
        self.db.execute("UPDATE development SET j=?", (json.dumps(self.job),))
        self.db.execute("INSERT INTO dev_plan VALUES('private-plan',?)", (json.dumps(dict(id="private-plan")),))
        self.db.execute("INSERT INTO dev_child VALUES('private-plan',1,'private-scope',?)", (TASK,))
        self.before = self.save("assigned")
        self.assertIn("记录一致", self.report(self.save("unchanged"), 0))
        self.db.execute("UPDATE dev_plan SET j=?", (json.dumps(dict(id="private-plan", title="private-title")),))
        self.db.execute("UPDATE dev_child SET member=2")
        result = self.report(self.save("reassigned"), 1)
        self.assertIn("原单变化 0 单", result)
        for label in ("分工", "父任务"):
            self.assertIn(label + "新增 0 条 · 缺少 0 条 · 变化 1 条", result)

    def test_missing_handoff_without_job_change(self):
        self.job.update(incoming=False, state="blocked", closed=True)
        self.db.execute("UPDATE development SET j=?", (json.dumps(self.job),))
        self.db.execute("INSERT INTO development VALUES('other',?,?)",
                        (NEXT, json.dumps(dict(taskId=NEXT, incoming=False))))
        self.db.execute("INSERT INTO dev_plan VALUES('work',?)", (json.dumps(dict(id="work")),))
        self.db.execute("INSERT INTO dev_child VALUES('work',1,'private-scope',?)", (TASK,))
        self.db.execute("INSERT INTO dev_child VALUES('work',2,'other',?)", (NEXT,))
        self.db.execute("INSERT INTO dev_handoff VALUES(?,?)", (TASK, NEXT))
        self.before = self.save("handed-off")
        self.db.execute("DELETE FROM dev_handoff")
        self.assertIn("交接新增 0 条 · 缺少 1 条", self.report(self.save("lost"), 1))

    def test_legacy_plan_tables_unknown(self):
        self.help_job()
        self.db.execute("INSERT INTO help_draft_attempt VALUES('private-scope',?,?)", (TASK, REVISION))
        device = base64.b64encode(bytes(32)).decode()
        self.db.execute("INSERT INTO member_alias VALUES(?,?)", (device, "private-alias"))
        after = self.save("modern")
        for name in set(snapshot.TABLES) - snapshot.BUILD_15_TABLES:
            self.db.execute(f"DROP TABLE {name}")
        self.db.execute("DROP TABLE development_inbound_conflict")
        self.before = self.save("legacy")
        result = self.report(after, 1)
        self.assertIn("旧库未记录分工与交接", result)
        self.assertIn("旧库未记录求助起草尝试", result)
        self.assertNotIn("求助起草尝试新增", result)
        self.assertIn("旧库未记录成员备注，无法完整比较", result)
        self.assertNotIn("成员备注新增", result)
        self.assertNotIn(device, result)
        old = snapshot.digest(self.before / snapshot.DATABASE)
        new = snapshot.digest(after / snapshot.DATABASE)
        pinned = self.run_cli([self.before, after, "--expect-sha256", old, new])
        self.assertEqual(pinned.returncode, 1, pinned.stderr)
        self.assertEqual(pinned.stderr, "")
        self.assertEqual(pinned.stdout, result)
        self.assertIn("原单变化 0 单", pinned.stdout)
        self.assertNotIn("记录一致", pinned.stdout)

    def test_same_id_different_scope(self):
        self.db.execute("UPDATE development SET s='another'")
        self.assertIn("新增 1 单 · 缺少 1 单", self.report(self.save("after"), 1))

    def test_empty_backups_do_not_confirm_recovery(self):
        self.db.execute("DELETE FROM development")
        self.before = self.save("empty-before")
        self.assertIn("没有开发单", self.report(self.save("empty-after"), 1))

    def test_unknown_conflict_is_not_a_confirmed_change(self):
        self.db.execute("INSERT INTO development_inbound_conflict VALUES('private-scope',?)", (TASK,))
        after = self.save("with-conflict")
        self.db.execute("DROP TABLE development_inbound_conflict")
        self.before = self.save("legacy")
        result = self.report(after, 1)
        self.assertIn("原单变化 0 单", result)
        self.assertIn("无法完整比较", result)

    def test_legacy_conflicts_unknown(self):
        self.db.execute("DROP TABLE development_inbound_conflict")
        self.assertIn("无法完整比较", self.report(self.save("old"), 1))

    def test_pinned_pair_is_ordered_and_private(self):
        self.help_job()
        self.before = self.save("before-attempt")
        self.db.execute("INSERT INTO help_draft_attempt VALUES('private-scope',?,?)", (TASK, REVISION))
        after = self.save("after")
        old = snapshot.digest(self.before / snapshot.DATABASE)
        new = snapshot.digest(after / snapshot.DATABASE)
        paths = [self.before, after]
        flags = ["--expect-sha256", old.upper(), new]
        for case, argv, code in [
            ("正序", paths + flags, 1),
            ("目录颠倒", paths[::-1] + flags, 2),
            ("摘要颠倒", paths + [flags[0], new, old], 2),
            ("重复指定", paths + flags + flags, 2),
            ("摘要不符", paths + flags[:2] + [old], 2),
            ("摘要格式无效", paths + flags[:2] + ["private"], 2),
        ]:
            with self.subTest(case=case):
                report = self.run_cli(argv)
                self.assertEqual(report.returncode, code, report.stderr)
                if code == 2:
                    self.assertEqual(report.stdout, "")
                    self.assertIn("SHA-256", report.stderr)
                else:
                    self.assertEqual(report.stderr, "")
                    self.assertIn("升级后新增 0 单 · 缺少 0 单 · 原单变化 1 单", report.stdout)
                    self.assertIn("求助起草尝试新增 1 条 · 缺少 0 条 · 涉及原单 1 单", report.stdout)
                    self.assertIn("待核对 · ", report.stdout)
                    self.assertNotIn("问答变化", report.stdout)
                    self.assertNotIn("记录一致", report.stdout)
                for private in (old, new, "private", str(self.root), TASK, REVISION):
                    self.assertNotIn(private.lower(), (report.stderr + report.stdout).lower())

    def test_same_or_corrupt_backup(self):
        self.report(self.before, 2)
        after = self.save("private-after")
        (after / snapshot.MANIFEST).write_text("private-invalid")
        self.report(after, 2)
