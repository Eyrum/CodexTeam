import CryptoKit
import Foundation
import SQLite3

extension InviteLoopback {
    // Run the same scoped read as the local MCP bridge. A status query must
    // complete locally even when the other device has not loaded its history.
    @discardableResult
    static func checkSyncStatus(_ peer: Peer, topic: Topic, state: String?,
                                pending: Int = 0, conflicts: Int = 0, overlap: Int = 0) throws -> UUID? {
        let fields = ["projectId":topic.projectId,"conversationId":topic.conversationId]
        let text = String(decoding:try JSONEncoder().encode(fields),as:UTF8.self)
        let request = Packet(id:UUID(),kind:"dev_sync_status",text:text,topic:topic)
        var response: (Bool,String)?
        peer.submit(request) { response = ($0,$1) }
        guard let (ok,result) = response, ok == (state != nil) else { throw Problem("同步查询范围错误") }
        guard let state else { return nil }
        guard let value = try JSONSerialization.jsonObject(with:Data(result.utf8)) as? [String:Any],
              Set(value.keys) == ["state","revision","pending","conflicts","overlap"],
              value["state"] as? String == state, value["pending"] as? Int == pending,
              value["conflicts"] as? Int == conflicts, value["overlap"] as? Int == overlap,
              let key = value["revision"] as? String, let revision = UUID(uuidString:key),
              revision != peer.bindingID, revision != peer.lifecycleBinding
        else { throw Problem("同步查询状态、计数或返回字段不符") }
        return revision
    }

    static func checkStoredReviews(audit: Bool = false) async throws {
        try Bridge.prepare()
        try await checkStoredReview(codeup:false,audit:audit)
        try await checkStoredReview(codeup:true,audit:audit)
    }

    private static func readDeliveryTags(_ peer: Peer, topic: Topic, round: UUID) throws -> [String:String]? {
        let fields = ["projectId":topic.projectId,"conversationId":topic.conversationId,"roundId":round.uuidString]
        let text = String(decoding:try JSONEncoder().encode(fields),as:UTF8.self)
        var response: (Bool,String)?
        peer.submit(Packet(id:UUID(),kind:"dev_sync_status",text:text,topic:topic)) { response = ($0,$1) }
        guard let (ok,result) = response, ok,
              let value = try JSONSerialization.jsonObject(with:Data(result.utf8)) as? [String:Any]
        else { throw Problem("读取交付核对值失败") }
        if peer.waitingForTopic {
            guard value["deliveries"] == nil, value["pairTag"] == nil else { throw Problem("未就绪时返回了核对值") }
            return nil
        }
        guard let tags = value["deliveries"] as? [String:[String:String]], tags.count == 1,
              let item = tags.values.first, Set(item.keys) == ["delivery","reviews"],
              item["delivery"] != item["reviews"], !result.contains("private-"),
              !peer.jobs.contains(where:{ result.contains($0.id.uuidString) })
        else { throw Problem("交付核对值异常或包含原文") }
        return item
    }

