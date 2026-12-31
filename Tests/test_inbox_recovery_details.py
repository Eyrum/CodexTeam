from contextlib import redirect_stdout
from io import StringIO
import unittest
from unittest.mock import patch

from Tests import check_inbox


class RecoveryDetailsTests(unittest.TestCase):
    def test_only_local_counts_and_replay_hint(self):
        status = dict(local={}, remote={}, trusted=True)
        row = dict(taskId="12345678-private", direction="incoming", state="submitted",
                   questionCount="2", reviewCount="1", questionId="private", reviewId="private",
                   repository="private", sync="pending", replaying="true")
        result = status, None, [row], [], [row], [], "summary"
        out = StringIO()
        with patch.object(check_inbox, "checked_lists", return_value=result), redirect_stdout(out):
            check_inbox.check("project", "topic")
        report = out.getvalue()
        self.assertIn("12345678 · 补发待确认", report)
        self.assertIn("提问 2 轮 · 评审 1 轮", report)
        self.assertNotIn("private", report)

    def test_progress_and_reply_counts(self):
        row = dict(taskId="12345678-private", progressSeq="3", questionCount="2", answerCount="1",
                   reviewCount="1", reviewReplyCount="0", message="private")
        self.assertEqual(check_inbox.recovery_details([row]),
                         ["12345678 · 进度序号 3 · 提问 2 轮 · 评审 1 轮 · 答复 1 轮 · 评审回应 0 轮"])
        for change in [dict(progressSeq="0"), dict(progressSeq=True), dict(answerCount="3"),
                       dict(reviewReplyCount="2"), dict(answerCount="-1")]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                check_inbox.recovery_details([{**row, **change}])
        del row["questionCount"]
        with self.assertRaises(ValueError):
            check_inbox.recovery_details([row])

    def test_legacy_and_normal_pending_do_not_imply_replay_or_zero(self):
        rows = [dict(taskId="12345678", sync="pending"), dict(taskId="87654321", reviewCount="0")]
        self.assertEqual(check_inbox.recovery_details(rows), ["87654321 · 评审 0 轮"])

    def test_inconsistent_replay_and_invalid_counts(self):
        for fields in [dict(replaying="true"), dict(replaying="true", sync="conflict"),
                       dict(replaying=True, sync="pending"), dict(reviewCount=False),
                       dict(questionCount="private"), dict(questionCount="01"), dict(reviewCount="-1")]:
            with self.subTest(fields=fields), self.assertRaises(ValueError) as caught:
                check_inbox.recovery_details([dict(taskId="12345678", **fields)])
            self.assertNotIn("private", str(caught.exception))

    def test_round_baselines_even_when_totals_match(self):
        row = dict(taskId="ABCDEF12-private", direction="incoming", state="submitted",
                   questionCount="2", reviewCount="1")
        result = dict(trusted=True), None, [row], [], [], [], "summary"
        baseline = [("abcdef12", "questions", "2"), ("ABCDEF12", "reviews", "1")]
        with patch.object(check_inbox, "checked_lists", return_value=result), redirect_stdout(StringIO()):
            check_inbox.check("project", "topic", expect=[1, 0, 0, 0], expect_rounds=baseline)
            row["questionCount"] = "1"
            with self.assertRaisesRegex(ValueError, "提问轮数不符"):
                check_inbox.check("project", "topic", expect=[1, 0, 0, 0], expect_rounds=baseline)

    def test_unknown_ambiguous_or_invalid_baselines(self):
        row = dict(taskId="abcdef12-private", reviewCount="0")
        zero = ("ABCDEF12", "reviews", "0")
        for rows, checks in [([], [zero]), ([row, row], [zero]), ([row], [zero, zero]),
                             ([row], [("abcdef12", "questions", "0")]),
                             ([row], [("abcdef12", "reviews", "00")]),
                             ([row], [("abcdef12", "invalid", "0")]),
                             ([row], [("abc", "reviews", "0")])]:
            with self.subTest(checks=checks), self.assertRaises(ValueError) as caught:
                check_inbox.check_rounds(rows, checks)
            self.assertNotIn("private", str(caught.exception))
