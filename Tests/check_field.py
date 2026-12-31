"""Review the completeness of one local Markdown checklist, never its evidence."""
import argparse
import os
import re
import stat
import sys


# Keep the offline checker standalone. Tests compare against the Swift template.
ITEMS = {
    "物理设备": "3–5 人及各自的 Mac、构建与包摘要、各端实际结果",
    "项目分工": "真实任务、领取人、开发与测试结果、交接和关闭回执",
    "授权与撤销": "各成员的项目范围、额度、撤销后拒绝新请求",
    "评审与交付": "原单、差异、评审、修复后提交、验收及两端记录",
    "GitHub PR": "任务、作者、来源与目标、提交、基准和可见 CI",
    "Codeup MR": "本人权限、任务、作者、分支、源提交及目标基准",
    "Codeup CI": "对应源版本、检查明细、重跑和验收前复核结果",
    "断线恢复": "实际断网时间、重连前后计数、补发无重复、其他成员可继续",
    "成员退出": "专用配对撤销、其他连接保留、替换设备隔离",
    "升级": "独立备份、旧版到新版、钥匙串与原主题、待同步和评审",
    "回退": "保留新版副本、旧版独立还原、原单与进度、重启接单关闭",
}
LIMIT = 256 * 1024
HEADER = ["现场项目", "需核实的记录", "结论", "记录号"]


