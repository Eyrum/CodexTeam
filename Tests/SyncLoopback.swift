import Foundation
import CryptoKit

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
        }
        for id in [task, second] {
            let before = b.removalConfirmation
            _ = try await call(a,"dev_submit",id,["repository":repo,"text":"fixture"])
            try await rejectStale(before)
            precondition(b.online && a.online)
            let received = b.jobs.first { $0.id == id }!
            try b.decide(received,approve:true)
            _ = try await call(b,"dev_claim",id,["repository":repo])
        }
        try await wait("claimed and confirmed") {
            a.tick(); b.tick()
            return b.pendingSync.isEmpty && a.jobs.count == 2 && a.jobs.allSatisfy { $0.state == .claimed }
        }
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
        let previousBinding = b.removalConfirmation
        try a.bind(nil)
        precondition(a.removalImpact == nil)
        try a.bind(topic)
        try await recover()
        try await rejectStale(previousBinding)
        precondition(b.online && a.online)
        precondition(a.jobs.first { $0.id == second }?.state == .blocked && a.jobs.count == 2)
        precondition(a.jobs.first { $0.id == task } == result)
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
        // A conflict may also have a pending revision. Count its task only once.
        precondition(a.removalImpact == .init(open:2,unsynced:1))
        precondition(b.removalImpact == .init(open:3,unsynced:2))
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
