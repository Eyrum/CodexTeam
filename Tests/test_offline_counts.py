from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from Tests import compare_inbox as inbox


class OfflineCountsTests(unittest.TestCase):
    def compare(self, *args, sync=None):
        with TemporaryDirectory() as folder:
            paths = []
            for side, direction in (("B", "incoming"), ("A", "outgoing")):
                row = dict(state="completed", direction=direction, accepted=True, closed=True, sync=sync)
                record = dict(format=inbox.FORMAT, round="a"*64, topic="b"*64, pair="c"*64,
                              side=side, state="ready", overlap=0, jobs={"d"*64: row})
                path = Path(folder) / side
                inbox.save(record, path)
                paths.append(str(path))
            output = StringIO()
            with patch("sys.argv", ["compare_inbox.py", "compare", *paths, *args]), redirect_stdout(output):
                code = inbox.main()
            return code, output.getvalue()

    def test_matching_files_can_both_be_incomplete(self):
        self.assertEqual(self.compare()[0], 0)
        self.assertEqual(self.compare("--expect-counts", "1", "1")[0], 0)
        for total, closed in [("2", "1"), ("1", "0"), ("6", "6")]:
            with self.subTest(total=total, closed=closed):
                code, report = self.compare("--expect-counts", total, closed)
                self.assertEqual(code, 1)
                for side in "AB":
                    self.assertIn(f"{side} 端预期共 {total} 单、关闭 {closed} 单，实际共 1 单、关闭 1 单", report)
                self.assertNotIn("记录一致", report)

    def test_matching_counts_do_not_override_sync_issues(self):
        for sync in ("pending", "conflict"):
            self.assertEqual(self.compare("--expect-counts", "1", "1", sync=sync)[0], 1)

    def test_impossible_baseline(self):
        for counts in [("1", "2"), ("1", "-1"), ("-1", "0")]:
            with self.assertRaisesRegex(ValueError, "预期总数"):
                self.compare("--expect-counts", *counts)

    def test_duplicate_baseline_is_rejected(self):
        with redirect_stderr(StringIO()) as error, self.assertRaises(SystemExit) as result:
            self.compare("--expect-counts", "2", "2", "--expect-counts", "1", "1")
        self.assertEqual(result.exception.code, 2)
        self.assertIn("--expect-counts 重复", error.getvalue())
