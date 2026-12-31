#!/usr/bin/python3 -IB
"""Run the local wake fixture without a model or a Codex account."""

import base64
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time
from uuid import UUID, uuid4


def event(kind, **fields):
    print(json.dumps(dict(type=kind, **fields)), flush=True)


def wake(args):
    inbox = Path(os.environ["TEAM_BOX"]).resolve(strict=True)
    demo = Path.cwd().resolve()
    if demo not in (inbox.parent / "demo", inbox.parent / "interrupted"):
        raise ValueError("unexpected fixture repository")
    expected_args = [
        "--no-daemon", "-a", "never", "exec", "--ignore-user-config",
        "--cd", args[6], "--sandbox", "workspace-write", "--disable", "computer_use",
        "--disable", "apps", "--disable", "plugins", "--disable", "multi_agent",
        "-c", 'web_search="disabled"', "-c",
    ]
    if args[:20] != expected_args or len(args) != 23 or args[21] != "--json" or Path(args[6]).resolve() != demo:
        raise ValueError("unexpected fixture command")
    config = re.fullmatch(
        r'mcp_servers\.codex_team=\{command=("(?:[^"\\]|\\.)+"),args=\["--mcp"\],env=\{CODEX_TEAM_WAKE="([A-Za-z0-9+/=]+)"\},'
        r'env_vars=\["TEAM_BOX"\],required=true,tool_timeout_sec=30,enabled_tools=\["dev_claim","dev_progress"\],'
        r'tools=\{dev_claim=\{approval_mode="approve"\},dev_progress=\{approval_mode="approve"\}\}\}',
        args[20],
    )
    if not config:
        raise ValueError("unexpected fixture MCP config")
    executable = Path(json.loads(config[1])).resolve()
    expected = Path(__file__).resolve().parents[1] / "Codex Team.app/Contents/MacOS/CodexTeam"
    if executable != expected.resolve():
        raise ValueError("unexpected fixture application")
    token = config[2]
    binding = json.loads(base64.b64decode(token, validate=True))
    launch = binding.pop("launchId")
    if not isinstance(launch, str) or str(UUID(launch)) != launch.lower():
        raise ValueError("unexpected fixture launch ID")
    if set(binding) != {"taskId", "projectId", "conversationId", "repository"} or (
        binding["projectId"], binding["conversationId"], binding["repository"]
    ) != ("fixture", "wake", "fixture-org/demo"):
        raise ValueError("unexpected fixture binding")
    task = UUID(binding["taskId"])
    labels = demo / "labels.py"
    test = demo / "test_labels.py"
    if labels.is_symlink() or test.is_symlink() or labels.read_text(encoding="utf-8") != "def normalize(name):\n    return name\n":
        raise ValueError("unexpected fixture file")

    def mcp_call(name, fields, wake_token):
        request = {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                   "params": {"name": name, "arguments": fields}}
        response = json.loads(subprocess.check_output(
            [executable, "--mcp"], input=json.dumps(request) + "\n", timeout=10, text=True,
            env={"TEAM_BOX": str(inbox), "CODEX_TEAM_WAKE": wake_token},
        ))
        if response.get("id") != 1:
            raise ValueError("unexpected fixture MCP response")
        return response["result"]

    def mcp(name, fields):
        result = mcp_call(name, fields, token)
        if result.get("isError") is not False:
            raise ValueError("fixture MCP call failed")
        job = json.loads(result["content"][0]["text"])
        if UUID(job["taskId"]) != task or job.get("incoming") is not True or job.get("state") != "claimed":
            raise ValueError("unexpected fixture claim")
        return job

    fields = {key: binding[key] for key in ("projectId", "conversationId", "taskId")}
    invalid_scope = "唤醒会话仅可领取本单和上报进度"
    expired_launch = "本次唤醒已结束或绑定已变化，请核对原单"

    def encode_token(values):
        return base64.b64encode(json.dumps(values).encode()).decode("ascii")

    def expect_denied(name, arguments, wake_token, expected):
        result = mcp_call(name, arguments, wake_token)
        if result.get("isError") is not True or result["content"][0]["text"] != expected:
            raise ValueError("unexpected fixture MCP authorization")

    def progress(phase, message, sequence, wait_for_sender=True):
        job = mcp("dev_progress", dict(fields, phase=phase, message=message))
        if (job["progress"]["phase"], job["progress"]["seq"]) != (phase, sequence):
            raise ValueError("unexpected fixture progress")
        if not wait_for_sender:
            return
        acknowledgement = inbox.parent / "wake-progress"
        deadline = time.monotonic() + 6
        while time.monotonic() < deadline:
            try:
                if acknowledgement.read_text(encoding="utf-8") == str(sequence):
                    return
            except FileNotFoundError:
                pass
            time.sleep(0.02)
        raise ValueError("fixture progress was not observed by the sender")

    def verify_scope():
        update = dict(fields, phase="developing", message="本条应被拒绝")
        denied_calls = [
            ("dev_claim", binding, "invalid-token"),
            ("dev_claim", dict(binding, repository="other/demo"), token),
            ("dev_progress", dict(update, taskId=str(uuid4())), token),
            ("dev_progress", dict(update, projectId="other"), token),
            ("dev_progress", dict(update, conversationId="other"), token),
            ("dev_list", {"projectId": binding["projectId"], "conversationId": binding["conversationId"]}, token),
            ("dev_report", dict(fields, prURL="https://github.com/fixture-org/demo/pull/1",
                                headSHA="a" * 40, tests="fixture"), token),
        ]
        for name, arguments, wake_token in denied_calls:
            expect_denied(name, arguments, wake_token, invalid_scope)
        (inbox.parent / "wake-scope-verified").write_text(binding["taskId"], encoding="utf-8")

    event("thread.started", thread_id=str(uuid4()))
    # Probe before the real claim so a duplicate-claim check cannot mask a stale launch.
    expect_denied("dev_claim", binding, encode_token(binding), invalid_scope)
    expect_denied("dev_claim", binding, encode_token(dict(binding, launchId="invalid")), invalid_scope)
    expect_denied("dev_claim", binding, encode_token(dict(binding, launchId=str(uuid4()).upper())), expired_launch)
    other = dict(binding, taskId=str(uuid4()).upper())
    expect_denied("dev_claim", other, encode_token(dict(other, launchId=launch)), expired_launch)
    job = mcp("dev_claim", binding)
    if binding["taskId"] not in args[22] or job["text"] in args[22]:
        raise ValueError("unexpected fixture prompt")
    if demo.name == "interrupted":
        progress("developing", "开始修复临时样例", 1, wait_for_sender=False)
        labels.write_text("def normalize(name):\n    return name.strip()\n", encoding="utf-8")

        def stopped(signum, _frame):
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            signal.alarm(0)
            late = dict(fields, phase="testing", message="停止后的进度应被拒绝")
            expect_denied("dev_progress", late, token, expired_launch)
            (demo / ".git/wake-terminated").write_text(binding["taskId"], encoding="utf-8")
            sys.exit(128 + signum)

        signal.signal(signal.SIGTERM, stopped)
        signal.alarm(20)
        ready = demo / ".git/wake-ready"
        marker = ready.with_suffix(".tmp")
        marker.write_text(binding["taskId"], encoding="utf-8")
        marker.replace(ready)
        signal.pause()
        raise ValueError("fixture session was not interrupted")
    verify_scope()
    progress("developing", "修复临时样例的首尾空白", 1)
    labels.write_text("def normalize(name):\n    return name.strip()\n", encoding="utf-8")
    progress("testing", "运行临时样例测试", 2)
    output = subprocess.check_output(
        ["/usr/bin/python3", "-B", str(test)], timeout=10, text=True, env={},
    )
    if output != "WAKE-PASS\n":
        raise ValueError("unexpected fixture test output")
    progress("waiting_approval", "临时样例测试通过", 3)
    event("turn.completed")


if __name__ == "__main__":
    if sys.argv[1:] == ["login", "status"]:
        fixture = Path(__file__).resolve()
        if (fixture.parent / ".wake-deny-exec").is_file():
            fixture.chmod(0o400)
        print("Logged in using ChatGPT")
    else:
        try:
            wake(sys.argv[1:])
        except (IndexError, KeyError, OSError, ValueError, subprocess.SubprocessError):
            event("turn.failed")
            sys.exit(1)
