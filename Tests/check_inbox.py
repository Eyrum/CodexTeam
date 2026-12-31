"""Compare the running Mac app's read-only development lists without invoking a model."""
import argparse
from collections import Counter
import json
from pathlib import Path
import re
import subprocess
import sys
from uuid import UUID


APP = Path(__file__).resolve().parents[1] / "Codex Team.app/Contents/MacOS/CodexTeam"


class StoreOnce(argparse.Action):
    def __call__(self, parser, namespace, values, option_string=None):
        if getattr(namespace, self.dest) is not None:
            parser.error(f"{self.option_strings[0]} 重复，请只填写一份基线")
        setattr(namespace, self.dest, values)


def parse_json(raw):
    def unique(pairs):
        fields = dict(pairs)
        if len(fields) != len(pairs):
            raise ValueError("重复字段")
        return fields

    try:
        return json.loads(raw, object_pairs_hook=unique)
    except (ValueError, TypeError, RecursionError):
        raise ValueError("MCP 回执格式异常或字段重复，请重新核对") from None


def tool_result(name, result):
    invalid = f"{name} 回执格式异常，请核对本机应用和 MCP 版本"
    if name == "tools/list":
        tools = result.get("tools")
        if not isinstance(tools, list) or not all(isinstance(tool, dict) and
                isinstance(tool.get("name"), str) for tool in tools):
            raise ValueError(invalid)
        return {tool["name"] for tool in tools}
    if result.get("isError") is not False:
        raise ValueError(f"{name} 未成功，请核对运行版本、连接和当前主题后重试")
    content = result.get("content")
    if not (isinstance(content, list) and len(content) == 1 and isinstance(content[0], dict)
            and content[0].get("type") == "text" and isinstance(content[0].get("text"), str)):
        raise ValueError(invalid)
    data = parse_json(content[0]["text"])
    if name == "dev_list":
        if not isinstance(data, list) or not all(isinstance(row, dict) for row in data):
            raise ValueError(invalid)
    elif not isinstance(data, dict):
        raise ValueError(invalid)
    if name == "connection_status":
        if not all(type(data.get(key)) is bool for key in ("online", "trusted")):
            raise ValueError(invalid)
        if (data["trusted"] and not data["online"]) or "local" not in data:
            raise ValueError(invalid)
        for key in ("local", "remote", "mcp"):
            if key not in data:
                continue
            info = data[key]
            if not isinstance(info, dict):
                raise ValueError(invalid)
            if "build" in info and (not isinstance(info["build"], str)
                                     or not re.fullmatch(r"[1-9][0-9]{0,8}", info["build"])):
                raise ValueError(invalid)
            for field in ("version", "state"):
                if field in info and not isinstance(info[field], str):
                    raise ValueError(invalid)
    return data


def query(calls):
    requests = [dict(jsonrpc="2.0", id=0, method="initialize", params=dict(protocolVersion="2025-06-18"))]
    for index, (name, arguments) in enumerate(calls, 1):
        if name == "tools/list":
            requests.append(dict(jsonrpc="2.0", id=index, method=name, params={}))
        else:
            requests.append(dict(jsonrpc="2.0", id=index, method="tools/call",
                                 params=dict(name=name, arguments=arguments)))
    data = "".join(json.dumps(req) + "\n" for req in requests)
    try:
        output = subprocess.check_output([APP, "--mcp"], input=data, text=True, timeout=40,
                                         stderr=subprocess.DEVNULL)
    except subprocess.TimeoutExpired:
        raise ValueError("MCP 核对超过 40 秒，请检查本机应用是否响应") from None
    except (OSError, subprocess.SubprocessError, UnicodeError):
        raise ValueError("无法读取 MCP 回执，请检查本机应用和构建版本") from None
    replies = [parse_json(line) for line in output.removesuffix("\n").split("\n")]
    if len(replies) != len(requests):
        raise ValueError("MCP 回执数量异常")
    for index, reply in enumerate(replies):
        if not (isinstance(reply, dict) and reply.get("jsonrpc") == "2.0" and
                type(reply.get("id")) is int and reply["id"] == index and
                "error" not in reply and isinstance(reply.get("result"), dict)):
            raise ValueError(f"MCP 第 {index + 1} 份回执无效或顺序异常")
    return [tool_result(name, reply["result"]) for (name, _), reply in zip(calls, replies[1:])]


