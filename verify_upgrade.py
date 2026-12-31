"""Rehearse an upgrade with two real builds and disposable, local-only inboxes."""
import argparse
import base64
from contextlib import closing, contextmanager
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile
from unittest.mock import patch
import uuid

import history_snapshot as snapshot
from Tests.progress_interop import APP, expect


def require(condition, message):
    if not condition:
        raise ValueError(message)


def database(root, side):
    return root / side / "History" / snapshot.DATABASE


def environment(box, key, allow=False):
    home = box / "test-home"
    home.mkdir(parents=True, exist_ok=True)
    return dict(PATH="/usr/bin:/bin", HOME=str(home), CODEX_HOME=str(home),
                TEAM_BOX=str(box), TEAM_TEST_KEY=key, TEAM_TEST_TOPIC="upgrade",
                TEAM_TEST_ALLOW="1" if allow else "0")


def run_tool(executable, root, env, side, packet, refused):
    name = packet["params"]["name"]
    label = f"{side} 端 {name}"
    try:
        raw = subprocess.check_output([executable, "--mcp"], input=json.dumps(packet) + "\n",
                                      text=True, env=env, cwd=root, timeout=20, stderr=subprocess.DEVNULL)
    except subprocess.TimeoutExpired:
        raise ValueError(f"{label} 超过 20 秒未返回") from None
    except subprocess.CalledProcessError as error:
        raise ValueError(f"{label} 进程退出码 {error.returncode}") from None
    except (OSError, UnicodeError):
        raise ValueError(f"{label} 无法启动或读取输出") from None

    invalid = f"{label} 回执格式异常"

    def decode(value):
        try:
            return json.loads(value, object_pairs_hook=snapshot.unique_fields)
        except (ValueError, RecursionError):
            raise ValueError(invalid) from None

    try:
        reply = decode(raw)
        require(reply["jsonrpc"] == "2.0" and type(reply["id"]) is int
                and reply["id"] == packet["id"] and "error" not in reply, invalid)
        result = reply["result"]
        require(result["isError"] is refused, f"{label} 未按预期拒绝" if refused else f"{label} 调用失败")
        content = result["content"]
        require(isinstance(content, list) and len(content) == 1 and content[0]["type"] == "text", invalid)
        text = content[0]["text"]
        require(isinstance(text, str) and text.strip(), invalid)
        if refused:
            return text
        if name in ("context_publish", "receipt_recover"):
            kind, _, identifier = text.splitlines()[0].partition("=")
            require(kind == "reviewId" and snapshot.valid_uuid(identifier), invalid)
            return text
        data = decode(text)
        if name in ("dev_list", "conversation_history"):
            require(isinstance(data, list) and all(isinstance(row, dict) for row in data), invalid)
            if name == "dev_list":
                require(all(snapshot.valid_uuid(row.get("taskId")) and isinstance(row.get("state"), str)
                            and (row.get("sync") is None or isinstance(row["sync"], str)) for row in data), invalid)
            else:
                require(all(isinstance(row.get("text"), str) for row in data), invalid)
        else:
            require(isinstance(data, dict), invalid)
            if name == "connection_status":
                require(type(data["online"]) is bool and type(data["trusted"]) is bool, invalid)
                for node in (data["local"], data["remote"]):
                    build = node["build"]
                    require(isinstance(build, str) and build.isascii() and build.isdecimal()
                            and len(build) <= 19, invalid)
            elif name == "dev_submit":
                require(snapshot.valid_uuid(data.get("taskId")), invalid)
            elif name == "dev_status":
                require(type(data.get("syncPending")) is bool and isinstance(data.get("text"), str), invalid)
        return data
    except (KeyError, TypeError):
        raise ValueError(invalid) from None


@contextmanager
def paired(root, executable, key, allow=False):
    processes = []
    environments = {}
    try:
        for side in ("a", "b"):
            env = environment(root / side, key, allow)
            environments[side] = env
            if processes:
                env["TEAM_PORT"] = expect(processes[0], "LISTEN ").split()[-1]
            processes.append(subprocess.Popen([executable, "--loopback"], cwd=root, env=env,
                                              stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, bufsize=0))
        for process in processes:
            expect(process, "已配对")

        def call(side, name, refused=False, **fields):
            if name != "connection_status":
                fields.update(projectId="fixture", conversationId="upgrade")
            packet = dict(jsonrpc="2.0", id=1, method="tools/call", params=dict(name=name, arguments=fields))
            return run_tool(executable, root, environments[side], side, packet, refused)

        info = call("a", "connection_status")
        require(info["online"] and not info["trusted"] and info["local"] == info["remote"],
                "a 端 connection_status 测试节点版本或连接状态不符")
        yield call, int(info["local"]["build"])
    finally:
        for process in processes:
            if process.poll() is None:
                process.terminate()
        for process in processes:
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
            process.stdout.close()


