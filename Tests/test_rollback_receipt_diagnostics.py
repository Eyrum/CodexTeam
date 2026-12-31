import subprocess
import sys
import unittest

import team_rollback


class RollbackReceiptDiagnosticsTests(unittest.TestCase):
    def cli(self, code, *args):
        result = subprocess.run([sys.executable, "-B", team_rollback.__file__, *args],
                                capture_output=True, text=True, timeout=15)
        self.assertEqual(result.returncode, code, result.stderr)
        if code == 2:
            self.assertEqual(result.stdout, "")
            self.assertIn("请暂停回退", result.stderr)
            self.assertNotIn("均未发现差异", result.stderr)
        else:
            self.assertEqual(result.stderr, "")
        if args[0] == "check":
            for private in args[1:]:
                self.assertNotIn(private, result.stdout + result.stderr)
        return result.stderr if code == 2 else result.stdout.strip()

    def test_all_copy_errors_and_missing_and_review_roles_in_one_pass(self):
        session = self.cli(0, "start", "4")
        other = self.cli(0, "start", "4")
        wrong = team_rollback.receipt(session, 3, True).replace(".review.", ".ok.")
        host = team_rollback.receipt(session, 0, False)
        report = self.cli(2, "check", session, team_rollback.receipt(session, 1, False),
                          "/private/test-backup", team_rollback.receipt(session, 1, True),
                          wrong, team_rollback.receipt(session, 4, True),
                          team_rollback.receipt(other, 3, True), team_rollback.receipt(session, 2, True),
                          host, host)
        for issue in ("第 2 份回执格式错误", "第 4 份回执校验失败", "第 5 份回执角色越界",
                      "第 6 份回执不属于本轮", "成员 1 回执重复且结论冲突（第 1、3 份）",
                      "协调者 回执重复（第 8、9 份）"):
            self.assertIn(issue, report)
        self.assertIn("缺少回执 · 成员 3", report.splitlines())
        self.assertIn("需在原机核对 · 成员 1、成员 2", report.splitlines())
        self.assertNotIn(other, report)
        self.assertNotIn("private", report)

    def test_conflicting_copies_cannot_hide_review_in_either_order(self):
        session = self.cli(0, "start", "3")
        host, first, last = [team_rollback.receipt(session, i, False) for i in range(3)]
        review = team_rollback.receipt(session, 1, True)
        for copies in ((review, first), (first, review)):
            report = self.cli(2, "check", session, copies[0], last, copies[1], host)
            self.assertIn("成员 1 回执重复且结论冲突（第 1、3 份）", report)
            self.assertIn("需在原机核对 · 成员 1", report.splitlines())
            self.assertNotIn("缺少回执", report)
        self.assertIn("缺少回执 · 成员 2", self.cli(1, "check", session, first, host))
        self.assertIn("本轮已收 3/3 份回执", self.cli(0, "check", session, last, first, host))
