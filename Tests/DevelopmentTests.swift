import Foundation
import SQLite3

func testDevelopment() throws {
    func check(_ ok: Bool) throws { if !ok { throw Problem("开发单断言失败") } }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let db = try HistoryStore(url: url)
    let repo = "org/CodexTeam"
    let outgoing = try DevJob(request: ["repository":repo, "text":"实现邀请"])
    let incoming = try outgoing.received()
    let claim = ["repository":repo]
    let result = ["prURL":"https://github.com/org/CodexTeam/pull/7",
                  "headSHA":String(repeating:"a", count:40), "tests":"swift tests passed"]
    try check((try? DevJob(request: ["repository":"../private", "text":"x"])) == nil)
    try check((try? outgoing.changing("approve")) == nil)
    try check((try? incoming.changing("dev_claim", claim)) == nil)
    try check((try? incoming.changing("reject").changing("approve")) == nil)
    let approved = try incoming.changing("approve")
    try check((try? approved.changing("dev_claim", ["repository":"wrong/fork"])) == nil)
    let claimed = try approved.changing("dev_claim", claim)
    try check((try? claimed.changing("dev_claim", claim)) == nil)
    try check((try? approved.changing("dev_report",result)) == nil)
    for (field,bad) in [("prURL","https://github.com/other/repo/pull/1"),
                        ("prURL","https://github.com/org/CodexTeam/pull/7?token=x"),
                        ("headSHA","1234"),("tests"," ")] {
        var fields = result
        fields[field] = bad
        try check((try? claimed.changing("dev_report",fields)) == nil)
    }
    let done = try claimed.changing("dev_report",result)
    try check(done.state == .submitted && done.prURL == result["prURL"])
    try check((try? done.changing("dev_block",["text":"x"])) == nil)
    try check(try claimed.changing("dev_block",["text":"测试失败"]).state == .blocked)
    try check(try done.changing("dev_report",result) == done)
    let stopped = try claimed.changing("dev_block",["text":"waiting"])
    try check(try stopped.changing("dev_block",["text":"waiting"]) == stopped)
    try check((try? stopped.changing("dev_block",["text":"other"])) == nil)
    let mirrored = try outgoing.mirroring(done)
    try check(!mirrored.incoming && mirrored.state == .submitted)
    try check(try mirrored.mirroring(done) == mirrored)
    let mirroredClaim = try outgoing.mirroring(claimed)
    try check((try? mirroredClaim.mirroring(approved)) == nil)
    var changedResult = result
    changedResult["headSHA"] = String(repeating:"b", count:40)
    try check((try? done.changing("dev_report",changedResult)) == nil)
    let conflicting = try claimed.changing("dev_report", changedResult)
    try check((try? mirrored.mirroring(conflicting)) == nil)
    try check(try mirrored.mirroring(done) == mirrored && mirrored.headSHA == result["headSHA"])
    try check((try? mirrored.mirroring(approved)) == nil)
    try check((try? incoming.mirroring(done)) == nil)
    try db.saveJob(incoming, in:"pair")
    let other = try HistoryStore(url:url)
    try db.saveJob(approved, replacing:incoming, in:"pair")
    try db.saveJob(claimed, replacing:approved, in:"pair")
    try check((try? other.saveJob(claimed, replacing:approved, in:"pair")) == nil)
    try check((try? other.saveJob(incoming, in:"pair")) == nil)
    try db.saveJob(done, replacing:claimed, in:"pair")
    try check(try db.jobs(in:"other").isEmpty)
    try check(try db.recent(in:"pair",limit:1,pending:false).isEmpty)
    try check(try HistoryStore(url:url).jobs(in:"pair") == [done])
    let completed = try claimed.applying(.complete, note:"核对通过")
    let completeView = try outgoing.mirroring(completed, supportsLifecycle:true)
    try check(completeView.completion == "核对通过" && completeView.prURL == nil)
    try check((try? completeView.applying(.close)) == nil)
    try check((try? claimed.applying(.complete,note:" ",executing:false)) == nil)
    try check((try? claimed.applying(.cancel,note:"停止",executing:true)) == nil)
    try check((try? completed.changing("dev_progress",["phase":"testing","message":"late"])) == nil)
    try check((try? outgoing.mirroring(completed)) == nil)
    try check((try? completed.wireJSON(supportsProgress:true)) == nil)
    let accepted = try completeView.applying(.accept)
    let closed = try accepted.applying(.close)
    let confirmed = try completed.receivingReview(accepted.reviewPacket())
    let end = try confirmed.receivingReview(closed.reviewPacket())
    try check(try completed.receivingReview(closed.reviewPacket()) == end)
    try check(try end.receivingReview(closed.reviewPacket()) == end)
    try check(try closed.mirroring(end.executionOnly,supportsLifecycle:true) == closed)
    try check((try? end.receivingReview(accepted.reviewPacket())) == nil)
    try check((try? completeView.mirroring(end,supportsLifecycle:true)) == nil)
    try check((try? outgoing.receivingReview(accepted.reviewPacket())) == nil)
    let alternate = try claimed.applying(.complete,note:"不同结果")
    try check((try? alternate.receivingReview(accepted.reviewPacket())) == nil)
    try check((try? conflicting.receivingReview(mirrored.applying(.accept).reviewPacket())) == nil)
    let request = try mirroredClaim.applying(.requestCancel,note:"需求改变")
    let raced = try completed.receivingReview(request.reviewPacket())
    let winner = try request.mirroring(completed,supportsLifecycle:true)
    try check(raced.state == .completed && winner.cancelRequest == raced.cancelRequest)
    let cancelled = try claimed.receivingReview(request.reviewPacket()).applying(.cancel,note:"已停止")
    let cancelledView = try request.mirroring(cancelled.executionOnly,supportsLifecycle:true)
    try check((try? cancelledView.applying(.accept)) == nil)
    let closedCancel = try cancelledView.applying(.close)
    try check(try cancelled.receivingReview(closedCancel.reviewPacket()).closed == true)
    try check((try? closedCancel.mirroring(completed,supportsLifecycle:true)) == nil)
    try check((try? cancelled.changing("dev_report",result)) == nil)
    try db.saveJob(completeView,in:"accept")
    let revision = UUID()
    try db.saveJob(accepted,replacing:completeView,in:"accept",pending:revision)
    try check((try? other.saveJob(completeView,replacing:completeView,in:"accept")) == nil)
    try check(try other.jobs(in:"accept") == [accepted] && other.pendingJobs(in:"accept") == [accepted.id:revision])
    print("开发单测试通过")
}

