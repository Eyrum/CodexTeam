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
    // The original decision and its first outstanding receipt are immutable.
    try check((try? other.queueSavedDecision(accepted,in:"accept")) == nil)
    try check(try db.pendingJobs(in:"accept") == [accepted.id:revision])
    try check(try db.acknowledge(accepted.id,revision:revision,in:"accept"))
    try check((try? other.queueSavedDecision(closed,in:"accept")) == nil)
    try check((try? other.queueSavedDecision(accepted,in:"wrong-device")) == nil)
    try db.recordInboundConflict(accepted.id,in:"accept")
    try check((try? other.queueSavedDecision(accepted,in:"accept")) == nil)
    try check(try db.pendingJobs(in:"accept").isEmpty && db.jobs(in:"accept") == [accepted])
    for item in [request,completeView,mirrored,confirmed,end,cancelledView] {
        let scope = UUID().uuidString
        try db.saveJob(item,in:scope)
        try check((try? other.queueSavedDecision(item,in:scope)) == nil)
        try check(try db.pendingJobs(in:scope).isEmpty && db.jobs(in:scope) == [item])
    }
    let reviewed = try mirrored.applying(.accept)
    for item in [accepted,closed,closedCancel,reviewed] {
        let scope = UUID().uuidString
        try db.saveJob(item,in:scope)
        let replay = try other.queueSavedDecision(item,in:scope)
        try check(try !db.acknowledge(item.id,revision:revision,in:scope))
        try check(try db.pendingJobs(in:scope) == [item.id:replay] && db.jobs(in:scope) == [item])
        try check(try db.acknowledge(item.id,revision:replay,in:scope))
    }
    print("PASS saved decisions · roles, originals, conflict, independent revisions and stale acknowledgement")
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

