#!/usr/bin/env python3
"""启动隔离的双机或多人验收。只连接已获授权、已配置非交互 SSH 的 Mac。"""

import argparse
import asyncio
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import signal
import stat
import subprocess
import sys
import tempfile
from uuid import UUID


HERE = Path(__file__).resolve().parent
LIMIT = 8192  # PairReceipt.byteLimit
TEAM_LIMIT = 4096  # TeamReceipt.byteLimit
FINAL = "全部 4 / 待办 0 / 待同步 0 / 关闭 4"
REMOTE_ERRORS = {
    21: "远端无法准备临时验收环境",
    22: "远端程序摘要或签名不符",
    23: "远端加入或协议检查失败，请检查 Bonjour、局域网授权及跨机条件",
    24: "远端未生成唯一有效的本轮回执",
    25: "远端验收超时",
    255: "SSH 连接失败，请使用已授权、主机密钥已知且可非交互登录的别名",
}


class Failed(Exception):
    pass


def target(value):
    if not re.fullmatch(r"(?:[a-zA-Z0-9_][a-zA-Z0-9_.-]*@)?[a-zA-Z0-9_][a-zA-Z0-9_.-]*", value):
        raise argparse.ArgumentTypeError("请使用 SSH 别名、主机名或 用户名@主机名")
    return value


def ssh_command(peer, team=None):
    script = (HERE / "pair_auto_join.sh").read_text(encoding="utf-8")
    command = "/bin/bash -c " + shlex.quote(script)
    if team is not None:
        command += " team " + " ".join(shlex.quote(str(number)) for number in team)
    return [
        "/usr/bin/ssh", "-T", "-oBatchMode=yes", "-oStrictHostKeyChecking=yes",
        "-oUpdateHostKeys=no", "-oClearAllForwardings=yes", "-oForwardAgent=no",
        "-oForwardX11=no", "-oPermitLocalCommand=no", "-oControlPath=none", "-oConnectTimeout=12",
        "-oServerAliveInterval=10", "-oServerAliveCountMax=3",
        "--", target(peer), command,
    ]


def local_env(folder, box, receipts):
    return dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=str(folder), CODEX_HOME=str(folder),
                TMPDIR=str(folder), TEAM_BOX=str(box), PAIR_RECEIPTS=str(receipts),
                TEAM_RECEIPTS=str(receipts))


