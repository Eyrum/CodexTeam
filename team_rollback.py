"""Collect one local rollback comparison per role without exchanging backups."""
import argparse
from pathlib import Path
import re
import secrets
import sqlite3
import sys
import zlib

import rollback_diff


class InvalidInput(ValueError):
    """Only fixed diagnostics and validated role numbers may reach the console."""


class Parser(argparse.ArgumentParser):
    def error(self, message):
        # Unknown arguments can include paths, digests or an entire pasted message.
        raise InvalidInput("参数不符，请用 --help 核对轮次、角色及参数顺序")


def role_name(role):
    return "协调者" if role == 0 else f"成员 {role}"


def receipt(round_id, role, pending):
    # The checksum detects copying errors. It cannot authenticate the sender.
    body = f"{round_id}.{role}.{'review' if pending else 'ok'}"
    return f"{body}.{zlib.crc32(body.encode('ascii')):08x}"


def collect(round_id, people, codes):
    # Validate each receipt independently. A bad copy must not hide a later
    # review or supply a role that is otherwise missing.
    by_role = [[] for _ in range(people)]
    errors = []
    for position, code in enumerate(codes, 1):
        match = re.fullmatch(r"([^.]+)\.([0-9])\.(ok|review)\.[0-9a-f]{8}", code)
        if not match:
            errors.append(f"第 {position} 份回执格式错误")
            continue
        role, status = int(match[2]), match[3]
        if match[1] != round_id:
            errors.append(f"第 {position} 份回执不属于本轮")
        elif role >= people:
            errors.append(f"第 {position} 份回执角色越界")
        elif code != receipt(round_id, role, status == "review"):
            errors.append(f"第 {position} 份回执校验失败，请重新复制完整回执码")
        else:
            by_role[role].append((position, status))

    missing, pending = [], []
    for role, copies in enumerate(by_role):
        outcomes = {status for _, status in copies}
        if not copies:
            missing.append(role_name(role))
        if "review" in outcomes:
            pending.append(role_name(role))
        if len(copies) > 1:
            positions = "、".join(str(position) for position, _ in copies)
            conflict = "且结论冲突" if len(outcomes) > 1 else ""
            errors.append(f"{role_name(role)} 回执重复{conflict}（第 {positions} 份），请核实来源")

    notices = []
    if missing:
        notices.append("缺少回执 · " + "、".join(missing))
    if pending:
        notices.append("需在原机核对 · " + "、".join(pending))
    if errors or notices:
        notices.append("请暂停回退，核实各端记录后重新核对")
    if errors:
        raise InvalidInput("\n".join(errors + notices))
    print(f"本轮已收 {people - len(missing)}/{people} 份回执")
    if notices:
        print(*notices, sep="\n")
        return 1
    print("各角色本机比较均未发现差异 · 请另行确认设备、回执来源和备份时间，不能据此直接回退")
    return 0


def main(argv=None):
    parser = Parser(description="3–5 人团队回退前核对，备份与摘要留在原机", allow_abbrev=False)
    actions = parser.add_subparsers(dest="action", required=True)
    start = actions.add_parser("start", help="协调者生成本轮核对码")
    start.add_argument("people", choices=("3", "4", "5"), help="含协调者的总人数")
    record = actions.add_parser("record", allow_abbrev=False, help="在原机检查两个副本并输出回执")
    record.add_argument("round_id")
    record.add_argument("role", choices=tuple("01234"), help="协调者为 0，成员从 1 起")
    record.add_argument("before", type=Path, help="本机升级前备份目录")
    record.add_argument("after", type=Path, help="本机升级后备份目录")
    record.add_argument("--expect-sha256", action="append", required=True, nargs=2,
                        metavar=("BEFORE", "AFTER"), help="按顺序提供创建备份时另存的摘要")
    check = actions.add_parser("check", help="协调者按本轮核对码汇总各角色回执")
    check.add_argument("round_id")
    check.add_argument("receipts", nargs="*")
    try:
        args = parser.parse_args(argv)
        if args.action == "start":
            print(f"rb1-{args.people}-{secrets.token_hex(12)}")
            return 0
        match = re.fullmatch(r"rb1-([3-5])-[0-9a-f]{24}", args.round_id)
        if not match:
            raise InvalidInput("轮次码无效，请核对协调者本轮生成的完整代码")
        people = int(match[1])
        if args.action == "check":
            return collect(args.round_id, people, args.receipts)
        role = int(args.role)
        if role >= people or len(args.expect_sha256) != 1:
            raise InvalidInput("角色超出本轮人数或重复指定摘要")
        pending, lines = rollback_diff.compare(args.before, args.after, expected=args.expect_sha256[0])
    except InvalidInput as error:
        print(error, file=sys.stderr)
        return 2
    except (OSError, sqlite3.Error, ValueError, TypeError, KeyError, RecursionError):
        print("未生成回执，请在本机核对独立副本、顺序及另存的 SHA-256", file=sys.stderr)
        return 2

    # Only the receipt goes to stdout. Keep the detailed counts on this Mac.
    print(*lines, sep="\n", file=sys.stderr)
    print(role_name(role), "· 待核对" if pending else "· 已比较记录一致", file=sys.stderr)
    print(receipt(args.round_id, role, pending))
    return int(pending)


if __name__ == "__main__":
    sys.exit(main())