def read_lists(project, conversation, round_id=None, *, include_intake=False):
    topic = dict(projectId=project, conversationId=conversation)
    # The MCP executable on disk can differ from the app still running.
    tools, start = query([("tools/list", {}), ("connection_status", {})])
    if not start["online"]:
        raise ValueError("尚未连接，请连接并绑定同一主题后重试")
    build = int(start["local"].get("build", "0"))
    scoped = "dev_sync_status" in tools and build >= 46
    if round_id and (not scoped or build < 48):
        raise ValueError("双端导出需升级本机应用和 MCP 至构建 48 或更高版本")
    probe_fields = dict(topic, roundId=round_id) if round_id else topic
    if include_intake:
        if not scoped:
            raise ValueError("无法读取本机接收开关，请核对本机应用与 MCP 版本")
        probe_fields = dict(probe_fields, includeIntake="true")
    probe = [("dev_sync_status", probe_fields)] if scoped else []
    calls = [("dev_list", topic)]
    calls += [("dev_list", dict(topic, filter=name)) for name in ("attention", "sync", "closed", "all")]
    replies = list(query(probe + calls + probe + [("connection_status", {})]))
    finish = replies.pop()
    before, after = (replies.pop(0), replies.pop()) if scoped else (None, None)
    if scoped and not all(isinstance(item, dict) for item in (before, after)):
        raise ValueError("同步状态回执无效，请重新核对")
    return start, before, *replies, after, finish


def task_labels(rows):
    # Keep the eight-character disclosure limit even when prefixes collide.
    prefixes = [row["taskId"][:8] for row in rows]
    counts = Counter(prefix.upper() for prefix in prefixes)
    return [prefix if counts[prefix.upper()] == 1 else f"{prefix}#{index}"
            for index, prefix in enumerate(prefixes, 1)]


def recovery_details(rows):
    # dev_list is local. dev_status could refresh an outgoing job from the peer.
    details = []
    for label_id, row in zip(task_labels(rows), rows):
        fields = []
        if "replaying" in row:
            if row["replaying"] != "true" or row.get("sync") != "pending":
                raise ValueError("补发标记与待同步状态不符，请重新核对原单")
            fields.append("补发待确认，请等对端确认后再更新")
        for key, label in (("progressSeq", "进度序号"), ("questionCount", "提问"), ("reviewCount", "评审"),
                           ("answerCount", "答复"), ("reviewReplyCount", "评审回应")):
            if key not in row:
                continue
            count = row[key]
            if not (isinstance(count, str) and count.isascii() and count.isdecimal()
                    and (count == "0" or not count.startswith("0")) and len(count) <= 19):
                raise ValueError("进度序号或轮数无效，请核对运行版本")
            if key == "progressSeq":
                if count == "0":
                    raise ValueError("进度序号无效，请核对原单")
                fields.append(f"{label} {count}")
                continue
            parent = {"answerCount": "questionCount", "reviewReplyCount": "reviewCount"}.get(key)
            if parent and (parent not in row or int(count) > int(row[parent])):
                raise ValueError("回复轮数与提问或评审不符，请核对原单")
            fields.append(f"{label} {count} 轮")
        if fields:
            details.append(" · ".join([label_id, *fields]))
    return details


def sync_summary(status, snapshot, sync):
    if snapshot is None:
        return "旧版仅核对本机清单，无法确认绑定变化和双方同步状态"
    state = snapshot["state"]
    labels = {
        "invitation": "普通邀请，未启用可信补发",
        "unsupported": "可信连接未协商开发单补发",
        "waiting": "本机已加载，等待对方绑定同一主题",
        "ready": "双方已绑定同一主题，可以同步开发单",
    }
    if state not in labels or status["trusted"] != (state != "invitation"):
        raise ValueError("同步状态与连接类型不符，请重新核对")
    if not isinstance(snapshot["revision"], str) or str(UUID(snapshot["revision"])) != snapshot["revision"].lower():
        raise ValueError("本次绑定标记无效，请重新核对")
    pending, conflicts, overlap = (snapshot[key] for key in ("pending", "conflicts", "overlap"))
    if (not all(type(count) is int and count >= 0 for count in (pending, conflicts, overlap))
            or overlap > min(pending, conflicts) or pending + conflicts - overlap != len(sync)
            or conflicts != sum(row["sync"] == "conflict" for row in sync)):
        raise ValueError("待发、冲突与本机待同步清单不一致，请等回执稳定后重试")
    return f"{labels[state]} · 待发 {pending} · 冲突 {conflicts} · 两项重叠 {overlap}"