def check_blocked_launch(root, key):
    blocked = subprocess.run([APP, "--loopback"], cwd=root, env=environment(root / "a", key),
                             capture_output=True, text=True, timeout=10)
    require(blocked.returncode == 1 and "历史备份与还原工具" in blocked.stdout
            and "LISTEN " not in blocked.stdout and str(root) not in blocked.stdout,
            "备份或还原持锁时未安全拒绝应用启动")


def restore_pair(copies, root, key):
    publish = snapshot.publish_exclusive

    def launch_before_publish(fd, staged, name):
        # Run the actual app between verification and the exclusive rename.
        require(not database(root, "a").parent.exists(), "还原目录提前出现")
        check_blocked_launch(root, key)
        require(not database(root, "a").parent.exists(), "启动时创建了还原目录")
        publish(fd, staged, name)

    for side in ("a", "b"):
        (root / side).mkdir(parents=True)
        if side == "a":
            with patch.object(snapshot, "publish_exclusive", side_effect=launch_before_publish) as guarded:
                snapshot.restore(copies / side, database(root, side).parent)
                guarded.assert_called_once()
        else:
            snapshot.restore(copies / side, database(root, side).parent)


def check_orders(call, original, extra=None, *, require_replay=False):
    expected = {original} if extra is None else {original, extra}
    for side in ("a", "b"):
        rows = call(side, "dev_list")
        require(len(rows) == len(expected) and {row["taskId"] for row in rows} == expected
                and all(row["state"] == "pending" for row in rows),
                f"{side} 端 dev_list 开发单丢失、重复或状态改变")
        direction = "outgoing" if side == "a" else "incoming"
        require(all(row.get("direction") == direction and row.get("repository") == "fixture/demo"
                    for row in rows), f"{side} 端 dev_list 方向或仓库不符")
        # Neither fixture has been acted on. A pending state alone does not
        # rule out a stray cancellation request or local execution marker.
        unexpected = {"cancelRequested", "accepted", "closed", "execution"}
        require(not any(unexpected.intersection(row) for row in rows),
                f"{side} 端 dev_list 待接单出现额外操作标记")
        # New builds mark the restored B revision for replay. Build 14
        # exposes only the sync marker, even when the same revision is saved.
        for row in rows:
            replay = side == "b" and row["taskId"] == original
            if "replaying" in row or (replay and require_replay):
                require(replay and row.get("replaying") == "true", f"{side} 端 dev_list 补发标记不符")
        # Build 14 exposes sync on each row but has no sync filter.
        pending = [(row["taskId"], row["sync"]) for row in rows if row.get("sync") is not None]
        require(pending == ([(original, "pending")] if side == "b" else []),
                f"{side} 端待同步原单不一致")


def check_saved_orders(root, task, revision, extra=None):
    # Read stopped databases directly. Sender-side dev_status can refresh the
    # local copy from the recipient and mask a damaged or stale sender record.
    expected = {task: "升级前原单"}
    if extra is not None:
        expected[extra] = "升级后新增"
    for side in ("a", "b"):
        with closing(sqlite3.connect(database(root, side).as_uri() + "?mode=ro", uri=True)) as db:
            rows = db.execute("SELECT s,i,j FROM development").fetchall()
            require(len(rows) == len(expected) and {row[1] for row in rows} == set(expected)
                    and len({row[0] for row in rows}) == 1, f"{side} 端本机开发单或分区不符")
            for _, identifier, payload in rows:
                job = json.loads(payload)
                require(isinstance(job, dict) and job.get("cancelRequest") is None
                        and all(job.get(key) is None or job[key] is False for key in ("accepted", "closed")),
                        f"{side} 端本机待接单的取消、验收或关闭标记异常")
                require(job.get("taskId") == identifier
                        and job.get("incoming") is (side == "b") and job.get("state") == "pending"
                        and job.get("repository") == "fixture/demo" and job.get("text") == expected[identifier],
                        f"{side} 端本机单号、方向、状态或内容不符")
            pending = db.execute("SELECT s,i,r FROM development_pending").fetchall()
            require(pending == ([(rows[0][0], task, revision)] if side == "b" else []),
                    f"{side} 端待同步分区、单号或版本不符")


