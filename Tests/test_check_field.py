from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path
import tempfile
import unittest

from Tests import check_field


class FieldChecklistTests(unittest.TestCase):
    def setUp(self):
        # Read the actual table so a template change cannot silently drop a check.
        source = Path(__file__).with_name("TeamReceipt.swift").read_text()
        table = source[source.index("| 现场项目"):].split('"""', 1)[0]
        self.blank = ("# Codex Team 现场核对清单\n验收程序 test（构建 72） · 日期 ____ · "
                      "项目代号 ____ · 复核人代号 ____\n" + table)
        self.complete = self.blank.replace("____", "private-1").replace("| 待验 | |", "| 通过 | private-2 |")

    def test_blank_complete_and_failure(self):
        issues = check_field.audit(self.blank)
        self.assertEqual(len(issues), 14)
        self.assertEqual(check_field.audit(self.complete), [])
        failed = self.complete.replace("| 通过 | private-2 |", "| 失败 | ____ |", 1)
        self.assertEqual(check_field.audit(failed), ["物理设备 · 失败", "物理设备缺记录号"])

    def test_missing_duplicate_and_unknown(self):
        row = next(line for line in self.complete.splitlines() if "| 回退 |" in line)
        self.assertEqual(check_field.audit(self.complete.replace(row + "\n", "")), ["回退缺行"])
        self.assertEqual(check_field.audit(self.complete.replace(row, row + "\n" + row)), ["回退重复"])
        for text in (self.complete * 2, self.complete.replace("回退", "private"),
                     self.complete.replace("记录号", "private"), self.complete + "\n回退 | 失败 | private |", self.complete + "\n| private |"):
            with self.assertRaises(ValueError):
                check_field.audit(text)

    def test_private_input_and_read_only(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "private.md"
            link = path.with_name("private-link")
            link.symlink_to(path)
            for data, code in [(self.complete.encode("utf-8-sig"), 0),
                               (self.complete.replace("通过", "private-result").encode(), 1),
                               (self.complete.replace("private-2", "").encode(), 1),
                               (b"private-invalid", 2), (b"\xff", 2), (b"x" * (check_field.LIMIT + 1), 2)]:
                path.write_bytes(data)
                stamp = path.stat().st_mtime_ns
                with redirect_stdout(StringIO()) as out, redirect_stderr(StringIO()) as err:
                    self.assertEqual(check_field.main([str(path)]), code)
                    self.assertEqual(check_field.main([str(link)]), 2)
                self.assertNotIn("private", out.getvalue() + err.getvalue())
                self.assertEqual(path.read_bytes(), data)
                self.assertEqual(path.stat().st_mtime_ns, stamp)
