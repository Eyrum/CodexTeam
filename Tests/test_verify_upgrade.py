import json
from pathlib import Path
import shutil
import sqlite3
import tempfile
import unittest
from contextlib import closing

import history_snapshot as snapshot
from verify_upgrade import check_orders, check_rollback_cli, check_saved_orders, check_saved_review, database


ORIGINAL = "AAAAAAAA-1234-4321-8000-000000000001"
EXTRA = "AAAAAAAA-1234-4321-8000-000000000002"
REVISION = "BBBBBBBB-1234-4321-8000-000000000003"


class UpgradeChecks(unittest.TestCase):
    def test_rollback_cli_with_two_stopped_histories(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            before, after = root / "before", root / "after"
            before.mkdir()
            after.mkdir()
            digests, after_digests = {}, {}
            for side in ("a", "b"):
                source = root / f"{side}.sqlite"
                with closing(sqlite3.connect(source)) as db:
                    db.execute("PRAGMA user_version=1")
                    for name in snapshot.BUILD_15_TABLES:
                        db.execute(f"CREATE TABLE {name} ({','.join(snapshot.TABLES[name])})")
                    db.execute("INSERT INTO development VALUES('scope',?,?)",
                               (ORIGINAL, json.dumps(dict(taskId=ORIGINAL))))
                    if side == "a":
                        db.execute("INSERT INTO e VALUES('scope','review','review',1)")
                    else:
                        db.execute("INSERT INTO development_pending VALUES('scope',?,?)", (ORIGINAL, REVISION))
                    db.commit()
                    digests[side] = snapshot.backup(source, before / side)["sha256"]
                    db.execute("UPDATE e SET p=0")
                    db.execute("INSERT INTO development VALUES('scope',?,?)",
                               (EXTRA, json.dumps(dict(taskId=EXTRA))))
                    db.commit()
                    after_digests[side] = snapshot.backup(source, after / side)["sha256"]
            check_rollback_cli(root, before, after, digests, after_digests)

    def test_sender_sync_cannot_hide_behind_correct_recipient(self):
        def call(side, name):
            self.assertEqual(name, "dev_list")
            return [dict(taskId=ORIGINAL, state="pending", sync="pending", direction="outgoing",
                         repository="fixture/demo")]

        with self.assertRaisesRegex(ValueError, "a 端待同步"):
            check_orders(call, ORIGINAL)

    def test_saved_review_both_sides(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            raw = json.dumps(dict(id="review", kind="review", text="升级前评审"))
            for side in ("a", "b"):
                path = database(root, side)
                path.parent.mkdir(parents=True)
                with closing(sqlite3.connect(path)) as db:
                    db.execute("CREATE TABLE development(s,i)")
                    db.execute("CREATE TABLE e(s,i,j,p)")
                    db.execute("INSERT INTO development VALUES(?,?)", (side, ORIGINAL))
                    db.execute("INSERT INTO e VALUES(?,'review',?,?)", (side, raw, int(side == "a")))
                    db.commit()
            baseline = check_saved_review(root, "review", ORIGINAL, unconfirmed=True)
            with closing(sqlite3.connect(database(root, "a"))) as db:
                db.execute("UPDATE e SET p=0")
                db.commit()
            check_saved_review(root, "review", ORIGINAL, unconfirmed=False, baseline=baseline)
            for side in ("a", "b"):
                for sql in ("DELETE FROM e", "INSERT INTO e SELECT * FROM e", "UPDATE e SET p=1",
                            "UPDATE e SET j=replace(j,'review','other')", "UPDATE e SET s='other'",
                            "UPDATE e SET s='other'; UPDATE development SET s='other'"):
                    with self.subTest(side=side, sql=sql), tempfile.TemporaryDirectory() as copy:
                        damaged = Path(copy).resolve() / "damaged"
                        shutil.copytree(root, damaged)
                        with closing(sqlite3.connect(database(damaged, side))) as db:
                            db.executescript(sql)
                        with self.assertRaisesRegex(ValueError, side + " 端"):
                            check_saved_review(damaged, "review", ORIGINAL, unconfirmed=False, baseline=baseline)

    def test_pending_summary_checks_both_sides_and_both_orders(self):
        rows = {side: [dict(taskId=task, state="pending", repository="fixture/demo",
                            direction="outgoing" if side == "a" else "incoming")
                       for task in (ORIGINAL, EXTRA)] for side in ("a", "b")}
        rows["b"][0]["sync"] = "pending"

        def call(side, name):
            self.assertEqual(name, "dev_list")
            return rows[side]

        check_orders(call, ORIGINAL, EXTRA)
        with self.assertRaisesRegex(ValueError, "b 端 dev_list 补发"):
            check_orders(call, ORIGINAL, EXTRA, require_replay=True)
        rows["b"][0]["replaying"] = "true"
        check_orders(call, ORIGINAL, EXTRA, require_replay=True)
        for side in rows:
            for index, row in enumerate(rows[side]):
                for field in ("repository", "direction", "accepted", "closed", "cancelRequested", "execution", "replaying"):
                    with self.subTest(side=side, index=index, field=field):
                        rows[side][index] = dict(row, **{field: "private-value"})
                        with self.assertRaisesRegex(ValueError, side + " 端 dev_list") as caught:
                            check_orders(call, ORIGINAL, EXTRA)
                        self.assertNotIn("private", str(caught.exception))
                        rows[side][index] = row

    def test_saved_orders(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            for side in ("a", "b"):
                path = database(root, side)
                path.parent.mkdir(parents=True)
                with closing(sqlite3.connect(path)) as db:
                    db.execute("CREATE TABLE development(s,i,j)")
                    db.execute("CREATE TABLE development_pending(s,i,r)")
                    for identifier, text in [(ORIGINAL, "升级前原单"), (EXTRA, "升级后新增")]:
                        job = dict(taskId=identifier, text=text, incoming=side == "b",
                                   state="pending", repository="fixture/demo")
                        db.execute("INSERT INTO development VALUES ('scope',?,?)", (identifier, json.dumps(job)))
                    if side == "b":
                        db.execute("INSERT INTO development_pending VALUES ('scope',?,?)", (ORIGINAL, REVISION))
                    db.commit()

            def verify(root):
                check_saved_orders(root, ORIGINAL, REVISION, EXTRA)

            verify(root)
            for side, sql, parameters in [
                ("a", "INSERT INTO development_pending VALUES ('scope',?,?)", (ORIGINAL, REVISION)),
                ("a", "UPDATE development SET j=replace(j,'false','true')", ()),
                ("a", "UPDATE development SET j=replace(j,'fixture/demo','other/repo') WHERE i=?", (EXTRA,)),
                ("a", "UPDATE development SET j=json_set(j,'$.cancelRequest','private') WHERE i=?", (ORIGINAL,)),
                ("b", "UPDATE development SET j=json_set(j,'$.accepted',json('true')) WHERE i=?", (EXTRA,)),
                ("b", "UPDATE development SET j=json_set(j,'$.closed',0) WHERE i=?", (ORIGINAL,)),
                ("b", "UPDATE development_pending SET s='other'", ()),
                ("b", "UPDATE development_pending SET r=?", ("BBBBBBBB-1234-4321-8000-000000000004",)),
                ("b", "UPDATE development_pending SET i=?", (EXTRA,)),
                ("b", "UPDATE development SET s='other' WHERE i=?", (EXTRA,)),
            ]:
                with self.subTest(side=side, sql=sql), tempfile.TemporaryDirectory() as copy:
                    damaged = Path(copy).resolve() / "damaged"
                    shutil.copytree(root, damaged)
                    with closing(sqlite3.connect(database(damaged, side))) as db:
                        db.execute(sql, parameters)
                        db.commit()
                    with self.assertRaisesRegex(ValueError, side + " 端"):
                        verify(damaged)
