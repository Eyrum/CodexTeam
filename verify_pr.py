"""Independently compare a development report with GitHub. Never merge or run PR code."""
import argparse
from collections import Counter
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


def read_api(path):
    try:
        raw = subprocess.check_output(["gh", "api", "--hostname", "github.com", path],
                                      timeout=30, stderr=subprocess.DEVNULL)
    except subprocess.TimeoutExpired:
        raise Unverified("GitHub 请求超时，请检查网络后重试") from None
    except OSError:
        raise Unverified("无法启动 gh，请检查安装和执行权限") from None
    except subprocess.CalledProcessError:
        raise Unverified("无法读取 PR 或 CI，请核对 gh 登录状态、仓库权限、链接和网络") from None
    return json.loads(raw, object_pairs_hook=unique_fields)


def ci_requirements(parser, args):
    # Expected names stay local. Never construct API paths from them or
    # include pasted names in a diagnostic.
    def valid_name(name):
        return name.strip() and not re.search(r"[\x00-\x1f\x7f]", name)

    checks = []
    for app, name in args.require_check:
        if not re.fullmatch(r"[1-9][0-9]{0,18}", app) or int(app) > 2**63 - 1:
            parser.exit(2, "--require-check 需要无前导零的 GitHub App 正整数 ID\n")
        if not valid_name(name):
            parser.exit(2, "--require-check 名称为空或含控制字符\n")
        checks.append((int(app), name))
    if len(set(checks)) != len(checks):
        parser.exit(2, "--require-check 的应用和检查名组合重复\n")
    if not all(valid_name(name) for name in args.require_status):
        parser.exit(2, "--require-status 上下文为空或含控制字符\n")
    if len({name.casefold() for name in args.require_status}) != len(args.require_status):
        parser.exit(2, "--require-status 的上下文重复\n")
    return checks, args.require_status


def check_coverage(checks, statuses, required_checks, required_statuses):
    available = Counter((app, name) for name, _, app in checks.values())
    contexts = {name for name, _, _ in statuses.values()}
    for index, key in enumerate(required_checks, 1):
        if available[key] != 1:
            raise Unverified(f"第 {index} 项约定检查未唯一匹配，请核对 GitHub App ID、检查名称和可见权限")
    for index, name in enumerate(required_statuses, 1):
        if name not in contexts:
            raise Unverified(f"第 {index} 项约定提交状态缺失，请核对上下文和可见权限")


def ci_pages(root, sha, *, checks):
    label = "检查运行" if checks else "提交状态"
    endpoint = "check-runs?filter=latest&" if checks else "status?"
    rows_key = "check_runs" if checks else "statuses"
    records = {}
    total = None
    contexts = set()
    for page in range(1, 11):
        where = f"CI {label}第 {page} 页"
        data = read_api(f"{root}/{endpoint}per_page=100&page={page}")
        if not isinstance(data, dict):
            raise Unverified(where + "格式不符")
        count, rows = data.get("total_count"), data.get(rows_key)
        if (type(count) is not int or not 0 <= count <= 1000
                or (total is not None and count != total)
                or not isinstance(rows, list) or len(rows) != min(100, count - len(records))):
            raise Unverified(where + "数量变化、分页不完整或超过 1000 项")
        total = count
        if not checks and (data.get("sha") != sha or data.get("state") != ("success" if total else "pending")):
            raise Unverified(where + "提交不符或汇总状态未通过")
        for index, row in enumerate(rows, 1):
            item = f"{where}第 {index} 项"
            key = row.get("id") if isinstance(row, dict) else None
            if type(key) is not int or key <= 0 or key in records:
                raise Unverified(item + "编号缺失、无效或重复")
            name = row.get("name" if checks else "context")
            stamp = row.get("completed_at" if checks else "updated_at")
            if (not isinstance(name, str) or not name.strip()
                    or (stamp is not None and (not isinstance(stamp, str) or not stamp.strip()))):
                raise Unverified(item + "名称或时间格式不符")
            app_id = None
            if checks:
                app = row.get("app")
                if app is not None:
                    app_id = app.get("id") if isinstance(app, dict) else None
                    if type(app_id) is not int or not 0 < app_id <= 2**63 - 1:
                        raise Unverified(item + "的 GitHub App 编号无效")
                if row.get("head_sha") != sha:
                    raise Unverified(item + "与交付提交不符")
                if row.get("status") != "completed" or row.get("conclusion") != "success":
                    raise Unverified(item + "未明确成功，请核对检查结果")
            else:
                if row.get("state") != "success" or name.casefold() in contexts:
                    raise Unverified(item + "未成功或上下文重复")
                contexts.add(name.casefold())
            # A rerun may return the same name and outcome with a new ID.
            records[key] = (name, stamp, app_id)
        if len(records) == total:
            return records
    raise Unverified("CI 分页未完成")


def ci_snapshot(upstream, sha, required_checks=(), required_statuses=()):
    sha = sha.lower()
    root = f"repos/{upstream}/commits/{sha}"
    checks = ci_pages(root, sha, checks=True)
    statuses = ci_pages(root, sha, checks=False)
    if not checks and not statuses:
        raise Unverified("未找到该提交的可见 CI 记录，请核对权限和项目要求")
    check_coverage(checks, statuses, required_checks, required_statuses)
    return checks, statuses


def metadata(args, match):
    pr = read_api(f"repos/{args.upstream}/pulls/{match[2]}")
    check_pr(pr, args.upstream, args.fork, args.author, args.base, args.sha, args.task,
             number=int(match[2]), base_sha=args.base_sha, source_branch=args.source_branch)
    baseline = pr["base"]["sha"]
    if not re.fullmatch(r"[0-9a-fA-F]{40}", baseline):
        raise Unverified("基准提交格式不符")
    return baseline


def main(argv=None):
    parser = VerificationParser(description="从 GitHub 核对开发单 PR 元数据", allow_abbrev=False)
    parser.add_argument("--require-ci", action="count", default=0,
                        help="要求 head 上至少一项可见 CI 记录、全部成功且连续两次一致")
    parser.add_argument("--require-check", action="append", nargs=2, default=[], metavar=("APP_ID", "NAME"),
                        help="按 GitHub App 数字 ID 和完整检查名核对必需检查，可重复，自动启用 --require-ci")
    parser.add_argument("--require-status", action="append", default=[], metavar="CONTEXT",
                        help="按完整上下文核对必需提交状态，可重复，自动启用 --require-ci")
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
    if args.require_ci > 1:
        parser.exit(2, "--require-ci 重复，请只保留一份\n")
    requirements = ci_requirements(parser, args)
    baseline = metadata(args, match)
    if args.require_ci or args.require_check or args.require_status:
        checks, statuses = ci_snapshot(args.upstream, args.sha, *requirements)
        if (checks, statuses) != ci_snapshot(args.upstream, args.sha, *requirements):
            raise Unverified("两次读取的 CI 明细不同，请核对是否有重跑或增减")
        if metadata(args, match).lower() != baseline.lower():
            raise Unverified("核对 CI 期间基准提交已变化，请重新审查差异")
        print(f"可见 CI 两次一致且全部成功 · 检查 {len(checks)} · 提交状态 {len(statuses)}")
        if args.require_check or args.require_status:
            print(f"约定项目均已核对 · 检查 {len(args.require_check)} · 提交状态 {len(args.require_status)}")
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
