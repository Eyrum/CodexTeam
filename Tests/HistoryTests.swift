import Foundation
import SQLite3

func testHistoryStore() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let url = dir.appendingPathComponent("history.db")
    let s = "p1/a"
    func check(_ ok: Bool, _ msg: String) throws {
        if !ok { throw Problem(msg) }
    }
    func event(_ id: String, _ text: String, _ parent: String? = nil) -> SharedEvent {
        SharedEvent(id: id, kind: parent == nil ? "message" : "review",
                    text: text, parent: parent)
    }
    let a = event("1", "中文\n第二行")
    let b = event("2", "评审", "1")
    let c = event("3", "完成")
    do {
        let db = try HistoryStore(url: url)
        let receiptIDs = (0..<31).map { _ in UUID().uuidString }
        for id in receiptIDs {
            try db.put(SharedEvent(id:id,kind:"ask",text:"private",parent:nil),in:"receipts",pending:true)
        }
        try check(db.pendingReceipts(in:"receipts").map(\.id) == Array(receiptIDs.reversed()), "未确认列表被截断")
        let matching = ["AB123456-0000-4000-8000-000000000001","AB123456-0000-4000-8000-000000000002"]
        for (id,kind) in zip(matching,["review","delegate"]) {
            try db.put(SharedEvent(id:id,kind:kind,text:"private",parent:nil),in:"receipts",pending:true)
        }
        let saved = try db.pendingReceipts(in:"receipts")
        typealias Filter = HistoryStore.PendingReceipt.Filter
        try check(Filter.all.select(saved,prefix:"  ").count == 33,"空搜索漏单")
        try check(Filter.ask.select(saved,prefix:"").map(\.id) == Array(receiptIDs.reversed()),"提问筛选顺序")
        try check(Filter.all.select(saved,prefix:" ab123456-0000-4000-8000-00000000000\n").map(\.id) == Array(matching.reversed()),"同前缀回执")
        try check(Filter.review.select(saved,prefix:"ab12").map(\.id) == [matching[0]],"类型与前缀")
        try check(Filter.delegate.select(saved,prefix:matching[0]).isEmpty,"错误类型")
        try check(Filter.all.select(saved,prefix:"private").isEmpty,"不按正文搜索")
        try check(db.pendingReceipts(in:"receipts") == saved,"筛选改变回执")
        print("PASS pending receipt search · combined filters, shared prefix and original order")
        try check(db.pendingReceipts(in:s).isEmpty, "其他主题混入未确认列表")
        try check(db.put(a, in: s, pending: true), "首次写入")
        try check((try? db.pendingReceipts(in:s)) == nil, "无效编号不应允许取回")
        try check(db.get("1", in: s) == nil, "未确认的事件不可引用")
        try check(db.recent(in: s, limit: 10, pending: true) == [a], "pending")
        try check(db.recent(in: s, limit: 10, pending: false).isEmpty, "未确认泄漏")
        try db.confirm("1", in: s)
        try check(db.get("1", in: s) == a, "确认后保留中文换行")
        try check(!db.put(a, in: s, pending: true), "重复事件")
        try check(db.recent(in: s, limit: 10, pending: true).isEmpty, "重复降级")
        try check(db.recent(in: s, limit: 10, pending: false) == [a], "confirm")
        var rejected = false
        do {
            try db.put(event("1", "冲突"), in: s, pending: false)
        } catch { rejected = true }
        try check(rejected, "未拒绝冲突")
        for scope in ["p2/a", "p1/b"] {
            try check(db.get("1", in: scope) == nil, "隔离")
            try db.put(event("1", scope), in: scope, pending: false)
        }
        try db.put(b, in: s, pending: false)
        try db.put(c, in: s, pending: false)
    }
    let db = try HistoryStore(url: url)
    try check(db.get("1", in: s) == a, "重开")
    let rows = try db.recent(in: s, limit: 10, pending: false)
    try check(rows == [a,b,c], "持久化与隔离")
    try check(rows.reversed().first { $0.kind == "review" && $0.parent == a.id } == b, "逆查评审")
    try check(db.recent(in: s, limit: 2, pending: false) == [b,c], "正序限量")
    let future = dir.appendingPathComponent("future.db")
    var handle: OpaquePointer?
    try check(sqlite3_open(future.path, &handle) == SQLITE_OK, "建库")
    try check(sqlite3_exec(handle, "PRAGMA user_version=2", nil, nil, nil) == SQLITE_OK, "设置版本")
    sqlite3_close(handle)
    try check((try? HistoryStore(url: future)) == nil, "不能覆盖未来版本")
    let remembered = try Topic("CodexTeam","restore")
    try db.remember(remembered, for: "device-A")
    try check(HistoryStore(url: url).remembered(for: "device-A") == remembered, "重启恢复")
    try check(db.remembered(for: "device-B") == nil, "设备隔离")
    let expanded = try Topic(String(repeating:"\u{0958}",count:64), "\u{FB2C}\u{0F43}")
    try db.remember(expanded, for:"device-A")
    let reloaded = try HistoryStore(url:url).remembered(for:"device-A")
    try check(reloaded == expanded && reloaded?.projectId.unicodeScalars.count == 128, "恢复 NFC 展开的主题")
    let legacy = try Topic("x\u{093C}", "historic")
    try db.remember(legacy, for:"device-A")
    try check(HistoryStore(url:url).remembered(for:"device-A") == legacy, "恢复旧版已接受的组合名称")
    for invalid in ["\u{093C}", String(repeating:"\u{0915}\u{093C}",count:65)] {
        let raw = try JSONEncoder().encode(["projectId":invalid,"conversationId":"restore"])
        try db.remember(JSONDecoder().decode(Topic.self,from:raw), for:"device-A")
        do {
            _ = try db.remembered(for:"device-A")
        } catch { continue }
        throw Problem("损坏的记忆主题被恢复")
    }
    print("PASS remembered NFC · expanded letters survive restart, invalid marks and excess length rejected")
    try db.remember(nil, for: "device-A")
    try check(db.remembered(for: "device-A") == nil, "显式解除绑定")
    let fresh = "trusted", source = "legacy"
    let draft = try DevJob(request:["repository":"org/repo","text":"test"]).received()
    let ended = try DevJob(request:["repository":"org/repo","text":"closed"]).received().changing("reject")
    try db.saveJob(draft, in:source)
    try db.saveJob(ended, in:source)
    try db.put(a,in:source,pending:false)
    try db.put(b,in:source,pending:true)
    try db.importConfirmed(from:source, into:fresh)
    try db.importConfirmed(from:source, into:fresh)
    try check(db.jobs(in:fresh) == [ended], "仅复制终态且幂等")
    try check(db.recent(in:fresh,limit:10,pending:false) == [a], "只迁移确认事件")
    try check(db.unconfirmed(b.id,in:fresh) == nil, "不带入未确认记录")
    try check(db.jobs(in:source).count == 2, "源分区未改动")
    try db.put(event(a.id,"collision"),in:"collision",pending:false)
    try check((try? db.importConfirmed(from:source,into:"collision")) == nil,"拒绝同 ID 冲突")
    try check(db.jobs(in:"collision").isEmpty,"冲突回滚")
    try testStoredLifecycleDecisions(dir.appendingPathComponent("decisions.sqlite"))
    let old = dir.appendingPathComponent("build25.sqlite")
    let parent = UUID().uuidString
    try check(sqlite3_open(old.path,&handle) == SQLITE_OK,"旧版父任务库")
    let schema = """
        PRAGMA user_version=1;
        CREATE TABLE dev_plan(id TEXT PRIMARY KEY,j TEXT NOT NULL);
        INSERT INTO dev_plan VALUES('\(parent)','{"id":"\(parent)","title":"旧任务","topic":{"projectId":"product","conversationId":"release"}}');
        """
    try check(sqlite3_exec(handle,schema,nil,nil,nil) == SQLITE_OK,"旧版父任务记录")
    sqlite3_close(handle)
    let upgraded = try HistoryStore(url:old)
    guard let original = try upgraded.plans().first else { throw Problem("旧版父任务丢失") }
    try check(!original.archived && original.revision == nil && original.title == "旧任务","旧父任务默认进行中")
    let saved = try upgraded.setArchived(true,plan:original)
    try check(HistoryStore(url:old).plans() == [saved] && saved.archived,"重启保留归档")
    var planList = DevPlan.List()
    try planList.reload(from:upgraded)
    try check(planList.plans == [saved] && planList.selected == saved,"面板先加载有效父任务")
    try check(sqlite3_open(old.path,&handle) == SQLITE_OK,"打开父任务校验库")
    defer { sqlite3_close(handle) }
    func corruptPlan(_ statement: String) throws {
        try check(sqlite3_exec(handle,statement,nil,nil,nil) == SQLITE_OK,"构造异常父任务")
        for preferred in [nil, saved.id] {
            try check((try? planList.reload(from:upgraded,select:preferred)) == nil,"拒绝展示异常父任务列表")
            try check(planList.plans.isEmpty && planList.selected == nil,"清除旧菜单和选中的父任务")
        }
    }
    try corruptPlan("INSERT INTO dev_plan SELECT '\(UUID().uuidString)',j FROM dev_plan")
    try check(sqlite3_exec(handle,"DELETE FROM dev_plan WHERE id!='\(parent)'",nil,nil,nil) == SQLITE_OK,"移除错位记录")
    try planList.reload(from:upgraded)
    try check(planList.plans == [saved] && planList.selected == saved,"修复后可重新读取原父任务")
    try corruptPlan(#"UPDATE dev_plan SET j=replace(j,'"projectId":"product"','"projectId":"product","projectId":"other"')"#)
    try check((try? upgraded.setArchived(false,plan:saved)) == nil,"拒绝用旧快照恢复歧义父任务")
    print("PASS plan list reload · damaged rows clear old plans and selection")
    try upgraded.setAlias("  后端  ",for:"device-A")
    try check(HistoryStore(url:old).alias(for:"device-A") == "后端" && upgraded.alias(for:"device-B").isEmpty,"备注随设备保留")
    try upgraded.setAlias(" ",for:"device-A")
    try check(upgraded.alias(for:"device-A").isEmpty,"清除原备注")
    try testImportEvents(dir.appendingPathComponent("import.sqlite"))
    try testPlanHistory(dir.appendingPathComponent("chains.sqlite"))
    print("HistoryStore 测试通过")
}

