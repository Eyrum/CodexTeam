import CryptoKit
import Foundation

extension InviteLoopback {
    // Use the same backup and restore commands as the operator. All writes to
    // application records go through Peer, never through SQL test fixtures.
    static func checkRestore() async throws {
        let dir = Bridge.folder.appendingPathComponent("trusted-restore")
        let source = dir.appendingPathComponent("worker.sqlite")
        let copy = dir.appendingPathComponent("backup")
        let key = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        let store = TestKeyStore(key:key)
        let owner = Peer(store:TestKeyStore(key:key),historyURL:dir.appendingPathComponent("owner.sqlite"))
        var worker = Peer(store:store,historyURL:source)
        owner.testing = true
        worker.testing = true
        defer { worker.stop(); owner.stop() }
        let topic = try Topic("recovery","progress")
        let scope = topic.scope(key:key)
        let task = UUID(), control = UUID()
        let repo = "fixture/project"

        func snapshot(_ action: String, _ input: URL, _ output: URL) throws {
            let tool = Process()
            tool.executableURL = URL(fileURLWithPath:"/usr/bin/env")
            tool.arguments = ["python3","-B","history_snapshot.py",action,input.path,output.path]
            try tool.run()
            tool.waitUntilExit()
            guard tool.terminationStatus == 0 else { throw Problem("snapshot \(action)") }
        }
        func call(_ peer: Peer, _ name: String, _ id: UUID, _ args: [String:String]) async throws -> DevJob {
            let fields = args.merging(["taskId":id.uuidString]) { _,new in new }
            let packet = Packet(id:UUID(),kind:name,text:String(decoding:try JSONEncoder().encode(fields),as:UTF8.self),topic:topic)
            let (ok, text) = await withCheckedContinuation { c in
                peer.submit(packet) { c.resume(returning:($0,$1)) }
            }
            guard ok else { throw Problem("\(name) · \(text)") }
            return try JSONDecoder().decode(DevJob.self,from:Data(text.utf8))
        }
        func waitFor(_ label: String, _ ready: () -> Bool) async throws {
            try await wait("restore " + label,seconds:8) {
                owner.tick(); worker.tick()
                return ready()
            }
        }
        func disconnect() async throws {
            owner.connectionLost("fixture")
            try await wait("restore offline") { !worker.online && worker.trustedMode }
        }
        func resume(_ name: String, revision: UUID) async throws {
            worker.stop()
            try await wait("restore stopped") { !owner.online }
            let path = dir.appendingPathComponent(name)
            try snapshot("restore",copy,path)
            let url = path.appendingPathComponent("events.sqlite")
            let db = try HistoryStore(url:url)
            guard try db.pendingJobs(in:scope) == [task:revision] else { throw Problem("还原后待发版本改变") }
            worker = Peer(store:store,historyURL:url)
            worker.testing = true
            try await worker.joinTrusted(owner.trustedAddress)
            try await waitFor("binding") { owner.lifecycleBinding != nil && worker.lifecycleBinding != nil }
            guard worker.topic == topic, owner.topic == topic, worker.intake.isEmpty, worker.waking == nil,
                  worker.jobs.count == 2, owner.jobs.count == 2 else { throw Problem("未恢复原绑定或重新开启接单") }
        }
        func reject(_ kind: String, _ args: [String:String], _ stage: String, reason: String = "同步冲突") throws {
            // Submit synchronously to exercise the window between local rebind
            // and delivery of the first reply from the remote peer.
            let fields = args.merging(["taskId":task.uuidString]) { _,new in new }
            let packet = Packet(id:UUID(),kind:kind,text:String(decoding:try JSONEncoder().encode(fields),as:UTF8.self),topic:topic)
            var denied = false
            worker.submit(packet) { ok,message in denied = !ok && message.contains(reason) }
            guard denied else { throw Problem("\(stage) 未按预期拦截 \(kind)") }
        }

        try await owner.hostTrusted("127.0.0.1")
        try await wait("restore host") { !owner.trustedAddress.isEmpty }
        try await worker.joinTrusted(owner.trustedAddress)
        try await wait("restore peers") { owner.online && worker.online }
        try owner.bind(topic)
        try worker.bind(topic)
        try await waitFor("initial") { owner.lifecycleBinding != nil && worker.lifecycleBinding != nil }
        worker.setIntake(.development,enabled:true,version:worker.intakeVersion)
        for id in [task,control] {
            _ = try await call(owner,"dev_submit",id,["repository":repo,"text":"restore"])
            try worker.decide(worker.jobs.first { $0.id == id }!,approve:true)
            _ = try await call(worker,"dev_claim",id,["repository":repo])
        }
        try await waitFor("claims") {
            worker.pendingSync.isEmpty && owner.jobs.count == 2 && owner.jobs.allSatisfy { $0.state == .claimed }
        }
        try await disconnect()
        let early = ["phase":"developing","message":"offline"]
        let first = try await call(worker,"dev_progress",task,early)
        let original = try HistoryStore(url:source)
        guard let revision = try original.pendingJobs(in:scope)[task], first.progress?.seq == 1,
              try await call(worker,"dev_progress",task,early) == first,
              try original.pendingJobs(in:scope) == [task:revision] else { throw Problem("离线进度未去重") }
        worker.stop()
        try snapshot("create",source,copy)

        for pass in ["first","duplicate"] {
            try await resume(pass,revision:revision)
            try await waitFor(pass) { worker.pendingSync.isEmpty && owner.pendingSync.isEmpty }
            let confirmed = try owner.historyStore().jobs(in:scope).filter { $0.id == task }
            guard confirmed.count == 1, confirmed.first?.progress == first.progress,
                  try worker.historyStore().pendingJobs(in:scope).isEmpty,
                  owner.syncConflicts.isEmpty, worker.syncConflicts.isEmpty,
                  worker.needsReview.contains(task) else { throw Problem("重复补发改变原单或回执") }
        }
        let newer = try await call(worker,"dev_progress",task,["phase":"testing","message":"confirmed"])
        try await waitFor("newer") { worker.pendingSync.isEmpty }
        guard newer.progress?.seq == 2, let latest = owner.jobs.first(where:{ $0.id == task }),
              latest.progress == newer.progress else { throw Problem("新进度未确认") }

        try await resume("stale",revision:revision)
        try await waitFor("conflict") { worker.syncConflicts.contains(task) && owner.syncConflicts.contains(task) }
        let restored = try worker.historyStore()
        func unchanged() throws {
            guard try restored.pendingJobs(in:scope)[task] == revision,
                  try restored.jobs(in:scope).first(where:{ $0.id == task }) == first,
                  try owner.historyStore().jobs(in:scope).first(where:{ $0.id == task }) == latest
            else { throw Problem("冲突时改写了原记录") }
        }
        try unchanged()
        for node in [owner,worker] {
            guard node.inbox.first(where:{ $0.id == task })?.sync == .conflict else { throw Problem("缺少冲突提示") }
        }
        let changed = ["phase":"testing","message":"stale"]
        try reject("dev_progress",changed,"同步冲突后")
        try reject("dev_block",["text":"stale"],"同步冲突后")
        try reject("dev_report",["prURL":"https://github.com/fixture/project/pull/1",
                                 "headSHA":String(repeating:"b",count:40),"tests":"fixture"],"同步冲突后")
        guard try await call(worker,"dev_status",task,[:]) == first else { throw Problem("冲突原单不可读") }
        try worker.bind(topic)
        guard worker.inbox.first(where:{ $0.id == task })?.summary["replaying"] == "true" else {
            throw Problem("重绑未标明正在补发")
        }
        try reject("dev_progress",changed,"重绑回执前",reason:"正在补发")
        try await waitFor("conflict after rebind") { worker.syncConflicts.contains(task) }
        try await disconnect()
        try reject("dev_progress",changed,"冲突断线后",reason:"断线前本机已领取")
        let unaffected = try await call(worker,"dev_progress",control,early)
        guard unaffected.progress?.seq == 1, try restored.pendingJobs(in:scope)[control] != nil else {
            throw Problem("另一张单被错误拦截")
        }
        try unchanged()
        print("PASS trusted restore · \(task.uuidString.prefix(8)) · offline 1, replay twice, confirmed 2, stale conflict, rebind and independent work")
    }
}
