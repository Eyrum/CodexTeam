import copy
import io
import json
import subprocess
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest.mock import patch
from verify_pr import check_pr, main

class TestPR(unittest.TestCase):
    def setUp(self):
        self.task = "12345678-1234-1234-1234-123456789ABC"
        self.args = ("org/repo", "owner/repo", "dev", "main", "a"*40, self.task)
        self.pr = dict(number=7, state="open", draft=False, body="Resolves "+self.task, user=dict(login="dev"),
                       base=dict(repo=dict(full_name="org/repo"), ref="main", sha="c"*40),
                       head=dict(repo=dict(full_name="owner/repo",fork=True), sha="a"*40))
        self.argv = ["--upstream", "org/repo", "--fork", "owner/repo", "--author", "dev",
                     "--sha", "a"*40, "--task", self.task, "--url", "https://github.com/org/repo/pull/7"]

    def test_expected_source_branch(self):
        branch = "feature/原单-42"
        self.pr["head"]["ref"] = branch
        check_pr(self.pr, *self.args, source_branch=branch)
        for actual in (None, branch.upper(), "refs/heads/" + branch, "private-value"):
            self.pr["head"]["ref"] = actual
            with self.subTest(actual=actual), self.assertRaisesRegex(ValueError, "来源分支") as error:
                check_pr(self.pr, *self.args, source_branch=branch)
            self.assertNotIn("private-value", str(error.exception))
        del self.pr["head"]["ref"]
        with self.assertRaisesRegex(ValueError, "来源分支"):
            check_pr(self.pr, *self.args, source_branch=branch)
        with patch("verify_pr.subprocess.check_output") as gh:
            for bad in ("", "two words", "private-value\n"):
                with self.assertRaisesRegex(ValueError, "来源分支"):
                    main(self.argv + ["--source-branch", bad])
            gh.assert_not_called()

    def test_standalone_task(self):
        task = self.task
        for body in [task, "Task\n" + task.lower() + "\n", "任务：(" + task + ")。",
                     "ticket-" + task + "-old\nTask `" + task + "`"]:
            check_pr(dict(self.pr, body=body), *self.args)
        for body in ["ticket-" + task + "-obsolete", task + "_old", "branch_" + task,
                     "Z" + task, task + "g", "0" + task, task + "0", task + "-fix", None]:
            with self.subTest(body=body), self.assertRaisesRegex(ValueError, "UUID"):
                check_pr(dict(self.pr, body=body), *self.args)

    def test_repeated_options_rejected_before_gh(self):
        argv = self.argv + ["--base", "main", "--base-sha", "c"*40, "--source-branch", "feature/ui"]
        repeated = [[key, value] for key, value in zip(argv[::2], argv[1::2])]
        repeated += [["--task=private-value"], ["--sha=" + "f"*40], ["--base", "dev"]]
        with patch("verify_pr.subprocess.check_output") as gh:
            for extra in repeated:
                with self.subTest(extra=extra), redirect_stderr(io.StringIO()) as err, self.assertRaises(SystemExit):
                    main(argv + extra)
                self.assertIn(extra[0].split("=")[0] + " 重复", err.getvalue())
                self.assertNotIn("private-value", err.getvalue())
                self.assertNotIn(self.task, err.getvalue())
            gh.assert_not_called()

    def test_invalid_task_rejected_before_gh(self):
        for task in [self.task.replace("-", ""), "{" + self.task + "}", self.task + "_old", self.task[:-1]]:
            argv = self.argv.copy()
            argv[argv.index("--task") + 1] = task
            with self.subTest(task=task), patch("verify_pr.subprocess.check_output") as gh:
                with self.assertRaisesRegex(ValueError, "UUID"):
                    main(argv)
                gh.assert_not_called()

    def test_cli_checks_body_without_sending_task(self):
        with patch("verify_pr.subprocess.check_output", return_value=json.dumps(self.pr)) as gh, \
                redirect_stdout(io.StringIO()) as output:
            main(self.argv)
            gh.assert_called_once_with(["gh", "api", "--hostname", "github.com", "repos/org/repo/pulls/7"], timeout=30, stderr=subprocess.DEVNULL)
            self.assertIn("PR 元数据匹配", output.getvalue())
            output.seek(0)
            output.truncate()
            gh.return_value = json.dumps(dict(self.pr, body=self.task + "_old"))
            with self.assertRaisesRegex(ValueError, "UUID"):
                main(self.argv + ["--base", "main", "--base-sha", "c"*40])
            self.assertEqual(output.getvalue(), "")

    def test_invalid_options_and_commits_never_reach_gh(self):
        with patch("verify_pr.subprocess.check_output") as gh:
            with redirect_stderr(io.StringIO()) as err, self.assertRaises(SystemExit):
                main(self.argv + ["--unknown=private-value"])
            self.assertNotIn("private-value", err.getvalue())
            invalid = self.argv.copy()
            invalid[invalid.index("--sha") + 1] = "a"*39
            for argv in [invalid, self.argv + ["--base-sha", "x"*40]]:
                with self.assertRaisesRegex(ValueError, "SHA"):
                    main(argv)
            gh.assert_not_called()

    def test_private_gh_failures(self):
        for failure, reason in [(FileNotFoundError("private-value"), "无法启动"),
                                (subprocess.TimeoutExpired(["gh", "private-value"], 30), "超时"),
                                (subprocess.CalledProcessError(1, ["gh", "private-value"]), "登录")]:
            with self.subTest(reason=reason), patch("verify_pr.subprocess.check_output", side_effect=failure) as gh, \
                    self.assertRaisesRegex(ValueError, reason) as caught:
                main(self.argv)
            self.assertNotIn("private-value", str(caught.exception))
            self.assertEqual(gh.call_args.kwargs["stderr"], subprocess.DEVNULL)

    def test_ambiguous_response_rejected(self):
        raw = json.dumps(self.pr).replace('"fork": true', '"fork": false, "fork": true')
        with patch("verify_pr.subprocess.check_output", return_value=raw), self.assertRaisesRegex(ValueError, "重复"):
            main(self.argv)
        for number in [True, 1.0]:
            with self.assertRaisesRegex(ValueError, "编号"):
                check_pr(dict(self.pr, number=number), *self.args, number=1)

    def test_delivery(self):
        args, pr = self.args, self.pr
        check_pr(pr,*args)
        check_pr(pr,*args,number=7,base_sha="C"*40)
        for params in [dict(number=8), dict(base_sha="c"*7), dict(base_sha="d"*40)]:
            with self.subTest(params=params), self.assertRaises(ValueError):
                check_pr(pr,*args,**params)
        for key,value in [("head.sha","b"*40),("body","unrelated"),("head.repo.full_name","other/repo"),
                          ("body","a"+args[-1]),("body",args[-1]+"0"),("draft",None),("head.repo",None),
                          ("head.repo.fork",False),("user.login","bot"),("base.ref","test"),
                          ("base.repo.full_name","unknown/repo"),("state","closed"),("draft",True)]:
            invalid=copy.deepcopy(pr)
            parts=key.split(".")
            field=invalid
            for part in parts[:-1]:
                field=field[part]
            field[parts[-1]]=value
            with self.subTest(key=key), self.assertRaises(ValueError):
                check_pr(invalid,*args)
