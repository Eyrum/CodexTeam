import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from uuid import uuid4

import history_snapshot as snapshot
import rollback_diff
import team_rollback


class RollbackOrderTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.source = Path(folder.name) / "private.sqlite"
        self.db = sqlite3.connect(self.source)
        self.addCleanup(self.db.close)
        self.db.execute("PRAGMA user_version=1")
        for table, columns in snapshot.TABLES.items():
            self.db.execute(f"CREATE TABLE {table} ({','.join(columns)})")
        self.db.execute("CREATE TABLE development_inbound_conflict(s,i)")
        self.private = ["private", str(self.source.parent)]
        for _ in range(2):
            parent = str(uuid4()).upper()
            self.private.append(parent[:8])
            plan = dict(id=parent, title="private-plan",
                        topic=dict(projectId="private-project", conversationId="private-topic"))
            self.db.execute("INSERT INTO dev_plan VALUES(?,?)", (parent, json.dumps(plan)))
            for member in (1, 2):
                scope, task = f"private-{member}", str(uuid4()).upper()
                self.private.append(task[:8])
                job = dict(taskId=task, incoming=False, state="claimed", text="private-text")
                self.db.execute("INSERT INTO development VALUES(?,?,?)", (scope, task, json.dumps(job)))
                self.db.execute("INSERT INTO dev_child VALUES(?,?,?,?)", (parent, member, scope, task))
        self.before = self.save("before")

    def save(self, name):
        self.db.commit()
        path = self.source.with_name(name)
        snapshot.backup(self.source, path)
        return path

    def check_order(self, expected=None):
        pending, lines = rollback_diff.compare(self.before, self.save("after"))
        self.assertEqual(pending, expected is not None)
        self.assertEqual([line for line in lines if "相对顺序变化" in line], [expected] if expected else [])
        self.assertIn("升级后新增 0 单 · 缺少 0 单 · 原单变化 0 单", lines)
        for value in self.private:
            self.assertNotIn(value.lower(), "\n".join(lines).lower())

    def test_job_order_by_scope(self):
        self.db.execute("UPDATE development SET rowid=rowid+10 WHERE rowid<=2")
        self.check_order("原有开发单相对顺序变化 2 个分区")

    def test_global_plan_order(self):
        self.db.execute("UPDATE dev_plan SET rowid=10 WHERE rowid=1")
        self.check_order("原有父任务相对顺序变化")

    def test_child_order_by_parent(self):
        self.db.execute("UPDATE dev_child SET rowid=10 WHERE rowid=1")
        self.check_order("原有分工单相对顺序变化 1 个父任务")

    def test_renumbering_and_interleaving_preserve_local_order(self):
        self.db.execute("UPDATE development SET rowid=rowid+10 WHERE s='private-1'")
        self.db.execute("UPDATE dev_plan SET rowid=rowid+10")
        self.db.execute("UPDATE dev_child SET rowid=rowid+10 WHERE member=2")
        self.check_order()

    def test_insertions_and_removals_are_not_reordering(self):
        self.db.execute("DELETE FROM development WHERE i IN (SELECT i FROM dev_child WHERE parent="
                        "(SELECT id FROM dev_plan WHERE rowid=1))")
        self.db.execute("DELETE FROM dev_child WHERE parent=(SELECT id FROM dev_plan WHERE rowid=1)")
        self.db.execute("DELETE FROM dev_plan WHERE rowid=1")
        task = str(uuid4()).upper()
        self.db.execute("INSERT INTO development VALUES('private-1',?,?)",
                        (task, json.dumps(dict(taskId=task, incoming=False, state="claimed"))))
        pending, lines = rollback_diff.compare(self.before, self.save("replacement"))
        self.assertTrue(pending)
        self.assertIn("升级后新增 1 单 · 缺少 2 单 · 原单变化 0 单", lines)
        self.assertNotIn("相对顺序变化", "\n".join(lines))

    def test_team_receipt_for_order_only_change(self):
        def run(code, *args):
            result = subprocess.run([sys.executable, "-B", team_rollback.__file__, *args],
                                    text=True, capture_output=True, timeout=15)
            self.assertEqual(result.returncode, code, result.stderr)
            for value in ("private", str(self.source.parent)):
                self.assertNotIn(value, result.stdout + result.stderr)
            return result

        unchanged = self.save("unchanged")
        self.db.execute("UPDATE dev_child SET rowid=10 WHERE rowid=1")
        reordered = self.save("reordered")
        session = run(0, "start", "3").stdout.strip()
        receipts = []
        for role, after in enumerate((unchanged, reordered, unchanged)):
            pins = [snapshot.digest(path / snapshot.DATABASE) for path in (self.before, after)]
            result = run(int(role == 1), "record", session, str(role), self.before, after, "--expect-sha256", *pins)
            if role == 1:
                self.assertIn("原有分工单相对顺序变化 1 个父任务", result.stderr)
            receipt, = result.stdout.splitlines()
            self.assertEqual(receipt, team_rollback.receipt(session, role, role == 1))
            receipts.append(receipt)
        report = run(1, "check", session, *receipts).stdout
        self.assertIn("本轮已收 3/3 份回执", report)
        self.assertIn("需在原机核对 · 成员 1", report)
        self.assertNotIn("分工单", report)
