from copy import deepcopy
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
from uuid import uuid4

from Tests import compare_inbox as inbox


class CompareInboxTests(unittest.TestCase):
    def setUp(self):
        self.run = str(uuid4())
        self.task = str(uuid4()).upper()
        self.row = dict(taskId=self.task, direction="outgoing", state="completed",
                        accepted="true", closed="true", repository="private/repo", text="private-text")
        self.probe = dict(revision=str(uuid4()), pairTag="d" * 64, state="ready", overlap=0, deliveries={})
        self.tags = dict(delivery="1" * 64, reviews="2" * 64)
        self.left, self.mapping = self.make("A")
        self.right, _ = self.make("B")
        self.key = next(iter(self.left["jobs"]))

    def make(self, side, run=None, topic="private-topic", rows=None):
        if rows is None:
            rows = [dict(self.row, direction="outgoing" if side == "A" else "incoming")]
        with patch.object(inbox.check_inbox, "checked_lists",
                          return_value=({"trusted":True}, self.probe, rows)):
            return inbox.snapshot("private-project", topic, side, run or self.run)

    def test_matching_and_redaction(self):
        self.assertEqual(inbox.differences(self.right, self.left), [])
        self.assertEqual(self.mapping, [(self.key[:12], self.task[:8])])
        raw = inbox.encoded(self.left).decode().lower()
        for private in (self.task, self.run, "private", self.probe["revision"]):
            self.assertNotIn(private.lower(), raw)
        fresh, _ = self.make("A", run=str(uuid4()))
        self.assertNotEqual(self.left["round"], fresh["round"])
        self.assertNotEqual(self.left["topic"], fresh["topic"])
        self.assertNotIn(self.key, fresh["jobs"])

    def test_direction_state_acceptance_and_close_are_independent(self):
        for changes, label in [({"direction":"outgoing"}, "方向"), (dict(state="submitted", **self.tags), "状态"),
                               ({"closed":False}, "关闭"), ({"accepted":False, "closed":False}, "验收")]:
            other = deepcopy(self.right)
            other["jobs"][self.key].update(changes)
            with self.subTest(label=label):
                issue, = inbox.differences(self.left, other)
                self.assertIn(label, issue)
                self.assertIn(self.key[:12], issue)
                self.assertNotIn(self.task, issue)

    def test_delivery_and_review_are_compared_by_task(self):
        self.row.update(state="submitted", taskId=self.task.lower(), headSHA="private-sha")
        item = inbox.locator(self.run, self.task)
        self.probe["deliveries"] = {item: self.tags}
        left, _ = self.make("A")
        right, _ = self.make("B", run=self.run.upper())
        self.assertEqual(inbox.differences(left, right), [])
        for secret in ("private", self.task.lower(), item, self.run):
            self.assertNotIn(secret, inbox.encoded(left).decode().lower())
        for field, expected, excluded in (("delivery", "交付记录", "评审记录"), ("reviews", "评审记录", "交付记录")):
            changed = deepcopy(right)
            changed["jobs"][self.key][field] = "f" * 64
            issue, = inbox.differences(left, changed)
            self.assertIn(expected, issue)
            self.assertNotIn(excluded, issue)
            self.assertNotIn("f" * 64, issue)
            self.assertIn(self.key[:12], issue)

    def test_missing_stale_or_unexpected_tags_block_export(self):
        item = inbox.locator(self.run, self.task)
        self.probe["deliveries"] = {item: self.tags}
        with self.assertRaisesRegex(ValueError, "清单不符"):
            self.make("A")
        self.row["state"] = "submitted"
        for tags in (None, {}, {"other":self.tags}, {item:dict(delivery="a"*64)},
                     {item:dict(self.tags, reviews="private")}, {item:dict(self.tags, text="private")}):
            self.probe["deliveries"] = tags
            with self.subTest(tags=tags), self.assertRaises(ValueError):
                self.make("A")
        self.probe.update(state="waiting", pairTag=None)
        with self.assertRaises(ValueError):
            self.make("A")
        del self.probe["deliveries"]
        waiting, _ = self.make("A")
        self.assertNotIn("reviews", waiting["jobs"][self.key])
        self.assertIn("等待", inbox.differences(waiting, self.right)[0])

    def test_old_files_and_malformed_delivery_records_fail_closed(self):
        with self.assertRaisesRegex(ValueError, "旧文件仅含状态"):
            inbox.differences(dict(self.left, format="CodexTeam.inbox.1"), self.right)
        for fields in (self.tags, dict(state="submitted"), dict(state="submitted", **dict(self.tags, reviews=1)),
                       dict(state="submitted", **dict(self.tags, delivery="abc"))):
            record = deepcopy(self.left)
            record["jobs"][self.key].update(fields)
            with self.subTest(fields=fields), self.assertRaises(ValueError):
                inbox.validate(record)

    def test_same_prefix_different_originals_and_missing_records(self):
        other = self.task[:8] + str(uuid4()).upper()[8:]
        right, _ = self.make("B", rows=[dict(self.row, direction="incoming", taskId=other)])
        issues = " ".join(inbox.differences(self.left, right))
        self.assertIn("A 端缺单", issues)
        self.assertIn("B 端缺单", issues)
        a, _ = self.make("A", rows=[])
        b, _ = self.make("B", rows=[])
        self.assertTrue(inbox.differences(a, b))
        with self.assertRaisesRegex(ValueError, "另一端"):
            inbox.differences(a, a)

    def test_waiting_and_outstanding_receipts_block_match(self):
        waiting = dict(self.right, state="waiting", pair=None)
        self.assertIn("等待", inbox.differences(self.left, waiting)[0])
        self.left["jobs"][self.key]["sync"] = "pending"
        self.right["jobs"][self.key]["sync"] = "conflict"
        self.right["overlap"] = 1
        issues = " ".join(inbox.differences(self.left, self.right))
        self.assertIn("A 端待回执", issues)
        self.assertIn("B 端有冲突", issues)
        self.assertIn("同时待发", issues)

    def test_round_topic_and_binding_must_match(self):
        different_run, _ = self.make("B", run=str(uuid4()))
        different_topic, _ = self.make("B", topic="another")
        for right, label in [(different_run, "轮次"), (different_topic, "主题"),
                             (dict(self.right, pair="e" * 64), "绑定")]:
            with self.subTest(label=label), self.assertRaisesRegex(ValueError, label):
                inbox.differences(self.left, right)

    def test_invalid_export_and_duplicate_ids(self):
        with self.assertRaises(ValueError):
            self.make("A", run="bad")
        with self.assertRaises(ValueError):
            self.make("A", rows=[self.row, dict(self.row, taskId=self.task.lower())])
        for state in ("invitation", "unsupported"):
            self.probe["state"] = state
            with self.assertRaises(ValueError):
                self.make("A")
        self.probe["state"] = "ready"
        self.probe.pop("pairTag")
        with self.assertRaises(ValueError):
            self.make("A")

    def test_invalid_states_fields_and_counts(self):
        for change in (dict(state="pending"), dict(accepted=False), dict(sync="wrong"),
                       dict(accepted=1), dict(state="other"), dict(text="private")):
            with self.subTest(change=change), self.assertRaises(ValueError):
                record = deepcopy(self.left)
                record["jobs"][self.key].update(change)
                inbox.validate(record)
        for change in (dict(overlap=True), dict(overlap=1), dict(pair=""), dict(device="private")):
            with self.assertRaises(ValueError):
                inbox.validate(dict(self.left, **change))
        for state in ("cancelled", "rejected", "blocked"):
            self.left["jobs"][self.key].update(state=state, accepted=False)
            inbox.validate(self.left)

    def test_exclusive_write_and_strict_offline_loading(self):
        with TemporaryDirectory() as directory:
            path = Path(directory) / "a.json"
            inbox.save(self.left, path)
            self.assertEqual(path.stat().st_mode & 0o077, 0)
            with self.assertRaises(FileExistsError):
                inbox.save(self.right, path)
            with patch.object(inbox.check_inbox, "query", side_effect=AssertionError("unexpected MCP call")):
                self.assertEqual(inbox.load(path), self.left)
            link = path.with_name("link.json")
            link.symlink_to(path)
            with self.assertRaises(OSError):
                inbox.load(link)
            raw = path.read_bytes()
            for damaged in (b'{"side":"A",' + raw[1:], raw[:-1], b"x" * (inbox.LIMIT + 1)):
                path.write_bytes(damaged)
                with self.assertRaises(ValueError):
                    inbox.load(path)
