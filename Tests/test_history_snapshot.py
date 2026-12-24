from contextlib import closing, redirect_stdout
import io
import json
from pathlib import Path
import sqlite3
import tempfile
import unittest

import history_snapshot as snapshot


class HistorySnapshotTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.source = self.root / "原库 ?#%.sqlite"
        self.copy = self.root / "备份"
        self.destination = self.root / "恢复"
        self.db = sqlite3.connect(self.source)
        self.addCleanup(self.db.close)
        self.db.execute("PRAGMA journal_mode=WAL")
        self.db.execute("PRAGMA wal_autocheckpoint=0")
        self.db.execute("PRAGMA user_version=1")
        for table, columns in snapshot.TABLES.items():
            self.db.execute(f"CREATE TABLE {table} ({','.join(columns)})")
        self.db.execute("INSERT INTO development VALUES('scope','task','private-payload')")
        self.db.execute("INSERT INTO development_pending VALUES('scope','task','revision')")
        self.db.execute("INSERT INTO e VALUES('scope','review','private-payload',1)")
        self.db.execute("INSERT INTO member_alias VALUES('device','private-alias')")
        self.db.commit()

    def test_cli_wal_and_old_copy_are_independent(self):
        out = io.StringIO()
        with redirect_stdout(out):
            snapshot.main(["create", str(self.source), str(self.copy)])
            self.db.execute("DELETE FROM development_pending")
            self.db.commit()
            snapshot.main(["verify", str(self.copy)])
            snapshot.main(["restore", str(self.copy), str(self.destination)])
        self.assertEqual(out.getvalue().count("PASS"), 3)
        self.assertEqual({p.name for p in self.copy.iterdir()}, {"snapshot.json", "events.sqlite"})
        self.assertEqual({p.name for p in self.destination.iterdir()}, {"events.sqlite"})
        manifest = (self.copy / "snapshot.json").read_text()
        for value in ("private-payload", "private-alias", str(self.source)):
            self.assertNotIn(value, manifest + out.getvalue())
        counts = json.loads(manifest)["counts"]
        self.assertEqual((counts["development"], counts["development_pending"], counts["unconfirmed"]), (1, 1, 1))
        with closing(sqlite3.connect(self.destination / "events.sqlite")) as db:
            self.assertEqual(db.execute("SELECT r FROM development_pending").fetchall(), [("revision",)])
            self.assertEqual(db.execute("SELECT name FROM member_alias").fetchall(), [("private-alias",)])
        self.assertEqual(self.db.execute("SELECT count(*) FROM development_pending").fetchone(), (0,))
        for path in (self.copy, self.destination, self.copy / "snapshot.json",
                     self.copy / "events.sqlite", self.destination / "events.sqlite"):
            self.assertEqual(path.stat().st_mode & 0o077, 0)

    def test_existing_directories_never_overwritten(self):
        saved = snapshot.backup(self.source, self.copy)
        with self.assertRaises(FileExistsError):
            snapshot.backup(self.source, self.copy)
        self.destination.mkdir()
        old = self.destination / "events.sqlite"
        old.write_bytes(b"existing")
        with self.assertRaises(FileExistsError):
            snapshot.restore(self.copy, self.destination)
        self.assertEqual(old.read_bytes(), b"existing")
        self.assertEqual(snapshot.verify(self.copy), saved)

    def test_missing_source_symlink_and_future_version(self):
        other = self.root / "missing"
        with self.assertRaises(ValueError):
            snapshot.backup(other, self.copy)
        self.assertFalse(other.exists())
        other.symlink_to(self.source)
        with self.assertRaises(ValueError):
            snapshot.backup(other, self.copy)
        self.db.execute("PRAGMA user_version=2")
        with self.assertRaisesRegex(ValueError, "版本"):
            snapshot.backup(self.source, self.copy)
        self.assertFalse(self.copy.exists())
        self.assertEqual(self.db.execute("PRAGMA user_version").fetchone(), (2,))

    def test_wrong_schema_and_orphan_revision(self):
        self.db.execute("UPDATE development_pending SET s='other'")
        self.db.commit()
        with self.assertRaisesRegex(ValueError, "缺少原单"):
            snapshot.backup(self.source, self.copy)
        self.assertFalse((self.copy / "snapshot.json").exists())
        self.db.execute("DROP TABLE dev_child")
        with self.assertRaisesRegex(ValueError, "表结构"):
            snapshot.backup(self.source, self.destination)

    def test_altered_manifest_database_and_sidecars_rejected(self):
        saved = snapshot.backup(self.source, self.copy)
        for suffix in ("-shm", "-wal", "-journal"):
            sidecar = self.copy / ("events.sqlite" + suffix)
            sidecar.touch()
            with self.assertRaisesRegex(ValueError, "日志"):
                snapshot.restore(self.copy, self.destination)
            sidecar.unlink()
        manifest = self.copy / "snapshot.json"
        manifest.write_text(json.dumps(dict(saved, counts={})))
        with self.assertRaisesRegex(ValueError, "清单"):
            snapshot.restore(self.copy, self.destination)
        manifest.write_text(json.dumps(saved))
        (self.copy / "events.sqlite").write_bytes(b"truncated")
        with self.assertRaisesRegex(ValueError, "SHA-256"):
            snapshot.restore(self.copy, self.destination)
        self.assertFalse(self.destination.exists())
