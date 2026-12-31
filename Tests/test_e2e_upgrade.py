from contextlib import redirect_stderr, redirect_stdout
import io
from pathlib import Path
import sys
import tempfile
import unittest

from Tests.run_e2e import run_stage, upgrade_markers


class UpgradeStageTests(unittest.TestCase):
    report = """PASS before · 构建 15 · 原单 ABCD1234 · 未确认评审 1 · 待同步 1
PASS build 15 snapshot · 旧库统计与还原一致
PASS backup lock · 测试
PASS upgrade · 构建 72 · 新单 ABCD5678
PASS rollback diff · 升级前后副本
PASS rollback digest · 升级前摘要
PASS rollback · 构建 15 · 开发单 1 · 待同步 1
PASS reopen · 构建 72 · 开发单 2 · 待同步 1
PASS restore lock · 测试
PASS upgrade rehearsal · 测试"""

    def check_report(self, report):
        with tempfile.TemporaryDirectory() as directory, redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            runner = Path(directory)
            (runner / "tmp").mkdir()
            run_stage("升级", [sys.executable, "-I", "-c", "import sys; print(sys.argv[1])", report],
                      runner, {"PYTHONIOENCODING": "utf-8"}, upgrade_markers("15", "72"))

    def test_verified_rehearsal(self):
        self.check_report(self.report)
        for old in ("14", "29", "69"):
            self.assertNotIn("PASS build 15 snapshot", upgrade_markers(old, "72"))

    def test_wrong_build_missing_phase_and_wrong_counts(self):
        for marker in ("upgrade · 构建 72", "rollback · 构建 15", "reopen · 构建 72",
                       "开发单 1", "开发单 2", "待同步 1", "build 15 snapshot",
                       "rollback diff", "rollback digest"):
            with self.subTest(marker=marker), self.assertRaisesRegex(RuntimeError, "缺少验收标记"):
                self.check_report(self.report.replace(marker, marker + "0"))

    def test_reject_mixed_reordered_and_trailing_duplicate_phases(self):
        lines = self.report.splitlines()
        swapped = lines.copy()
        swapped[6], swapped[7] = swapped[7], swapped[6]
        for report in (swapped, lines + [lines[-1]], lines + [lines[3].replace("72", "71")],
                       [lines[0], *lines], lines + lines):
            with self.subTest(report=report), self.assertRaisesRegex(RuntimeError, "升级演练阶段"):
                self.check_report("\n".join(report))
        self.check_report("普通诊断\n" + self.report + "\nPASS unrelated")

    def test_invalid_target(self):
        for value in (None, 72, "72.0", "072", "15", "14"):
            with self.subTest(value=value), self.assertRaises(RuntimeError):
                upgrade_markers("15", value)
