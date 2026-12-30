"""Independently compare a development report with GitHub. Never merge or run PR code."""
import argparse
import json
import re
import subprocess
import sys


class Unverified(ValueError):
    """A local diagnostic safe to print without any pasted or remote values."""


class VerificationParser(argparse.ArgumentParser):
    def error(self, message):
        # argparse may include the full pasted argument in its default error.
        super().error("参数缺失或格式不符，请用 --help 查看完整选项名和用法")


def unique_fields(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise Unverified("GitHub 响应含重复字段，请重新核对")
        result[key] = value
    return result


def canonical_task(value):
    if not isinstance(value, str) or not re.fullmatch(
            r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", value):
        raise Unverified("需要带连字符的完整开发单 UUID")
    return value.lower()


def check_pr(pr, upstream, fork, author, base, sha, task, *, number=None, base_sha=None, source_branch=None):
    if not re.fullmatch(r"[0-9A-Fa-f]{40}", sha):
        raise Unverified("需要完整的 head SHA")
    task = canonical_task(task)
    head = pr["head"]
    checks = [
        (number is None or (type(pr["number"]) is int and pr["number"] == number), "PR 编号不符"),
        (pr["state"] == "open" and pr["draft"] is False, "PR 未开放或为草稿"),
        (pr["base"]["repo"]["full_name"].lower() == upstream.lower(), "上游仓库不符"),
        (pr["base"]["ref"] == base, "目标分支不符"),
        (head["repo"] and head["repo"]["fork"] is True and fork.lower() != upstream.lower()
         and head["repo"]["full_name"].lower() == fork.lower(), "来源 fork 不符"),
        (source_branch is None or (source_branch and head.get("ref") == source_branch), "来源分支缺失或不符"),
        (pr["user"]["login"].lower() == author.lower(), "PR 作者不符"),
        (head["sha"].lower() == sha.lower(), "head SHA 已变化或不符"),
        (re.search(r"(?<![A-Za-z0-9_-])(?i:" + task + r")(?![A-Za-z0-9_-])", pr["body"] or ""),
         "请在 PR 正文中单独列出本单的完整 UUID，前后用空格或换行分隔"),
    ]
    for valid, reason in checks:
        if not valid:
            raise Unverified(reason)
    if base_sha is not None and (not re.fullmatch(r"[0-9a-fA-F]{40}", base_sha)
                                 or pr["base"]["sha"].lower() != base_sha.lower()):
        raise Unverified("基准提交已变化或不符，请重新审查差异")


class StoreOnce(argparse.Action):
    def __call__(self, parser, namespace, values, option_string=None):
        if getattr(namespace, self.dest) is not None:
            parser.exit(2, f"{self.option_strings[0]} 重复，请核对本轮参数并只保留一份\n")
        setattr(namespace, self.dest, values)


def main(argv=None):
    parser = VerificationParser(description="从 GitHub 核对开发单 PR 元数据", allow_abbrev=False)
    for key in ("upstream", "fork", "author", "sha", "task", "url"):
        parser.add_argument("--"+key, required=True, action=StoreOnce)
    parser.add_argument("--base", action=StoreOnce, help="目标分支，默认 main")
    parser.add_argument("--source-branch", action=StoreOnce, help="核对约定的来源分支名，区分大小写")
    parser.add_argument("--base-sha", action=StoreOnce, help="验收前填入首次核对时的完整基准提交 SHA")
    args = parser.parse_args(argv)
    if args.base is None:
        args.base = "main"
    if args.source_branch is not None and (not args.source_branch or
            re.search(r"[\x00-\x20\x7f]", args.source_branch)):
        raise Unverified("来源分支为空或含空格、控制字符")
    args.task = canonical_task(args.task)
    if not re.fullmatch(r"[0-9a-fA-F]{40}", args.sha):
        raise Unverified("需要完整的 head SHA")
    if args.base_sha is not None and not re.fullmatch(r"[0-9a-fA-F]{40}", args.base_sha):
        raise Unverified("需要完整的 base SHA")
    match = re.fullmatch(r"https://github\.com/([A-Za-z0-9-]+/[A-Za-z0-9_.-]+)/pull/([1-9][0-9]*)", args.url)
    if not match or match[1] != args.upstream or args.upstream.split("/")[1] in (".",".."):
        parser.exit(2, "请核对上游和 PR 链接\n")
    try:
        raw = subprocess.check_output(["gh", "api", "--hostname", "github.com",
                                       f"repos/{args.upstream}/pulls/{match[2]}"],
                                      timeout=30, stderr=subprocess.DEVNULL)
    except subprocess.TimeoutExpired:
        raise Unverified("GitHub 请求超时，请检查网络后重试") from None
    except OSError:
        raise Unverified("无法启动 gh，请检查安装和执行权限") from None
    except subprocess.CalledProcessError:
        raise Unverified("无法读取 PR，请核对 gh 登录状态、仓库权限、链接和网络") from None
    pr = json.loads(raw, object_pairs_hook=unique_fields)
    check_pr(pr, args.upstream, args.fork, args.author, args.base, args.sha, args.task,
             number=int(match[2]), base_sha=args.base_sha, source_branch=args.source_branch)
    baseline = pr["base"]["sha"]
    if not re.fullmatch(r"[0-9a-fA-F]{40}", baseline):
        raise Unverified("基准提交格式不符")
    print(f"PR 元数据匹配 · head {args.sha} · base {baseline}")
    if args.source_branch is not None:
        print("PR 来源分支名与约定一致")
    print("请独立审查差异、测试与 CI。验收和合并前请再次核对，并传入 --base-sha " + baseline)


if __name__ == "__main__":
    try:
        main()
    except Unverified as exc:
        sys.exit(f"PR 未通过核对 · {exc}")
    except (ValueError, KeyError, TypeError, AttributeError, RecursionError):
        sys.exit("PR 未通过核对 · GitHub 响应格式异常或字段缺失")
