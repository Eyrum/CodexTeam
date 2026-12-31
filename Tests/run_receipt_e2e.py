"""Exercise the standalone acceptance menus with real localhost receipts."""

import argparse
from functools import partial
import hashlib
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
from uuid import uuid4


LAUNCHERS = {"pair": "双机验收.command", "team": "多人验收.command"}
CHECKLIST = "# Codex Team 现场核对清单"
ROLE_ERRORS = ("请补交", "记录重复", "记录内容不同")


def require(condition, label):
    if not condition:
        raise RuntimeError(label)


def snapshot(folder):
    files = {}
    for path in folder.iterdir():
        info = path.lstat()
        content = path.read_bytes() if stat.S_ISREG(info.st_mode) else None
        files[path.name] = (info.st_mode, info.st_mtime_ns, content)
    return files


def receipt_bytes(folder):
    return {file.name: file.read_bytes() for file in folder.iterdir()}


def run_menu(exercise, kit, kind, *replies, timeout=10):
    return subprocess.run(
        ["/bin/bash", kit / LAUNCHERS[kind]],
        input="\n".join(map(str, replies)) + "\n",
        capture_output=True, text=True, encoding="utf-8",
        cwd=exercise, env=dict(os.environ, TMPDIR=str(exercise)), timeout=timeout,
    )


def success(result, label):
    require(result.returncode == 0, f"{label}应成功（退出码 {result.returncode}）")
    return result.stdout


def failure(result, label, private, *messages):
    require(result.returncode == 1, f"{label}应返回退出码 1")
    require(all(message in result.stderr for message in messages), f"{label}的错误提示不符")
    output = result.stdout + result.stderr
    require(all(value not in output for value in private), f"{label}暴露了记录细节")
    require(CHECKLIST not in output, f"{label}错误生成了现场清单")
    return result.stderr


def role_of(record):
    if "role" in record:
        return f"{record['role']} 端"
    slot = record["slot"]
    return "协调者" if slot == 0 else f"成员 {slot}"


def check_single(menu, kind, file, record):
    report = success(menu(kind, 5, file), "检查单份记录")
    suffix = f" · {record['count']} 名成员" if kind == "team" else ""
    line = (
        f"单份记录 · 整轮待验 · 构建 {record['build']} · 轮次 {record['run']}"
        f" · {role_of(record)}{suffix} · 本机回环"
    )
    require(report.splitlines()[-1:] == [line], "单份记录的角色、构建、轮次或模式不符")


def check_checklist(output, version, build, private, *details):
    require(CHECKLIST in output, "缺少现场核对清单")
    require(f"验收程序 {version}（构建 {build}）" in output, "现场清单的构建或版本不符")
    rows = [line for line in output.splitlines() if line.startswith("| ")][2:]
    require(len(rows) == 11 and all(line.endswith(" | 待验 | |") for line in rows), "现场项目应全部待验")
    require(all(detail in output for detail in details), "现场清单的演练结果不符")
    require(all(value not in output for value in private), "现场清单暴露了记录细节")


