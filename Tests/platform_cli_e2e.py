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
CODEUP_COMMAND = [str(SCRIPT), "--fixture-codeup"]
CODEUP_ARGS = ["--organization", "fixture", "--upstream", "codeup:fixture/group/project",
               "--url", MR_URL, "--source-id", "42", "--target-id", "73",
               "--source-branch", "feature/review", "--base", "main",
               "--author-id", "fixture-dev", "--task", TASK, "--sha", HEAD]


def block_network(event, _args):
    if event in ("socket.connect", "socket.getaddrinfo"):
        raise AssertionError("network use is forbidden in platform fixtures")


def run_verifier(script, args):
    target = str(ROOT / script)
    sys.argv = [target, *args]
    runpy.run_path(target, run_name="__main__")


def serve_fixture(mode, args):
    sys.addaudithook(block_network)
    if mode == "--fixture-github":
        run_verifier("verify_pr.py", args)
        return

    exchanges = json.loads(Path(os.environ["PLATFORM_FIXTURE"]).read_text(encoding="utf-8"))
    trace = Path(os.environ["PLATFORM_TRACE"])

    def next_response(request):
        with trace.open("a", encoding="utf-8") as stream:
            stream.write(json.dumps(request) + "\n")
        if not exchanges:
            raise AssertionError(f"unexpected extra fixture request {request!r}")
        expected, body, *options = exchanges.pop(0)
        if request != expected:
            raise AssertionError(f"expected fixture request {expected!r}, got {request!r}")
        return body, options[0] if options else {}

    if mode == "--fixture-gh":
        # Each gh request starts a new process in this invocation.
        exchanges = exchanges[len(trace.read_text(encoding="utf-8").splitlines()):]
        body, options = next_response(args)
        if options:
            raise AssertionError("unexpected response options for gh")
        if isinstance(body, str):
            if body == "gh-error":
                print(TOKEN, file=sys.stderr)
                sys.exit(1)
        else:
            body = json.dumps(body)
        sys.stdout.write(body)
        return

    class Response:
        def __init__(self, body, *, headers=None, status=200, raw=False):
            # Preserve duplicate keys in malformed fixture responses.
            self.body = (body if raw else json.dumps(body)).encode()
            self.headers = headers or {}
            self.status = status

        def read(self, limit):
            return self.body[:limit]

        def getheader(self, name):
            return self.headers.get(name)

    class CodeupConnection:
        def __init__(self, host, *, timeout):
            if host != "openapi-rdc.aliyuncs.com" or timeout != 15:
                raise AssertionError("unexpected Codeup endpoint or timeout")

        def request(self, method, path, *, headers):
            if method != "GET" or headers != {"x-yunxiao-token": TOKEN, "Accept": "application/json"}:
                raise AssertionError("expected a read-only request carrying the fixture token")
            body, options = next_response(path)
            self.response = Response(body, **options)

        def getresponse(self):
            return self.response

        def close(self):
            pass

    def prompt(_message):
        with trace.open("a", encoding="utf-8") as stream:
            stream.write('"prompt"\n')
        return TOKEN

    with patch("getpass.getpass", side_effect=prompt), patch.object(
            http.client, "HTTPSConnection", CodeupConnection):
        run_verifier("verify_mr.py", args)


def github_pr(*, head=HEAD, base=BASE):
    return [[GH_REQUEST, {
        "number": 7, "state": "open", "draft": False, "body": f"Task\n{TASK}\n",
        "user": {"login": "fixture-dev"},
        "base": {"repo": {"full_name": "fixture/upstream"}, "ref": "main", "sha": base},
        "head": {"repo": {"full_name": "fixture-dev/upstream", "fork": True}, "ref": "feature/ui", "sha": head},
    }]]


def codeup_snapshot(*, head=HEAD, base=BASE, patch="current"):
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
            {"relatedMergeItemType": "MERGE_SOURCE", "patchSetBizId": patch,
             "versionNo": 3, "commitId": head},
            {"relatedMergeItemType": "MERGE_TARGET", "patchSetBizId": "target",
             "versionNo": 8, "commitId": base},
            {"relatedMergeItemType": "MERGE_SOURCE", "patchSetBizId": "old",
             "versionNo": 2, "commitId": MOVED},
        ]],
    ]


def codeup_ci(*, status="PASS", run_id=17, runs=()):
    count = 2 + len(runs)
    return [[MR_PATH + "/ciCheckList?patchSetBizId=current", {
        "latest": True, "status": status, "itemCount": count,
        "checkStatInfo": {"errorCount": 0, "failureCount": int(status == "FAIL"),
                          "runningCount": int(status == "RUNNING"), "inProgressCount": 0,
                          "successCount": count - int(status != "PASS")},
        "checkList": [{"ciTestCheckType": "FLOW", "taskName": "build", "runId": run_id,
                       "state": status, "invalid": False}],
        "commitStatuses": [
            {"ciTestCheckType": "COMMIT_STATUS", "context": "fixture-test", "id": 17,
             "projectId": 73, "sha": HEAD, "state": "success"},
        ],
        "checkRuns": {"groupedCheckRuns": [], "tiledCheckRuns": list(runs)},
    }]]