func testClarifications() throws {
    func check(_ ok: Bool, _ line: Int = #line) throws {
        if !ok { throw Problem("澄清断言失败 · \(line)") }
    }
    func mirror(_ owner: DevJob, _ snapshot: DevJob) throws -> DevJob {
        try owner.mirroring(snapshot,supportsLifecycle:true,supportsClarification:true)
    }
    func receive(_ worker: DevJob, _ packet: DevJob) throws -> DevJob {
        try worker.receivingReview(packet,supportsClarification:true)
    }
    func edited(_ job: DevJob, _ field: String, _ value: Any) throws -> DevJob {
        var dict = try JSONSerialization.jsonObject(with:JSONEncoder().encode(job)) as! [String:Any]
        dict[field] = value
        return try JSONDecoder().decode(DevJob.self,from:JSONSerialization.data(withJSONObject:dict))
    }
    func row(_ job: DevJob, ready: Bool = true) -> DevInboxItem {
        DevInboxItem(job:job,sync:nil,execution:nil,waking:false,lifecycleReady:ready)
    }

    let request = try DevJob(request:["repository":"org/demo","text":"test scope"])
    let pending = try request.received()
    let approved = try pending.changing("approve")
    let claimed = try approved.changing("dev_claim",["repository":request.repository])
    try check(!claimed.json().contains("questions") && !claimed.json().contains("answers"))
    let id = UUID()
    for job in [pending,approved,try request.mirroring(claimed)] {
        try check((try? job.clarifying("dev_clarify",questionId:id,text:"scope")) == nil)
    }
    for text in [""," ","a\nb","a\tb",String(repeating:"问",count:201)] {
        try check((try? claimed.clarifying("dev_clarify",questionId:id,text:text)) == nil)
    }
    let question = String(repeating:"问",count:200)
    let asked = try claimed.clarifying("dev_clarify",questionId:id,text:question)
    let received = try mirror(request,asked)
    try check(received.canAnswer && !asked.canAsk && row(received).attention == .answerQuestion)
    try check(row(received).summary["questionId"] == id.uuidString && !row(received).summary.values.contains(question))
    try check(row(received,ready:false).attention == .restoreBinding)
    try check(try asked.clarifying("dev_clarify",questionId:id,text:question) == asked)
    try check((try? asked.clarifying("dev_clarify",questionId:UUID(),text:"next")) == nil)
    try check((try? asked.clarifying("dev_answer",questionId:id,text:"x")) == nil)
    try check((try? received.clarifying("dev_answer",questionId:UUID(),text:"x")) == nil)
    try check((try? received.clarifying("dev_answer",questionId:id,text:"\n")) == nil)
    try check((try? asked.wireJSON(supportsProgress:true,supportsLifecycle:true)) == nil)
    try check((try? request.mirroring(asked,supportsLifecycle:true)) == nil)
    try check((try? mirror(received,claimed)) == nil)
    let changed = try claimed.clarifying("dev_clarify",questionId:id,text:"replacement")
    try check((try? mirror(received,changed)) == nil)

    let replied = try received.clarifying("dev_answer",questionId:id,text:"yes")
    let packet = try replied.reviewPacket()
    try check(packet.questions == nil && packet.answers?.first?.text == "yes")
    try check((try? asked.receivingReview(packet)) == nil)
    try check((try? receive(claimed,packet)) == nil)
    let seen = try receive(asked,packet)
    try check(try receive(seen,packet) == seen && seen.executionOnly == asked)
    try check(try mirror(replied,seen.executionOnly) == replied)
    try check((try? mirror(replied,seen)) == nil)
    try check(row(seen).attention == .reviewAnswer && row(replied).attention == nil)
    let forged = try received.clarifying("dev_answer",questionId:id,text:"no")
    try check((try? receive(seen,forged.reviewPacket())) == nil)
    try check((try? seen.clarifying("dev_clarify",questionId:id,text:"reuse")) == nil)
    try check((try? replied.clarifying("dev_answer",questionId:id,text:"change")) == nil)
    let duplicate = ["questionId":id.uuidString,"text":"x"]
    let fresh = ["questionId":UUID().uuidString,"text":"more"]
    for invalid in [[],[duplicate,duplicate],[duplicate,fresh],[["questionId":id.uuidString,"text":"\t"]]] {
        try check((try? mirror(request,edited(asked,"questions",invalid))) == nil)
    }
    try check((try? receive(asked,edited(packet,"answers",[fresh]))) == nil)
    try check((try? receive(asked,edited(packet,"answers",[duplicate,duplicate]))) == nil)
    try check((try? receive(asked,edited(packet,"questions",[duplicate]))) == nil)
    let progress = ["phase":"testing","message":"checked"]
    let earlier = try asked.changing("dev_progress",progress)
    let concurrent = try receive(earlier,packet)
    try check(row(concurrent).attention == .reviewAnswer && concurrent.progress == earlier.progress)
    let later = try concurrent.changing("dev_progress",["phase":"testing","message":"checked reply"])
    try check(row(later).attention == nil && later.progress?.answeredThrough == id)
    try check(try mirror(replied,later.executionOnly).answers == replied.answers)
    try check((try? mirror(received,later.executionOnly)) == nil)

    // Cancellation and terminal results can cross an in-flight question or answer.
    let cancel = try received.applying(.requestCancel,note:"stop")
    let stopping = try receive(asked,cancel.reviewPacket())
    try check(!cancel.canAnswer && row(stopping).attention == .reviewCancellation)
    let stopped = try stopping.applying(.cancel,note:"stopped")
    let archived = try mirror(cancel,stopped.executionOnly).applying(.close)
    let cancelled = try receive(stopped,archived.reviewPacket())
    try check(cancelled.closed == true)
    let late = try edited(archived,"answers",[duplicate])
    try check((try? receive(cancelled,late)) == nil)
    let finished = try asked.applying(.complete,note:"done")
    let closed = try mirror(replied,finished.executionOnly).applying(.accept).applying(.close)
    let result = try receive(finished,closed.reviewPacket())
    try check(result.closed == true && result.answers == replied.answers && !result.canAsk)
    try check(try mirror(closed,result.executionOnly) == closed)
    try check((try? result.clarifying("dev_clarify",questionId:UUID(),text:"late")) == nil)

    var owner = replied
    var worker = seen
    for round in 2...3 {
        let next = UUID()
        worker = try worker.clarifying("dev_clarify",questionId:next,text:"Q\(round)")
        owner = try mirror(owner,worker.executionOnly)
        try check(try owner.clarifying("dev_answer",questionId:id,text:"yes") == owner)
        try check(try receive(worker,owner.reviewPacket()) == worker)
        owner = try owner.clarifying("dev_answer",questionId:next,text:"A\(round)")
        worker = try receive(worker,owner.reviewPacket())
    }
    try check(worker.answers?.count == 3 && !worker.canAsk && row(worker).summary["questionCount"] == "3")
    try check((try? worker.clarifying("dev_clarify",questionId:UUID(),text:"fourth")) == nil)
    try check((try? receive(worker,packet)) == nil)
    let tooMany = try JSONSerialization.jsonObject(with:JSONEncoder().encode(worker.questions)) as! [[String:String]]
    try check((try? mirror(owner,edited(worker.executionOnly,"questions",tooMany + [fresh]))) == nil)
    print("Clarifications: roles, replay, immutable history, limits, crossed results and inbox passed")

    let help = try claimed.clarifying("dev_request_help",questionId:id,text:"test plan?")
    let ownerHelp = try request.mirroring(help,supportsLifecycle:true,supportsClarification:true,supportsHelp:true)
    try check(row(ownerHelp).attention == .respondHelp && ownerHelp.helpToReview?.text == "test plan?")
    try check(!row(ownerHelp).summary.values.contains("test plan?") && row(ownerHelp,ready:false).attention == .restoreBinding)
    try check((try? mirror(request,help)) == nil)
    try check((try? help.wireJSON(supportsProgress:true,supportsLifecycle:true,supportsClarification:true)) == nil)
    try check((try? ownerHelp.clarifying("dev_answer",questionId:id,text:"bypass")) == nil)
    try check((try? help.resolvingHelp(questionId:id,advice:"wrong side")) == nil)
    try check((try? ownerHelp.resolvingHelp(questionId:UUID(),advice:"stale")) == nil)
    try check((try? ownerHelp.resolvingHelp(questionId:id,advice:"a\nb")) == nil)
    try check((try? received.resolvingHelp(questionId:id,advice:"not help")) == nil)
    try check((try? ownerHelp.applying(.requestCancel,note:"stop").resolvingHelp(questionId:id,advice:nil)) == nil)
    try check((try? help.clarifying("dev_clarify",questionId:UUID(),text:"second")) == nil)
    try check((try? worker.clarifying("dev_request_help",questionId:UUID(),text:"fourth")) == nil)
    let advice = try ownerHelp.resolvingHelp(questionId:id,advice:"recheck the task ID")
    let advicePacket = try advice.reviewPacket()
    try check(advicePacket.questions == nil && advicePacket.requiresHelp)
    try check((try? receive(help,advicePacket)) == nil)
    try check((try? asked.receivingReview(advicePacket,supportsClarification:true,supportsHelp:true)) == nil)
    try check((try? help.receivingReview(packet,supportsClarification:true,supportsHelp:true)) == nil)
    let advised = try help.receivingReview(advicePacket,supportsClarification:true,supportsHelp:true)
    try check(row(advised).attention == .reviewAdvice && advised.answers?.first?.kind == .advice)
    let rejected = try ownerHelp.resolvingHelp(questionId:id,advice:nil).reviewPacket()
    let refused = try help.receivingReview(rejected,supportsClarification:true,supportsHelp:true)
    try check(row(refused).attention == .helpDeclined && refused.answers?.first?.text == DevClarification.refusal)
    try check((try? advised.receivingReview(rejected,supportsClarification:true,supportsHelp:true)) == nil)
    let badDecline = try edited(rejected,"answers",[["questionId":id.uuidString,"text":"private draft","kind":"declined"]])
    try check((try? help.receivingReview(badDecline,supportsClarification:true,supportsHelp:true)) == nil)
    let fakeQuestion = try edited(help,"questions",[["questionId":id.uuidString,"text":"test","kind":"advice"]])
    try check((try? request.mirroring(fakeQuestion,supportsLifecycle:true,supportsClarification:true,supportsHelp:true)) == nil)
    print("Help request roles, refusal, capability negotiation and shared limit passed")
    try testStoredProgressAndQuestions(later)
}