async def launch(command, payload, *, env=None, remote=False, receipt_limit=LIMIT):
    read_fd, write_fd = os.pipe()
    with os.fdopen(read_fd, "rb", buffering=0) as read_pipe, os.fdopen(write_fd, "wb", buffering=0) as write_pipe:
        output = asyncio.StreamReader(limit=65536)
        loop = asyncio.get_running_loop()
        transport, _ = await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(output), read_pipe)
        try:
            process = await asyncio.create_subprocess_exec(
                *command, stdin=subprocess.PIPE, stdout=write_pipe, stderr=subprocess.DEVNULL,
                env=env, start_new_session=True,
            )
            write_pipe.close()
            try:
                # SSH retains stdin so a disconnect can stop the remote role.
                process.stdin.write(payload)
                if not remote:
                    process.stdin.close()
                limit = receipt_limit if remote else 65536
                try:
                    await output.readexactly(limit + 1)
                except asyncio.IncompleteReadError as end:
                    data = end.partial
                else:
                    raise Failed("验收输出超出限制")
                if not process.stdin.is_closing():
                    process.stdin.transport.abort()
                status = await process.wait()
                if status:
                    if remote:
                        raise Failed(REMOTE_ERRORS.get(status, "远端启动失败"))
                    raise Failed("本机协议检查失败，请确认局域网授权、设备和连接状态")
                return data
            finally:
                if not process.stdin.is_closing():
                    process.stdin.transport.abort()
                if process.returncode is None or not output.at_eof():
                    # A descendant can hold stdout after the group leader has exited.
                    try:
                        os.killpg(process.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                await process.wait()
        finally:
            transport.close()


def remote_frame(program):
    return (hashlib.sha256(program).hexdigest().encode("ascii") + b"\n",
            f"{len(program)}\n".encode("ascii") + program)


async def run_jobs(jobs, timeout):
    loop = asyncio.get_running_loop()
    controller = asyncio.current_task()
    stopping = False

    def stop():
        nonlocal stopping
        if not stopping:
            stopping = True
            controller.cancel()

    previous = {sig: signal.getsignal(sig) for sig in (signal.SIGTERM, signal.SIGHUP)}
    for sig in previous:
        loop.add_signal_handler(sig, stop)
    # Preserve launch order and use only local role labels, never SSH targets.
    tasks = {asyncio.create_task(job): role for role, job in jobs.items()}
    try:
        done, pending = await asyncio.wait(tasks, timeout=timeout, return_when=asyncio.FIRST_EXCEPTION)
        failures = []
        for task, role in tasks.items():
            if task not in done:
                continue
            error = task.exception()
            if isinstance(error, Failed):
                failures.append(f"{role} · {error}")
            elif isinstance(error, (OSError, ValueError, subprocess.SubprocessError)):
                failures.append(f"{role} · 无法启动或读取验收进程")
            elif error is not None:
                raise error
        if failures:
            raise Failed("；".join(failures))
        if pending:
            waiting = "、".join(role for task, role in tasks.items() if task in pending)
            raise Failed(f"自动验收超时 · 未结束的角色：{waiting}")
        return [task.result() for task in tasks]
    finally:
        for task in tasks:
            task.cancel()
        try:
            await asyncio.gather(*tasks, return_exceptions=True)
        finally:
            for sig, handler in previous.items():
                loop.remove_signal_handler(sig)
                signal.signal(sig, handler)


async def run_roles(binary, peer, folder, records):
    mode = "lan" if peer else "local"
    box = folder / "box"
    box.mkdir(mode=0o700)
    env = local_env(folder, box, records)
    key = base64.b64encode(os.urandom(32)) + b"\n"
    if peer:
        digest, body = remote_frame(binary.read_bytes())
        join = launch(ssh_command(peer), digest + key + body, remote=True)
    else:
        join = launch([binary, "join", mode, box], key, env=env)
    host = launch([binary, "host", mode, box], key, env=env)
    a, b = await run_jobs({"A": host, "B": join}, 390 if peer else 120)
    if peer:
        save_remote(records, b)
    label = "双机局域网协议" if peer else "本机双进程（非双机）"
    for role, output in ([("A", a)] if peer else [("A", a), ("B", b)]):
        marker = f"[{role}] PASS {label} · {mode} · 14 步 · {FINAL} · "
        if not output.splitlines() or not output.splitlines()[-1].startswith(marker.encode()):
            raise Failed(f"{role} · 本机验收进程缺少完成标记")


async def run_team_roles(binary, peers, count, folder, records):
    mode = "lan" if peers else "local"
    box = folder / "box"
    box.mkdir(mode=0o700)
    env = local_env(folder, box, records)
    keys = [base64.b64encode(os.urandom(32)) + b"\n" for _ in range(count)]
    if len(set(keys)) != count:
        raise Failed("无法生成独立的临时验收码")
    if peers:
        digest, body = remote_frame(binary.read_bytes())
        commands = [ssh_command(peer, (count, slot)) for slot, peer in enumerate(peers, 1)]
        members = [launch(command, digest + key + body, remote=True, receipt_limit=TEAM_LIMIT)
                   for command, key in zip(commands, keys)]
    else:
        members = [launch([binary, "member", mode, box, str(count), str(slot)], key, env=env)
                   for slot, key in enumerate(keys, 1)]
    coordinator = launch([binary, "coordinator", mode, box, str(count), "0"], b"".join(keys), env=env)
    jobs = {"协调者": coordinator}
    jobs.update({f"成员 {slot}": job for slot, job in enumerate(members, 1)})
    _, *outputs = await run_jobs(jobs, 510 if peers else 120)
    return collect_team(records, outputs if peers else [], count, mode)


def local_receipt(path, limit):
    # Check the opened file, not a path that can change before the read.
    # A stray FIFO must not hang the controller after its role timer stops.
    invalid = "本机回执异常，请检查文件类型、大小及读取期间是否变化"
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as source:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode) or not 0 < info.st_size <= limit:
                raise Failed(invalid)
            raw = source.read(limit + 1)
            current = path.lstat()
            if (len(raw) != info.st_size or not os.path.samestat(info, current)
                    or info.st_size != current.st_size or info.st_mtime_ns != current.st_mtime_ns):
                raise Failed(invalid)
            return raw
    except OSError:
        raise Failed(invalid) from None


