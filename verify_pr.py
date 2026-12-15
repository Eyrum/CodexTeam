"""Independently compare a development report with GitHub. Never merge or run PR code."""
import argparse
import json
import re
import subprocess
import sys
import uuid


def check_pr(pr, upstream, fork, author, base, sha, task):
    if not re.fullmatch(r"[0-9A-Fa-f]{40}", sha):
        raise ValueError("需要完整的 head SHA")
    task = str(uuid.UUID(task))
    head = pr["head"]
    checks = [
        (pr["state"] == "open" and not pr["draft"], "PR 未开放或为草稿"),
        (pr["base"]["repo"]["full_name"].lower() == upstream.lower(), "上游仓库不符"),
        (pr["base"]["ref"] == base, "目标分支不符"),
        (head["repo"] and head["repo"]["fork"] and fork.lower() != upstream.lower()
         and head["repo"]["full_name"].lower() == fork.lower(), "来源 fork 不符"),
        (pr["user"]["login"].lower() == author.lower(), "PR 作者不符"),
        (head["sha"].lower() == sha.lower(), "head SHA 已变化或不符"),
        (task in (pr["body"] or "").lower(), "PR 正文未关联开发单 UUID"),
    ]
    for valid, reason in checks:
        if not valid:
            raise ValueError(reason)


def main():
    parser = argparse.ArgumentParser(description="从 GitHub 核对开发单 PR 元数据")
    for key in ("upstream", "fork", "author", "sha", "task", "url"):
        parser.add_argument("--"+key, required=True)
    parser.add_argument("--base", default="main")
    args = parser.parse_args()
    match = re.fullmatch(r"https://github\.com/([A-Za-z0-9-]+/[A-Za-z0-9_.-]+)/pull/([1-9][0-9]*)", args.url)
    if not match or match[1] != args.upstream or args.upstream.split("/")[1] in (".",".."):
        parser.error("请核对上游和 PR 链接")
    raw = subprocess.check_output(["gh","api","--hostname","github.com",
                                   f"repos/{args.upstream}/pulls/{match[2]}"], timeout=30)
    check_pr(json.loads(raw), args.upstream, args.fork, args.author, args.base, args.sha, args.task)
    print("PR 元数据匹配，仍需审查差异和测试结果。合并前请重新核对 head SHA。")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, TypeError, OSError, subprocess.SubprocessError) as exc:
        sys.exit(f"PR 未通过核对 · {exc}")
