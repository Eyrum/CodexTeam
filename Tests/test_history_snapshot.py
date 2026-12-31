from concurrent.futures import ThreadPoolExecutor
from contextlib import closing, redirect_stderr, redirect_stdout
import base64
import errno
import fcntl
import io
import json
import os
from pathlib import Path
import shutil
import sqlite3
import tempfile
from threading import Barrier
import unittest
from unittest.mock import Mock, patch
import unicodedata

import history_snapshot as snapshot


TASK = "AAAAAAAA-1234-4321-8000-000000000001"
REVISION = "BBBBBBBB-1234-4321-8000-000000000002"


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
        self.db.execute("INSERT INTO development VALUES('scope',?,?)",
                        (TASK, json.dumps(dict(taskId=TASK, text="private-payload"))))
        self.db.execute("INSERT INTO development_pending VALUES('scope',?,?)", (TASK, REVISION))
        self.db.execute("INSERT INTO e VALUES('scope','review','private-payload',1)")
        self.db.execute("INSERT INTO member_alias VALUES('device','private-alias')")
        self.db.commit()

    def test_duplicate_sync_keys_are_scoped_and_rejected(self):
        self.db.execute("CREATE TABLE development_inbound_conflict(s,i)")
        self.db.execute("INSERT INTO development_inbound_conflict VALUES('scope',?)", (TASK,))
        for table in ("development", "development_pending", snapshot.INBOUND):
            self.db.execute(f"INSERT INTO {table} SELECT * FROM {table}")
            self.db.execute(f"UPDATE {table} SET s='Scope' WHERE rowid=2")
        self.db.commit()
        snapshot.backup(self.source, self.copy)
        snapshot.verify(self.copy)
        for table in ("development", "development_pending", snapshot.INBOUND):
            with self.subTest(table=table):
                self.db.execute(f"INSERT INTO {table} SELECT * FROM {table} WHERE s='scope'")
                if table == "development_pending":
                    self.db.execute("UPDATE development_pending SET r=? WHERE rowid=3", (TASK,))
                self.db.commit()
                target = self.root / table
                with self.assertRaisesRegex(ValueError, "同一分区.*重复") as error:
                    snapshot.backup(self.source, target)
                self.assertNotIn(TASK, str(error.exception))
                self.assertFalse(target.exists())
                self.db.execute(f"DELETE FROM {table} WHERE rowid=3")
                self.db.commit()

    def test_event_receipt_storage(self):
        for column, value in (("p", None), ("p", 2), ("p", -1), ("p", "1"), ("p", 0.0),
                              ("s", None), ("s", "a\0b"), ("i", ""), ("i", "a\0b"),
                              ("j", b"private"), ("j", "")):
            with self.subTest(column=column, value=value):
                self.db.execute(f"UPDATE e SET {column}=?", (value,))
                self.db.commit()
                with self.assertRaisesRegex(ValueError, "共享事件") as error:
                    snapshot.backup(self.source, self.copy)
                self.assertNotIn("private", str(error.exception))
                self.assertFalse(self.copy.exists())
                self.db.execute("UPDATE e SET s='scope',i='review',j='private',p=1")

    def test_receipt_identity_includes_scope(self):
        self.db.execute("INSERT INTO e VALUES('other','review','private',0)")
        self.db.commit()
        result = snapshot.backup(self.source, self.copy)
        self.assertEqual(result["counts"]["unconfirmed"], 1)
        self.assertEqual(snapshot.restore(self.copy, self.destination), result)
        self.db.execute("INSERT INTO e VALUES('scope','review','private',0)")
        self.db.commit()
        with self.assertRaisesRegex(ValueError, "共享事件编号重复"):
            snapshot.backup(self.source, self.root / "duplicate")

    def test_remembered_topic_restore(self):
        device = base64.b64encode(bytes(32)).decode()
        raw = json.dumps(dict(projectId="𠀀²Ⅲ._-", conversationId="A" * 64))
        self.db.execute("INSERT INTO remembered_topic VALUES(?,?)", (device, raw))
        self.db.commit()
        snapshot.backup(self.source, self.copy)
        snapshot.restore(self.copy, self.destination)
        with closing(sqlite3.connect(self.destination / snapshot.DATABASE)) as db:
            self.assertEqual(db.execute("SELECT * FROM remembered_topic").fetchall(), [(device, raw)])

    def test_remembered_topic_restore_normalized_expansions(self):
        device = base64.b64encode(bytes(32)).decode()
        # The Swift initializer accepts U+0958 as a letter, then saves its
        # NFC representation, including U+093C and extra stored scalars.
        saved_name = unicodedata.normalize("NFC", "\u0958" * 64)
        self.assertEqual(saved_name, "\u0915\u093c" * 64)
        raw = json.dumps(dict(projectId=saved_name, conversationId="x\u093c"))
        self.db.execute("INSERT INTO remembered_topic VALUES(?,?)", (device, raw))
        self.db.commit()
        saved = snapshot.backup(self.source, self.copy)
        self.assertEqual(snapshot.verify(self.copy), saved)
        self.assertEqual(snapshot.restore(self.copy, self.destination), saved)
        with closing(sqlite3.connect(self.destination / snapshot.DATABASE)) as db:
            self.assertEqual(db.execute("SELECT * FROM remembered_topic").fetchall(), [(device, raw)])

    def test_legacy_combining_names_count_characters(self):
        device = base64.b64encode(bytes(32)).decode()
        for index, name in enumerate(("x\u093c" * 64, "x\u0903", "x\u20dd", "x\u200d", "x" + "\u093c"*64)):
            with self.subTest(index=index):
                self.db.execute("DELETE FROM remembered_topic")
                raw = json.dumps(dict(projectId=name, conversationId="restore"))
                self.db.execute("INSERT INTO remembered_topic VALUES(?,?)", (device, raw))
                self.db.commit()
                copy = self.root / str(index)
                saved = snapshot.backup(self.source, copy)
                self.assertEqual(snapshot.restore(copy, self.root / ("restore-" + str(index))), saved)

    def test_duplicate_device_and_damaged_saved_topic(self):
        device = base64.b64encode(bytes(32)).decode()
        raw = json.dumps(dict(projectId="private", conversationId="inbox-72"))
        self.db.execute("INSERT INTO remembered_topic VALUES(?,?)", (device, raw))
        self.db.commit()
        snapshot.backup(self.source, self.copy)
        data = self.copy / snapshot.DATABASE
        with closing(sqlite3.connect(data)) as db:
            db.execute("UPDATE remembered_topic SET j='{}'")
            db.commit()
        manifest = self.copy / snapshot.MANIFEST
        metadata = json.loads(manifest.read_text())
        metadata["sha256"] = snapshot.digest(data)
        manifest.write_text(json.dumps(metadata))
        with self.assertRaisesRegex(ValueError, "记忆主题"):
            snapshot.restore(self.copy, self.destination)
        self.assertFalse(self.destination.exists())
        self.db.execute("INSERT INTO remembered_topic VALUES(?,?)", (device, raw))
        self.db.commit()
        with self.assertRaisesRegex(ValueError, "记忆主题"):
            snapshot.backup(self.source, self.root / "duplicate")

    def test_remembered_topic_rejects_invalid_or_ambiguous_bindings(self):
        device = base64.b64encode(bytes(32)).decode()
        valid = json.dumps(dict(projectId="private", conversationId="inbox-72"))
        cases = [("private", valid), (device, "private"), (device, "{}"),
                 (device, '{"projectId":"private","projectId":"x","conversationId":"y"}')]
        cases.extend((device, json.dumps(dict(projectId="private", conversationId=value)))
                     for value in ("", "-x", "a/b", "x"*65, "x\u093c"*65, "a\n", "a-\u093c", "\u093c",
                                   "\u0915\u093c" * 65, 1, None))
        for key, raw in cases:
            with self.subTest(raw=raw):
                self.db.execute("DELETE FROM remembered_topic")
                self.db.execute("INSERT INTO remembered_topic VALUES(?,?)", (key, raw))
                self.db.commit()
                with self.assertRaisesRegex(ValueError, "记忆主题") as error:
                    snapshot.backup(self.source, self.copy)
                self.assertNotIn("private", str(error.exception))
                self.assertFalse(self.copy.exists())

    def inbox_store(self):
        source = self.root / "private-box" / "History" / snapshot.DATABASE
        source.parent.mkdir(parents=True)
        with closing(sqlite3.connect(source)) as db:
            self.db.backup(db)
        return source

    def test_expected_digest_selects_the_original_backup(self):
        before = snapshot.backup(self.source, self.copy)
        self.db.execute("INSERT INTO e VALUES('scope','next','private-update',1)")
        self.db.commit()
        other = self.root / "after"
        after = snapshot.backup(self.source, other)
        self.assertNotEqual(before["sha256"], after["sha256"])
        self.assertEqual(snapshot.verify(other), after)
        for command in (["verify", str(other)], ["restore", str(other), str(self.destination)]):
            with patch.object(snapshot, "new_directory") as stage, patch.object(snapshot, "describe") as inspect:
                with self.assertRaisesRegex(SystemExit, "另存的 SHA-256 不一致") as error:
                    snapshot.main(command + ["--expect-sha256", before["sha256"]])
                inspect.assert_not_called()
                stage.assert_not_called()
                for private in (str(other), before["sha256"], after["sha256"]):
                    self.assertNotIn(private, str(error.exception))
        self.assertFalse(self.destination.exists())
        with redirect_stdout(io.StringIO()) as output:
            snapshot.main(["verify", str(self.copy), "--expect-sha256", before["sha256"].upper()])
            snapshot.main(["restore", str(self.copy), str(self.destination), "--expect-sha256", before["sha256"]])
        self.assertIn("PASS verify", output.getvalue())
        self.assertIn("PASS restore", output.getvalue())
        self.assertEqual(snapshot.describe(self.destination / snapshot.DATABASE), before)

    def test_duplicate_digest_never_overrides_first_selection(self):
        saved = snapshot.backup(self.source, self.copy)["sha256"]
        for command in (["verify", str(self.copy)], ["restore", str(self.copy), str(self.destination)]):
            for first in (saved, "0" * 64):
                args = command + ["--expect-sha256", first, "--expect-sha256=" + saved]
                with patch.object(snapshot, "verify") as verify, redirect_stderr(io.StringIO()) as err:
                    with self.assertRaises(SystemExit) as failure:
                        snapshot.main(args)
                    self.assertEqual(failure.exception.code, 2)
                    verify.assert_not_called()
                    self.assertIn("只能指定一次", err.getvalue())
                    for private in (saved, first, str(self.copy)):
                        self.assertNotIn(private, err.getvalue())
        self.assertFalse(self.destination.exists())

    def test_invalid_expected_digest_stops_before_reading_backup(self):
        for value in ("", "f" * 63, "0" * 65, "g" * 64, "0" * 64 + "\n"):
            with self.subTest(value=value), self.assertRaisesRegex(SystemExit, "64 位十六进制"):
                snapshot.main(["restore", str(self.copy), str(self.destination), "--expect-sha256", value])
            self.assertFalse(self.destination.exists())

    def test_busy_inbox_and_aliases_refused_before_open(self):
        source = self.inbox_store()
        box = source.parent.parent
        alias = self.root / "alias"
        alias.symlink_to(box, target_is_directory=True)
        history = self.root / "alias-history"
        history.symlink_to(source.parent, target_is_directory=True)
        fd = os.open(box, os.O_RDONLY | os.O_DIRECTORY)
        self.addCleanup(os.close, fd)
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        with patch.object(sqlite3, "connect") as connect:
            for path in (source, alias / "History" / snapshot.DATABASE, history / snapshot.DATABASE):
                with self.assertRaisesRegex(SystemExit, "收件箱正在使用") as failed:
                    snapshot.main(["create", str(path), str(self.copy)])
                self.assertNotIn(box.name, str(failed.exception))
                self.assertFalse(self.copy.exists())
            connect.assert_not_called()
        saved = snapshot.backup(self.source, self.copy)
        self.assertEqual(snapshot.verify(self.copy), saved)
        self.assertEqual(snapshot.restore(self.copy, self.destination), saved)

    def test_backup_locks_through_verification_then_releases_on_error_and_success(self):
        source = self.inbox_store()

        def fail_verification(directory):
            self.assertTrue((directory / snapshot.MANIFEST).is_file())
            with self.assertRaisesRegex(ValueError, "收件箱正在使用"):
                snapshot.backup(source, self.root / "competing")
            raise ValueError("模拟校验失败")

        with patch.object(snapshot, "verify", fail_verification):
            with self.assertRaisesRegex(ValueError, "模拟校验失败"):
                snapshot.backup(source, self.root / "failed")
        self.assertFalse((self.root / "competing").exists())
        self.assertFalse((self.root / "failed").exists())
        saved = snapshot.backup(source, self.copy)
        self.assertEqual(snapshot.backup(source, self.root / "retry"), saved)

    def test_inbox_replaced_during_backup(self):
        source = self.inbox_store()
        box = source.parent.parent
        with self.assertRaisesRegex(ValueError, "收件箱路径已改变"):
            with snapshot.exclusive_source(source):
                box.rename(self.root / "moved")
                self.inbox_store()
        snapshot.backup(source, self.copy)

    def test_source_replaced_after_verification_prevents_publication(self):
        source = self.inbox_store()
        verify = snapshot.verify
        moved = self.root / "moved"

        def replace_after_verify(directory):
            metadata = verify(directory)
            source.parent.parent.rename(moved)
            self.inbox_store()
            return metadata

        with patch.object(snapshot, "verify", replace_after_verify):
            with self.assertRaisesRegex(ValueError, "收件箱路径已改变"):
                snapshot.backup(source, self.copy)
        self.assertFalse(self.copy.exists())
        self.assertFalse(list(self.root.glob(".history-*")))
        self.assertTrue((moved / "History" / snapshot.DATABASE).is_file())
        self.assertTrue(source.is_file())
        snapshot.backup(source, self.copy)

    def test_source_replaced_at_final_rename_prevents_publication(self):
        source = self.inbox_store()
        publish = snapshot.publish_exclusive
        moved = source.with_name("original.sqlite")

        def replace_at_publish(fd, staged, name, **options):
            if name == self.copy.name:
                source.rename(moved)
                shutil.copyfile(moved, source)
            publish(fd, staged, name, **options)

        with patch.object(snapshot, "publish_exclusive", replace_at_publish):
            with self.assertRaisesRegex(ValueError, "收件箱路径已改变"):
                snapshot.backup(source, self.copy)
        self.assertFalse(self.copy.exists())
        self.assertFalse(list(self.root.glob(".history-*")))
        self.assertTrue(moved.is_file())
        self.assertTrue(source.is_file())

    def test_backup_detects_destination_alias_changes_at_publication(self):
        publish = snapshot.publish_exclusive
        for after_rename in (False, True):
            with self.subTest(after_rename=after_rename):
                root = self.root / str(after_rename)
                original, replacement, alias = (root / name for name in ("original", "replacement", "alias"))
                original.mkdir(parents=True)
                replacement.mkdir()
                alias.symlink_to(original, target_is_directory=True)
                destination = alias / "backup"

                def switch_alias():
                    alias.unlink()
                    alias.symlink_to(replacement, target_is_directory=True)

                def publish_with_switch(fd, staged, name, **options):
                    if name == destination.name and not after_rename:
                        switch_alias()
                    publish(fd, staged, name, **options)
                    if name == destination.name and after_rename:
                        switch_alias()

                with patch.object(snapshot, "publish_exclusive", publish_with_switch):
                    with self.assertRaisesRegex(ValueError, "目标目录路径已改变"):
                        snapshot.backup(self.source, destination)
                self.assertFalse(destination.exists())
                self.assertFalse(list(original.glob(".history-*")))
                old_target = original / destination.name
                if after_rename:
                    snapshot.verify(old_target)
                else:
                    self.assertFalse(old_target.exists())

    def test_detached_source_alias_changed_before_publish(self):
        alias = self.root / "selected"
        original = self.root / "original"
        original.mkdir()
        alias.symlink_to(original, target_is_directory=True)
        source = alias / snapshot.DATABASE
        with closing(sqlite3.connect(source)) as db:
            self.db.backup(db)
            db.execute("PRAGMA journal_mode=DELETE").fetchone()
        other = self.root / "other"
        other.mkdir()
        shutil.copyfile(source, other / snapshot.DATABASE)
        verify = snapshot.verify

        def switch_alias(directory):
            metadata = verify(directory)
            alias.unlink()
            alias.symlink_to(other, target_is_directory=True)
            return metadata

        with patch.object(snapshot, "verify", switch_alias):
            with self.assertRaisesRegex(ValueError, "路径已改变"):
                snapshot.backup(source, self.copy)
        self.assertFalse(self.copy.exists())
        self.assertFalse(list(self.root.glob(".history-*")))

    def test_closed_wal_reader_requires_stable_file_without_sidecars(self):
        source = self.inbox_store()
        # Reproduce the system SQLite failure on either Python version.
        original = sqlite3.connect
        copyfile = shutil.copyfile
        reader = Mock()
        reader.execute.side_effect = sqlite3.OperationalError("unable to open database file")

        def connect(path, **kwargs):
            if path == source.resolve().as_uri() + "?mode=ro":
                return reader
            return original(path, **kwargs)

        def change_during_copy(src, dest):
            copyfile(src, dest)
            if suffix:
                Path(str(src) + suffix).touch()
            else:
                with src.open("ab") as stream:
                    stream.write(b"changed")

        with patch.object(sqlite3, "connect", connect):
            saved = snapshot.backup(source, self.copy)
            self.assertEqual(saved["counts"]["development_pending"], 1)
            for suffix in ("-wal", "-shm", "-journal", ""):
                with self.subTest(suffix=suffix), patch.object(shutil, "copyfile", change_during_copy):
                    with self.assertRaisesRegex(ValueError, "日志" if suffix else "发生变化"):
                        snapshot.backup(source, self.destination)
                    self.assertFalse(self.destination.exists())
                    if suffix:
                        Path(str(source) + suffix).unlink()

    def test_redirected_history_rejected(self):
        source = self.inbox_store()
        target = self.root / "redirected"
        source.parent.rename(target)
        source.parent.symlink_to(target, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, "History"):
            snapshot.backup(source, self.copy)
        self.assertFalse(self.copy.exists())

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
        self.assertNotIn(snapshot.INBOUND, counts)
        self.assertIn("接收冲突 旧库未记录", out.getvalue())
        self.assertEqual((counts["development"], counts["development_pending"], counts["unconfirmed"]), (1, 1, 1))
        with closing(sqlite3.connect(self.destination / "events.sqlite")) as db:
            self.assertEqual(db.execute("SELECT r FROM development_pending").fetchall(), [(REVISION,)])
            self.assertEqual(db.execute("SELECT name FROM member_alias").fetchall(), [("private-alias",)])
        self.assertEqual(self.db.execute("SELECT count(*) FROM development_pending").fetchone(), (0,))
        for path in (self.copy, self.destination, self.copy / "snapshot.json",
                     self.copy / "events.sqlite", self.destination / "events.sqlite"):
            self.assertEqual(path.stat().st_mode & 0o077, 0)

    def test_inbound_conflict_without_outbox(self):
        self.db.execute("DELETE FROM development_pending")
        self.db.execute("CREATE TABLE development_inbound_conflict(s,i,PRIMARY KEY(s,i))")
        self.db.execute("INSERT INTO development_inbound_conflict VALUES('scope',?)", (TASK,))
        self.db.commit()
        saved = snapshot.backup(self.source, self.copy)
        self.assertEqual(saved["counts"][snapshot.INBOUND], 1)
        self.assertEqual(saved["counts"]["development_pending"], 0)
        self.assertEqual(snapshot.restore(self.copy, self.destination), saved)
        with closing(sqlite3.connect(self.destination / snapshot.DATABASE)) as db:
            self.assertEqual(db.execute("SELECT * FROM development_inbound_conflict").fetchall(), [("scope", TASK)])
        self.db.execute("UPDATE development_inbound_conflict SET s='other'")
        self.db.commit()
        with self.assertRaisesRegex(ValueError, "接收冲突记录缺少原单"):
            snapshot.backup(self.source, self.root / "orphan")
        self.db.execute("ALTER TABLE development_inbound_conflict ADD COLUMN invalid")
        with self.assertRaisesRegex(ValueError, "表结构"):
            snapshot.backup(self.source, self.root / "invalid")

    def test_inbound_id_must_be_canonical_even_when_the_original_matches(self):
        self.db.execute("DELETE FROM development_pending")
        self.db.execute("CREATE TABLE development_inbound_conflict(s,i,PRIMARY KEY(s,i))")
        self.db.execute("INSERT INTO development_inbound_conflict VALUES('scope',?)", (TASK,))
        self.db.commit()
        saved = snapshot.backup(self.source, self.copy)
        sealed = self.copy / snapshot.DATABASE
        with closing(sqlite3.connect(sealed)) as copy:
            for db in (self.db, copy):
                db.execute("UPDATE development SET i=?,j=?", (TASK.lower(), json.dumps(dict(taskId=TASK.lower()))))
                db.execute("UPDATE development_inbound_conflict SET i=?", (TASK.lower(),))
                db.commit()
        (self.copy / "snapshot.json").write_text(json.dumps(dict(saved, sha256=snapshot.digest(sealed))))
        target = self.root / "bad-marker"
        with self.assertRaisesRegex(ValueError, "接收冲突.*编号格式无效"):
            snapshot.backup(self.source, target)
        with self.assertRaisesRegex(ValueError, "接收冲突.*编号格式无效"):
            snapshot.restore(self.copy, self.destination)
        self.assertFalse(target.exists())
        self.assertFalse(self.destination.exists())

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

    def test_backup_preserves_competing_database_and_does_not_add_manifest(self):
        target = self.copy / snapshot.DATABASE
        describe = snapshot.describe

        def insert_target(path):
            result = describe(path)
            if not target.exists():
                self.copy.mkdir(exist_ok=True)
                target.write_bytes(b"competing database")
            return result

        with patch.object(snapshot, "describe", insert_target):
            with self.assertRaises(FileExistsError):
                snapshot.backup(self.source, self.copy)
        self.assertEqual(target.read_bytes(), b"competing database")
        self.assertEqual(list(self.copy.iterdir()), [target])
        self.assertFalse(list(self.root.glob(".history-*")))

    def test_restore_preserves_target_created_after_verification(self):
        snapshot.backup(self.source, self.copy)
        publish = snapshot.publish_exclusive
        marker = b"other writer"
        for kind in ("database", "empty", "file", "symlink"):
            with self.subTest(kind=kind):
                target = self.root / kind

                def insert_target(fd, staged, name):
                    self.assertFalse(target.exists())
                    if kind == "symlink":
                        target.symlink_to(self.root / "missing")
                    elif kind == "file":
                        target.write_bytes(marker)
                    else:
                        target.mkdir()
                        if kind == "database":
                            (target / snapshot.DATABASE).write_bytes(marker)
                    before = target.lstat()
                    try:
                        publish(fd, staged, name)
                    finally:
                        self.assertTrue(os.path.samestat(before, target.lstat()))

                with patch.object(snapshot, "publish_exclusive", insert_target):
                    with self.assertRaises(FileExistsError):
                        snapshot.restore(self.copy, target)
                if kind == "database":
                    self.assertEqual((target / snapshot.DATABASE).read_bytes(), marker)
                elif kind == "empty":
                    self.assertEqual(list(target.iterdir()), [])
                elif kind == "file":
                    self.assertEqual(target.read_bytes(), marker)
                else:
                    self.assertTrue(target.is_symlink())
                self.assertFalse(list(self.root.glob(".history-*")))

    def test_two_verified_restores_publish_only_one_complete_copy(self):
        first = snapshot.backup(self.source, self.copy)
        self.db.execute("DELETE FROM development_pending")
        self.db.commit()
        other = self.root / "other"
        second = snapshot.backup(self.source, other)
        self.assertNotEqual(first, second)
        ready = Barrier(2, timeout=10)
        publish = snapshot.publish_exclusive

        def race(fd, staged, name):
            ready.wait()
            publish(fd, staged, name)

        def restore_once(source):
            try:
                return snapshot.restore(source, self.destination)
            except FileExistsError:
                return None

        with patch.object(snapshot, "publish_exclusive", race), ThreadPoolExecutor(max_workers=2) as pool:
            results = list(pool.map(restore_once, (self.copy, other)))
        self.assertIn(results, ([first, None], [None, second]))
        self.assertEqual(snapshot.describe(self.destination / snapshot.DATABASE), results[0] or results[1])
        self.assertFalse(list(self.root.glob(".history-*")))

    def test_restore_lock_alias_and_unsupported_volume(self):
        saved = snapshot.backup(self.source, self.copy)
        box = self.root / "box"
        box.mkdir()
        alias = self.root / "box-alias"
        alias.symlink_to(box, target_is_directory=True)
        target = alias / "History"
        with snapshot.open_directory(box, lock=True):
            with self.assertRaisesRegex(ValueError, "收件箱正在使用"):
                snapshot.restore(self.copy, target)
            self.assertEqual(list(box.iterdir()), [])
            self.assertEqual(snapshot.restore(self.copy, self.destination), saved)
        with patch.object(snapshot.ctypes, "CDLL") as lib, patch.object(snapshot.ctypes, "get_errno", return_value=errno.ENOTSUP):
            lib.return_value.renameatx_np.return_value = -1
            with self.assertRaisesRegex(ValueError, "不支持排他重命名"):
                snapshot.restore(self.copy, target)
        self.assertEqual(list(box.iterdir()), [])
        self.assertEqual(snapshot.restore(self.copy, target), saved)
        self.assertEqual(snapshot.describe(target / snapshot.DATABASE), saved)

    def test_restore_rejects_extra_staged_log_and_releases_lock(self):
        saved = snapshot.backup(self.source, self.copy)
        target = self.root / "History"
        copyfile = shutil.copyfile

        def add_log(source, dest):
            copyfile(source, dest)
            Path(str(dest) + "-wal").touch()

        with patch.object(shutil, "copyfile", add_log):
            with self.assertRaisesRegex(ValueError, "恢复检查失败"):
                snapshot.restore(self.copy, target)
        self.assertFalse(target.exists())
        self.assertFalse(list(self.root.glob(".history-*")))
        self.assertEqual(snapshot.restore(self.copy, target), saved)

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

    def use_build_15_layout(self):
        for name in ("help_draft_attempt", "member_alias", "dev_plan", "dev_child", "dev_handoff"):
            self.db.execute(f"DROP TABLE {name}")
        self.db.commit()

    def test_build_15_round_trip(self):
        self.use_build_15_layout()
        output = io.StringIO()
        with redirect_stdout(output):
            snapshot.main(["create", str(self.source), str(self.copy)])
            snapshot.main(["verify", str(self.copy)])
            snapshot.main(["restore", str(self.copy), str(self.destination)])
        self.assertEqual(output.getvalue().count("父任务 旧库未记录"), 3)
        self.assertEqual(output.getvalue().count("求助起草尝试 旧库未记录"), 3)
        restored = snapshot.describe(self.destination / snapshot.DATABASE)
        self.assertEqual(restored, snapshot.verify(self.copy))
        self.assertEqual(restored["counts"], dict(e=1, development=1, development_pending=1,
                                                  remembered_topic=0, unconfirmed=1))

    def test_build_15_topic_summary_hides_device_and_names(self):
        self.use_build_15_layout()
        device = base64.b64encode(bytes(32)).decode()
        raw = json.dumps(dict(projectId="privateProject", conversationId="privateTopic"))
        self.db.execute("INSERT INTO remembered_topic VALUES(?,?)", (device, raw))
        self.db.commit()
        output = io.StringIO()
        with redirect_stdout(output):
            snapshot.main(["create", str(self.source), str(self.copy)])
            snapshot.main(["verify", str(self.copy)])
            snapshot.main(["restore", str(self.copy), str(self.destination)])
        self.assertEqual(output.getvalue().count("记忆主题 1"), 3)
        self.assertNotIn(device, output.getvalue())
        self.assertNotIn("private", output.getvalue())

    def test_build_15_rejects_partial_upgrade_and_orphan(self):
        self.use_build_15_layout()
        self.db.execute("CREATE TABLE dev_plan(id,j)")
        with self.assertRaisesRegex(ValueError, "表结构"):
            snapshot.backup(self.source, self.copy)
        self.db.execute("DROP TABLE dev_plan")
        self.db.execute("DELETE FROM development")
        self.db.commit()
        with self.assertRaisesRegex(ValueError, "缺少原单"):
            snapshot.backup(self.source, self.copy)
        self.assertFalse(self.copy.exists())

    def add_help_attempt(self):
        task = "AAAAAAAA-1234-4321-8000-000000000001"
        question = "BBBBBBBB-1234-4321-8000-000000000002"
        job = dict(taskId=task, incoming=False, state="completed", accepted=True, closed=True,
                   questions=[dict(questionId=question, kind="help", text="private-question")],
                   answers=[dict(questionId=question, kind="advice", text="private-advice")])
        self.db.execute("INSERT INTO development VALUES('private-scope',?,?)", (task, json.dumps(job)))
        self.db.execute("INSERT INTO help_draft_attempt VALUES('private-scope',?,?)", (task, question))
        self.db.commit()
        return task, question

    def test_help_attempt_round_trip_and_restore_guard(self):
        task, question = self.add_help_attempt()
        out = io.StringIO()
        with redirect_stdout(out):
            snapshot.main(["create", str(self.source), str(self.copy)])
            snapshot.main(["verify", str(self.copy)])
            snapshot.main(["restore", str(self.copy), str(self.destination)])
        self.assertEqual(out.getvalue().count("求助起草尝试 1"), 3)
        for private in (task, question, "private"):
            self.assertNotIn(private, out.getvalue())
        with closing(sqlite3.connect(self.destination / snapshot.DATABASE)) as restored:
            self.assertEqual(restored.execute("SELECT * FROM help_draft_attempt").fetchall(),
                             [("private-scope", task, question)])
        data = self.copy / snapshot.DATABASE
        with closing(sqlite3.connect(data)) as db:
            db.execute("UPDATE help_draft_attempt SET s='other'")
            db.commit()
        manifest = self.copy / snapshot.MANIFEST
        manifest.write_text(json.dumps(dict(json.loads(manifest.read_text()), sha256=snapshot.digest(data))))
        target = self.root / "rejected"
        with self.assertRaisesRegex(ValueError, "求助起草"):
            snapshot.restore(self.copy, target)
        self.assertFalse(target.exists())

    def test_help_attempt_invalid_links(self):
        self.add_help_attempt()
        for sql in [
            "UPDATE help_draft_attempt SET s='other'",
            "UPDATE help_draft_attempt SET q=lower(q)",
            "UPDATE help_draft_attempt SET q=i",
            "INSERT INTO help_draft_attempt SELECT * FROM help_draft_attempt",
            "UPDATE development SET j=json_set(j,'$.incoming',json('true')) WHERE s='private-scope'",
            "UPDATE development SET j=json_remove(j,'$.questions[0].kind','$.answers[0].kind') WHERE s='private-scope'",
        ]:
            with self.subTest(sql=sql):
                self.db.execute(sql)
                self.db.commit()
                with self.assertRaisesRegex(ValueError, "求助起草") as error:
                    snapshot.backup(self.source, self.copy)
                self.assertNotIn("private", str(error.exception))
                self.assertFalse(self.copy.exists())
                self.db.execute("DELETE FROM help_draft_attempt")
                self.db.execute("DELETE FROM development WHERE s='private-scope'")
                self.add_help_attempt()

    def test_wrong_schema_and_orphan_revision(self):
        self.db.execute("UPDATE development_pending SET s='other'")
        self.db.commit()
        with self.assertRaisesRegex(ValueError, "缺少原单"):
            snapshot.backup(self.source, self.copy)
        self.assertFalse((self.copy / "snapshot.json").exists())
        self.db.execute("DROP TABLE dev_child")
        with self.assertRaisesRegex(ValueError, "表结构"):
            snapshot.backup(self.source, self.destination)

    def test_invalid_pending_keys_block_backup_and_restore(self):
        saved = snapshot.backup(self.source, self.copy)
        sealed = self.copy / snapshot.DATABASE
        manifest = self.copy / snapshot.MANIFEST
        target = self.root / "rejected-backup"
        cases = (
            ("scope", TASK, REVISION.lower()),
            ("scope", TASK, REVISION.replace("-", "")),
            ("scope", TASK, REVISION + "\n"),
            ("scope", TASK, REVISION.encode()),
            ("scope", TASK, None),
            ("scope", TASK.lower(), REVISION),
            ("scope", "private-task", REVISION),
            (b"scope", TASK, REVISION),
            ("scope\x00suffix", TASK, REVISION),
        )
        with closing(sqlite3.connect(sealed)) as copy_db:
            for scope, task, revision in cases:
                with self.subTest(scope=scope, task=task, revision=revision):
                    for db in (self.db, copy_db):
                        db.execute("UPDATE development SET s=?,i=?,j=?",
                                   (scope, task, json.dumps(dict(taskId=task))))
                        db.execute("UPDATE development_pending SET s=?,i=?,r=?", (scope, task, revision))
                        db.commit()
                    manifest.write_text(json.dumps(dict(saved, sha256=snapshot.digest(sealed))))
                    with self.assertRaisesRegex(ValueError, "待同步.*编号.*格式无效"):
                        snapshot.backup(self.source, target)
                    with self.assertRaisesRegex(ValueError, "待同步.*编号.*格式无效"):
                        snapshot.restore(self.copy, self.destination)
                    self.assertFalse(target.exists())
                    self.assertFalse(self.destination.exists())

    @staticmethod
    def reviewed_job():
        reviews = ["00000000-0000-4000-8000-00000000000" + str(n) for n in range(3)]
        return dict(taskId=TASK, state="submitted", incoming=True, repository="fixture/mobile",
                    prURL="https://github.com/fixture/mobile/pull/12", headSHA="c"*40, tests="third",
                    originalDelivery=dict(headSHA="a"*40, tests="private-payload\nfirst"),
                    prReviews=[dict(reviewId=r, reviewedSHA=sha*40, text="request")
                               for r, sha in zip(reviews, "ABB")],
                    prReplies=[dict(reviewId=reviews[0], text="fix", delivery=dict(headSHA="b"*40, tests="second")),
                               dict(reviewId=reviews[1], text="explanation"),
                               dict(reviewId=reviews[2], text="fix", delivery=dict(headSHA="c"*40, tests="third"))])

    @staticmethod
    def initial_delivery():
        return dict(taskId=TASK, state="submitted", incoming=True, repository="private/Mobile",
                    prURL="https://github.com/private/Mobile/pull/12", headSHA="Af"*20,
                    tests="ok\n" + "汉"*1999)  # 6000 UTF-8 bytes, multiline summaries are valid.

    def test_initial_delivery_round_trip_without_review(self):
        github = self.initial_delivery()
        codeup = dict(github, incoming=False, repository="codeup:private/group/Mobile",
                      prURL="https://codeup.aliyun.com/private/group/Mobile/change/9223372036854775807",
                      accepted=True, closed=True)
        for index, job in enumerate((github, codeup)):
            with self.subTest(provider=index):
                self.db.execute("UPDATE development SET j=?", (json.dumps(job),))
                self.db.commit()
                backup, restored = self.root / f"backup-{index}", self.root / f"restore-{index}"
                metadata = snapshot.backup(self.source, backup)
                self.assertEqual(snapshot.verify(backup), metadata)
                self.assertEqual(snapshot.restore(backup, restored), metadata)
                with closing(sqlite3.connect(restored / snapshot.DATABASE)) as db:
                    self.assertEqual(json.loads(db.execute("SELECT j FROM development").fetchone()[0]), job)

    def test_invalid_initial_delivery_stops_backup(self):
        job = self.initial_delivery()
        invalid = [{k: v for k, v in job.items() if k != field}
                   for field in ("repository", "prURL", "headSHA", "tests")]
        invalid.extend(dict(job, **changes) for changes in [
            dict(prURL=job["prURL"].lower()), dict(prURL=job["prURL"] + "?diff=1"),
            dict(repository="codeup:private/Mobile"),
            dict(headSHA="a"*39), dict(headSHA="a"*39 + "g"), dict(headSHA=None),
            dict(tests=" \n\u3000"), dict(tests=job["tests"] + "x"), dict(tests=1),
        ])
        for index, row in enumerate(invalid):
            with self.subTest(index=index):
                self.db.execute("UPDATE development SET j=?", (json.dumps(row),))
                self.db.commit()
                with self.assertRaisesRegex(ValueError, "交付") as error:
                    snapshot.backup(self.source, self.copy)
                self.assertNotIn("private", str(error.exception))
                self.assertFalse(self.copy.exists())

    def test_resealed_initial_codeup_delivery_stops_verify_and_restore(self):
        prefix = "https://codeup.aliyun.com/private/group/Mobile/change/"
        job = dict(self.initial_delivery(), repository="codeup:private/group/Mobile", prURL=prefix + "12")
        self.db.execute("UPDATE development SET j=?", (json.dumps(job),))
        self.db.commit()
        metadata = snapshot.backup(self.source, self.copy)
        sealed = self.copy / snapshot.DATABASE
        for link in (prefix + "012", prefix + str(2**63), prefix.lower() + "12"):
            with self.subTest(link=link):
                with closing(sqlite3.connect(sealed)) as db:
                    db.execute("UPDATE development SET j=?", (json.dumps(dict(job, prURL=link)),))
                    db.commit()
                metadata["sha256"] = snapshot.digest(sealed)
                (self.copy / snapshot.MANIFEST).write_text(json.dumps(metadata))
                with self.assertRaisesRegex(ValueError, "交付") as check:
                    snapshot.verify(self.copy)
                with self.assertRaisesRegex(ValueError, "交付") as restore:
                    snapshot.restore(self.copy, self.destination)
                for private in (TASK, "private", job["headSHA"], "汉"):
                    self.assertNotIn(private, str(check.exception) + str(restore.exception))
                self.assertFalse(self.destination.exists())

    def test_review_text_limits(self):
        job = self.reviewed_job()
        original = job["originalDelivery"]
        original["tests"] = "a\n" + "b" * 5998
        for entry, field in [(job["prReviews"][0], "text"), (job["prReplies"][0], "text"),
                             (job["prReplies"][0]["delivery"], "tests")]:
            for invalid in ("a\nb", "a\rb", "a\tb", "a\x00b", "a\u2028b", "a\u200eb", "汉"*201, "a"*601):
                entry[field] = invalid
                with self.subTest(field=field, invalid=invalid), self.assertRaises(ValueError):
                    snapshot.check_review(job)
            entry[field] = "汉"*200
            snapshot.check_review(job)
        original["tests"] += "x"
        with self.assertRaises(ValueError):
            snapshot.check_review(job)

    def test_lifecycle_without_pr_review(self):
        snapshot.check_lifecycle(dict(state="pending"))
        for state in ("submitted", "completed"):
            snapshot.check_lifecycle(dict(state=state, accepted=True, closed=True))
            snapshot.check_lifecycle(dict(state=state, accepted=True))
            with self.assertRaisesRegex(ValueError, "关闭"):
                snapshot.check_lifecycle(dict(state=state, closed=True))
        for state in ("blocked", "rejected", "cancelled"):
            snapshot.check_lifecycle(dict(state=state, closed=True))
            with self.assertRaisesRegex(ValueError, "验收"):
                snapshot.check_lifecycle(dict(state=state, accepted=True))
        for state in ("sending", "pending", "approved", "claimed"):
            for flags in (dict(accepted=True), dict(closed=True), dict(closed=0), dict(accepted="true")):
                with self.subTest(state=state, flags=flags), self.assertRaises(ValueError):
                    snapshot.check_lifecycle(dict(state=state, **flags))
        snapshot.check_lifecycle(dict(state="claimed", cancelRequest="汉" * 200))
        for request in ("", "   ", "private\ntext", "汉" * 201, 1):
            with self.assertRaisesRegex(ValueError, "取消请求"):
                snapshot.check_lifecycle(dict(state="claimed", cancelRequest=request))

    def test_invalid_closure_blocks_backup_and_restore(self):
        job = dict(taskId=TASK, state="completed", accepted=True, closed=True, text="private")
        self.db.execute("UPDATE development SET j=?", (json.dumps(job),))
        self.db.commit()
        saved = snapshot.backup(self.source, self.copy)
        sealed = self.copy / snapshot.DATABASE
        del job["accepted"]
        with closing(sqlite3.connect(sealed)) as db:
            for connection in (self.db, db):
                connection.execute("UPDATE development SET j=?", (json.dumps(job),))
                connection.commit()
        saved["sha256"] = snapshot.digest(sealed)
        (self.copy / snapshot.MANIFEST).write_text(json.dumps(saved))
        with self.assertRaisesRegex(ValueError, "关闭"):
            snapshot.backup(self.source, self.root / "invalid")
        with self.assertRaisesRegex(ValueError, "关闭") as error:
            snapshot.restore(self.copy, self.destination)
        self.assertNotIn("private", str(error.exception))
        self.assertFalse(self.destination.exists())

    def test_progress_matches_dev_progress(self):
        progress = dict(seq=1, phase="testing", message="汉" * 80, updatedAt=0.25)
        job = dict(state="claimed", progress=progress)
        snapshot.check_progress({})
        for phase in ("developing", "testing", "waiting_approval", "publishing", "network_issue"):
            for state in ("claimed", "submitted", "blocked", "completed", "cancelled"):
                snapshot.check_progress(dict(state=state, progress=dict(progress, phase=phase)))
        snapshot.check_progress(dict(job, progress=dict(progress, seq=2**63-1, updatedAt=0)))
        for change in (dict(seq=0), dict(seq=True), dict(seq=1.5), dict(seq=2**63),
                       dict(phase="private"), dict(message="汉" * 80 + "a"), dict(message="  "),
                       dict(message="a\u2028b"), dict(message="a\x00b"), dict(updatedAt=True),
                       dict(updatedAt="private"), dict(updatedAt=float("inf")), dict(updatedAt=float("nan"))):
            with self.subTest(change=change), self.assertRaisesRegex(ValueError, "进度"):
                snapshot.check_progress(dict(job, progress=dict(progress, **change)))
        for field in progress:
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, "进度"):
                snapshot.check_progress(dict(job, progress={k:v for k,v in progress.items() if k != field}))
        with self.assertRaisesRegex(ValueError, "进度"):
            snapshot.check_progress(dict(job, state="pending"))

    def test_damaged_progress_blocks_create_verify_and_restore(self):
        job = dict(taskId=TASK, state="completed",
                   progress=dict(seq=1, phase="testing", message="private", updatedAt=1))
        self.db.execute("UPDATE development SET j=?", (json.dumps(job),))
        self.db.commit()
        metadata = snapshot.backup(self.source, self.copy)
        sealed = self.copy / snapshot.DATABASE
        job["progress"]["seq"] = -1
        with closing(sqlite3.connect(sealed)) as db:
            for connection in (self.db, db):
                connection.execute("UPDATE development SET j=?", (json.dumps(job),))
                connection.commit()
        metadata["sha256"] = snapshot.digest(sealed)
        (self.copy / snapshot.MANIFEST).write_text(json.dumps(metadata))
        target = self.root / "damaged"
        for action, args in ((snapshot.backup, (self.source, target)), (snapshot.verify, (self.copy,)),
                             (snapshot.restore, (self.copy, self.destination))):
            with self.subTest(action=action.__name__), self.assertRaisesRegex(ValueError, "进度") as error:
                action(*args)
            self.assertNotIn("private", str(error.exception))
        self.assertFalse(target.exists())
        self.assertFalse(self.destination.exists())

    def test_clarification_pairing_and_progress(self):
        question = dict(questionId="aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", text="范围")
        reply = dict(questionId=question["questionId"].upper(), text="汉" * 200)
        help_request = dict(questionId="bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb", kind="help", text="协助")
        advice = dict(help_request, kind="advice", text="核对原单")
        declined = dict(help_request, kind="declined", text="本次暂不协助")
        job = dict(state="claimed", questions=[question, help_request], answers=[reply],
                   progress=dict(answeredThrough=question["questionId"]))
        snapshot.check_clarifications(dict(state="claimed", questions=[question]))
        snapshot.check_clarifications(job)
        for answer in (advice, declined):
            snapshot.check_clarifications(dict(job, state="cancelled", answers=[reply, answer]))
        for change in (
            dict(state="approved"), dict(questions=[]), dict(answers=[]), dict(answers=None),
            dict(questions=[question, reply]), dict(answers=[advice, reply]),
            dict(answers=[reply, dict(declined, text="private")]),
            dict(answers=[reply, dict(advice, kind=None)]),
            dict(answers=[dict(reply, kind="advice")]), dict(answers=[dict(reply, text="汉" * 201)]),
            dict(questions=[question, dict(help_request, text="a\nb")]),
            dict(progress=dict(answeredThrough=help_request["questionId"])),
            dict(progress=dict(answeredThrough=123)), dict(answers=[None]),
        ):
            with self.subTest(change=change), self.assertRaisesRegex(ValueError, "澄清"):
                snapshot.check_clarifications(dict(job, **change))

    def test_unpaired_help_blocks_backup_and_restore(self):
        question = dict(questionId="aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", text="private", kind="help")
        job = dict(taskId=TASK, state="completed", questions=[question],
                   answers=[dict(question, kind="advice")])
        self.db.execute("UPDATE development SET j=?", (json.dumps(job),))
        self.db.commit()
        saved = snapshot.backup(self.source, self.copy)
        sealed = self.copy / snapshot.DATABASE
        job["answers"][0].pop("kind")
        with closing(sqlite3.connect(sealed)) as db:
            for connection in (self.db, db):
                connection.execute("UPDATE development SET j=?", (json.dumps(job),))
                connection.commit()
        saved["sha256"] = snapshot.digest(sealed)
        (self.copy / snapshot.MANIFEST).write_text(json.dumps(saved))
        target = self.root / "invalid"
        with self.assertRaisesRegex(ValueError, "澄清"):
            snapshot.backup(self.source, target)
        with self.assertRaisesRegex(ValueError, "澄清") as error:
            snapshot.restore(self.copy, self.destination)
        self.assertNotIn("private", str(error.exception))
        self.assertFalse(target.exists())
        self.assertFalse(self.destination.exists())

    def test_variation_selectors_in_review_fields(self):
        job = self.reviewed_job()
        for scalar in (0xE0100, 0xE0101, 0xE0102):
            text = "核对葛" + chr(scalar) + "的显示"
            job["prReviews"][0]["text"] = text
            job["prReplies"][0]["text"] = text
            job["prReplies"][0]["delivery"]["tests"] = text
            snapshot.check_review(job)

    def test_foundation_character_sets_before_backup_and_restore(self):
        for index, (path, value) in enumerate([("$.originalDelivery.tests", "\u200b"),
                                               ("$.prReviews[0].text", "a\U00013439b")]):
            self.db.execute("UPDATE development SET j=?", (json.dumps(self.reviewed_job()),))
            self.db.commit()
            copy = self.root / str(index)
            manifest = snapshot.backup(self.source, copy)
            sealed = copy / snapshot.DATABASE
            with closing(sqlite3.connect(sealed)) as db:
                for connection in (self.db, db):
                    connection.execute("UPDATE development SET j=json_set(j,?,?)", (path, value))
                    connection.commit()
            manifest["sha256"] = snapshot.digest(sealed)
            (copy / snapshot.MANIFEST).write_text(json.dumps(manifest))
            with self.assertRaisesRegex(ValueError, "评审"):
                snapshot.backup(self.source, self.root / f"bad-{index}")
            with self.assertRaisesRegex(ValueError, "评审"):
                snapshot.verify(copy)
            with self.assertRaisesRegex(ValueError, "评审"):
                snapshot.restore(copy, self.destination)
            self.assertFalse(self.destination.exists())

    def test_inconsistent_review_stops_restore(self):
        self.db.execute("UPDATE development SET j=?", (json.dumps(self.reviewed_job()),))
        self.db.commit()
        saved = snapshot.backup(self.source, self.copy)
        db_file = self.copy / snapshot.DATABASE
        with closing(sqlite3.connect(db_file)) as db:
            db.execute("UPDATE development SET j=json_set(j,'$.tests','private-payload')")
            db.commit()
        # A previous build could seal a structurally sound SQLite file even
        # when the current summary differed from the last repair.
        saved["sha256"] = snapshot.digest(db_file)
        (self.copy / snapshot.MANIFEST).write_text(json.dumps(saved))
        with self.assertRaisesRegex(ValueError, "评审"):
            snapshot.restore(self.copy, self.destination)
        self.assertFalse(self.destination.exists())
        with self.assertRaises(SystemExit) as error:
            snapshot.main(["verify", str(self.copy)])
        self.assertNotIn("private-payload", str(error.exception))

    def test_review_pending_explanation_and_fixes(self):
        job = self.reviewed_job()
        pending = dict(job, prReviews=job["prReviews"][:1], headSHA="a"*40, tests="initial")
        del pending["originalDelivery"], pending["prReplies"]
        explanation = dict(pending, prReplies=[dict(reviewId=pending["prReviews"][0]["reviewId"], text="answer")])
        codeup = dict(job, incoming=False, repository="codeup:demo/product/mobile",
                      prURL="https://codeup.aliyun.com/demo/product/mobile/change/12", accepted=True, closed=True)
        for n, row in enumerate([pending, explanation, job, codeup]):
            self.db.execute("UPDATE development SET j=?", (json.dumps(row),))
            self.db.commit()
            path = self.root / str(n)
            self.assertEqual(snapshot.backup(self.source, path), snapshot.verify(path))

    def test_ambiguous_job_and_wrong_task_id(self):
        for n, raw in enumerate(['{"taskId":"other"}', f'{{"taskId":"{TASK}","taskId":"{TASK}"}}',
                                 'private-payload', '[]']):
            with self.subTest(n=n):
                self.db.execute("UPDATE development SET j=?", (raw,))
                self.db.commit()
                with self.assertRaisesRegex(ValueError, "开发单"):
                    snapshot.backup(self.source, self.root / str(n))

    def test_broken_review_chain_stops_backup(self):
        changes = [
            "json_remove(j,'$.originalDelivery')",
            "json_set(j,'$.originalDelivery.headSHA','bad')",
            "json_set(j,'$.prReviews[1].reviewedSHA',json_extract(j,'$.originalDelivery.headSHA'))",
            "json_set(j,'$.prReplies[1].reviewId',json_extract(j,'$.prReviews[0].reviewId'))",
            "json_set(j,'$.prReviews[2].reviewId',json_extract(j,'$.prReviews[1].reviewId'),"
            "'$.prReplies[2].reviewId',json_extract(j,'$.prReviews[1].reviewId'))",
            "json_set(j,'$.prReplies[2].delivery.headSHA',json_extract(j,'$.originalDelivery.headSHA'),"
            "'$.headSHA',json_extract(j,'$.originalDelivery.headSHA'))",
            "json_set(j,'$.prReplies[2].delivery.tests','wrong')",
            "json_set(j,'$.prReplies',json('{}'))",
            "json_set(j,'$.prReviews[1]',json('null'))",
            "json_set(j,'$.prReplies[2].delivery',json('false'))",
            "json_set(j,'$.state','claimed')",
            "json_set(j,'$.prURL','https://github.com/other/mobile/pull/12')",
            "json_set(j,'$.repository','codeup:demo/product/mobile')",
            "json_set(j,'$.closed',json('true'))",
            "json_set(j,'$.accepted',1)",
            "json_set(json_remove(j,'$.prReplies[2]'),'$.accepted',json('true'),"
            "'$.headSHA',json_extract(j,'$.prReplies[0].delivery.headSHA'),'$.tests','second')",
        ]
        for n, expression in enumerate(changes):
            with self.subTest(expression=expression):
                self.db.execute("UPDATE development SET j=?", (json.dumps(self.reviewed_job()),))
                self.db.execute("UPDATE development SET j=" + expression)
                self.db.commit()
                path = self.root / str(n)
                with self.assertRaisesRegex(ValueError, "评审"):
                    snapshot.backup(self.source, path)
                self.assertFalse((path / snapshot.DATABASE).exists())

    def add_handoff(self):
        for plan in ("work", "other"):
            self.db.execute("INSERT INTO dev_plan VALUES(?,?)", (plan, json.dumps(dict(id=plan))))
        for member, scope, task, state in ((1, "one", "old", "rejected"), (2, "two", "new", "completed")):
            job = dict(taskId=task, incoming=False, closed=True, state=state, accepted=state == "completed")
            self.db.execute("INSERT INTO development VALUES(?,?,?)", (scope, task, json.dumps(job)))
            self.db.execute("INSERT INTO dev_child VALUES('work',?,?,?)", (member, scope, task))
        self.db.execute("INSERT INTO dev_handoff VALUES('old','new')")
        self.db.commit()

    def test_plan_counts_and_invalid_links(self):
        self.add_handoff()
        counts = snapshot.backup(self.source, self.copy)["counts"]
        self.assertEqual((counts["dev_plan"], counts["dev_child"], counts["dev_handoff"]), (2, 2, 1))
        for sql, reason in (
                ("DELETE FROM dev_plan WHERE id='work'", "分工"),
                ("UPDATE dev_plan SET j='{}' WHERE id='work'", "父任务"),
                ("DELETE FROM development WHERE i='old'", "分工"),
                ("UPDATE development SET j='{}' WHERE i='old'", "分工"),
                ("INSERT INTO dev_plan SELECT * FROM dev_plan", "父任务"),
                ("INSERT INTO dev_child SELECT * FROM dev_child", "分工"),
                ("UPDATE dev_child SET member=NULL WHERE i='old'", "分工"),
                ("UPDATE dev_child SET member=1.5 WHERE i='old'", "分工"),
                ("UPDATE dev_child SET member=5 WHERE i='old'", "分工"),
                ("UPDATE dev_child SET member=2 WHERE i='old'", "原成员"),
                ("DELETE FROM dev_child WHERE i='old'", "交接"),
                ("DELETE FROM dev_child WHERE i='new'", "交接"),
                ("UPDATE dev_child SET parent='other' WHERE i='new'", "交接"),
                ("INSERT INTO dev_handoff VALUES('new','old')", "交接"),
                ("UPDATE development SET j=json_remove(j,'$.closed') WHERE i='old'", "交接"),
                ("UPDATE development SET j=json_set(j,'$.state','completed') WHERE i='old'", "交接")):
            with self.subTest(sql=sql), closing(sqlite3.connect(self.copy / snapshot.DATABASE)) as db:
                db.execute(sql)
                with self.assertRaisesRegex(ValueError, reason):
                    snapshot.check_plans(db)
                db.rollback()

    def test_linear_handoff_and_ambiguous_links(self):
        self.add_handoff()
        # All three members have different scopes. Each individual edge is valid.
        self.db.execute("UPDATE development SET j=json_set(j,'$.state','blocked','$.accepted',json('false')) WHERE i='new'")
        job = json.dumps(dict(taskId="last", incoming=False, state="pending"))
        self.db.execute("INSERT INTO development VALUES('three','last',?)", (job,))
        self.db.execute("INSERT INTO dev_child VALUES('work',3,'three','last')")
        self.db.execute("INSERT INTO dev_handoff VALUES('new','last')")
        self.db.commit()
        snapshot.backup(self.source, self.copy)
        self.assertEqual(snapshot.verify(self.copy)["counts"]["dev_handoff"], 2)
        for removed, reason in (("new", "交接原单"), ("old", "交接接续单")):
            with self.subTest(removed=removed):
                self.db.execute("DELETE FROM dev_handoff WHERE previous=?", (removed,))
                self.db.execute("INSERT INTO dev_handoff VALUES('old','last')")
                with self.assertRaisesRegex(ValueError, reason):
                    snapshot.check_plans(self.db)
                self.db.rollback()
        self.db.execute("INSERT INTO dev_handoff VALUES('old','new')")
        self.db.commit()
        with self.assertRaisesRegex(ValueError, "交接原单"):
            snapshot.backup(self.source, self.destination)
        self.assertFalse(self.destination.exists())

    def test_detached_handoff_stops_backup_and_restore(self):
        self.add_handoff()
        snapshot.backup(self.source, self.copy)
        self.db.execute("DELETE FROM dev_child WHERE i='old'")
        self.db.commit()
        with self.assertRaisesRegex(ValueError, "交接"):
            snapshot.backup(self.source, self.destination)
        self.assertFalse((self.destination / snapshot.DATABASE).exists())
        # Even a matching manifest from an older tool must pass the new link checks.
        db_file = self.copy / snapshot.DATABASE
        with closing(sqlite3.connect(db_file)) as db:
            db.execute("UPDATE dev_handoff SET previous='gone'")
            db.commit()
        manifest = self.copy / snapshot.MANIFEST
        data = json.loads(manifest.read_text())
        data["sha256"] = snapshot.digest(db_file)
        manifest.write_text(json.dumps(data))
        target = self.root / "stage"
        with self.assertRaisesRegex(ValueError, "交接"):
            snapshot.restore(self.copy, target)
        self.assertFalse(target.exists())

    def test_ambiguous_manifest_rejected_before_restore(self):
        saved = snapshot.backup(self.source, self.copy)
        manifest = self.copy / snapshot.MANIFEST
        valid = json.dumps(saved)
        for raw in (
            '{"format":2,' + valid[1:],
            valid.replace('"counts": {', '"counts": {"development": 99,'),
            json.dumps(dict(saved, format=True)),
            json.dumps(dict(saved, schema=1.0)),
            json.dumps(dict(saved, counts=dict(saved["counts"], development=True))),
            json.dumps(dict(saved, counts=dict(saved["counts"], development=1.0))),
            "[" * 1500 + "]" * 1500,
        ):
            manifest.write_text(raw)
            with self.subTest(prefix=raw[:40]):
                with self.assertRaisesRegex(ValueError, "备份清单"):
                    snapshot.verify(self.copy)
                with self.assertRaisesRegex(ValueError, "备份清单"):
                    snapshot.restore(self.copy, self.destination)
                self.assertFalse(self.destination.exists())
        manifest.write_text(json.dumps(saved, indent=2, sort_keys=True))
        self.assertEqual(snapshot.restore(self.copy, self.destination), saved)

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
