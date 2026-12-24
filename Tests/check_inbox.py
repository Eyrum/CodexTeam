"""Compare the running Mac app's read-only development lists without invoking a model."""
import argparse
import json
from pathlib import Path
import subprocess
import sys


APP = Path(__file__).resolve().parents[1] / "Codex Team.app/Contents/MacOS/CodexTeam"


def read_lists(project, conversation):
    topic = dict(projectId=project, conversationId=conversation)
    calls = [("connection_status", {}), ("dev_list", topic)]
    calls += [("dev_list", dict(topic, filter=name)) for name in ("attention", "sync", "closed", "all")]
    calls.append(("connection_status", {}))
    requests = [dict(jsonrpc="2.0", id=0, method="initialize", params=dict(protocolVersion="2025-06-18"))]
    for index, (name, arguments) in enumerate(calls, 1):
        requests.append(dict(jsonrpc="2.0", id=index, method="tools/call",
                             params=dict(name=name, arguments=arguments)))
    data = "".join(json.dumps(req) + "\n" for req in requests)
    output = subprocess.check_output([APP, "--mcp"], input=data, text=True, timeout=40)
    replies = [json.loads(line) for line in output.splitlines()]
    if [reply.get("id") for reply in replies] != list(range(len(requests))):
        raise ValueError("MCP 回执缺失或顺序异常")
    for (name, _), reply in zip(calls, replies[1:]):
        result = reply["result"]
        if result["isError"]:
            raise ValueError(f"{name} 未成功，请核对运行版本、连接和当前主题")
        yield json.loads(result["content"][0]["text"])


def check(project, conversation):
    start, rows, attention, sync, closed, end, finish = read_lists(project, conversation)
    if start != finish or not start["online"] or rows != end:
        raise ValueError("核对期间连接或开发单发生变化，请等回执稳定后重试")
    if len({row["taskId"] for row in rows}) != len(rows):
        raise ValueError("同一主题出现重复任务 ID")
    if (attention != [row for row in rows if row.get("attention")] or
            sync != [row for row in rows if row.get("sync") in ("pending", "conflict")] or
            closed != [row for row in rows if row.get("closed") == "true"]):
        raise ValueError("筛选与全量摘要不一致，请核对两端构建号，等回执稳定后重试")

    for label, side in [("本机", "local"), ("对端", "remote")]:
        info = start[side]
        print(label, info.get("version", "未知"), info.get("build", "未知"))
    print("可信连接" if start["trusted"] else "普通邀请")
    print(f"全部 {len(rows)} · 待我处理 {len(attention)} · 待同步 {len(sync)} · 已关闭 {len(closed)}")
    print("ID 前缀   方向      状态       待办 / 同步 / 执行 / 验收 / 关闭")
    for row in rows:
        flags = " / ".join(row.get(key, "-") for key in ("attention", "sync", "execution", "accepted", "closed"))
        print(row["taskId"][:8], row["direction"], row["state"], flags)
    print("PASS 本机筛选与全量摘要一致")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="只读核对当前绑定主题的开发单筛选")
    parser.add_argument("projectId")
    parser.add_argument("conversationId")
    args = parser.parse_args()
    try:
        check(args.projectId, args.conversationId)
    except (ValueError, OSError, subprocess.SubprocessError, KeyError, IndexError, TypeError) as exc:
        sys.exit(f"未通过 · {exc}")
