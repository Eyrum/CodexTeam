"""Read a Codeup Central MR independently. Never run code or accept the delivery."""
import argparse
import getpass
import http.client
import json
import re
import sys
import uuid
import warnings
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


def arguments(argv):
    parser = argparse.ArgumentParser(description="只读核对云效中心版 Codeup MR 与当前版本的 CI")
    for key in ("organization", "upstream", "url", "author-id", "source-branch", "base", "task", "sha"):
        parser.add_argument("--" + key, required=True)
    for key in ("source-id", "target-id"):
        parser.add_argument("--" + key, required=True, type=int)
    parser.add_argument("--base-sha", help="复核时填首次读取的目标分支提交")
    args = parser.parse_args(argv)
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
    try:
        args.task = str(uuid.UUID(args.task))
    except ValueError:
        raise Unverified("需要开发单 UUID") from None
    return args


def read_json(path, token):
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
        return json.loads(data)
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


def check_ci(ci, args):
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
    # The MR API does not define the fields of grouped/tiled Check Run entries.
    # Never infer their commit or conclusion from the tab status alone.
    runs = ci.get("checkRuns")
    require(runs is None or (isinstance(runs, dict) and all(v in (None, []) for v in runs.values())),
            "存在无法逐项核实的 Check Run，请在平台核对")
    gates, statuses = ci.get("checkList", []), ci.get("commitStatuses", [])
    require(isinstance(gates, list) and isinstance(statuses, list) and len(gates) + len(statuses) == count,
            "CI 明细不全或与总数不符")
    seen = set()
    for item in gates:
        kind = item["ciTestCheckType"]
        require(kind in ("FLOW", "CODE_SCAN") and item["invalid"] is False and item["state"] == "PASS",
                "流水线或代码扫描已失效、未通过或类型未知")
        name = item["taskName"]
        require(isinstance(name, str) and name.strip() and (kind, name) not in seen, "检查名称缺失或重复")
        seen.add((kind, name))
    contexts, ids = set(), set()
    for item in statuses:
        require(item["ciTestCheckType"] == "COMMIT_STATUS" and item["state"] == "success"
                and number(item["projectId"]) and item["projectId"] in (args.source_id, args.target_id)
                and sha(item["sha"]) == args.sha, "提交状态未通过或不属于本次交付")
        context = item["context"]
        require(isinstance(context, str) and context.strip() and context not in contexts
                and number(item["id"]) and item["id"] not in ids, "提交状态标识缺失或重复")
        contexts.add(context)
        ids.add(item["id"])
    return count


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
    count = check_ci(get(mr_path + "/ciCheckList?patchSetBizId=" + before.patch), args)
    require(snapshot() == before, "核对期间 MR、版本或基准已变化，请重新核对")
    return before, count


def main(argv=None):
    try:
        args = arguments(argv)
        with warnings.catch_warnings():
            warnings.simplefilter("error", getpass.GetPassWarning)
            token = getpass.getpass("云效中心版只读个人令牌（不回显） ")
        require(re.fullmatch(r"[!-~]{1,4096}", token), "令牌为空或格式不符")
        result, count = verify(args, lambda path: read_json(path, token))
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
    print(f"当前版本可核对的 {count} 项 CI 均通过。{result.merge_summary()}。")
    print(f"请独立审查差异、测试与合并要求，验收前复核并传入 --base-sha {result.base}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
