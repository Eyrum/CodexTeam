import json
from pathlib import Path
import shutil
import sqlite3
import tempfile
import unittest
from contextlib import closing

from verify_upgrade import check_orders, check_saved_orders, database


class UpgradeChecks(unittest.TestCase):
    def test_sender_sync_cannot_hide_behind_correct_recipient(self):
        def call(side, name):
            self.assertEqual(name, "dev_list")
            return [dict(taskId="original", state="pending", sync="pending")]

        with self.assertRaisesRegex(ValueError, "a 端待同步"):
            check_orders(call, "original")

    def test_saved_orders(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            for side in ("a", "b"):
                path = database(root, side)
                path.parent.mkdir(parents=True)
                with closing(sqlite3.connect(path)) as db:
                    db.execute("CREATE TABLE development(s,i,j)")
                    db.execute("CREATE TABLE development_pending(s,i,r)")
                    for identifier, text in [("original", "升级前原单"), ("extra", "升级后新增")]:
                        job = dict(taskId=identifier, text=text, incoming=side == "b",
                                   state="pending", repository="fixture/demo")
                        db.execute("INSERT INTO development VALUES ('scope',?,?)", (identifier, json.dumps(job)))
                    if side == "b":
                        db.execute("INSERT INTO development_pending VALUES ('scope','original','revision')")
                    db.commit()

            def verify(root):
                check_saved_orders(root, "original", "revision", "extra")

            verify(root)
            for side, sql in [
                ("a", "INSERT INTO development_pending VALUES ('scope','original','revision')"),
                ("a", "UPDATE development SET j=replace(j,'false','true')"),
                ("a", "UPDATE development SET j=replace(j,'fixture/demo','other/repo') WHERE i='extra'"),
                ("b", "UPDATE development_pending SET s='other'"),
                ("b", "UPDATE development_pending SET r='stale'"),
                ("b", "UPDATE development_pending SET i='extra'"),
                ("b", "UPDATE development SET s='other' WHERE i='extra'"),
            ]:
                with self.subTest(side=side, sql=sql), tempfile.TemporaryDirectory() as copy:
                    damaged = Path(copy).resolve() / "damaged"
                    shutil.copytree(root, damaged)
                    with closing(sqlite3.connect(database(damaged, side))) as db:
                        db.execute(sql)
                        db.commit()
                    with self.assertRaisesRegex(ValueError, side + " 端"):
                        verify(damaged)