def check_field_cli(exercise, output, build, *, roles=None, lan_code=None):
    # Only synthetic copies in the disposable workspace receive test verdicts.
    template = output[output.index(CHECKLIST):]
    filled = template.replace("____", "fixture").replace("| 待验 | |", "| 通过 | fixture-01 |")
    sheet = exercise / "fixture.md"
    cases = [
        (template, 1, "物理设备 · 待验", None),
        (filled, 0, "11 项均填写通过并附有记录号", None),
        (filled.replace(f"（构建 {build}）", f"（构建 {build}0）", 1), 1, "构建号与预期不符", None),
        (filled.replace("、撤销后拒绝新请求", "", 1), 1, "授权与撤销 · 核对内容与模板不符", None),
        (filled.replace("现场项目", "未知列", 1), 2, "无法检查", None),
    ]
    if lan_code:
        require(template.count("演练核对码 " + lan_code) == 1, "核对码与本轮角色记录不符")
        changed = lan_code[:-1] + ("1" if lan_code[-1] == "0" else "0")
        cases.extend([
            (template, 1, "物理设备 · 待验", roles),
            (filled, 0, "11 项均填写通过并附有记录号", roles),
            (filled.replace(lan_code, changed), 1, "演练核对码缺失、重复或不符", roles),
            (filled, 1, "角色数或启动会话不符", 3 if roles != 3 else 4),
            (filled.replace("的响应记录", "的其他记录", 1), 1, "响应成员不符", roles),
            (filled + "\n本机回环 · 混入\n", 1, "唯一的多机局域网演练摘要", roles),
        ])
    elif roles:
        require("演练核对码" not in template, "非局域网清单不应带核对码")
        cases.append((filled, 1, "唯一的多机局域网演练摘要", roles))
    for text, status, marker, expected_roles in cases:
        sheet.write_text(text, encoding="utf-8")
        args = ["--expect-lan-roles", str(expected_roles)] if expected_roles else []
        if lan_code and expected_roles == roles:
            args.extend(["--expect-lan-code", lan_code])
        result = subprocess.run(
            [sys.executable, "-I", "-B", Path(__file__).with_name("check_field.py"), sheet, "--expect-build", str(build), *args],
            cwd=exercise, capture_output=True, encoding="utf-8", timeout=10,
        )
        require(result.returncode == status and marker in (result.stderr if status == 2 else result.stdout),
                f"现场清单检查结果不符，预期退出码 {status}")
        require(not lan_code or lan_code not in result.stdout + result.stderr, "核对结果泄露演练核对码")
        if text == template:
            require(result.stdout.count(" · 待验") == 11, "现场清单必须保留全部待验项")
        if expected_roles:
            require("未读取原始角色记录" in result.stdout and
                    ("11 项均填写通过" in result.stdout) == (status == 0), "现场摘要误报或缺少范围提示")
        if status != 2:
            require("未验证证据" in result.stdout, "填写核对缺少证据范围提示")
        require(sheet.read_text(encoding="utf-8") == text, "填写核对改变了清单")


