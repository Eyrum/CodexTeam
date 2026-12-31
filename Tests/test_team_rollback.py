from contextlib import closing, redirect_stderr, redirect_stdout
import io
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest

import history_snapshot as snapshot
import team_rollback


TASK = "AAAAAAAA-1234-4321-8000-000000000001"


class TeamRollbackTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        source = self.root / "private.sqlite"

        def save(name):
            db.commit()
            directory = self.root / name
            return str(directory), snapshot.backup(source, directory)["sha256"]

        with closing(sqlite3.connect(source)) as db:
            db.execute("PRAGMA user_version=1")
            for table, columns in snapshot.TABLES.items():
                db.execute(f"CREATE TABLE {table} ({','.join(columns)})")
            db.execute("CREATE TABLE development_inbound_conflict(s,i)")
            job = dict(taskId=TASK, state="claimed", text="private-text")
            db.execute("INSERT INTO development VALUES('private-scope',?,?)", (TASK, json.dumps(job)))
            self.before = save("private-before")
            self.after = save("private-after")
            db.execute("INSERT INTO development_inbound_conflict VALUES('private-scope',?)", (TASK,))
            self.pending = save("private-pending")

    def invoke(self, code, *args):
        with redirect_stdout(io.StringIO()) as out, redirect_stderr(io.StringIO()) as err:
            result = team_rollback.main(list(args))
        self.assertEqual(result, code)
        for value in ("private", str(self.root), TASK, self.before[1], self.after[1], self.pending[1]):
            self.assertNotIn(value, out.getvalue() + err.getvalue())
        lines = out.getvalue().splitlines()
        if args[0] in ("record", "start"):
            if code == 2:
                self.assertEqual(lines, [])
            else:
                self.assertEqual(len(lines), 1)
                self.assertTrue(lines[0].strip())
                return lines[0]

    def record(self, session, role, pending=False):
        after = self.pending if pending else self.after
        return self.invoke(int(pending), "record", session, str(role), self.before[0], after[0],
                           "--expect-sha256", self.before[1], after[1])

    def test_three_to_five_roles_and_missing_receipts(self):
        for size in (3, 4, 5):
            with self.subTest(size=size):
                session = self.invoke(0, "start", str(size))
                records = [self.record(session, role) for role in range(size)]
                self.invoke(0, "check", session, *reversed(records))
                self.invoke(1, "check", session, *records[1:])
                self.invoke(1, "check", session, *records[:-1], self.record(session, size - 1, pending=True))

    def test_cli_separates_local_details_and_reports_roles(self):
        def run(code, *args):
            result = subprocess.run([sys.executable, "-B", team_rollback.__file__, *args],
                                    cwd=self.root, text=True, capture_output=True, timeout=15)
            self.assertEqual(result.returncode, code, result.stderr)
            for private in ("private", TASK, str(self.root), self.before[1], self.after[1], self.pending[1]):
                self.assertNotIn(private, result.stdout + result.stderr)
            if args[0] == "check":
                if code == 2:
                    self.assertEqual(result.stdout, "")
                    self.assertIn("回执重复", result.stderr)
                else:
                    self.assertEqual(result.stderr, "")
                return result.stdout
            if args[0] == "record":
                self.assertIn("原单变化", result.stderr)
            line, = result.stdout.splitlines()
            return line

        session = run(0, "start", "3")
        def record(role, pair, code):
            return run(code, "record", session, str(role), self.before[0], pair[0],
                       "--expect-sha256", self.before[1], pair[1])

        ok = [record(i, self.after, 0) for i in range(3)]
        pending = record(2, self.pending, 1)
        report = run(1, "check", session, pending, ok[1])
        self.assertEqual(report.splitlines()[:3], [
            "本轮已收 2/3 份回执", "缺少回执 · 协调者", "需在原机核对 · 成员 2"])
        self.assertIn("请暂停回退", report)
        run(2, "check", session, *ok, pending)
        complete = run(0, "check", session, *reversed(ok))
        self.assertIn("本轮已收 3/3 份回执", complete)
        self.assertIn("不能据此直接回退", complete)
        print("\nPASS team rollback CLI · separate receipt, missing coordinator, pending member and duplicate",
              file=sys.stderr)

    def test_invalid_duplicate_and_foreign_receipts(self):
        session = self.invoke(0, "start", "3")
        other = self.invoke(0, "start", "3")
        self.assertNotEqual(session, other)
        coordinator = self.record(session, 0)
        first = self.record(session, 1)
        for bad in ("private-bad-receipt", first, self.record(session, 1, pending=True), self.record(other, 2)):
            self.invoke(2, "check", session, coordinator, first, bad)

    def test_wrong_digests_and_same_database_issue_no_receipt(self):
        session = self.invoke(0, "start", "3")
        before, old = self.before
        after, new = self.pending
        self.assertNotEqual(old, new)
        for paths, hashes in [((before, after), (old, old)), ((before, after), (new, old)),
                              ((before, before), (old, old))]:
            self.invoke(2, "record", session, "0", *paths, "--expect-sha256", *hashes)

    def test_role_bounds_copy_errors_and_duplicate_pins(self):
        session = self.invoke(0, "start", "3")
        self.invoke(2, "start", "6")
        args = [self.before[0], self.after[0], "--expect-sha256", self.before[1], self.after[1]]
        self.invoke(2, "record", session, "3", *args)
        self.invoke(2, "record", session, "1", *args, *args[-3:])
        original = self.record(session, 1, pending=True)
        self.invoke(2, "check", session, original.replace(".review.", ".ok."))
        self.invoke(2, "check", session, original.replace(".1.", ".2."))
