import Foundation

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
    let mirrored = try outgoing.mirroring(done)
    try check(!mirrored.incoming && mirrored.state == .submitted)
    try check(try mirrored.mirroring(done) == mirrored)
    let mirroredClaim = try outgoing.mirroring(claimed)
    try check((try? mirroredClaim.mirroring(approved)) == nil)
    var changedResult = result
    changedResult["headSHA"] = String(repeating:"b", count:40)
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
    print("Development progress tests passed")
}