def closed_intake_revision(snapshot):
    intake = snapshot.get("intake") if isinstance(snapshot, dict) else None
    names = {"text": "文本任务", "review": "共享评审", "development": "新开发单"}
    if (not isinstance(intake, dict) or set(intake) != {*names, "revision"}
            or not all(type(intake[key]) is bool for key in names)
            or not isinstance(intake["revision"], str)
            or not re.fullmatch(r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", intake["revision"])):
        raise ValueError("无法确认本机三项接收开关，请核对本机应用和 MCP 版本")
    enabled = [label for key, label in names.items() if intake[key]]
    if enabled:
        raise ValueError("本机接收仍开启 · " + "、".join(enabled))
    return intake["revision"]


def checked_lists(project, conversation, round_id=None, *, include_intake=False):
    start, before, rows, attention, sync, closed, end, after, finish = read_lists(
        project, conversation, round_id, include_intake=include_intake)
    # Validate both independently. In Python a malformed 0 compares equal to False.
    if include_intake and closed_intake_revision(before) != closed_intake_revision(after):
        raise ValueError("核对期间本机接收开关发生变化，请重新核对")
    if start != finish or not start["online"] or rows != end or before != after:
        raise ValueError("核对期间连接、主题绑定或开发单发生变化，请等回执稳定后重试")
    identifiers = [row.get("taskId") for row in rows]
    if not all(isinstance(value, str) and re.fullmatch(
            r"[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}", value) for value in identifiers):
        raise ValueError("任务 ID 格式无效，请核对本机应用和 MCP 版本")
    if len({UUID(value) for value in identifiers}) != len(rows):
        raise ValueError("同一主题出现重复任务 ID")
    if any(row.get("sync") not in (None, "pending", "conflict") for row in rows):
        raise ValueError("开发单同步标记未知，请核对运行版本")
    if (attention != [row for row in rows if row.get("attention")] or
            sync != [row for row in rows if row.get("sync") in ("pending", "conflict")] or
            closed != [row for row in rows if row.get("closed") == "true"]):
        raise ValueError("筛选与全量摘要不一致，请核对两端构建号，等回执稳定后重试")

    summary = sync_summary(start, before, sync)
    return start, before, rows, attention, sync, closed, summary


def check_rounds(rows, expectations):
    seen = set()
    for prefix, kind, count in expectations:
        if (not re.fullmatch(r"[a-fA-F0-9]{8}", prefix) or kind not in ("questions", "reviews")
                or not re.fullmatch(r"0|[1-9][0-9]{0,18}", count)):
            raise ValueError("请指定八位十六进制单号前缀、questions 或 reviews 和非负整数轮数")
        key = (prefix.upper(), kind)
        if key in seen:
            raise ValueError("同一原单的同类轮数只能指定一次")
        seen.add(key)
        matches = [row for row in rows if row["taskId"][:8].upper() == key[0]]
        if len(matches) != 1:
            raise ValueError(f"{prefix} 未匹配唯一原单，请在本机核对完整单号")
        field, label = ("questionCount", "提问") if kind == "questions" else ("reviewCount", "评审")
        actual = matches[0].get(field)
        if actual is None:
            raise ValueError(f"{prefix} 未返回{label}轮数，请打开原单核对")
        if actual != count:
            raise ValueError(f"{prefix} {label}轮数不符，预期 {count}，实际 {actual}")


def build_number(value):
    if not re.fullmatch(r"[1-9][0-9]{0,8}", value):
        raise argparse.ArgumentTypeError("构建号须为 1–9 位半角正整数，不能有前导零")
    return value


def check_builds(status, expected):
    local, remote = expected
    app, tool = status["local"], status.get("mcp", {})
    if app.get("build") != local:
        raise ValueError("本机应用构建号缺失或与预期不符")
    if status.get("remote", {}).get("build") != remote:
        raise ValueError("对端应用构建号缺失或与预期不符")
    if (tool.get("state") != "matched" or tool.get("build") != local
            or not app.get("version") or tool.get("version") != app["version"]):
        raise ValueError("无法确认本次脚本 MCP 与本机应用版本及构建号一致，请核对应用路径")


def check(project, conversation, *, require_ready=False, require_intake_closed=False,
          expect=None, expect_rounds=None, expect_builds=None):
    start, snapshot, rows, attention, sync, closed, summary = checked_lists(
        project, conversation, include_intake=require_intake_closed)
    for label, side in [("本机", "local"), ("对端", "remote")]:
        info = start.get(side, {})
        print(label, info.get("version", "未知"), info.get("build", "未知"))
    tool = start.get("mcp", {})
    comparison = {"matched": "与本机应用一致", "different": "与本机应用不同，请检查 MCP 路径并重启 Codex"}
    print("本次脚本 MCP", tool.get("version", "未知"), tool.get("build", "未知"),
          comparison.get(tool.get("state"), "版本信息不全，请核对本机应用与 MCP 配置"))
    if expect_builds is not None:
        check_builds(start, expect_builds)
        print("双方应用构建号符合预期，本次脚本 MCP 与本机应用一致")
    print("可信连接" if start["trusted"] else "普通邀请")
    print(summary)
    labels = task_labels(rows)
    if any("#" in label for label in labels):
        print("单号前缀重复，# 后为本次本机清单行号。跨端请打开原单核对完整编号。")
    details = recovery_details(rows)
    if details:
        print("本机原单核对 · 仅列已返回的补发标记、进度序号和轮数，回复及正文请打开原单确认")
        for line in details:
            print(line)
    print(f"全部 {len(rows)} · 待我处理 {len(attention)} · 待同步 {len(sync)} · 已关闭 {len(closed)}")
    print("ID 前缀   方向      状态       待办 / 同步 / 执行 / 验收 / 关闭")
    for label_id, row in zip(labels, rows):
        flags = " / ".join(row.get(key, "-") for key in ("attention", "sync", "execution", "accepted", "closed"))
        print(label_id, row["direction"], row["state"], flags)
    if (require_ready or require_intake_closed) and (snapshot is None or snapshot["state"] != "ready"):
        raise ValueError("无法确认双方已就绪，请核对可信连接、版本和主题绑定")
    if require_intake_closed:
        print("本机三项接收均关闭 · 文本任务、共享评审、新开发单 · 对端请在原机核对")
    counts = [len(rows), len(attention), len(sync), len(closed)]
    if expect is not None and counts != list(expect):
        raise ValueError(f"清单计数不符，预期 {list(expect)}，实际 {counts}")
    check_rounds(rows, expect_rounds or [])
    print("PASS 本机筛选与全量摘要一致 · 双机仍需独立核对")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="只读核对当前绑定主题的开发单筛选", allow_abbrev=False)
    parser.add_argument("projectId")
    parser.add_argument("conversationId")
    parser.add_argument("--expect-builds", action=StoreOnce, nargs=2, type=build_number, metavar=("LOCAL", "REMOTE"),
                        help="核对本机、对端构建号，并要求本次脚本 MCP 与本机应用一致")
    parser.add_argument("--require-ready", action="store_true", help="要求可信连接双方已绑定同一主题并就绪")
    parser.add_argument("--require-intake-closed", action="store_true",
                        help="要求双方就绪且本机主连接三项接收均关闭，仅读取开关")
    parser.add_argument("--expect", action=StoreOnce, nargs=4, type=int, metavar=("ALL", "ATTENTION", "SYNC", "CLOSED"),
                        help="要求全部、待我处理、待同步、已关闭四项计数分别符合预期")
    parser.add_argument("--expect-rounds", action="append", nargs=3, metavar=("PREFIX", "KIND", "COUNT"),
                        help="按八位单号前缀核对 questions 或 reviews 轮数，可重复指定")
    args = parser.parse_args()
    try:
        check(args.projectId, args.conversationId, require_ready=args.require_ready, expect=args.expect,
              require_intake_closed=args.require_intake_closed, expect_rounds=args.expect_rounds,
              expect_builds=args.expect_builds)
    except (ValueError, OSError, subprocess.SubprocessError, KeyError, IndexError, TypeError) as exc:
        sys.exit(f"未通过 · {exc}")
