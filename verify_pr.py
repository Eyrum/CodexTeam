"""Independently compare a development report with GitHub. Never merge or run PR code."""
import argparse
import json
import re
import subprocess
import sys
import uuid


def check_pr(pr, upstream, fork, author, base, sha, task, *, number=None, base_sha=None):
    if not re.fullmatch(r"[0-9A-Fa-f]{40}", sha):
        raise ValueError("需要完整的 head SHA")
    task = str(uuid.UUID(task))
    head = pr["head"]
    checks = [
        (number is None or pr["number"] == number, "PR 编号不符"),
        (pr["state"] == "open" and pr["draft"] is False, "PR 未开放或为草稿"),
        (pr["base"]["repo"]["full_name"].lower() == upstream.lower(), "上游仓库不符"),
        (pr["base"]["ref"] == base, "目标分支不符"),
        (head["repo"] and head["repo"]["fork"] is True and fork.lower() != upstream.lower()
         and head["repo"]["full_name"].lower() == fork.lower(), "来源 fork 不符"),
        (pr["user"]["login"].lower() == author.lower(), "PR 作者不符"),
        (head["sha"].lower() == sha.lower(), "head SHA 已变化或不符"),
        (re.search(r"(?<![0-9a-f])" + task + r"(?![0-9a-f])", (pr["body"] or "").lower()),
         "PR 正文未关联开发单 UUID"),
    ]
    for valid, reason in checks:
        if not valid:
            raise ValueError(reason)
    if base_sha is not None and (not re.fullmatch(r"[0-9a-fA-F]{40}", base_sha)
                                 or pr["base"]["sha"].lower() != base_sha.lower()):
        raise ValueError("基准提交已变化或不符，请重新审查差异")


def main():
    parser = argparse.ArgumentParser(description="从 GitHub 核对开发单 PR 元数据")
    for key in ("upstream", "fork", "author", "sha", "task", "url"):
        parser.add_argument("--"+key, required=True)
    parser.add_argument("--base", default="main")
    parser.add_argument("--base-sha", help="验收前填入首次核对时的完整基准提交 SHA")
    args = parser.parse_args()
    match = re.fullmatch(r"https://github\.com/([A-Za-z0-9-]+/[A-Za-z0-9_.-]+)/pull/([1-9][0-9]*)", args.url)
    if not match or match[1] != args.upstream or args.upstream.split("/")[1] in (".",".."):
        parser.error("请核对上游和 PR 链接")
    raw = subprocess.check_output(["gh","api","--hostname","github.com",
                                   f"repos/{args.upstream}/pulls/{match[2]}"], timeout=30)
    pr = json.loads(raw)
    check_pr(pr, args.upstream, args.fork, args.author, args.base, args.sha, args.task,
             number=int(match[2]), base_sha=args.base_sha)
    baseline = pr["base"]["sha"]
    if not re.fullmatch(r"[0-9a-fA-F]{40}", baseline):
        raise ValueError("基准提交格式不符")
    print(f"PR 元数据匹配 · head {args.sha} · base {baseline}")
    print("请独立审查差异、测试与 CI。验收和合并前请再次核对，并传入 --base-sha " + baseline)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, TypeError, AttributeError, OSError, subprocess.SubprocessError) as exc:
        sys.exit(f"PR 未通过核对 · {exc}")