def encoded(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode()


def replace_field(data, key, old, new):
    prefix = encoded(key) + b":"
    before = prefix + encoded(old)
    require(before in data, f"测试副本缺少预期字段 {key}")
    return data.replace(before, prefix + encoded(new))


def changed_prefix(data, record, original_prefixes):
    collection = "points" if "role" in record else "jobs"
    original = record[collection][0]["prefix"]
    replacement = uuid4().hex[:8].upper()
    while replacement in original_prefixes:
        replacement = uuid4().hex[:8].upper()
    return replace_field(data, "prefix", original, replacement), replacement


def check_invalid_inspection(exercise, menu, kind, path, data, record, private):
    folder = exercise / "单份异常"
    folder.mkdir()
    renamed = folder / "改成其他角色.JSON"
    renamed.write_bytes(data)
    (folder / "旁边的损坏记录.json").write_bytes(b"{")
    check_single(menu, kind, renamed, record)

    other = "team" if kind == "pair" else "pair"
    failure(menu(other, 5, renamed), "选错单份检查入口", private, "待验")
    invalid = {
        "旧构建": replace_field(data, "build", record["build"], f"old-{record['build']}"),
        "未知字段": b'{"extra":true,' + data[1:],
        "重复字段": b'{"mode":"local",' + data[1:],
        "超长文件": b" " * 8193,
    }
    if kind == "team":
        jobs = record["jobs"]
        invalid.update({
            "缺少接续单": replace_field(data, "jobs", jobs, jobs[:-1]),
            "单据次序颠倒": replace_field(data, "jobs", jobs, jobs[::-1]),
            "混入其他成员单据": replace_field(data, "jobs", jobs, [dict(jobs[0], member=2), *jobs[1:]]),
        })
    for label, content in invalid.items():
        (folder / f"{label}.json").write_bytes(content)
    (folder / "符号链接.json").symlink_to(path)
    (folder / "目录.json").mkdir()
    os.mkfifo(folder / "管道.json", 0o600)

    before = snapshot(folder)
    for file in folder.iterdir():
        if file != renamed and file.name != "旁边的损坏记录.json":
            failure(
                menu(kind, 5, file), file.stem, (*private, file.name), "待验",
            )
    require(snapshot(folder) == before, "单份检查改动了副本")
    solo = exercise / "只留一份"
    solo.mkdir()
    shutil.copyfile(renamed, solo / renamed.name)
    failure(menu(kind, 4, solo), "整轮只留一份", private, "待验", "请补交")


def write_case(exercise, label, contents):
    folder = exercise / label
    folder.mkdir()
    for index, content in enumerate(contents):
        (folder / f"副本 {index}.JSON").write_bytes(content)
    return folder


def check_round_failures(
    exercise, menu, save_failure, kind, original, entries, private, prefixes, previous_member,
):
    roles = [role_of(record) for _, record in entries]
    data = [file.read_bytes() for file, _ in entries]
    renamed = write_case(exercise, "改名并反序", data[::-1])
    require(
        success(menu(kind, 4, renamed), "改名并反序") == original,
        "整轮核对因改名或顺序改变",
    )
    if kind == "team":
        missing = roles[0:1] + roles[-1:]
        kept = data[1:-1]
        conflict_index = 1
    else:
        missing = roles[1:]
        kept = data[:1]
        conflict_index = 0
    all_roles = "、".join(roles)
    missing_roles = "、".join(missing)
    first_path, first_record = entries[0]
    first = data[0]
    round_error = "混用了不同轮次" if kind == "team" else "两端轮次或模式不一致"
    conflict, conflict_prefix = changed_prefix(data[conflict_index], entries[conflict_index][1], prefixes)
    other_run = str(uuid4()).upper()
    cases = [
        ("缺交", kept, (f"请补交「{missing_roles}」",)),
        ("重复兼缺交", data[:-1] + [first], (f"请补交「{roles[-1]}」", f"「{roles[0]}」的记录重复")),
        ("全部角色重复", data + data, (f"「{all_roles}」的记录重复",)),
        ("同角色内容冲突", data + [conflict], (f"「{roles[conflict_index]}」的记录内容不同", "保留全部原件")),
        ("不同轮次", data + [replace_field(first, "run", first_record["run"], other_run)], (round_error,)),
        ("旧构建混入", data + [replace_field(first, "build", first_record["build"], "old")], ("构建",)),
        ("损坏记录混入", data + [b'{"damaged":'], ("记录格式无效",)),
        ("空目录", [], ("请放入同一轮的原始 JSON 记录",)),
        ("记录超量", [first] * (5 if kind == "pair" else 11), ("记录过多",)),
    ]
    if previous_member is not None:
        previous_run = json.loads(previous_member)["run"]
        mixed = replace_field(previous_member, "run", previous_run, first_record["run"])
        cases.append(("人数不同", data + [mixed], (round_error,)))

    conflict_file = exercise / "单独可读的冲突副本.json"
    conflict_file.write_bytes(conflict)
    check_single(menu, kind, conflict_file, entries[conflict_index][1])
    for label, contents, diagnostics in cases:
        directory = write_case(exercise, label, contents)
        before = snapshot(directory)
        hidden = (*private, *before, conflict_prefix, other_run)
        error = failure(menu(kind, 4, directory), label, hidden, "待验", *diagnostics)
        if label in {"不同轮次", "旧构建混入", "损坏记录混入", "空目录", "记录超量", "人数不同"}:
            require(all(marker not in error for marker in ROLE_ERRORS), f"{label}错误推断了角色")
        if kind == "team":
            field_error = failure(menu(kind, 6, directory), f"现场清单 · {label}", hidden, "待验")
            require(field_error == error, f"{label}的清单与整轮错误不一致")
        require(snapshot(directory) == before, f"{label}的副本被核对改动")
        if label in {"缺交", "同角色内容冲突", "不同轮次"}:
            save_failure(directory, exercise / "失败后不应创建", hidden, "待验")
    require(success(menu(kind, 4, first_path.parent), "重新核对原件") == original, "补齐原件后结果变化")


def assert_save_failure(exercise, binary, kind, source, target, private, reason):
    before = snapshot(exercise)
    source_before = snapshot(source)
    result = subprocess.run(
        [binary, f"verify-{kind}", source, "--save"],
        capture_output=True, text=True, encoding="utf-8", cwd=exercise,
        env=dict(os.environ, CODEXTEAM_RECEIPT_DESTINATION=str(target)), timeout=10,
    )
    failure(result, "另存失败", private, reason)
    require("已另存" not in result.stdout, "另存失败仍报告成功")
    require(snapshot(exercise) == before and snapshot(source) == source_before, "另存失败改动了目标或原件")


def check_save_destinations(exercise, save_failure, source, private):
    directory = exercise / "已有目录"
    directory.mkdir()
    sentinel = directory / "保留目标"
    sentinel.write_bytes(b"keep")
    file = exercise / "已有文件"
    file.write_bytes(b"keep")
    link = exercise / "已有链接"
    link.symlink_to(directory, target_is_directory=True)
    for target in (directory, file, link, "相对路径", exercise / "缺少上级目录" / "子目录"):
        save_failure(source, target, private, "未另存")
        require(sentinel.read_bytes() == b"keep", "另存失败改动了已有目录内容")


def check_local_round(exercise, binary, kind, count, previous_member):
    menu = partial(run_menu, exercise, binary.parent)
    save_failure = partial(assert_save_failure, exercise, binary, kind)
    saved = exercise / "另存记录 副本"
    requested_save = kind == "pair" or count == 4
    destination = saved if requested_save else ""
    replies = (3, count, destination) if kind == "team" else (3, destination)
    exercise_result = menu(kind, *replies, timeout=None)
    if exercise_result.returncode:
        for line in exercise_result.stderr.splitlines():
            if line.startswith("FAIL "):
                print(line, flush=True)
    report = success(exercise_result, "本机演练")
    if kind == "pair":
        for role in ("A", "B"):
            require(f"[{role}] 传输中断后自动恢复 · 三项接收因连接中断关闭" in report.splitlines(),
                    "缺少两端的传输中断与授权记录")
        print("PASS E2E pair transport · 两端连接中断、三项授权关闭与自动重连", flush=True)
    sources = list(exercise.glob("CodexTeam-Records.*" if kind == "team" else "CodexTeam-PairRecords.*"))
    require(len(sources) == 1, "本机演练未留下唯一原件目录")
    source = sources[0]
    before = snapshot(source)
    names = sorted(source.iterdir())
    expected = count + 1 if kind == "team" else 2
    require(len(names) == expected, "本机演练生成的记录数量不符")
    entries = [(file, json.loads(file.read_bytes())) for file in names]
    roles = ["协调者"] + [f"成员 {slot}" for slot in range(1, count + 1)] if kind == "team" else ["A 端", "B 端"]
    require([role_of(record) for _, record in entries] == roles, "本机演练生成的角色不符")
    record = entries[0][1]
    require(
        all(item["mode"] == "local" and item["run"] == record["run"] for _, item in entries),
        "本机演练的记录模式或轮次不符",
    )
    collection = "jobs" if kind == "team" else "points"
    prefixes = {item["prefix"] for _, receipt in entries for item in receipt[collection]}
    private = (str(exercise), record["run"], *prefixes, *before, '{"')
    verified = success(menu(kind, 4, source), "整轮核对")
    pending = "多机待验" if kind == "team" else "双机待验"
    require(
        f"本机回环记录一致 · {pending} · 构建 {record['build']} · 轮次 {record['run']}" in verified,
        "整轮核对的构建、模式或轮次不符",
    )
    expected_summary = (
        f"回执前后 {count-1}/{count} → {count}/{count} · 已归档 · 成员 {count} 退出 · 保留 {count-1} 条连接"
        if kind == "team" else "14 步 · 26 个检查点"
    )
    require(expected_summary in verified and expected_summary in report, "演练汇总缺少预期检查点")
    process_pass = "同机多进程（非多机）" if kind == "team" else "本机双进程（非双机）"
    require(report.count(f"] PASS {process_pass}") == expected, "部分验收进程缺少通过标记")
    paths = [source]
    if requested_save:
        require(f"已另存 {expected} 份脱敏 JSON" in report, "缺少另存数量提示")
        require(receipt_bytes(saved) == receipt_bytes(source), "另存副本与本轮原件不同")
        require(stat.S_IMODE(saved.stat().st_mode) == 0o700, "另存目录权限不符")
        require(all(stat.S_IMODE(file.stat().st_mode) == 0o600 for file in saved.iterdir()), "另存文件权限不符")
        require(success(menu(kind, 4, saved), "整轮重读另存副本") == verified, "另存副本核对结果不同")
        paths.append(saved)
        saved_before = snapshot(saved)
    else:
        require("已另存" not in report and not saved.exists(), "跳过另存后仍生成副本")
    for directory in paths:
        for file, receipt in entries:
            check_single(menu, kind, directory / file.name, receipt)
    if kind == "team":
        field = success(menu(kind, 6, paths[-1]), "现场清单")
        responders = "、".join(str(i) for i in range(1, count + 1) if i != (1 if count == 2 else 3))
        check_checklist(
            field, record["version"], record["build"], private,
            f"本机回环 · {expected} 份角色记录一致 · 启动会话 1 · 仍需跨机演练",
            f"回执前后 {count-1}/{count} → {count}/{count} · 成员 {count} 退出后保留 {count-1} 条连接",
            f"成员 {responders} 的响应记录与协调者一致",
        )
        blank = success(menu(kind, 6, ""), "空白现场清单")
        check_checklist(blank, record["version"], record["build"], private, "未载入多人记录")
        check_field_cli(exercise, field, record["build"], roles=expected)
        check_field_cli(exercise, blank, record["build"], roles=expected)
        # Synthetic copies test Swift menu 6 -> Python CLI compatibility only.
        # Original local receipts are checked again below and stay unchanged.
        for mode in ("bonjour", "lan"):
            copies = []
            for path, receipt in entries:
                data = replace_field(path.read_bytes(), "mode", "local", mode)
                if mode == "lan" and receipt["slot"] == 0:
                    data = replace_field(data, "distinctBoots", 1, expected)
                copies.append(data)
            directory = write_case(exercise, f"fixture-{mode}", copies)
            simulated = success(menu(kind, 6, directory), "合成演练摘要")
            code = None
            if mode == "lan":
                # Receipts are already in canonical JSON. Check the Swift code
                # independently using the complete set ordered by member slot.
                ordered = sorted(copies, key=lambda data: json.loads(data)["slot"])
                digest = hashlib.sha256(b"[" + b",".join(ordered) + b"]").hexdigest()[:32]
                code = f"lan1-{record['build']}-{expected}-{digest}"
            check_field_cli(exercise, simulated, record["build"], roles=expected, lan_code=code)
        print(f"PASS E2E field roles · {expected} 份角色 · 合成摘要与菜单一致，非实机结论", flush=True)
        print(f"PASS E2E field CLI · {count} 名成员 · 待验、模拟填写与格式错误", flush=True)
    check_round_failures(
        exercise, menu, save_failure, kind, verified, entries, private, prefixes, previous_member,
    )
    if requested_save:
        first = entries[0][0]
        check_invalid_inspection(exercise, menu, kind, first, first.read_bytes(), record, private)
        check_save_destinations(exercise, save_failure, source, private)
    require(snapshot(source) == before, "核对前后的原件内容或修改时间不同")
    if requested_save:
        require(snapshot(saved) == saved_before, "核对前后的另存副本内容或修改时间不同")
    print(f"PASS E2E {kind} receipt round · {expected} 份角色记录 · 物理设备待验", flush=True)
    return names[1].read_bytes()


def run_controller(command, kit, timeout):
    with subprocess.Popen(command, cwd=kit, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, encoding="utf-8") as process:
        try:
            stdout, stderr = process.communicate(timeout=timeout)
        except (subprocess.TimeoutExpired, KeyboardInterrupt):
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
            raise
        return subprocess.CompletedProcess(command, process.returncode, stdout, stderr)


def check_automatic(workspace, binary, kind, count):
    # Exercise the same controller and Swift verifier as LAN runs. A local
    # result must never be labelled as a successful two-machine run.
    kit = workspace / f"auto-{count}"
    kit.mkdir(mode=0o700)
    shutil.copy2(binary, kit / "CodexTeamPair")
    for name in ("run_pair_auto.py", "pair_auto_join.sh"):
        shutil.copy2(Path(__file__).with_name(name), kit / name)
    saved = workspace / f"自动验收 副本 {count}"
    command = [sys.executable, "-I", "-B", kit / "run_pair_auto.py", "--self-test", "--save", saved]
    if kind == "team":
        command.extend(["--members", str(count)])
    result = run_controller(command, kit, 150)
    report = success(result, "自动验收脚本本机自测")
    require("PASS 双机" not in report and "PASS 多机" not in report, "回环误报为跨机通过")
    records = [json.loads(f.read_bytes()) for f in saved.iterdir()]
    require(len(records) == count + 1 and len({row["run"] for row in records}) == 1 and
            all(row["mode"] == "local" for row in records), "自动验收回执缺失或模式不符")
    if kind == "team":
        require(f"PASS 本机多人自测 · {count} 名成员 · 启动会话 1" in report and
                sorted(row["slot"] for row in records) == list(range(count + 1)) and
                all(row["count"] == count and row["pending"] == 0 for row in records),
                "多人角色或待同步数量不符")
        coordinator = next(row for row in records if row["slot"] == 0)
        summary = coordinator["summary"]
        require(summary["distinctBoots"] == 1 and summary["beforeACK"] == count - 1 and
                summary["afterACK"] == count and summary["archived"] is True and
                summary["retained"] == list(range(1, count)) and len(coordinator["jobs"]) == count + 2,
                "多人交接、回执或退出结果不符")
    else:
        require("PASS 本机双进程自测" in report and sorted(row["role"] for row in records) == ["A", "B"] and
                all(row["distinctBoots"] == [1, 1] and len(row["points"]) == 26 for row in records),
                "双机回执不完整")
    before = snapshot(saved)
    duplicate = run_controller(command, kit, 10)
    require(duplicate.returncode == 1 and "请指定尚不存在的回执目录" in duplicate.stderr and
            snapshot(saved) == before, "自动验收未明确拒绝覆盖已有记录")
    print(f"PASS E2E {kind} auto · {count} 名成员 · 本机模式、完整回执与拒绝覆盖", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("kind", choices=("pair", "team"))
    args = parser.parse_args()
    binary = args.binary.resolve(strict=True)
    try:
        with tempfile.TemporaryDirectory(prefix="receipt-e2e-") as workspace:
            previous_member = None
            for count in ((2, 3, 4) if args.kind == "team" else (1,)):
                exercise = Path(workspace).resolve() / f"{args.kind}-{count}"
                exercise.mkdir(mode=0o700)
                previous_member = check_local_round(exercise, binary, args.kind, count, previous_member)
                check_automatic(Path(workspace).resolve(), binary, args.kind, count)
    except (OSError, RuntimeError, subprocess.TimeoutExpired) as error:
        parser.exit(1, f"FAIL E2E {args.kind} receipts · {error}\n")
    print(f"PASS E2E {args.kind} receipts", flush=True)


if __name__ == "__main__":
    main()
