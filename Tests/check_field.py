"""Review the completeness of one local Markdown checklist, never its evidence."""
import argparse
import os
import re
import stat
import sys


ITEMS = ("物理设备", "项目分工", "授权与撤销", "评审与交付", "GitHub PR", "Codeup MR",
         "Codeup CI", "断线恢复", "成员退出", "升级", "回退")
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


def audit(text):
    lines = [line.strip() for line in text.splitlines()]
    if lines.count("# Codex Team 现场核对清单") != 1:
        raise ValueError
    metadata = [line for line in lines if line.startswith("验收程序 ")]
    if len(metadata) != 1:
        raise ValueError
    match = re.fullmatch(r"验收程序 .+（构建 [0-9]+） · 日期 (.*?) · 项目代号 (.*?) · 复核人代号 (.*)", metadata[0])
    if not match:
        raise ValueError
    issues = [name + "待填写" for name, value in zip(("日期", "项目代号", "复核人代号"), match.groups())
              if not filled(value.strip())]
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
        if result != "通过":
            issues.append(name + " · " + (result if result in ("失败", "待验") else "结论无效"))
        if result in ("失败", "通过") and not filled(reference):
            issues.append(name + "缺记录号")
    return issues


def main(args=None):
    parser = argparse.ArgumentParser(description="离线检查多人菜单 6 的 Markdown 填写情况，不读取证据原件")
    parser.add_argument("sheet", help="本机内部清单文件")
    options = parser.parse_args(args)
    try:
        issues = audit(read_sheet(options.sheet))
    except (OSError, ValueError):
        print("无法检查，请提供一份菜单 6 原格式的 UTF-8 清单，使用不超过 256 KiB 的常规文件。", file=sys.stderr)
        return 2
    for issue in issues:
        print("需复核 ·", issue)
    if not issues:
        print("11 项均填写通过并附有记录号。")
    print("仅检查填写情况，未验证证据、人员身份或现场结果。")
    return int(bool(issues))


if __name__ == "__main__":
    sys.exit(main())