private func testImportEvents(_ url: URL) throws {
    let db = try HistoryStore(url:url)
    var handle: OpaquePointer?
    guard sqlite3_open(url.path,&handle) == SQLITE_OK else { throw Problem("打开迁移测试库失败") }
    defer { sqlite3_close(handle) }
    func sql(_ statement: String) throws {
        guard sqlite3_exec(handle,statement,nil,nil,nil) == SQLITE_OK else { throw Problem("构造迁移事件失败") }
    }
    let source = "old", target = "new"
    let request = SharedEvent(id:"task",kind:"ask",text:"private-input",parent:nil)
    try db.put(request,in:source,pending:true)
    try db.finish(request,result:"private-output",in:source)
    let ended = try DevJob(request:["repository":"org/test","text":"closed"]).received().changing("reject")
    try db.saveJob(ended,in:source)
    try db.put(request,in:"other",pending:false)
    func blocked() throws {
        do { try db.importConfirmed(from:source,into:target); throw Problem("错误放行迁移") }
        catch let issue as Problem where issue.localizedDescription.contains("共享事件") &&
            !issue.localizedDescription.contains("private") {}
        guard try db.jobs(in:target).isEmpty, try db.get("task",in:target) == nil else {
            throw Problem("迁移失败后遗留部分记录")
        }
    }
    for payload in ["broken", #"{"id":"wrong","kind":"ask","text":"private"}"#,
                    #"{"id":"bad","kind":"ask","text":"x","text":"y"}"#,
                    #"{"id":"bad","kind":"ask","text":"x","review":1}"#,
                    #"{"id":"bad","kind":"ask","text":"\ud800"}"#,
                    #"{"id":"bad","kind":"result","text":"x","parent":"task"}"#] {
        try sql("INSERT INTO e VALUES('old','bad','\(payload)',0)")
        try blocked()
        try sql("DELETE FROM e WHERE i='bad'")
    }
    try db.put(SharedEvent(id:"review",kind:"review",text:"shared",parent:nil),in:source,pending:false)
    for parent in ["review", "task:result"] {
        try sql("""
            INSERT INTO e VALUES('old','\(parent):result',
                '{"id":"\(parent):result","kind":"result","text":"x","parent":"\(parent)"}',0)
            """)
        try blocked()
        try sql("DELETE FROM e WHERE i='\(parent):result'")
    }
    for flag in [1,2] {
        try sql("UPDATE e SET p=\(flag) WHERE s='old' AND i='task'")
        try blocked()
    }
    try sql("UPDATE e SET p=0 WHERE s='old' AND i='task'")
    try sql("INSERT INTO e VALUES('new','bad','broken',0)")
    try blocked()
    try sql("DELETE FROM e WHERE i='bad'")
    try sql("INSERT INTO e VALUES('old','private-pending','broken',1)")
    try db.importConfirmed(from:source,into:target)
    guard try db.jobs(in:target) == [ended], try db.get("task:result",in:target)?.text == "private-output",
          try db.unconfirmed("private-pending",in:target) == nil else { throw Problem("未正确隔离迁移事件") }
    print("PASS import events · malformed source, result references, pending isolation and transactional rollback")
}

