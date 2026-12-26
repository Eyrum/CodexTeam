import CryptoKit
import Foundation

extension InviteLoopback {
    static func runSnapshot(_ action: String, _ input: URL, _ output: URL? = nil,
                            script: String = "history_snapshot.py") throws {
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath:"/usr/bin/env")
        tool.arguments = ["python3","-B",script,action,input.path] + (output.map { [$0.path] } ?? [])
        try tool.run()
        tool.waitUntilExit()
        guard tool.terminationStatus == 0 else { throw Problem("snapshot \(action)") }
    }

    // Use the same backup and restore commands as the operator. All writes to
    // application records go through Peer, never through SQL test fixtures.
    static func checkRestore() async throws {
        let dir = Bridge.folder.appendingPathComponent("trusted-restore")
        let source = dir.appendingPathComponent("worker.sqlite")
        let copy = dir.appendingPathComponent("backup")
        let key = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        let store = TestKeyStore(key:key)
        let ownerStore = TestKeyStore(key:key)
        let ownerURL = dir.appendingPathComponent("owner.sqlite")
        var owner = Peer(store:ownerStore,historyURL:ownerURL)
        var worker = Peer(store:store,historyURL:source)
        owner.testing = true
        worker.testing = true
        defer { worker.stop(); owner.stop() }
        let topic = try Topic("recovery","progress")
        let scope = topic.scope(key:key)
        let task: UUID, control = UUID()
        let plan = try DevPlan(title:"conflict recovery",topic:topic)
        let repo = "fixture/project"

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
            try runSnapshot("restore",copy,path)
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
        try owner.historyStore().createPlan(plan)
        guard let target = owner.planTarget else { throw Problem("缺少分工连接") }
        var delivered = false
        try owner.assign(to:target,plan:plan,repository:repo,text:"restore") { ok,_ in delivered = ok }
        try await waitFor("assigned") { delivered }
        guard let assigned = owner.jobs.first else { throw Problem("缺少分工原单") }
        task = assigned.id
        _ = try await call(owner,"dev_submit",control,["repository":repo,"text":"restore"])
        for id in [task,control] {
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
        try runSnapshot("create",source,copy)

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
        func decide(_ node: Peer, _ action: DevLifecycle.Action) throws {
            guard let item = node.jobs.first(where:{ $0.id == task }), let binding = node.lifecycleBinding else {
                throw Problem("未恢复原单和连接")
            }
            try node.confirmLifecycle(action,job:item,binding:binding,note:"fixture")
        }
        func progress(_ db: HistoryStore) throws -> DevPlan.Progress {
            .init(children:try db.children(of:plan),conflicts:[])
        }
        try decide(worker,.complete)
        try await waitFor("complete") { worker.pendingSync.isEmpty }
        try decide(owner,.accept)
        try await waitFor("accepted") { owner.pendingSync.isEmpty }
        try decide(owner,.close)
        try await waitFor("closed") { owner.pendingSync.isEmpty }
        guard newer.progress?.seq == 2, let latest = owner.jobs.first(where:{ $0.id == task }),
              latest.progress == newer.progress, latest.closed == true,
              try progress(owner.historyStore()).accepted == 1 else { throw Problem("新进度或关闭未确认") }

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
        guard owner.pendingSync.isEmpty else { throw Problem("接收方不应有待发版本") }
        try owner.bind(topic)
        guard owner.syncConflicts == [task], owner.syncBlocksEdits(task), !owner.syncBlocksEdits(control) else {
            throw Problem("无待发版本的接收方重绑后丢失冲突")
        }
        try await waitFor("owner rebind") { owner.lifecycleBinding != nil && worker.lifecycleBinding != nil }
        do {
            _ = try await call(owner,"dev_status",task,[:])
            throw Problem("刷新时接受了过期进度")
        } catch let error as Problem where error.localizedDescription.contains("开发单进度冲突") {}
        guard owner.syncConflicts == [task] else { throw Problem("旧记录清除了冲突") }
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

        // No live Peer can supply a warning here. The coordinator has no
        // outgoing revision and the correct worker has nothing left to replay.
        owner.stop()
        worker.stop()
        func disputed(_ db: HistoryStore) throws {
            let state = try progress(db)
            guard state.accepted == 0, state.total == 1, state.pendingCount == 0, state.exceptions == 1,
                  state.children.first?.conflict == true, try db.pendingJobs(in:scope).isEmpty else {
                throw Problem("离线分工表误计冲突单")
            }
            do {
                try db.setArchived(true,plan:plan)
                throw Problem("冲突未解除时允许归档")
            } catch let error as Problem where error.localizedDescription == "请先核对同步冲突" {}
        }
        try disputed(HistoryStore(url:ownerURL))
        let saved = dir.appendingPathComponent("owner-copy")
        let reopened = dir.appendingPathComponent("owner-restored")
        try runSnapshot("create",ownerURL,saved)
        try runSnapshot("restore",saved,reopened)
        let url = reopened.appendingPathComponent("events.sqlite")
        let db = try HistoryStore(url:url)
        try disputed(db)
        owner = Peer(store:ownerStore,historyURL:url)
        worker = Peer(store:store,historyURL:dir.appendingPathComponent("duplicate/events.sqlite"))
        owner.testing = true
        worker.testing = true
        try await owner.hostTrusted("127.0.0.1")
        try await wait("reopened owner") { !owner.trustedAddress.isEmpty }
        try await worker.joinTrusted(owner.trustedAddress)
        try await waitFor("reopened") { owner.lifecycleBinding != nil && worker.lifecycleBinding != nil }
        guard owner.syncConflicts == [task], worker.syncConflicts.isEmpty, worker.pendingSync.isEmpty,
              owner.removalImpact?.unsynced == 1, owner.inbox.first(where:{ $0.id == task })?.sync == .conflict
        else { throw Problem("重启后冲突状态不匹配") }
        try owner.bind(nil)
        try owner.bind(Topic("recovery","other"))
        guard owner.jobs.isEmpty, owner.syncConflicts.isEmpty else { throw Problem("冲突跨主题显示") }
        try owner.bind(nil)
        try owner.bind(topic)
        try await waitFor("original scope") { owner.lifecycleBinding != nil && worker.lifecycleBinding != nil }
        guard owner.syncConflicts == [task], try await call(owner,"dev_status",task,[:]) == latest,
              owner.syncConflicts.isEmpty, try progress(HistoryStore(url:url)).accepted == 1,
              try db.pendingJobs(in:scope).isEmpty else { throw Problem("原设备核对后未恢复验收") }
        try db.setArchived(true,plan:plan)
        try disputed(HistoryStore(url:ownerURL))
        print("PASS inbound conflict · \(task.uuidString.prefix(8)) · no outbox · rebind, offline, backup, restart, scope · accepted 1 → 0 → 1")
    }
}
