import copy
import unittest
from verify_pr import check_pr

class TestPR(unittest.TestCase):
    def test_delivery(self):
        args = ("org/repo", "owner/repo", "dev", "main", "a"*40, "12345678-1234-1234-1234-123456789ABC")
        pr = dict(number=7, state="open", draft=False, body="Resolves "+args[-1], user=dict(login="dev"),
                  base=dict(repo=dict(full_name="org/repo"), ref="main", sha="c"*40),
                  head=dict(repo=dict(full_name="owner/repo",fork=True), sha="a"*40))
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
