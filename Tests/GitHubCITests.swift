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
    try check(all.reviewItems(hidePassed:true).map(\.id) == ["status-101"])
    try check(all.reviewItems(hidePassed:false).first?.id == "status-101")
    try check(both.reviewItems(hidePassed:true) == both.items)
    let mixed = try await fetch(runs([run(1,"success"),run(2,"neutral"),run(3,"future"),run(4,nil,status:"queued")]),
                                statuses([status(5,"failure"),status(6,"pending")],state:"failure"))
    let priority: [GitHubCI.State] = [.failed,.unknown,.pending,.pending,.inconclusive,.passed]
    try check(mixed.reviewItems(hidePassed:false).map(\.state) == priority)
    try check(mixed.reviewItems(hidePassed:true).map(\.state) == Array(priority.dropLast()))
    try check(mixed.changes(since:missing).map(\.item.state) == priority)
    try check(mixed.summary == "失败或取消 1 · 未知 1 · 进行中 2 · 跳过或中性 1 · 通过 1")
    try check(mixed.state == .failed && !mixed.state.allowsReview)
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
    let diagnostics: [(Data,Data,Data?,Data?,String)] = try [
        (runs([run(1,"success",head:"private")]),green,nil,nil,"检查运行第 1 页 · 与交付提交不符"),
        (passed,statuses([status(1,"success")],state:"failure"),nil,nil,"提交状态第 1 页 · 汇总状态与明细不符"),
        (runs([],count:1001),green,nil,nil,"超过 1000 项"),
        (many,green,runs([run(1,"success")],count:101),nil,"检查运行第 2 页 · 记录编号重复"),
        (many,green,runs([run(101,"success")],count:102),nil,"检查运行第 2 页 · 读取期间记录总数变化"),
        (passed,contexts,nil,statuses([status(101,"success")],state:"success",count:101),"提交状态第 2 页 · 读取期间汇总状态变化"),
        (passed,contexts,nil,Data("private".utf8),"提交状态第 2 页 · 响应格式无效")
    ]
    for (a,b,c,d,reason) in diagnostics {
        do {
            _ = try await fetch(a,b,nextRuns:c,nextStatuses:d)
            throw Problem("未拦截异常 CI 分页")
        } catch let error as Problem {
            try check(error.localizedDescription.contains(reason) && !error.localizedDescription.contains("private"))
        }
    }
    for checks in [true,false] {
        do {
            _ = try await GitHubCI.fetch(sha:sha) { resource in
                switch resource {
                case .checks(1): return checks ? many : passed
                case .statuses(1): return checks ? green : contexts
                case .checks(2): throw GitHubPR.ReadFailure.oversized
                case .statuses(2): throw Problem("private-response")
                default: preconditionFailure("unexpected page")
                }
            }
            throw Problem("未拦截 CI 读取失败")
        } catch let error as Problem {
            let expected = checks ? "检查运行第 2 页 · GitHub 返回的数据过大" : "提交状态第 2 页 · 读取失败"
            try check(error.localizedDescription.contains(expected) && !error.localizedDescription.contains("private"))
        }
    }
    do {
        _ = try await GitHubCI.fetch(sha:sha) { _ in throw CancellationError() }
        throw Problem("取消读取仍返回结果")
    } catch is CancellationError {}
    print("PASS CI page diagnostics · source, page, read errors, cancellation, pagination drift and private fields")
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
        try check(separate.map(\.kind) == [.removed,.added])
    }
    let duplicate = try await fetch(runs([job(2,"success"),job(3,"success")]),green)
    try check(!duplicate.changes(since:first).contains { $0.kind == .rerun })
    try check(!first.changes(since:duplicate).contains { $0.kind == .rerun })
    // Two failures start together. The retries start and finish separately.
    func replay(_ ids: [String], override: [String:Any] = [:]) throws -> GitHubCIReplay {
        try GitHubCIReplay.load(["org/project",sha] + ids) { path,_ in
            guard let id = Int(path.split(separator:"/").last ?? ""), (1...4).contains(id) else {
                throw Problem("unexpected test job")
            }
            let failed = id.isMultiple(of:2) == false
            let times = [("00","03"),("04","06"),("00","03"),("05","07")][id-1]
            var record = job(id,failed ? "failure" : "success",name:id <= 2 ? "Swift" : "Python")
            record["run_id"] = 77
            record["run_attempt"] = failed ? 1 : 2
            record["started_at"] = "2026-01-01T00:00:\(times.0)Z"
            record["completed_at"] = "2026-01-01T00:00:\(times.1)Z"
            if id == 4 { record.merge(override) { _,new in new } }
            return try JSONSerialization.data(withJSONObject:record)
        }
    }
    let ids = ["1","2","3","4"]
    let batch = try replay(ids)
    try check(batch.initialFrames.count == 1 && batch.retryFrames.count == 3)
    try check(try await fetch(batch.initialFrames[0],emptyStatuses).items.map(\.state) == [.pending,.pending])
    try check(try await fetch(batch.retryFrames[0],emptyStatuses).items.map(\.state) == [.pending,.failed])
    try check(try await fetch(batch.retryFrames[1],emptyStatuses).items.map(\.state) == [.pending,.pending])
    try check(try await fetch(batch.retryFrames[2],emptyStatuses).items.map(\.state) == [.passed,.pending])
    let recovered = try await fetch(batch.recovered,emptyStatuses)
    let failures = try await fetch(batch.failed,emptyStatuses)
    try check(recovered.changes(since:failures).map(\.kind) == [.rerun,.rerun])
    var history = GitHubCI.History()
    let instant = Date(timeIntervalSince1970:1_700_000_000)
    history.record(failures,source:.manual,at:instant)
    history.record(recovered,source:.confirmation,at:instant)
    try check(history.entries.map(\.id) == [1,2] && history.entries.allSatisfy { $0.time == instant })
    try check(history.entries.last?.alreadyFinished == 2 && history.entries.last?.source == .confirmation)
    history.record(recovered,source:.manual)
    try check(history.entries.last?.changes == 0 && history.entries[1].alreadyFinished == 2)
    history.record(missing,source:.manual)
    try check(history.entries.last?.removed == 2 && history.entries.last?.alreadyFinished == 0)
    for _ in 0..<GitHubCI.History.limit { history.record(missing,source:.manual) }
    try check(history.entries.count == GitHubCI.History.limit && history.entries.first?.id == 5)
    try check(history.entries.last?.id == GitHubCI.History.limit + 4)
    try await testCIObservation(sha:sha,batch:batch,emptyStatuses:emptyStatuses)
    try check(try replay(["1","2"]).count == 1)
    for invalid in [[],["1"],["1","1"],["2","1"],["1","4"],["1","2","3"],ids + ids + ids] {
        try check((try? replay(invalid)) == nil)
    }
    let invalidFields: [[String:Any]] = [["run_attempt":3],["run_id":88],["app_id":100],["head_sha":"bad"],
                                         ["started_at":"2026-01-01T00:00:02Z"],["completed_at":"2026-01-01T00:00:01Z"]]
    for override in invalidFields { try check((try? replay(ids,override:override)) == nil) }
    print("CI batch: review priority, pagination, filters, staggered retries and invalid groups passed")
    print("CI changes: recovery, same outcome, missing, duplicates, context and workflow isolation passed")
    print("GitHub CI: outcomes, contexts, SHA, pagination, duplicates and partial responses passed")
}

