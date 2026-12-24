import Foundation

func testGitHubCI() async throws {
    let sha = String(repeating:"b",count:40)
    func check(_ ok: Bool, line: Int = #line) throws {
        if !ok { throw Problem("CI 断言失败 · \(line)") }
    }
    func run(_ id: Int, _ result: String?, status: String = "completed", head: String? = nil) -> [String:Any] {
        ["id":id,"name":"test \(id)","head_sha":head ?? sha,"status":status,"conclusion":result as Any? ?? NSNull()]
    }
    func status(_ id: Int, _ value: String) -> [String:Any] {
        ["id":id,"context":"context \(id)","state":value]
    }
    func runs(_ entries: [[String:Any]], count: Int? = nil) throws -> Data {
        try JSONSerialization.data(withJSONObject:["total_count":count ?? entries.count,"check_runs":entries])
    }
    func statuses(_ entries: [[String:Any]], state: String, count: Int? = nil, hash: String? = nil) throws -> Data {
        try JSONSerialization.data(withJSONObject:["total_count":count ?? entries.count,"statuses":entries,
                                                   "state":state,"sha":hash ?? sha])
    }
    let emptyRuns = try runs([])
    let emptyStatuses = try statuses([],state:"pending")
    func fetch(_ checks: Data, _ states: Data, nextRuns: Data? = nil, nextStatuses: Data? = nil) async throws -> GitHubCI {
        try await GitHubCI.fetch(sha:sha) { resource in
            switch resource {
            case .checks(1): checks
            case .statuses(1): states
            case .checks(2): nextRuns ?? Data()
            case .statuses(2): nextStatuses ?? Data()
            default: preconditionFailure("unexpected resource")
            }
        }
    }
    let missing = try await fetch(emptyRuns,emptyStatuses)
    try check(missing.state == .missing && missing.items.isEmpty)
    let passed = try runs([run(1,"success")])
    let green = try statuses([status(1,"success")],state:"success")
    let both = try await fetch(passed,green)
    try check(both.state == .passed && both.items.count == 2 && both.items[0].id != both.items[1].id)
    try check(try await fetch(emptyRuns,green).state == .passed)
    for label in ["skipped","neutral"] {
        try check(try await fetch(runs([run(1,label)]),green).state == .inconclusive)
    }
    for label in ["failure","cancelled","timed_out","stale","action_required","startup_failure"] {
        try check(try await fetch(runs([run(1,label)]),green).state == .failed)
    }
    for label in ["queued","in_progress","requested","waiting","pending"] {
        try check(try await fetch(runs([run(1,nil,status:label)]),green).state == .pending)
    }
    try check(try await fetch(runs([run(1,"future")]),green).state == .unknown)
    try check(try await fetch(passed,statuses([status(4,"error")],state:"failure")).state == .failed)
    let many = try runs((1...100).map { run($0,"success") },count:101)
    let contexts = try statuses((1...100).map { status($0,"success") },state:"failure",count:101)
    let last = try runs([run(101,"success")],count:101)
    let red = try statuses([status(101,"failure")],state:"failure",count:101)
    let all = try await fetch(many,contexts,nextRuns:last,nextStatuses:red)
    try check(all.state == .failed && all.items.count == 202)
    let reverse = try runs((1...100).reversed().map { run($0,"success") },count:101)
    try check(try await fetch(reverse,contexts,nextRuns:last,nextStatuses:red) == all)

    let bad: [(Data,Data,Data?)] = try [
        (Data(),green,nil), (passed,Data(),nil),
        (runs([run(1,"success",head:"wrong")]),green,nil),
        (passed,statuses([],state:"pending",hash:"wrong"),nil),
        (passed,statuses([status(4,"success")],state:"failure"),nil),
        (runs([run(1,"success"),run(1,"success")]),green,nil),
        (runs([],count:1),green,nil), (runs([],count:1001),green,nil),
        (many,green,runs([run(1,"success")],count:101)),
        (many,green,runs([run(101,"success")],count:102)),
        (many,green,nil)
    ]
    for (a,b,c) in bad {
        let result = try? await fetch(a,b,nextRuns:c)
        try check(result == nil)
    }
    func job(_ id: Int, _ conclusion: String, workflow: Int = 77, repo: String = "org/project",
             app: Int = 99, name: String = "Test") -> [String:Any] {
        var entry = run(id,conclusion)
        entry["name"] = name
        entry["app_id"] = app
        entry["details_url"] = "https://github.com/\(repo)/actions/runs/\(workflow)/job/\(id)"
        return entry
    }
    let first = try await fetch(runs([job(1,"failure")]),green)
    let second = try await fetch(runs([job(2,"success")]),green)
    let diff = second.changes(since:first)
    try check(diff.count == 1 && diff.first?.kind == .rerun && diff.first?.previous?.detail == "failure")
    try check(second.changes(since:second).isEmpty)
    let rerun = try await fetch(runs([job(3,"success")]),green)
    try check(rerun.changes(since:second).first?.kind == .rerun)
    try check(missing.changes(since:first).allSatisfy { $0.kind == .removed })
    let progress = try await fetch(runs([job(1,"success")]),green)
    try check(progress.changes(since:first).first?.kind == .updated)
    let context = try await fetch(passed,statuses([["id":2,"context":"Context 1","state":"pending"]],state:"pending"))
    let statusDiff = context.changes(since:both)
    try check(statusDiff.count == 1 && statusDiff.first?.kind == .updated && statusDiff.first?.item.state == .pending)
    var external = job(2,"success")
    external["details_url"] = "https://other.invalid/org/project/actions/runs/77/job/2"
    for item in [job(2,"success",workflow:78),job(2,"success",repo:"other/project"),
                 job(2,"success",app:98),job(2,"success",name:"Other test"),external] {
        let unrelated = try await fetch(runs([item]),green)
        let separate = unrelated.changes(since:first)
        try check(separate.map(\.kind) == [.added,.removed])
    }
    let duplicate = try await fetch(runs([job(2,"success"),job(3,"success")]),green)
    try check(!duplicate.changes(since:first).contains { $0.kind == .rerun })
    try check(!first.changes(since:duplicate).contains { $0.kind == .rerun })
    print("CI changes: recovery, same outcome, missing, duplicates, context and workflow isolation passed")
    print("GitHub CI: outcomes, contexts, SHA, pagination, duplicates and partial responses passed")
}
