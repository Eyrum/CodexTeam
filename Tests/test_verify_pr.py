import copy
import io
import json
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
        argv = self.argv + ["--base", "main", "--base-sha", "c"*40]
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
            gh.assert_called_once_with(["gh", "api", "--hostname", "github.com", "repos/org/repo/pulls/7"], timeout=30)
            self.assertIn("PR 元数据匹配", output.getvalue())
            output.seek(0)
            output.truncate()
            gh.return_value = json.dumps(dict(self.pr, body=self.task + "_old"))
            with self.assertRaisesRegex(ValueError, "UUID"):
                main(self.argv + ["--base", "main", "--base-sha", "c"*40])
            self.assertEqual(output.getvalue(), "")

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