    // Damage only a disposable local database. The other device must never
    // receive the bad decision, even when a real revision is waiting to send.
    private static func checkStoredReview(codeup: Bool, audit: Bool) async throws {
        let provider = codeup ? "Codeup" : "GitHub"
        let repo = codeup ? "codeup:demo/product/mobile" : "fixture/mobile"
        let url = codeup ? "https://codeup.aliyun.com/demo/product/mobile/change/12" : "https://github.com/fixture/mobile/pull/12"
        let dir = Bridge.folder.appendingPathComponent("stored-" + provider)
        let left = dir.appendingPathComponent("owner.sqlite")
        let right = dir.appendingPathComponent("worker.sqlite")
        let key = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        let topic = try Topic("stored",provider)
        let scope = topic.scope(key:key)
        let plan = try DevPlan(title:"stored review",topic:topic)
        let owner = Peer(member:codeup && !audit ? 2 : 1,store:TestKeyStore(key:key),historyURL:left)
        let worker = Peer(store:TestKeyStore(key:key),historyURL:right)
        owner.testing = true
        worker.testing = true
        defer { owner.stop(); worker.stop() }
        func connect() async throws {
            try await owner.hostTrusted("127.0.0.1")
            try await wait("stored listener") { !owner.trustedAddress.isEmpty }
            try await worker.joinTrusted(owner.trustedAddress)
            try await wait("stored connection") { owner.online && worker.online }
        }
        func auditReviewRounds(_ peer: Peer, id: UUID, replaying: Bool) async throws {
            let output = try await runInboxTool(peer,topic:topic,arguments:[
                "Tests/check_inbox.py",topic.projectId,topic.conversationId,
                "--expect-rounds",String(id.uuidString.prefix(8)),"reviews","3"
            ])
            let replay = replaying ? "补发待确认，请等对端确认后再更新 · " : ""
            let details = "\(id.uuidString.prefix(8)) · \(replay)评审 3 轮 · 评审回应 3 轮"
            guard output.components(separatedBy:"\n").filter({ $0.contains(" · 评审 ") }) == [details],
                  output.contains("补发待确认") == replaying, output.contains("PASS 本机"),
                  !output.contains("private-"), !output.contains(repo), !output.contains("retest-") else {
                throw Problem("恢复时的评审轮数或补发提示与原单不符 · " + provider)
            }
        }
        try await connect()
        try owner.bind(topic)
        let local = try checkSyncStatus(owner,topic:topic,state:"waiting")
        try checkSyncStatus(worker,topic:topic,state:nil)
        try checkSyncStatus(owner,topic:Topic("another",provider),state:nil)
        try worker.bind(topic)
        try await wait("stored binding") { owner.planTarget != nil && worker.planTarget != nil }
        let ready = try checkSyncStatus(owner,topic:topic,state:"ready")
        guard ready != local, try checkSyncStatus(owner,topic:topic,state:"ready") == ready
        else { throw Problem("双方绑定标记未更新或读取时不稳定") }
        guard let target = owner.planTarget else { throw Problem("缺少原绑定") }
        owner.stop()
        worker.stop()

        let order = try DevJob(request:["repository":repo,"text":"private-order"])
        let id = order.id
        let original = String(repeating:"a",count:40)
        var received = try order.received().changing("approve").changing("dev_claim",["repository":repo])
            .changing("dev_report",["prURL":url,"headSHA":original,"tests":"private-original\nsummary"])
        var sent = try order.mirroring(received,supportsLifecycle:true,supportsCodeup:codeup)
        for value in ["b","","c"] {
            guard let sha = sent.headSHA else { throw Problem("缺少原提交") }
            let request = DevPRReview(reviewId:UUID(),reviewedSHA:sha.uppercased(),text:"private-review")
            sent = try sent.requestingReview(request)
            received = try received.receivingReview(sent.reviewPacket(),supportsPRReview:true,supportsCodeup:codeup)
            let fix = value.isEmpty ? nil : DevPRDelivery(headSHA:String(repeating:value,count:40),tests:"retest-" + value)
            let reply = DevPRReply(reviewId:request.reviewId,text:"private-reply",delivery:fix)
            received = try received.respondingToReview(reply,reviewedSHA:sha)
            sent = try sent.mirroring(received.executionOnly,supportsLifecycle:true,supportsPRReview:true,supportsCodeup:codeup)
        }
        let closed = try sent.applying(.accept).applying(.close)
        let db = try HistoryStore(url:left)
        let event = SharedEvent(id:UUID().uuidString,kind:"message",text:"private-event",parent:nil)
        _ = try db.put(event,in:scope,pending:false)
        try db.createPlan(plan)
        try db.addChild(order,to:plan,target:target)
        try db.saveJob(closed,replacing:order,in:scope)
        try HistoryStore(url:right).saveJob(received,in:scope)
        guard try db.jobs(in:scope) == [closed],
              try DevPlan.Progress(children:db.children(of:plan),conflicts:[]).accepted == 1
        else { throw Problem("正确的三轮评审不能恢复") }

        var handle: OpaquePointer?
        guard sqlite3_open(left.path,&handle) == SQLITE_OK else { throw Problem("无法打开临时历史库") }
        defer { sqlite3_close(handle) }
        guard sqlite3_exec(handle,"CREATE TEMP TABLE original AS SELECT i,j FROM development",nil,nil,nil) == SQLITE_OK
        else { throw Problem("保存临时原单失败") }
        let restore = "(SELECT j FROM original WHERE i=development.i)"
        func raw() throws -> Data {
            var query: OpaquePointer?
            defer { sqlite3_finalize(query) }
            let sql = "SELECT j FROM development WHERE i='\(id.uuidString)'"
            guard sqlite3_prepare_v2(handle,sql,-1,&query,nil) == SQLITE_OK, sqlite3_step(query) == SQLITE_ROW,
                  let bytes = sqlite3_column_text(query,0) else { throw Problem("读取临时原单失败") }
            return Data(bytes:bytes,count:Int(sqlite3_column_bytes(query,0)))
        }
        func edit(_ expression: String) throws {
            let statement = "UPDATE development SET j=\(expression) WHERE i='\(id.uuidString)'"
            guard sqlite3_exec(handle,statement,nil,nil,nil) == SQLITE_OK, sqlite3_changes(handle) == 1
            else { throw Problem("临时记录构造失败") }
        }
        func rejected(_ label: String, _ body: () throws -> Void) throws {
            do { try body() }
            catch {
                guard error.localizedDescription.contains("保留原库"), !error.localizedDescription.contains("private")
                else { throw Problem("缺少本机核对提示 · " + label) }
                return
            }
            throw Problem("异常记录未被拒绝 · " + label)
        }
        // Acceptance and closure do not require a review thread. Keep those
        // flags to exercise the same plan totals as a reviewed delivery.
        let firstDelivery = "json_remove(j,'$.originalDelivery','$.prReviews','$.prReplies')"
        try edit("json_set(\(firstDelivery),'$.tests','private-first' || char(10) || 'summary')")
        guard let initial = try db.jobs(in:scope).first, !initial.requiresPRReview,
              initial.tests == "private-first\nsummary", initial.closed == true,
              try DevPlan.Progress(children:db.children(of:plan),conflicts:[]).accepted == 1
        else { throw Problem("首次交付不能恢复") }
        try edit(restore)
        let wrongURL = codeup ? "https://codeup.aliyun.com/other/mobile/change/12" : "https://github.com/other/mobile/pull/12"
        let changed = "json_set(j,'$.tests','private-wrong')"
        let cases = [
            "json_set(\(firstDelivery),'$.prURL','\(wrongURL)')",
            "json_remove(\(firstDelivery),'$.headSHA')",
            "json_set(\(firstDelivery),'$.headSHA','private-invalid')",
            "json_set(\(firstDelivery),'$.tests','   ')",
            "json_set(\(firstDelivery),'$.tests',printf('%06001d',1))",
            changed,
            "json_set(j,'$.prReplies[0].reviewId','\(UUID().uuidString)')",
            "json_set(j,'$.prReviews[1].reviewedSHA','\(original)')",
            "json_remove(j,'$.originalDelivery')",
            "json_remove(j,'$.prReplies[2]')",
            "json_set(j,'$.prReplies[2].delivery.headSHA','\(original)','$.headSHA','\(original)')",
            "json_set(j,'$.prURL','https://github.com/other/mobile/pull/12')",
            "json_set(j,'$.prReviews[0].reviewId','private-bad-id')",
            "json_set(j,'$.taskId','\(UUID().uuidString)')",
            "'{\"tests\":\"private-duplicate\",' || substr(j,2)",
            "json_set(j,'$.prReviews[2].reviewId',json_extract(j,'$.prReviews[0].reviewId'),'$.prReplies[2].reviewId',json_extract(j,'$.prReviews[0].reviewId'))",
            "replace(j,'\"private-review\"','\"private-review\",\"text\":\"private-review\"')"
        ]
        for (index,expression) in cases.enumerated() {
            try edit(expression)
            let damaged = try raw()
            try rejected("主题 \(index)") { _ = try db.jobs(in:scope) }
            try rejected("分工 \(index)") { _ = try db.children(of:plan) }
            try rejected("归档 \(index)") { try db.setArchived(true,plan:plan) }
            try rejected("迁移 \(index)") { try db.importConfirmed(from:scope,into:"other") }
            guard try db.jobs(in:"other").isEmpty, try db.get(event.id,in:"other") == nil,
                  try db.get(event.id,in:scope) == event, try raw() == damaged
            else { throw Problem("迁移未回滚或原记录被改变") }
            try edit(restore)
        }

        let revision = try db.queueSavedDecision(closed,in:scope)
        try edit(changed)
        let damaged = try raw()
        try await connect()
        try await wait("stored restore") { !owner.resumeNote.isEmpty && worker.topic == topic }
        try checkSyncStatus(owner,topic:topic,state:nil)
        try checkSyncStatus(worker,topic:topic,state:"waiting")
        guard owner.resumeNote.contains("保留原库"), owner.resumeNote.contains(id.uuidString.prefix(8)),
              !owner.resumeNote.contains("private"),
              owner.topic == nil, owner.jobs.isEmpty, owner.planTarget == nil, owner.pendingSync.isEmpty,
              worker.lifecycleBinding == nil, worker.jobs == [received], worker.syncConflicts.isEmpty
        else { throw Problem("自动恢复启用了错误的交付") }
        guard worker.resumeNote.contains("等待对方"), !worker.resumeNote.contains("保留原库"),
              !worker.resumeNote.contains(id.uuidString.prefix(8)), !worker.resumeNote.contains("private")
        else { throw Problem("单端恢复时缺少等待提示或包含对方错误详情") }
        for permission in Peer.Intake.allCases {
            worker.setIntake(permission,enabled:true,version:worker.intakeVersion)
        }
        guard worker.intake.isEmpty else { throw Problem("单端恢复时允许预先接单") }
        try rejected("手动绑定") { try owner.bind(topic) }
        let other = try Topic("stored","other")
        try worker.bind(nil)
        try owner.bind(other)
        try worker.bind(other)
        try await wait("other topic") { owner.planTarget != nil && worker.planTarget != nil }
        guard owner.jobs.isEmpty, worker.jobs.isEmpty, try db.pendingJobs(in:scope) == [id:revision],
              try raw() == damaged
        else { throw Problem("跨主题补发或丢失原待发版本") }
        try owner.bind(nil)
        try worker.bind(nil)
        // Stand in for the operator supplying the verified original record.
        try edit(restore)
        try owner.bind(topic)
        owner.tick()
        try checkSyncStatus(owner,topic:topic,state:"waiting",pending:1)
        guard owner.waitingForTopic, owner.resumeNote.contains("等待对方"),
              owner.pendingSync == [id:revision], try db.pendingJobs(in:scope) == [id:revision],
              worker.topic == nil, !worker.waitingForTopic, worker.resumeNote.isEmpty
        else { throw Problem("对方绑定前等待提示或待发版本异常") }
        if audit { try await auditReviewRounds(owner,id:id,replaying:true) }
        try worker.bind(topic)
        try await wait("valid replay") {
            owner.tick(); worker.tick()
            return owner.planTarget != nil && owner.pendingSync.isEmpty && worker.jobs.first?.closed == true
        }
        guard owner.jobs == [closed], worker.jobs == [try received.receivingReview(closed,supportsPRReview:true,supportsCodeup:codeup)],
              owner.syncConflicts.isEmpty, worker.syncConflicts.isEmpty, try db.pendingJobs(in:scope).isEmpty
        else { throw Problem("恢复完整副本后未收到原决定回执") }
        for peer in [owner,worker] {
            guard !peer.waitingForTopic, peer.resumeNote.contains("双方已绑定"),
                  !peer.resumeNote.contains("待同步"), peer.intake.isEmpty
            else { throw Problem("收到原回执后仍显示等待或自动开启接单") }
        }
        let round = UUID()
        guard let tags = try readDeliveryTags(owner,topic:topic,round:round),
              try readDeliveryTags(worker,topic:topic,round:round) == tags,
              let fresh = try readDeliveryTags(owner,topic:topic,round:UUID()),
              Set(tags.values).isDisjoint(with:fresh.values)
        else { throw Problem("交付核对值未匹配两端或跨轮次复用") }
        if audit {
            for peer in [owner,worker] { try await auditReviewRounds(peer,id:id,replaying:false) }
            print("PASS inbox recovery details · \(provider) · three reviews and responses, replay cleared by receipt")
            // Keep both records individually valid, accepted and closed.
            // Reload just the owner's disposable copy without queuing a send.
            func reload(_ expression: String) async throws {
                try edit(expression)
                let previous = worker.lifecycleBinding
                try owner.bind(topic)
                try await wait("delivery audit rebound") {
                    owner.planTarget != nil && worker.planTarget != nil && worker.lifecycleBinding != previous
                }
            }
            func compare(delivery: Bool, reviews: Bool) async throws {
                let round = UUID().uuidString
                let a = try await exportInbox(owner,topic:topic,scope:scope,side:"A",round:round)
                let b = try await exportInbox(worker,topic:topic,scope:scope,side:"B",round:round)
                let args = ["Tests/compare_inbox.py","compare",a,b]
                let text = try await runInboxTool(owner,topic:topic,arguments:args,expectFailure:!delivery || !reviews)
                guard text.contains("PR/MR 交付与评审记录一致 1 单") == (delivery && reviews),
                      text.contains("交付记录不一致") == !delivery, text.contains("评审记录不一致") == !reviews,
                      !text.contains("private-"), !text.contains(repo), !text.contains("retest-"),
                      !text.contains("状态不一致"), owner.pendingSync.isEmpty, worker.pendingSync.isEmpty
                else { throw Problem("同状态交付核对异常 · " + provider) }
                print("PASS inbox delivery · \(provider) · \(id.uuidString.prefix(8)) · delivery=\(delivery) reviews=\(reviews)")
            }
            try await compare(delivery:true,reviews:true)
            try await reload("json_set(\(restore),'$.prURL','\(url)3')")
            try await compare(delivery:false,reviews:true)
            try await reload("json_set(\(restore),'$.prReplies[1].text','private-alternate')")
            try await compare(delivery:true,reviews:false)
            let other = String(repeating:"d",count:40)
            try await reload("json_set(\(restore),'$.headSHA','\(other)','$.prReplies[2].delivery.headSHA','\(other)')")
            try await compare(delivery:false,reviews:false)
            try await reload(restore)
            guard owner.jobs == [closed] else { throw Problem("核对后原交付未恢复") }
        }
        worker.setIntake(.review,enabled:true,version:worker.intakeVersion)
        let previous = try checkSyncStatus(worker,topic:topic,state:"ready")
        guard worker.intake == [.review] else { throw Problem("双端就绪后不能重新开启接单") }
        if owner.member == 1 {
            owner.setIntake(.development,enabled:true,version:owner.intakeVersion)
            guard owner.intake.contains(.development) else { throw Problem("主连接未开启接单") }
        }
        let stale = owner.intakeVersion
        try edit(changed)
        try rejected("重新绑定") { try owner.bind(topic) }
        try await wait("stored unbind") { worker.lifecycleBinding == nil }
        let paused = try checkSyncStatus(worker,topic:topic,state:"waiting")
        _ = try readDeliveryTags(worker,topic:topic,round:round)
        guard worker.waitingForTopic, worker.resumeNote.contains("等待对方"),
              !worker.resumeNote.contains("保留原库"), worker.intake.isEmpty
        else { throw Problem("对方重绑失败后仍显示可同步或保留接单权限") }
        // Even text intake, which is available without a topic, needs a fresh action.
        owner.setIntake(.text,enabled:true,version:stale)
        guard owner.planTarget == nil, owner.topic == nil, owner.jobs.isEmpty,
              owner.intakeVersion != stale, owner.intake.isEmpty
        else { throw Problem("重新绑定失败后仍保留旧单与操作权限") }
        let waiting = worker.intakeVersion
        try edit(restore)
        try owner.bind(topic)
        try await wait("stored peer rebound") { owner.planTarget != nil && worker.planTarget != nil }
        let rebound = try checkSyncStatus(worker,topic:topic,state:"ready")
        guard let reboundTags = try readDeliveryTags(worker,topic:topic,round:round),
              Set(tags.values).isDisjoint(with:reboundTags.values)
        else { throw Problem("重新绑定后仍复用旧交付核对值") }
        guard previous != rebound, previous != paused, paused != rebound else {
            throw Problem("相同清单和主题重绑后未更换核对标记")
        }
        worker.setIntake(.text,enabled:true,version:waiting)
        guard worker.intake.isEmpty, worker.resumeNote.contains("双方已绑定"),
              worker.jobs.first?.closed == true, try db.pendingJobs(in:scope).isEmpty
        else { throw Problem("等待期间的旧开关生效或原单未恢复") }
        try owner.bind(nil)
        try await wait("stored manual unbind") { worker.waitingForTopic }
        guard owner.resumeNote.isEmpty, worker.intake.isEmpty, worker.planTarget == nil
        else { throw Problem("主动解绑后仍显示已同步") }
        worker.stop()
        try checkSyncStatus(worker,topic:topic,state:nil)
        print("PASS scoped sync · \(provider) · scoped reads, waiting, pending replay, remote rebind and stop")
        guard !worker.waitingForTopic, worker.resumeNote.isEmpty else { throw Problem("断线后仍显示等待") }
        print("PASS topic readiness · \(provider) · local only, replay, blocked rebind, repair, stale intake, unbind and stop")
        print("PASS stored reviews · \(provider) · \(id.uuidString.prefix(8)) · \(cases.count) damaged copies, plan, import, binding, pending replay")
    }
}
