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
        let forbidden: GitHubPR.Reader = { _,_ in preconditionFailure("invalid results must not access GitHub") }
        func assertBlocked(_ result: GitHubPR.Checked) async throws {
            let prior = a.jobs[0]
            do {
                try await a.acceptPR(result,read:forbidden)
                throw Problem("未拦截未通过的 CI")
            } catch let issue as Problem where issue.localizedDescription.contains("请先处理 CI") {}
            guard a.jobs[0] == prior, prior.accepted == nil, b.jobs[0].accepted == nil,
                  a.pendingSync.isEmpty, b.pendingSync.isEmpty else { throw Problem("CI 拦截后发生了写入") }
        }
        func checkRunning(_ pages: [Data]) async throws {
            for page in pages {
                let current = try await a.checkPR(request(),read:{ order,resource in
                    if resource == .checks(1) { return page }
                    return try await offline(order,resource)
                })
                guard current.ci.items.contains(where:{ $0.state == .pending }) else { throw Problem("缺少进行中作业") }
                try await assertBlocked(current)
                print("PR CI 本机时间推演 · \(current.ci.summary) · 已拦截")
            }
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
        if let replay { try await checkRunning(replay.initialFrames) }
        let before = try await a.checkPR(request(),read:failedRead)
        if replay != nil { try await assertBlocked(before) }
        let saved = a.jobs[0]
        precondition(saved.accepted == nil && saved.originalDelivery?.headSHA == old)
        a.stop()
        try await wait("PR disconnected") { !b.online }
        a = Peer(store:left,historyURL:storeA)
        try await connect()
        precondition(a.jobs[0] == saved)
        do { try await a.acceptPR(before,read:forbidden); preconditionFailure("expired binding") } catch {}
        if live == nil && replay == nil {
            let checked = try await a.checkPR(request(),read:read)
            precondition(checked.ci.state == .passed)
            let task = id.uuidString
            let validBodies = [task, "Task\n\(task.lowercased())\n", "任务：(\(task))。",
                               "ticket-\(task)-old\nTask `\(task)`"]
            for body in validBodies {
                let metadata = try response(["body":body])
                let matched = try await a.checkPR(request(),read:{ order,resource in
                    if resource == .metadata { return metadata }
                    return try await offline(order,resource)
                })
                precondition(matched.request == checked.request && matched.ci == checked.ci)
            }
            let embedded = ["ticket-\(task)-obsolete", "\(task)_old", "branch_\(task)",
                            "Z\(task)", "\(task)g", "0\(task)", "\(task)0", "\(task)-fix"]
            for body in embedded {
                let metadata = try response(["body":body])
                do {
                    _ = try await a.checkPR(request(),read:{ _,resource in
                        precondition(resource == .metadata, "embedded task queried CI")
                        return metadata
                    })
                    preconditionFailure("embedded task matched")
                } catch let error as Problem where error.localizedDescription.contains("UUID") {}
                do {
                    try await a.acceptPR(checked,read:{ order,resource in
                        if resource == .metadata { return metadata }
                        return try await offline(order,resource)
                    })
                    preconditionFailure("embedded task accepted")
                } catch let error as Problem where error.localizedDescription.contains("UUID") {}
                precondition(a.jobs[0] == saved && b.jobs[0].accepted == nil && a.pendingSync.isEmpty && b.pendingSync.isEmpty)
            }
            print("PASS GitHub task UUID · \(validBodies.count) standalone, \(embedded.count) embedded blocked before CI and at confirmation")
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
                    review.replace(with:change.latest,source:.confirmation)
                    precondition(review.history.entries.last?.source == .confirmation)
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
            // The same number of successes does not authorize a different set
            // of checks. Change a check and a commit status in the final read.
            func batch(_ id: Int, check: String, status: String) -> GitHubPR.Reader {
                let runs = Data("""
                {"total_count":2,"check_runs":[
                  {"id":1,"name":"unit","head_sha":"\(head)","status":"completed","conclusion":"success"},
                  {"id":\(id),"name":"integration","head_sha":"\(head)","status":"completed","conclusion":"\(check)",
                   "app_id":7,"details_url":"https://github.com/org/project/actions/runs/33/job/\(id)"}]}
                """.utf8)
                let contexts = Data("""
                {"total_count":1,"sha":"\(head)","state":"\(status)","statuses":[{"id":\(id),"context":"lint","state":"\(status)"}]}
                """.utf8)
                return { _,resource in
                    switch resource {
                    case .metadata: data
                    case .checks(1): runs
                    case .statuses(1): contexts
                    default: preconditionFailure("unexpected batch page")
                    }
                }
            }
            let prior = try await a.checkPR(request(),read:batch(10,check:"success",status:"success"))
            for (result,status,state) in [("success","success",GitHubCI.State.passed),
                                          ("failure","pending",.failed),("success","pending",.pending)] {
                let latest = batch(11,check:result,status:status)
                var review = GitHubPR.Review()
                review.replace(with:prior)
                review.reviewed = true
                do { try await a.acceptPR(prior,read:latest); preconditionFailure("batch change accepted") }
                catch let change as GitHubPR.CIChanged {
                    review.replace(with:change.latest,source:.confirmation)
                    precondition(!review.reviewed && change.latest.ci.state == state && review.changes.count == 2)
                    precondition(review.changes.contains { $0.kind == .rerun && $0.item.id == "check-11" })
                    precondition(review.changes.contains { $0.kind == .updated && $0.item.id == "status-11" })
                    if state == .passed { precondition(change.latest.ci.summary == prior.ci.summary) }
                    else { try await assertBlocked(change.latest) }
                }
                precondition(a.jobs[0] == saved && b.jobs[0].accepted == nil && a.pendingSync.isEmpty && b.pendingSync.isEmpty)
            }
            print("PR CI batch: simultaneous checks and statuses, unchanged counts and partial recovery rejected")
            var follow = GitHubPR.Review()
            follow.replace(with:pending)
            precondition(follow.canFollow && follow.remaining == 0)
            follow.follow(true)
            for left in (0..<GitHubPR.Review.refreshLimit).reversed() {
                follow.replace(with:pending,source:.scheduled)
                precondition(follow.remaining == left && !follow.reviewed)
            }
            follow.follow(true)
            follow.follow(false)
            precondition(follow.remaining == 0)
            follow.follow(true)
            let failed = try await a.checkPR(request(),read:batch(12,check:"failure",status:"pending"))
            follow.replace(with:failed)
            precondition(follow.remaining == GitHubPR.Review.refreshLimit - 1 && follow.canFollow)
            follow.replace(with:prior)
            follow.follow(true)
            precondition(follow.remaining == 0 && !follow.canFollow && !follow.reviewed)
            follow.replace(with:pending)
            follow.follow(true)
            follow.replace(with:.init(request:pending.request,baseSHA:old,ci:pending.ci))
            precondition(follow.remaining == 0 && follow.changes.isEmpty && follow.history.entries.count == 1)
            follow.follow(true)
            follow.replace(with:.init(request:before.request,baseSHA:old,ci:pending.ci))
            precondition(follow.remaining == 0 && follow.changes.isEmpty && follow.history.entries.count == 1)
            precondition(a.jobs[0] == saved && b.jobs[0].accepted == nil && a.pendingSync.isEmpty)
            print("PR CI follow: opt-in, limit, stop, recovery, base and binding changes passed")
            let invalid: [[String:Any]] = [
                ["number":8],["draft":true],["state":"closed"],["user":["login":"other"]],
                ["body":NSNull()],["head":["repo":NSNull(),"ref":"fix","sha":head]],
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
        if let replay {
            let failure = try await a.checkPR(request(),read:failedRead)
            guard failure.ci.items.count == replay.count, failure.ci.items.allSatisfy({ $0.state == .failed }),
                  failure.ci == before.ci else { throw Problem("失败状态没有恢复") }
            reviewState.replace(with:failure)
            try await assertBlocked(failure)
            print("PR CI 历史记录 · \(failure.ci.summary) · 重启前后均拦截")
            try await checkRunning(replay.retryFrames)
        }
        let checked = try await a.checkPR(request(),read:read)
        reviewState.replace(with:checked)
        if let replay {
            guard checked.ci.state == .passed, !reviewState.reviewed, reviewState.changes.count == replay.count,
                  reviewState.history.entries.last?.alreadyFinished == replay.count,
                  reviewState.changes.allSatisfy({ $0.kind == .rerun && $0.previous?.state == .failed && $0.item.state == .passed }),
                  a.jobs[0] == saved, b.jobs[0].accepted == nil, a.pendingSync.isEmpty else {
                throw Problem("未匹配同一作业的重跑，或重跑后发生自动验收")
            }
            print("PR CI recovery · \(replay.count) 项重跑 · failure → success · 成功后仍待确认")
        }
        print("PR CI · \(head.prefix(12)) · \(checked.ci.summary)")
        try await checkPRReconnect(a,b,topic:topic,checked:checked,read:read,fixtures:live == nil && replay == nil)
        try a.confirmLifecycle(.close,job:a.jobs[0],binding:a.lifecycleBinding!)
        try await wait("closure delivered") { b.jobs[0].closed == true && a.pendingSync.isEmpty }
        precondition(a.jobs[0].headSHA == head && b.jobs[0].prReplies == [fix] && b.jobs[0].originalDelivery?.headSHA == old)
        try await checkDeliveryReplay(a,b)
        let source = replay != nil ? "CI replay" : live == nil ? "fixture" : "GitHub GET"
        print("PASS \(source) · \(repo)#\(number) · \(head.prefix(12)) · 修复、重启、重新核对、验收与关闭（本机隔离单）")
    }

    private static func checkPRReconnect(_ a: Peer, _ b: Peer, topic: Topic, checked: GitHubPR.Checked,
                                         read: @escaping GitHubPR.Reader, fixtures: Bool) async throws {
        let original = checked.request
        let job = original.job
        guard checked.ci.state.allowsReview else { throw Problem("请先处理 CI 状态并重新核对。") }
        let forbidden: GitHubPR.Reader = { _,_ in preconditionFailure("stale read resumed") }
        func reconnect() async throws {
            try await wait("disconnected PR peers") { !b.online && b.trustedMode }
            precondition(a.prRecheck == nil && b.prRecheck == nil)
            try await wait("PR automatic reconnect",seconds:10) {
                a.tick(); b.tick()
                return a.online && b.online && a.topic == topic && b.topic == topic &&
                    a.lifecycleBinding != nil && b.lifecycleBinding != nil &&
                    a.pendingSync.isEmpty && b.pendingSync.isEmpty
            }
            precondition(b.prRecheck == nil)
        }
        let first = UUID()
        a.openPRWindow(first,job:job,binding:original.binding)
        // Let the last GitHub response arrive after the trusted connection drops.
        do {
            try await a.acceptPR(checked,read:{ request,resource in
                let response = try await read(request,resource)
                if resource == .metadata { await a.connectionLost("PR final read") }
                return response
            })
            preconditionFailure("stale confirmation accepted")
        } catch let error as Problem where error.localizedDescription.contains("连接、主题或原单") {}
        a.closePRWindow(first)
        try await reconnect()
        guard let reminder = a.prRecheck, reminder.job == job, reminder.topic == topic,
              reminder.binding != original.binding, a.jobs == [job], b.jobs[0].accepted == nil else {
            throw Problem("连接恢复后未找到原单或出现提前验收")
        }
        do { try await a.acceptPR(checked,read:forbidden); preconditionFailure("old check after reconnect") } catch {}
        do { try a.confirmLifecycle(.accept,job:job,binding:original.binding); preconditionFailure("stale manual acceptance") } catch {}
        func request() throws -> GitHubPR {
            try GitHubPR(job:job,binding:a.lifecycleBinding!,fork:original.fork,author:original.author,base:original.base)
        }
        if fixtures {
            a.dismissPRRecheck(reminder)
            precondition(a.prRecheck == nil && a.jobs == [job])
            let second = UUID()
            a.openPRWindow(second,job:job,binding:reminder.binding)
            a.closePRWindow(first) // A late dismissal cannot close the new window.
            do {
                _ = try await a.checkPR(request(),read:{ request,resource in
                    precondition(resource == .metadata,"CI must not start after losing the binding")
                    let response = try await read(request,resource)
                    await a.connectionLost("PR initial read")
                    return response
                })
                preconditionFailure("disconnected initial read")
            } catch let error as Problem where error.localizedDescription.contains("连接、主题或原单") {
                guard !error.localizedDescription.contains("读取失败") else { throw error }
                print("PASS CI binding preflight · stale connection rejected before requesting CI")
            }
            try await reconnect()
            a.dismissPRRecheck(reminder)
            precondition(a.prRecheck?.job == job && a.prRecheck?.binding != reminder.binding)
            try a.bind(nil)
            try await wait("clear reminder on unbind") { b.lifecycleBinding == nil }
            try a.bind(topic)
            try await wait("restore original topic") { a.lifecycleBinding != nil && b.lifecycleBinding != nil }
            precondition(a.prRecheck == nil)
            a.openPRWindow(second,job:job,binding:a.lifecycleBinding!)
            a.closePRWindow(second)
            a.connectionLost("after closing the window")
            try await reconnect()
            precondition(a.prRecheck == nil && a.jobs == [job] && b.jobs[0].accepted == nil)
            print("PR interruption: stale window, dismissal, early disconnect and unbind passed")
        }
        let current = try request()
        a.openPRWindow(UUID(),job:job,binding:current.binding)
        precondition(a.prRecheck == nil)
        let fresh = try await a.checkPR(current,read:read)
        var review = GitHubPR.Review()
        review.replace(with:checked)
        review.reviewed = true
        review.replace(with:fresh)
        guard !review.reviewed, review.history.entries.count == 1, review.changes.isEmpty,
              fresh.baseSHA == checked.baseSHA, fresh.ci == checked.ci,
              a.jobs == [job], b.jobs[0].accepted == nil else { throw Problem("请重新审查重连后的 PR 与 CI") }
        // A separate confirmation has been saved. Drop before the ACK and
        // require durable delivery, without offering another acceptance.
        try await a.acceptPR(fresh,read:read)
        let accepted = a.jobs[0]
        precondition(accepted.accepted == true && a.pendingSync[job.id] != nil)
        a.connectionLost("PR acceptance before ACK")
        try await reconnect()
        precondition(a.jobs == [accepted] && b.jobs[0].accepted == true && a.prRecheck == nil)
        do { try await a.acceptPR(fresh,read:forbidden); preconditionFailure("duplicate acceptance") } catch {}
        print("PR reconnect: interrupted confirmation rejected, fresh review, acceptance before ACK and resync passed")
    }
}
