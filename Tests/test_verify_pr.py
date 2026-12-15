import copy
import unittest
from verify_pr import check_pr

class TestPR(unittest.TestCase):
    def test_delivery(self):
        args = ("org/repo", "owner/repo", "dev", "main", "a"*40, "12345678-1234-1234-1234-123456789ABC")
        pr = dict(state="open", draft=False, body="Resolves "+args[-1], user=dict(login="dev"),
                  base=dict(repo=dict(full_name="org/repo"), ref="main"),
                  head=dict(repo=dict(full_name="owner/repo",fork=True), sha="a"*40))
        check_pr(pr,*args)
        for key,value in [("head.sha","b"*40),("body","unrelated"),("head.repo.full_name","other/repo"),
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