def check_saved_review(root, review, task, *, unconfirmed, baseline=None):
    # A conversation query can hide a changed sender copy or a second partition.
    # Inspect both stopped stores and keep the pre-upgrade evidence in memory.
    evidence = {}
    for side in ("a", "b"):
        with closing(sqlite3.connect(database(root, side).as_uri() + "?mode=ro", uri=True)) as db:
            rows = db.execute("SELECT s,j,p FROM e WHERE i=?", (review,)).fetchall()
            require(len(rows) == 1, f"{side} 端原评审丢失或重复")
            scope, raw, flag = rows[0]
            require(db.execute("SELECT s FROM development WHERE i=?", (task,)).fetchall() == [(scope,)],
                    f"{side} 端原评审和原单分区不一致")
            require(type(flag) is int and flag == int(side == "a" and unconfirmed),
                    f"{side} 端原评审确认标记不符")
            event = json.loads(raw, object_pairs_hook=snapshot.unique_fields)
            require(isinstance(event, dict) and event.get("id") == review and event.get("text") == "升级前评审",
                    f"{side} 端原评审编号或正文不符")
            evidence[side] = (scope, event)
            if baseline is not None:
                require(evidence[side] == baseline[side], f"{side} 端原评审分区或内容变化")
    return evidence


def check_legacy_snapshot(root, source):
    """Check the CLI display against the actual build 15 database, before migration."""
    saved, restored = root / "snapshot-15", root / "restored-15"
    digests = []
    for action, paths in (("create", [source, saved]), ("verify", [saved]), ("restore", [saved, restored])):
        line = subprocess.check_output([sys.executable, "-B", snapshot.__file__, action, *paths],
                                       text=True, timeout=20).strip()
        require(line.startswith(f"PASS {action} · 开发单 1 · 待同步 1 · ") and
                "父任务 旧库未记录 · 分工单 旧库未记录 · 交接 旧库未记录" in line and
                "成员备注 旧库未记录" in line,
                f"构建 15 的 {action} 旧库统计异常")
        digests.append(line.rpartition(" · SHA-256 ")[2])
    require(digests == [snapshot.describe(restored / snapshot.DATABASE)["sha256"]] * 3,
            "构建 15 的备份、验证和还原摘要不一致")
    print("PASS build 15 snapshot · 旧库统计与还原一致", flush=True)


def check_rollback_cli(root, before, after, before_sha256, after_sha256, *, alias_before=False):
    report_script = Path(snapshot.__file__).with_name("rollback_diff.py")
    for side in ("a", "b"):
        old_copy, new_copy = before / side, after / side
        cli = [sys.executable, "-B", report_script]
        pins = ["--expect-sha256", before_sha256[side], after_sha256[side]]
        reversed_pair = subprocess.run([*cli, new_copy, old_copy, *pins],
                                       capture_output=True, text=True, timeout=20)
        require(reversed_pair.returncode == 2 and not reversed_pair.stdout and "SHA-256" in reversed_pair.stderr,
                f"{side} 端未拦截顺序颠倒的回退副本")
        report = subprocess.run([*cli, old_copy, new_copy, *pins],
                                capture_output=True, text=True, timeout=20)
        lines = report.stdout.splitlines()
        require(report.returncode == 1 and not report.stderr and lines
                and lines[0].startswith("升级后新增 1 单 · 缺少 0 单 · ")
                and lines[-1].startswith("待核对 · "), f"{side} 端回退比较未报告新增开发单")
        expected = ("成员备注新增 0 台 · 缺少 0 台 · 变化 1 台" if alias_before
                    else "旧库未记录成员备注，无法完整比较")
        require(expected in lines and "演练备注" not in report.stdout, f"{side} 端成员备注统计或脱敏异常")
        if side == "a":
            require("未确认共享事件 · 升级前 1 条 · 升级后 0 条" in lines,
                    "a 端回退比较未报告原评审确认变化")
        else:
            for phase in ("升级前", "升级后"):
                require(any(line.startswith(f"{phase}待发 1 单 · ") for line in lines),
                        f"b 端回退比较未保留{phase}待发原单")
    print("PASS rollback diff · 双端分别核对新单、未确认评审及待发原单", flush=True)

    for side in ("a", "b"):
        destination = root / f"pinned-{side}"
        wanted = before_sha256[side]
        for action in ("verify", "restore"):
            cli = [sys.executable, "-B", snapshot.__file__, action]
            output = [destination] if action == "restore" else []
            wrong = subprocess.run([*cli, after / side, *output, "--expect-sha256", wanted],
                                   capture_output=True, text=True, timeout=20)
            require(wrong.returncode == 1 and "另存的 SHA-256 不一致" in wrong.stderr
                    and not wrong.stdout and not destination.exists(), f"{side} 端 {action} 未拒绝选错的副本")
            right = subprocess.run([*cli, before / side, *output, "--expect-sha256", wanted],
                                   capture_output=True, text=True, timeout=20)
            require(right.returncode == 0 and not right.stderr and right.stdout.startswith(f"PASS {action} · ")
                    and right.stdout.strip().endswith(" · SHA-256 " + wanted),
                    f"{side} 端 {action} 未通过升级前另存的摘要核对")
        require(snapshot.digest(destination / snapshot.DATABASE) == wanted,
                f"{side} 端还原文件与升级前另存的摘要不符")
    print("PASS rollback digest · 双端匹配升级前摘要并拒绝误选升级后副本", flush=True)