def collect_team(records, remote_records, count, mode):
    local_paths = list(records.iterdir())
    if (len(local_paths) != (1 if mode == "lan" else count + 1)
            or len(remote_records) != (count if mode == "lan" else 0)):
        raise Failed("多人验收缺少角色回执或包含额外回执")

    def parse(raw):
        if not 0 < len(raw) <= TEAM_LIMIT:
            raise Failed("多人回执大小异常")
        try:
            record = json.loads(raw)
            run = str(UUID(record["run"])).upper()
            slot = record["slot"]
            if (record["run"] != run or record["mode"] != mode or type(record["count"]) is not int
                    or record["count"] != count or type(slot) is not int or not 0 <= slot <= count):
                raise Failed("多人验收的轮次、模式、人数或角色不符")
            if slot == 0 and record["summary"]["distinctBoots"] != (count + 1 if mode == "lan" else 1):
                raise Failed("多人验收的不同启动会话数不符")
        except (KeyError, TypeError, ValueError, AttributeError, RecursionError):
            raise Failed("多人回执格式异常") from None
        role = "coordinator" if slot == 0 else f"member-{slot}"
        return run, slot, f"team-{run}-{role}.json"

    local = {}
    for path in local_paths:
        run, slot, filename = parse(local_receipt(path, TEAM_LIMIT))
        if path.name != filename or slot in local:
            raise Failed("本机多人回执角色异常")
        local[slot] = run
    if 0 not in local or any(run != local[0] for run in local.values()):
        raise Failed("本机多人回执缺少协调者或混用了不同轮次")

    received = []
    for expected, raw in enumerate(remote_records, 1):
        run, slot, filename = parse(raw)
        if run != local[0] or slot != expected:
            raise Failed("远端多人回执与本轮分配的成员不符")
        received.append((filename, raw))
    for filename, raw in received:
        with (records / filename).open("xb") as file:
            file.write(raw)
    return local[0]


def save_remote(records, raw):
    # Associate the bytes from SSH with B, never with a filename supplied by B.
    local = list(records.iterdir())
    if len(local) != 1 or not 0 < len(raw) <= LIMIT:
        raise Failed("两端未各返回一份回执")
    try:
        first = json.loads(local_receipt(local[0], LIMIT))
        second = json.loads(raw)
        run = str(UUID(first["run"])).upper()
        if first["role"] != "A" or second["role"] != "B" or first["run"] != second["run"]:
            raise Failed("双机角色或轮次不一致")
        for record in (first, second):
            if record["mode"] != "lan" or record["distinctBoots"] != [2, 2]:
                raise Failed("未通过双机局域网判定")
    except (KeyError, TypeError, ValueError, AttributeError, RecursionError):
        raise Failed("双机回执格式异常") from None
    with (records / f"pair-{run}-B.json").open("xb") as file:
        file.write(raw)


