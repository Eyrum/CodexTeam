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
