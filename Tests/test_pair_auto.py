"""Offline checks for the automated LAN controller. Never connects to SSH."""
import argparse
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


class PairAutoTests(unittest.TestCase):
    def setUp(self):
        private = tempfile.TemporaryDirectory()
        self.addCleanup(private.cleanup)
        self.folder = Path(private.name)
        self.run = str(uuid4()).upper()
        self.a = dict(run=self.run, role="A", mode="lan", distinctBoots=[2, 2])
        self.b = dict(self.a, role="B")

    def test_transport_is_noninteractive(self):
        for value in ("-v", "host -p 77", "host\n", "a;b", "", "a:b", "a@-v"):
            with self.assertRaises(argparse.ArgumentTypeError):
                auto.ssh_command(value)
        args = auto.ssh_command("test@example.local")
        self.assertEqual(args[-3:-1], ["--", "test@example.local"])
        for flag in ("-T", "-oBatchMode=yes", "-oStrictHostKeyChecking=yes", "-oForwardAgent=no",
                     "-oPermitLocalCommand=no"):
            self.assertIn(flag, args)

    def test_helper_rejects_missing_or_damaged_payload_without_logging_it(self):
        # Parse the actual SSH command locally. No valid binary is ever executed.
        command = shlex.split(auto.ssh_command("fixture")[-1])
        self.assertEqual(command[:2], ["/bin/bash", "-c"])
        key = base64.b64encode(os.urandom(32))
        frame = b"0"*64 + b"\n" + key + b"\n32768\n"
        result = subprocess.run(command, input=b"", capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 21)
        self.assertEqual(result.stdout, b"")
        with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as helper:
            try:
                helper.stdin.write(frame + bytes(range(256)) * 128)
                helper.stdin.flush()
                self.assertEqual(helper.wait(timeout=10), 22)
                self.assertEqual(helper.stdout.read(), b"")
                self.assertNotIn(key, helper.stderr.read())
            finally:
                if helper.poll() is None:
                    helper.kill()

    def test_saved_bytes_and_round_gate(self):
        (self.folder / "first.json").write_text(json.dumps(self.a))
        for record in (self.a, dict(self.b, run=str(uuid4())), dict(self.b, mode="local"),
                       dict(self.b, mode="bonjour"), dict(self.b, distinctBoots=[2, 1])):
            with self.assertRaises(auto.Failed):
                auto.save_remote(self.folder, json.dumps(record).encode())
        for raw in (b"", b"{", b"[]", b" "*(auto.LIMIT+1)):
            with self.assertRaises(auto.Failed):
                auto.save_remote(self.folder, raw)
        payload = json.dumps(self.b).encode()
        auto.save_remote(self.folder, payload)
        self.assertEqual((self.folder / f"pair-{self.run}-B.json").read_bytes(), payload)
        with self.assertRaises(auto.Failed):
            auto.save_remote(self.folder, payload)

    def test_role_failures_are_ordered_and_private(self):
        async def fail(error):
            raise error

        jobs = {"协调者": fail(OSError("private-path")),
                "成员 1": fail(auto.Failed(auto.REMOTE_ERRORS[22])),
                "成员 2": fail(ValueError("private-host"))}
        with self.assertRaises(auto.Failed) as caught:
            asyncio.run(auto.run_jobs(jobs, 5))
        self.assertEqual(str(caught.exception), "协调者 · 无法启动或读取验收进程；"
                         "成员 1 · 远端程序摘要或签名不符；成员 2 · 无法启动或读取验收进程")

    def test_timeout_names_only_unfinished_roles_and_cleans_up(self):
        stopped = set()

        async def wait(role):
            try:
                await asyncio.sleep(30)
            finally:
                stopped.add(role)

        jobs = {"协调者": wait(0), "成员 1": asyncio.sleep(0), "成员 2": wait(2)}
        with self.assertRaises(auto.Failed) as caught:
            asyncio.run(auto.run_jobs(jobs, 0.1))
        self.assertEqual(str(caught.exception), "自动验收超时 · 未结束的角色：协调者、成员 2")
        self.assertEqual(stopped, {0, 2})

    def test_pair_failure_identifies_joiner(self):
        async def launch(command, *args, **kwargs):
            if command[1] == "join":
                raise auto.Failed("验收输出超出限制")
            return b""

        with patch.object(auto, "launch", launch), self.assertRaisesRegex(auto.Failed, "^B · 验收输出超出限制$"):
            asyncio.run(auto.run_roles(self.folder / "fixture", None, self.folder, self.folder))

    def test_local_receipt_rejected_before_saving_remote(self):
        local = self.folder / "private-A.json"
        payload = json.dumps(self.a).encode()
        reply = json.dumps(self.b).encode()
        with tempfile.TemporaryDirectory() as outside:
            original = Path(outside) / "source"
            original.write_bytes(payload)
            local.symlink_to(original)
            for kind in ("link", "oversized", "empty", "directory"):
                if kind == "oversized":
                    local.write_bytes(payload.ljust(auto.LIMIT + 1))
                elif kind == "empty":
                    local.touch()
                elif kind == "directory":
                    local.mkdir()
                with self.subTest(kind=kind), self.assertRaisesRegex(auto.Failed, "本机回执") as caught:
                    auto.save_remote(self.folder, reply)
                self.assertNotIn("private", str(caught.exception))
                self.assertEqual(list(self.folder.iterdir()), [local])
                if kind != "directory":
                    local.unlink()
            self.assertEqual(original.read_bytes(), payload)

    def test_local_receipt_fifo_does_not_wait_for_writer(self):
        fifo = self.folder / "private-fifo"
        os.mkfifo(fifo)
        probe = ("from Tests import run_pair_auto as auto; from pathlib import Path; import sys\n"
                 "try: auto.local_receipt(Path(sys.argv[1]), auto.LIMIT)\n"
                 "except auto.Failed: sys.exit(0)\n"
                 "sys.exit(1)")
        result = subprocess.run([sys.executable, "-B", "-c", probe, str(fifo)], timeout=5,
                                cwd=Path(__file__).resolve().parents[1], capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_local_receipt_replacement_during_read(self):
        path = self.folder / "receipt"
        path.write_bytes(b"1234")
        self.assertEqual(auto.local_receipt(path, 4), b"1234")
        other = self.folder / "other"
        other.write_bytes(b"5678")
        with patch.object(Path, "lstat", return_value=other.stat()), self.assertRaises(auto.Failed):
            auto.local_receipt(path, 4)

    def test_output_limit_error_and_timeout(self):
        async def run():
            async def child(code):
                return await auto.launch([sys.executable, "-I", "-c", code], b"", remote=True)
            with self.assertRaisesRegex(auto.Failed, "超出限制"):
                await asyncio.wait_for(child("import sys; sys.stdout.buffer.write(b'x'*10000000)"), 5)
            with self.assertRaisesRegex(auto.Failed, "SSH"):
                await child("raise SystemExit(255)")
            with self.assertRaises(asyncio.TimeoutError):
                await asyncio.wait_for(child("import time; time.sleep(20)"), 0.25)
        asyncio.run(run())

    def test_timeout_when_group_leader_exits_before_inherited_stdout_closes(self):
        code = "import os, time; os.fork() or time.sleep(12)"

        async def run():
            with self.assertRaises(asyncio.TimeoutError):
                child = auto.launch([sys.executable, "-I", "-c", code], b"")
                await asyncio.wait_for(child, 0.4)

        start = time.monotonic()
        asyncio.run(run())
        self.assertLess(time.monotonic() - start, 4)

    def test_scheduler_cancellation_reaps_both_roles(self):
        # Use isolated sleeping stand-ins. SIGTERM goes only to our controller.
        binary = self.folder / "mock"
        binary.write_text('#!/bin/sh\necho $$ > "$TEAM_BOX/$1.pid"\nexec /bin/sleep 12\n')
        binary.chmod(0o700)
        probe = """
from Tests import run_pair_auto as auto
from pathlib import Path
import asyncio, sys
root = Path(sys.argv[1])
try:
    asyncio.run(auto.run_roles(root/'mock', None, root, root))
except asyncio.CancelledError:
    sys.exit(7)
"""
        with subprocess.Popen([sys.executable, "-B", "-c", probe, self.folder],
                              cwd=auto.HERE.parent, stdin=subprocess.DEVNULL) as controller:
            try:
                paths = [self.folder / "box" / (role + ".pid") for role in ("host", "join")]
                deadline = time.monotonic() + 5
                while not all(p.exists() and p.stat().st_size for p in paths):
                    self.assertLess(time.monotonic(), deadline)
                    time.sleep(0.02)
                children = [int(p.read_text()) for p in paths]
                controller.terminate()
                self.assertEqual(controller.wait(timeout=4), 7)
                for pid in children:
                    with self.assertRaises(ProcessLookupError):
                        os.kill(pid, 0)
            finally:
                if controller.poll() is None:
                    controller.kill()

    def test_payload_and_success_require_both_roles(self):
        program = self.folder / "program"
        program.write_bytes(os.urandom(128))
        records = self.folder / "receipts"
        records.mkdir()
        sent = {}

        async def fake(command, payload, *, env=None, remote=False):
            sent[remote] = payload
            self.assertNotIn(payload[:44].decode("ascii"), str(command))
            if remote:
                return json.dumps(self.b).encode()
            self.assertEqual(command[1:3], ["host", "lan"])
            self.assertNotIn("CODEXTEAM_RECEIPT_DESTINATION", env)
            (records / "first.json").write_text(json.dumps(self.a))
            return ("[A] PASS 双机局域网协议 · lan · 14 步 · " + auto.FINAL + " · 9s\n").encode()

        with patch.object(auto, "launch", fake):
            asyncio.run(auto.run_roles(program, "test-mac", self.folder, records))
        digest, key, length, body = sent[True].split(b"\n", 3)
        self.assertEqual(body, program.read_bytes())
        self.assertEqual(int(length), len(body))
        self.assertEqual(digest, hashlib.sha256(body).hexdigest().encode())
        self.assertEqual(len(base64.b64decode(key, validate=True)), 32)
        self.assertEqual(key + b"\n", sent[False])

    def test_scheduler_cancellation_during_verification_cleans_workspace(self):
        probe = """
import os, signal, sys, tempfile
from pathlib import Path
from unittest.mock import patch
from Tests import run_pair_auto as auto
root = Path(sys.argv[1])
tempfile.tempdir = str(root)
auto.HERE = root
binary = root / 'CodexTeamPair'
binary.write_text('fixture')
async def role(*args, **kwargs):
    role = args[0][1]
    side = 'A' if role == 'host' else 'B'
    return f'[{side}] PASS 本机双进程（非双机） · local · 14 步 · {auto.FINAL} · 1s'.encode()
def stop(*args):
    assert list(root.glob('pair-auto-*'))
    os.kill(os.getpid(), signal.SIGTERM)
auto.launch = role
auto.verify = stop
sys.argv = ['run_pair_auto.py', '--self-test']
with patch.object(auto.subprocess, 'run'), patch.object(auto.subprocess, 'check_output', return_value=b'CodexTeamPair 1 1'):
    auto.main()
"""
        result = subprocess.run([sys.executable, "-B", "-c", probe, self.folder],
                                cwd=auto.HERE.parent, capture_output=True, timeout=6)
        self.assertEqual(result.returncode, 1)
        self.assertIn("已停止", result.stderr.decode())
        self.assertFalse(list(self.folder.glob("pair-auto-*")))

    def pair_fixture(self, mode="lan"):
        ids = ["00000001", "00000002", "00000003", "00000004"]
        points = [dict(label=label, prefix=prefix) for label, prefix in zip(("01", "08a", "10a", "11a"), ids)]
        path = self.folder / f"pair-{self.run}-A.json"
        path.write_text(json.dumps(dict(self.a, points=points, build="72", mode=mode)))
        kind = "双机局域网记录一致 · 现场仍需人工核对" if mode == "lan" else "本机回环记录一致 · 双机待验"
        return (f"{kind} · 构建 72 · 轮次 {self.run} · 14 步 · 26 个检查点\n"
                f"T1–T4 {' / '.join(ids)} · 重连和评审回执一致 · {auto.FINAL}\n")

    def test_pair_report_matches_current_round_and_saved_copy_marker(self):
        for mode, peer in (("lan", "test-mac"), ("local", None)):
            report = self.pair_fixture(mode)
            saved = "已另存 2 份脱敏 JSON · 临时记录已保留\n" + report
            for output in (report, saved.replace("构建 72", "构建 71"), saved.replace(self.run, str(uuid4())),
                           saved.replace("00000002", "00000001"), saved.replace("00000002", "00000009"),
                           saved.replace("重连和评审回执一致", "private"), "private\n" + saved):
                with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 0, output.encode())), \
                        patch("builtins.print") as printed, self.assertRaises(auto.Failed) as caught:
                    auto.verify(Path("unused"), self.folder, peer, self.folder / "saved")
                printed.assert_not_called()
                self.assertNotIn("private", str(caught.exception))
            with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 0, saved.encode())), \
                    patch("builtins.print") as printed:
                auto.verify(Path("unused"), self.folder, peer, self.folder / "saved")
                self.assertIn("PASS", printed.call_args_list[0].args[0])

    def test_pair_report_rejects_replaced_a_before_verification(self):
        report = self.pair_fixture()
        other = self.folder / "other.json"
        other.write_text("private")
        with patch.object(Path, "lstat", return_value=other.stat()), \
                patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 0, report.encode())) as run:
            with self.assertRaisesRegex(auto.Failed, "本机回执"):
                auto.verify(Path("unused"), self.folder, "test-mac", None)
            run.assert_not_called()

    def test_verifier_fails_closed(self):
        self.pair_fixture()
        for code, output in ((1, b""), (0, b"PASS"), (0, "本机回环记录一致 · 14 步 · 26 个检查点".encode())):
            with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], code, output)):
                with self.assertRaises(auto.Failed):
                    auto.verify(Path("unused"), self.folder, "test-mac", None)


if __name__ == "__main__":
    unittest.main()
