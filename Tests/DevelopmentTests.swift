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
