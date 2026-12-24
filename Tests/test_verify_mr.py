import copy
import getpass
import io
import json
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest.mock import patch

import verify_mr as mr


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
            self.assertEqual(calls, list(self.responses) + list(self.responses)[:4])
            for call in client.call_args_list:
                self.assertEqual(call.args, ("openapi-rdc.aliyuncs.com",))
            self.assertEqual(conn.close.call_count, 9)
            self.assertIn("源版本 3", out.getvalue())
            self.assertIn("2 项 CI", out.getvalue())
            self.assertNotIn("fake-test-value", out.getvalue())

    def test_merge_requirements_are_separate_from_ci(self):
        for fields, message in [
            (dict(), "尚未确认"),
            (dict(allRequirementsPass=False), "未满足"),
            (dict(allRequirementsPass=True, conflictCheckStatus="HAS_CONFLICT"), "存在合并冲突"),
            (dict(allRequirementsPass=True, conflictCheckStatus="NO_CONFLICT"), "卡点通过且无冲突"),
        ]:
            with self.subTest(fields=fields):
                self.record.update(fields)
                result, count = mr.verify(self.args, self.responses.__getitem__)
                self.assertEqual(count, 2)
                self.assertIn(message, result.merge_summary())

    def test_invalid_inputs_rejected_before_prompt(self):
        invalid = [("--url", self.url + suffix) for suffix in ("?key=value", "#diff", "/", "\n")]
        invalid += [("--url", self.url[:-2] + "012"), ("--url", self.url.replace("group", "other")),
                    ("--url", self.url.replace("com/", "com.invalid/")), ("--organization", "../bad"),
                    ("--source-branch", "../main"), ("--upstream", "demo/mobile"), ("--task", "bad"),
                    ("--sha", "a"*39), ("--author-id", ""), ("--target-id", "0")]
        with patch("verify_mr.getpass.getpass") as prompt, redirect_stderr(io.StringIO()):
            for key, value in invalid:
                with self.subTest(key=key, value=value):
                    self.assertEqual(mr.main(self.argv + [key, value]), 1)
            prompt.assert_not_called()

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