private func testStoredProgressAndQuestions(_ answered: DevJob) throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:folder) }
    let url = folder.appendingPathComponent("history.sqlite")
    let db = try HistoryStore(url:url)
    let open = UUID(), revision = UUID(), scope = "private-scope"
    let job = try answered.clarifying("dev_request_help",questionId:open,text:"private-question")
    var invalid = try JSONSerialization.jsonObject(with:JSONEncoder().encode(job)) as! [String:Any]
    invalid.removeValue(forKey:"answers")
    let broken = try JSONDecoder().decode(DevJob.self,from:JSONSerialization.data(withJSONObject:invalid))
    do {
        try db.saveJob(broken,in:scope,pending:revision)
        throw Problem("问答缺失仍登记了待发版本")
    } catch HistoryStore.InvalidJob.updates(_) {}
    guard try db.jobs(in:scope).isEmpty, try db.pendingJobs(in:scope).isEmpty
    else { throw Problem("异常问答留下了部分记录") }
    try db.saveJob(job,in:scope,pending:revision)
    var handle: OpaquePointer?
    guard sqlite3_open(url.path,&handle) == SQLITE_OK else { throw Problem("无法打开进度测试库") }
    defer { sqlite3_close(handle) }
    func sql(_ statement: String) throws {
        guard sqlite3_exec(handle,statement,nil,nil,nil) == SQLITE_OK else { throw Problem("构造异常进度或问答失败") }
    }
    try sql("CREATE TEMP TABLE saved AS SELECT j FROM development")
    for fields in [
        "'$.progress.seq',0", "'$.progress.phase','private-phase'",
        "'$.progress.message',printf('%0241d',1)",
        "'$.state','approved','$.questions',NULL,'$.answers',NULL,'$.progress.answeredThrough',NULL",
        "'$.answers[0].questionId','\(open.uuidString)'",
        "'$.questions[1].questionId',json_extract(j,'$.questions[0].questionId')",
        "'$.questions[0].kind','help'",
        "'$.progress.answeredThrough','\(open.uuidString)'"
    ] {
        try sql("UPDATE development SET j=json_set(j,\(fields))")
        let reopened = try HistoryStore(url:url)
        do {
            _ = try reopened.jobs(in:scope)
            throw Problem("错误放行异常进度或问答")
        } catch let issue as HistoryStore.InvalidJob {
            let note = issue.localizedDescription
            guard note.contains("保留原库"), note.contains(job.id.uuidString.prefix(8)),
                  !note.contains(job.id.uuidString), !note.contains("private")
            else { throw Problem("进度或问答提示未定位原单或泄漏正文") }
        }
        guard try reopened.pendingJobs(in:scope) == [job.id:revision] else { throw Problem("待同步版本改变") }
        try sql("UPDATE development SET j=(SELECT j FROM saved)")
    }
    let restored = try HistoryStore(url:url)
    guard try restored.jobs(in:scope) == [job], job.unanswered?.questionId == open,
          try restored.pendingJobs(in:scope) == [job.id:revision]
    else { throw Problem("恢复后进度、问答或待同步版本不符") }
    print("PASS stored progress and questions · invalid state, reply pairing, pending revision and recovery")
}