private func testStoredLifecycleDecisions(_ url: URL) throws {
    let db = try HistoryStore(url:url)
    let plan = try DevPlan(title:"private-plan",topic:Topic("test","decisions"))
    let scope = "private-scope"
    let target = DevPlan.Target(member:1,topic:plan.topic,scope:scope,binding:UUID())
    let job = try DevJob(request:["repository":"org/test","text":"private-order"])
    let event = SharedEvent(id:UUID().uuidString,kind:"message",text:"private-event",parent:nil)
    try db.createPlan(plan)
    try db.addChild(job,to:plan,target:target)
    try db.put(event,in:scope,pending:false)
    var handle: OpaquePointer?
    guard sqlite3_open(url.path,&handle) == SQLITE_OK else { throw Problem("无法打开决定测试库") }
    defer { sqlite3_close(handle) }
    func sql(_ statement: String) throws {
        guard sqlite3_exec(handle,statement,nil,nil,nil) == SQLITE_OK else { throw Problem("构造异常决定失败") }
    }
    func rejected(_ operation: () throws -> Void) throws {
        do { try operation() }
        catch {
            let note = error.localizedDescription
            guard note.contains("保留原库"), note.contains(job.id.uuidString.prefix(8)),
                  !note.contains(job.id.uuidString), !note.contains("private")
            else { throw Problem("异常决定提示未定位原单或泄漏正文") }
            return
        }
        throw Problem("错误放行异常决定")
    }
    try sql("CREATE TEMP TABLE saved AS SELECT j FROM development")
    for (fields, migrates) in [
        ("'$.closed',json('true')", false),
        ("'$.state','completed','$.completion','private-done','$.closed',json('true')", false),
        ("'$.state','blocked','$.reason','private-block','$.accepted',json('true')", true),
        ("'$.state','rejected','$.cancelRequest','private' || char(10) || 'request'", true)
    ] {
        try sql("UPDATE development SET j=json_set((SELECT j FROM saved),\(fields))")
        let reopened = try HistoryStore(url:url)
        try rejected { _ = try reopened.jobs(in:scope) }
        try rejected { _ = try reopened.children(of:plan) }
        try rejected { _ = try reopened.setArchived(true,plan:plan) }
        if migrates {
            try rejected { try reopened.importConfirmed(from:scope,into:"other") }
            guard try reopened.jobs(in:"other").isEmpty, try reopened.get(event.id,in:"other") == nil
            else { throw Problem("异常决定迁移未回滚") }
        }
        guard try reopened.plans() == [plan], try reopened.get(event.id,in:scope) == event
        else { throw Problem("异常决定改变了原分工或消息") }
    }
    try sql("UPDATE development SET j=(SELECT j FROM saved)")
    guard try db.jobs(in:scope) == [job] else { throw Problem("原单恢复失败") }
    let closed = try job.mirroring(job.received().changing("reject")).applying(.close)
    try db.saveJob(closed,replacing:job,in:scope)
    try db.importConfirmed(from:scope,into:"other")
    guard try db.jobs(in:"other") == [closed], try db.setArchived(true,plan:plan).archived
    else { throw Problem("正常关闭后无法迁移或归档") }
    print("PASS stored lifecycle decisions · closure, acceptance, cancellation, rollback and recovery")
}

