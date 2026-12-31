import CryptoKit
import Foundation
import SQLite3

extension InviteLoopback {
    static func checkReviewRestore() async throws {
        try Bridge.prepare()
        try checkVariationSelector()
        for member in 1...4 {
            try await restoreDelivery(codeup:false,member:member)
            try await restoreDelivery(codeup:true,member:member)
        }
    }

    private static func checkVariationSelector() throws {
        let dir = Bridge.folder.appendingPathComponent("variation-selector")
        try Bridge.prepare(directory:dir)
        let source = dir.appendingPathComponent("source.sqlite")
        let scope = "variation-test"
        let order = try DevJob(request:["repository":"fixture/mobile","text":"display"])
        let sha = String(repeating:"a",count:40)
        let delivered = try order.received().changing("approve").changing("dev_claim",["repository":order.repository])
            .changing("dev_report",["prURL":"https://github.com/fixture/mobile/pull/1","headSHA":sha,"tests":"ok"])
        let text = "核对葛\u{E0101}的显示"
        let review = DevPRReview(reviewId:UUID(),reviewedSHA:sha,text:text)
        let job = try order.mirroring(delivered,supportsLifecycle:true).requestingReview(review)
        try HistoryStore(url:source).saveJob(job,in:scope)
        func check(_ url: URL) throws {
            let rows = try HistoryStore(url:url).jobs(in:scope)
            guard rows == [job], let saved = rows.first?.pendingPRReview,
                  saved.text.utf8.elementsEqual(text.utf8) else { throw Problem("评审异体字选择符或原单变化") }
        }
        try check(source)
        func roundTrip(_ name: String, script: String) throws {
            let copy = dir.appendingPathComponent(name)
            let output = dir.appendingPathComponent(name + "-restored")
            try runSnapshot("create",source,copy,script:script)
            try runSnapshot("verify",copy)
            try runSnapshot("restore",copy,output)
            try check(output.appendingPathComponent("events.sqlite"))
            print("PASS U+E0101 · \(name) · UTF-8 preserved")
        }
        if let legacy = ProcessInfo.processInfo.environment["TEAM_SNAPSHOT_71"] {
            let data = try Data(contentsOf:URL(fileURLWithPath:legacy))
            let digest = SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
            guard digest == "381540f8903263e5f25eb64d0361465eed414c92c3aed4c92034b153ca4de187"
            else { throw Problem("请使用构建 71 的原始备份脚本") }
            let script = dir.appendingPathComponent("snapshot71.py")
            try data.write(to:script,options:.withoutOverwriting)
            try roundTrip("build-71",script:script.path)
        }
        try roundTrip("current",script:"history_snapshot.py")
    }

