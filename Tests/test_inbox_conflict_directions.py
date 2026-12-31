import unittest
from uuid import uuid4

from Tests import check_inbox


class InboxConflictDirectionTests(unittest.TestCase):
    def test_conflicts_show_direction_and_pending_per_order(self):
        rows = [dict(taskId=task, sync="conflict", conflictDirection=direction, alsoPending=pending,
                     message="private") for task, direction, pending in [
                         ("ABCDEF12-private", "inbound", "false"), ("abcdef12-other", "inbound", "true"),
                         ("12345678-private", "outbound", "true"), ("87654321-private", "both", "true")]]
        details = check_inbox.recovery_details(rows)
        self.assertEqual(len(details), 4)
        for line, (prefix, direction, pending) in zip(details, [
                ("ABCDEF12#1", "接收冲突", "无待发"), ("abcdef12#2", "接收冲突", "同时待发"),
                ("12345678", "发送冲突", "同时待发"), ("87654321", "双向冲突", "同时待发")]):
            self.assertTrue(line.startswith(prefix))
            self.assertIn(direction, line)
            self.assertIn(pending, line)
            self.assertNotIn("private", line)
            self.assertNotIn("other", line)

    def test_invalid_conflict_fields_do_not_echo_values(self):
        row = dict(taskId="12345678-private", sync="conflict")
        fields = dict(conflictDirection="inbound", alsoPending="false")
        for change in [dict(conflictDirection="inbound"), dict(alsoPending="false"),
                       dict(fields, sync="pending"), dict(fields, sync=None),
                       dict(fields, conflictDirection="private"), dict(fields, conflictDirection=[]),
                       dict(fields, alsoPending=False), dict(fields, alsoPending="private"),
                       dict(fields, conflictDirection="outbound"), dict(fields, conflictDirection="both")]:
            with self.subTest(change=change):
                with self.assertRaises(ValueError) as caught:
                    check_inbox.recovery_details([dict(row, **change)])
                self.assertNotIn("private", str(caught.exception))

    def test_overlap_checks_distinguish_legacy_from_partial_or_inconsistent_rows(self):
        status = dict(trusted=True)
        snapshot = dict(state="ready", revision=str(uuid4()), pending=2, conflicts=2, overlap=1)
        first = dict(taskId="12345678", sync="conflict")
        second = dict(taskId="87654321", sync="conflict")
        pending = dict(taskId="33333333", sync="pending")
        inbound = dict(first, conflictDirection="inbound", alsoPending="false")
        outbound = dict(second, conflictDirection="outbound", alsoPending="true")
        self.assertIn("方向未知", "\n".join(check_inbox.recovery_details([first])))
        for rows in [[first, second, pending], [inbound, outbound, pending]]:
            self.assertIn("两项重叠 1", check_inbox.sync_summary(status, snapshot, rows))
        for rows in [[first, outbound, pending], [inbound, second, pending],
                     [dict(inbound, alsoPending="true"), outbound, pending],
                     [inbound, dict(second, conflictDirection="inbound", alsoPending="false"), pending]]:
            with self.subTest(rows=rows), self.assertRaises(ValueError):
                check_inbox.sync_summary(status, snapshot, rows)