private func testPlanHistory(_ url: URL) throws {
    let db = try HistoryStore(url:url)
    var plan = try DevPlan(title:"release",topic:Topic("test","history"))
    try db.createPlan(plan)
    func snapshot() throws -> DevPlan.Progress {
        .init(children:try HistoryStore(url:url).children(of:plan),conflicts:[])
    }
    func assign(_ member: Int, after previous: DevPlan.Child? = nil) throws -> DevJob {
        let target = DevPlan.Target(member:member,topic:plan.topic,scope:"member-\(member)",binding:UUID())
        let job = try DevJob(request:["repository":"org/test","text":"same body"])
        try db.addChild(job,to:plan,target:target,replacing:previous)
        return job
    }
    func rejected(_ job: DevJob, member: Int) throws -> DevPlan.Child {
        let end = try job.mirroring(job.received().changing("reject")).applying(.close)
        try db.saveJob(end,replacing:job,in:"member-\(member)")
        return try snapshot().children.first { $0.id == job.id }!
    }
    let empty = try snapshot()
    precondition(empty.archiveBlockers.isEmpty)
    let first = try rejected(assign(1),member:1)
    let closed = try snapshot()
    precondition(closed.archiveBlockers.isEmpty)
    let independent = try rejected(assign(1),member:1)
    let second = try rejected(assign(2,after:first),member:2)
    // The UI preflight passes, then a separate connection records a dispute
    // on the predecessor before the coordinator confirms restoration.
    let archived = try db.setArchived(true,plan:plan)
    try db.checkArchive(archived,archive:false)
    let writer = try HistoryStore(url:url)
    try writer.recordInboundConflict(first.id,in:first.scope)
    do {
        try db.setArchived(false,plan:archived)
        throw Problem("恢复归档时遗漏交接历史中的新冲突")
    } catch let issue as Problem where issue.localizedDescription.contains("请先核对同步冲突") {}
    let reopened = try HistoryStore(url:url)
    guard try reopened.plans() == [archived],
          try reopened.inboundConflicts(in:first.scope) == [first.id],
          (try? reopened.checkArchive(archived,archive:false)) == nil else {
        throw Problem("拒绝恢复后未保留归档版本或冲突")
    }
    try writer.reconcileInbound(first.job,replacing:first.job,in:first.scope)
    plan = try db.setArchived(false,plan:archived)
    precondition(!plan.archived && plan.revision != archived.revision)
    print("PASS archive restore guard · late predecessor conflict, restart and reconciliation")
    let last = try assign(1,after:second)
    let before = try snapshot()
    let chain = before.chains[0]
    precondition(before.total == 2 && before.children.count == 4 && before.exceptions == 1)
    precondition(before.pendingChains.isEmpty && before.exceptionChains.map(\.id) == [independent.id])
    precondition(chain.history.map(\.id) == [first.id,second.id] && chain.current.id == last.id)
    precondition(before.chains[1].current == independent && before.chains[1].history.isEmpty)
    for id in [first.id,second.id,last.id] {
        precondition(chain.matches(" " + id.uuidString.prefix(10).lowercased() + "\n"))
    }
    precondition(!chain.matches("same body") && !chain.matches(independent.id.uuidString))
    precondition(before.stage(chain.history[0]) == .replaced && before.stage(chain.history[1]) == .replacing)
    precondition(chain.history.allSatisfy { before.reminder(for:$0,connected:false,archived:false) == nil })
    precondition(before.reminder(for:chain.current,connected:true,archived:false) == .inbox(.checkDelivery))
    precondition(before.reminder(for:chain.current,connected:false,archived:false) == .reconnect)
    precondition(before.reminder(for:independent,connected:false,archived:false) == .handoff)
    precondition(before.reminder(for:independent,connected:true,archived:true) == nil)
    let conflict = DevPlan.Progress(children:before.children,conflicts:[independent.id])
    precondition(conflict.reminder(for:independent,connected:true,archived:false) == .inbox(.conflict))
    let disputed = DevPlan.Progress(children:before.children,conflicts:[first.id,second.id])
    precondition(disputed.exceptions == 2 && disputed.stage(chain.current) == .conflict)
    precondition(disputed.reminder(for:chain.current,connected:true,archived:false) == .checkHistory)
    precondition(disputed.reminder(for:chain.current,connected:true,archived:true) == nil)
    precondition(disputed.canHandOff(independent) && !conflict.canHandOff(independent))
    let revision = UUID()
    try db.saveJob(first.job,replacing:first.job,in:first.scope,pending:revision)
    let waiting = try snapshot()
    precondition(waiting.pendingCount == 1 && waiting.stage(chain.current) == .syncing)
    precondition(waiting.stage(chain.history[0]) == .syncing && waiting.stage(chain.history[1]) == .replacing)
    precondition(waiting.reminder(for:chain.current,connected:true,archived:false) == .checkHistory)
    // The same ID can exist in a different device's development partition.
    let other = "different-device"
    try db.saveJob(first.job,in:other)
    for _ in 0..<2 { try db.recordInboundConflict(first.id,in:first.scope) }
    let both = try snapshot()
    precondition(both.pendingCount == 1 && both.stage(chain.current) == .conflict)
    precondition(both.pendingChains.map(\.id) == [first.id])
    precondition(both.exceptionChains.map(\.id) == [first.id, independent.id])
    precondition(both.isPending(chain.current) && both.isPending(chain.history[0]) && !both.isPending(chain.history[1]))
    precondition(both.pendingChains[0].matches(second.id.uuidString) && both.pendingChains[0].matches(last.id.uuidString))
    precondition(before.archiveBlockers.map(\.id) == [last.id])
    precondition(disputed.archiveBlockers.filter(\.conflict).map(\.id) == [first.id,second.id])
    let grouped = disputed.blockersByMember(archived:false)
    precondition(grouped.map(\.id) == [1,2])
    precondition(grouped.map { $0.items.map(\.id) } == [[first.id,last.id],[second.id]])
    precondition(grouped[0].items.map(\.historical) == [true,false])
    precondition(grouped[1].items[0].label.hasPrefix("交接历史"))
    precondition(grouped[0].items[1].label.hasPrefix("当前单"))
    precondition(disputed.blockersByMember(archived:true).map { $0.items.map(\.id) } == [[first.id],[second.id]])
    precondition(before.blockersByMember(archived:true).isEmpty)
    precondition(both.blockersByMember(archived:false).first?.items.count == 2)
    print("PASS archive member groups · original members, history and restore conflicts")
    let blockers = both.archiveBlockers
    precondition(blockers.map(\.id) == [first.id,last.id])
    precondition(blockers[0].pending && blockers[0].conflict && !blockers[0].open)
    precondition(blockers[1].open && !blockers[1].conflict && !blockers[1].pending)
    precondition(chain.matchesHistory(blockers[0].id.uuidString))
    print("PASS archive preflight · empty, closed, live conflicts and historical pending conflict")
    let cleared = try db.acknowledge(first.id,revision:revision,in:first.scope)
    precondition(cleared)
    let received = try snapshot()
    precondition(received.pendingChains.isEmpty && received.exceptionChains.map(\.id) == [first.id, independent.id])
    guard received.pendingCount == 0, received.stage(chain.current) == .conflict,
          received.stage(chain.history[0]) == .conflict, received.canHandOff(independent),
          try db.inboundConflicts(in:first.scope) == [first.id], try db.inboundConflicts(in:other).isEmpty,
          (try? db.recordInboundConflict(UUID(),in:first.scope)) == nil,
          (try? db.saveJob(first.job,replacing:first.job,in:first.scope,pending:UUID())) == nil else {
        throw Problem("接收冲突被回执清除或影响其他分区")
    }
    let stale = try DevJob(request:["taskId":first.id.uuidString,"text":"stale","repository":"org/test"])
    guard (try? db.reconcileInbound(stale,replacing:stale,in:first.scope)) == nil,
          try db.inboundConflicts(in:first.scope) == [first.id] else { throw Problem("旧核对覆盖了冲突记录") }
    try db.reconcileInbound(first.job,replacing:first.job,in:first.scope)
    let reconciled = try snapshot()
    guard reconciled.children == before.children else { throw Problem("核对后交接历史变化") }
    precondition(reconciled.pendingChains.isEmpty && reconciled.exceptionChains.map(\.id) == [independent.id])
    print("PASS plan filters · historical pending, overlapping conflict, ACK and reconciliation")
    print("PASS inbound history · duplicate, independent ACK, stale check, device scope and handoff")
    let claimed = try last.received().changing("approve").changing("dev_claim",["repository":last.repository])
    let question = try claimed.clarifying("dev_clarify",questionId:UUID(),text:"question")
    let asking = try last.mirroring(question,supportsLifecycle:true,supportsClarification:true)
    try db.saveJob(asking,replacing:last,in:"member-1")
    let during = try snapshot()
    precondition(during.reminder(for:during.chains[0].current,connected:true,archived:false) == .inbox(.answerQuestion))
    // Each corrupt fixture must fail the read without dropping a task from progress.
    var original: OpaquePointer?
    guard sqlite3_open(url.path,&original) == SQLITE_OK else { throw Problem("无法打开测试库") }
    defer { sqlite3_close(original) }
    for sql in [
        "INSERT INTO dev_handoff VALUES('\(last.id.uuidString)','\(first.id.uuidString)')",
        "DELETE FROM development WHERE i='\(first.id.uuidString)'",
        "DELETE FROM dev_child WHERE i='\(second.id.uuidString)'",
        "UPDATE dev_child SET member=1 WHERE i='\(second.id.uuidString)'",
        "UPDATE development SET j=json_remove(j,'$.closed') WHERE i='\(first.id.uuidString)'"
    ] {
        let copy = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        var handle: OpaquePointer?
        guard sqlite3_open(copy.path,&handle) == SQLITE_OK else { throw Problem("无法打开测试库") }
        defer { sqlite3_close(handle) }
        guard let backup = sqlite3_backup_init(handle,"main",original,"main") else { throw Problem("复制测试库失败") }
        let result = sqlite3_backup_step(backup,-1)
        guard sqlite3_backup_finish(backup) == SQLITE_OK, result == SQLITE_DONE,
              sqlite3_exec(handle,sql,nil,nil,nil) == SQLITE_OK else { throw Problem("构造测试库失败") }
        let damaged = try HistoryStore(url:copy)
        guard (try? damaged.children(of:plan)) == nil else {
            throw Problem("未发现损坏的交接记录")
        }
    }
    print("PASS plan history · two handoffs, lookup, reminders, restart and integrity checks")
}
