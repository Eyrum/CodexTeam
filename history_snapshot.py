"""Create, check or stage a local Codex Team history copy. Never replace a live store."""
import argparse
import atexit
import base64
from contextlib import closing, contextmanager
import ctypes
import errno
import fcntl
from functools import partial
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import sys
import tempfile
import time


DATABASE = "events.sqlite"
MANIFEST = "snapshot.json"
INBOUND = "development_inbound_conflict"
TABLES = {
    "e": ("s", "i", "j", "p"),
    "development": ("s", "i", "j"),
    "development_pending": ("s", "i", "r"),
    "help_draft_attempt": ("s", "i", "q"),
    "remembered_topic": ("device", "j"),
    "member_alias": ("device", "name"),
    "dev_plan": ("id", "j"),
    "dev_child": ("parent", "member", "s", "i"),
    "dev_handoff": ("previous", "successor"),
}


BUILD_15_TABLES = {"e", "development", "development_pending", "remembered_topic"}


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def require_file(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError("需要本机常规文件，不能使用符号链接")


def check_schema(db):
    if db.execute("PRAGMA user_version").fetchone() != (1,):
        raise ValueError("仅支持版本 1 的历史库，未转换数据")
    tables = {row[0] for row in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    # Builds through 38 have no inbound markers. Keep their original manifest
    # counts intact so existing backups still verify without modification.
    schema = TABLES.copy()
    # Match the complete pre-planning layout, never a partial modern schema.
    if tables == BUILD_15_TABLES:
        schema = {name: columns for name, columns in TABLES.items() if name in tables}
    if INBOUND in tables:
        schema[INBOUND] = ("s", "i")
    for name, expected in schema.items():
        if name not in tables or tuple(row[1] for row in db.execute(f"PRAGMA table_info({name})")) != expected:
            raise ValueError("历史库表结构不匹配")
    return schema


def topic_category():
    # Use the same system ICU categories for stored plans and remembered
    # bindings, including letters newer than the system Python database.
    try:
        category = ctypes.CDLL("/usr/lib/libicucore.dylib").u_charType
    except (OSError, AttributeError):
        raise ValueError("无法读取系统字符分类，未核对主题") from None
    category.argtypes = [ctypes.c_int32]
    category.restype = ctypes.c_int8
    return category


def check_plan_records(db):
    invalid = "父任务编号、名称、主题或归档记录异常，请保留原库并核对备份"
    category = None
    for identifier, raw in db.execute("""
            SELECT id, CASE WHEN typeof(j)='text' AND json_valid(j) THEN j END
            FROM dev_plan"""):
        if category is None:
            category = topic_category()
        try:
            plan = json.loads(raw, object_pairs_hook=unique_fields)
            if not (isinstance(plan, dict) and canonical_uuid(identifier) and plan.get("id") == identifier):
                raise ValueError
            title, topic = plan.get("title"), plan.get("topic")
            if not (valid_single_line(title) and len(title.encode("utf-8")) <= 180
                    and isinstance(topic, dict)
                    and all(valid_remembered_name(topic.get(k), category) for k in ("projectId", "conversationId"))):
                raise ValueError
            # Build 25 has neither field. Restoring an archived plan clears
            # the timestamp but deliberately keeps a new revision.
            stamp, revision = plan.get("archivedAt"), plan.get("revision")
            if revision is not None and not valid_uuid(revision):
                raise ValueError
            if stamp is not None and not (type(stamp) in (int, float) and abs(stamp) <= sys.float_info.max
                                          and revision is not None):
                raise ValueError
        except (ValueError, TypeError, RecursionError):
            raise ValueError(invalid) from None


def check_plans(db):
    # These links have no foreign keys in version 1. A valid SQLite file can
    # still have a missing assignment or join two unrelated pieces of work.
    # Check the logical keys even when a rebuilt table lacks its unique indexes.
    # A middle job may be both successor and predecessor, once on each side.
    for table, column, label in (("dev_plan", "id", "父任务"), ("dev_child", "i", "分工原单"),
                                 ("dev_handoff", "previous", "交接原单"),
                                 ("dev_handoff", "successor", "交接接续单")):
        if db.execute(f"SELECT 1 FROM {table} GROUP BY {column} COLLATE BINARY "
                      f"HAVING count(*) > 1 OR typeof({column}) != 'text' OR {column} = '' LIMIT 1").fetchone():
            raise ValueError(f"{label}编号重复或无效")
    check_plan_records(db)
    if db.execute("""SELECT 1 FROM dev_child c
                     LEFT JOIN dev_plan p ON p.id=c.parent
                     LEFT JOIN development d ON d.s=c.s AND d.i=c.i
                     WHERE p.id IS NULL OR d.i IS NULL
                        OR typeof(c.member) != 'integer' OR c.member NOT BETWEEN 1 AND 4
                        OR json_extract(d.j,'$.taskId') IS NOT c.i
                        OR json_type(d.j,'$.incoming') IS NOT 'false' LIMIT 1""").fetchone():
        raise ValueError("分工缺少父任务或与原开发单不匹配")
    if db.execute("""SELECT 1 FROM dev_child GROUP BY parent,member HAVING count(DISTINCT s)>1
                     UNION ALL
                     SELECT 1 FROM dev_child GROUP BY parent,s HAVING count(DISTINCT member)>1
                     LIMIT 1""").fetchone():
        raise ValueError("分工与原成员不匹配")
    # The coordinator inserts every successor after its predecessor. This
    # strict order also rules out cycles without a recursive traversal.
    if db.execute("""SELECT 1 FROM dev_handoff h
                     LEFT JOIN dev_child a ON a.i=h.previous
                     LEFT JOIN dev_child b ON b.i=h.successor
                     LEFT JOIN development d ON d.s=a.s AND d.i=a.i
                     WHERE a.i IS NULL OR b.i IS NULL OR a.parent<>b.parent
                        OR a.rowid>=b.rowid OR a.member=b.member OR a.s=b.s
                        OR json_type(d.j,'$.closed') IS NOT 'true'
                        OR json_type(d.j,'$.accepted')='true'
                        OR coalesce(json_extract(d.j,'$.state'),'') NOT IN ('blocked','cancelled','rejected')
                     LIMIT 1""").fetchone():
        raise ValueError("交接记录与原单或接续单不匹配")


def foundation_set(identifier, *, union_with=None):
    # Use the same OS Unicode tables as Swift, including supplementary scalars.
    cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
    predefined = cf.CFCharacterSetGetPredefined
    predefined.argtypes = [ctypes.c_int]
    predefined.restype = ctypes.c_void_p
    contains = cf.CFCharacterSetIsLongCharacterMember
    contains.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
    contains.restype = ctypes.c_bool
    charset = predefined(identifier)
    if not charset:
        raise ValueError("无法读取系统字符集")
    if union_with is not None:
        # Match CharacterSet.controlCharacters.union(.newlines). Querying
        # the two predefined sets separately can misclassify U+E0101.
        copy = cf.CFCharacterSetCreateMutableCopy
        copy.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
        copy.restype = ctypes.c_void_p
        union = cf.CFCharacterSetUnion
        union.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
        union.restype = None
        release = cf.CFRelease
        release.argtypes = [ctypes.c_void_p]
        release.restype = None
        other = predefined(union_with)
        if not other:
            raise ValueError("无法读取系统字符集")
        charset = copy(None, charset)
        if not charset:
            raise ValueError("无法复制系统字符集")
        atexit.register(release, charset)
        union(charset, other)
    return lambda c: contains(charset, ord(c))


is_forbidden = foundation_set(1, union_with=15)  # kCFCharacterSetControl ∪ kCFCharacterSetNewline
is_whitespace = foundation_set(3)  # kCFCharacterSetWhitespaceAndNewline


def valid_single_line(text):
    return (isinstance(text, str) and len(text.encode("utf-8")) <= 600
            and any(not is_whitespace(c) for c in text)
            and not any(is_forbidden(c) for c in text))


def valid_uuid(value):
    return isinstance(value, str) and re.fullmatch(r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", value)


def canonical_uuid(value):
    return valid_uuid(value) and value == value.upper()


def check_progress(job):
    # Match DevProgress.validate and the lifecycle states that retain progress.
    # JSONEncoder stores Date as seconds relative to the Foundation reference date.
    progress = job.get("progress")
    if progress is None:
        return
    invalid = "开发单进度的状态、序号、阶段、摘要或时间无效"
    if not isinstance(progress, dict):
        raise ValueError(invalid)
    seq, stamp = progress.get("seq"), progress.get("updatedAt")
    message = progress.get("message")
    if not (job.get("state") in ("claimed", "submitted", "blocked", "completed", "cancelled")
            and type(seq) is int and 0 < seq <= 2**63 - 1
            and progress.get("phase") in ("developing", "testing", "waiting_approval", "publishing", "network_issue")
            and type(stamp) in (int, float) and abs(stamp) <= sys.float_info.max
            and valid_single_line(message) and len(message.encode("utf-8")) <= 240):
        raise ValueError(invalid)


def check_clarifications(job):
    # Mirror DevJob.validateClarifications. Only the last question may be open.
    def require(condition):
        if not condition:
            raise ValueError("开发单澄清、求助或进度引用不匹配")

    questions, answers = job.get("questions"), job.get("answers")
    progress = job.get("progress")
    require(progress is None or isinstance(progress, dict))
    through = (progress or {}).get("answeredThrough")
    if questions is None and answers is None and through is None:
        return
    require(job.get("state") in ("claimed", "submitted", "completed", "blocked", "cancelled"))
    require(isinstance(questions, list) and 1 <= len(questions) <= 3)
    require(answers is None or (isinstance(answers, list) and answers))
    replies = answers or []
    require(0 <= len(questions) - len(replies) <= 1)
    for entry in questions + replies:
        require(isinstance(entry, dict) and valid_uuid(entry.get("questionId")))
        require(valid_single_line(entry.get("text")))
    ids = [question["questionId"].lower() for question in questions]
    require(len(set(ids)) == len(ids))
    require(all(question.get("kind") in (None, "help") for question in questions))
    for index, reply in enumerate(replies):
        require(reply["questionId"].lower() == ids[index])
        kind = reply.get("kind")
        if questions[index].get("kind") == "help":
            require(kind == "advice" or (kind == "declined" and reply["text"] == "本次暂不协助"))
        else:
            require(kind is None)
    if through is not None:
        require(valid_uuid(through) and through.lower() in ids[:len(replies)])


def check_review(job):
    # Follow DevJob.requestingReview / respondingToReview in order. An
    # explanation leaves the commit unchanged. A repair advances it.
    def require(condition):
        if not condition:
            raise ValueError("评审、回应与修复交付记录不一致")

    def sha(value):
        require(isinstance(value, str) and re.fullmatch(r"[0-9a-fA-F]{40}", value))
        return value.lower()

    def single_line(text):
        require(valid_single_line(text))

    def delivery(item, *, repair=False):
        require(isinstance(item, dict))
        tests = item.get("tests")
        if repair:
            single_line(tests)
        else:
            require(isinstance(tests, str) and len(tests.encode("utf-8")) <= 6000
                    and any(not is_whitespace(c) for c in tests))
        return sha(item.get("headSHA")), tests

    def review_id(item):
        require(isinstance(item, dict))
        single_line(item.get("text"))
        value = item.get("reviewId")
        require(valid_uuid(value))
        return value.lower()

    reviews = job.get("prReviews")
    replies = job.get("prReplies", [])
    original = job.get("originalDelivery")
    repo, url = job.get("repository"), job.get("prURL")
    require(isinstance(repo, str) and isinstance(url, str))
    is_codeup = repo.startswith("codeup:")
    if is_codeup:
        path = repo[len("codeup:"):]
        require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*(?:/[A-Za-z0-9][A-Za-z0-9_.-]*)+", path)
                and len(repo) <= 512 and not path.lower().endswith(".git"))
        prefix = f"https://codeup.aliyun.com/{path}/change/"
    else:
        require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9_.-]{1,100}", repo)
                and not repo.endswith(("/.", "/..")))
        prefix = f"https://github.com/{repo}/pull/"
    require(url.startswith(prefix) and re.fullmatch(r"[1-9][0-9]{0,18}", url[len(prefix):]))
    if is_codeup:
        require(int(url[len(prefix):]) <= 2**63 - 1)
    require(job.get("state") == "submitted" and isinstance(reviews, list) and 1 <= len(reviews) <= 3)
    require(isinstance(replies, list) and len(reviews) - len(replies) in (0, 1))
    for field in ("accepted", "closed"):
        require(job.get(field) is None or job[field] is True)
    if len(reviews) != len(replies):
        require(not job.get("accepted") and not job.get("closed"))
    require(not job.get("closed") or job.get("accepted") is True)
    current = delivery(job)
    expected = current if original is None else delivery(original)
    seen_ids, reviewed = set(), set()
    repaired = False
    for index, request in enumerate(reviews):
        key = review_id(request)
        require(key not in seen_ids and sha(request.get("reviewedSHA")) == expected[0])
        seen_ids.add(key)
        reviewed.add(expected[0])
        if index < len(replies):
            reply = replies[index]
            require(review_id(reply) == key)
            if reply.get("delivery") is not None:
                expected = delivery(reply["delivery"], repair=True)
                require(expected[0] not in reviewed)
                repaired = True
    require(repaired == (original is not None) and current == expected)


