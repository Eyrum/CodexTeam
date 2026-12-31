"""Offline checks for team coordination and the SSH helper."""

import asyncio
import base64
import hashlib
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch
from uuid import uuid4

from Tests import run_pair_auto as auto


class TeamAutoTests(unittest.TestCase):
    def setUp(self):
        private = tempfile.TemporaryDirectory()
        self.addCleanup(private.cleanup)
        self.folder = Path(private.name)
        self.records = self.folder / "records"
        self.records.mkdir()
        self.run = str(uuid4()).upper()

    def record(self, slot, *, mode="lan", count=2, **overrides):
        record = dict(run=self.run, mode=mode, count=count, slot=slot)
        if slot == 0:
            record["summary"] = dict(distinctBoots=count + 1 if mode == "lan" else 1)
        record.update(overrides)
        return json.dumps(record).encode()

    def test_invalid_rosters_fail_before_signature_or_connection(self):
        invalid = [
            ["--team", "fixture-1"],
            ["--team", "fixture-1", "FIXTURE-1"],
            ["--team", "a", "b", "c", "d", "e"],
            ["--team", "a", "b", "--members", "2"],
            ["--self-test", "--members", "1"],
            ["--self-test", "--team", "a", "b"],
        ]
        for args in invalid:
            result = subprocess.run([sys.executable, auto.__file__, *args], capture_output=True, timeout=5)
            self.assertEqual(result.returncode, 2)
            self.assertEqual(result.stdout, b"")

    def test_member_keys_slots_and_receipts_follow_assignment(self):
        binary = self.folder / "fake"
        program = os.urandom(128)
        binary.write_bytes(program)
        sent = {}
        coordinator = self.record(0, count=4)

        async def launch(command, payload, *, env=None, remote=False, receipt_limit=auto.LIMIT):
            if not remote:
                self.assertEqual(command[1:3], ["coordinator", "lan"])
                self.assertEqual(command[-2:], ["4", "0"])
                self.assertEqual(env["TEAM_RECEIPTS"], str(self.records))
                local = self.records / f"team-{self.run}-coordinator.json"
                local.write_bytes(coordinator)
                sent[0] = payload.splitlines()
                return b""
            self.assertEqual(receipt_limit, auto.TEAM_LIMIT)
            launcher = shlex.split(command[-1])
            slot = int(launcher[-1])
            self.assertEqual(launcher[-3:-1], ["team", "4"])
            self.assertEqual(command[-2], f"fixture-{slot}")
            digest, key, length, body = payload.split(b"\n", 3)
            self.assertEqual(body, program)
            self.assertEqual(int(length), len(program))
            self.assertEqual(digest, hashlib.sha256(body).hexdigest().encode())
            self.assertEqual(len(base64.b64decode(key, validate=True)), 32)
            self.assertNotIn(key, command[-1].encode())
            sent[slot] = key
            return self.record(slot, count=4)

        peers = [f"fixture-{slot}" for slot in range(1, 5)]
        with patch.object(auto, "launch", launch):
            reported = asyncio.run(auto.run_team_roles(binary, peers, 4, self.folder, self.records))
        self.assertEqual(reported, self.run)
        keys = [sent[slot] for slot in range(1, 5)]
        self.assertEqual(sent[0], keys)
        self.assertEqual(len(set(keys)), 4)
        for slot in range(1, 5):
            path = self.records / f"team-{self.run}-member-{slot}.json"
            self.assertEqual(path.read_bytes(), self.record(slot, count=4))

    def test_oversized_coordinator_stops_member_import(self):
        local = self.records / f"team-{self.run}-coordinator.json"
        local.write_bytes(self.record(0).ljust(auto.TEAM_LIMIT + 1))
        with self.assertRaisesRegex(auto.Failed, "本机回执"):
            auto.collect_team(self.records, [self.record(1), self.record(2)], 2, "lan")
        self.assertEqual(list(self.records.iterdir()), [local])

    def test_rejects_missing_duplicate_mixed_and_wrong_boot_records(self):
        coordinator = self.records / f"team-{self.run}-coordinator.json"
        coordinator.write_bytes(self.record(0))
        first = self.record(1)
        for others in (
            [], [first], [first, first], [self.record(2), first],
            [first, self.record(2, mode="local")], [first, self.record(2, count=3)],
            [first, self.record(2, run=str(uuid4()).upper())],
            [first, self.record(True)], [first, b" " * (auto.TEAM_LIMIT + 1)],
        ):
            with self.assertRaises(auto.Failed):
                auto.collect_team(self.records, others, 2, "lan")
            self.assertEqual(list(self.records.iterdir()), [coordinator])
        coordinator.write_bytes(self.record(0, summary={"distinctBoots": 2}))
        with self.assertRaises(auto.Failed):
            auto.collect_team(self.records, [first, self.record(2)], 2, "lan")

    def test_team_verifier_requires_matching_round_counts_mode_and_save(self):
        report = (
            "多机局域网记录一致 · 现场仍需人工核对 · 构建 72 · "
            f"轮次 {self.run} · 2 名成员 · 启动会话 3\n"
            "交接 00000001 → 00000002 → 00000003 · 回执前后 1/2 → 2/2 · 已归档 · 成员 2 退出 · 保留 1 条连接\n"
            "重连启动会话复核 · 进度补发与验收回执两端记录一致\n"
            "验收回执中断期间 · 成员 2 的响应记录与协调者一致\n"
        )
        saved = "已另存 3 份脱敏 JSON · 临时记录已保留\n" + report
        destination = self.folder / "save"
        verifier = self.folder / "fake"
        for status, output in (
            (0, report), (1, saved), (0, saved.replace(self.run, str(uuid4()))),
            (0, saved.replace("启动会话 3", "启动会话 2")),
            (0, saved.replace("构建 72", "构建 71")),
            (0, saved.replace("00000003", "00000001")),
            (0, saved.replace("成员 2 的响应", "成员 1 的响应")),
            (0, saved.replace("成员 2 的响应", "成员 2、2 的响应")),
            (0, saved.replace("保留 1 条", "保留 0 条")),
            (0, saved.replace("多机局域网记录一致", "本机回环记录一致")),
        ):
            with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], status, output.encode())):
                with self.assertRaises(auto.Failed):
                    auto.verify_team(verifier, self.records, "lan", 2, self.run, destination, build="72")
        with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 0, saved.encode())) as call:
            with patch("builtins.print") as printed:
                auto.verify_team(verifier, self.records, "lan", 2, self.run, destination, build="72")
        self.assertEqual(call.call_args.args[0], [verifier, "verify-team", self.records, "--save"])
        self.assertEqual(call.call_args.kwargs["env"]["CODEXTEAM_RECEIPT_DESTINATION"], str(destination))
        self.assertIn("启动会话 3", printed.call_args_list[0].args[0])

    def test_team_responder_list_for_larger_rounds(self):
        for count, expected in [(3, "1、2"), (4, "1、2、4")]:
            report = (
                f"本机回环记录一致 · 多机待验 · 构建 72 · 轮次 {self.run} · {count} 名成员 · 启动会话 1\n"
                f"交接 00000001 → 00000002 → 00000003 · 回执前后 {count-1}/{count} → {count}/{count}"
                f" · 已归档 · 成员 {count} 退出 · 保留 {count-1} 条连接\n"
                "重连启动会话复核 · 进度补发与验收回执两端记录一致\n"
                f"验收回执中断期间 · 成员 {expected} 的响应记录与协调者一致\n"
            )
            for slots in (expected, "1", "1、2、3", "private"):
                output = report.replace(expected + " 的响应", slots + " 的响应")
                result = subprocess.CompletedProcess([], 0, output.encode())
                with self.subTest(count=count, slots=slots), patch.object(subprocess, "run", return_value=result), \
                        patch("builtins.print") as printed:
                    if slots == expected:
                        auto.verify_team("fixture", self.records, "local", count, self.run, None, build="72")
                        self.assertIn("PASS", printed.call_args.args[0])
                    else:
                        with self.assertRaisesRegex(auto.Failed, "响应成员") as caught:
                            auto.verify_team("fixture", self.records, "local", count, self.run, None, build="72")
                        self.assertNotIn("private", str(caught.exception))
                        printed.assert_not_called()

    def test_member_helper_returns_assigned_record_with_stdin_open(self):
        raw = self.record(2)
        program = (
            '#!/bin/bash\n'
            '[[ "$1" == inspect-team ]] && exit 0\n'
            '[[ "$1" == member && "$2" == lan && "$4" == 2 && "$5" == 2 ]] || exit 1\n'
            'IFS= read -r key || exit 1\n'
            f"printf %s {shlex.quote(raw.decode())} > "
            f'"$TEAM_RECEIPTS/team-{self.run}-member-2.json"\n'
        )
        with self.run_helper(program) as helper:
            self.assertEqual(helper.wait(timeout=8), 0)
            self.assertEqual(helper.stdout.read(), raw)
            self.assertEqual(helper.stderr.read(), b"")

    def test_helper_eof_terminates_member_and_cleans_workspace(self):
        for label, team in (("pair", None), ("team", (2, 2))):
            with self.subTest(label=label):
                pid_file = self.folder / label
                program = ('#!/bin/bash\n'
                           f'printf "%s\\n%s\\n" "$$" "$PWD" > {shlex.quote(str(pid_file))}\n'
                           'exec /bin/sleep 20\n')
                with self.run_helper(program, team=team) as helper:
                    deadline = time.monotonic() + 5
                    while not pid_file.exists() or len(pid_file.read_text().splitlines()) < 2:
                        self.assertLess(time.monotonic(), deadline)
                        time.sleep(0.02)
                    pid, work = pid_file.read_text().splitlines()
                    self.assertTrue(Path(work).is_dir())
                    helper.stdin.close()
                    self.assertEqual(helper.wait(timeout=6), 23)
                    with self.assertRaises(ProcessLookupError):
                        os.kill(int(pid), 0)
                    self.assertFalse(Path(work).exists())
                    self.assertEqual(helper.stdout.read(), b"")

    def run_helper(self, script, team=(2, 2)):
        command = shlex.split(auto.ssh_command("fixture", team)[-1])
        # Exercise the real framing, workspace and watchdog with a deterministic
        # executable fixture. Production's codesign check is never bypassed.
        command[2] = command[2].replace("/usr/bin/codesign --verify --strict --all-architectures", "/usr/bin/true")
        program = script.encode()
        payload = (hashlib.sha256(program).hexdigest().encode() + b"\n" +
                   base64.b64encode(os.urandom(32)) + b"\n" +
                   f"{len(program)}\n".encode() + program)
        helper = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.addCleanup(self.stop_helper, helper)
        helper.stdin.write(payload)
        helper.stdin.flush()
        return helper

    @staticmethod
    def stop_helper(helper):
        if helper.poll() is None:
            helper.terminate()
            helper.wait(timeout=8)


if __name__ == "__main__":
    unittest.main()