def pair_report(records, peer, destination):
    # Pin the expected verifier output to this run before launching Swift.
    files = list(records.glob("pair-*-A.json"))
    if len(files) != 1 or files[0].is_symlink() or not files[0].is_file():
        raise Failed("缺少唯一的 A 端回执")
    try:
        with files[0].open("rb") as source:
            raw = source.read(LIMIT + 1)
        if len(raw) > LIMIT:
            raise Failed("A 端回执过大")
        record = json.loads(raw)
        run = str(UUID(record["run"])).upper()
        build = record["build"]
        mode = "lan" if peer else "local"
        if (record["role"] != "A" or record["mode"] != mode or record["run"] != run
                or files[0].name != f"pair-{run}-A.json" or not re.fullmatch("[0-9]+", build)):
            raise Failed("A 端回执的角色、模式、轮次或构建不符")
        labels = ("01", "08a", "10a", "11a")
        points = [point for point in record["points"] if point["label"] in labels]
        ids = [point["prefix"] for point in points]
        if (tuple(point["label"] for point in points) != labels or len(set(ids)) != 4
                or not all(re.fullmatch("[0-9A-F]{8}", prefix) for prefix in ids)):
            raise Failed("双端验收的四张模拟单编号异常")
    except (KeyError, TypeError, ValueError, AttributeError, RecursionError):
        raise Failed("A 端回执格式异常") from None
    kind = "双机局域网记录一致 · 现场仍需人工核对" if peer else "本机回环记录一致 · 双机待验"
    lines = ["已另存 2 份脱敏 JSON · 临时记录已保留"] if destination else []
    return lines + [f"{kind} · 构建 {build} · 轮次 {run} · 14 步 · 26 个检查点",
                    f"T1–T4 {' / '.join(ids)} · 重连和评审回执一致 · {FINAL}"]


def verify(binary, records, peer, destination):
    # Swift checks canonical bytes, build, session counts, role-specific
    # expectations, all checkpoints, and agreement between the two receipts.
    env = local_env(records.parent, records.parent / "box", records)
    expected = pair_report(records, peer, destination)
    command = [binary, "verify-pair", records]
    if destination:
        env["CODEXTEAM_RECEIPT_DESTINATION"] = str(destination)
        command.append("--save")
    result = subprocess.run(command, env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=20)
    if result.returncode or result.stdout.decode("utf-8", errors="replace").splitlines() != expected:
        raise Failed("双端回执未通过完整核对或另存失败")
    label = "双机局域网自动验收" if peer else "本机双进程自测（未执行跨机）"
    print(f"PASS {label} · 14 步 · 26 个检查点 · {FINAL}", flush=True)
    if destination:
        print("已另存两份本轮脱敏回执")


def verify_team(binary, records, mode, count, run, destination, *, build):
    env = local_env(records.parent, records.parent / "box", records)
    command = [binary, "verify-team", records]
    if destination:
        env["CODEXTEAM_RECEIPT_DESTINATION"] = str(destination)
        command.append("--save")
    result = subprocess.run(command, env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=20)
    lines = result.stdout.decode("utf-8", errors="replace").splitlines()
    copies = f"已另存 {count + 1} 份脱敏 JSON · 临时记录已保留"
    if destination and lines and lines[0] == copies:
        lines.pop(0)
    elif destination:
        raise Failed("未能另存全部多人回执")
    if mode == "lan":
        kind = "多机局域网记录一致 · 现场仍需人工核对"
        label = "多机局域网自动验收"
        boots = count + 1
    else:
        kind = "本机回环记录一致 · 多机待验"
        label = "本机多人自测"
        boots = 1
    report = (rf"{re.escape(kind)} · 构建 {re.escape(build)} · 轮次 {re.escape(run)}"
              rf" · {count} 名成员 · 启动会话 {boots}")
    summary = (r"交接 ([0-9A-F]{8}) → ([0-9A-F]{8}) → ([0-9A-F]{8})"
               rf" · 回执前后 {count - 1}/{count} → {count}/{count} · 已归档"
               rf" · 成员 {count} 退出 · 保留 {count - 1} 条连接")
    handoff = re.fullmatch(summary, lines[1]) if len(lines) == 4 else None
    if (result.returncode or not handoff or len(set(handoff.groups())) != 3
            or not re.fullmatch(report, lines[0])
            or lines[2] != "重连启动会话复核 · 进度补发与验收回执两端记录一致"):
        raise Failed("多人回执未通过完整核对")
    # TeamSession.Phase.acceptance interrupts one member. All the others must reply.
    interrupted_slot = 1 if count == 2 else 3
    responders = "、".join(str(slot) for slot in range(1, count + 1) if slot != interrupted_slot)
    if lines[3] != f"验收回执中断期间 · 成员 {responders} 的响应记录与协调者一致":
        raise Failed("验收回执中断期间的响应成员不符，请核对本轮各成员记录")
    print(f"PASS {label} · {count} 名成员 · 启动会话 {boots} · 已验收 {count}/{count} · 交接 2 次 · 已归档",
          flush=True)
    if destination:
        print(f"已另存 {count + 1} 份本轮脱敏回执")


