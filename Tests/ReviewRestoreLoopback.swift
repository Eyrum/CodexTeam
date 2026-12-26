import CryptoKit
import Foundation

extension InviteLoopback {
    static func checkReviewRestore() async throws {
        try Bridge.prepare()
        try await restoreDelivery(codeup:false)
        try await restoreDelivery(codeup:true)
    }

    // All job and review writes use the normal peer APIs. The snapshots
    // represent opposite sides of one missing acknowledgement.
    private static func restoreDelivery(codeup: Bool) async throws {
        let provider = codeup ? "Codeup" : "GitHub"
        let repo = codeup ? "codeup:demo/product/mobile" : "fixture/mobile"
        let url = codeup ? "https://codeup.aliyun.com/demo/product/mobile/change/12" : "https://github.com/fixture/mobile/pull/12"
        let topic = try Topic("recovery",provider)
        let plan = try DevPlan(title:"review recovery",topic:topic)
        let dir = Bridge.folder.appendingPathComponent("review-restore-" + provider)
        let ownerURL = dir.appendingPathComponent("owner.sqlite")
        let workerURL = dir.appendingPathComponent("worker.sqlite")
        let issued = dir.appendingPathComponent("issued")
        let unconfirmed = dir.appendingPathComponent("unconfirmed")
        let key = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        let scope = topic.scope(key:key)
        var owner = Peer(member:2,store:TestKeyStore(key:key),historyURL:ownerURL)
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
            owner = Peer(member:2,store:TestKeyStore(key:secret),historyURL:left)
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

        let rollbackWorker = try restore(preReview,"worker-rollback")
        try await restart(ownerURL,rollbackWorker)
        try await call(owner,"dev_status",["taskId":id.uuidString])
        guard worker.jobs.first?.pendingPRReview == nil, owner.pendingSync.isEmpty,
              try review(owner,.request(first)) == request, let replay = owner.pendingSync[id],
              owner.inbox.first?.sync == .pending, try owner.historyStore().pendingJobs(in:scope) == [id:replay]
        else { throw Problem("单端回退后未持久补发原评审") }
        try await settle()
        try await call(owner,"dev_request_changes",["taskId":id.uuidString,"reviewId":first.reviewId.uuidString,
                                                    "reviewedSHA":first.reviewedSHA,"text":first.text])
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
        guard owner.jobs == [mirrored] else { throw Problem("首次修复未送达") }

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
        let final = try review(worker,.respond(reply,reviewedSHA:fix.headSHA))
        try await settle()
        guard let current = owner.jobs.first, current.prURL == url, current.originalDelivery == original,
              current.prReviews == [first,second], current.prReplies == [response,reply],
              current.headSHA == latest.headSHA, current.tests == latest.tests,
              !current.matchesManualReview(fix.headSHA), current.matchesManualReview(latest.headSHA)
        else { throw Problem("第二轮修复覆盖了原交付") }
        let stale = try pendingCopy("stale")
        try await restart(restoredOwner,stale)
        try await waitFor("conflict") { owner.syncConflicts == [id] && worker.syncConflicts == [id] }
        guard let blocked = owner.lifecycleBinding, owner.jobs == [current], worker.jobs == [result],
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
        print("PASS review restore · \(provider) · \(id.uuidString.prefix(8)) · wrong device isolated, replay twice, stale conflict, two fixes, accepted 0 → 1")
    }
}