func testDevelopmentProgress() throws {
    func check(_ ok: Bool, _ label: String) throws {
        if !ok { throw Problem("进度测试失败 · " + label) }
    }
    let outgoing = try DevJob(request: ["repository":"org/project", "text":"fixture"])
    let incoming = try outgoing.received()
    let approved = try incoming.changing("approve")
    let claimed = try approved.changing("dev_claim", ["repository":outgoing.repository])
    let fields = ["phase":"developing", "message":"实现校验"]
    let first = try claimed.changing("dev_progress", fields)
    let second = try first.changing("dev_progress", ["phase":"testing", "message":"执行回归测试"])
    let blocked = try second.changing("dev_block", ["text":"fixture"])
    let done = try second.changing("dev_report", ["prURL":"https://github.com/org/project/pull/1",
                                                   "headSHA":String(repeating:"a", count:40), "tests":"ok"])
    try check(first.progress?.seq == 1 && second.progress?.seq == 2, "local sequence")
    try check(try first.changing("dev_progress", fields) == first, "retry preserves timestamp")
    try check((try? first.changing("dev_claim", ["repository":outgoing.repository])) == nil, "single claim")
    let mirrored = try outgoing.mirroring(first)
    for job in [outgoing, incoming, approved, mirrored, done, blocked] {
        try check((try? job.changing("dev_progress", fields)) == nil, "ownership and state")
    }
    for phase in ["developing","testing","waiting_approval","publishing","network_issue"] {
        let update = try claimed.changing("dev_progress", ["phase":phase, "message":String(repeating:"好", count:80)])
        try check(update.state == .claimed && update.progress?.phase == phase, "phase")
    }
    for text in ["", "   ", "a\nb", "a\r", "b\u{2028}c", "a\0b", String(repeating:"好", count:81)] {
        try check((try? claimed.changing("dev_progress", ["phase":"testing","message":text])) == nil, "message")
    }
    for phase in ["submitted","blocked","unknown"] {
        try check((try? claimed.changing("dev_progress", ["phase":phase,"message":"x"])) == nil, "invalid phase")
    }
    let conflict = try claimed.changing("dev_progress", ["phase":"testing","message":"other"])
    try check((try? mirrored.mirroring(conflict)) == nil, "same seq different payload")
    try check(try mirrored.mirroring(first) == mirrored, "repeat push")
    let current = try mirrored.mirroring(second)
    try check(try outgoing.mirroring(second) == current, "missed intermediate updates")
    for stale in [claimed, first, try first.changing("dev_block", ["text":"stale"])] {
        try check((try? current.mirroring(stale)) == nil, "no rollback")
    }
    for terminal in [done, blocked] {
        let final = try current.mirroring(terminal)
        try check(final.progress == second.progress, "retain final snapshot")
        try check((try? final.mirroring(second)) == nil, "terminal cannot reopen")
    }
    let legacy = try done.wireJSON(supportsProgress:false)
    try check(!legacy.contains("\"progress\""), "legacy wire")
    let decoded = try JSONDecoder().decode(DevJob.self, from:Data(legacy.utf8))
    try check(try current.mirroring(decoded, supportsProgress:false).state == .submitted, "legacy completion")
    try check((try? outgoing.mirroring(first, supportsProgress:false)) == nil, "no negotiation")
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:url) }
    let db = try HistoryStore(url:url)
    let rival = try HistoryStore(url:url)
    try db.saveJob(claimed, in:"pair")
    try db.saveJob(first, replacing:claimed, in:"pair")
    try check((try? rival.saveJob(conflict, replacing:claimed, in:"pair")) == nil, "concurrent writer")
    try db.saveJob(second, replacing:first, in:"pair")
    try check(try HistoryStore(url:url).jobs(in:"pair") == [second], "reopen")
    try check(try rival.jobs(in:"other").isEmpty, "topic isolation")
    try db.saveJob(conflict,in:"sameVersion")
    try check((try? rival.saveJob(second,replacing:first,in:"sameVersion")) == nil, "same state and sequence, different snapshot")
    try check(try db.jobs(in:"sameVersion") == [conflict], "never clobber a different result")
    let old = UUID(), latest = UUID()
    try db.saveJob(first, in:"queue", pending:old)
    try db.saveJob(done, replacing:first, in:"queue", pending:latest)
    try check((try? rival.saveJob(blocked, replacing:first, in:"queue", pending:UUID())) == nil, "stale write")
    let reopened = try HistoryStore(url:url)
    try check(reopened.pendingJobs(in:"queue") == [done.id:latest], "reopen latest only")
    try check(reopened.pendingJobs(in:"other").isEmpty, "isolate queue")
    try check(!reopened.acknowledge(done.id, revision:latest, in:"other"), "wrong topic")
    try check(!reopened.acknowledge(done.id, revision:old, in:"queue"), "stale ACK")
    try check(reopened.acknowledge(done.id, revision:latest, in:"queue"), "exact ACK")
    try check(!reopened.acknowledge(done.id, revision:latest, in:"queue"), "duplicate ACK")
    try check(db.pendingJobs(in:"queue").isEmpty && db.jobs(in:"queue") == [done], "ACK retains result")
    var handle: OpaquePointer?
    try check(sqlite3_open(url.path, &handle) == SQLITE_OK, "open fixture")
    defer { sqlite3_close(handle) }
    try db.saveJob(first,in:"formatted")
    try check(sqlite3_exec(handle, "UPDATE development SET j=' ' || j WHERE s='formatted'",nil,nil,nil) == SQLITE_OK, "different JSON formatting")
    try db.saveJob(second,replacing:first,in:"formatted")
    try check(try db.jobs(in:"formatted") == [second], "equivalent snapshot")
    try check(sqlite3_exec(handle, """
        CREATE TRIGGER fail_outbox BEFORE INSERT ON development_pending
        BEGIN SELECT RAISE(ABORT,'fixture'); END;
        """, nil,nil,nil) == SQLITE_OK, "inject outbox failure")
    try db.saveJob(claimed,in:"rollback")
    try check((try? db.saveJob(second,replacing:claimed,in:"rollback",pending:UUID())) == nil, "failed transaction")
    try check(rival.jobs(in:"rollback") == [claimed] && rival.pendingJobs(in:"rollback").isEmpty, "atomic rollback")
    print("Development progress tests passed")
}
