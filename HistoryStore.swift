import Foundation
import SQLite3

final class HistoryStore {
    enum InvalidJob: LocalizedError {
        case record
        case review(UUID)
        case syncMarker

        var errorDescription: String? {
            switch self {
            case .syncMarker: return "同步记录缺少对应原单或编号异常。请保留原库，核对原设备和备份后再绑定。"
            case .record: return "开发单编号或记录格式异常。请保留原库，核对原设备和备份后再试。"
            case .review(let id): return "开发单 \(id.uuidString.prefix(8)) 的评审记录不一致。请保留原库，核对原设备的提交、回应和测试摘要。"
            }
        }
    }

    // Check the unmodified JSON before decoding. JSONDecoder may silently
    // choose one of two fields with the same key. NULL fails the entire read,
    // never filtering an assignment out of a plan or an item out of the queue.
    private static let jobJSON = """
        CASE WHEN NOT json_valid(d.j) THEN NULL
             WHEN json_extract(d.j,'$.taskId') IS NOT d.i THEN NULL
             WHEN EXISTS(SELECT 1 FROM json_tree(d.j) AS f
                         GROUP BY f.parent,f.key HAVING count(*)>1) THEN NULL
             ELSE d.j END
        """

    private func validate(_ job: DevJob) throws {
        guard job.validStoredReview else { throw InvalidJob.review(job.id) }
    }

    private let db: OpaquePointer
    private let err = Problem("历史数据库操作失败")

