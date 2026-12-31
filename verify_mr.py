"""Read a Codeup Central MR independently. Never run code or accept the delivery."""
import argparse
import getpass
import http.client
import json
import math
import re
import sys
import warnings
from collections import Counter
from dataclasses import dataclass
from typing import Optional
from urllib.parse import quote


class Unverified(Exception):
    """Only fixed, local explanations may be shown in the terminal."""


def require(condition, reason):
    if not condition:
        raise Unverified(reason)


def number(value):
    return type(value) is int and value > 0


def identifier(value):
    return isinstance(value, str) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]{0,127}", value)


def sha(value):
    require(isinstance(value, str) and re.fullmatch("[a-fA-F0-9]{40}", value), "需要完整 40 位提交号")
    return value.lower()


class VerificationParser(argparse.ArgumentParser):
    def error(self, message):
        # argparse diagnostics can contain pasted identifiers and unknown options.
        raise Unverified("参数缺失或格式不符，请用 --help 查看完整选项名和用法")


def repository_id(value):
    require(re.fullmatch(r"[1-9][0-9]*", value), "仓库 ID 须为不带前导零的正整数")
    return int(value)


class StoreOnce(argparse.Action):
    """A pasted delivery must never override a previous expectation."""

    def __call__(self, parser, namespace, values, option_string=None):
        require(getattr(namespace, self.dest) is None,
                f"{self.option_strings[0]} 重复，请核对本轮参数并只保留一份")
        setattr(namespace, self.dest, values)


def validate_requirements(args):
    # Expectations are local comparisons only. Never put their values in
    # request paths or error messages, even for invalid command lines.
    for flag, entries in (("--require-gate", args.require_gate),
                          ("--require-status", args.require_status),
                          ("--require-run", args.require_run)):
        require(all(row[-1].strip() and row[-1].isprintable() for row in entries),
                f"{flag} 名称或上下文为空或含不可打印字符")
        require(len(set(map(tuple, entries))) == len(entries), f"{flag} 重复，请核对约定项目")
    require(all(kind in ("FLOW", "CODE_SCAN") for kind, _ in args.require_gate),
            "--require-gate 需要 FLOW 或 CODE_SCAN")
    require(all(side in ("source", "target") for side, _ in args.require_status),
            "--require-status 需要 source 或 target")
    # The MR response must have one unique record per status context.
    require(len({context for _, context in args.require_status}) == len(args.require_status),
            "--require-status 上下文重复，请核对写回仓库")
    require(not args.require_run or args.checks_in, "--require-run 需要用 --checks-in 指定仓库")
    require(all(kind in ("User", "Bot") and identifier(writer) for kind, writer, _ in args.require_run),
            "--require-run 需要 User 或 Bot 和有效的写入人 ID")


