"""Exercise the process entry points for both read-only delivery verifiers offline."""

import http.client
import json
import os
from pathlib import Path
import re
import runpy
import shlex
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


SCRIPT = Path(__file__).resolve()
ROOT = SCRIPT.parent.parent
TASK = "12345678-1234-1234-1234-123456789abc"
HEAD, BASE, MOVED = "a" * 40, "b" * 40, "c" * 40
TOKEN = "offline-fixture-token"
GH_REQUEST = ["api", "--hostname", "github.com", "repos/fixture/upstream/pulls/7"]
CODEUP_ROOT = "/oapi/v1/codeup/organizations/fixture/repositories"
MR_PATH = CODEUP_ROOT + "/73/changeRequests/12"
MR_URL = "https://codeup.aliyun.com/fixture/group/project/change/12"


def block_network(event, _args):
    if event in ("socket.connect", "socket.getaddrinfo"):
        raise AssertionError("network use is forbidden in platform fixtures")


def serve_fixture(mode, args):
    sys.addaudithook(block_network)
    exchanges = json.loads(Path(os.environ["PLATFORM_FIXTURE"]).read_text(encoding="utf-8"))
    trace = Path(os.environ["PLATFORM_TRACE"])

    def next_body(request):
        with trace.open("a", encoding="utf-8") as stream:
            stream.write(json.dumps(request) + "\n")
        if not exchanges:
            raise AssertionError(f"unexpected extra fixture request {request!r}")
        expected, body = exchanges.pop(0)
        if request != expected:
            raise AssertionError(f"expected fixture request {expected!r}, got {request!r}")
        if mode == "--fixture-gh" and isinstance(body, str):
            if body == "gh-error":
                print(TOKEN, file=sys.stderr)
                sys.exit(1)
            return body.encode()
        return json.dumps(body).encode()

    if mode == "--fixture-gh":
        sys.stdout.buffer.write(next_body(args))
        return

    class Response:
        status = 200

        def __init__(self, body):
            self.body = body

        def read(self, limit):
            return self.body[:limit]

    class CodeupConnection:
        def __init__(self, host, *, timeout):
            if host != "openapi-rdc.aliyuncs.com" or timeout != 15:
                raise AssertionError("unexpected Codeup endpoint or timeout")

        def request(self, method, path, *, headers):
            if method != "GET" or headers != {"x-yunxiao-token": TOKEN, "Accept": "application/json"}:
                raise AssertionError("expected a read-only request carrying the fixture token")
            self.response = Response(next_body(path))

        def getresponse(self):
            return self.response

        def close(self):
            pass

    def prompt(_message):
        with trace.open("a", encoding="utf-8") as stream:
            stream.write('"prompt"\n')
        return TOKEN

    target = str(ROOT / "verify_mr.py")
    sys.argv = [target, *args]
    with patch("getpass.getpass", side_effect=prompt), patch.object(
            http.client, "HTTPSConnection", CodeupConnection):
        runpy.run_path(target, run_name="__main__")


def github_pr(*, head=HEAD, base=BASE):
    return [[GH_REQUEST, {
        "number": 7, "state": "open", "draft": False, "body": f"Task\n{TASK}\n",
        "user": {"login": "fixture-dev"},
        "base": {"repo": {"full_name": "fixture/upstream"}, "ref": "main", "sha": base},
        "head": {"repo": {"full_name": "fixture-dev/upstream", "fork": True}, "sha": head},
    }]]


def codeup_snapshot(*, head=HEAD, base=BASE):
    return [
        [MR_PATH, {
            "localId": 12, "detailUrl": MR_URL, "status": "UNDER_REVIEW",
            "author": {"userId": "fixture-dev"}, "description": f"Task\n{TASK}\n",
            "sourceProjectId": 42, "targetProjectId": 73, "sourceBranch": "feature/review",
            "targetBranch": "main", "targetProjectPathWithNamespace": "fixture/group/project",
        }],
        [CODEUP_ROOT + "/42/branches/feature%2Freview", {"name": "feature/review", "commit": {"id": head}}],
        [CODEUP_ROOT + "/73/branches/main", {"name": "main", "commit": {"id": base}}],
        [MR_PATH + "/diffs/patches", [
            {"relatedMergeItemType": "MERGE_SOURCE", "patchSetBizId": "current",
             "versionNo": 3, "commitId": head},
        ]],
    ]


def codeup_ci(*, passed=True, run_id=17):
    return [[MR_PATH + "/ciCheckList?patchSetBizId=current", {
        "latest": True, "status": "PASS" if passed else "FAIL", "itemCount": 1,
        "checkStatInfo": {"errorCount": 0, "failureCount": int(not passed), "runningCount": 0,
                          "inProgressCount": 0, "successCount": int(passed)},
        "commitStatuses": [
            {"ciTestCheckType": "COMMIT_STATUS", "context": "fixture-test", "id": run_id,
             "projectId": 73, "sha": HEAD, "state": "success" if passed else "failed"},
        ],
    }]]


