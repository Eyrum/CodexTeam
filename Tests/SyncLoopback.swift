import Foundation
import CryptoKit
import SQLite3

extension InviteLoopback {
    static func checkSync(_ left: any DeviceKeyStore, _ right: any DeviceKeyStore) async throws {
        let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        try await left.save(key)
        try await right.save(key)
        let topic = try Topic("sync", "recover")
        let other = try Topic("sync", "unrelated")
        let dir = Bridge.folder
        let url = dir.appendingPathComponent("receiver.sqlite")
        let a = Peer(store:left, historyURL:dir.appendingPathComponent("sender.sqlite"))
        var b = Peer(store:right, historyURL:url)
        a.testing = true
        b.testing = true
        defer { a.stop(); b.stop() }
        let repo = "local/project"
        let task = UUID(), second = UUID()
        func call(_ peer: Peer, _ name: String, _ id: UUID, _ args: [String:String] = [:],
                  bound: Topic? = nil, succeeds: Bool = true) async throws -> DevJob? {
            var args = args
            args["taskId"] = id.uuidString
            let text = String(decoding: try JSONEncoder().encode(args), as: UTF8.self)
            let packet = Packet(id: UUID(), kind:name, text:text, topic:bound ?? topic)
            let (ok,response) = await withCheckedContinuation { continuation in
                peer.submit(packet) { continuation.resume(returning: ($0,$1)) }
            }
            guard ok == succeeds else { throw Problem("unexpected sync response " + name + " " + response) }
            if ok && !peer.online {
                let fields = try JSONSerialization.jsonObject(with:Data(response.utf8)) as? [String:Any]
                precondition(fields?["syncPending"] as? Bool == true)
            }
            if ok { return try JSONDecoder().decode(DevJob.self, from: Data(response.utf8)) }
            return nil
        }
        func paired() async throws {
            try await b.joinTrusted(a.trustedAddress)
            try await wait("paired") { a.online && b.online }
        }
        func drop() async throws {
            a.connectionLost("test")
            try await wait("sync drop") { !b.online && b.trustedMode }
        }
        func recover() async throws {
            try await wait("reconnect and synchronize", seconds: 8) {
                a.tick(); b.tick()
                return a.online && b.online && a.topic == topic && b.topic == topic && b.pendingSync.isEmpty
            }
        }
        try await a.hostTrusted("127.0.0.1")
        try await wait("sync listener") { !a.trustedAddress.isEmpty }
        try await paired()
        // Queue more than two windows of decisions in one main-actor turn.
        // With no tick, only an authenticated receipt can dispatch the next job.
        let batch = try Topic("sync", "batch")
        try a.bind(batch)
        try b.bind(batch)
        try await wait("batch binding") { a.lifecycleBinding != nil && b.lifecycleBinding != nil }
        b.setIntake(.development,enabled:true,version:b.intakeVersion)
        let ids = (0..<9).map { _ in UUID() }
        for id in ids {
            _ = try await call(a,"dev_submit",id,["repository":repo,"text":"batch"],bound:batch)
        }
        for job in b.jobs { try b.decide(job,approve:true) }
        precondition(Set(b.pendingSync.keys) == Set(ids))
        try await wait("receipt-driven queue refill without timer") {
            b.pendingSync.isEmpty && a.jobs.allSatisfy { $0.state == .approved }
        }
        let remainingBatch = try b.historyStore().pendingJobs(in:batch.scope(key:key))
        precondition(remainingBatch.isEmpty && a.syncConflicts.isEmpty && b.syncConflicts.isEmpty)
        precondition(a.jobs.count == ids.count && Set(a.jobs.map(\.id)) == Set(ids))
        try a.bind(nil)
        try b.bind(nil)
        precondition(b.removalConfirmation.otherTopics == nil)
        print("PASS sync refill · nine orders, four slots, no timer and durable acknowledgements")
        try a.bind(topic)
        try b.bind(topic)
        try await wait("sync topic binding") { a.lifecycleBinding != nil && b.lifecycleBinding != nil }
        b.setIntake(.development,enabled:true,version:b.intakeVersion)
        func rejectStale(_ snapshot: Peer.RemovalConfirmation) async throws {
            do { try await b.revokeTrust(confirming:snapshot) }
            catch {
                guard try await right.load() == key, b.trustedMode else { throw Problem("旧确认撤销了设备") }
                return
            }
            throw Problem("旧确认被接受")
        }
        do {
            let history = try b.historyStore()
            let active = topic.scope(key:key)
            let unrelated = other.scope(key:key)
            let initial = b.removalConfirmation
            precondition(initial.unconfirmedCount == 0 && initial.topic == topic)
            func insert(_ id: String, in partition: String) throws {
                try history.put(SharedEvent(id:id,kind:"review",text:"private",parent:nil),
                                in:partition,pending:true)
            }
            try insert("other",in:unrelated)
            precondition(initial == b.removalConfirmation)
            for n in 0..<31 { try insert("event-\(n)",in:active) }
            let pending = b.removalConfirmation
            precondition(pending.unconfirmedCount == 31 && pending.impact == initial.impact)
            try await rejectStale(initial)
            try history.confirm("event-0",in:active)
            try insert("replacement",in:active)
            precondition(b.removalConfirmation.unconfirmedCount == 31)
            try await rejectStale(pending)
            let replaced = b.removalConfirmation
            for id in try history.unconfirmedIDs(in:active) { try history.confirm(id,in:active) }
            try await rejectStale(replaced)
            precondition(b.removalConfirmation.unconfirmedCount == 0 && b.online && a.online)
            print("PASS removal events · full scope, equal-count replacement, receipt and stale confirmation")

            let prior = batch.scope(key:key)
            let version = b.intakeVersion
            guard let totals = initial.otherTopics, totals.checked == 1, totals.unavailable == 0,
                  totals.open == ids.count, totals.affected == ids.count, totals.unsynced == 0,
                  totals.unconfirmed == 0, let job = try history.jobs(in:prior).first else {
                throw Problem("撤销前未正确区分已访问与未访问主题")
            }
            try insert("prior-1",in:prior)
            let first = b.removalConfirmation
            try history.confirm("prior-1",in:prior)
            try insert("prior-2",in:prior)
            precondition(first.otherTopics?.unconfirmed == 1 && b.removalConfirmation.otherTopics?.unconfirmed == 1)
            try await rejectStale(first)
            try history.confirm("prior-2",in:prior)
            try history.saveJob(job,replacing:job,in:prior,pending:UUID())
            let queued = b.removalConfirmation
            let revision = UUID()
            try history.saveJob(job,replacing:job,in:prior,pending:revision)
            try await rejectStale(queued)
            let beforeConflict = b.removalConfirmation
            try history.recordInboundConflict(job.id,in:prior)
            let conflict = b.removalConfirmation
            precondition(conflict.otherTopics?.unsynced == 1 && conflict.otherTopics?.affected == ids.count)
            try await rejectStale(beforeConflict)
            guard try history.acknowledge(job.id,revision:revision,in:prior) else { throw Problem("旧主题待发版本丢失") }
            precondition(b.removalConfirmation.otherTopics?.unsynced == 1)
            try history.reconcileInbound(job,replacing:job,in:prior)
            precondition(b.removalConfirmation == initial && a.online && b.online && b.jobs.isEmpty
                         && b.intake == [.development] && b.intakeVersion == version)
            var writer: OpaquePointer?
            guard sqlite3_open(url.path,&writer) == SQLITE_OK else { throw Problem("打开旧主题测试库失败") }
            defer { sqlite3_close(writer) }
            let corrupt = "INSERT INTO development VALUES('\(prior)','invalid','{}')"
            guard sqlite3_exec(writer,corrupt,nil,nil,nil) == SQLITE_OK else { throw Problem("构造异常旧主题失败") }
            let unreadable = b.removalConfirmation
            precondition(unreadable.otherTopics?.unavailable == 1 && unreadable.otherTopics?.checked == 0)
            try await rejectStale(initial)
            let repair = "DELETE FROM development WHERE s='\(prior)' AND i='invalid'"
            guard sqlite3_exec(writer,repair,nil,nil,nil) == SQLITE_OK else { throw Problem("恢复旧主题测试库失败") }
            try await rejectStale(unreadable)
            precondition(b.removalConfirmation == initial)
            print("PASS removal topics · visited scope, replaced event and revision, overlapping conflict, intake unchanged")
        }
        for id in [task, second] {
            let before = b.removalConfirmation
            _ = try await call(a,"dev_submit",id,["repository":repo,"text":"fixture"])
            try await rejectStale(before)
            precondition(b.online && a.online)
            let received = b.jobs.first { $0.id == id }!
            if id == second {
                let old = b.inboxRevision
                try a.bind(nil)
                try await wait("approval paused") { b.waitingForTopic }
                precondition((try? b.decide(received,approve:true)) == nil)
                try a.bind(topic)
                try await wait("approval renewed") { a.wakeBinding != nil && b.wakeBinding != nil }
                for approve in [true,false] {
                    precondition((try? b.decide(received,approve:approve,binding:old)) == nil)
                }
                guard b.jobs.contains(received), b.intake.isEmpty else { throw Problem("旧确认更改了原单或权限") }
            }
            try b.decide(received,approve:true,binding:b.inboxRevision)
            if id == second {
                try await wait("approval synced") { a.tick(); b.tick(); return b.pendingSync.isEmpty }
                try a.invite(topic)
                try await wait("claim invite") { b.invites.incoming != nil }
                _ = try await call(b,"dev_claim",id,["repository":repo],succeeds:false)
                b.respond(to:b.invites.incoming!.id,accept:false)
                try await wait("claim decline") { !a.invites.pending }
                try a.bind(nil)
                try await wait("claim paused") { b.waitingForTopic }
                _ = try await call(b,"dev_claim",id,["repository":repo],succeeds:false)
                let saved = try await call(b,"dev_status",id)
                guard saved?.state == .approved, b.pendingSync.isEmpty else { throw Problem("等待重绑时原单被提前领取") }
                try a.bind(topic)
                try await wait("claim renewed") { a.wakeBinding != nil && b.wakeBinding != nil }
            }
            _ = try await call(b,"dev_claim",id,["repository":repo])
        }
        try await wait("claimed and confirmed") {
            a.tick(); b.tick()
            return b.pendingSync.isEmpty && a.jobs.count == 2 && a.jobs.allSatisfy { $0.state == .claimed }
        }
        print("PASS bound claim · stale approval and rejection, pending invitation, remote rebind and fresh claim")
        try await drop()
        let start = ["phase":"developing","message":"started"]
        _ = try await call(b,"dev_progress",task,start,bound:other,succeeds:false)
        _ = try await call(a,"dev_progress",task,start,succeeds:false)
        _ = try await call(b,"dev_claim",task,["repository":repo],succeeds:false)
        let db = try HistoryStore(url:url)
        let request = Task.detached {
            try Bridge.call("dev_progress", ["projectId":"sync","conversationId":"recover",
                "taskId":task.uuidString, "phase":"developing","message":"started"])
        }
        try await wait("offline MCP update") {
            Bridge.drain(b)
            return (try? db.pendingJobs(in:topic.scope(key:key))[task]) != nil
        }
        let reply = try await request.value
        let saved = try JSONSerialization.jsonObject(with:Data(reply.text.utf8)) as? [String:Any]
        precondition(reply.kind == "ok" && saved?["syncPending"] as? Bool == true)
        let beforeProgress = b.removalConfirmation
        let test = ["phase":"testing","message":"offline test"]
        _ = try await call(b,"dev_progress",task,test)
        try await rejectStale(beforeProgress)
        let duplicate = try await call(b,"dev_progress",task,test)
        precondition(duplicate?.progress?.seq == 2)
        try await recover()
        precondition(a.jobs.first { $0.id == task }?.progress == duplicate?.progress)
        precondition(a.intake.isEmpty && b.intake.isEmpty && b.waking == nil && b.needsReview.contains(task))
        precondition(a.needsReview.contains(task), "replayed progress does not prove execution")
        precondition(b.inbox.count == 2 && b.inbox.allSatisfy { $0.attention == .checkExecution })
        precondition(!a.inbox.contains { $0.matches(.attention) })
        try await drop()
        let report = ["prURL":"https://github.com/local/project/pull/1","headSHA":String(repeating:"a", count:40),"tests":"ok"]
        _ = try await call(b,"dev_report",task,report)
        _ = try await call(b,"dev_report",task,report)
        _ = try await call(b,"dev_block",task,["text":"conflict"],succeeds:false)
        _ = try await call(b,"dev_progress",task,test,succeeds:false)
        let queue = try db.pendingJobs(in:topic.scope(key:key))
        precondition(queue.count == 1 && queue[task] != nil)
        b.stop()
        _ = try await call(b,"dev_block",second,["text":"stopped"],succeeds:false)
        b = Peer(store:right,historyURL:url)
        b.testing = true
        try a.host(address:"127.0.0.1",key:key,port:0,trusted:true)
        try await wait("new sync listener") { !a.trustedAddress.isEmpty }
        try await paired()
        try await recover()
        precondition(b.removalConfirmation.otherTopics?.checked == 0)
        guard let result = a.jobs.first(where: { $0.id == task }), result.state == .submitted,
              result.progress?.seq == 2, result.prURL == report["prURL"] else { throw Problem("lost terminal result") }
        try await drop()
        _ = try await call(b,"dev_block",second,["text":"held"])
        b.stop()
        try db.remember(other,for:deviceForTest(key))
        try await paired()
        precondition(a.topic == nil && b.topic == nil)
        try b.bind(topic)
        try a.bind(other)
        a.tick(); b.tick()
        try await Task.sleep(for:.milliseconds(150))
        precondition(b.pendingSync[second] != nil && a.jobs.isEmpty)
        let held = b.jobs.first { $0.id == second }!
        let waiting = b.syncDiagnosis(for:held)
        precondition(waiting?.contains("等待对端绑定同一主题") == true)
        precondition(waiting?.contains("暂停更新") == true)
        let previousBinding = b.removalConfirmation
        try a.bind(nil)
        precondition(a.removalImpact == nil)
        try a.bind(topic)
        try await recover()
        try await rejectStale(previousBinding)
        precondition(b.online && a.online)
        precondition(a.jobs.first { $0.id == second }?.state == .blocked && a.jobs.count == 2)
        precondition(a.jobs.first { $0.id == task } == result)
        precondition(b.syncDiagnosis(for:held) == nil)
        // Corrupt only the disposable receiver. A job in another scope cannot
        // satisfy a marker, and malformed rows must invalidate the old binding.
        do {
            var handle: OpaquePointer?
            guard sqlite3_open(url.path,&handle) == SQLITE_OK else { throw Problem("open sync fixture") }
            defer { sqlite3_close(handle) }
            func execute(_ sql: String) throws {
                guard sqlite3_exec(handle,sql,nil,nil,nil) == SQLITE_OK else { throw Problem("sync fixture") }
            }
            let scope = topic.scope(key:key)
            let isolated = try DevJob(request:["repository":repo,"text":"isolated"]).received()
            try db.saveJob(isolated,in:"other")
            let missing = isolated.id.uuidString
            for (table,values) in [
                ("development_pending","'\(missing)','\(UUID().uuidString)'"),
                ("development_inbound_conflict","'\(missing)'"),
                ("development_pending","'\(task.uuidString)','private-invalid'"),
                ("development_pending","'\(task.uuidString)','aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'")
            ] {
                b.setIntake(.development,enabled:true,version:b.intakeVersion)
                try execute("INSERT INTO \(table) VALUES('\(scope)',\(values))")
                for _ in 0..<2 {
                    do { try b.bind(topic); throw Problem("invalid sync marker accepted") }
                    catch HistoryStore.InvalidJob.syncMarker {}
                    precondition(b.online && b.trustedMode && b.topic == nil && b.jobs.isEmpty && b.intake.isEmpty)
                    precondition(b.resumeNote.contains("同步记录") && !b.resumeNote.contains("private-invalid"))
                }
                try execute("DELETE FROM \(table) WHERE s='\(scope)'")
                try b.bind(topic)
                try await wait("clean sync markers") { b.lifecycleBinding != nil && a.lifecycleBinding != nil }
                precondition(b.jobs.count == 2 && b.intake.isEmpty)
            }
            print("PASS sync markers · orphan, scope, malformed revision, stale binding and recovery")
        }
        // Simulate a crash after the receiver commits but before the sender deletes its outbox entry.
        let scope = topic.scope(key:key)
        let stored = b.jobs.first { $0.id == task }!
        b.stop()
        try await wait("first stop") { !a.online }
        try db.saveJob(stored,replacing:stored,in:scope,pending:UUID())
        try await paired()
        try await recover()
        precondition(a.jobs.count == 2 && a.jobs.first { $0.id == task } == result)
        // Inject a conflicting local terminal snapshot with the same progress.
        b.stop()
        try await wait("second stop") { !a.online }
        var fields = try JSONSerialization.jsonObject(with:JSONEncoder().encode(stored)) as! [String:Any]
        fields["headSHA"] = String(repeating:"b",count:40)
        let rival = try JSONDecoder().decode(DevJob.self,from:JSONSerialization.data(withJSONObject:fields))
        let revision = UUID()
        try db.saveJob(rival,replacing:stored,in:scope,pending:revision)
        let unknown = try DevJob(request:["repository":repo,"text":"missing at sender"]).received()
        try db.saveJob(unknown,in:scope,pending:UUID())
        try await paired()
        try await wait("terminal conflict") {
            a.tick(); b.tick()
            return a.syncConflicts.contains(task) && b.syncConflicts.contains(task)
        }
        try await wait("missing order conflict") {
            a.tick(); b.tick()
            return b.syncConflicts.contains(unknown.id)
        }
        let remaining = try db.pendingJobs(in:scope)
        precondition(remaining[unknown.id] != nil && a.jobs.count == 2)
        precondition(remaining[task] == revision && a.jobs.first { $0.id == task } == result)
        for peer in [a,b] {
            let row = peer.inbox.first { $0.id == task }
            precondition(row?.attention == .conflict && row?.sync == .conflict)
        }
        precondition(b.inbox.first { $0.id == unknown.id }?.attention == .conflict)
        let received = a.syncDiagnosis(for:result)
        let sent = b.syncDiagnosis(for:rival)
        precondition(received?.contains("接收冲突") == true && received?.contains("发送冲突") == false)
        precondition(sent?.contains("发送冲突") == true && sent?.contains("接收冲突") == false)
        precondition(b.syncDiagnosis(for:unknown)?.contains("对应原单") == true)
        precondition(a.syncDiagnosis(for:unknown) == nil)
        precondition(sent?.contains(rival.text) == false && sent?.contains(rival.id.uuidString) == false)
        print("PASS sync diagnostics · waiting, recovered, incoming, rejected and missing counterpart")
        // A conflict may also have a pending revision. Count its task only once.
        precondition(a.removalImpact == .init(open:2,unsynced:1,affected:2))
        precondition(b.removalImpact == .init(open:3,unsynced:2,affected:3))
        print("PASS trust removal: conflict and pending counts deduplicated")
        try a.bind(topic)
        try b.bind(topic)
        a.stop()
        try await wait("stop during sync negotiation") { !b.online && !b.trustedMode }
        print("Offline coalescing, restart, terminal consistency and scope isolation passed")
    }

    private static func deviceForTest(_ key: Data) -> String {
        Data(HMAC<SHA256>.authenticationCode(for: Data("CodexTeam/last-topic/1".utf8),
                                             using: SymmetricKey(data:key))).base64EncodedString()
    }
}
