from copy import deepcopy
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
import os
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

    def test_recovery_retains_round_labels_and_redaction(self):
        item = inbox.locator(self.run, self.task)
        tags = dict(progress="3" * 64, dialogue="4" * 64)
        self.probe["recovery"] = {item: tags}
        self.row["taskId"] = self.task.lower()
        left, mapping = self.make("A")
        right, _ = self.make("B", run=self.run.upper())
        self.assertEqual(left["format"], "CodexTeam.inbox.3")
        self.assertEqual(mapping, self.mapping)
        for field in ("round", "topic", "pair"):
            self.assertEqual(left[field], self.left[field])
        self.assertEqual(left["jobs"][self.key], dict(self.left["jobs"][self.key], **tags))
        self.assertEqual(inbox.differences(right, left), [])
        self.assertEqual(inbox.pair_summary(left), "两份收件箱记录一致 · 1 单 · 进度和问答记录一致 · 无 PR/MR 交付")
        self.assertIn("未核对进度和问答", inbox.pair_summary(self.left))
        with self.assertRaisesRegex(ValueError, "版本不同"):
            inbox.differences(left, self.right)
        with TemporaryDirectory() as directory:
            path = Path(directory) / "A.json"
            inbox.save(left, path)
            self.assertEqual(inbox.load(path), left)
            for secret in ("private", self.task.lower(), self.run, item):
                self.assertNotIn(secret, path.read_text().lower())

    def test_recovery_distinguishes_progress_dialogue_and_delivery(self):
        item = inbox.locator(self.run, self.task)
        other = str(uuid4()).upper()
        self.probe["recovery"] = {
            item: dict(progress="a" * 64, dialogue="b" * 64),
            inbox.locator(self.run, other): dict(progress="c" * 64, dialogue="e" * 64)}
        self.probe["deliveries"] = {item: self.tags}
        rows = [dict(self.row, state="submitted"), dict(self.row, taskId=other)]
        left, _ = self.make("A", rows=rows)
        right, _ = self.make("B", rows=[dict(row, direction="incoming") for row in reversed(rows)])
        self.assertEqual(inbox.differences(left, right), [])
        self.assertEqual(inbox.pair_summary(left),
                         "两份收件箱记录一致 · 2 单 · 进度和问答记录一致 · PR/MR 交付与评审记录一致 1 单")
        for field, name in (("progress", "进度"), ("dialogue", "问答"),
                            ("delivery", "交付记录"), ("reviews", "评审记录")):
            changed = deepcopy(right)
            changed["jobs"][self.key][field] = "f" * 64
            self.assertEqual(inbox.differences(left, changed), [f"{self.key[:12]} · {name}不一致"])
        other_key, = right["jobs"].keys() - {self.key}
        right["jobs"][other_key].update(progress="f" * 64, dialogue="f" * 64)
        self.assertEqual(inbox.differences(left, right), [f"{other_key[:12]} · 进度不一致、问答不一致"])

    def test_recovery_rejects_bad_probes_and_rows(self):
        item = inbox.locator(self.run, self.task)
        tags = dict(progress="3" * 64, dialogue="4" * 64)
        for bad in (None, [], {}, {"other": tags}, {item: tags, "other": tags},
                    {item: dict(tags, text="private")}, {item: dict(progress="3" * 64)},
                    {item: dict(tags, dialogue="A" * 64)}, {item: dict(tags, progress="3" * 63)}):
            self.probe["recovery"] = bad
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                self.make("A")
        self.probe["recovery"] = {}
        empty, _ = self.make("A", rows=[])
        self.assertEqual(empty["format"], inbox.RECOVERY_FORMAT)
        self.probe = dict(state="waiting", recovery={}, overlap=0)
        with self.assertRaises(ValueError):
            self.make("A", rows=[])
        enriched = dict(self.left, jobs={self.key: dict(self.left["jobs"][self.key], **tags)})
        for record in (enriched, dict(self.left, format=inbox.RECOVERY_FORMAT),
                       dict(enriched, format=inbox.RECOVERY_FORMAT, state="waiting", pair=None)):
            with self.assertRaises(ValueError):
                inbox.validate(record)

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

    def test_offline_counts_include_hidden_pending_once(self):
        other = "f" * 64
        clean = [dict(item, round=other) for item in deepcopy([self.left, self.right])]
        row = self.left["jobs"][self.key]
        row["sync"] = "conflict"
        self.left["jobs"]["1" * 64] = dict(row, sync="pending")
        self.left["jobs"]["2" * 64] = dict(row, closed=False)
        self.left["overlap"] = 1
        files = self.batch_files(self.right, self.left, *clean)
        expected = ["A 端 · 全部 3 · 已关闭 2 · 待同步 3（待发 2 · 冲突 2 · 重叠 1）",
                    "B 端 · 全部 1 · 已关闭 1 · 待同步 0（待发 0 · 冲突 0 · 重叠 0）"]
        with patch("sys.argv", ["compare_inbox.py", "compare", *map(str, files[:2])]), redirect_stdout(StringIO()) as out:
            self.assertEqual(inbox.main(), 1)
        self.assertEqual(out.getvalue().splitlines()[:2], expected)
        matched, lines = inbox.compare_many(files, 2)
        self.assertFalse(matched)
        self.assertEqual([line.split(" · ", 2)[2] for line in lines if "端 · 全部" in line], expected)
        self.assertNotIn(self.key, out.getvalue() + " ".join(lines))

    def test_no_pair_counts_for_mixed_bindings(self):
        files = self.batch_files(self.left, dict(self.right, pair="e" * 64))
        matched, lines = inbox.compare_many(files, 2)
        self.assertFalse(matched)
        self.assertIn("不同绑定", " ".join(lines))
        self.assertNotIn("端 · 全部", " ".join(lines))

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

    def test_incomplete_export_is_not_published(self):
        with TemporaryDirectory() as directory:
            path = Path(directory) / "A.json"

            def truncate(fd):
                self.assertFalse(path.exists())
                os.ftruncate(fd, 1)

            for failure, expected in [(OSError("disk full"), OSError), (truncate, ValueError)]:
                with self.subTest(failure=failure), patch.object(os, "fsync", side_effect=failure):
                    with self.assertRaises(expected):
                        inbox.save(self.left, path)
                    self.assertEqual(list(path.parent.iterdir()), [])
            with patch.object(os, "link", side_effect=OSError("unsupported")):
                with self.assertRaisesRegex(ValueError, "硬链接"):
                    inbox.save(self.left, path)
            self.assertEqual(list(path.parent.iterdir()), [])
            inbox.save(self.left, path)
            self.assertEqual(inbox.load(path), self.left)
            self.assertEqual(list(path.parent.iterdir()), [path])

    def test_replaced_staging_file_is_not_published_or_removed(self):
        with TemporaryDirectory() as directory:
            path = Path(directory) / "A.json"

            def replace_stage(fd):
                stage, = path.parent.iterdir()
                stage.unlink()
                stage.write_bytes(b"other")

            with patch.object(os, "fsync", side_effect=replace_stage):
                with self.assertRaisesRegex(ValueError, "临时文件已变化"):
                    inbox.save(self.left, path)
            self.assertFalse(path.exists())
            replacement, = path.parent.iterdir()
            self.assertEqual(replacement.read_bytes(), b"other")

    def test_destination_appearing_during_export_is_preserved(self):
        with TemporaryDirectory() as directory:
            path = Path(directory) / "B.json"

            def create_competing_file(fd):
                self.assertFalse(path.exists())
                path.write_bytes(b"existing")

            with patch.object(os, "fsync", side_effect=create_competing_file):
                with self.assertRaises(FileExistsError):
                    inbox.save(self.right, path)
            self.assertEqual(path.read_bytes(), b"existing")
            self.assertEqual(list(path.parent.iterdir()), [path])

    def test_cleanup_failure_keeps_successful_export(self):
        with TemporaryDirectory() as directory:
            path = Path(directory) / "A.json"
            args = ["compare_inbox.py", "export", "project", "topic", "A", self.run, str(path)]
            with patch.object(inbox, "snapshot", return_value=(self.left, self.mapping)), \
                    patch("sys.argv", args), patch.object(os, "unlink", side_effect=OSError("cleanup")), \
                    redirect_stdout(StringIO()) as output, redirect_stderr(StringIO()) as warning:
                self.assertEqual(inbox.main(), 0)
            self.assertIn("已导出 A 端", output.getvalue())
            self.assertIn("临时副本未能清理", warning.getvalue())
            self.assertEqual(inbox.load(path), self.left)
            stage, = path.parent.glob(".CodexTeam-*.tmp")
            self.assertTrue(stage.samefile(path))

    def batch_files(self, *records):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        files = []
        for index, record in enumerate(records):
            path = Path(directory.name) / f"private-{index}.json"
            inbox.save(record, path)
            files.append(path)
        return files

    def test_batch_pairs_by_full_round_offline(self):
        run = self.left["round"]
        other = run[:12] + ("0" if run[12] != "0" else "1") + run[13:]
        files = self.batch_files(self.left, dict(self.right, round=other),
                                 self.right, dict(self.left, round=other))
        before = [(p.read_bytes(), p.stat().st_mtime_ns) for p in files]
        with patch.object(inbox.check_inbox, "checked_lists", side_effect=AssertionError("unexpected MCP")):
            matched, lines = inbox.compare_many(files, 2)
            self.assertTrue(matched)
            self.assertEqual((matched, lines), inbox.compare_many(files[::-1], 2))
        self.assertEqual(len(lines), 3)
        self.assertIn("2 组清单分别一致", lines[0])
        for private in (run, other, "private", self.key, self.run, self.task, self.probe["pairTag"]):
            self.assertNotIn(private, " ".join(lines))
        self.assertEqual(before, [(p.read_bytes(), p.stat().st_mtime_ns) for p in files])

    def test_batch_baselines_use_input_positions_and_full_rounds(self):
        run = self.left["round"]
        other = run[:12] + ("0" if run[12] != "0" else "1") + run[13:]
        extra = [deepcopy(record) for record in (self.right, self.left)]
        for record in extra:
            record["round"] = other
            record["jobs"][self.key]["closed"] = False
        files = self.batch_files(extra[0], self.left, extra[1], self.right)
        self.assertTrue(inbox.compare_many(files, 2, [(4, 1, 1), (3, 1, 0)])[0])
        matched, lines = inbox.compare_many(files, 2, [(2, 6, 6), (1, 1, 0)])
        self.assertFalse(matched)
        report = " ".join(lines)
        self.assertIn("2 个轮次中 1 组一致", report)
        self.assertIn("A 端第 2 份，B 端第 4 份", report)
        self.assertEqual(report.count("预期共 6 单、关闭 6 单"), 2)
        self.assertNotIn(str(files[0]), report)
        self.assertNotIn(run, report)

    def test_batch_counts_cli_keeps_pending_receipts(self):
        pending = deepcopy(self.right)
        pending["jobs"][self.key]["sync"] = "pending"
        files = self.batch_files(self.left, pending, dict(self.left, round="c"*64),
                                 dict(self.right, round="c"*64))
        argv = ["compare_inbox.py", "compare-many", "2", *map(str, files),
                "--expect-counts", "1", "1", "1", "--expect-counts", "3", "1", "1"]
        with patch("sys.argv", argv), patch("builtins.print") as output:
            self.assertEqual(inbox.main(), 1)
        self.assertIn("B 端待回执", str(output.call_args_list))
        self.assertNotIn("缺少基线", str(output.call_args_list))

    def test_batch_rejects_ambiguous_or_incomplete_baselines(self):
        files = self.batch_files(self.left, self.right, dict(self.left, round="c"*64),
                                 dict(self.right, round="c"*64))
        matched, lines = inbox.compare_many(files, 2, [(1, 1, 1), (2, 1, 1)])
        self.assertFalse(matched)
        self.assertIn("同一轮次基线重复", " ".join(lines))
        self.assertIn("本轮缺少基线", " ".join(lines))
        for bad in [[], [(1, 1, 1)], [(1, 1, 1), (1, 1, 1)], [(0, 1, 1), (3, 1, 1)],
                    [(1, 1, 1), (5, 1, 1)], [(1, 1, 1), (3, 1, 2)]]:
            with self.subTest(baselines=bad), self.assertRaises(ValueError):
                inbox.compare_many(files, 2, bad)

    def test_batch_missing_duplicate_and_unexpected_rounds(self):
        files = self.batch_files(self.left, self.right)
        for paths, labels in [(files, ["应有 2 个独立轮次，实际 1 个"]),
                              ([files[0]] * 2, ["缺少 B 端", "轮次重复"]),
                              (files * 2, ["A 端有 2 份", "B 端有 2 份"])]:
            matched, lines = inbox.compare_many(paths, 2)
            self.assertFalse(matched)
            for label in labels:
                self.assertIn(label, " ".join(lines))
        for run in ("a" * 64, "b" * 64):
            files.extend(self.batch_files(dict(self.left, round=run), dict(self.right, round=run)))
        self.assertFalse(inbox.compare_many(files, 2)[0])
        self.assertTrue(inbox.compare_many(files, 3)[0])

    def test_batch_positions_for_duplicate_and_missing_sides(self):
        files = self.batch_files(self.right, dict(self.left, round="a" * 64), self.left)
        matched, lines = inbox.compare_many([*files, files[0]], 2)
        self.assertFalse(matched)
        sources = [line.split("输入位置 · ")[1] for line in lines if "输入位置" in line]
        self.assertCountEqual(sources, ["A 端第 3 份，B 端第 1、4 份", "A 端第 2 份"])
        for private in ("private", self.left["round"], str(files[0]), self.task):
            self.assertNotIn(private, " ".join(lines))

    def test_batch_positions_with_colliding_round_prefixes(self):
        run = self.left["round"]
        other = run[:12] + ("0" if run[12] != "0" else "1") + run[13:]
        files = self.batch_files(dict(self.right, round=other), self.left,
                                 dict(self.left, round=other), self.right)
        matched, lines = inbox.compare_many(files, 3)
        self.assertFalse(matched)
        report = " ".join(lines)
        self.assertIn("A 端第 3 份，B 端第 1 份", report)
        self.assertIn("A 端第 2 份，B 端第 4 份", report)
        self.assertNotIn(other, report)
        self.assertNotIn("输入位置", " ".join(inbox.compare_many(files, 2)[1]))

    def test_batch_preserves_pair_differences(self):
        files = self.batch_files(self.left, self.right)
        changed = deepcopy(self.right)
        changed["jobs"][self.key]["sync"] = "conflict"
        for right, label in [(dict(self.right, pair="e" * 64), "不同绑定"),
                             (dict(self.right, topic="e" * 64), "主题不同"),
                             (dict(self.right, jobs={}), "缺单"),
                             (dict(self.right, state="waiting", pair=None), "等待"),
                             (changed, "冲突")]:
            pair = self.batch_files(dict(self.left, round="c" * 64), dict(right, round="c" * 64))
            matched, lines = inbox.compare_many(files + pair, 2)
            self.assertFalse(matched)
            self.assertIn(label, " ".join(lines))
            self.assertIn("2 个轮次中 1 组一致", lines[0])
            self.assertEqual(sum("输入位置" in line for line in lines), 1)
            self.assertIn("A 端第 3 份，B 端第 4 份", " ".join(lines))
            self.assertIn("两份收件箱记录一致", " ".join(lines))

    def test_batch_delivery_and_review_mismatch(self):
        left, right = deepcopy(self.left), deepcopy(self.right)
        for record in (left, right):
            record["round"] = "c" * 64
            record["jobs"][self.key].update(state="submitted", **self.tags)
        right["jobs"][self.key].update(delivery="3" * 64, reviews="4" * 64)
        matched, lines = inbox.compare_many(self.batch_files(self.right, left, right, self.left), 2)
        self.assertFalse(matched)
        self.assertIn("交付记录不一致、评审记录不一致", " ".join(lines))

    def test_batch_rejects_invalid_input_without_path_or_raw_data(self):
        files = self.batch_files(self.left, self.right)
        for paths, expected in [([], 2), (files, 1), (files, 5), (files * 9, 4)]:
            with self.assertRaises(ValueError):
                inbox.compare_many(paths, expected)
        link = files[0].with_name("private-link.json")
        link.symlink_to(files[0])
        for invalid in (link, link.parent, link.with_name("missing.json")):
            with self.assertRaisesRegex(ValueError, "^第 3 份清单无法读取或格式无效，请检查原始文件$"):
                inbox.compare_many(files + [invalid], 2)
        files[1].write_bytes(b'{"private":"text"}')
        with self.assertRaisesRegex(ValueError, "^第 2 份清单无法读取或格式无效，请检查原始文件$"):
            inbox.compare_many(files, 2)
        with self.assertRaisesRegex(ValueError, "^第 1、3、5 份清单无法读取或格式无效，请检查原始文件$"):
            inbox.compare_many([link, files[0], files[1], files[0], link.parent], 2)