def codeup_run(index, project):
    return {"id": index, "repositoryId": project, "name": f"fixture-{index}",
            "checkSuite": {"id": 71}, "writer": {"id": "fixture-ci", "type": "Bot"},
            "updatedAt": "2026-01-01T00:00:00Z", "headSha": HEAD,
            "status": "completed", "conclusion": "success"}


def codeup_pages(project, rows):
    size = 100
    total = len(rows)
    pages = (total + size - 1) // size
    return [
        [f"{CODEUP_ROOT}/{project}/checkRuns?ref={HEAD}&page={page}&perPage={size}",
         rows[(page - 1) * size:page * size],
         {"headers": {"x-total": str(total), "x-total-pages": str(pages), "x-page": str(page),
                      "x-per-page": str(size), "x-prev-page": str(page - 1) if page > 1 else "",
                      "x-next-page": str(page + 1) if page < pages else ""}}]
        for page in range(1, pages + 1)
    ]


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
        expected = [exchange[0] for exchange in exchanges]
        if expected and "--fixture-codeup" in command:
            expected.insert(0, "prompt")
        self.assertEqual(requested, expected, result.stderr)
        self.assertNotIn(TOKEN, result.stdout + result.stderr)
        return result

    def checked_base(self, result, message, *, head=HEAD):
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")
        self.assertIn(message, result.stdout)
        self.assertIn(f"head {head} · base {BASE}", result.stdout)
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
        command = [str(SCRIPT), "--fixture-github"]
        args = ["--upstream", "fixture/upstream", "--fork", "fixture-dev/upstream",
                "--author", "fixture-dev", "--sha", HEAD, "--task", TASK,
                "--url", "https://github.com/fixture/upstream/pull/7"]
        initial = self.invoke(command, args, github_pr())
        baseline = self.checked_base(initial, "PR 元数据匹配")
        recheck = args + baseline + ["--source-branch", "feature/ui"]
        wrong_branch = github_pr()
        wrong_branch[0][1]["head"]["ref"] = "feature/other"
        self.rejected(self.invoke(command, recheck, wrong_branch), "来源分支缺失或不符")
        confirmed = self.invoke(command, recheck, github_pr())
        self.checked_base(confirmed, "PR 元数据匹配")
        self.assertIn("PR 来源分支名与约定一致", confirmed.stdout)
        self.rejected(self.invoke(command, recheck, github_pr(head=MOVED)), "head SHA 已变化或不符")
        self.rejected(self.invoke(command, recheck, github_pr(base=MOVED)), "基准提交已变化")
        revised = [MOVED if item == HEAD else item for item in args] + baseline
        self.checked_base(self.invoke(command, revised, github_pr(head=MOVED)), "PR 元数据匹配", head=MOVED)
        response = github_pr(head=MOVED)[0][1]
        self.rejected(self.invoke(command, revised, [[GH_REQUEST, dict(response, body=f"prefix-{TASK}")]]),
                      "请在 PR 正文中单独列出本单的完整 UUID")
        invalid = self.invoke(command, args + ["--url", TOKEN], [])
        self.assertEqual(invalid.returncode, 2)
        self.assertEqual(invalid.stdout, "")
        self.assertIn("--url 重复", invalid.stderr)
        response = github_pr()[0][1]
        self.rejected(self.invoke(command, args, [[GH_REQUEST, dict(response, number=7.0)]]), "PR 编号不符")
        duplicate = '{"number": 8, ' + json.dumps(response)[1:]
        self.rejected(self.invoke(command, args, [[GH_REQUEST, duplicate]]), "重复字段")
        self.rejected(self.invoke(command, args, [[GH_REQUEST, "gh-error"]]), "无法读取 PR")
        print("PASS platform CLI · GitHub source branch")
        strict = recheck + ["--require-ci"]
        commit = f"repos/fixture/upstream/commits/{HEAD}"
        checks = GH_REQUEST[:-1] + [commit + "/check-runs?filter=latest&per_page=100&page=1"]
        statuses = GH_REQUEST[:-1] + [commit + "/status?per_page=100&page=1"]
        run = dict(id=5, head_sha=HEAD, name=TOKEN, status="completed", conclusion="success")
        ci = [[checks, dict(total_count=1, check_runs=[run])],
              [statuses, dict(total_count=0, sha=HEAD, state="pending", statuses=[])]]
        self.checked_base(self.invoke(command, strict, github_pr() + ci * 2 + github_pr()), "可见 CI")
        self.rejected(self.invoke(command, strict, wrong_branch), "来源分支缺失或不符")
        self.rejected(self.invoke(command, strict, github_pr() + ci * 2 + wrong_branch), "来源分支缺失或不符")
        rerun = [[checks, dict(total_count=1, check_runs=[dict(run, id=6)])], ci[1]]
        self.rejected(self.invoke(command, strict, github_pr() + ci + rerun), "两次读取的 CI 明细不同")
        self.rejected(self.invoke(command, strict, github_pr() + ci * 2 + github_pr(head=MOVED)), "head SHA")
        self.rejected(self.invoke(command, strict, github_pr() + [[checks, "gh-error"]]), "无法读取")
        repeated = self.invoke(command, strict + ["--require-ci"], [])
        self.assertEqual(repeated.returncode, 2)
        self.assertIn("--require-ci 重复", repeated.stderr)
        print("PASS platform CLI · GitHub CI recheck · head, source branch and rerun")
        print("PASS platform CLI · GitHub recheck")

    def test_codeup_delivery_ci_and_recheck(self):
        command, args = CODEUP_COMMAND, CODEUP_ARGS
        snapshot, ci = codeup_snapshot(), codeup_ci()
        self.rejected(self.invoke(command, args + ["--sha", TOKEN], []), "--sha 重复")
        self.rejected(self.invoke(command, args + ["--checks-in", TOKEN], []), "参数缺失或格式不符")
        invalid_id = ["042" if item == "42" else item for item in args]
        self.rejected(self.invoke(command, invalid_id, []), "仓库 ID")
        initial = self.invoke(command, args, (snapshot + ci) * 2)
        recheck = args + self.checked_base(initial, "MR 元数据匹配 · 源版本 3")
        self.assertIn("2 项 CI 两次读取一致，均已通过", initial.stdout)
        self.checked_base(self.invoke(command, recheck, (snapshot + ci) * 2), "MR 元数据匹配")
        self.rejected(self.invoke(command, args, codeup_snapshot(head=MOVED)[:2]), "来源分支的最新提交已变化")
        self.rejected(self.invoke(command, recheck, codeup_snapshot(base=MOVED)[:3]), "目标分支基准已变化")
        self.rejected(self.invoke(command, args, snapshot + codeup_ci(status="FAIL")), "CI 失败")
        second_read = snapshot + ci + snapshot
        for updated, reason in [
            (codeup_ci(status="RUNNING"), "CI 尚未完成"),
            (codeup_ci(status="FAIL"), "CI 失败"),
            (codeup_ci(run_id=18), "两次读取的 MR 检查明细已变化"),
            ([[ci[0][0], {"message": TOKEN}, {"status": 403}]], "只读权限不足"),
        ]:
            with self.subTest(reason=reason):
                self.rejected(self.invoke(command, recheck, second_read + updated), reason)

    def test_codeup_target_check_runs_paginated(self):
        args = CODEUP_ARGS + ["--checks-in", "target"]
        rows = [codeup_run(index, 73) for index in range(1, 102)]
        snapshot = codeup_snapshot()
        initial = snapshot + codeup_ci(runs=rows)
        pages = codeup_pages(73, rows)
        reordered = rows[::-1]
        steady = initial + pages + codeup_pages(73, reordered) + snapshot + codeup_ci(runs=reordered)
        result = self.invoke(CODEUP_COMMAND, args, steady)
        self.checked_base(result, "MR 元数据匹配 · 源版本 3")
        self.assertIn("目标库该提交可见的 101 项 Check Run 均成功，两次读取一致", result.stdout)
        self.assertIn("103 项 CI 两次读取一致，均已通过", result.stdout)

        path, last_rows, options = pages[-1]
        varied_total = {"headers": {**options["headers"], "x-total": "102"}}
        for last_page, reason in [
            ([path, last_rows, varied_total], "Check Run 分页信息不完整或已变化"),
            ([path, rows[:1], options], "Check Run 编号重复"),
            ([path, [dict(last_rows[0], repositoryId=42)], options], "Check Run 仓库不符"),
        ]:
            with self.subTest(reason=reason):
                self.rejected(self.invoke(CODEUP_COMMAND, args, initial + pages[:1] + [last_page]), reason)

        self.rejected(self.invoke(CODEUP_COMMAND, CODEUP_ARGS, initial), "请用 --checks-in 指定")
        # A normal JSON parser would silently retain the later success.
        ambiguous = '[{"conclusion": "private-failure", ' + json.dumps(last_rows)[2:]
        duplicate = [path, ambiguous, dict(options, raw=True)]
        result = self.invoke(CODEUP_COMMAND, args, initial + pages + pages[:1] + [duplicate])
        self.rejected(result, "Check Run 第 2 遍 · 第 2 页 · Codeup 响应含重复字段")
        self.assertNotIn("private-failure", result.stderr)
        print("PASS platform CLI · Codeup duplicate fields")
        print("PASS platform CLI · Codeup Check Run pagination")

    def test_codeup_source_check_runs_and_same_patch_ci_recheck(self):
        args = CODEUP_ARGS + ["--checks-in", "source", "--base-sha", BASE]
        rows = [codeup_run(index, 42) for index in (1, 2)]
        snapshot = codeup_snapshot()
        initial = snapshot + codeup_ci(runs=rows)
        pages = codeup_pages(42, rows)
        second_read = initial + pages + codeup_pages(42, rows[::-1]) + snapshot
        result = self.invoke(CODEUP_COMMAND, args, second_read + codeup_ci(runs=rows[::-1]))
        self.checked_base(result, "MR 元数据匹配 · 源版本 3")
        self.assertIn("来源库该提交可见的 2 项 Check Run 均成功，两次读取一致", result.stdout)
        self.assertIn("4 项 CI 两次读取一致，均已通过", result.stdout)

        for updated, reason in [
            (codeup_ci(status="RUNNING", runs=rows), "CI 尚未完成"),
            (codeup_ci(status="FAIL", runs=rows), "CI 失败"),
            (codeup_ci(run_id=18, runs=rows), "两次读取的 MR 检查明细已变化"),
            (codeup_ci(runs=[rows[0], codeup_run(3, 42)]), "MR 与指定仓库的 Check Run 明细不一致"),
        ]:
            with self.subTest(reason=reason):
                self.rejected(self.invoke(CODEUP_COMMAND, args, second_read + updated), reason)

        changed = [rows[0], dict(rows[1], updatedAt="2026-01-02T00:00:00Z")]
        self.rejected(self.invoke(CODEUP_COMMAND, args, initial + pages + codeup_pages(42, changed)),
                      "两次读取的 Check Run 已变化，新增 0 项、缺少 0 项、明细变化 1 项")
        new_patch = codeup_snapshot(patch="replacement")
        self.rejected(self.invoke(CODEUP_COMMAND, args, initial + pages * 2 + new_patch),
                      "核对期间 MR、版本或基准已变化")
        self.rejected(self.invoke(CODEUP_COMMAND, args, snapshot + codeup_ci(status="FAIL", runs=rows)), "CI 失败")
        print("PASS platform CLI · Codeup CI recheck")

    def test_codeup_required_ci(self):
        required = ["--require-gate", "FLOW", "build", "--require-status", "target", "fixture-test",
                    "--require-run", "Bot", "fixture-ci", "fixture-101"]
        args = CODEUP_ARGS + ["--checks-in", "source"] + required
        # The required run is only on the last page and not embedded in the MR.
        rows = [codeup_run(index, 42) for index in range(1, 102)]
        snapshot = codeup_snapshot() + codeup_ci()
        pages = codeup_pages(42, rows)
        sequence = snapshot + pages + codeup_pages(42, rows[::-1]) + snapshot
        result = self.invoke(CODEUP_COMMAND, args, sequence)
        self.checked_base(result, "约定项目均已核对 · 流水线及代码扫描 1 · 提交状态 1 · Check Run 1")
        self.assertNotIn("fixture-ci", result.stdout)

        self.rejected(self.invoke(CODEUP_COMMAND, CODEUP_ARGS + required, []), "需要用 --checks-in")
        self.rejected(self.invoke(CODEUP_COMMAND, args + required[:3], []), "--require-gate 重复")
        for key, replacement, reason in [
            ("FLOW", "CODE_SCAN", "约定检查缺失"),
            ("target", "source", "约定提交状态缺失"),
            ("fixture-ci", TOKEN, "约定 Check Run 未唯一匹配"),
        ]:
            with self.subTest(key=key):
                wrong = [replacement if part == key else part for part in args]
                self.rejected(self.invoke(CODEUP_COMMAND, wrong, snapshot + pages), reason)
        new_ci = codeup_ci()
        new_ci[0][1]["checkList"][0]["taskName"] = TOKEN
        self.rejected(self.invoke(CODEUP_COMMAND, args, sequence[:-1] + new_ci), "约定检查缺失")
        print("PASS platform CLI · Codeup required CI")


if __name__ == "__main__":
    if sys.argv[1:2] in (["--fixture-gh"], ["--fixture-github"], ["--fixture-codeup"]):
        serve_fixture(sys.argv[1], sys.argv[2:])
    else:
        result = unittest.main(exit=False).result
        if not result.wasSuccessful():
            sys.exit(1)
        print("PASS platform CLI loopback")
