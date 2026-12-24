import CryptoKit
import Foundation

extension InviteLoopback {
    // Run the same recovery and acceptance with fixtures or an explicitly chosen
    // live PR. In both cases only the two temporary sqlite stores are modified.
    static func checkGitHub(_ left: any DeviceKeyStore, _ right: any DeviceKeyStore, live: [String]? = nil,
                            replay: GitHubCIReplay? = nil) async throws {
        let args = live ?? ["org/project","7",UUID().uuidString,replay?.sha ?? String(repeating:"b",count:40),"alice/project","alice","main"]
        guard args.count == 7, let id = UUID(uuidString:args[2]), DevJob.validSHA(args[3]),
              let number = Int(args[1]), number > 0, String(number) == args[1] else {
            throw Problem("用法 ./build.sh --test-pr 上游 PR编号 测试单UUID headSHA 来源fork 作者 目标分支")
        }
        let repo = args[0], head = args[3], base = String(repeating:"c",count:40)
        let old = String(repeating:head.lowercased().hasPrefix("a") ? "e" : "a",count:40)
        let fixture = try DevJob(request:["taskId":id.uuidString,"repository":repo,"text":"隔离验收 · 模拟旧提交"])
        let submitted = try fixture.received().changing("approve").changing("dev_claim",["repository":repo])
            .changing("dev_report",["prURL":"https://github.com/\(repo)/pull/\(number)","headSHA":old,"tests":"模拟旧交付"])
        let owner = try fixture.mirroring(submitted)
        let key = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        try await left.save(key)
        try await right.save(key)
        let topic = try Topic("test","github")
        try Bridge.prepare()
        let dir = Bridge.folder
        let storeA = dir.appendingPathComponent("githubA.sqlite")
        let storeB = dir.appendingPathComponent("githubB.sqlite")
        try HistoryStore(url:storeA).saveJob(owner,in:topic.scope(key:key))
        try HistoryStore(url:storeB).saveJob(submitted,in:topic.scope(key:key))
        var a = Peer(store:left,historyURL:storeA)
        let b = Peer(store:right,historyURL:storeB)
        defer { a.stop(); b.stop() }
        func connect() async throws {
            a.testing = true
            b.testing = true
            try await a.hostTrusted("127.0.0.1")
            try await wait("PR listener") { !a.trustedAddress.isEmpty }
            try await b.joinTrusted(a.trustedAddress)
            try await wait("PR online") { a.online && b.online }
            if a.topic == nil { try a.bind(topic); try b.bind(topic) }
            try await wait("PR bound") { a.lifecycleBinding != nil && b.lifecycleBinding != nil }
            guard a.jobs.first?.id == id, b.jobs.first?.id == id else { throw Problem("原单未恢复") }
        }
        func request() throws -> GitHubPR {
            try GitHubPR(job:a.jobs[0],binding:a.lifecycleBinding!,fork:args[4],author:args[5],base:args[6])
        }
        func response(_ changes: [String:Any] = [:]) throws -> Data {
            let fields: [String:Any] = [
                "number":number,"user":["login":args[5]],"state":"open","draft":false,"body":"Task \(id.uuidString.lowercased())",
                "head":["repo":["full_name":args[4],"fork":true],"ref":"patch","sha":head],
                "base":["repo":["full_name":repo,"fork":false],"ref":args[6],"sha":base]
            ]
            return try JSONSerialization.data(withJSONObject:fields.merging(changes) { _,new in new })
        }
        let data = try response()
        let checks = Data("""
        {"total_count":1,"check_runs":[{"id":7,"name":"macOS","head_sha":"\(head)","status":"completed","conclusion":"success"}]}
        """.utf8)
        let statuses = Data("""
        {"total_count":0,"sha":"\(head)","state":"pending","statuses":[]}
        """.utf8)
        let offline: GitHubPR.Reader = { _,resource in
            switch resource {
            case .metadata: data
            case .checks(1): checks
            case .statuses(1): statuses
            default: preconditionFailure("unexpected page")
            }
        }
        let read: GitHubPR.Reader = { order,resource in
            if live != nil { return try await GitHubPR.read(order,resource) }
            if let replay, resource == .checks(1) { return replay.recovered }
            return try await offline(order,resource)
        }
        let failedRead: GitHubPR.Reader = { order,resource in
            if let replay, resource == .checks(1) { return replay.failed }
            return try await read(order,resource)
        }
        try await connect()
        do {
            _ = try await a.checkPR(request(),read:read)
            throw Problem("未拒绝模拟旧提交")
        } catch let failure as Problem where failure.localizedDescription.contains("当前提交") {}
        precondition(a.jobs[0] == owner && a.pendingSync.isEmpty)
        print("PR check: stale report rejected")
        let review = DevPRReview(reviewId:UUID(),reviewedSHA:old,text:"测试回传当前提交")
        try a.reviewPR(.request(review),job:owner,binding:a.lifecycleBinding!)
        try await wait("review delivered") { b.jobs[0].pendingPRReview == review && a.pendingSync.isEmpty }
        precondition((try? request()) == nil)
        let fix = DevPRReply(reviewId:review.reviewId,text:"仅测试核对流程",delivery:.init(headSHA:head,tests:"隔离测试，不代表 CI"))
        try b.reviewPR(.respond(fix,reviewedSHA:old),job:b.jobs[0],binding:b.lifecycleBinding!)
        try await wait("fix delivered") { a.jobs[0].headSHA == head && b.pendingSync.isEmpty }
        let before = try await a.checkPR(request(),read:failedRead)
        let saved = a.jobs[0]
        precondition(saved.accepted == nil && saved.originalDelivery?.headSHA == old)
        a.stop()
        try await wait("PR disconnected") { !b.online }
        a = Peer(store:left,historyURL:storeA)
        try await connect()
        precondition(a.jobs[0] == saved)
        let forbidden: GitHubPR.Reader = { _,_ in preconditionFailure("invalid results must not access GitHub") }
        do { try await a.acceptPR(before,read:forbidden); preconditionFailure("expired binding") } catch {}
        if live == nil && replay == nil {
            let checked = try await a.checkPR(request(),read:read)
            precondition(checked.ci.state == .passed)
            for (run,conclusion) in [(8,"success"),(7,"failure"),(7,"cancelled"),(7,"unknown")] {
                let replacement = Data("""
                {"total_count":1,"check_runs":[{"id":\(run),"name":"macOS","head_sha":"\(head)","status":"completed","conclusion":"\(conclusion)"}]}
                """.utf8)
                let changed: GitHubPR.Reader = { order,resource in
                    if resource == .checks(1) { return replacement }
                    return try await offline(order,resource)
                }
                do { try await a.acceptPR(checked,read:changed); preconditionFailure("changed CI") }
                catch let change as GitHubPR.CIChanged {
                    var review = GitHubPR.Review()
                    review.replace(with:checked)
                    review.reviewed = true
                    review.replace(with:change.latest)
                    precondition(!review.reviewed && !review.changes.isEmpty && review.checked?.ci != checked.ci)
                }
                if conclusion != "success" {
                    let blocked = try await a.checkPR(request(),read:changed)
                    do { try await a.acceptPR(blocked,read:forbidden); preconditionFailure("bad CI") } catch {}
                }
                precondition(a.jobs[0] == saved && a.pendingSync.isEmpty)
            }
            let waiting: GitHubPR.Reader = { order,resource in
                if resource == .statuses(1) {
                    return Data("""
                    {"total_count":1,"sha":"\(head)","state":"pending","statuses":[{"id":44,"context":"tests","state":"pending"}]}
                    """.utf8)
                }
                return try await offline(order,resource)
            }
            let pending = try await a.checkPR(request(),read:waiting)
            precondition(pending.ci.state == .pending)
            do { try await a.acceptPR(pending,read:forbidden); preconditionFailure("CI pending") } catch {}
            do {
                try await a.acceptPR(checked,read:{ order,resource in
                    if resource == .statuses(1) { throw Problem("no status access") }
                    return try await offline(order,resource)
                })
                preconditionFailure("missing status permission")
            } catch {}
            precondition(a.jobs[0] == saved && a.pendingSync.isEmpty)
            print("PR CI: rerun, failure, cancellation, pending, unknown and API error rejected")
            let invalid: [[String:Any]] = [
                ["number":8],["draft":true],["state":"closed"],["user":["login":"other"]],
                ["body":"\(id.uuidString)0"],["body":NSNull()],["head":["repo":NSNull(),"ref":"fix","sha":head]],
                ["head":["repo":["full_name":args[4],"fork":false],"ref":"fix","sha":head]],
                ["head":["repo":["full_name":"other/project","fork":true],"ref":"fix","sha":head]],
                ["head":["repo":["full_name":args[4],"fork":true],"ref":"fix","sha":old]],
                ["base":["repo":["full_name":"other/project","fork":false],"ref":"main","sha":base]],
                ["base":["repo":["full_name":repo,"fork":false],"ref":"other","sha":base]],
                ["base":["repo":["full_name":repo,"fork":false],"ref":"main","sha":old]]
            ]
            for change in invalid {
                let rejected = try response(change)
                do {
                    try await a.acceptPR(checked,read:{ order,resource in
                        if resource == .metadata { return rejected }
                        return try await offline(order,resource)
                    })
                    preconditionFailure("invalid PR accepted")
                } catch {}
                precondition(a.jobs[0] == saved && a.pendingSync.isEmpty)
            }
            do { try await a.acceptPR(checked,read:{ _,_ in throw Problem("network") }); preconditionFailure("offline") } catch {}
            do { try await a.acceptPR(checked,read:{ _,_ in Data() }); preconditionFailure("empty response") } catch {}
            let ownerPeer = a
            let cancelled = Task {
                try await ownerPeer.acceptPR(checked,read:{ order,resource in
                    if resource != .metadata { return try await offline(order,resource) }
                    withUnsafeCurrentTask { $0?.cancel() }
                    return data
                })
            }
            do { try await cancelled.value; preconditionFailure("cancelled") } catch is CancellationError {}
            precondition(a.jobs[0] == saved && a.pendingSync.isEmpty)
            do {
                try await a.acceptPR(checked,read:{ order,resource in
                    if resource != .metadata { return try await offline(order,resource) }
                    try await ownerPeer.bind(nil)
                    return data
                })
                preconditionFailure("late verification result applied to another binding")
            } catch {}
            try await wait("PR unbound") { b.lifecycleBinding == nil }
            try a.bind(topic)
            try await wait("PR rebound") { a.lifecycleBinding != nil && b.lifecycleBinding != nil }
            precondition(a.jobs[0] == saved && a.pendingSync.isEmpty)
            print("PR check: metadata, base and head changes, transport failure, cancellation and rebind passed")
        }
        var reviewState = GitHubPR.Review()
        if replay != nil {
            let failure = try await a.checkPR(request(),read:failedRead)
            guard failure.ci.state == .failed, failure.ci == before.ci else { throw Problem("失败状态没有恢复") }
            reviewState.replace(with:failure)
            do {
                try await a.acceptPR(failure,read:forbidden)
                throw Problem("未拦截失败的 CI")
            } catch let issue as Problem where issue.localizedDescription.contains("请先处理 CI") {}
            guard a.jobs[0] == saved, a.pendingSync.isEmpty, b.jobs[0].accepted == nil else {
                throw Problem("失败检查触发了验收写入")
            }
        }
        let checked = try await a.checkPR(request(),read:read)
        reviewState.replace(with:checked)
        if replay != nil {
            guard checked.ci.state == .passed, !reviewState.reviewed, reviewState.changes.count == 1,
                  let change = reviewState.changes.first, change.kind == .rerun,
                  change.previous?.state == .failed, change.item.state == .passed,
                  a.jobs[0].accepted == nil else { throw Problem("未匹配同一作业的重跑，或重跑后发生自动验收") }
            print("PR CI recovery · \(change.label) · 失败时拒绝，成功后仍待确认")
        }
        print("PR CI · \(head.prefix(12)) · \(checked.ci.summary)")
        try await a.acceptPR(checked,read:read)
        try await wait("acceptance delivered") { b.jobs[0].accepted == true && a.pendingSync.isEmpty }
        try a.confirmLifecycle(.close,job:a.jobs[0],binding:a.lifecycleBinding!)
        try await wait("closure delivered") { b.jobs[0].closed == true && a.pendingSync.isEmpty }
        precondition(a.jobs[0].headSHA == head && b.jobs[0].prReplies == [fix] && b.jobs[0].originalDelivery?.headSHA == old)
        let source = replay != nil ? "CI replay" : live == nil ? "fixture" : "GitHub GET"
        print("PASS \(source) · \(repo)#\(number) · \(head.prefix(12)) · 修复、重启、重新核对、验收与关闭（本机隔离单）")
    }
}