    init(url: URL) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw err
        }
        var version: OpaquePointer?
        guard sqlite3_busy_timeout(handle, 5000) == SQLITE_OK,
              sqlite3_prepare_v2(handle, "PRAGMA user_version", -1, &version, nil) == SQLITE_OK,
              sqlite3_step(version) == SQLITE_ROW,
              (0...1).contains(sqlite3_column_int(version, 0)) else {
            sqlite3_finalize(version)
            sqlite3_close(handle)
            throw Problem("无法读取历史库或版本过高")
        }
        sqlite3_finalize(version)
        let schema = """
            PRAGMA journal_mode=WAL;
            BEGIN IMMEDIATE;
            CREATE TABLE IF NOT EXISTS e(s TEXT NOT NULL,i TEXT NOT NULL,j TEXT NOT NULL,
                p INTEGER NOT NULL,PRIMARY KEY(s,i));
            CREATE TABLE IF NOT EXISTS development(s TEXT NOT NULL,i TEXT NOT NULL,j TEXT NOT NULL,
                PRIMARY KEY(s,i));
            CREATE TABLE IF NOT EXISTS development_pending(s TEXT NOT NULL,i TEXT NOT NULL,r TEXT NOT NULL,
                PRIMARY KEY(s,i));
            CREATE TABLE IF NOT EXISTS development_inbound_conflict(s TEXT NOT NULL,i TEXT NOT NULL,
                PRIMARY KEY(s,i));
            CREATE TABLE IF NOT EXISTS help_draft_attempt(s TEXT NOT NULL,i TEXT NOT NULL,q TEXT NOT NULL,
                PRIMARY KEY(s,i,q));
            CREATE TABLE IF NOT EXISTS remembered_topic(device TEXT PRIMARY KEY,j TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS member_alias(device TEXT PRIMARY KEY,name TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS dev_plan(id TEXT PRIMARY KEY,j TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS dev_child(parent TEXT NOT NULL,member INTEGER NOT NULL,
                s TEXT NOT NULL,i TEXT PRIMARY KEY);
            CREATE INDEX IF NOT EXISTS dev_child_parent ON dev_child(parent);
            CREATE TABLE IF NOT EXISTS dev_handoff(previous TEXT PRIMARY KEY,successor TEXT NOT NULL UNIQUE);
            PRAGMA user_version=1;
            COMMIT;
            """
        guard sqlite3_exec(handle, schema, nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            throw err
        }
        db = handle
    }

    deinit { sqlite3_close(db) }

    private func run(_ sql: String, _ args: [String]) throws -> [SharedEvent] {
        try rows(sql,args,SharedEvent.self)
    }

    func remembered(for device: String) throws -> Topic? {
        guard let saved = try rows("SELECT j FROM remembered_topic WHERE device=?", [device], Topic.self).first else {
            return nil
        }
        let topic = try Topic(saved.projectId, saved.conversationId)
        guard topic == saved else {
            throw Problem("上次绑定的项目或主题无效")
        }
        return topic
    }

    func remember(_ topic: Topic?, for device: String) throws {
        if let topic {
            let json = String(decoding: try JSONEncoder().encode(topic), as: UTF8.self)
            _ = try run("INSERT OR REPLACE INTO remembered_topic VALUES(?,?)", [device,json])
        } else {
            _ = try run("DELETE FROM remembered_topic WHERE device=?", [device])
        }
    }

    // Migration can expose historical text to future model requests. Check
    // the entire confirmed partition, not just the recent window shown on bind.
    private func validateImportEvents(in scope: String) throws {
        let problem = Problem("共享事件、确认状态或结果引用异常，未迁移。请保留原库并核对备份。")
        let invalid = try rows("""
            SELECT 1 FROM e AS event WHERE event.s=? AND CASE
                WHEN typeof(event.p)<>'integer' OR event.p NOT IN (0,1) THEN 1
                WHEN event.p=1 THEN 0
                WHEN NOT json_valid(event.j) THEN 1
                WHEN json_type(event.j,'$.id') IS NOT 'text'
                  OR json_extract(event.j,'$.id') IS NOT event.i
                  OR json_type(event.j,'$.kind') IS NOT 'text'
                  OR json_type(event.j,'$.text') IS NOT 'text'
                  OR json_type(event.j,'$.parent') NOT IN ('text','null')
                  OR json_type(event.j,'$.review') NOT IN ('text','null')
                  OR EXISTS(SELECT 1 FROM json_each(event.j) GROUP BY key HAVING count(*)>1)
                THEN 1
                WHEN json_extract(event.j,'$.kind')='result' THEN
                    event.i IS NOT (json_extract(event.j,'$.parent') || ':result')
                    OR NOT EXISTS(SELECT 1 FROM e AS original
                                  WHERE original.s=event.s AND original.p=0
                                    AND original.i=json_extract(event.j,'$.parent')
                                    AND CASE WHEN json_valid(original.j)
                                        THEN json_extract(original.j,'$.kind') IN ('ask','delegate')
                                        ELSE 0 END)
                ELSE 0 END LIMIT 1
            """, [scope], Int.self)
        guard invalid.isEmpty else { throw problem }
        _ = try rows("SELECT j FROM e WHERE s=? AND p=0", [scope], SharedEvent.self, decodingError:problem)
    }

    func importConfirmed(from old: String, into current: String) throws {
        guard old != current else { throw Problem("请选择不同的旧邀请") }
        _ = try run("BEGIN IMMEDIATE", [])
        do {
            try validateImportEvents(in:old)
            let events = try run("""
                SELECT a.j FROM e a JOIN e b ON b.i=a.i
                WHERE a.s=? AND b.s=? AND a.p=0 AND (a.j<>b.j OR b.p<>0) LIMIT 1
                """, [old,current])
            let jobs = try rows("""
                SELECT a.j FROM development a JOIN development b ON b.i=a.i
                WHERE a.s=? AND b.s=? AND a.j<>b.j
                AND json_extract(a.j,'$.state') IN ('submitted','blocked','rejected') LIMIT 1
                """, [old,current], DevJob.self)
            guard events.isEmpty && jobs.isEmpty else { throw Problem("记录 ID 冲突，未迁移本机历史") }
            _ = try run("""
                INSERT INTO e SELECT ?,i,j,0 FROM e WHERE s=? AND p=0 ORDER BY rowid
                ON CONFLICT(s,i) DO NOTHING
                """, [current,old])
            _ = try run("""
                INSERT INTO development SELECT ?,i,j FROM development WHERE s=?
                AND json_extract(j,'$.state') IN ('submitted','blocked','rejected') ORDER BY rowid
                ON CONFLICT(s,i) DO NOTHING
                """, [current,old])
            // Validate the resulting partition while both imports can still roll back.
            try validateImportEvents(in:current)
            _ = try self.jobs(in:current)
            _ = try run("COMMIT", [])
        } catch {
            _ = try? run("ROLLBACK", [])
            throw error
        }
    }

    func jobs(in scope: String) throws -> [DevJob] {
        let jobs = try rows("SELECT \(Self.jobJSON) FROM development d WHERE d.s=? ORDER BY d.rowid DESC",
                            [scope],DevJob.self,decodingError:InvalidJob.record)
        try jobs.forEach(validate)
        return jobs
    }

    func alias(for device: String) throws -> String {
        try rows("SELECT json_quote(name) FROM member_alias WHERE device=?", [device], String.self).first ?? ""
    }

    @discardableResult
    func setAlias(_ input: String, for device: String) throws -> String {
        let name = input.trimmingCharacters(in:.whitespacesAndNewlines)
        if name.isEmpty {
            _ = try run("DELETE FROM member_alias WHERE device=?", [device])
        } else {
            guard DevLifecycle.validText(name), name.count <= 20 else { throw Problem("备注限 20 个单行字符") }
            _ = try run("INSERT OR REPLACE INTO member_alias VALUES(?,?)", [device,name])
        }
        return name
    }

    func createPlan(_ plan: DevPlan) throws {
        let json = String(decoding:try JSONEncoder().encode(plan),as:UTF8.self)
        _ = try run("INSERT INTO dev_plan VALUES(?,?)", [plan.id.uuidString,json])
    }

    // A mismatched key could display another parent's children. Reject the
    // whole read, including ambiguous fields in the stored topic or revision.
    private static let planJSON = """
        CASE WHEN NOT json_valid(p.j) THEN NULL
             WHEN json_extract(p.j,'$.id') IS NOT p.id OR p.id != upper(p.id) THEN NULL
             WHEN EXISTS(SELECT 1 FROM json_tree(p.j) AS f
                         GROUP BY f.parent,f.key HAVING count(*)>1) THEN NULL
             ELSE p.j END
        """

    func plans() throws -> [DevPlan] {
        try rows("SELECT \(Self.planJSON) FROM dev_plan p ORDER BY p.rowid DESC", [], DevPlan.self,
                 decodingError:Problem("父任务记录损坏或与原记录不匹配"))
    }

    func children(of plan: DevPlan) throws -> [DevPlan.Child] {
        // A missing or damaged job must never silently shrink the denominator.
        let result = try rows("""
            SELECT json_object('member',c.member,'scope',c.s,'id',c.i,'job',json(\(Self.jobJSON)),
                'previous',before.previous,'successor',after.successor,
                'conflict',json(CASE WHEN f.i IS NULL THEN 'false' ELSE 'true' END),
                'pending',json(CASE WHEN p.i IS NULL THEN 'false' ELSE 'true' END))
            FROM dev_child c LEFT JOIN development d ON d.s=c.s AND d.i=c.i
            LEFT JOIN development_pending p ON p.s=c.s AND p.i=c.i
            LEFT JOIN development_inbound_conflict f ON f.s=c.s AND f.i=c.i
            LEFT JOIN dev_handoff before ON before.successor=c.i
            LEFT JOIN dev_handoff after ON after.previous=c.i
            WHERE c.parent=? ORDER BY c.rowid
            """, [plan.id.uuidString], DevPlan.Child.self,decodingError:InvalidJob.record)
        guard result.allSatisfy({ $0.job.id == $0.id && !$0.job.incoming && DevPlan.members.contains($0.member) })
        else { throw Problem("子任务与原开发单不匹配") }
        // Every successor was inserted after its predecessor. A backwards edge
        // or a detached cycle must not make a task disappear from the summary.
        var expected = [UUID:DevPlan.Child]()
        var scopes = [Int:String](), members = [String:Int]()
        for child in result {
            try validate(child.job)
            guard scopes[child.member,default:child.scope] == child.scope,
                  members[child.scope,default:child.member] == child.member else {
                throw Problem("子任务与原成员不匹配")
            }
            scopes[child.member] = child.scope
            members[child.scope] = child.member
            let prior = expected.removeValue(forKey:child.id)
            guard prior?.id == child.previous else {
                throw Problem("交接顺序与父任务不匹配")
            }
            if let prior, !prior.closedWithoutDelivery || prior.member == child.member {
                throw Problem("交接记录与原单不匹配")
            }
            if let next = child.successor { expected[next] = child }
        }
        guard expected.isEmpty else { throw Problem("交接记录与父任务不匹配") }
        return result
    }

    private func transaction<T>(_ body: () throws -> T) throws -> T {
        _ = try run("BEGIN IMMEDIATE", [])
        do {
            let value = try body()
            _ = try run("COMMIT", [])
            return value
        } catch {
            _ = try? run("ROLLBACK", [])
            throw error
        }
    }

    private func checkPlan(_ plan: DevPlan) throws {
        guard try rows("SELECT \(Self.planJSON) FROM dev_plan p WHERE p.id=?", [plan.id.uuidString], DevPlan.self,
                       decodingError:Problem("父任务记录损坏或与原记录不匹配")).first == plan
        else { throw Problem("父任务已变化，请重新核对") }
    }

    func checkArchive(_ plan: DevPlan, archive: Bool) throws {
        try checkPlan(plan)
        guard archive != plan.archived else { throw Problem("请重新核对归档状态") }
        // A conflict can arrive after the confirmation dialog opens. Recheck
        // all assignments, including handoff history, inside the write transaction.
        let records = try children(of:plan)
        guard !records.contains(where:\.conflict) else { throw Problem("请先核对同步冲突") }
        if archive {
            guard records.allSatisfy({ $0.job.closed == true && !$0.pending })
            else { throw Problem("请先关闭所有开发单并等待回执") }
        }
    }

    @discardableResult
    func setArchived(_ archive: Bool, plan: DevPlan) throws -> DevPlan {
        try transaction {
            try checkArchive(plan,archive:archive)
            let updated = plan.settingArchive(archive)
            let json = String(decoding:try JSONEncoder().encode(updated),as:UTF8.self)
            _ = try run("UPDATE dev_plan SET j=? WHERE id=?", [json,plan.id.uuidString])
            return updated
        }
    }

    func checkAssignment(_ plan: DevPlan, target: DevPlan.Target, replacing source: DevPlan.Child?) throws {
        try checkPlan(plan)
        guard !plan.archived else { throw Problem("请先恢复已归档的父任务") }
        guard DevPlan.members.contains(target.member), plan.topic == target.topic else {
            throw Problem("请核对成员和父任务主题")
        }
        let member = String(target.member)
        let conflicts = try rows("""
            SELECT 1 FROM dev_child WHERE parent=? AND
            ((member=? AND s<>?) OR (member<>? AND s=?)) LIMIT 1
            """, [plan.id.uuidString,member,target.scope,member,target.scope], Int.self)
        guard conflicts.isEmpty else { throw Problem("原成员的可信设备已变化，请核对分工") }
        if let source {
            guard source.member != target.member, source.scope != target.scope else {
                throw Problem("请交接给其他成员")
            }
            let progress = DevPlan.Progress(children:try children(of:plan),conflicts:[])
            guard progress.canHandOff(source), progress.children.contains(source) else {
                throw Problem("原单已变化或不可交接，请重新核对")
            }
        }
    }

    // The outgoing ID, owner and optional replacement link commit before network I/O.
    func addChild(_ job: DevJob, to plan: DevPlan, target: DevPlan.Target,
                  replacing source: DevPlan.Child? = nil) throws {
        guard !job.incoming, job.state == .sending else { throw Problem("只可分派新开发单") }
        try transaction {
            try checkAssignment(plan,target:target,replacing:source)
            try writeJob(job,replacing:nil,in:target.scope)
            _ = try run("INSERT INTO dev_child VALUES(?,?,?,?)",
                        [plan.id.uuidString,String(target.member),target.scope,job.id.uuidString])
            if let source {
                _ = try run("INSERT INTO dev_handoff VALUES(?,?)", [source.id.uuidString,job.id.uuidString])
            }
        }
    }

    func usedHelpDraft(_ job: DevJob, in scope: String) throws -> Bool {
        guard let request = job.helpToReview else { throw Problem("当前没有待处理的求助") }
        return try !rows("SELECT 1 FROM help_draft_attempt WHERE s=? AND i=? AND q=?",
                         [scope,job.id.uuidString,request.questionId.uuidString],Int.self).isEmpty
    }

    // Local only. Claim before starting the CLI, even if it later fails or the app exits.
    func reserveHelpDraft(_ job: DevJob, in scope: String) throws {
        guard let request = job.helpToReview else { throw Problem("当前没有待处理的求助") }
        let key = [scope,job.id.uuidString]
        _ = try run("BEGIN IMMEDIATE", [])
        do {
            guard try rows("SELECT j FROM development WHERE s=? AND i=?",key,DevJob.self).first == job else {
                throw Problem("原单已变化，请重新核对")
            }
            guard try rows("SELECT 1 FROM development_inbound_conflict WHERE s=? AND i=? LIMIT 1",key,Int.self).isEmpty else {
                throw Problem("请先核对同步冲突，再起草求助建议")
            }
            _ = try run("INSERT INTO help_draft_attempt VALUES(?,?,?) ON CONFLICT DO NOTHING",
                        key + [request.questionId.uuidString])
            guard sqlite3_changes(db) == 1 else { throw Problem("本次求助已尝试起草，请手写建议或拒绝") }
            _ = try run("COMMIT", [])
        } catch {
            _ = try? run("ROLLBACK", [])
            throw error
        }
    }

    // A rejected incoming snapshot need not have a local outbox entry.
    // Never store the rejected payload or clear this flag on an outgoing ACK.
    func recordInboundConflict(_ id: UUID, in scope: String) throws {
        _ = try run("""
            INSERT OR REPLACE INTO development_inbound_conflict
            SELECT s,i FROM development WHERE s=? AND i=?
            """, [scope,id.uuidString])
        guard sqlite3_changes(db) == 1 else { throw Problem("找不到发生冲突的原单") }
    }

    func inboundConflicts(in scope: String) throws -> Set<UUID> {
        let ids = try rows("""
            SELECT CASE WHEN c.i=upper(c.i) AND typeof(c.i)='text' THEN json_quote(d.i) END
            FROM development_inbound_conflict c LEFT JOIN development d ON d.s=c.s AND d.i=c.i
            WHERE c.s=?
            """, [scope], UUID.self, decodingError:InvalidJob.syncMarker)
        return Set(ids)
    }

    // Recheck the original even for an identical replay, then commit the
    // validated update and the removal of its conflict together.
    func reconcileInbound(_ job: DevJob, replacing previous: DevJob, in scope: String) throws {
        try transaction {
            guard job.id == previous.id else { throw Problem("开发单与原单不匹配") }
            try writeJob(job,replacing:previous,in:scope)
            _ = try run("DELETE FROM development_inbound_conflict WHERE s=? AND i=?", [scope,job.id.uuidString])
        }
    }

    func pendingJobs(in scope: String) throws -> [UUID:UUID] {
        struct Entry: Decodable { let task: UUID; let revision: UUID }
        // ACK deletes by exact UUID strings. Reject noncanonical keys instead
        // of decoding them to a UUID that cannot clear the stored revision.
        let entries = try rows("""
            SELECT CASE WHEN typeof(p.i)='text' AND typeof(p.r)='text'
                         AND p.i=upper(p.i) AND p.r=upper(p.r)
                        THEN json_object('task',d.i,'revision',p.r) END
            FROM development_pending p LEFT JOIN development d ON d.s=p.s AND d.i=p.i
            WHERE p.s=? ORDER BY p.rowid
            """, [scope], Entry.self, decodingError:InvalidJob.syncMarker)
        var result = [UUID:UUID]()
        for entry in entries { result[entry.task] = entry.revision }
        return result
    }

    func acknowledge(_ id: UUID, revision: UUID, in scope: String) throws -> Bool {
        _ = try run("DELETE FROM development_pending WHERE s=? AND i=? AND r=?",
                    [scope,id.uuidString,revision.uuidString])
        return sqlite3_changes(db) == 1
    }

    // Reserve only a fresh receipt. Do not rewrite the decision or replace
    // another writer's outstanding revision, even if the job looks identical.
    func queueSavedDecision(_ job: DevJob, in scope: String) throws -> UUID {
        try validate(job)
        guard job.canResendDecision else { throw Problem("只能重发本人已保存的验收或关闭决定") }
        return try queueSavedRecord(job,in:scope)
    }

    func queuePendingReview(_ job: DevJob, in scope: String) throws -> UUID {
        try validate(job)
        guard !job.incoming, job.pendingPRReview != nil else { throw Problem("没有待回应的评审") }
        return try queueSavedRecord(job,in:scope)
    }

    private func queueSavedRecord(_ job: DevJob, in scope: String) throws -> UUID {
        return try transaction {
            let key = [scope,job.id.uuidString]
            guard try rows("SELECT \(Self.jobJSON) FROM development d WHERE s=? AND i=?",key,DevJob.self,
                           decodingError:InvalidJob.record).first == job else {
                throw Problem("原单已变化，请重新核对")
            }
            let revision = UUID()
            _ = try run("""
                INSERT INTO development_pending(s,i,r)
                SELECT ?,?,? WHERE NOT EXISTS
                    (SELECT 1 FROM development_inbound_conflict WHERE s=? AND i=?)
                ON CONFLICT(s,i) DO NOTHING
                """,key + [revision.uuidString] + key)
            guard sqlite3_changes(db) == 1 else { throw Problem("请先核对同步冲突或等待原回执") }
            return revision
        }
    }

    func saveJob(_ job: DevJob, replacing previous: DevJob? = nil, in scope: String, pending: UUID? = nil) throws {
        guard let pending else { return try writeJob(job, replacing:previous, in:scope) }
        guard job.incoming || job.hasReview else { throw Problem("仅可补发执行结果或发单端决定") }
        try transaction {
            guard try rows("SELECT 1 FROM development_inbound_conflict WHERE s=? AND i=?",
                           [scope,job.id.uuidString],Int.self).isEmpty else { throw Problem("开发单同步冲突，请先核对原单") }
            try writeJob(job, replacing:previous, in:scope)
            _ = try run("INSERT OR REPLACE INTO development_pending VALUES(?,?,?)",
                        [scope,job.id.uuidString,pending.uuidString])
        }
    }

    private func writeJob(_ job: DevJob, replacing previous: DevJob?, in scope: String) throws {
        try validate(job)
        if let previous {
            let key = [scope, job.id.uuidString]
            guard let raw = try rows("SELECT json_quote(\(Self.jobJSON)) FROM development d WHERE s=? AND i=?",
                                     key,String.self,decodingError:InvalidJob.record).first,
                  try JSONDecoder().decode(DevJob.self, from:Data(raw.utf8)) == previous
            else { throw Problem("开发单已更新，请刷新后重试") }
            _ = try run("UPDATE development SET j=? WHERE s=? AND i=? AND j=?",
                        [try job.json()] + key + [raw])
        } else {
            _ = try run("INSERT INTO development VALUES(?,?,?) ON CONFLICT(s,i) DO NOTHING",
                        [scope,job.id.uuidString,try job.json()])
        }
        guard sqlite3_changes(db) == 1 else { throw Problem("开发单已更新，请刷新后重试") }
    }

    private func rows<T: Decodable>(_ sql: String, _ args: [String], _ type: T.Type,
                                    decodingError: Error? = nil) throws -> [T] {
        var q: OpaquePointer?
        defer { sqlite3_finalize(q) }
        guard sqlite3_prepare_v2(db, sql, -1, &q, nil) == SQLITE_OK else { throw err }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (n, v) in args.enumerated() {
            guard !v.utf8.contains(0),
                  sqlite3_bind_text(q, Int32(n+1), v, -1, transient) == SQLITE_OK else { throw err }
        }
        var events = [T]()
        while true {
            switch sqlite3_step(q) {
            case SQLITE_DONE: return events
            case SQLITE_ROW:
                guard let t = sqlite3_column_text(q, 0),
                      let event = try? JSONDecoder().decode(type,
                        from: Data(bytes: t, count: Int(sqlite3_column_bytes(q, 0)))) else { throw decodingError ?? err }
                events.append(event)
            default: throw err
            }
        }
    }

    @discardableResult
    func put(_ event: SharedEvent, in scope: String, pending: Bool) throws -> Bool {
        let json = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
        _ = try run("INSERT INTO e VALUES(?,?,?,?) ON CONFLICT(s,i) DO NOTHING",
                    [scope, event.id, json, pending ? "1" : "0"])
        if sqlite3_changes(db) == 1 { return true }
        guard try run("SELECT j FROM e WHERE s=? AND i=?", [scope,event.id]).first == event else {
            throw Problem("事件 ID 冲突")
        }
        return false
    }

    func confirm(_ id: String, in scope: String) throws {
        _ = try run("UPDATE e SET p=0 WHERE s=? AND i=?", [scope,id])
    }

    // Compare the entire pending set, not just the latest 30 displayed events.
    func unconfirmedIDs(in scope: String) throws -> [String] {
        try rows("SELECT json_quote(i) FROM e WHERE s=? AND p=1 ORDER BY i", [scope], String.self)
    }

    private func event(_ id: String, in scope: String, pending: Bool) throws -> SharedEvent? {
        // A corrupt row must fail the lookup rather than appear absent and allow a retry.
        try rows("""
            SELECT CASE WHEN NOT json_valid(j) THEN NULL
                        WHEN json_extract(j,'$.id') IS NOT i THEN NULL
                        WHEN EXISTS(SELECT 1 FROM json_each(j) GROUP BY key HAVING count(*)>1) THEN NULL
                        ELSE j END
            FROM e WHERE s=? AND i=? AND p=?
            """, [scope,id,pending ? "1" : "0"], SharedEvent.self,
            decodingError: Problem("共享事件编号或内容异常，请保留原库并核对备份")).first
    }

    func unconfirmed(_ id: String, in scope: String) throws -> SharedEvent? {
        try event(id, in:scope, pending:true)
    }

    func finish(_ event: SharedEvent, result: String, in scope: String) throws {
        _ = try run("BEGIN IMMEDIATE", [])
        do {
            guard try unconfirmed(event.id, in: scope) == event else { throw Problem("未找到待确认事件") }
            try confirm(event.id, in: scope)
            if event.kind != "review" {
                let receipt = SharedEvent(id: event.id + ":result", kind: "result", text: result, parent: event.id)
                if try !put(receipt, in:scope, pending:false), try get(receipt.id, in:scope) != receipt {
                    throw Problem("本机已有未确认的结果，请核对备份")
                }
            }
            _ = try run("COMMIT", [])
        } catch {
            _ = try? run("ROLLBACK", [])
            throw error
        }
    }

    func get(_ id: String, in scope: String) throws -> SharedEvent? {
        try event(id, in:scope, pending:false)
    }

    func confirmedResult(for original: SharedEvent, in scope: String) throws -> SharedEvent? {
        guard let result = try get(original.id + ":result", in:scope) else { return nil }
        guard ["ask","delegate"].contains(original.kind), result.kind == "result",
              result.parent == original.id, result.review == nil else {
            throw Problem("已存结果与原任务不一致，请保留原库并核对备份")
        }
        return result
    }

    struct PendingReceipt: Decodable, Identifiable, Equatable {
        let id: String
        let kind: String

        enum Filter: String, CaseIterable {
            case all, ask, delegate, review

            var label: String {
                switch self {
                case .all: "全部"
                case .ask: "提问"
                case .delegate: "委派"
                case .review: "评审"
                }
            }

            func select(_ receipts: [PendingReceipt], prefix: String) -> [PendingReceipt] {
                let query = prefix.trimmingCharacters(in:.whitespacesAndNewlines).uppercased()
                return receipts.filter { (self == .all || $0.kind == rawValue) && $0.id.hasPrefix(query) }
            }
        }
    }

    func pendingReceipts(in scope: String) throws -> [PendingReceipt] {
        // Do not load the request bodies into the picker or truncate at the history preview.
        let receipts = try rows("""
            SELECT json_object('id',CASE WHEN json_extract(j,'$.id')=i THEN i END,
                               'kind',json_extract(j,'$.kind')) FROM e
            WHERE s=? AND p=1 ORDER BY rowid DESC
            """, [scope], PendingReceipt.self)
        guard receipts.allSatisfy({ UUID(uuidString:$0.id)?.uuidString == $0.id &&
            ["ask","delegate","review"].contains($0.kind) }) else { throw err }
        return receipts
    }

    func recent(in scope: String, limit: Int, pending: Bool) throws -> [SharedEvent] {
        try run("SELECT j FROM e WHERE s=? AND p=? ORDER BY rowid DESC LIMIT ?",
                [scope, pending ? "1":"0", String(max(0,limit))]).reversed()
    }
}