def read_sheet(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as source:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or not 0 < info.st_size <= LIMIT:
            raise ValueError
        raw = source.read(LIMIT + 1)
        if len(raw) != info.st_size:
            raise ValueError
        return raw.decode("utf-8-sig")


def filled(value):
    return any(char.isalnum() for char in value) and value not in ("待填", "待验", "暂无", "无")


def lan_issues(lines, roles, metadata_row, first_row, expected_code=None):
    # Mirror TeamReceipt.fieldChecklist. Roles include the coordinator.
    members = roles - 1
    interrupted = 1 if members == 2 else 3
    responders = "、".join(str(i) for i in range(1, roles) if i != interrupted)
    expected = [
        f"多机局域网 · {roles} 份角色记录一致 · 启动会话 {roles} · 请当面核实设备与各端结果",
        f"模拟单回执前后 {members-1}/{members} → {members}/{members} · 成员 {members} 退出后保留 {members-1} 条连接",
        f"验收回执中断期间 · 成员 {responders} 的响应记录与协调者一致",
    ]
    headers = [index for index, line in enumerate(lines)
               if line.startswith(("多机局域网", "本机回环", "同机 Bonjour", "未载入多人记录"))]
    # Accept the block only above the table, but reject duplicates anywhere.
    if (len(headers) != 1 or not lines[headers[0]].startswith("多机局域网")
            or headers[0] <= metadata_row or headers[0] + len(expected) > first_row):
        return ["请提供唯一的多机局域网演练摘要"]
    start = headers[0]
    issues = []
    prefixes = ("多机局域网", "模拟单回执前后", "验收回执中断期间")
    for offset, label in enumerate(("角色数或启动会话", "回执数或成员退出", "响应成员")):
        index = start + offset
        if (index >= len(lines) or lines[index] != expected[offset]
                or sum(line.startswith(prefixes[offset]) for line in lines) != 1):
            issues.append("多机局域网演练 · " + label + "不符")
    if expected_code is not None:
        position = start + len(expected)
        if (position >= first_row or lines[position] != "演练核对码 " + expected_code
                or sum(line.startswith("演练核对码") for line in lines) != 1):
            issues.append("演练核对码缺失、重复或不符，请用菜单 6 重新核对本轮记录")
    return issues


def audit(text, *, lan_roles=None, expected_build=None, expected_code=None):
    lines = [line.strip() for line in text.splitlines()]
    if lines.count("# Codex Team 现场核对清单") != 1:
        raise ValueError
    metadata = [line for line in lines if line.startswith("验收程序 ")]
    if len(metadata) != 1:
        raise ValueError
    match = re.fullmatch(r"验收程序 [^（）]+（构建 ([1-9][0-9]*)） · 日期 (.*?) · 项目代号 (.*?) · 复核人代号 (.*)", metadata[0])
    if not match:
        raise ValueError
    issues = [name + "待填写" for name, value in zip(("日期", "项目代号", "复核人代号"), match.groups()[1:])
              if not filled(value.strip())]
    if expected_build is not None and match[1] != expected_build:
        issues.append("验收程序构建号与预期不符")
    rows = []
    first_row = None
    for index, line in enumerate(lines):
        if "|" in line:
            if first_row is None:
                first_row = index
            if not line.startswith("|") or index != first_row + len(rows):
                raise ValueError
            if not line.endswith("|") or line.count("|") != 5:
                raise ValueError
            rows.append([cell.strip() for cell in line[1:-1].split("|")])
    if len(rows) < 2 or rows[0] != HEADER or not all(re.fullmatch(r":?-{3,}:?", cell) for cell in rows[1]):
        raise ValueError
    if expected_code is not None and lan_roles is None:
        raise ValueError
    if lan_roles is not None:
        issues.extend(lan_issues(lines, lan_roles, lines.index(metadata[0]), first_row, expected_code))
    by_name = {}
    for name, requirement, result, reference in rows[2:]:
        if name not in ITEMS:
            raise ValueError
        by_name.setdefault(name, []).append((requirement, result, reference))
    for name in ITEMS:
        entries = by_name.get(name, [])
        if len(entries) != 1:
            issues.append(name + ("重复" if entries else "缺行"))
            continue
        requirement, result, reference = entries[0]
        if not requirement:
            issues.append(name + "缺核对内容")
        elif requirement != ITEMS[name]:
            issues.append(name + " · 核对内容与模板不符")
        if result != "通过":
            issues.append(name + " · " + (result if result in ("失败", "待验") else "结论无效"))
        if result in ("失败", "通过") and not filled(reference):
            issues.append(name + "缺记录号")
    return issues


def main(args=None):
    parser = argparse.ArgumentParser(description="离线检查多人菜单 6 的 Markdown 填写情况，不读取证据原件", allow_abbrev=False)
    parser.add_argument("sheet", help="本机内部清单文件")
    parser.add_argument("--expect-lan-roles", type=int, choices=(3, 4, 5), action="append",
                        help="要求多机局域网演练摘要与预期角色数一致，含协调者")
    parser.add_argument("--expect-build", action="append", help="核对本次演练约定的验收程序构建号")
    parser.add_argument("--expect-lan-code", action="append", help="对照菜单 6 从本轮完整局域网记录重新生成的演练核对码")
    options = parser.parse_args(args)
    builds = options.expect_build
    if builds and (len(builds) != 1 or not re.fullmatch(r"[1-9][0-9]*", builds[0])):
        parser.error("--expect-build 只能指定一次，请填写无前导零的正整数")
    if options.expect_lan_roles and len(options.expect_lan_roles) != 1:
        parser.error("请只指定一次 --expect-lan-roles")
    roles = options.expect_lan_roles[0] if options.expect_lan_roles else None
    build = builds[0] if builds else None
    code = None
    if options.expect_lan_code:
        code = options.expect_lan_code[0]
        match = re.fullmatch(r"lan1-([1-9][0-9]{0,8})-([3-5])-[0-9a-f]{32}", code)
        if len(options.expect_lan_code) != 1 or not match:
            parser.error("请只指定一次 --expect-lan-code，完整复制菜单 6 的演练核对码")
        if (build and build != match[1]) or (roles and roles != int(match[2])):
            parser.error("演练核对码与指定的构建号或角色数冲突")
        build, roles = match[1], int(match[2])
    try:
        issues = audit(read_sheet(options.sheet), lan_roles=roles, expected_build=build, expected_code=code)
    except (OSError, ValueError):
        print("无法检查，请提供一份菜单 6 原格式的 UTF-8 清单，使用不超过 256 KiB 的常规文件。", file=sys.stderr)
        return 2
    for issue in issues:
        print("需复核 ·", issue)
    if not issues:
        print("11 项均填写通过并附有记录号。")
    if roles:
        print("局域网摘要仅核对清单文字，未读取原始角色记录。")
    print("仅检查填写情况，未验证证据、人员身份或现场结果。")
    return int(bool(issues))


if __name__ == "__main__":
    sys.exit(main())