    // All job and review writes use the normal peer APIs. The snapshots
    // represent opposite sides of one missing acknowledgement.
    private static func restoreDelivery(codeup: Bool, member: Int) async throws {
        let provider = codeup ? "Codeup" : "GitHub"
        let repo = codeup ? "codeup:demo/product/mobile" : "fixture/mobile"
        let url = codeup ? "https://codeup.aliyun.com/demo/product/mobile/change/12" : "https://github.com/fixture/mobile/pull/12"
        let topic = try Topic("recovery",provider)
        let plan = try DevPlan(title:"review recovery",topic:topic)
        let dir = Bridge.folder.appendingPathComponent("review-restore-" + provider + String(member))
        let ownerURL = dir.appendingPathComponent("owner.sqlite")
        let workerURL = dir.appendingPathComponent("worker.sqlite")
        let issued = dir.appendingPathComponent("issued")
        let unconfirmed = dir.appendingPathComponent("unconfirmed")
        let key = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        let scope = topic.scope(key:key)
        var owner = Peer(member:member,store:TestKeyStore(key:key),historyURL:ownerURL)
        var worker = Peer(store:TestKeyStore(key:key),historyURL:workerURL)
        defer { owner.stop(); worker.stop() }

        func waitFor(_ label: String, _ ready: () -> Bool) async throws {
            try await wait(provider + " " + label,seconds:8) {
                owner.tick(); worker.tick()
                return ready()
            }
        }
        func settle() async throws {
            try await waitFor("receipts") { owner.pendingSync.isEmpty && worker.pendingSync.isEmpty }
            guard owner.syncConflicts.isEmpty, worker.syncConflicts.isEmpty,
                  !owner.busy, !worker.busy, owner.waking == nil, worker.waking == nil else {
                throw Problem("补发后仍有冲突或启动了项目")
            }
        }
        func connect(bind: Bool = false) async throws {
            owner.testing = true
            worker.testing = true
            try await owner.hostTrusted("127.0.0.1")
            try await wait("review listener") { !owner.trustedAddress.isEmpty }
            try await worker.joinTrusted(owner.trustedAddress)
            try await waitFor("online") { owner.online && worker.online }
            if bind {
                guard owner.topic == nil, worker.topic == nil else { throw Problem("新设备继承原主题") }
                try owner.bind(topic)
                try worker.bind(topic)
            }
            try await waitFor("binding") { owner.planTarget != nil && worker.planTarget != nil }
            guard owner.topic == topic, worker.topic == topic, owner.intake.isEmpty, worker.intake.isEmpty
            else { throw Problem("重连后主题或接单权限错误") }
        }
        func restart(_ left: URL, _ right: URL, replacement: Bool = false) async throws {
            owner.stop()
            worker.stop()
            let secret = replacement ? SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) } : key
            owner = Peer(member:member,store:TestKeyStore(key:secret),historyURL:left)
            worker = Peer(store:TestKeyStore(key:secret),historyURL:right)
            try await connect(bind:replacement)
        }
        func progress() throws -> DevPlan.Progress {
            .init(children:try owner.historyStore().children(of:plan),conflicts:owner.syncConflicts)
        }
        func call(_ node: Peer, _ action: String, _ fields: [String:String]) async throws {
            let text = String(decoding:try JSONEncoder().encode(fields),as:UTF8.self)
            let packet = Packet(id:UUID(),kind:action,text:text,topic:topic)
            let ok = await withCheckedContinuation { c in node.submit(packet) { ok,_ in c.resume(returning:ok) } }
            guard ok else { throw Problem("修复交付核对失败 · " + action) }
        }
        func review(_ node: Peer, _ action: Peer.PRAction) throws -> DevJob {
            guard let job = node.jobs.first, let binding = node.lifecycleBinding else { throw Problem("评审原单丢失") }
            return try node.reviewPR(action,job:job,binding:binding)
        }

        try await connect(bind:true)
        guard let target = owner.planTarget else { throw Problem("原成员未绑定") }
        try owner.historyStore().createPlan(plan)
        worker.setIntake(.development,enabled:true,version:worker.intakeVersion)
        var sent = false
        try owner.assign(to:target,plan:plan,repository:repo,text:"review fixture") { ok,_ in sent = ok }
        try await waitFor("assignment") { sent && worker.jobs.count == 1 }
        let id = worker.jobs[0].id
        let original = DevPRDelivery(headSHA:String(repeating:"a",count:40),tests:"original\n" + String(repeating:"a",count:5991))
        let fix = DevPRDelivery(headSHA:String(repeating:"b",count:40),tests:"first retest")
        let latest = DevPRDelivery(headSHA:String(repeating:"c",count:40),tests:"second retest")
        try worker.decide(worker.jobs[0],approve:true)
        try await call(worker,"dev_claim",["taskId":id.uuidString,"repository":repo])
        try await call(worker,"dev_report",["taskId":id.uuidString,"prURL":url,"headSHA":original.headSHA,"tests":original.tests])
        try await settle()
        let first = DevPRReview(reviewId:UUID(),reviewedSHA:original.headSHA,text:String(repeating:"测",count:200))
        let response = DevPRReply(reviewId:first.reviewId,text:"checked reconnect",delivery:fix)
        let preReview = dir.appendingPathComponent("pre-review")
        try runSnapshot("create",workerURL,preReview)
        let request = try review(owner,.request(first))
        try await settle()
        guard request.pendingPRReview == first, !request.permits(.accept), try progress().accepted == 0
        else { throw Problem("未回应的评审被计为验收") }
        try runSnapshot("create",ownerURL,issued)

        guard let beforeRestart = owner.savedResend(for:request,topic:topic) else { throw Problem("原评审缺少补发入口") }
        if member == 1 {
            for (index,field) in ["'$.tests','\u{200B}'","'$.prReviews[0].text','a\u{13439}b'"].enumerated() {
                let bad = try restore(issued,"invalid-\(index)")
                var handle: OpaquePointer?
                guard sqlite3_open(bad.path,&handle) == SQLITE_OK else { throw Problem("打开临时库失败") }
                let rc = sqlite3_exec(handle,"UPDATE development SET j=json_set(j,\(field))",nil,nil,nil)
                sqlite3_close(handle)
                guard rc == SQLITE_OK else { throw Problem("写入异常字符失败") }
                let db = try HistoryStore(url:bad)
                guard (try? db.jobs(in:scope)) == nil else { throw Problem("Swift 放行异常评审") }
                let tool = Process(), pipe = Pipe()
                tool.executableURL = URL(fileURLWithPath:"/usr/bin/env")
                tool.arguments = ["python3","-B","history_snapshot.py","create",bad.path,dir.appendingPathComponent("bad-copy-\(index)").path]
                tool.standardError = pipe
                try tool.run()
                tool.waitUntilExit()
                let error = String(decoding:pipe.fileHandleForReading.readDataToEndOfFile(),as:UTF8.self)
                guard tool.terminationStatus != 0, error.contains("评审") else { throw Problem("Python 与 Swift 的评审校验不同") }
            }
        }
        let rollbackWorker = try restore(preReview,"worker-rollback")
        try await restart(ownerURL,rollbackWorker)
        try await call(owner,"dev_status",["taskId":id.uuidString])
        guard worker.jobs.first?.pendingPRReview == nil, owner.pendingSync.isEmpty,
              (try? owner.confirmResend(beforeRestart)) == nil,
              let saved = owner.savedResend(for:request,topic:topic), saved.title == "补发原评审",
              saved.target.member == member, saved.job.pendingPRReview == first
        else { throw Problem("成员补发入口或重绑检查失败") }
        let db = try owner.historyStore()
        try db.recordInboundConflict(id,in:scope)
        guard (try? owner.confirmResend(saved)) == nil, try db.pendingJobs(in:scope).isEmpty
        else { throw Problem("冲突时允许补发") }
        try db.reconcileInbound(request,replacing:request,in:scope)
        try owner.confirmResend(saved)
        guard let replay = owner.pendingSync[id], owner.inbox.first?.sync == .pending,
              owner.savedResend(for:request,topic:topic) == nil, (try? owner.confirmResend(saved)) == nil,
              try db.pendingJobs(in:scope) == [id:replay]
        else { throw Problem("单端回退后未持久补发原评审") }
        try await settle()
        if member == 1 {
            let fields = ["taskId":id.uuidString,"reviewId":first.reviewId.uuidString,"reviewedSHA":first.reviewedSHA,
                          "text":first.text,"projectId":topic.projectId,"conversationId":topic.conversationId]
            let retry = Task.detached { try Bridge.call("dev_request_changes",fields) }
            try await wait("main MCP replay") {
                Bridge.drain(owner)
                return owner.pendingSync[id] != nil
            }
            let receipt = try await retry.value
            guard receipt.kind == "ok", receipt.text.contains("\"syncPending\":true") else { throw Problem("主连接补发回执异常") }
        } else {
            try owner.confirmResend(saved)
        }
        try await settle()
        guard worker.jobs.first?.prReviews == [first], owner.jobs == [request]
        else { throw Problem("重复补发丢失或新增评审轮次") }

        // Capture the queued revision without yielding the main actor to its ACK.
        let action = Peer.PRAction.respond(response,reviewedSHA:first.reviewedSHA)
        let result = try review(worker,action)
        guard let revision = worker.pendingSync[id], try review(worker,action) == result,
              worker.pendingSync == [id:revision], result.originalDelivery == original,
              result.prReviews == [first], result.prReplies == [response], result.prURL == url,
              result.headSHA == fix.headSHA, result.tests == fix.tests else { throw Problem("修复回执前记录错误") }
        try runSnapshot("create",rollbackWorker,unconfirmed)
        try await settle()
        let mirrored = try request.mirroring(result.executionOnly,supportsLifecycle:true,supportsPRReview:true,supportsCodeup:codeup)
        guard owner.jobs == [mirrored], (try? owner.confirmResend(saved)) == nil else { throw Problem("首次修复未送达") }

        func restore(_ from: URL, _ name: String) throws -> URL {
            let folder = dir.appendingPathComponent(name)
            try runSnapshot("restore",from,folder)
            return folder.appendingPathComponent("events.sqlite")
        }
        func pendingCopy(_ name: String) throws -> URL {
            let path = try restore(unconfirmed,name)
            let db = try HistoryStore(url:path)
            guard try db.jobs(in:scope) == [result], try db.pendingJobs(in:scope) == [id:revision]
            else { throw Problem("还原改变了修复记录或回执版本") }
            return path
        }
        let restoredOwner = try restore(issued,"before-delivery")
        let restoredWorker = try pendingCopy("first")
        guard try HistoryStore(url:restoredOwner).jobs(in:scope) == [request] else { throw Problem("评审副本不符") }
        try await restart(restoredOwner,restoredWorker,replacement:true)
        guard let other = owner.planTarget, other.scope != scope, owner.jobs.isEmpty, worker.jobs.isEmpty,
              worker.pendingSync.isEmpty, try worker.historyStore().pendingJobs(in:scope) == [id:revision],
              (try? owner.confirmLifecycle(.accept,job:mirrored,binding:other.binding)) == nil,
              try progress().accepted == 0 else { throw Problem("同名主题的新设备取得原修复或验收权限") }

        // First restore to an owner that never saw the reply. Repeat to
        // the same owner after receipt, using a fresh copy of the same backup.
        let duplicate = try pendingCopy("duplicate")
        for (index,path) in [restoredWorker,duplicate].enumerated() {
            try await restart(restoredOwner,path)
            try await settle()
            guard owner.jobs == [mirrored], worker.jobs == [result],
                  try owner.historyStore().jobs(in:scope) == [mirrored], try worker.historyStore().jobs(in:scope) == [result],
                  try worker.historyStore().pendingJobs(in:scope).isEmpty,
                  try progress().accepted == 0, try progress().awaitingReview == 1,
                  !mirrored.matchesManualReview(original.headSHA), mirrored.matchesManualReview(fix.headSHA),
                  (try? owner.confirmLifecycle(.accept,job:mirrored,binding:target.binding)) == nil
            else { throw Problem("第 \(index+1) 次补发改写了修复历史、权限或验收数") }
        }

        let second = DevPRReview(reviewId:UUID(),reviewedSHA:fix.headSHA,text:"check interruption")
        let reply = DevPRReply(reviewId:second.reviewId,text:"checked interruption",delivery:latest)
        _ = try review(owner,.request(second))
        try await settle()
        func checkCounts(_ replies: Int) throws {
            let plan = try progress()
            guard plan.revisionChains.map({ $0.current.id }) == (replies == 1 ? [id] : []),
                  plan.reviewChains.map({ $0.current.id }) == (replies == 2 ? [id] : []) else {
                throw Problem("评审回应后分工筛选未正确切换")
            }
            for node in [owner,worker] {
                let expected = replies == 1 ? [id] : []
                guard let overview = node.recoveryOverview(for:node.bindingID),
                      let row = overview.visible(.all).first, row.id == id, row.reviews == 2,
                      row.replies == replies, overview.sync == 0,
                      overview.visible(.all,missingReplyOnly:true).map(\.id) == expected,
                      overview.visible(.sync,missingReplyOnly:true).isEmpty,
                      row.status.contains("评审未见回应") == (replies == 1) else {
                    throw Problem("恢复核对未保留双端的评审与回应轮数")
                }
            }
        }
        try checkCounts(1)
        let final = try review(worker,.respond(reply,reviewedSHA:fix.headSHA))
        try await settle()
        try checkCounts(2)
        print("PASS inbox unanswered reviews · both peers, filter clears after reply")
        print("PASS plan review filters · response moves task back to acceptance")
        print("PASS E2E recovery review counts · two reviews, one then two replies on both peers")
        guard let current = owner.jobs.first, current.prURL == url, current.originalDelivery == original,
              current.prReviews == [first,second], current.prReplies == [response,reply],
              current.headSHA == latest.headSHA, current.tests == latest.tests,
              !current.matchesManualReview(fix.headSHA), current.matchesManualReview(latest.headSHA)
        else { throw Problem("第二轮修复覆盖了原交付") }
        let stale = try pendingCopy("stale")
        try await restart(restoredOwner,stale)
        try await waitFor("conflict") { owner.syncConflicts == [id] && worker.syncConflicts == [id] }
        guard let blocked = owner.lifecycleBinding, owner.jobs == [current], worker.jobs == [result],
              try progress().reviewChains.isEmpty, try progress().revisionChains.isEmpty,
              worker.pendingSync == [id:revision], try progress().exceptions == 1, try progress().accepted == 0,
              (try? owner.confirmLifecycle(.accept,job:current,binding:blocked)) == nil
        else { throw Problem("过期修复覆盖了当前提交或允许验收") }

        try await restart(restoredOwner,duplicate)
        guard owner.syncConflicts == [id], worker.jobs == [final] else { throw Problem("重启丢失冲突或最新交付") }
        try await call(owner,"dev_status",["taskId":id.uuidString])
        guard let binding = owner.lifecycleBinding, owner.jobs == [current], owner.syncConflicts.isEmpty,
              (try? owner.confirmLifecycle(.accept,job:mirrored,binding:binding)) == nil
        else { throw Problem("原设备复核失败或旧提交可验收") }
        try owner.confirmLifecycle(.accept,job:current,binding:binding)
        guard try progress().accepted == 0, try progress().pendingCount == 1 else { throw Problem("回执前误计验收") }
        try await settle()
        let accepted = try current.applying(.accept)
        try owner.confirmLifecycle(.close,job:accepted,binding:binding)
        try await settle()
        let closed = try accepted.applying(.close)
        guard owner.jobs == [closed], worker.jobs == [try final.receivingReview(closed,supportsPRReview:true,supportsCodeup:codeup)],
              try progress().accepted == 1, try progress().pendingCount == 0,
              try HistoryStore(url:stale).pendingJobs(in:scope) == [id:revision] else {
            throw Problem("关闭后交付、评审、旧副本或进度不符")
        }
        let completed = dir.appendingPathComponent("completed")
        let ordinary = try DevJob(request:["repository":"org/ordinary","text":"ordinary"])
        let dotted = try DevJob(request:["repository":"org/demo.git","text":"review"])
        let delivered = try dotted.received().changing("approve").changing("dev_claim",["repository":"org/demo.git"])
            .changing("dev_report",["prURL":"https://github.com/org/demo.git/pull/1","headSHA":original.headSHA,"tests":original.tests])
        let reviewed = try dotted.mirroring(delivered,supportsLifecycle:true).requestingReview(first)
        let mixed = topic.scope(key:Data(repeating:1,count:32))
        try owner.historyStore().saveJob(ordinary,in:mixed)
        try owner.historyStore().saveJob(reviewed,in:mixed)
        try runSnapshot("create",restoredOwner,completed)
        try runSnapshot("verify",completed)
        let reopened = try HistoryStore(url:restore(completed,"reopened"))
        let records = try reopened.jobs(in:mixed)
        guard records.count == 2, records.contains(ordinary), records.contains(reviewed)
        else { throw Problem("混合仓库备份重开丢单") }
        guard try reopened.jobs(in:scope) == [closed], try reopened.pendingJobs(in:scope).isEmpty,
              try DevPlan.Progress(children:reopened.children(of:plan),conflicts:[]).accepted == 1
        else { throw Problem("重开已关闭副本后原单、评审或验收计数发生变化") }
        print("PASS review restore · member \(member) · \(provider) · \(id.uuidString.prefix(8)) · wrong device isolated, replay twice, stale conflict, two fixes, accepted 0 → 1")
    }
}