class PlatformCLI(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="team-platform-cli-")
        self.addCleanup(temp.cleanup)
        self.sandbox = Path(temp.name)
        self.fixture = self.sandbox / "responses.json"
        self.trace = self.sandbox / "requests.jsonl"
        bin_dir = self.sandbox / "bin"
        bin_dir.mkdir()
        gh = bin_dir / "gh"
        fixture_command = shlex.join([sys.executable, "-I", "-B", str(SCRIPT), "--fixture-gh"])
        gh.write_text(f'#!/bin/sh\nexec {fixture_command} "$@"\n', encoding="utf-8")
        gh.chmod(0o700)
        self.env = {
            "HOME": str(self.sandbox),
            "PATH": str(bin_dir),
            "PLATFORM_FIXTURE": str(self.fixture),
            "PLATFORM_TRACE": str(self.trace),
        }

    def invoke(self, command, args, exchanges):
        self.fixture.write_text(json.dumps(exchanges), encoding="utf-8")
        self.trace.write_text("", encoding="utf-8")
        result = subprocess.run(
            [sys.executable, "-I", "-B", *command, *args], cwd=self.sandbox, env=self.env,
            stdin=subprocess.DEVNULL, capture_output=True, encoding="utf-8", timeout=10,
        )
        requested = [json.loads(line) for line in self.trace.read_text(encoding="utf-8").splitlines()]
        expected = [request for request, _ in exchanges]
        if expected and "--fixture-codeup" in command:
            expected.insert(0, "prompt")
        self.assertEqual(requested, expected, result.stderr)
        self.assertNotIn(TOKEN, result.stdout + result.stderr)
        return result

    def checked_base(self, result, message):
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")
        self.assertIn(message, result.stdout)
        self.assertIn(f"head {HEAD} · base {BASE}", result.stdout)
        match = re.search(r"--base-sha ([a-f0-9]{40})$", result.stdout, re.MULTILINE)
        self.assertIsNotNone(match, result.stdout)
        self.assertEqual(match[1], BASE)
        return ["--base-sha", match[1]]

    def rejected(self, result, message):
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual(result.stdout, "")
        self.assertIn(message, result.stderr)
        self.assertNotIn("Traceback", result.stderr)

    def test_github_delivery_and_recheck(self):
        command = [str(ROOT / "verify_pr.py")]
        args = ["--upstream", "fixture/upstream", "--fork", "fixture-dev/upstream",
                "--author", "fixture-dev", "--sha", HEAD, "--task", TASK,
                "--url", "https://github.com/fixture/upstream/pull/7"]
        initial = self.invoke(command, args, github_pr())
        recheck = args + self.checked_base(initial, "PR 元数据匹配")
        self.checked_base(self.invoke(command, recheck, github_pr()), "PR 元数据匹配")
        self.rejected(self.invoke(command, recheck, github_pr(head=MOVED)), "head SHA 已变化或不符")
        self.rejected(self.invoke(command, recheck, github_pr(base=MOVED)), "基准提交已变化")
        invalid = self.invoke(command, args + ["--url", TOKEN], [])
        self.assertEqual(invalid.returncode, 2)
        self.assertIn("--url 重复", invalid.stderr)
        response = github_pr()[0][1]
        self.rejected(self.invoke(command, args, [[GH_REQUEST, dict(response, number=7.0)]]), "PR 编号不符")
        duplicate = '{"number": 8, ' + json.dumps(response)[1:]
        self.rejected(self.invoke(command, args, [[GH_REQUEST, duplicate]]), "重复字段")
        self.rejected(self.invoke(command, args, [[GH_REQUEST, "gh-error"]]), "无法读取 PR")

    def test_codeup_delivery_ci_and_recheck(self):
        command = [str(SCRIPT), "--fixture-codeup"]
        args = ["--organization", "fixture", "--upstream", "codeup:fixture/group/project",
                "--url", MR_URL, "--source-id", "42", "--target-id", "73",
                "--source-branch", "feature/review", "--base", "main",
                "--author-id", "fixture-dev", "--task", TASK, "--sha", HEAD]
        snapshot, ci = codeup_snapshot(), codeup_ci()
        self.rejected(self.invoke(command, args + ["--sha", TOKEN], []), "--sha 重复")
        self.rejected(self.invoke(command, args + ["--checks-in", TOKEN], []), "参数缺失或格式不符")
        invalid_id = ["042" if item == "42" else item for item in args]
        self.rejected(self.invoke(command, invalid_id, []), "仓库 ID")
        initial = self.invoke(command, args, (snapshot + ci) * 2)
        recheck = args + self.checked_base(initial, "MR 元数据匹配 · 源版本 3")
        self.assertIn("1 项 CI 两次读取一致，均已通过", initial.stdout)
        self.checked_base(self.invoke(command, recheck, (snapshot + ci) * 2), "MR 元数据匹配")
        self.rejected(self.invoke(command, args, codeup_snapshot(head=MOVED)[:2]), "来源分支的最新提交已变化")
        self.rejected(self.invoke(command, recheck, codeup_snapshot(base=MOVED)[:3]), "目标分支基准已变化")
        self.rejected(self.invoke(command, args, snapshot + codeup_ci(passed=False)), "失败")
        self.rejected(self.invoke(command, recheck, snapshot + ci + snapshot + codeup_ci(run_id=18)),
                      "两次读取的 MR 检查明细已变化")


if __name__ == "__main__":
    if sys.argv[1:2] in (["--fixture-gh"], ["--fixture-codeup"]):
        serve_fixture(sys.argv[1], sys.argv[2:])
    else:
        result = unittest.main(exit=False).result
        if not result.wasSuccessful():
            sys.exit(1)
        print("PASS platform CLI loopback")
