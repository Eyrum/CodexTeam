"""Create, check or stage a local Codex Team history copy. Never replace a live store."""
import argparse
from contextlib import closing
import hashlib
import json
from pathlib import Path
import shutil
import sqlite3
import sys
import tempfile
import time


DATABASE = "events.sqlite"
MANIFEST = "snapshot.json"
INBOUND = "development_inbound_conflict"
TABLES = {
    "e": ("s", "i", "j", "p"),
    "development": ("s", "i", "j"),
    "development_pending": ("s", "i", "r"),
    "help_draft_attempt": ("s", "i", "q"),
    "remembered_topic": ("device", "j"),
    "member_alias": ("device", "name"),
    "dev_plan": ("id", "j"),
    "dev_child": ("parent", "member", "s", "i"),
    "dev_handoff": ("previous", "successor"),
}


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def require_file(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError("需要本机常规文件，不能使用符号链接")


def check_schema(db):
    if db.execute("PRAGMA user_version").fetchone() != (1,):
        raise ValueError("仅支持版本 1 的历史库，未转换数据")
    tables = {row[0] for row in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    # Builds through 38 have no inbound markers. Keep their original manifest
    # counts intact so existing backups still verify without modification.
    schema = TABLES.copy()
    if INBOUND in tables:
        schema[INBOUND] = ("s", "i")
    for name, expected in schema.items():
        if name not in tables or tuple(row[1] for row in db.execute(f"PRAGMA table_info({name})")) != expected:
            raise ValueError("历史库表结构不匹配")
    return schema


def check_plans(db):
    # These links have no foreign keys in version 1. A valid SQLite file can
    # still have a missing assignment or join two unrelated pieces of work.
    if db.execute("""SELECT 1 FROM dev_plan
                     WHERE json_extract(j,'$.id') IS NOT id LIMIT 1""").fetchone():
        raise ValueError("父任务与原记录不匹配")
    if db.execute("""SELECT 1 FROM dev_child c
                     LEFT JOIN dev_plan p ON p.id=c.parent
                     LEFT JOIN development d ON d.s=c.s AND d.i=c.i
                     WHERE p.id IS NULL OR d.i IS NULL OR c.member NOT BETWEEN 1 AND 4
                        OR json_extract(d.j,'$.taskId') IS NOT c.i
                        OR json_type(d.j,'$.incoming') IS NOT 'false' LIMIT 1""").fetchone():
        raise ValueError("分工缺少父任务或与原开发单不匹配")
    if db.execute("""SELECT 1 FROM dev_child GROUP BY parent,member HAVING count(DISTINCT s)>1
                     UNION ALL
                     SELECT 1 FROM dev_child GROUP BY parent,s HAVING count(DISTINCT member)>1
                     LIMIT 1""").fetchone():
        raise ValueError("分工与原成员不匹配")
    # The coordinator inserts every successor after its predecessor. This
    # strict order also rules out cycles without a recursive traversal.
    if db.execute("""SELECT 1 FROM dev_handoff h
                     LEFT JOIN dev_child a ON a.i=h.previous
                     LEFT JOIN dev_child b ON b.i=h.successor
                     LEFT JOIN development d ON d.s=a.s AND d.i=a.i
                     WHERE a.i IS NULL OR b.i IS NULL OR a.parent<>b.parent
                        OR a.rowid>=b.rowid OR a.member=b.member OR a.s=b.s
                        OR json_type(d.j,'$.closed') IS NOT 'true'
                        OR json_type(d.j,'$.accepted')='true'
                        OR coalesce(json_extract(d.j,'$.state'),'') NOT IN ('blocked','cancelled','rejected')
                     LIMIT 1""").fetchone():
        raise ValueError("交接记录与原单或接续单不匹配")


def describe(path):
    # Only sealed, single-file copies are opened immutable. A source may have
    # committed transactions in WAL and must always use SQLite's normal reader.
    with closing(sqlite3.connect(path.resolve().as_uri() + "?mode=ro&immutable=1", uri=True)) as db:
        schema = check_schema(db)
        if db.execute("PRAGMA integrity_check").fetchall() != [("ok",)]:
            raise ValueError("历史库完整性检查失败")
        if db.execute("""SELECT 1 FROM development_pending p
                         LEFT JOIN development d ON p.s=d.s AND p.i=d.i
                         WHERE d.i IS NULL LIMIT 1""").fetchone():
            raise ValueError("待同步记录缺少原单")
        check_plans(db)
        if INBOUND in schema and db.execute("""SELECT 1 FROM development_inbound_conflict c
                                              LEFT JOIN development d ON d.s=c.s AND d.i=c.i
                                              WHERE d.i IS NULL LIMIT 1""").fetchone():
            raise ValueError("接收冲突记录缺少原单")
        counts = {name: db.execute(f"SELECT count(*) FROM {name}").fetchone()[0] for name in schema}
        counts["unconfirmed"] = db.execute("SELECT count(*) FROM e WHERE p=1").fetchone()[0]
    return dict(format=1, schema=1, sha256=digest(path), counts=counts)


def backup(source, directory):
    require_file(source)
    with closing(sqlite3.connect(source.resolve().as_uri() + "?mode=ro", uri=True)) as db:
        check_schema(db)
        directory.mkdir(mode=0o700)
        started = time.monotonic()

        def progress(status, remaining, total):
            if time.monotonic() - started > 60:
                raise ValueError("历史库复制超时，请退出应用后再试")

        # Some system SQLite builds keep an unused -shm after switching the
        # copy out of WAL mode. Publish only the checked standalone database.
        with tempfile.TemporaryDirectory(dir=directory) as work:
            data = Path(work) / DATABASE
            data.touch(mode=0o600, exist_ok=False)
            with closing(sqlite3.connect(data)) as target:
                db.backup(target, pages=256, progress=progress)
                if target.execute("PRAGMA journal_mode=DELETE").fetchone() != ("delete",):
                    raise ValueError("无法生成独立副本")
            if any((Path(work) / (DATABASE + suffix)).exists() for suffix in ("-wal", "-journal")):
                raise ValueError("临时副本仍依赖数据库日志")
            metadata = describe(data)
            data.rename(directory / DATABASE)
    manifest = directory / MANIFEST
    manifest.touch(mode=0o600, exist_ok=False)
    manifest.write_text(json.dumps(metadata, sort_keys=True) + "\n", encoding="utf-8")
    return verify(directory)


def verify(directory):
    if directory.is_symlink() or not directory.is_dir():
        raise ValueError("请指定独立的备份目录")
    data = directory / DATABASE
    manifest = directory / MANIFEST
    require_file(data)
    require_file(manifest)
    if any((directory / (DATABASE + suffix)).exists() for suffix in ("-wal", "-shm", "-journal")):
        raise ValueError("备份含有数据库日志或共享内存文件，请重新备份")
    if manifest.stat().st_size > 4096:
        raise ValueError("备份清单异常")
    metadata = json.loads(manifest.read_text(encoding="utf-8"))
    if not isinstance(metadata, dict) or metadata.get("sha256") != digest(data):
        raise ValueError("历史库与备份清单的 SHA-256 不一致")
    if metadata != describe(data):
        raise ValueError("备份清单与历史库不一致")
    return metadata


def restore(directory, destination):
    metadata = verify(directory)
    destination.mkdir(mode=0o700)
    staged = destination / (DATABASE + ".partial")
    staged.touch(mode=0o600, exist_ok=False)
    shutil.copyfile(directory / DATABASE, staged)
    if describe(staged) != metadata:
        raise ValueError("恢复检查失败，未生成可用的历史库")
    staged.rename(destination / DATABASE)
    return metadata


def main(args=None):
    parser = argparse.ArgumentParser(description="本机历史库备份与恢复演练。请先退出应用，副本含明文。")
    commands = parser.add_subparsers(dest="action", required=True)
    create = commands.add_parser("create", help="从指定数据库备份到新目录")
    create.add_argument("source", type=Path)
    create.add_argument("directory", type=Path)
    check = commands.add_parser("verify", help="核对备份清单和数据库")
    check.add_argument("directory", type=Path)
    stage = commands.add_parser("restore", help="将备份还原到新目录，不替换原库")
    stage.add_argument("directory", type=Path)
    stage.add_argument("destination", type=Path)
    options = parser.parse_args(args)
    try:
        if options.action == "create":
            result = backup(options.source, options.directory)
        elif options.action == "verify":
            result = verify(options.directory)
        else:
            result = restore(options.directory, options.destination)
    except FileExistsError:
        sys.exit("未通过 · 目标已存在，请使用新的目录名")
    except ValueError as exc:
        sys.exit(f"未通过 · {exc}")
    except (OSError, sqlite3.Error):
        sys.exit("未通过 · 请检查文件权限、空间和数据库状态，勿使用未完成的副本")
    counts = result["counts"]
    print(f"PASS {options.action} · 开发单 {counts['development']} · 待同步 {counts['development_pending']}"
          f" · 接收冲突 {counts.get(INBOUND, '旧库未记录')}"
          f" · 未确认事件 {counts['unconfirmed']} · 父任务 {counts['dev_plan']}"
          f" · 分工单 {counts['dev_child']} · 交接 {counts['dev_handoff']} · SHA-256 {result['sha256']}")


if __name__ == "__main__":
    main()
