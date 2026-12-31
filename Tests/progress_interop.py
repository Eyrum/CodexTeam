"""Run with python3 Tests/progress_interop.py /path/to/v0.3.0/CodexTeam."""
import base64
import json
import os
from pathlib import Path
import select
import sqlite3
import subprocess
import sys
import tempfile
import time
from contextlib import closing, contextmanager

APP = Path(__file__).resolve().parents[1] / "Codex Team.app/Contents/MacOS/CodexTeam"


def read_line(stream, deadline, label):
    # All callers use unbuffered pipes. Keep the next handshake line in
    # the pipe for the next expect(), even when both arrived together.
    fd = stream.fileno()
    data = bytearray()
    while len(data) < 16384:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([fd], [], [], remaining)[0]:
            raise RuntimeError(f"{label}超时")
        byte = os.read(fd, 1)
        if not byte:
            raise RuntimeError(f"{label}未完整返回")
        data.extend(byte)
        if byte == b"\n":
            return bytes(data)
    raise RuntimeError(f"{label}单行超过 16 KiB")


def expect(proc, token):
    deadline = time.monotonic() + 12
    while True:
        line = read_line(proc.stdout, deadline, "回环等待 " + token).decode()
        if token in line:
            return line


def check_saved(path, side, task, expected, *, submitted=False):
    # Read SQLite directly so a dev_status query cannot repair the sender's copy.
    with closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)) as db:
        rows = db.execute("SELECT j FROM development WHERE i=?", (task,)).fetchall()
    if len(rows) != 1:
        raise RuntimeError(f"{side} 端原单缺失或重复")
    job = json.loads(rows[0][0])
    if (not isinstance(job, dict) or job.get("taskId") != task
            or job.get("incoming") is not (side == "b") or job.get("progress") != expected):
        raise RuntimeError(f"{side} 端原单方向或进度不符")
    if expected is not None and type(job["progress"].get("seq")) is not int:
        raise RuntimeError(f"{side} 端进度序号无效")
    if submitted and job.get("state") != "submitted":
        raise RuntimeError(f"{side} 端交付状态未保存")


def wait_saved(path, side, task, expected, *, submitted=False, timeout=5):
    deadline = time.monotonic() + timeout
    while True:
        try:
            check_saved(path, side, task, expected, submitted=submitted)
            return
        except RuntimeError:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise
            time.sleep(min(.1, remaining))


def scenario(sender, receiver):
    key = base64.b64encode(os.urandom(32)).decode()
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        db_path = lambda side: root / side / "History/events.sqlite"

        @contextmanager
        def connected():
            processes = []
            try:
                for side, exe in [("a", sender), ("b", receiver)]:
                    env = dict(os.environ, TEAM_BOX=str(root / side), TEAM_TEST_KEY=key,
                               TEAM_TEST_ALLOW="1", TEAM_TEST_TOPIC="fixture")
                    env.pop("TEAM_PORT", None)
                    if processes:
                        env["TEAM_PORT"] = expect(processes[0], "LISTEN ").split()[-1]
                    processes.append(subprocess.Popen([exe, "--loopback"], cwd=root, env=env,
                                                      stdout=subprocess.PIPE, bufsize=0))
                for proc in processes:
                    expect(proc, "已配对")
                yield
            finally:
                for proc in processes:
                    proc.terminate()
                    proc.wait(timeout=10)

        def call(side, name, fail=False, **args):
            args.update(projectId="fixture", conversationId="fixture")
            req = dict(jsonrpc="2.0", id=1, method="tools/call", params=dict(name=name, arguments=args))
            raw = subprocess.check_output([APP, "--mcp"], input=json.dumps(req)+"\n", text=True,
                                          env=dict(os.environ, TEAM_BOX=str(root / side)), timeout=20)
            result = json.loads(raw)["result"]
            assert result["isError"] == fail, result
            if not fail:
                return json.loads(result["content"][0]["text"])

        progress = None
        current_pair = sender == receiver == APP

        def check_both(submitted=False):
            check_saved(db_path("a"), "a", tid, progress if sender == APP else None, submitted=submitted)
            check_saved(db_path("b"), "b", tid, progress, submitted=submitted)

        repo = "fixture/demo"
        with connected():
            tid = call("a", "dev_submit", repository=repo, text="fixture")["taskId"]
        # Simulate local approval only in the stopped test receiver's disposable database.
        with sqlite3.connect(db_path("b")) as db:
            assert db.execute("""UPDATE development SET j=json_set(j,'$.state','approved')
                                 WHERE i=? AND json_extract(j,'$.state')='pending'""", (tid,)).rowcount == 1
        with connected():
            call("b", "dev_claim", taskId=tid, repository=repo)
            if receiver == APP:
                args = dict(taskId=tid, phase="testing", message="unit tests")
                call("a", "dev_progress", fail=True, **args)
                progress = call("b", "dev_progress", **args)["progress"]
                assert progress["seq"] == 1
                assert call("b", "dev_progress", **args)["progress"] == progress
                if current_pair:
                    # Verify unsolicited push before issuing any query.
                    wait_saved(db_path("a"), "a", tid, progress)
        check_both()
        with connected():
            refreshed = call("a", "dev_status", taskId=tid)
            if current_pair:
                assert refreshed["progress"] == progress
                progress = call("b", "dev_progress", taskId=tid, phase="publishing",
                                message="preparing PR")["progress"]
                assert progress["seq"] == 2
            else:
                assert "progress" not in refreshed
            call("b", "dev_report", taskId=tid, prURL="https://github.com/fixture/demo/pull/1",
                 headSHA="a"*40, tests="fixture")
            if current_pair:
                wait_saved(db_path("a"), "a", tid, progress, submitted=True)
        check_saved(db_path("b"), "b", tid, progress, submitted=True)
        if current_pair:
            check_saved(db_path("a"), "a", tid, progress, submitted=True)
        with connected():
            refreshed = call("a", "dev_status", taskId=tid)
            assert refreshed["state"] == "submitted"
            assert refreshed.get("progress") == (progress if current_pair else None)
        check_both(submitted=True)
        if current_pair:
            print("PASS delivery push before status · both stores reopened")
        print("PASS", "new" if sender == APP else "legacy", "->", "new" if receiver == APP else "legacy")


if __name__ == "__main__":
    legacy = Path(sys.argv[1]).resolve()
    scenario(APP, APP)
    scenario(legacy, APP)
    scenario(APP, legacy)
