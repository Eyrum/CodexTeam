import unittest
from unittest.mock import patch

from Tests import check_inbox


class TestInboxCheck(unittest.TestCase):
    def test_rejects_unstable_or_inconsistent_lists(self):
        status = dict(online=True, trusted=True, local={}, remote={})
        first = dict(taskId="a", attention="conflict", sync="conflict", closed="true")
        second = dict(taskId="b", attention="claim")
        rows = [first, second]
        for name, snapshot in {
            "changed status": (status, rows, rows, [first], [first], rows, dict(status, online=False)),
            "changed list": (status, rows, rows, [first], [first], [first], status),
            "duplicate": (status, rows * 2, rows * 2, [first] * 2, [first] * 2, rows * 2, status),
            "wrong order": (status, rows, rows[::-1], [first], [first], rows, status),
            "missing conflict": (status, rows, rows, [], [first], rows, status),
            "wrong closed": (status, rows, rows, [first], [second], rows, status),
        }.items():
            with self.subTest(name=name), patch.object(check_inbox,"read_lists",return_value=snapshot):
                with self.assertRaises(ValueError):
                    check_inbox.check("fixture", "inbox")
