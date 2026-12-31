import io
import json
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest.mock import patch

import verify_pr


class TestPRCI(unittest.TestCase):
    def setUp(self):
        sha = "a" * 40
        task = "12345678-1234-1234-1234-123456789ABC"
        self.argv = ["--upstream", "org/repo", "--fork", "owner/repo", "--author", "dev",
                     "--sha", sha, "--task", task, "--url", "https://github.com/org/repo/pull/7",
                     "--require-ci"]
        self.pr = dict(number=7, state="open", draft=False, body=task, user=dict(login="dev"),
                       base=dict(repo=dict(full_name="org/repo"), ref="main", sha="c" * 40),
                       head=dict(repo=dict(full_name="owner/repo", fork=True), sha=sha))
        self.check = dict(id=1, name="private-job", head_sha=sha, status="completed",
                          conclusion="success", completed_at="2026-12-30T12:00:00Z")
        self.status = dict(id=2, context="private-status", state="success", updated_at="2026-12-30T12:01:00Z")
        self.checks = dict(total_count=1, check_runs=[self.check])
        self.statuses = dict(total_count=1, statuses=[self.status], state="success", sha=sha)
        self.no_checks = dict(total_count=0, check_runs=[])
        self.no_status = dict(total_count=0, statuses=[], state="pending", sha=sha)

    def verify(self, *responses, reject=False):
        with patch("verify_pr.subprocess.check_output", side_effect=map(json.dumps, responses)) as gh, \
                redirect_stdout(io.StringIO()) as output:
            if reject:
                with self.assertRaises(verify_pr.Unverified) as issue:
                    verify_pr.main(self.argv)
                self.assertEqual(output.getvalue(), "")
                self.assertNotIn("private-", str(issue.exception))
            else:
                verify_pr.main(self.argv)
                self.assertIn("CI", output.getvalue())
                self.assertNotIn("private-", output.getvalue())
                self.assertEqual(gh.call_count, len(responses))
            paths = [call.args[0][-1] for call in gh.call_args_list]
            self.assertNotIn("private-", " ".join(paths))
            return paths

    def test_checks_or_status_alone_and_metadata_boundaries(self):
        pr = "repos/org/repo/pulls/7"
        root = "repos/org/repo/commits/" + "a" * 40
        expected = [root + "/check-runs?filter=latest&per_page=100&page=1",
                    root + "/status?per_page=100&page=1"]
        for pair in ([self.checks, self.no_status], [self.no_checks, self.statuses]):
            paths = self.verify(self.pr, *pair, *pair, self.pr)
            self.assertEqual(paths, [pr] + expected * 2 + [pr])
        self.verify(self.pr, self.no_checks, self.no_status, reject=True)

    def test_non_success_or_wrong_commit(self):
        for fields in (dict(conclusion="failure"), dict(conclusion="skipped"),
                       dict(status="in_progress"), dict(head_sha="b" * 40), dict(id=True)):
            with self.subTest(fields=fields):
                self.verify(self.pr, dict(self.checks, check_runs=[dict(self.check, **fields)]), reject=True)
        for fields in (dict(sha="b" * 40), dict(state="failure"),
                       dict(statuses=[dict(self.status, state="pending")]),
                       dict(total_count=2, statuses=[self.status, dict(self.status, id=3, context="PRIVATE-STATUS")])):
            with self.subTest(fields=fields):
                self.verify(self.pr, self.checks, dict(self.statuses, **fields), reject=True)

    def test_rerun_and_moved_base(self):
        first = [self.pr, self.checks, self.statuses]
        for fields in (dict(id=4), dict(name="different"), dict(completed_at="2026-12-30T13:00:00Z")):
            self.verify(*first, dict(self.checks, check_runs=[dict(self.check, **fields)]),
                        self.statuses, reject=True)
        for fields in (dict(id=5), dict(context="different"), dict(updated_at="2026-12-30T13:00:00Z")):
            self.verify(*first, self.checks, dict(self.statuses, statuses=[dict(self.status, **fields)]),
                        reject=True)
        moved = dict(self.pr, base=dict(self.pr["base"], sha="d" * 40))
        self.verify(*first, self.checks, self.statuses, moved, reject=True)

    def test_pagination_and_reordering(self):
        rows = [dict(self.check, id=i) for i in range(1, 102)]
        first = dict(total_count=101, check_runs=rows[:100])
        last = dict(total_count=101, check_runs=rows[100:])
        paths = self.verify(self.pr, first, last, self.statuses,
                            dict(first, check_runs=rows[1:]), dict(last, check_runs=rows[:1]),
                            self.statuses, self.pr)
        self.assertTrue(paths[2].endswith("&page=2"))
        self.assertEqual(paths[2], paths[5])
        for fields in (dict(total_count=102), dict(check_runs=[]), dict(check_runs=rows[:1])):
            self.verify(self.pr, first, dict(last, **fields), reject=True)

    def test_repeated_switch_does_not_call_gh(self):
        with patch("verify_pr.subprocess.check_output") as gh, redirect_stderr(io.StringIO()), \
                self.assertRaises(SystemExit):
            verify_pr.main(self.argv + ["--require-ci"])
        gh.assert_not_called()

    def test_required_check_matches_app_and_name_once_across_pages(self):
        self.argv.remove("--require-ci")
        self.argv += ["--require-check", "17", "private-job"]
        # The same name appears under a different app on the first page.
        rows = [dict(self.check, id=i, app={"id": 88}) for i in range(1, 101)]
        wanted = dict(self.check, id=101, app={"id": 17})
        first = dict(total_count=101, check_runs=rows)
        last = dict(total_count=101, check_runs=[wanted])
        self.verify(self.pr, first, last, self.no_status,
                    dict(first, check_runs=[wanted, *rows[1:]]), dict(last, check_runs=rows[:1]),
                    self.no_status, self.pr)
        duplicate = dict(wanted, id=1)
        self.verify(self.pr, dict(first, check_runs=[duplicate, *rows[1:]]), last, self.no_status, reject=True)

    def test_required_check_cannot_be_replaced_by_other_successes(self):
        self.argv += ["--require-check", "1", "private-job"]
        same_name = dict(self.statuses, statuses=[dict(self.status, context="private-job")])
        self.verify(self.pr, self.no_checks, same_name, reject=True)
        for fields in ({}, dict(app=None), dict(app={"id": 8}), dict(app={"id": True}),
                       dict(app={"id": "1"}), dict(app={"id": 0}), dict(app={"id": -1}),
                       dict(app={"id": 1}, name="private-JOB")):
            with self.subTest(fields=fields):
                checks = dict(self.checks, check_runs=[dict(self.check, **fields)])
                self.verify(self.pr, checks, same_name, reject=True)
        extra = dict(self.check, id=3, name="private-unrelated", conclusion="failure")
        checks = dict(total_count=2, check_runs=[dict(self.check, app={"id": 1}), extra])
        self.verify(self.pr, checks, reject=True)

    def test_required_status_enables_ci_and_compares_exact_context(self):
        self.argv.remove("--require-ci")
        self.argv += ["--require-status", "private-status"]
        self.verify(self.pr, self.no_checks, self.statuses, self.no_checks, self.statuses, self.pr)
        same_name = dict(self.checks, check_runs=[dict(self.check, name="private-status")])
        self.verify(self.pr, same_name, self.no_status, reject=True)
        other = dict(self.statuses, statuses=[dict(self.status, context="private-Status")])
        self.verify(self.pr, same_name, other, reject=True)

    def test_all_requirements_and_app_identity_on_second_read(self):
        self.argv += ["--require-check", "17", "private-job", "--require-check", "18", "private-job",
                      "--require-status", "private-status", "--require-status", "private-smoke test"]
        a, b = dict(self.check, app={"id": 17}), dict(self.check, id=3, app={"id": 18})
        checks = dict(total_count=2, check_runs=[a, b])
        statuses = dict(self.statuses, total_count=2, statuses=[
            self.status, dict(self.status, id=4, context="private-smoke test")])
        self.verify(self.pr, checks, statuses, checks, statuses, self.pr)
        self.verify(self.pr, checks, self.statuses, reject=True)
        self.verify(self.pr, dict(self.checks, check_runs=[a]), statuses, reject=True)
        # Both requirements still match after the swap, but each run changed issuer.
        swapped = dict(checks, check_runs=[dict(a, app=b["app"]), dict(b, app=a["app"])])
        self.verify(self.pr, checks, statuses, swapped, statuses, reject=True)

    def test_invalid_or_duplicate_requirements_fail_locally(self):
        check = ["--require-check", "17", "private-job"]
        status = ["--require-status", "private-context"]
        invalid = [["--require-check", value, "private-job"]
                   for value in ("0", "-1", "017", "１", "private-id", str(2**63))]
        for args in invalid + [check * 2, status * 2, status + ["--require-status", "private-CONTEXT"],
                               check[:2], [*check[:2], " "], [*check[:2], "private-job\n"],
                               ["--require-status", ""], ["--require-status", "private-\tcontext"]]:
            with self.subTest(args=args), patch("verify_pr.subprocess.check_output") as gh, \
                    redirect_stderr(io.StringIO()) as error, redirect_stdout(io.StringIO()) as output, \
                    self.assertRaises(SystemExit) as result:
                verify_pr.main(self.argv + args)
            gh.assert_not_called()
            self.assertEqual(result.exception.code, 2)
            self.assertEqual(output.getvalue(), "")
            self.assertNotIn("private-", error.getvalue())
