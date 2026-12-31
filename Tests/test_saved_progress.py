from contextlib import closing
import json
from pathlib import Path
import sqlite3
import tempfile
import unittest

from Tests.progress_interop import check_saved, wait_saved


class SavedProgressTests(unittest.TestCase):
    def test_stopped_copy_cannot_be_repaired_by_a_status_query(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory).resolve() / "private.sqlite"
            progress = dict(seq=1, phase="testing", message="private", updatedAt=1)
            job = dict(taskId="private-task", incoming=True, progress=progress, state="submitted")

            def verify():
                check_saved(path, "b", job["taskId"], progress, submitted=True)

            with closing(sqlite3.connect(path)) as db:
                db.execute("CREATE TABLE development(i,j)")

                def insert(value):
                    db.execute("INSERT INTO development VALUES(?,?)", (job["taskId"], json.dumps(value)))
                    db.commit()

                with self.assertRaisesRegex(RuntimeError, "缺失"):
                    verify()
                insert(job)
                verify()
                with self.assertRaisesRegex(RuntimeError, "进度"):
                    check_saved(path, "b", job["taskId"], None)
                insert(job)
                with self.assertRaisesRegex(RuntimeError, "重复"):
                    verify()
                for change in (dict(taskId="other"), dict(incoming=False), dict(progress=None),
                               dict(state="claimed"), dict(progress=dict(progress, seq=True)),
                               dict(progress=dict(progress, message="changed"))):
                    db.execute("DELETE FROM development")
                    insert(dict(job, **change))
                    with self.subTest(change=change), self.assertRaises(RuntimeError) as caught:
                        verify()
                    self.assertNotIn("private", str(caught.exception))

    def test_delivery_push_requires_persisted_submitted_state_and_progress(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory).resolve() / "private.sqlite"
            progress = dict(seq=2, phase="publishing", message="private", updatedAt=2)
            job = dict(taskId="private-task", incoming=False, progress=progress, state="claimed")
            with closing(sqlite3.connect(path)) as db:
                db.execute("CREATE TABLE development(i,j)")
                db.execute("INSERT INTO development VALUES(?,?)", (job["taskId"], json.dumps(job)))
                db.commit()
                with self.assertRaisesRegex(RuntimeError, "交付状态未保存"):
                    wait_saved(path, "a", job["taskId"], progress, submitted=True, timeout=0)
                db.execute("UPDATE development SET j=?", (json.dumps(dict(job, state="submitted")),))
                db.commit()
            wait_saved(path, "a", job["taskId"], progress, submitted=True, timeout=0)