def arguments(argv):
    parser = VerificationParser(allow_abbrev=False, description="只读核对云效中心版 Codeup MR 与当前版本的 CI")
    for key in ("organization", "upstream", "url", "author-id", "source-branch", "base", "task", "sha"):
        parser.add_argument("--" + key, required=True, action=StoreOnce)
    for key in ("source-id", "target-id"):
        parser.add_argument("--" + key, required=True, type=repository_id, action=StoreOnce)
    parser.add_argument("--base-sha", action=StoreOnce, help="复核时填首次读取的目标分支提交")
    parser.add_argument("--checks-in", choices=("source", "target"), action=StoreOnce,
                        help="额外核对来源库或目标库中该源提交的全部可见 Check Run")
    parser.add_argument("--require-gate", nargs=2, metavar=("KIND", "NAME"), action="append", default=[],
                        help="按 FLOW 或 CODE_SCAN 和完整任务名核对必需检查，可重复")
    parser.add_argument("--require-status", nargs=2, metavar=("SIDE", "CONTEXT"), action="append", default=[],
                        help="按 source 或 target 和完整上下文核对必需提交状态，可重复")
    parser.add_argument("--require-run", nargs=3, metavar=("TYPE", "ID", "NAME"), action="append", default=[],
                        help="按 User 或 Bot、写入人 ID 和完整名称核对必需 Check Run，需 --checks-in，可重复")
    args = parser.parse_args(argv)
    validate_requirements(args)
    require(identifier(args.organization) and identifier(args.author_id)
            and number(args.source_id) and number(args.target_id), "请核对组织、作者和仓库 ID")
    require(args.upstream.startswith("codeup:") and len(args.upstream) <= 512, "上游必须是 Codeup 仓库标识")
    args.path = args.upstream[len("codeup:"):]
    parts = args.path.split("/")
    require(len(parts) >= 2 and not args.path.lower().endswith(".git")
            and all(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*", part) for part in parts),
            "Codeup 仓库路径格式不符")
    prefix = "https://codeup.aliyun.com/" + args.path + "/change/"
    suffix = args.url[len(prefix):]
    require(args.url.startswith(prefix) and re.fullmatch("[1-9][0-9]{0,18}", suffix)
            and int(suffix) <= 2**63 - 1, "上游路径或 MR 链接不符")
    args.local_id = int(suffix)
    for branch in (args.source_branch, args.base):
        require(branch.isprintable() and not any(c.isspace() for c in branch)
                and all(part not in ("", ".", "..") for part in branch.split("/")), "请核对分支名")
    args.sha = sha(args.sha)
    if args.base_sha is not None:
        args.base_sha = sha(args.base_sha)
    require(re.fullmatch(r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", args.task),
            "需要带连字符的完整开发单 UUID")
    args.task = args.task.lower()
    return args


def unique_fields(pairs):
    # A later success must never overwrite a conflicting status in the same object.
    fields = {}
    for name, value in pairs:
        require(name not in fields, "Codeup 响应含重复字段，无法确认核对结果")
        fields[name] = value
    return fields


def finite_number(raw):
    value = float(raw)
    require(math.isfinite(value), "Codeup 响应含无效数值，无法确认核对结果")
    return value


def read_json(path, token, *, paged=False):
    # A direct TLS connection never follows API redirects or URLs from a report.
    conn = http.client.HTTPSConnection("openapi-rdc.aliyuncs.com", timeout=15)
    try:
        conn.request("GET", path, headers={"x-yunxiao-token": token, "Accept": "application/json"})
        response = conn.getresponse()
        if response.status in (401, 403):
            raise Unverified("身份验证失败或只读权限不足")
        if response.status == 404:
            raise Unverified("记录不存在或当前账号不可见")
        require(response.status == 200, "Codeup 请求未成功，未跟随重定向")
        limit = 4 * 1024 * 1024
        data = response.read(limit + 1)
        require(len(data) <= limit, "响应超过 4 MiB，无法完整核对")
        body = json.loads(data, object_pairs_hook=unique_fields,
                          parse_constant=finite_number, parse_float=finite_number)
        if paged:
            keys = ("x-page", "x-per-page", "x-total", "x-total-pages", "x-prev-page", "x-next-page")
            return body, {key: response.getheader(key) for key in keys}
        return body
    except (OSError, http.client.HTTPException, ValueError, RecursionError):
        raise Unverified("无法读取 Codeup，请核对网络和接口响应") from None
    finally:
        conn.close()


def check_mr(mr, args):
    require(number(mr["localId"]) and mr["localId"] == args.local_id and mr["detailUrl"] == args.url,
            "MR 编号或详情链接不符")
    require(mr["status"] in ("UNDER_REVIEW", "TO_BE_MERGED") and mr.get("workInProgress", False) is False,
            "MR 未进入评审或待合并状态")
    require(mr["author"]["userId"] == args.author_id, "MR 作者 ID 不符")
    require(number(mr["targetProjectId"]) and mr["targetProjectId"] == args.target_id
            and mr["targetProjectPathWithNamespace"] == args.path and mr["targetBranch"] == args.base,
            "目标仓库或分支不符")
    require(number(mr["sourceProjectId"]) and mr["sourceProjectId"] == args.source_id
            and mr["sourceBranch"] == args.source_branch, "来源仓库或分支不符")
    require(re.search(r"(?<![a-z0-9_-])" + re.escape(args.task) + r"(?![a-z0-9_-])",
                      mr["description"], re.IGNORECASE), "MR 描述未关联独立的开发单 UUID")


def current_patch(patches, expected):
    require(isinstance(patches, list), "未能读取 MR 版本列表")
    sources, ids = {}, set()
    for patch in patches:
        kind, key = patch["relatedMergeItemType"], patch["patchSetBizId"]
        require(kind in ("MERGE_SOURCE", "MERGE_TARGET") and identifier(key) and key not in ids,
                "版本标识重复或无法识别")
        ids.add(key)
        if kind == "MERGE_SOURCE":
            version = patch["versionNo"]
            require(number(version) and version not in sources, "源版本号无效或重复")
            sources[version] = (key, sha(patch["commitId"]))
    require(sources, "没有可见的 MR 源版本")
    latest = max(sources)
    key, commit = sources[latest]
    require(commit == expected, "最新 MR 源版本与回报提交不符")
    return latest, key


PAGE_SIZE = 100
PAGE_LIMIT = 10


@dataclass(frozen=True)
class CheckRun:
    name: str
    suite: int
    writer: str
    writer_type: str
    updated: str
    external: Optional[str]
    created: Optional[str]


def check_run(row, project, expected):
    require(isinstance(row, dict) and number(row.get("id")), "Check Run 缺少有效编号")
    # The list endpoint is scoped to a repository. Reject any contradictory
    # repository fields instead of choosing a repository from the response.
    for field in ("projectId", "repositoryId"):
        if field in row:
            require(number(row[field]) and row[field] == project, "Check Run 仓库不符")
    require(sha(row.get("headSha")) == expected, "Check Run 提交不符")
    status, conclusion = row.get("status"), row.get("conclusion")
    if status in ("queued", "in_progress"):
        raise Unverified("Check Run 尚未完成")
    require(status == "completed", "Check Run 状态未知")
    if conclusion in ("failure", "cancelled", "timed_out"):
        raise Unverified("存在失败、取消或超时的 Check Run，请核实重跑记录")
    require(conclusion == "success", "Check Run 跳过、中立或结论未知，请在平台核实")
    name, updated = row.get("name"), row.get("updatedAt")
    writer, suite = row.get("writer"), row.get("checkSuite")
    require(isinstance(name, str) and name.strip() and isinstance(updated, str) and updated.strip()
            and isinstance(suite, dict) and number(suite.get("id")) and isinstance(writer, dict)
            and identifier(writer.get("id")) and writer.get("type") in ("User", "Bot"),
            "Check Run 名称、套件、写入人或更新时间不完整")
    external, created = row.get("externalId"), row.get("createdAt")
    require((external is None or isinstance(external, str)) and (created is None or isinstance(created, str)),
            "Check Run 外部编号或创建时间格式不符")
    return CheckRun(name, suite["id"], writer["id"], writer["type"], updated, external, created)


def load_runs(get, root, project, expected, *, scan=1):
    path = f"{root}/{project}/checkRuns?ref={expected}"
    runs = {}
    total = None
    for page in range(1, PAGE_LIMIT + 1):
        page_label = f"Check Run 第 {scan} 遍 · 第 {page} 页"
        location = page_label
        try:
            items, headers = get(f"{path}&page={page}&perPage={PAGE_SIZE}", paged=True)
            require(isinstance(items, list), "Check Run 列表格式不符")
            raw_total = headers.get("x-total")
            require(isinstance(raw_total, str) and re.fullmatch(r"0|[1-9][0-9]{0,9}", raw_total),
                    "缺少有效的 Check Run 总数")
            if total is None:
                total = int(raw_total)
                require(total > 0, "指定仓库和提交没有可见的 Check Run")
                require(total <= PAGE_SIZE * PAGE_LIMIT, "Check Run 超过本次核对上限")
            pages = (total + PAGE_SIZE - 1) // PAGE_SIZE
            require(raw_total == str(total) and headers.get("x-total-pages") == str(pages)
                    and headers.get("x-page") == str(page) and headers.get("x-per-page") == str(PAGE_SIZE),
                    "Check Run 分页信息不完整或已变化")
            prev, following = headers.get("x-prev-page"), headers.get("x-next-page")
            empty = (None, "", "0")
            require((prev in empty if page == 1 else prev == str(page - 1))
                    and (following in empty if page == pages else following == str(page + 1)),
                    "Check Run 前后页不连贯")
            require(len(items) == min(PAGE_SIZE, total - len(runs)), "Check Run 分页条数不符")
            for index, row in enumerate(items, 1):
                location = f"{page_label} · 页内第 {index} 项"
                run = check_run(row, project, expected)
                require(row["id"] not in runs, "Check Run 编号重复")
                runs[row["id"]] = run
            location = page_label
            if page == pages:
                require(len(runs) == total, "Check Run 数量不完整")
                return runs
        except Unverified as error:
            # Only local counters and fixed Unverified diagnostics are printable.
            raise Unverified(f"{location} · {error}") from None
    raise Unverified("未能完整读取 Check Run")


def linked_runs(data, args, observed):
    # The MR endpoint doesn't guarantee the structure of each embedded item.
    # Accept only a complete flat list corroborated by the commit endpoint.
    if data is None:
        return 0
    require(isinstance(data, dict) and set(data) <= {"groupedCheckRuns", "tiledCheckRuns"},
            "无法识别 MR 的 Check Run 数据")
    require(data.get("groupedCheckRuns") in (None, []), "无法逐项核实分组 Check Run，请在平台核实")
    items = data.get("tiledCheckRuns")
    if items in (None, []):
        return 0
    require(isinstance(items, list) and observed and args.checks_in,
            "请用 --checks-in 指定已确认的 Check Run 仓库")
    project = args.source_id if args.checks_in == "source" else args.target_id
    embedded = {}
    for row in items:
        run = check_run(row, project, args.sha)
        require(row["id"] not in embedded, "MR 中的 Check Run 编号重复")
        embedded[row["id"]] = run
    require(embedded == observed, "MR 与指定仓库的 Check Run 明细不一致")
    return len(embedded)


def ci_summary(ci):
    require(ci["latest"] is True, "CI 不属于最新 MR 版本")
    count = ci["itemCount"]
    require(type(count) is int and count >= 0, "CI 总数无效")
    if ci["status"] == "FAIL":
        raise Unverified("CI 失败")
    if ci["status"] == "RUNNING":
        raise Unverified("CI 尚未完成")
    require(count, "当前版本没有可见的 CI 记录")
    require(ci["status"] == "PASS", "CI 状态无法识别")
    stats = ci["checkStatInfo"]
    for field in ("errorCount", "failureCount", "inProgressCount", "runningCount", "successCount"):
        require(type(stats[field]) is int and stats[field] == (count if field == "successCount" else 0),
                "CI 汇总与通过数量不符")
    return count


def check_ci(ci, args, observed=None):
    count = ci_summary(ci)
    run_count = linked_runs(ci.get("checkRuns"), args, observed)
    gates, statuses = ci.get("checkList", []), ci.get("commitStatuses", [])
    require(isinstance(gates, list) and isinstance(statuses, list)
            and len(gates) + len(statuses) + run_count == count,
            "CI 明细不全或与总数不符")
    seen = set()
    for item in gates:
        kind = item["ciTestCheckType"]
        require(kind in ("FLOW", "CODE_SCAN") and item["invalid"] is False and item["state"] == "PASS",
                "流水线或代码扫描已失效、未通过或类型未知")
        name = item["taskName"]
        require(isinstance(name, str) and name.strip() and (kind, name) not in seen, "检查名称缺失或重复")
        seen.add((kind, name))
    contexts, ids = {}, set()
    for item in statuses:
        require(item["ciTestCheckType"] == "COMMIT_STATUS" and item["state"] == "success"
                and number(item["projectId"]) and item["projectId"] in (args.source_id, args.target_id)
                and sha(item["sha"]) == args.sha, "提交状态未通过或不属于本次交付")
        context = item["context"]
        require(isinstance(context, str) and context.strip() and context not in contexts
                and number(item["id"]) and item["id"] not in ids, "提交状态标识缺失或重复")
        contexts[context] = item["projectId"]
        ids.add(item["id"])
    for index, (kind, name) in enumerate(args.require_gate, 1):
        require((kind, name) in seen, f"第 {index} 项约定检查缺失，请核对检查类型、任务名和可见权限")
    for index, (side, context) in enumerate(args.require_status, 1):
        project = args.source_id if side == "source" else args.target_id
        require(contexts.get(context) == project,
                f"第 {index} 项约定提交状态缺失，请核对仓库、上下文和可见权限")
    if args.require_run:
        # A repository may report runs independently of the MR's tiled list.
        available = Counter((run.writer_type, run.writer, run.name) for run in (observed or {}).values())
        for index, entry in enumerate(args.require_run, 1):
            require(available[tuple(entry)] == 1,
                    f"第 {index} 项约定 Check Run 未唯一匹配，请核对写入人、名称和重跑记录")
    return count


def ci_snapshot(ci):
    # check_ci has validated unique identities. Preserve all fields (including
    # run IDs and timestamps) but ignore the display order of these three lists.
    ordered = dict(ci)
    if ci.get("checkList"):
        ordered["checkList"] = sorted(ci["checkList"], key=lambda row: (row["ciTestCheckType"], row["taskName"]))
    if ci.get("commitStatuses"):
        ordered["commitStatuses"] = sorted(ci["commitStatuses"], key=lambda row: row["id"])
    runs = ci.get("checkRuns")
    if runs and runs.get("tiledCheckRuns"):
        ordered["checkRuns"] = dict(runs, tiledCheckRuns=sorted(runs["tiledCheckRuns"], key=lambda row: row["id"]))
    return json.dumps(ordered, sort_keys=True, separators=(",", ":"), allow_nan=False)


@dataclass(frozen=True)
class Snapshot:
    version: int
    patch: str
    base: str
    status: str
    updated: Optional[str]
    requirements: Optional[bool]
    conflict: Optional[str]

    def merge_summary(self):
        # Overall merge requirements include more than CI. Keep them distinct.
        if self.conflict == "HAS_CONFLICT":
            return "存在合并冲突"
        if self.requirements is False:
            return "仍有合并要求未满足"
        if self.requirements is True and self.conflict == "NO_CONFLICT":
            return "平台报告卡点通过且无冲突"
        return "尚未确认全部合并要求和冲突状态"


def verify(args, get):
    root = f"/oapi/v1/codeup/organizations/{args.organization}/repositories"
    mr_path = f"{root}/{args.target_id}/changeRequests/{args.local_id}"

    def head(project, name):
        branch = get(f"{root}/{project}/branches/{quote(name, safe='')}")
        require(branch["name"] == name, "分支响应与预期不符")
        return sha(branch["commit"]["id"])

    def snapshot():
        mr = get(mr_path)
        check_mr(mr, args)
        require(head(args.source_id, args.source_branch) == args.sha, "来源分支的最新提交已变化")
        base = head(args.target_id, args.base)
        require(args.base_sha is None or base == args.base_sha, "目标分支基准已变化，请重新审查差异")
        version, key = current_patch(get(mr_path + "/diffs/patches"), args.sha)
        return Snapshot(version, key, base, mr["status"], mr.get("updateTime"),
                        mr.get("allRequirementsPass"), mr.get("conflictCheckStatus"))

    before = snapshot()
    ci_path = mr_path + "/ciCheckList?patchSetBizId=" + before.patch
    ci = get(ci_path)
    runs = {}
    if args.checks_in:
        ci_summary(ci)  # No extra repository reads for an outdated or failed MR.
        project = args.source_id if args.checks_in == "source" else args.target_id
        runs = load_runs(get, root, project, args.sha)
    count = check_ci(ci, args, runs)
    first = ci_snapshot(ci)
    if args.checks_in:
        refreshed_runs = load_runs(get, root, project, args.sha, scan=2)
        if refreshed_runs != runs:
            added = len(refreshed_runs.keys() - runs.keys())
            missing = len(runs.keys() - refreshed_runs.keys())
            changed = sum(runs[key] != refreshed_runs[key] for key in runs.keys() & refreshed_runs.keys())
            raise Unverified(f"两次读取的 Check Run 已变化，新增 {added} 项、缺少 {missing} 项、"
                             f"明细变化 {changed} 项，请重新核对")
    # The same source patch can be rerun without changing the MR or its head.
    # Recheck metadata after paging, then read the original patch's CI again.
    require(snapshot() == before, "核对期间 MR、版本或基准已变化，请重新核对")
    refreshed = get(ci_path)
    check_ci(refreshed, args, runs)
    require(ci_snapshot(refreshed) == first, "两次读取的 MR 检查明细已变化，请重新核对 CI")
    return before, count, len(runs)


def main(argv=None):
    try:
        args = arguments(argv)
        with warnings.catch_warnings():
            warnings.simplefilter("error", getpass.GetPassWarning)
            token = getpass.getpass("云效中心版只读个人令牌（不回显） ")
        require(re.fullmatch(r"[!-~]{1,4096}", token), "令牌为空或格式不符")
        result, count, runs = verify(args, lambda path, **kw: read_json(path, token, **kw))
    except Unverified as exc:
        print(f"MR 未通过核对 · {exc}", file=sys.stderr)
        return 1
    except (EOFError, KeyboardInterrupt, OSError, getpass.GetPassWarning):
        print("未能安全读取令牌或操作已取消", file=sys.stderr)
        return 1
    except (KeyError, TypeError, AttributeError, ValueError):
        print("MR 未通过核对 · 接口返回字段缺失或格式不符", file=sys.stderr)
        return 1
    print(f"MR 元数据匹配 · 源版本 {result.version} · head {args.sha} · base {result.base}")
    if runs:
        location = "来源库" if args.checks_in == "source" else "目标库"
        print(f"{location}该提交可见的 {runs} 项 Check Run 均成功，两次读取一致。")
    if args.require_gate or args.require_status or args.require_run:
        print(f"约定项目均已核对 · 流水线及代码扫描 {len(args.require_gate)} · "
              f"提交状态 {len(args.require_status)} · Check Run {len(args.require_run)}")
    print(f"当前版本可核对的 {count} 项 CI 两次读取一致，均已通过。{result.merge_summary()}。")
    print(f"请独立审查差异、测试与合并要求，验收前复核并传入 --base-sha {result.base}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