private func testCIObservation(sha: String, batch: GitHubCIReplay, emptyStatuses: Data) async throws {
    actor Pages {
        var metadata: [Data]
        var checks: [Data]
        let statuses: Data
        init(_ metadata: [Data], _ checks: [Data], _ statuses: Data) {
            self.metadata = metadata
            self.checks = checks
            self.statuses = statuses
        }
        func read(_ resource: GitHubPR.Resource) throws -> Data {
            switch resource {
            case .metadata where !metadata.isEmpty: return metadata.removeFirst()
            case .checks(1) where !checks.isEmpty: return checks.removeFirst()
            case .statuses(1): return statuses
            default: throw Problem("unexpected observation read")
            }
        }
    }
    let base = String(repeating:"c",count:40)
    func pr(_ head: String, branch: String = "main", baseline: String? = nil, state: String = "open") -> Data {
        Data("""
        {"number":7,"user":{"login":"alice"},"state":"\(state)","draft":false,
         "head":{"sha":"\(head)","ref":"change"},
         "base":{"ref":"\(branch)","sha":"\(baseline ?? base)","repo":{"full_name":"org/project","fork":false}}}
        """.utf8)
    }
    let args = ["org/project","7",sha]
    let valid = pr(sha)
    let full = Pages(Array(repeating:valid,count:8),
                     [batch.initialFrames[0],batch.failed,batch.retryFrames[1],batch.recovered],emptyStatuses)
    let entries = try await GitHubCIObservation.run(args + ["10"],fixture:{ try await full.read($0) },pause:{})
    precondition(entries.map(\.state) == [.pending,.failed,.pending,.passed])
    precondition(entries.map(\.source) == [.manual,.scheduled,.scheduled,.scheduled])
    precondition(entries.map(\.reruns) == [0,0,2,0] && entries.allSatisfy { $0.alreadyFinished == 0 })
    func observe(_ reads: [Data], expectRecovery: Bool) async throws {
        let pages = Pages(Array(repeating:valid,count:reads.count * 2),reads,emptyStatuses)
        do {
            let result = try await GitHubCIObservation.run(args + [String(reads.count-1),"--require-recovery"],
                                                           fixture:{ try await pages.read($0) },pause:{})
            precondition(expectRecovery && result.count == reads.count)
        } catch let issue as Problem where issue.localizedDescription.contains("未连续观察") {
            precondition(!expectRecovery)
        }
    }
    func replace(_ data: Data, _ original: String, _ new: String) -> Data {
        let text = String(decoding:data,as:UTF8.self)
        precondition(text.contains(original))
        return Data(text.replacingOccurrences(of:original,with:new).utf8)
    }
    let start = batch.initialFrames[0], failure = batch.failed, retry = batch.retryFrames[1], end = batch.recovered
    let queued = replace(retry,"in_progress","queued")
    try await observe([start,failure,retry,end],expectRecovery:true)
    try await observe([start,start,failure,failure,queued,retry,end],expectRecovery:true)
    try await observe([start,failure,queued,end],expectRecovery:false)
    try await observe([start,failure,failure,end],expectRecovery:false)
    try await observe([failure,failure,retry,end],expectRecovery:false)
    try await observe([start,failure,start,replace(failure,"failure","success")],expectRecovery:false)
    try await observe([start,failure,retry,replace(end,"success","cancelled")],expectRecovery:false)
    try await observe([start,failure,replace(retry,"Swift","Python"),end],expectRecovery:false)
    try await observe([start,failure,replace(retry,"Python","Other"),replace(end,"Swift","Another")],expectRecovery:false)
    try await observe([start,failure,replace(retry,"org","other"),end],expectRecovery:false)
    print("CI strict: same-job recovery, queued only, gaps, ambiguity and unrelated outcomes passed")
    let short = Pages([valid,valid],[batch.failed],emptyStatuses)
    let one = try await GitHubCIObservation.run(args + ["0"],fixture:{ try await short.read($0) },pause:{ preconditionFailure() })
    precondition(one.count == 1 && one.first?.state == .failed)
    for bad in [args + ["-1"],args + ["11"],args + ["2","--require-recovery"],
                ["org/..","7",sha],["org/project","0",sha],["org/project","7","bad"]] {
        let result = try? await GitHubCIObservation.run(bad,fixture:{ _ in preconditionFailure("invalid arguments") })
        precondition(result == nil)
    }
    for changed in [pr(base),pr(sha,branch:"release"),pr(sha,baseline:sha),pr(sha,state:"closed"),Data()] {
        let moved = Pages([valid,changed],[batch.recovered],emptyStatuses)
        let result = try? await GitHubCIObservation.run(args,fixture:{ try await moved.read($0) },pause:{})
        precondition(result == nil)
    }
    let cancelled = Pages([valid,valid],[batch.failed],emptyStatuses)
    do {
        _ = try await GitHubCIObservation.run(args,fixture:{ try await cancelled.read($0) },pause:{ throw CancellationError() })
        preconditionFailure("cancelled observation")
    } catch is CancellationError {}
    print("CI observation: history, gaps, pinned head/base, stop, cancellation and recovery passed")
}