def unique_fields(pairs):
    item = dict(pairs)
    if len(item) != len(pairs):
        raise ValueError("重复字段")
    return item


def valid_remembered_name(name, category):
    if not isinstance(name, str) or not name:
        return False
    letters_and_numbers = (1, 2, 3, 4, 5, 9, 10, 11)
    if len(name) <= 64 and all(category(ord(c)) in letters_and_numbers or (i and c in "_.-")
                               for i, c in enumerate(name)):
        return True

    # Swift can store one letter as several scalars, e.g. U+0958 in NFC.
    # Walk the system's character boundaries instead of counting code points.
    try:
        data = name.encode("utf-16-le")
        icu = ctypes.CDLL("/usr/lib/libicucore.dylib")
        open_breaks, advance, close = icu.ubrk_open, icu.ubrk_next, icu.ubrk_close
    except (UnicodeError, OSError, AttributeError):
        return False
    integer = ctypes.c_int32
    open_breaks.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_void_p, integer, ctypes.POINTER(integer)]
    open_breaks.restype = ctypes.c_void_p
    advance.argtypes = close.argtypes = [ctypes.c_void_p]
    advance.restype = integer
    close.restype = None
    error = integer()
    iterator = open_breaks(0, b"root", data, len(data) // 2, ctypes.byref(error))  # UBRK_CHARACTER
    if not iterator:
        return False
    try:
        if error.value > 0:
            return False
        start = 0
        for index in range(64):
            end = advance(iterator)
            if end == -1:
                return start == len(data) // 2
            if not start < end <= len(data) // 2:
                return False
            char = data[start*2:end*2].decode("utf-16-le")
            if category(ord(char[0])) not in letters_and_numbers and not (index and char in "_.-"):
                return False
            start = end
        return start == len(data) // 2
    finally:
        close(iterator)


def check_remembered_topics(db):
    invalid = "记忆主题或设备标记无效，请在原应用核对上次绑定"
    if db.execute("SELECT 1 FROM remembered_topic GROUP BY device HAVING count(*) > 1 LIMIT 1").fetchone():
        raise ValueError(invalid)
    category = None
    for device, raw in db.execute("SELECT device,j FROM remembered_topic"):
        try:
            key = base64.b64decode(device, validate=True)
            topic = json.loads(raw, object_pairs_hook=unique_fields)
        except (ValueError, TypeError, RecursionError):
            raise ValueError(invalid) from None
        if (len(key) != 32 or base64.b64encode(key).decode("ascii") != device or
                not isinstance(raw, str) or not isinstance(topic, dict)):
            raise ValueError(invalid)
        if category is None:
            category = topic_category()
        for name in (topic.get("projectId"), topic.get("conversationId")):
            if not valid_remembered_name(name, category):
                raise ValueError(invalid)


def check_lifecycle(job):
    # Match DevLifecycle.validReview even when no PR review thread exists.
    accepted, closed = job.get("accepted"), job.get("closed")
    request = job.get("cancelRequest")
    if request is not None and not valid_single_line(request):
        raise ValueError("开发单取消请求无效")
    if accepted is None and closed is None and request is None:
        return
    if any(value is not None and type(value) is not bool for value in (accepted, closed)):
        raise ValueError("开发单验收或关闭标记类型无效")
    state = job.get("state")
    if state in ("completed", "submitted"):
        valid = not closed or accepted
    elif state in ("cancelled", "rejected", "blocked"):
        valid = not accepted
    else:
        valid = state in ("sending", "pending", "approved", "claimed") and not accepted and not closed
    if not valid:
        raise ValueError("开发单状态与验收或关闭标记不符")


def check_jobs(db):
    for task, raw in db.execute("SELECT i,j FROM development"):
        try:
            job = json.loads(raw, object_pairs_hook=unique_fields)
        except (ValueError, TypeError, RecursionError):
            raise ValueError("开发单记录格式无效或字段重复") from None
        if not isinstance(job, dict) or job.get("taskId") != task:
            raise ValueError("开发单编号与原记录不匹配")
        check_progress(job)
        check_clarifications(job)
        if any(job.get(field) is not None for field in ("prReviews", "prReplies", "originalDelivery")):
            check_review(job)
        check_lifecycle(job)


def check_help_attempts(db):
    # The app reserves one draft per (scope, task, question), even if generation
    # fails. Answered requests remain in the history after the task is closed.
    invalid = "求助起草记录与本机发单或求助编号不匹配"
    if db.execute("""SELECT 1 FROM help_draft_attempt
                     GROUP BY s,i,q HAVING count(*) > 1 LIMIT 1""").fetchone():
        raise ValueError(invalid)
    for task, question, raw in db.execute("""
            SELECT a.i,a.q,d.j FROM help_draft_attempt a
            LEFT JOIN development d ON d.s=a.s AND d.i=a.i"""):
        if raw is None or not all(canonical_uuid(key) for key in (task, question)):
            raise ValueError(invalid)
        job = json.loads(raw)  # check_jobs already checked the JSON and task ID.
        questions = job.get("questions")
        if job.get("incoming") is not False or not isinstance(questions, list):
            raise ValueError(invalid)
        matches = [entry for entry in questions if isinstance(entry, dict)
                   and isinstance(entry.get("questionId"), str) and entry["questionId"].upper() == question]
        if len(matches) != 1 or matches[0].get("kind") != "help":
            raise ValueError(invalid)


def check_event_receipts(db):
    # Older snapshots can lack the primary key. Confirmation must still
    # address exactly one event within the scope, independent of payload format.
    if db.execute("""SELECT 1 FROM e WHERE typeof(p) != 'integer' OR p NOT IN (0,1)
                     LIMIT 1""").fetchone():
        raise ValueError("共享事件确认标记无效")
    if db.execute("""SELECT 1 FROM e WHERE typeof(s) != 'text' OR typeof(i) != 'text'
                     OR typeof(j) != 'text' OR i = '' OR j = ''
                     OR instr(s,char(0)) OR instr(i,char(0)) LIMIT 1""").fetchone():
        raise ValueError("共享事件分区、编号或内容无效")
    if db.execute("""SELECT 1 FROM e GROUP BY s COLLATE BINARY,i COLLATE BINARY
                     HAVING count(*) > 1 LIMIT 1""").fetchone():
        raise ValueError("同一分区的共享事件编号重复")


def describe(path):
    # Only sealed, single-file copies are opened immutable. A source may have
    # committed transactions in WAL and must always use SQLite's normal reader.
    with closing(sqlite3.connect(path.resolve().as_uri() + "?mode=ro&immutable=1", uri=True)) as db:
        schema = check_schema(db)
        if db.execute("PRAGMA integrity_check").fetchall() != [("ok",)]:
            raise ValueError("历史库完整性检查失败")
        check_remembered_topics(db)
        # Older or rebuilt tables may have the expected columns but no primary key.
        for table, label in (("development", "开发单"), ("development_pending", "待同步记录"),
                             (INBOUND, "接收冲突记录")):
            if table in schema and db.execute(
                    f"SELECT 1 FROM {table} GROUP BY s COLLATE BINARY,i COLLATE BINARY "
                    "HAVING count(*) > 1 LIMIT 1").fetchone():
                raise ValueError(f"同一分区内的{label}重复，请核对原库")
        check_event_receipts(db)
        # The app acknowledges by exact scope, task UUID and revision UUID.
        for scope, task, revision, original in db.execute("""
                SELECT p.s,p.i,p.r,d.i FROM development_pending p
                LEFT JOIN development d ON d.s COLLATE BINARY=p.s AND d.i COLLATE BINARY=p.i"""):
            if original is None:
                raise ValueError("待同步记录缺少原单")
            if (not isinstance(scope, str) or "\x00" in scope
                    or not canonical_uuid(task) or not canonical_uuid(revision)):
                raise ValueError("待同步分区、原单编号或版本编号格式无效")
        check_jobs(db)
        if "help_draft_attempt" in schema:
            check_help_attempts(db)
        if "dev_plan" in schema:
            check_plans(db)
        if INBOUND in schema:
            for scope, task, original in db.execute("""
                    SELECT c.s,c.i,d.i FROM development_inbound_conflict c
                    LEFT JOIN development d ON d.s COLLATE BINARY=c.s AND d.i COLLATE BINARY=c.i"""):
                if original is None:
                    raise ValueError("接收冲突记录缺少原单")
                if not isinstance(scope, str) or "\x00" in scope or not canonical_uuid(task):
                    raise ValueError("接收冲突分区或原单编号格式无效")
        counts = {name: db.execute(f"SELECT count(*) FROM {name}").fetchone()[0] for name in schema}
        counts["unconfirmed"] = db.execute("SELECT count(*) FROM e WHERE p=1").fetchone()[0]
    return dict(format=1, schema=1, sha256=digest(path), counts=counts)


def inbox_history(path):
    return path.name.casefold() == DATABASE and path.parent.name.casefold() == "history"


def check_directory(path, fd):
    if not os.path.samestat(os.fstat(fd), path.stat()):
        raise ValueError("收件箱或目标目录路径已改变，请重新核对后再试")


@contextmanager
def open_directory(path, *, lock, check_on_exit=True):
    fd = os.open(path.resolve(strict=True), os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC | os.O_NOFOLLOW)
    try:
        if lock:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise ValueError("收件箱正在使用，请按 ⌘Q 退出应用或等备份、还原完成后重试") from None
        check_directory(path, fd)
        yield fd
        if check_on_exit:
            check_directory(path, fd)
    finally:
        os.close(fd)


def check_source(source, resolved, original):
    if source.resolve(strict=True) != resolved or not os.path.samestat(original, resolved.lstat()):
        raise ValueError("收件箱路径已改变，请重新核对后再试")


@contextmanager
def _locked_source(source):
    """Match InboxOwner for <inbox>/History/events.sqlite, including inbox aliases."""
    require_file(source)
    resolved = source.resolve(strict=True)
    if inbox_history(source) and source.parent.is_symlink():
        raise ValueError("History 目录不能重定向，请核对收件箱位置")
    original = resolved.lstat()
    if not inbox_history(resolved):
        yield resolved, partial(check_source, source, resolved, original)
        return

    inbox = resolved.parent.parent
    with open_directory(inbox, lock=True, check_on_exit=False) as fd:
        def validate():
            check_source(source, resolved, original)
            check_directory(inbox, fd)

        validate()
        yield resolved, validate


@contextmanager
def exclusive_source(source):
    with _locked_source(source) as (resolved, validate):
        yield resolved
        validate()


def backup(source, directory):
    with _locked_source(source) as (locked, validate):
        with new_directory(directory, before_rename=validate) as staged:
            return _copy_history(locked, staged)


def closed_wal_stamp(source):
    # A sidecar, even an empty one, rules out copying just the main file.
    for suffix in ("-wal", "-shm", "-journal"):
        try:
            Path(str(source) + suffix).lstat()
        except FileNotFoundError:
            continue
        raise ValueError("无法读取历史库日志，请保留原库和所有日志后检查文件权限")
    require_file(source)
    info = source.stat()
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


@contextmanager
def read_history(source, parent):
    with closing(sqlite3.connect(source.as_uri() + "?mode=ro", uri=True)) as db:
        try:
            check_schema(db)
        except sqlite3.OperationalError as exc:
            if not inbox_history(source) or str(exc) != "unable to open database file":
                raise
            with source.open("rb") as stream:
                header = stream.read(20)
            if not header.startswith(b"SQLite format 3\0") or header[18:20] != b"\x02\x02":
                raise
        else:
            yield db
            return

    # macOS system SQLite can refuse a cleanly closed WAL database without
    # sidecars in read-only mode. Only use immutable on an isolated copy.
    with tempfile.TemporaryDirectory(dir=parent) as work:
        data = Path(work) / DATABASE
        data.touch(mode=0o600, exist_ok=False)
        stamp = closed_wal_stamp(source)
        shutil.copyfile(source, data)
        if closed_wal_stamp(source) != stamp:
            raise ValueError("历史库在备份期间发生变化，请退出应用后重试")
        with closing(sqlite3.connect(data.resolve().as_uri() + "?mode=ro&immutable=1", uri=True)) as db:
            check_schema(db)
            yield db


def _copy_history(source, directory):
    with read_history(source, directory.parent) as db:
        started = time.monotonic()

        def progress(status, remaining, total):
            if time.monotonic() - started > 60:
                raise ValueError("历史库复制超时，请退出应用后再试")

        # Some system SQLite builds keep an unused -shm after switching the
        # copy out of WAL mode. Publish only the checked standalone database.
        with tempfile.TemporaryDirectory(dir=directory) as work:
            data = Path(work) / DATABASE
            data.touch(mode=0o600, exist_ok=False)
            with closing(sqlite3.connect(data)) as target:
                db.backup(target, pages=256, progress=progress)
                if target.execute("PRAGMA journal_mode=DELETE").fetchone() != ("delete",):
                    raise ValueError("无法生成独立副本")
            if any((Path(work) / (DATABASE + suffix)).exists() for suffix in ("-wal", "-journal")):
                raise ValueError("临时副本仍依赖数据库日志")
            metadata = describe(data)
            with open_directory(directory, lock=False) as fd:
                publish_exclusive(fd, data.relative_to(directory), DATABASE)
    manifest = directory / MANIFEST
    manifest.touch(mode=0o600, exist_ok=False)
    manifest.write_text(json.dumps(metadata, sort_keys=True) + "\n", encoding="utf-8")
    if set(directory.iterdir()) != {manifest, directory / DATABASE}:
        raise ValueError("备份临时目录出现额外文件，请重新备份")
    return verify(directory)


def verify(directory, *, expected_sha256=None):
    if expected_sha256 is not None and not re.fullmatch(r"[0-9a-fA-F]{64}", expected_sha256):
        raise ValueError("预期 SHA-256 应为 64 位十六进制字符")
    if directory.is_symlink() or not directory.is_dir():
        raise ValueError("请指定独立的备份目录")
    data = directory / DATABASE
    manifest = directory / MANIFEST
    require_file(data)
    require_file(manifest)
    if any((directory / (DATABASE + suffix)).exists() for suffix in ("-wal", "-shm", "-journal")):
        raise ValueError("备份含有数据库日志或共享内存文件，请重新备份")
    if manifest.stat().st_size > 4096:
        raise ValueError("备份清单异常")
    try:
        metadata = json.loads(manifest.read_text(encoding="utf-8"), object_pairs_hook=unique_fields)
    except (ValueError, RecursionError):
        raise ValueError("备份清单格式无效或字段重复") from None
    # Python equality alone would accept true and 1.0 as the integer 1.
    if (not isinstance(metadata, dict)
            or type(metadata.get("format")) is not int
            or type(metadata.get("schema")) is not int
            or not isinstance(metadata.get("counts"), dict)
            or any(type(count) is not int for count in metadata["counts"].values())):
        raise ValueError("备份清单版本和计数必须为整数")
    if metadata.get("sha256") != digest(data):
        raise ValueError("历史库与备份清单的 SHA-256 不一致")
    if expected_sha256 is not None and metadata["sha256"] != expected_sha256.lower():
        raise ValueError("备份与另存的 SHA-256 不一致，请核对回退版本和目录")
    if metadata != describe(data):
        raise ValueError("备份清单与历史库不一致")
    return metadata


def publish_exclusive(fd, staged, name, *, before_rename=None):
    # Darwin sys/stdio.h. Ordinary rename() may replace files and empty directories.
    # Both names are relative to the same pinned parent. Never fall back to rename().
    rename_excl = 0x00000004
    try:
        rename = ctypes.CDLL(None, use_errno=True).renameatx_np
    except AttributeError:
        raise ValueError("此系统不支持排他重命名，请使用本机 macOS 文件系统") from None
    rename.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    rename.restype = ctypes.c_int
    staged_name, target_name = os.fsencode(staged), os.fsencode(name)
    if before_rename is not None:
        before_rename()
    if rename(fd, staged_name, fd, target_name, rename_excl) != 0:
        error = ctypes.get_errno()
        if error in (errno.EEXIST, errno.ENOTEMPTY):
            raise FileExistsError("目标已存在")
        if error in (errno.ENOTSUP, errno.EINVAL):
            raise ValueError("目标文件系统不支持排他重命名，请换用支持的本机目录")
        raise OSError(error, os.strerror(error))


@contextmanager
def new_directory(destination, *, before_rename=None):
    """Publish the complete backup or restored database only if the name is still free."""
    parent = destination.parent
    with open_directory(parent, lock=inbox_history(destination / DATABASE)) as fd:
        if not destination.name or destination.exists() or destination.is_symlink():
            raise FileExistsError("目标已存在")
        with tempfile.TemporaryDirectory(dir=parent.resolve(strict=True), prefix=".history-") as work:
            staged = Path(work) / "new"
            staged.mkdir(mode=0o700)
            yield staged
            check_directory(parent, fd)
            relative = staged.relative_to(Path(work).parent)
            if before_rename is None:
                publish_exclusive(fd, relative, destination.name)
            else:
                def validate_publication():
                    before_rename()
                    check_directory(parent, fd)

                publish_exclusive(fd, relative, destination.name, before_rename=validate_publication)


def restore(directory, destination, *, expected_sha256=None):
    metadata = verify(directory, expected_sha256=expected_sha256)
    with new_directory(destination) as staged:
        data = staged / DATABASE
        data.touch(mode=0o600, exist_ok=False)
        shutil.copyfile(directory / DATABASE, data)
        if describe(data) != metadata or set(staged.iterdir()) != {data}:
            raise ValueError("恢复检查失败，未生成可用的历史库")
    return metadata


class ExpectedDigest(argparse.Action):
    def __call__(self, parser, namespace, values, option_string=None):
        if getattr(namespace, self.dest) is not None:
            parser.error("--expect-sha256 只能指定一次，请核对回退版本")
        setattr(namespace, self.dest, values)


def main(args=None):
    parser = argparse.ArgumentParser(description="本机历史库备份与恢复演练。请先退出应用，副本含明文。")
    commands = parser.add_subparsers(dest="action", required=True)
    create = commands.add_parser("create", help="从指定数据库备份到新目录")
    create.add_argument("source", type=Path)
    create.add_argument("directory", type=Path)
    check = commands.add_parser("verify", help="核对备份清单和数据库")
    check.add_argument("directory", type=Path)
    stage = commands.add_parser("restore", help="将备份还原到新目录，不替换原库")
    stage.add_argument("directory", type=Path)
    stage.add_argument("destination", type=Path)
    for command in (check, stage):
        command.add_argument("--expect-sha256", action=ExpectedDigest, metavar="HEX", help="核对备份时另行保存的 64 位 SHA-256")
    options = parser.parse_args(args)
    try:
        if options.action == "create":
            result = backup(options.source, options.directory)
        elif options.action == "verify":
            result = verify(options.directory, expected_sha256=options.expect_sha256)
        else:
            result = restore(options.directory, options.destination, expected_sha256=options.expect_sha256)
    except FileExistsError:
        sys.exit("未通过 · 目标已存在，请使用新的目录名")
    except ValueError as exc:
        sys.exit(f"未通过 · {exc}")
    except (OSError, sqlite3.Error):
        sys.exit("未通过 · 请检查文件权限、空间和数据库状态，勿使用未完成的副本")
    counts = result["counts"]
    print(f"PASS {options.action} · 开发单 {counts['development']} · 待同步 {counts['development_pending']}"
          f" · 接收冲突 {counts.get(INBOUND, '旧库未记录')}"
          f" · 求助起草尝试 {counts.get('help_draft_attempt', '旧库未记录')}"
          f" · 未确认事件 {counts['unconfirmed']} · 父任务 {counts.get('dev_plan', '旧库未记录')}"
          f" · 分工单 {counts.get('dev_child', '旧库未记录')} · 交接 {counts.get('dev_handoff', '旧库未记录')}"
          f" · 记忆主题 {counts['remembered_topic']}"
          f" · SHA-256 {result['sha256']}")


if __name__ == "__main__":
    main()
