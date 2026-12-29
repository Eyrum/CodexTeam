#!/usr/bin/python3 -IB
"""Run the local wake fixture without a model or a Codex account."""

import base64
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time
from uuid import UUID, uuid4


def event(kind, **fields):
    print(json.dumps(dict(type=kind, **fields)), flush=True)


def wake(args):
    configs = [value for value in args if value.startswith("mcp_servers.codex_team=")]
    if len(configs) != 1 or args[:4] != ["--no-daemon", "-a", "never", "exec"]:
        raise ValueError("unexpected fixture command")
    config = re.match(
        r'mcp_servers\.codex_team=\{command=("(?:[^"\\]|\\.)+"),args=\["--mcp"\],env=\{CODEX_TEAM_WAKE="([A-Za-z0-9+/=]+)"\},',
        configs[0],
    )
    if not config:
        raise ValueError("unexpected fixture MCP config")
    executable = Path(json.loads(config[1])).resolve()
    expected = Path(__file__).resolve().parents[1] / "Codex Team.app/Contents/MacOS/CodexTeam"
    if executable != expected.resolve():
        raise ValueError("unexpected fixture application")
    token = config[2]
    binding = json.loads(base64.b64decode(token, validate=True))
    if set(binding) != {"taskId", "projectId", "conversationId", "repository"} or (
        binding["projectId"], binding["conversationId"], binding["repository"]
    ) != ("fixture", "wake", "fixture-org/demo"):
        raise ValueError("unexpected fixture binding")
    task = UUID(binding["taskId"])
    inbox = Path(os.environ["TEAM_BOX"]).resolve(strict=True)
    demo = inbox.parent / "demo"
    if Path.cwd().resolve() != demo or Path(args[args.index("--cd") + 1]).resolve() != demo:
        raise ValueError("unexpected fixture repository")
    labels = demo / "labels.py"
    test = demo / "test_labels.py"
    if labels.is_symlink() or test.is_symlink() or labels.read_text(encoding="utf-8") != "def normalize(name):\n    return name\n":
        raise ValueError("unexpected fixture file")

    def mcp(name, fields):
        request = {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                   "params": {"name": name, "arguments": fields}}
        response = json.loads(subprocess.check_output(
            [executable, "--mcp"], input=json.dumps(request) + "\n", timeout=10, text=True,
            env={"TEAM_BOX": str(inbox), "CODEX_TEAM_WAKE": token},
        ))
        if response.get("id") != 1 or response.get("result", {}).get("isError") is not False:
            raise ValueError("fixture MCP call failed")
        job = json.loads(response["result"]["content"][0]["text"])
        if UUID(job["taskId"]) != task or job.get("incoming") is not True or job.get("state") != "claimed":
            raise ValueError("unexpected fixture claim")
        return job

    def progress(phase, message, sequence):
        fields = {key: binding[key] for key in ("projectId", "conversationId", "taskId")}
        job = mcp("dev_progress", dict(fields, phase=phase, message=message))
        if (job["progress"]["phase"], job["progress"]["seq"]) != (phase, sequence):
            raise ValueError("unexpected fixture progress")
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

    event("thread.started", thread_id=str(uuid4()))
    mcp("dev_claim", binding)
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
        print("Logged in using ChatGPT")
    else:
        try:
            wake(sys.argv[1:])
        except (IndexError, KeyError, OSError, ValueError, subprocess.SubprocessError):
            event("turn.failed")
            sys.exit(1)
