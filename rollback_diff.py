"""Compare development records and shared events in two verified backups from the same Mac."""
import argparse
from contextlib import closing
import hashlib
import json
from pathlib import Path
import sqlite3
import sys

import history_snapshot as snapshot


GROUPS = {
    "进度": {"progress"},
    "问答": {"questions", "answers"},
    "交付与评审": {"prURL", "headSHA", "tests", "prReviews", "prReplies", "originalDelivery"},
    "状态与决定": {"state", "reason", "completion", "cancelRequest", "accepted", "closed"},
}
KNOWN = set().union(*GROUPS.values())


def fingerprint(fields):
    raw = json.dumps(fields, sort_keys=True, separators=(",", ":"), allow_nan=False)
    return hashlib.sha256(raw.encode("ascii")).digest()


def read_events(db):
    # Compare the stored payload verbatim, including legacy event formats.
    events = {}
    for scope, event, raw, pending in db.execute("SELECT s,i,j,p FROM e ORDER BY rowid"):
        key = (scope, event)
        if key in events or not all(isinstance(v, str) for v in (scope, event, raw)):
            raise ValueError("invalid event")
        if type(pending) is not int or pending not in (0, 1):
            raise ValueError("invalid confirmation flag")
        events[key] = (hashlib.sha256(raw.encode("utf-8")).digest(), pending)
    return events


def reordered_scopes(before, after):
    # Both inputs iterate (scope, id) in rowid order. The app reverses some
    # lists on display, but a relative order change is the same either way.
    # Ignore renumbering, insertions, removals and cross-scope interleaving.
    ranks = {key: position for position, key in enumerate(before)}
    last = {}
    changed = set()
    for key in after:
        if key not in ranks:
            continue
        scope = key[0]
        if ranks[key] < last.get(scope, -1):
            changed.add(scope)
        last[scope] = ranks[key]
    return len(changed)


def read_plans(db):
    groups = {}
    child_order = []
    for label, query in (
        ("父任务", "SELECT id,j FROM dev_plan ORDER BY rowid"),
        ("分工", "SELECT i,parent,member,s FROM dev_child ORDER BY rowid"),
        ("交接", "SELECT previous,successor FROM dev_handoff"),
    ):
        rows = {}
        for key, *values in db.execute(query):
            if key in rows:
                raise ValueError("duplicate plan record")
            rows[key] = fingerprint(values)
            if label == "分工":
                # Keep identity by task for edits, but compare order only
                # among tasks that still belong to the same parent.
                child_order.append((values[0], key))
        groups[label] = rows
    return groups, child_order


def read_records(directory, expected_sha256=None):
    metadata = snapshot.verify(directory, expected_sha256=expected_sha256)
    path = directory / snapshot.DATABASE
    jobs = {}
    with closing(sqlite3.connect(path.resolve().as_uri() + "?mode=ro&immutable=1", uri=True)) as db:
        events = read_events(db)
        topics = {device: fingerprint(json.loads(raw, object_pairs_hook=snapshot.unique_fields))
                  for device, raw in db.execute("SELECT device,j FROM remembered_topic")}
        attempts = None
        if "help_draft_attempt" in metadata["counts"]:
            attempts = set(db.execute("SELECT s,i,q FROM help_draft_attempt"))
        plans = read_plans(db) if "dev_plan" in metadata["counts"] else None
        for scope, task, raw in db.execute("SELECT s,i,j FROM development ORDER BY rowid"):
            key = (scope, task)
            if key in jobs:
                raise ValueError("duplicate job")
            job = json.loads(raw)
            fields = {label: fingerprint({k: job[k] for k in names if k in job})
                      for label, names in GROUPS.items()}
            fields["其他字段"] = fingerprint({k: v for k, v in job.items() if k not in KNOWN})
            jobs[key] = fields
        for scope, task, revision in db.execute("SELECT s,i,r FROM development_pending"):
            fields = jobs[scope, task]
            if "待发版本" in fields or not isinstance(revision, str):
                raise ValueError("invalid pending revision")
            fields["待发版本"] = revision
        if snapshot.INBOUND in metadata["counts"]:
            for key in db.execute("SELECT s,i FROM development_inbound_conflict"):
                if "接收冲突" in jobs[key]:
                    raise ValueError("duplicate conflict")
                jobs[key]["接收冲突"] = True
    if snapshot.digest(path) != metadata["sha256"]:
        raise ValueError("backup changed")
    return jobs, snapshot.INBOUND in metadata["counts"], events, plans, attempts, topics


