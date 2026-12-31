"""Export one scoped snapshot or compare redacted inbox pairs offline."""
import argparse
import hashlib
import hmac
import json
import os
import re
import stat
import subprocess
import sys
import unicodedata
from uuid import UUID, uuid4

if __package__:
    from . import check_inbox
else:
    import check_inbox


FORMAT = "CodexTeam.inbox.2"
RECOVERY_FORMAT = "CodexTeam.inbox.3"
LIMIT = 1024 * 1024
STATES = {"sending", "pending", "approved", "claimed", "rejected", "submitted",
          "blocked", "completed", "cancelled"}


def encoded(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode("ascii")


def require(valid, message="记录格式无效，请保留原文件并重新导出"):
    if not valid:
        raise ValueError(message)


def digest(value):
    return isinstance(value, str) and re.fullmatch("[0-9a-f]{64}", value) is not None


def locator(run, task):
    # Local lookup only. The exchange file keeps its existing topic-scoped labels.
    data = f"CodexTeam/inbox/item/1|{str(run).upper()}|{task}"
    return hashlib.sha256(data.encode("ascii")).hexdigest()


def validate(record):
    require(isinstance(record, dict) and set(record) == {
        "format", "round", "topic", "side", "pair", "state", "overlap", "jobs"})
    require(record["format"] != "CodexTeam.inbox.1",
            "旧文件仅含状态，请双方用构建 48 或更新版本重新导出")
    require(record["format"] in (FORMAT, RECOVERY_FORMAT) and record["side"] in ("A", "B"))
    recovery = record["format"] == RECOVERY_FORMAT
    require(not recovery or record["state"] == "ready")
    require(digest(record["round"]) and digest(record["topic"]))
    require((record["state"] == "ready" and digest(record["pair"])) or
            (record["state"] == "waiting" and record["pair"] is None))
    jobs = record["jobs"]
    require(isinstance(jobs, dict))
    for key, row in jobs.items():
        require(digest(key) and isinstance(row, dict))
        fields = {"direction", "state", "accepted", "closed", "sync"}
        if recovery:
            fields.update(("progress", "dialogue"))
            require(digest(row.get("progress")) and digest(row.get("dialogue")),
                    "进度或问答核对值无效，请重新导出")
        if record["state"] == "ready" and row.get("state") == "submitted":
            fields.update(("delivery", "reviews"))
            require(digest(row.get("delivery")) and digest(row.get("reviews")),
                    "交付或评审核对值无效，请重新导出")
        require(set(row) == fields)
        state, accepted, closed = row["state"], row["accepted"], row["closed"]
        require(row["direction"] in ("incoming", "outgoing") and state in STATES)
        require(row["sync"] in ("pending", "conflict", None))
        require(type(accepted) is bool and type(closed) is bool)
        # Mirror DevLifecycle.validReview, including closed non-deliveries.
        if state in ("submitted", "completed"):
            require(not closed or accepted)
        elif state in ("rejected", "blocked", "cancelled"):
            require(not accepted)
        else:
            require(not accepted and not closed)
        require(state != "sending" or row["direction"] == "outgoing")
    conflicts = sum(row["sync"] == "conflict" for row in jobs.values())
    require(type(record["overlap"]) is int and 0 <= record["overlap"] <= conflicts)


def snapshot(project, conversation, side, round_id):
    try:
        run = UUID(round_id)
        require(run.version == 4 and str(run) == round_id.lower())
    except ValueError:
        raise ValueError("请用 uuidgen 生成一次性核对轮次，双方使用同一值") from None
    status, probe, rows, *_ = check_inbox.checked_lists(project, conversation, str(run))
    require(status["trusted"] and probe and probe["state"] in ("waiting", "ready"),
            "请使用支持同步的可信连接并绑定同一主题")
    ready = probe["state"] == "ready"
    require((isinstance(probe.get("deliveries"), dict) if ready else "deliveries" not in probe),
            "交付核对回执异常，请检查构建版本和绑定")
    deliveries = dict(probe.get("deliveries", {}))
    require("recovery" not in probe or (ready and isinstance(probe["recovery"], dict)),
            "进度与问答核对回执异常，请检查构建版本和绑定")
    recovery = dict(probe["recovery"]) if "recovery" in probe else None

    # Domain-separated labels for this round only. The shared round value,
    # topic names, original UUIDs and local binding revision stay off disk.
    def tag(*parts):
        return hmac.digest(run.bytes, encoded([FORMAT, *parts]), "sha256").hex()

    names = [unicodedata.normalize("NFC", name.strip()) for name in (project, conversation)]
    topic = tag("topic", *names)
    jobs = {}
    local = []
    for row in rows:
        task = str(UUID(row["taskId"])).upper()
        key = tag("job", topic, task)
        require(key not in jobs, "同一主题存在重复单号")
        require(all(row.get(field) in (None, "true") for field in ("accepted", "closed")))
        jobs[key] = dict(direction=row["direction"], state=row["state"], sync=row.get("sync"),
                         accepted=row.get("accepted") == "true", closed=row.get("closed") == "true")
        item = locator(run, task)
        if recovery is not None:
            tags = recovery.pop(item, None)
            require(isinstance(tags, dict) and set(tags) == {"progress", "dialogue"},
                    "缺少完整的进度与问答核对值，请核对原单")
            jobs[key].update(tags)
        if ready and row["state"] == "submitted":
            tags = deliveries.pop(item, None)
            require(isinstance(tags, dict) and set(tags) == {"delivery", "reviews"},
                    "缺少完整的交付与评审核对值，请核对原单")
            jobs[key].update(tags)
        local.append((key[:12], task[:8]))
    require(not deliveries, "交付核对回执与清单不符，请重新导出")
    require(not recovery, "进度与问答核对回执与清单不符，请重新导出")
    version = RECOVERY_FORMAT if recovery is not None else FORMAT
    record = dict(format=version, side=side, round=tag("round"), topic=topic,
                  pair=probe.get("pairTag"), state=probe["state"], overlap=probe["overlap"], jobs=jobs)
    validate(record)
    return record, local


def save(record, path):
    validate(record)
    raw = encoded(record)
    require(len(raw) <= LIMIT, "清单超过 1 MiB，请保留原单并人工核对")
    # Keep incomplete writes out of the final JSON path. Both names use the
    # same directory descriptor even if the parent is renamed during export.
    folder, name = os.path.split(os.fsdecode(path))
    require(name not in ("", ".", ".."), "请指定新的清单文件名")
    parent = os.open(folder or ".", os.O_RDONLY | os.O_DIRECTORY)
    cleaned = True
    try:
        stage = ".CodexTeam-" + uuid4().hex + ".tmp"
        fd = os.open(stage, os.O_CREAT | os.O_EXCL | os.O_RDWR, 0o600, dir_fd=parent)
        original = None

        def staged_file_present():
            if original is None:
                return False
            try:
                return os.path.samestat(original, os.stat(stage, dir_fd=parent, follow_symlinks=False))
            except FileNotFoundError:
                return False

        try:
            with os.fdopen(fd, "w+b") as output:
                original = os.fstat(fd)
                output.write(raw)
                output.flush()
                os.fsync(fd)
                output.seek(0)
                require(output.read(LIMIT + 1) == raw, "写入后内容不符，未导出清单")
                require(staged_file_present(), "临时文件已变化，请重新导出")
                # Creating a hard link fails if another export won the name.
                try:
                    os.link(stage, name, src_dir_fd=parent, dst_dir_fd=parent, follow_symlinks=False)
                except FileExistsError:
                    raise
                except OSError:
                    raise ValueError("无法保存完整清单，请换用支持硬链接的可写本机目录") from None
        finally:
            try:
                if staged_file_present():
                    os.unlink(stage, dir_fd=parent)
            except OSError:
                # Leave the original export result intact when cleanup fails.
                cleaned = False
    finally:
        os.close(parent)
    return cleaned


def load(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as source:
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and 0 < info.st_size <= LIMIT)
        raw = source.read(LIMIT + 1)
    record = json.loads(raw)
    # Reject duplicate keys, extra fields and rewritten encodings.
    require(len(raw) == info.st_size and raw == encoded(record))
    validate(record)
    return record


def differences(first, second):
    for record in (first, second):
        validate(record)
    require(first["side"] != second["side"], "缺少另一端记录，请分别提供 A 和 B")
    require(first["format"] == second["format"], "清单版本不同，请双方用同一版本重新导出")
    a, b = (first, second) if first["side"] == "A" else (second, first)
    require(a["round"] == b["round"], "核对轮次不同，请双方重新导出")
    require(a["topic"] == b["topic"], "项目或主题不同，请核对原绑定")
    issues = []
    for item in (a, b):
        if item["state"] != "ready":
            issues.append(item["side"] + " 端仍在等待对方绑定")
    ready = a["state"] == b["state"] == "ready"
    if ready:
        require(a["pair"] == b["pair"], "两份记录来自不同绑定，请核对原设备并重新导出")
    for item in (a, b):
        if item["overlap"]:
            issues.append(f"{item['side']} 端有 {item['overlap']} 张冲突单同时待发")
    keys = a["jobs"].keys() | b["jobs"].keys()
    if not keys:
        issues.append("双方均无可核对的开发单")
    for key in sorted(keys):
        left, right = a["jobs"].get(key), b["jobs"].get(key)
        reasons = []
        for side, row in (("A", left), ("B", right)):
            if row is None:
                reasons.append(side + " 端缺单")
            elif row["sync"] is not None:
                reasons.append(side + (" 端有冲突" if row["sync"] == "conflict" else " 端待回执"))
        if left and right:
            if left["direction"] == right["direction"]:
                reasons.append("两端方向相同")
            for field, name in (("state", "状态"), ("accepted", "验收"), ("closed", "关闭")):
                if left[field] != right[field]:
                    reasons.append(name + "不一致")
            if a["format"] == RECOVERY_FORMAT:
                for field, name in (("progress", "进度"), ("dialogue", "问答")):
                    if left[field] != right[field]:
                        reasons.append(name + "不一致")
            if ready and left["state"] == right["state"] == "submitted":
                for field, name in (("delivery", "交付记录"), ("reviews", "评审记录")):
                    if left[field] != right[field]:
                        reasons.append(name + "不一致")
        if reasons:
            issues.append(key[:12] + " · " + "、".join(reasons))
    return issues


def pair_summary(record):
    count = sum(row["state"] == "submitted" for row in record["jobs"].values())
    prefix = f"两份收件箱记录一致 · {len(record['jobs'])} 单"
    result = f"PR/MR 交付与评审记录一致 {count} 单" if count else "无 PR/MR 交付"
    if record["format"] == RECOVERY_FORMAT:
        return f"{prefix} · 进度和问答记录一致 · {result}"
    legacy = result if count else "仅核对状态，" + result
    return f"{prefix} · {legacy} · 未核对进度和问答"


def recovery_counts(records):
    """Summarize one validated pair without exposing task or binding identifiers."""
    for record in sorted(records, key=lambda item: item["side"]):
        jobs = record["jobs"].values()
        closed = sum(row["closed"] for row in jobs)
        conflicts = sum(row["sync"] == "conflict" for row in jobs)
        # A conflict hides a pending revision in the row. The export retains
        # only the intersection size, so never attribute overlap to a task.
        overlap = record["overlap"]
        pending = sum(row["sync"] == "pending" for row in jobs) + overlap
        yield (f"{record['side']} 端 · 全部 {len(jobs)} · 已关闭 {closed} · 待同步 {pending + conflicts - overlap}"
               f"（待发 {pending} · 冲突 {conflicts} · 重叠 {overlap}）")


def count_issues(records, total, closed):
    issues = []
    for item in sorted(records, key=lambda entry: entry["side"]):
        jobs = item["jobs"]
        actual_closed = sum(row["closed"] for row in jobs.values())
        if (len(jobs), actual_closed) != (total, closed):
            issues.append(f"{item['side']} 端预期共 {total} 单、关闭 {closed} 单，"
                          f"实际共 {len(jobs)} 单、关闭 {actual_closed} 单")
    return issues


def compare_many(paths, expected, baselines=None):
    """Group by full round, using short tags only for the local report."""
    require(2 <= expected <= 4 and 1 <= len(paths) <= 16,
            "请选择 2–4 组，每组 A、B 各一份，最多检查 16 份清单")
    by_position = {}
    if baselines is not None:
        require(len(baselines) == expected, "请为每组清单各指定一份基线")
        for position, total, closed in baselines:
            require(1 <= position <= len(paths), "基线文件位置超出输入范围")
            require(position not in by_position, "基线文件位置重复")
            require(0 <= closed <= total, "预期总数和关闭数不能为负，关闭数不能超过总数")
            by_position[position] = (total, closed)
    groups = {}
    invalid = []
    for index, path in enumerate(paths, 1):
        try:
            record = load(path)
        except (OSError, ValueError, TypeError, RecursionError, KeyError):
            invalid.append(str(index))
            continue
        groups.setdefault(record["round"], []).append((index, record))
    if invalid:
        raise ValueError(f"第 {'、'.join(invalid)} 份清单无法读取或格式无效，请检查原始文件")
    details = []
    valid = 0
    if len(groups) != expected:
        details.append(f"应有 {expected} 个独立轮次，实际 {len(groups)} 个，请核对选择范围")
    for index, (run, group) in enumerate(sorted(groups.items()), 1):
        label = f"第 {index} 组 · 轮次 {run[:12]} · "
        problems = []
        sources = []
        for side in ("A", "B"):
            positions = [str(number) for number, item in group if item["side"] == side]
            count = len(positions)
            if positions:
                sources.append(side + " 端第 " + "、".join(positions) + " 份")
            if not count:
                problems.append(f"缺少 {side} 端清单")
            elif count > 1:
                problems.append(f"轮次重复，{side} 端有 {count} 份清单")
        compared = False
        if not problems:
            try:
                problems = differences(*(item for _, item in group))
                compared = True
            except ValueError as error:
                problems = [str(error)]
        if by_position:
            counts = [by_position[number] for number, _ in group if number in by_position]
            if len(counts) != 1:
                problems.append("同一轮次基线重复" if counts else "本轮缺少基线")
            else:
                problems.extend(count_issues((item for _, item in group), *counts[0]))
        # Report argument positions once per affected round, never local paths.
        if problems or len(groups) != expected:
            details.append(label + "输入位置 · " + "，".join(sources))
        if not problems:
            valid += 1
            details.append(label + pair_summary(group[0][1]))
        elif compared:
            details.extend(label + line for line in recovery_counts(item for _, item in group))
        details.extend(label + "待核对 · " + problem for problem in problems)
    matched = len(groups) == expected and valid == expected
    summary = (f"{expected} 组清单分别一致" if matched else f"待核对 · {len(groups)} 个轮次中 {valid} 组一致")
    return matched, [summary, *details]


def main():
    parser = argparse.ArgumentParser(description="双端收件箱核对，导出时只读本机，比较时仅使用文件")
    commands = parser.add_subparsers(dest="command", required=True)
    export = commands.add_parser("export")
    export.add_argument("project")
    export.add_argument("topic")
    export.add_argument("side", choices=("A", "B"))
    export.add_argument("round")
    export.add_argument("file")
    compare = commands.add_parser("compare", allow_abbrev=False)
    compare.add_argument("first")
    compare.add_argument("second")
    compare.add_argument("--expect-counts", action=check_inbox.StoreOnce, nargs=2, type=int, metavar=("TOTAL", "CLOSED"),
                         help="分别核对 A、B 两端恢复前记下的总单数和已关闭单数")
    batch = commands.add_parser("compare-many", allow_abbrev=False, help="按独立轮次核对 2–4 组连接的清单")
    batch.add_argument("expected", type=int, choices=(2, 3, 4), help="预期组数")
    batch.add_argument("files", nargs="+", help="各组的 A、B 清单，顺序不限")
    batch.add_argument("--expect-counts", action="append", nargs=3, type=int,
                       metavar=("POSITION", "TOTAL", "CLOSED"),
                       help="每组指定一份文件的位置（从 1 开始）、恢复前总单数和关闭数")
    args = parser.parse_args()
    if args.command == "export":
        record, local = snapshot(args.project, args.topic, args.side, args.round)
        if not save(record, args.file):
            print("目标清单已生成，但目录中的临时副本未能清理，请核对本次导出目录", file=sys.stderr)
        print(f"已导出 {args.side} 端 {len(local)} 单 · {record['state']} · 仅交换 JSON 文件")
        for label, prefix in local:
            print(label, "· 本机单号前缀", prefix)
        return 0
    if args.command == "compare-many":
        matched, lines = compare_many(args.files, args.expected, args.expect_counts)
        for line in lines:
            print(line)
        print("仅反映导出时的记录，成员身份、平台提交和 CI 仍需独立核对")
        return 0 if matched else 1
    if args.expect_counts is not None:
        total, closed = args.expect_counts
        require(0 <= closed <= total, "预期总数和关闭数不能为负，关闭数不能超过总数")
    first, second = load(args.first), load(args.second)
    issues = differences(first, second)
    if args.expect_counts is not None:
        issues.extend(count_issues((first, second), total, closed))
    if issues:
        for line in recovery_counts((first, second)):
            print(line)
        for issue in issues:
            print("待核对 ·", issue)
        return 1
    print(pair_summary(first) + " · 设备身份、平台提交和 CI 仍需独立核对")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except FileExistsError:
        sys.exit("待核对 · 输出文件已存在，请指定新文件")
    except FileNotFoundError:
        sys.exit("待核对 · 请确认两端记录齐全，应用和文件目录存在")
    except (OSError, subprocess.SubprocessError, RecursionError, KeyError, TypeError,
            IndexError, AttributeError, json.JSONDecodeError, UnicodeError):
        sys.exit("待核对 · 请检查两端原始文件、运行版本和当前主题")
    except ValueError as error:
        sys.exit(f"待核对 · {error}")