def rehearse(root, previous):
    live, before, after = root / "live", root / "before", root / "after"
    before.mkdir()
    after.mkdir()
    key = base64.b64encode(os.urandom(32)).decode()
    repo = "fixture/demo"
    with paired(live, previous, key, allow=True) as (call, old):
        review = call("a", "context_publish", text="升级前评审").splitlines()[0].split("=")[1]
        task = call("a", "dev_submit", repository=repo, text="升级前原单")["taskId"]

    # Only stopped fixtures are changed. Model the receipt and outbox windows
    # explicitly: ordinary invitations cannot generate trusted sync traffic.
    revision = str(uuid.uuid4()).upper()
    before_sha256 = {}
    # Seed only the stopped fixtures. The invitation has no real trusted device.
    device = base64.b64encode(os.urandom(32)).decode("ascii")
    alias_before = None
    for side in ("a", "b"):
        with closing(sqlite3.connect(database(live, side))) as db:
            db.execute("PRAGMA wal_autocheckpoint=0")
            if side == "a":
                change = db.execute("UPDATE e SET p=1 WHERE i=?", (review,))
            else:
                change = db.execute("INSERT INTO development_pending SELECT s,i,? FROM development WHERE i=?",
                                    (revision, task))
            require(change.rowcount == 1, "未找到原单或评审")
            if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='member_alias'").fetchone():
                db.execute("INSERT INTO member_alias VALUES(?,?)", (device, "演练备注-旧-" + side))
            db.commit()
            require(Path(str(database(live, side)) + "-wal").stat().st_size > 32, "未生成 WAL")
            saved = snapshot.backup(database(live, side), before / side)
            before_sha256[side] = saved["sha256"]
            counts = saved["counts"]
            require(counts["development"] == 1 and counts["development_pending"] == int(side == "b")
                    and counts["unconfirmed"] == int(side == "a"), "备份遗漏 WAL 中的变更")
            if alias_before is None:
                alias_before = "member_alias" in counts
            require(counts.get("member_alias") == (1 if alias_before else None), "升级前双端成员备注统计不符")
    check_saved_orders(live, task, revision)
    original_review = check_saved_review(live, review, task, unconfirmed=True)
    print(f"PASS before · 构建 {old} · 原单 {task[:8]} · 未确认评审 1 · 待同步 1", flush=True)
    if old == 15:
        check_legacy_snapshot(root, database(live, "b"))

    # Exercise the same directory lock across Python and Swift in both directions.
    source = database(live, "a")
    with snapshot.exclusive_source(source):
        check_blocked_launch(live, key)
    with paired(live, APP, key) as (call, new):
        require(new > old, "当前构建必须高于旧构建")
        busy = root / "busy"
        try:
            snapshot.backup(source, busy)
        except ValueError as exc:
            require("收件箱正在使用" in str(exc) and not busy.exists(), "应用运行时未安全拦截备份")
        else:
            raise ValueError("应用运行时错误放行备份")
        try:
            snapshot.restore(before / "a", source.parent)
        except ValueError as exc:
            require("收件箱正在使用" in str(exc), "应用运行时未安全拦截还原")
        else:
            raise ValueError("应用运行时错误放行还原")
        snapshot.verify(before / "a")
        check_orders(call, task, require_replay=True)
        error = call("a", "receipt_recover", parentTaskId=review, refused=True)
        require("未开启" in error, "升级后应保持接单关闭")
    with paired(live, APP, key, allow=True) as (call, build):
        require(build == new, "升级过程中构建改变")
        require(call("a", "receipt_recover", parentTaskId=review).startswith("reviewId=" + review),
                "原评审回执未恢复")
        extra = call("a", "dev_submit", repository=repo, text="升级后新增")["taskId"]
        require(extra != task, "新旧单号相同")
        check_orders(call, task, extra, require_replay=True)
    check_saved_orders(live, task, revision, extra)
    check_saved_review(live, review, task, unconfirmed=False, baseline=original_review)
    after_sha256 = {}
    for side in ("a", "b"):
        with closing(sqlite3.connect(database(live, side))) as db:
            original = [("演练备注-旧-" + side,)] if alias_before else []
            require(db.execute("SELECT name FROM member_alias WHERE device=?", (device,)).fetchall() == original,
                    f"{side} 端升级后成员备注异常")
            db.execute("INSERT OR REPLACE INTO member_alias VALUES(?,?)", (device, "演练备注-新-" + side))
            db.commit()
        after_sha256[side] = snapshot.backup(database(live, side), after / side)["sha256"]
    print("PASS backup lock · 备份持锁时拒绝启动 · 应用运行时拒绝备份 · 独立副本可校验 · 退出后可备份", flush=True)
    print(f"PASS upgrade · 构建 {new} · 新单 {extra[:8]} · 原评审回执恢复 · 待同步版本保留", flush=True)
    check_rollback_cli(root, before, after, before_sha256, after_sha256, alias_before=alias_before)

    # Simulate an incompatible migration after both builds have been saved.
    # Neither the old app nor the recovery tool may overwrite this database.
    with closing(sqlite3.connect(database(live, "b"))) as db:
        db.execute("PRAGMA user_version=2")
    try:
        snapshot.backup(database(live, "b"), root / "unsupported")
    except ValueError as exc:
        require("版本" in str(exc) and not (root / "unsupported").exists(), "异常版本未安全拦截")
    else:
        raise ValueError("错误放行未来版本")

    # A bad copy must fail before creating even a partial destination.
    damaged = root / "damaged"
    shutil.copytree(after / "b", damaged)
    with (damaged / snapshot.DATABASE).open("r+b") as stream:
        stream.truncate(64)
    try:
        snapshot.restore(damaged, root / "rejected")
    except ValueError as exc:
        require("SHA-256" in str(exc) and not (root / "rejected").exists(), "受损副本未安全拦截")
    else:
        raise ValueError("错误放行受损副本")

    for copies, binary, expected, added, label in (
        (before, previous, old, None, "rollback"), (after, APP, new, extra, "reopen")
    ):
        restored = root / label
        restore_pair(copies, restored, key)
        with paired(restored, binary, key) as (call, build):
            require(build == expected, "恢复时运行版本不符")
            check_orders(call, task, added, require_replay=build == new)
            rows = call("b", "conversation_history", reviewId=review)
            require(len(rows) == 1 and rows[0]["text"] == "升级前评审", "原评审丢失或重复")
            state = call("b", "dev_status", taskId=task)
            require(state["syncPending"] and state["text"] == "升级前原单", "原单内容或同步标记变化")
        if alias_before or added is not None:
            for side in ("a", "b"):
                with closing(sqlite3.connect(database(restored, side).as_uri() + "?mode=ro", uri=True)) as db:
                    name = ("演练备注-旧-" if added is None else "演练备注-新-") + side
                    require(db.execute("SELECT device,name FROM member_alias").fetchall() == [(device, name)],
                            f"{side} 端重开后成员备注与对应版本不符")
        check_saved_orders(restored, task, revision, added)
        check_saved_review(restored, review, task, unconfirmed=added is None, baseline=original_review)
        print(f"PASS {label} · 构建 {build} · 开发单 {1 + int(added is not None)} · 待同步 1", flush=True)
    with closing(sqlite3.connect(database(live, "b").as_uri() + "?mode=ro", uri=True)) as db:
        require(db.execute("PRAGMA user_version").fetchone() == (2,), "恢复时覆盖了异常库")
    print("PASS restore lock · 运行中拒绝还原 · 还原期间拒绝启动 · 原子放入后新旧版分别重开")
    print("PASS upgrade rehearsal · 未来版本和损坏副本已拒绝 · 新旧数据分别恢复 · 仅临时普通邀请")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="用已核实的旧版应用与本仓库构建，在临时目录演练升级和回退")
    parser.add_argument("previous", type=Path, help="本机已有的旧版 .app 或其 CodexTeam 可执行文件")
    previous = parser.parse_args().previous.resolve()
    if previous.is_dir():
        previous = previous / "Contents/MacOS/CodexTeam"
    try:
        require(APP.is_file() and previous.is_file() and not previous.samefile(APP), "请先构建当前应用并指定不同的旧版")
        with tempfile.TemporaryDirectory(prefix="codex-team-upgrade-") as folder:
            rehearse(Path(folder).resolve(), previous)
    except (OSError, ValueError, KeyError, IndexError, RuntimeError, subprocess.SubprocessError, sqlite3.Error) as exc:
        sys.exit(f"未通过 · {exc}")
