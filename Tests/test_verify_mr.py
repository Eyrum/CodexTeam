import copy
import getpass
import io
import json
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest.mock import patch

import verify_mr as mr


def run_item(index, **changes):
    row = dict(id=index, name=f"unit-{index}", checkSuite=dict(id=71),
               writer=dict(type="User", id="writer01"), updatedAt="2026-01-01T00:00:00Z",
               headSha="a"*40, status="completed", conclusion="success")
    row.update(changes)
    return row


def page_headers(page, total):
    pages = (total + 99) // 100
    return {"x-total": str(total), "x-total-pages": str(pages), "x-page": str(page),
            "x-per-page": "100", "x-prev-page": str(page - 1) if page > 1 else "",
            "x-next-page": str(page + 1) if page < pages else None}


class TestCodeup(unittest.TestCase):
    def setUp(self):
        self.task = "12345678-1234-1234-1234-123456789ABC"
        self.url = "https://codeup.aliyun.com/demo/group/mobile/change/12"
        self.argv = ["--organization", "org01", "--upstream", "codeup:demo/group/mobile",
                     "--url", self.url, "--source-id", "42", "--target-id", "73",
                     "--source-branch", "feature/ui", "--base", "main", "--author-id", "user01",
                     "--task", self.task, "--sha", "A"*40]
        self.args = mr.arguments(self.argv)
        self.record = dict(localId=12, detailUrl=self.url, status="UNDER_REVIEW",
                           author=dict(userId="user01"), description="Relates to " + self.task,
                           sourceProjectId=42, targetProjectId=73, sourceBranch="feature/ui",
                           targetBranch="main", targetProjectPathWithNamespace="demo/group/mobile")
        self.patches = [
            dict(relatedMergeItemType="MERGE_SOURCE", patchSetBizId="current", versionNo=3, commitId="a"*40),
            dict(relatedMergeItemType="MERGE_TARGET", patchSetBizId="base", versionNo=8, commitId="c"*40),
            dict(relatedMergeItemType="MERGE_SOURCE", patchSetBizId="old", versionNo=2, commitId="b"*40),
        ]
        self.ci = dict(latest=True, status="PASS", itemCount=2,
                       checkStatInfo=dict(errorCount=0, failureCount=0, runningCount=0,
                                          inProgressCount=0, successCount=2),
                       checkList=[dict(ciTestCheckType="FLOW", taskName="build", state="PASS", invalid=False)],
                       checkRuns=dict(groupedCheckRuns=[], tiledCheckRuns=[]),
                       commitStatuses=[dict(ciTestCheckType="COMMIT_STATUS", context="unit", id=17,
                                            projectId=73, sha="a"*40, state="success")])
        root = "/oapi/v1/codeup/organizations/org01/repositories"
        path = root + "/73/changeRequests/12"
        self.responses = {
            path: self.record,
            root + "/42/branches/feature%2Fui": dict(name="feature/ui", commit=dict(id="a"*40)),
            root + "/73/branches/main": dict(name="main", commit=dict(id="c"*40)),
            path + "/diffs/patches": self.patches,
            path + "/ciCheckList?patchSetBizId=current": self.ci,
        }

    def test_read_only_end_to_end(self):
        # Exercise the CLI and request builder without DNS, credentials or stored data.
        calls = []
        with patch("verify_mr.http.client.HTTPSConnection") as client, \
                patch("verify_mr.getpass.getpass", return_value="fake-test-value"), \
                redirect_stdout(io.StringIO()) as out:
            conn = client.return_value
            response = conn.getresponse.return_value
            response.status = 200

            def respond(method, path, headers):
                self.assertEqual(method, "GET")
                self.assertEqual(headers["x-yunxiao-token"], "fake-test-value")
                self.assertNotIn("fake-test-value", path)
                response.read.return_value = json.dumps(self.responses[path]).encode()
                calls.append(path)

            conn.request.side_effect = respond
            self.assertEqual(mr.main(self.argv + ["--base-sha", "C"*40]), 0)
            self.assertEqual(calls, list(self.responses) * 2)
            for call in client.call_args_list:
                self.assertEqual(call.args, ("openapi-rdc.aliyuncs.com",))
            self.assertEqual(conn.close.call_count, 10)
            self.assertIn("源版本 3", out.getvalue())
            self.assertIn("2 项 CI 两次读取一致", out.getvalue())
            self.assertNotIn("fake-test-value", out.getvalue())

    def test_plain_ci_rerun_never_reports_success(self):
        for status in ("RUNNING", "FAIL"):
            calls = []

            def get(path, token):
                calls.append(path)
                if "/ciCheckList?" in path and calls.count(path) == 2:
                    return dict(self.ci, status=status)
                return self.responses[path]

            with self.subTest(status=status), patch("verify_mr.read_json", side_effect=get), \
                    patch("verify_mr.getpass.getpass", return_value="fixture"), \
                    redirect_stdout(io.StringIO()) as out, redirect_stderr(io.StringIO()) as err:
                self.assertEqual(mr.main(self.argv), 1)
                self.assertEqual(calls, list(self.responses) * 2)
                self.assertIn("尚未完成" if status == "RUNNING" else "失败", err.getvalue())
                self.assertEqual(out.getvalue(), "")

    def test_plain_ci_revalidates_details_and_identity(self):
        def changed(group, **fields):
            ci = copy.deepcopy(self.ci)
            ci[group][0].update(fields)
            return ci

        for second in [
            dict(self.ci, latest=False), dict(self.ci, itemCount=3), dict(self.ci, commitStatuses=[]),
            changed("checkList", state="RUNNING"), changed("checkList", invalid=True),
            changed("checkList", taskName="replacement"), changed("checkList", ciTestCheckType="CODE_SCAN"),
            changed("checkList", runId=77), changed("commitStatuses", state="failed"),
            changed("commitStatuses", sha="d"*40), changed("commitStatuses", projectId=42),
            changed("commitStatuses", id=18), changed("commitStatuses", context="other"),
        ]:
            with self.subTest(second=second), self.assertRaises(mr.Unverified):
                replies = iter([self.ci, second])
                mr.verify(self.args, lambda path: next(replies) if "/ciCheckList?" in path else self.responses[path])

    def test_ci_list_order_does_not_change_result(self):
        ci = self.ci
        ci["itemCount"] = ci["checkStatInfo"]["successCount"] = 4
        ci["checkList"].append(dict(ci["checkList"][0], ciTestCheckType="CODE_SCAN"))
        ci["commitStatuses"].append(dict(ci["commitStatuses"][0], id=19, context="lint"))
        reordered = copy.deepcopy(ci)
        reordered["checkList"].reverse()
        reordered["commitStatuses"].reverse()
        answers = iter([ci, reordered])
        result = mr.verify(self.args, lambda path: next(answers) if "/ciCheckList?" in path else self.responses[path])
        self.assertEqual(result[1:], (4, 0))
        self.assertEqual(list(answers), [])

    def test_required_ci_accepts_distinct_repeated_expectations(self):
        self.ci["checkList"].append(dict(self.ci["checkList"][0], ciTestCheckType="CODE_SCAN"))
        self.ci["commitStatuses"].append(dict(self.ci["commitStatuses"][0], id=18, projectId=42, context="lint"))
        self.ci["itemCount"] = self.ci["checkStatInfo"]["successCount"] = 4
        args = mr.arguments(self.argv + [
            "--require-gate", "FLOW", "build", "--require-gate", "CODE_SCAN", "build",
            "--require-status", "target", "unit", "--require-status", "source", "lint",
            "--checks-in", "source", "--require-run", "User", "writer01", "unit-1",
            "--require-run", "Bot", "writer02", "unit-1",
        ])

        def get(path, *, paged=False):
            if not paged:
                return self.responses[path]
            self.assertIn("/42/checkRuns?", path)
            # These checks are visible in the repository but not embedded in the MR.
            return [run_item(1), run_item(2, name="unit-1", writer=dict(type="Bot", id="writer02"))], page_headers(1, 2)

        self.assertEqual(mr.verify(args, get)[1:], (4, 2))

    def test_green_ci_does_not_replace_required_gate_or_status(self):
        self.assertEqual(mr.verify(self.args, self.responses.__getitem__)[1:], (2, 0))
        for extra in [
            ["--require-gate", "CODE_SCAN", "build", "--require-gate", "FLOW", "build"],
            ["--require-gate", "FLOW", "Build"],
            ["--require-status", "source", "unit"],
            ["--require-status", "target", "Unit"],
            ["--require-gate", "FLOW", "private-job"],
        ]:
            with self.subTest(extra=extra):
                args = mr.arguments(self.argv + extra)
                with self.assertRaises(mr.Unverified) as caught:
                    mr.verify(args, self.responses.__getitem__)
                self.assertNotIn("private-job", str(caught.exception))

    def test_required_run_matches_writer_type_id_and_name_on_one_row(self):
        rows = [run_item(1), run_item(2, writer=dict(type="Bot", id="private-writer"))]

        def get(path, *, paged=False):
            return (rows, page_headers(1, 2)) if paged else self.responses[path]

        for kind, writer, name in [("Bot", "writer01", "unit-1"), ("User", "private-writer", "unit-1"),
                                   ("Bot", "private-writer", "unit-1"), ("User", "writer01", "Unit-1")]:
            with self.subTest(kind=kind, writer=writer, name=name):
                args = mr.arguments(self.argv + ["--checks-in", "target", "--require-run", kind, writer, name,
                                                 "--require-run", "Bot", "private-writer", "unit-2"])
                with self.assertRaises(mr.Unverified) as caught:
                    mr.verify(args, get)
                self.assertNotIn("private-writer", str(caught.exception))

    def test_required_run_rejects_ambiguous_green_reruns(self):
        rows = [run_item(1), run_item(2, name="unit-1")]

        def get(path, *, paged=False):
            return (rows, page_headers(1, 2)) if paged else self.responses[path]

        args = mr.arguments(self.argv + ["--checks-in", "source", "--require-run", "User", "writer01", "unit-1"])
        with self.assertRaisesRegex(mr.Unverified, "未唯一匹配"):
            mr.verify(args, get)

    def test_required_gate_missing_on_second_green_read(self):
        args = mr.arguments(self.argv + ["--require-gate", "FLOW", "build"])
        replacement = dict(self.ci["checkList"][0], taskName="private-replacement")
        replies = iter([self.ci, dict(self.ci, checkList=[replacement])])
        with self.assertRaises(mr.Unverified) as caught:
            mr.verify(args, lambda path: next(replies) if "/ciCheckList?" in path else self.responses[path])
        self.assertEqual(list(replies), [])
        self.assertNotIn("private-replacement", str(caught.exception))

    def test_invalid_or_duplicate_requirements_rejected_privately_before_prompt(self):
        source = ["--checks-in", "source"]
        run = ["--require-run", "Bot", "private-writer", "private-job"]
        cases = [
            ["--require-gate", "flow", "private-job"], ["--require-gate", "FLOW", " "],
            ["--require-status", "other", "private-job"], ["--require-status", "source", "private-job\n"],
            run, source + ["--require-run", "bot", "private-writer", "job"],
            source + ["--require-run", "Bot", "private/writer", "job"],
            source + ["--require-run", "User", "private-writer", "job\tname"],
            ["--require-gate", "CODE_SCAN", "private-job"] * 2,
            ["--require-status", "source", "private-job", "--require-status", "target", "private-job"],
            ["--require-status", "target", "private-job"] * 2, source + run * 2,
        ]
        with patch("verify_mr.getpass.getpass") as prompt, patch("verify_mr.read_json") as read:
            for extra in cases:
                with self.subTest(extra=extra), redirect_stdout(io.StringIO()) as out, \
                        redirect_stderr(io.StringIO()) as err:
                    self.assertEqual(mr.main(self.argv + extra), 1)
                    self.assertEqual(out.getvalue(), "")
                    self.assertNotIn("private", err.getvalue())
            prompt.assert_not_called()
            read.assert_not_called()

    def test_ci_second_read_failure_stops_confirmation(self):
        replies = list(self.responses.values()) * 2
        replies[-1] = mr.Unverified("只读权限不足")
        with patch("verify_mr.getpass.getpass", return_value="fixture"), \
                patch("verify_mr.read_json", side_effect=replies), \
                redirect_stderr(io.StringIO()) as err, redirect_stdout(io.StringIO()) as out:
            self.assertEqual(mr.main(self.argv), 1)
            self.assertIn("只读权限不足", err.getvalue())
            self.assertEqual(out.getvalue(), "")

    def test_merge_requirements_are_separate_from_ci(self):
        for fields, message in [
            (dict(), "尚未确认"),
            (dict(allRequirementsPass=False), "未满足"),
            (dict(allRequirementsPass=True, conflictCheckStatus="HAS_CONFLICT"), "存在合并冲突"),
            (dict(allRequirementsPass=True, conflictCheckStatus="NO_CONFLICT"), "卡点通过且无冲突"),
        ]:
            with self.subTest(fields=fields):
                self.record.update(fields)
                result, count, runs = mr.verify(self.args, self.responses.__getitem__)
                self.assertEqual(count, 2)
                self.assertEqual(runs, 0)
                self.assertIn(message, result.merge_summary())

    def test_check_runs_paged_cli(self):
        items = [run_item(i, repositoryId=73) for i in range(1, 102)]
        self.ci["checkRuns"]["tiledCheckRuns"] = items
        self.ci["itemCount"] = self.ci["checkStatInfo"]["successCount"] = 103
        requested = []
        with patch("verify_mr.http.client.HTTPSConnection") as client, \
                patch("verify_mr.getpass.getpass", return_value="fake-test-value"), \
                redirect_stdout(io.StringIO()) as out:
            conn = client.return_value
            response = conn.getresponse.return_value
            response.status = 200

            def respond(method, path, headers):
                self.assertEqual(method, "GET")
                self.assertEqual(headers["x-yunxiao-token"], "fake-test-value")
                if path in self.responses:
                    body = self.responses[path]
                else:
                    page = len(requested) % 2 + 1
                    base = "/oapi/v1/codeup/organizations/org01/repositories/73/checkRuns"
                    self.assertEqual(path, f"{base}?ref={'a'*40}&page={page}&perPage=100")
                    response.getheader.side_effect = page_headers(page, 101).get
                    body = items[(page-1)*100:page*100]
                    requested.append(page)
                response.read.return_value = json.dumps(body).encode()

            conn.request.side_effect = respond
            self.assertEqual(mr.main(self.argv + ["--checks-in", "target"]), 0)
            self.assertEqual(requested, [1, 2, 1, 2])
            self.assertEqual(conn.close.call_count, 14)
            self.assertIn("目标库该提交可见的 101 项", out.getvalue())
            self.assertIn("103 项 CI", out.getvalue())

    def test_check_runs_source_is_independent(self):
        args = mr.arguments(self.argv + ["--checks-in", "source"])
        scans = []

        def get(path, *, paged=False):
            if not paged:
                return self.responses[path]
            self.assertIn("/42/checkRuns?ref=" + args.sha, path)
            scans.append(path)
            rows = [run_item(1, projectId=42), run_item(2, projectId=42)]
            return (rows if len(scans) == 1 else rows[::-1]), page_headers(1, 2)

        _, count, runs = mr.verify(args, get)
        self.assertEqual((count, runs, len(scans)), (2, 2, 2))

    def test_check_runs_never_switch_repositories(self):
        args = mr.arguments(self.argv + ["--checks-in", "target"])
        requested = []

        def get(path, *, paged=False):
            if not paged:
                return self.responses[path]
            requested.append(path)
            return [run_item(1, repositoryId=args.source_id)], page_headers(1, 1)

        with self.assertRaisesRegex(mr.Unverified, "仓库不符"):
            mr.verify(args, get)
        self.assertEqual(len(requested), 1)
        self.assertIn("/73/checkRuns?", requested[0])

    def test_check_runs_pagination_inconsistencies(self):
        items = [run_item(i) for i in range(1, 102)]
        h1, h2 = page_headers(1, 101), page_headers(2, 101)
        for field, bad in [("x-page", "2"), ("x-per-page", "20"), ("x-total", "101, 101"),
                           ("x-total", None), ("x-total", "1001"), ("x-total-pages", "1"),
                           ("x-prev-page", "1"), ("x-next-page", None), ("x-next-page", "3")]:
            with self.subTest(field=field, bad=bad), self.assertRaises(mr.Unverified):
                mr.load_runs(lambda *a, **kw: (items[:100], {**h1, field: bad}), "/repos", 73, self.args.sha)
        for rows, headers in [
            ([], h2), (items[-2:], h2), (items[:1], h2),
            (items[-1:], {**h2, "x-total": "102"}), (items[-1:], {**h2, "x-page": "1"}),
            (items[-1:], {**h2, "x-prev-page": None}), (items[-1:], {**h2, "x-next-page": "3"}),
        ]:
            pages = iter([(items[:100], h1), (rows, headers)])
            with self.subTest(length=len(rows), headers=headers), self.assertRaises(mr.Unverified):
                mr.load_runs(lambda *a, **kw: next(pages), "/repos", 73, self.args.sha)
        with self.assertRaisesRegex(mr.Unverified, "没有可见"):
            mr.load_runs(lambda *a, **kw: ([], page_headers(1, 0)), "/repos", 73, self.args.sha)

    def test_check_run_positions_and_changes_do_not_expose_names(self):
        args = mr.arguments(self.argv + ["--checks-in", "target"])
        rows = [run_item(i) for i in range(1, 103)]

        def verify_pages(last, headers):
            pages = iter([(rows[:100], page_headers(1, 102)), (rows[100:], page_headers(2, 102)),
                          (rows[:100], page_headers(1, 102)), (last, headers)])

            def get(path, *, paged=False):
                return next(pages) if paged else self.responses[path]

            with self.assertRaises(mr.Unverified) as caught:
                mr.verify(args, get)
            self.assertNotIn("private", str(caught.exception))
            return str(caught.exception)

        failed = run_item(102, name="private", conclusion="failure")
        message = verify_pages([rows[100], failed], page_headers(2, 102))
        self.assertIn("第 2 遍 · 第 2 页 · 页内第 2 项", message)
        self.assertIn("重跑", message)
        message = verify_pages(rows[100:], dict(page_headers(2, 102), **{"x-page": "private"}))
        self.assertIn("第 2 遍 · 第 2 页", message)
        self.assertNotIn("页内", message)
        changed = [run_item(101, name="private"), run_item(103)]
        self.assertIn("新增 1 项、缺少 1 项、明细变化 1 项", verify_pages(changed, page_headers(2, 102)))

    def test_check_runs_reject_unproven_results(self):
        cases = [dict(id=True), dict(repositoryId=42), dict(projectId=88), dict(headSha="b"*40),
                 dict(checkSuite={}), dict(writer={}), dict(writer=dict(id="who", type="unknown")),
                 dict(name=" "), dict(updatedAt=None)]
        cases.extend(dict(status=value) for value in ("queued", "in_progress", "unknown"))
        cases.extend(dict(conclusion=value) for value in ("failure", "cancelled", "timed_out",
                                                           "neutral", "skipped", "unknown", None))
        for changes in cases:
            with self.subTest(changes=changes), self.assertRaises(mr.Unverified):
                mr.check_run(run_item(1, **changes), 73, self.args.sha)

    def test_check_runs_no_silent_rerun_override(self):
        args = mr.arguments(self.argv + ["--checks-in", "target"])

        def verify_with(scans):
            def get(path, *, paged=False):
                if not paged:
                    return self.responses[path]
                rows = next(scans)
                return rows, page_headers(1, len(rows))
            return mr.verify(args, get)

        first = run_item(1)
        retry = run_item(2, name=first["name"])
        failure = run_item(1, conclusion="failure")
        for rows in ([failure, retry], [retry, failure]):
            with self.assertRaisesRegex(mr.Unverified, "重跑"):
                verify_with(iter([rows]))
        for changed in [retry, run_item(1, updatedAt="2026-01-02T00:00:00Z"),
                        run_item(1, externalId="different"), run_item(1, createdAt="2026-01-01T00:00:00Z"),
                        run_item(1, writer=dict(type="User", id="writer02")),
                        run_item(1, checkSuite=dict(id=72)), run_item(1, name="changed")]:
            with self.subTest(changed=changed), self.assertRaisesRegex(mr.Unverified, "两次读取"):
                verify_with(iter([[first], [changed]]))
        self.assertEqual(verify_with(iter([[retry], [retry]]))[2], 1)

    def test_check_runs_mr_linkage_and_opaque_groups(self):
        args = mr.arguments(self.argv + ["--checks-in", "source"])
        linked = {1: mr.check_run(run_item(1), 42, args.sha)}
        for bad in [dict(tiledCheckRuns=[{}]), dict(groupedCheckRuns=[{}]),
                    dict(tiledCheckRuns=[run_item(2)]), dict(unknown=[run_item(1)]),
                    dict(tiledCheckRuns=[run_item(1), run_item(1)]),
                    dict(tiledCheckRuns=[run_item(1, name="other")]),
                    dict(tiledCheckRuns=[run_item(1, headSha="b"*40)])]:
            with self.subTest(bad=bad), self.assertRaises(mr.Unverified):
                mr.linked_runs(bad, args, linked)
        with self.assertRaisesRegex(mr.Unverified, "明细不全"):
            mr.check_ci(dict(self.ci, checkRuns=dict(tiledCheckRuns=[run_item(1)])), args, linked)

    def test_check_runs_ci_changes_during_paging(self):
        args = mr.arguments(self.argv + ["--checks-in", "source"])
        samples = iter([self.ci, dict(self.ci, status="RUNNING")])

        def get(path, *, paged=False):
            if paged:
                return [run_item(1)], page_headers(1, 1)
            return next(samples) if "/ciCheckList?" in path else self.responses[path]

        with self.assertRaisesRegex(mr.Unverified, "尚未完成"):
            mr.verify(args, get)
        self.ci["latest"] = False
        with self.assertRaisesRegex(mr.Unverified, "最新 MR 版本"):
            mr.verify(args, self.responses.__getitem__)

    def test_mr_changes_on_second_check_run_page_scan(self):
        args = mr.arguments(self.argv + ["--checks-in", "target"])
        scans = 0

        def get(path, *, paged=False):
            nonlocal scans
            if paged:
                scans += 1
                if scans == 2:
                    self.patches[0]["patchSetBizId"] = "new-patch"
                return [run_item(1)], page_headers(1, 1)
            return self.responses[path]

        with self.assertRaisesRegex(mr.Unverified, "版本或基准已变化"):
            mr.verify(args, get)
        self.assertEqual(scans, 2)

    def test_invalid_inputs_rejected_before_prompt(self):
        invalid = [("--url", self.url + suffix) for suffix in ("?key=value", "#diff", "/", "\n")]
        invalid += [("--url", self.url[:-2] + "012"), ("--url", self.url.replace("group", "other")),
                    ("--url", self.url.replace("com/", "com.invalid/")), ("--organization", "../bad"),
                    ("--source-branch", "../main"), ("--upstream", "demo/mobile"), ("--task", "bad"),
                    ("--sha", "a"*39), ("--author-id", ""), ("--target-id", "0")]
        with patch("verify_mr.getpass.getpass") as prompt, redirect_stderr(io.StringIO()):
            for key, value in invalid:
                with self.subTest(key=key, value=value):
                    argv = self.argv.copy()
                    argv[argv.index(key) + 1] = value
                    self.assertEqual(mr.main(argv), 1)
            prompt.assert_not_called()

    def test_ambiguous_arguments_fail_privately_before_prompt(self):
        cases = [self.argv + ["--unknown=private-value"], self.argv + ["--checks-in", "private-value"],
                 self.argv + ["--target-id", "private-value"], self.argv[:-1]]
        for original, replacement in [
            ("--organization", "--organ"), ("--task", "--tas"),
            ("42", "4_2"), ("73", "+73"), ("73", "073"), ("42", "４２"),
            (self.task, self.task.replace("-", "")), (self.task, "{" + self.task + "}"),
            (self.task, "urn:uuid:" + self.task), (self.task, self.task.replace("-", "--")),
        ]:
            argv = self.argv.copy()
            argv[argv.index(original)] = replacement
            cases.append(argv)
        with patch("verify_mr.getpass.getpass") as prompt, patch("verify_mr.read_json") as read:
            for argv in cases:
                with self.subTest(argv=argv), redirect_stdout(io.StringIO()) as out, \
                        redirect_stderr(io.StringIO()) as err:
                    self.assertEqual(mr.main(argv), 1)
                    self.assertEqual(out.getvalue(), "")
                    self.assertIn("MR 未通过核对", err.getvalue())
                    for value in ("private-value", self.task, self.url, "user01", "feature/ui"):
                        self.assertNotIn(value, err.getvalue())
            prompt.assert_not_called()
            read.assert_not_called()

    def test_help_and_complete_options(self):
        with redirect_stdout(io.StringIO()) as out, self.assertRaises(SystemExit) as result:
            mr.main(["--help"])
        self.assertEqual(result.exception.code, 0)
        self.assertIn("--source-id", out.getvalue())
        args = mr.arguments([key + "=" + value for key, value in zip(self.argv[::2], self.argv[1::2])])
        self.assertEqual((args.source_id, args.target_id, args.task), (42, 73, self.task.lower()))

    def test_repeated_options_rejected_before_prompt(self):
        argv = self.argv + ["--base-sha", "c"*40, "--checks-in", "target"]
        repeated = [[key, value] for key, value in zip(argv[::2], argv[1::2])]
        repeated += [["--sha=" + "b"*40], ["--base-sha", "d"*40], ["--checks-in", "source"],
                     ["--target-id=42"], ["--task", "private-value"]]
        with patch("verify_mr.getpass.getpass") as prompt, patch("verify_mr.read_json") as read:
            for extra in repeated:
                key = extra[0].split("=")[0]
                with self.subTest(key=key), redirect_stderr(io.StringIO()) as error:
                    self.assertEqual(mr.main(argv + extra), 1)
                    self.assertIn(key + " 重复", error.getvalue())
                    for value in (self.task, self.url, "b"*40, "private-value"):
                        self.assertNotIn(value, error.getvalue())
            prompt.assert_not_called()
            read.assert_not_called()

    def test_mr_identity_and_status(self):
        for field, wrong in [
            ("localId", 13), ("detailUrl", self.url + "/"), ("status", "UNDER_DEV"), ("status", "CLOSED"),
            ("status", "MERGED"), ("workInProgress", True), ("author", {"userId": "someone"}),
            ("targetProjectPathWithNamespace", "demo/other/mobile"), ("targetProjectId", 42),
            ("sourceProjectId", 73), ("sourceBranch", "main"), ("targetBranch", "develop"),
            ("description", "no task"), ("description", "other-" + self.task), ("description", self.task + "1"),
        ]:
            with self.subTest(field=field, wrong=wrong), self.assertRaises(mr.Unverified):
                mr.check_mr(dict(self.record, **{field: wrong}), self.args)
        mr.check_mr(dict(self.record, status="TO_BE_MERGED"), self.args)

    def test_version_identity(self):
        for changes in [dict(versionNo=2), dict(versionNo=True), dict(patchSetBizId="old"),
                        dict(patchSetBizId="p&ref=other"), dict(commitId="b"*40),
                        dict(relatedMergeItemType="MERGE_TARGET")]:
            patches = [dict(self.patches[0], **changes)] + self.patches[1:]
            with self.subTest(changes=changes), self.assertRaises(mr.Unverified):
                mr.current_patch(patches, self.args.sha)
        with self.assertRaises(mr.Unverified):
            mr.current_patch([], self.args.sha)

    def test_ci_must_be_complete_current_and_successful(self):
        for changes in [
            dict(latest=False), dict(latest=1), dict(itemCount=0), dict(itemCount=3),
            dict(status="RUNNING"), dict(status="FAIL"), dict(status="UNKNOWN"),
            dict(checkStatInfo=dict(self.ci["checkStatInfo"], failureCount=1)),
            dict(checkStatInfo=dict(self.ci["checkStatInfo"], successCount=True)),
            dict(checkRuns=dict(tiledCheckRuns=[{}])), dict(commitStatuses=[]),
            dict(checkList=[], commitStatuses=self.ci["commitStatuses"]*2),
            dict(checkList=self.ci["checkList"]*2, commitStatuses=[]),
        ]:
            with self.subTest(changes=changes), self.assertRaises(mr.Unverified):
                mr.check_ci(dict(self.ci, **changes), self.args)
        for group, changes in [
            ("commitStatuses", dict(sha="b"*40)), ("commitStatuses", dict(projectId=88)),
            ("commitStatuses", dict(state="running")), ("commitStatuses", dict(state="failed")),
            ("checkList", dict(invalid=True)), ("checkList", dict(state="FAIL")),
            ("checkList", dict(ciTestCheckType="NEW_TYPE")),
        ]:
            with self.subTest(group=group, changes=changes), self.assertRaises(mr.Unverified):
                ci = copy.deepcopy(self.ci)
                ci[group][0].update(changes)
                mr.check_ci(ci, self.args)

    def test_rejects_change_during_read(self):
        for index, changes in [(0, dict(status="TO_BE_MERGED")), (0, dict(allRequirementsPass=False)),
                               (0, dict(conflictCheckStatus="CHECKING")), (1, dict(commit=dict(id="d"*40))),
                               (2, dict(commit=dict(id="e"*40))), (3, dict(patchSetBizId="replacement"))]:
            rows = list(self.responses.values())
            after = copy.deepcopy(rows[:4])
            (after[3][0] if index == 3 else after[index]).update(changes)
            replies = iter(rows + after)
            with self.subTest(index=index), self.assertRaises(mr.Unverified):
                mr.verify(self.args, lambda path: next(replies))
        args = mr.arguments(self.argv + ["--base-sha", "b"*40])
        with self.assertRaisesRegex(mr.Unverified, "基准"):
            mr.verify(args, self.responses.__getitem__)

    def test_ambiguous_response_never_overwrites_failed_checks(self):
        with patch("verify_mr.http.client.HTTPSConnection") as client:
            conn = client.return_value
            response = conn.getresponse.return_value
            response.status = 200
            for data, paged, reason in [
                (b'{"status":"private-failure","status":"PASS"}', False, "重复字段"),
                (br'{"checkList":[{"state":"private-failure","st\u0061te":"PASS"}]}', False, "重复字段"),
                (b'[{"conclusion":"private-failure","conclusion":"success"}]', True, "重复字段"),
                *[(b'{"private-failure":' + value + b'}', False, "无效数值")
                  for value in (b"NaN", b"Infinity", b"-Infinity", b"1e999")]
            ]:
                with self.subTest(data=data), self.assertRaisesRegex(mr.Unverified, reason) as caught:
                    conn.reset_mock()
                    response.read.return_value = data
                    mr.read_json("/fixture", "private-token", paged=paged)
                self.assertNotIn("private", str(caught.exception))
                conn.close.assert_called_once()
                response.getheader.assert_not_called()
            response.read.return_value = b'[{"id":1,"time":1.5},{"id":2,"time":0.0}]'
            self.assertEqual(mr.read_json("/fixture", "private-token"),
                             [dict(id=1, time=1.5), dict(id=2, time=0.0)])

    def test_transport_does_not_follow_or_echo(self):
        with patch("verify_mr.getpass.getpass", return_value="fake-test-value"), \
                patch("verify_mr.http.client.HTTPSConnection") as client:
            conn = client.return_value
            response = conn.getresponse.return_value
            for code, data, message in [(401, b"", "权限"), (403, b"", "权限"), (404, b"", "不可见"),
                                        (302, b"", "重定向"), (500, b"", "未成功"),
                                        (200, b"fake-test-value", "无法读取"), (200, b"{}", "字段缺失"),
                                        (200, b" " * (4*1024*1024 + 1), "超过")]:
                with self.subTest(code=code), redirect_stderr(io.StringIO()) as err:
                    conn.reset_mock()
                    response.status = code
                    response.read.return_value = data
                    self.assertEqual(mr.main(self.argv), 1)
                    self.assertIn(message, err.getvalue())
                    self.assertNotIn("fake-test-value", err.getvalue())
                    conn.request.assert_called_once()
                    conn.close.assert_called_once()
            with patch("verify_mr.getpass.getpass", side_effect=getpass.GetPassWarning), \
                    redirect_stderr(io.StringIO()):
                conn.reset_mock()
                self.assertEqual(mr.main(self.argv), 1)
                conn.request.assert_not_called()