def compare(before, after, *, expected=(None, None)):
    if (before / snapshot.DATABASE).samefile(after / snapshot.DATABASE):
        raise ValueError("same database")
    old, old_conflicts, old_events, old_plans, old_attempts, old_topics = read_records(before, expected[0])
    new, new_conflicts, new_events, new_plans, new_attempts, new_topics = read_records(after, expected[1])
    added = len(new.keys() - old.keys())
    missing = len(old.keys() - new.keys())
    common = old.keys() & new.keys()
    # A missing table means unknown, not an empty set of conflicts.
    labels = [*GROUPS, "其他字段", "待发版本"]
    if old_conflicts and new_conflicts:
        labels.append("接收冲突")
    changed = {key for key in common if any(old[key].get(k) != new[key].get(k) for k in labels)}
    # Reservation is independent of a reply: even a failed draft consumes the attempt.
    attempts_unknown = old_attempts is None or new_attempts is None
    if not attempts_unknown:
        affected = {(scope, task) for scope, task, _ in old_attempts ^ new_attempts} & common
        changed.update(affected)
    lines = [f"升级后新增 {added} 单 · 缺少 {missing} 单 · 原单变化 {len(changed)} 单"]
    if old_topics != new_topics:
        edits = sum(old_topics[k] != new_topics[k] for k in old_topics.keys() & new_topics.keys())
        lines.append(f"记忆主题新增 {len(new_topics.keys() - old_topics.keys())} 台 · "
                     f"缺少 {len(old_topics.keys() - new_topics.keys())} 台 · 变化 {edits} 台")
    if attempts_unknown:
        lines.append("旧库未记录求助起草尝试，无法完整比较")
    elif old_attempts != new_attempts:
        lines.append(f"求助起草尝试新增 {len(new_attempts - old_attempts)} 条 · 缺少 {len(old_attempts - new_attempts)} 条"
                     f" · 涉及原单 {len(affected)} 单（仅统计两份备份共有的单）")
    event_added = len(new_events.keys() - old_events.keys())
    event_missing = len(old_events.keys() - new_events.keys())
    event_changed = sum(old_events[key] != new_events[key] for key in old_events.keys() & new_events.keys())
    lines.append(f"共享事件新增 {event_added} 条 · 缺少 {event_missing} 条 · 存储内容或确认标记变化 {event_changed} 条")
    if old_plans is None or new_plans is None:
        lines.append("旧库未记录分工与交接，无法完整比较")
        plans_pending = True
    else:
        old_groups, old_children = old_plans
        new_groups, new_children = new_plans
        # All parent plans share a single list, regardless of project.
        parents_reordered = reordered_scopes(((None, key) for key in old_groups["父任务"]),
                                             ((None, key) for key in new_groups["父任务"]))
        children_reordered = reordered_scopes(old_children, new_children)
        plans_pending = old_groups != new_groups or parents_reordered or children_reordered
        if parents_reordered:
            lines.append("原有父任务相对顺序变化")
        if children_reordered:
            lines.append(f"原有分工单相对顺序变化 {children_reordered} 个父任务")
        for label, left in old_groups.items():
            right = new_groups[label]
            if left != right:
                edits = sum(left[k] != right[k] for k in left.keys() & right.keys())
                lines.append(f"{label}新增 {len(right.keys() - left.keys())} 条 · 缺少 {len(left.keys() - right.keys())} 条 · 变化 {edits} 条")
    old_unconfirmed = sum(flag for _, flag in old_events.values())
    new_unconfirmed = sum(flag for _, flag in new_events.values())
    unresolved = bool(old_unconfirmed or new_unconfirmed)
    for label, left, right in (("共享事件", old_events, new_events), ("开发单", old, new)):
        reordered = reordered_scopes(left, right)
        if reordered:
            lines.append(f"原有{label}相对顺序变化 {reordered} 个分区")
            unresolved = True
    if old_unconfirmed or new_unconfirmed:
        lines.append(f"未确认共享事件 · 升级前 {old_unconfirmed} 条 · 升级后 {new_unconfirmed} 条")
    for title, jobs, has_conflicts in (("升级前", old, old_conflicts), ("升级后", new, new_conflicts)):
        pending = sum("待发版本" in fields for fields in jobs.values())
        conflicts = sum("接收冲突" in fields for fields in jobs.values())
        overlap = sum("待发版本" in fields and "接收冲突" in fields for fields in jobs.values())
        if pending or conflicts:
            unresolved = True
            detail = (f"接收冲突 {conflicts} 单 · 重叠 {overlap} 单 · 合计 {pending + conflicts - overlap} 单"
                      if has_conflicts else "接收冲突未知")
            lines.append(f"{title}待发 {pending} 单 · {detail}")
    if not old and not new:
        lines.append("两份备份都没有开发单，请核对备份来源")
    if not (old_conflicts and new_conflicts):
        lines.append("旧库未记录接收冲突，无法完整比较")
    for label in labels:
        count = sum(old[key].get(label) != new[key].get(label) for key in changed)
        if count:
            lines.append(f"{label}变化 {count} 单")
    incomplete = attempts_unknown or plans_pending or not common or not (old_conflicts and new_conflicts)
    return bool(incomplete or unresolved or added or missing or changed or old_events != new_events
                or old_topics != new_topics), lines


def main(args=None):
    parser = argparse.ArgumentParser(description="只读比较同一台 Mac 升级前后的两份独立备份，按历史分区和原单统计差异")
    parser.add_argument("before", type=Path, help="升级前的备份目录")
    parser.add_argument("after", type=Path, help="升级后的备份目录")
    parser.add_argument("--expect-sha256", nargs=2, action="append", metavar=("BEFORE", "AFTER"),
                        help="按顺序核对升级前、升级后创建备份时另存的两个 SHA-256")
    options = parser.parse_args(args)
    if options.expect_sha256 and len(options.expect_sha256) != 1:
        print("只能指定一组升级前后的 SHA-256", file=sys.stderr)
        return 2
    try:
        expected = options.expect_sha256[0] if options.expect_sha256 else (None, None)
        pending, lines = compare(options.before, options.after, expected=expected)
    except (OSError, sqlite3.Error, ValueError, TypeError, KeyError, RecursionError):
        print("无法比较，请分别验证两份独立备份，确认使用不同的数据库文件。", file=sys.stderr)
        if options.expect_sha256:
            print("请核对另存的 SHA-256 和升级前后目录的顺序。", file=sys.stderr)
        return 2
    print(*lines, sep="\n")
    print("待核对" if pending else "已比较的开发单、共享事件、分工交接和记忆主题记录一致", "· 未核对成员备注和实时绑定等其他记录，不能据此直接回退")
    return int(pending)


if __name__ == "__main__":
    sys.exit(main())