def interrupted(_signal, _frame):
    raise KeyboardInterrupt


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("peer", nargs="?", type=target, help="已同意本轮测试及回传脱敏回执的 B 端 SSH 别名")
    mode.add_argument("--team", nargs="+", type=target, metavar="成员", help="2–4 台已授权成员 Mac 的 SSH 目标")
    mode.add_argument("--self-test", action="store_true", help="仅在本机运行自测")
    parser.add_argument("--members", type=int, choices=range(2, 5), metavar="2–4",
                        help="多人本机自测的成员数，不含协调者，仅与 --self-test 一起使用")
    parser.add_argument("--save", type=Path, help="可选，在本机新建目录保存整轮回执")
    args = parser.parse_args()
    if args.members and not args.self_test:
        parser.error("--members 仅与 --self-test 一起使用")
    if args.team:
        if not 2 <= len(args.team) <= 4:
            parser.error("--team 需要 2–4 个 SSH 目标")
        if len({peer.lower() for peer in args.team}) != len(args.team):
            parser.error("--team 的 SSH 目标必须互不相同")
    count = len(args.team) if args.team else args.members
    # Also unwind TemporaryDirectory if a scheduler stops the synchronous
    # signature, verification or save step outside the async role window.
    for sig in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, interrupted)
    os.umask(0o077)
    try:
        destination = args.save.expanduser().absolute() if args.save else None
        if destination and (os.path.lexists(destination) or not destination.parent.is_dir()):
            raise Failed("请指定尚不存在的回执目录，且上级目录已存在")
        binary = HERE / "CodexTeamPair"
        if binary.is_symlink() or not binary.is_file():
            raise Failed("缺少同目录的验收程序，请使用自动验收包或 ./build.sh --test-pair-auto")
        subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "--all-architectures", binary],
                       stdin=subprocess.DEVNULL, capture_output=True, check=True, timeout=15)
        version = subprocess.check_output([binary, "--version"], stdin=subprocess.DEVNULL,
                                          stderr=subprocess.DEVNULL, timeout=10).decode().strip()
        if not re.fullmatch(r"CodexTeamPair [A-Za-z0-9.+-]+ [0-9]+", version):
            raise Failed("验收程序版本无效")
        label = "多机局域网验收" if args.team else "双机局域网验收" if args.peer else "本机自测"
        print(f"开始{label} · {version}", flush=True)
        with tempfile.TemporaryDirectory(prefix="pair-auto-") as work:
            folder = Path(work).resolve()
            records = folder / "records"
            records.mkdir(mode=0o700)
            if count:
                run = asyncio.run(run_team_roles(binary, args.team, count, folder, records))
                verify_team(binary, records, "lan" if args.team else "local", count, run, destination,
                            build=version.split()[-1])
            else:
                asyncio.run(run_roles(binary, args.peer, folder, records))
                verify(binary, records, args.peer, destination)
    except Failed as error:
        sys.exit(f"FAIL · {error}")
    except (asyncio.TimeoutError, subprocess.TimeoutExpired):
        sys.exit("FAIL · 自动验收超时")
    except (OSError, ValueError, subprocess.SubprocessError):
        sys.exit("FAIL · 无法读取或启动验收程序，请检查文件、签名和系统权限")
    except (KeyboardInterrupt, asyncio.CancelledError):
        sys.exit("FAIL · 已停止")


if __name__ == "__main__":
    main()
