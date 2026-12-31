"""Collect one local rollback comparison per role without exchanging backups."""
import argparse
import hashlib
from pathlib import Path
import re
import secrets
import sqlite3
import sys
import zlib


class InvalidInput(ValueError):
    """Only fixed diagnostics and validated role numbers may reach the console."""


class Parser(argparse.ArgumentParser):
    def error(self, message):
        # Unknown arguments can include paths, digests or an entire pasted message.
        raise InvalidInput("参数不符，请用 --help 核对轮次、角色及参数顺序")


def role_name(role):
    return "协调者" if role == 0 else f"成员 {role}"


def round_code(people, nonce):
    # Include only the three sources, in fixed order. A fresh nonce avoids
    # making the same source checkout identifiable across different rounds.
    prefix = f"rb2-{people}-{nonce}"
    tag = hashlib.sha256(prefix.encode("ascii"))
    folder = Path(__file__).resolve().parent
    try:
        for name in ("team_rollback.py", "rollback_diff.py", "history_snapshot.py"):
            data = (folder / name).read_bytes()
            tag.update(hashlib.sha256(data).digest())
    except OSError:
        raise InvalidInput("无法读取回退核对脚本，请确认三个源文件齐全且可读") from None
    return f"{prefix}-{tag.hexdigest()[:32]}"


def verify_round(code):
    if code.startswith("rb1-"):
        raise InvalidInput("旧轮次未核对脚本版本，请各端统一脚本后重新 start")
    match = re.fullmatch(r"rb2-([3-5])-([0-9a-f]{24})-[0-9a-f]{32}", code)
    if not match:
        raise InvalidInput("轮次码无效，请核对协调者本轮生成的完整代码")
    people = int(match[1])
    if code != round_code(people, match[2]):
        raise InvalidInput("本机脚本与轮次码不匹配，请核对完整轮次码和三份脚本，统一后重新 start")
    return people


def receipt(round_id, role, pending):
    # The checksum detects copying errors. It cannot authenticate the sender.
    body = f"{round_id}.{role}.{'review' if pending else 'ok'}"
    return f"{body}.{zlib.crc32(body.encode('ascii')):08x}"


def collect(round_id, people, codes):
    seen = {}
    for position, code in enumerate(codes, 1):
        match = re.fullmatch(r"([^.]+)\.([0-4])\.(ok|review)\.[0-9a-f]{8}", code)
        if not match or match[1] != round_id:
            raise InvalidInput(f"第 {position} 份回执格式错误或不属于本轮")
        role, pending = int(match[2]), match[3] == "review"
        if role >= people or code != receipt(round_id, role, pending):
            raise InvalidInput(f"第 {position} 份回执角色越界或复制不完整")
        if role in seen:
            raise InvalidInput(f"{role_name(role)} 回执重复，请核实来源")
        seen[role] = pending

    missing = [role_name(role) for role in range(people) if role not in seen]
    pending = [role_name(role) for role in range(people) if seen.get(role)]
    print(f"本轮已收 {len(seen)}/{people} 份回执")
    if missing:
        print("缺少回执 · " + "、".join(missing))
    if pending:
        print("需在原机核对 · " + "、".join(pending))
    if missing or pending:
        print("请暂停回退，核实各端记录后重新核对")
        return 1
    print("各角色本机比较均未发现差异 · 请另行确认设备、回执来源和备份时间，不能据此直接回退")
    return 0


def main(argv=None):
    parser = Parser(description="3–5 人团队回退前核对，备份与摘要留在原机", allow_abbrev=False)
    actions = parser.add_subparsers(dest="action", required=True)
    start = actions.add_parser("start", help="协调者按本机三份脚本生成本轮核对码")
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
            print(round_code(args.people, secrets.token_hex(12)))
            return 0
        people = verify_round(args.round_id)
        if args.action == "check":
            return collect(args.round_id, people, args.receipts)
        role = int(args.role)
        if role >= people or len(args.expect_sha256) != 1:
            raise InvalidInput("角色超出本轮人数或重复指定摘要")
        # Only open the backups after checking the round. Reject accidentally
        # imported helpers from another checkout as well as mid-run edits.
        import rollback_diff
        folder = Path(__file__).resolve().parent
        if (Path(rollback_diff.__file__).resolve() != (folder / "rollback_diff.py").resolve()
                or Path(rollback_diff.snapshot.__file__).resolve() != (folder / "history_snapshot.py").resolve()):
            raise InvalidInput("加载的核对脚本来自其他目录，请使用同一份源码")
        pending, lines = rollback_diff.compare(args.before, args.after, expected=args.expect_sha256[0])
        verify_round(args.round_id)
    except InvalidInput as error:
        print(error, file=sys.stderr)
        return 2
    except (ImportError, SyntaxError):
        print("无法加载回退核对脚本，请核实源码与 Python 环境", file=sys.stderr)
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
