import CryptoKit
import Foundation

// One coordinator process shares a temporary history across its connections.
// Each member process has one connection, one key and a separate database.
@MainActor final class TeamAcceptance {
    private let peers: [Peer]
    private let stores: [TestKeyStore]
    private let coordinator: Bool
    private let mode: String
    private let folder: URL
    private let receipts: URL
    private let historyURL: URL
    private let topic: Topic
    private let repository = "fixture/team"
    private let count: Int
    private let slot: Int
    private var session: TeamSession?
    private var role: String { coordinator ? "协调者" : "成员 \(slot)" }
    private var address: URL { folder.appendingPathComponent("listener-\(slot)") }

    // Both ends derive the fixture locally. No job ID or sibling data is sent
    // over the test channel.
    private struct Step {
        let member: Int
        let round: Int
        var interrupt: Bool { round == 0 && member == 1 }
        var result: DevJob.State { interrupt ? .cancelled : (round == 1 ? .rejected : .completed) }
        var text: String { "验收样例 M\(member)-\(round)" }
    }
    private var steps: [Step] {
        (1...count).map { Step(member:$0,round:0) }
            + [Step(member:2,round:1),Step(member:count > 2 ? 3 : 1,round:2)]
    }

    init() throws {
        let args = CommandLine.arguments
        guard let output = ProcessInfo.processInfo.environment["TEAM_RECEIPTS"], !output.isEmpty,
              args.count == 6, ["local","bonjour","lan"].contains(args[2]),
              let n = Int(args[4]), (2...4).contains(n), let index = Int(args[5]),
              args[1] == "coordinator" ? index == 0 : (1...n).contains(index) else {
            throw Problem("多人验收参数无效")
        }
        coordinator = args[1] == "coordinator"
        mode = args[2]
        folder = URL(fileURLWithPath:args[3],isDirectory:true)
        receipts = URL(fileURLWithPath:output,isDirectory:true)
        topic = try Topic("CodexTeam","team-" + AppVersion.build)
        count = n
        slot = index
        historyURL = folder.appendingPathComponent(UUID().uuidString + ".sqlite")
        var connections = [Peer](), keys = Set<Data>(), memory = [TestKeyStore]()
        for i in 1...(coordinator ? count : 1) {
            guard let line = readLine(), let key = Data(base64Encoded:line), key.count == 32,
                  keys.insert(key).inserted else { throw Problem("验收码无效或重复") }
            let store = TestKeyStore(key:key)
            memory.append(store)
            let peer = Peer(member:i,store:store,historyURL:historyURL,quota:ModelQuota(limit:0))
            peer.testing = mode == "local"
            connections.append(peer)
        }
        peers = connections
        stores = memory
    }

    private func log(_ text: String) {
        print("[\(role)] \(text)")
        fflush(nil)
    }

    private func wait(_ label: String, connecting: Bool = false, until condition: () -> Bool) async throws {
        let timeout: Double = connecting && mode == "lan" ? 180 : 30
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !condition() {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw Problem("等待超时 · " + label) }
            for peer in peers {
                guard peer.syncConflicts.isEmpty else { throw Problem("同步冲突 · " + label) }
                peer.tick()
            }
            try await Task.sleep(for:.milliseconds(40))
        }
    }

    private func connect() async throws -> UUID {
        log("\(RuntimeInfo.local.label) · \(mode) · 等待连接")
        if coordinator {
            for peer in peers {
                try await peer.hostTrusted(mode == "local" ? "127.0.0.1" : "0.0.0.0")
                try await wait("启动监听") { !peer.trustedAddress.isEmpty }
                if mode == "local" {
                    let file = folder.appendingPathComponent("listener-\(peer.member)")
                    try Data(peer.trustedAddress.utf8).write(to:file,options:.atomic)
                }
            }
        } else if mode == "local" {
            try await wait("本机地址") { FileManager.default.fileExists(atPath:address.path) }
            try await peers[0].joinTrusted(String(contentsOf:address,encoding:.utf8))
        } else {
            try await peers[0].findTrusted()
        }
        try await wait("全部连接",connecting:true) { peers.allSatisfy(\.online) }
        for peer in peers { try peer.bind(topic) }
        try await wait("绑定测试主题",connecting:true) { peers.allSatisfy { $0.planTarget != nil } }
        guard peers.allSatisfy({ $0.trustedMode && $0.remoteInfo == RuntimeInfo.local &&
            $0.jobs.isEmpty && $0.intake.isEmpty && (mode != "lan" || ($0.usesLAN && PairAcceptance.native)) })
        else { throw Problem("构建、测试主题或物理局域网条件不符") }
        // Use one random per-run nonce for the comparison only. Pairwise
        // transport keys remain independent, including for two guests on one Mac.
        if coordinator {
            // Public receipt ID is independent of the private boot comparison.
            let run = UUID()
            let nonce = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
            let local = try PairAcceptance.bootTag(key:nonce)
            for peer in peers {
                peer.checkpoint("receipt-\(mode)",value:run.uuidString)
                peer.checkpoint("boot",value:local)
                peer.checkpoint("run",value:nonce.base64EncodedString())
            }
            try await wait("核对所有成员") { peers.allSatisfy { $0.checkpoints["boot"] != nil } }
            var remotes = [Int:String]()
            for peer in peers {
                guard let tag = peer.checkpoints["boot"],
                      peer.checkpoints["slot"] == "\(count)-\(peer.member)" else { throw Problem("成员编号或系统核对错误") }
                remotes[peer.member] = tag
            }
            session = try TeamSession(count:count,slot:slot,lan:mode == "lan",nonce:nonce,local:local,remotes:remotes)
            return run
        } else {
            let peer = peers[0]
            try await wait("核对启动会话") { peer.checkpoints["run"] != nil }
            guard let run = UUID(uuidString:peer.checkpoints["receipt-\(mode)"] ?? ""),
                  let host = peer.checkpoints["boot"],
                  let nonce = Data(base64Encoded:peer.checkpoints["run"] ?? ""), nonce.count == 32
            else { throw Problem("缺少本次核对值") }
            let local = try PairAcceptance.bootTag(key:nonce)
            session = try TeamSession(count:count,slot:slot,lan:mode == "lan",nonce:nonce,local:local,remotes:[0:host])
            peer.setIntake(.development,enabled:true,version:peer.intakeVersion)
            peer.checkpoint("slot",value:"\(count)-\(slot)")
            peer.checkpoint("boot",value:local)
            return run
        }
    }

    private func decide(_ action: DevLifecycle.Action, on peer: Peer) throws {
        guard let binding = peer.lifecycleBinding, let job = peer.jobs.first else { throw Problem("原单或绑定失效") }
        try peer.confirmLifecycle(action,job:job,binding:binding,note:action == .cancel ? "核对中断，交接样例" : "样例核对完成")
    }

    private func verifyReconnect(_ peer: Peer, previous: DevPlan.Target, phase: TeamSession.Phase) async throws {
        guard let session, let target = peer.planTarget, target.binding != previous.binding,
              target.scope == previous.scope, target.topic == topic, target.alias == previous.alias,
              peer.remoteInfo == RuntimeInfo.local, peer.canRetry, peer.intake.isEmpty, peer.waking == nil,
              peer.remaining == 0, mode != "lan" || (peer.usesLAN && PairAcceptance.native) else {
            throw Problem("重连后设备、主题、备注、接单权限或网络不符")
        }
        // With two members, both interruptions happen on slot 1. A second
        // check must never consume the progress checkpoint from that peer.
        let name = "boot-" + phase.rawValue
        let local = try PairAcceptance.bootTag(key:session.nonce)
        peer.checkpoint(name,value:local)
        try await wait("重连启动会话") { peer.checkpoints[name] != nil || peer.planTarget != target }
        guard peer.planTarget == target, mode != "lan" || peer.usesLAN else {
            throw Problem("复核启动会话时连接已变化")
        }
        try session.confirm(phase,peer:coordinator ? peer.member : 0,local:local,remote:peer.checkpoints[name])
        let label = phase == .progress ? "进度补发" : "验收回执"
        log("\(label) · 成员 \(phase.member(count:count)) · 重连启动会话一致")
    }

    private func memberRecovery(_ peer: Peer, job: DevJob) async throws {
        try await wait("领取回执") { peer.pendingSync.isEmpty }
        guard let previous = peer.planTarget, peer.jobs.first?.state == .claimed else { throw Problem("领取未确认") }
        peer.checkpoint("claimed",value:"ok")
        try await wait("单成员中断") { !peer.online }
        guard peer.trustedMode, peer.jobs.isEmpty, peer.planTarget == nil, peer.intake.isEmpty else {
            throw Problem("中断后仍有活动绑定或接单权限")
        }
        // No tick until the offline writes and the durable outbox have been checked.
        for (phase,seq) in [("developing",1),("testing",2),("testing",2)] {
            let fields = ["taskId":job.id.uuidString,"phase":phase,"message":"离线演练 " + phase]
            let data = try JSONEncoder().encode(fields)
            let msg = Packet(id:UUID(),kind:"dev_progress",text:String(decoding:data,as:UTF8.self),topic:topic)
            let (ok,response) = await withCheckedContinuation { c in peer.submit(msg) { c.resume(returning:($0,$1)) } }
            guard ok, !peer.online, let saved = try JSONSerialization.jsonObject(with:Data(response.utf8)) as? [String:Any],
                  saved["syncPending"] as? Bool == true, let progress = saved["progress"] as? [String:Any],
                  progress["phase"] as? String == phase, progress["seq"] as? Int == seq else {
                throw Problem("离线进度未入队或序号错误")
            }
        }
        let db = try HistoryStore(url:historyURL)
        let queue = try db.pendingJobs(in:previous.scope)
        let saved = try db.jobs(in:previous.scope)
        guard queue.count == 1, queue[job.id] != nil, saved.map(\.id) == [job.id],
              saved[0].progress?.seq == 2, saved[0].progress?.phase == "testing" else {
            throw Problem("重复离线进度未合并")
        }
        try await wait("进度补发回执") { peer.planTarget != nil && peer.pendingSync.isEmpty }
        try await verifyReconnect(peer,previous:previous,phase:.progress)
        guard try db.pendingJobs(in:previous.scope).isEmpty, peer.jobs == saved,
              peer.inbox.first?.attention == .checkExecution else { throw Problem("原单或执行核对提醒丢失") }
        log("\(job.id.uuidString.prefix(8)) · 离线进度 1、2、2 · 补发后待同步 0 · 待核对执行")
        peer.checkpoint("replayed",value:"ok")
        try await wait("协调者核对补发") { peer.checkpoints["verified"] == "ok" }
        try decide(.cancel,on:peer)
    }

    private func memberRun(_ peer: Peer, run: UUID) async throws {
        let mine = steps.filter { $0.member == slot }
        for (index,step) in mine.enumerated() {
            try await wait("等待本人第 \(index+1) 单") { peer.jobs.count > index && peer.pendingSync.isEmpty }
            guard peer.jobs.count == index+1, let job = peer.jobs.first, job.incoming,
                  job.text == step.text, job.repository == repository, job.state == .pending,
                  peer.inbox.first?.attention == .reviewRequest else { throw Problem("任务内容或审批状态不符") }
            guard let binding = peer.planTarget else { throw Problem("批准前连接失效") }
            try peer.decide(job,approve:step.result != .rejected)
            if step.result != .rejected {
                let data = try JSONEncoder().encode(["taskId":job.id.uuidString,"repository":repository])
                let msg = Packet(id:UUID(),kind:"dev_claim",text:String(decoding:data,as:UTF8.self),topic:topic)
                let ok = await withCheckedContinuation { c in peer.submit(msg) { ok,_ in c.resume(returning:ok) } }
                guard ok else { throw Problem("领取失败") }
                if step.interrupt { try await memberRecovery(peer,job:job) }
                else {
                    if step.round == 0 {
                        try await wait("等待交付演练") { peer.checkpoints["deliver"] == "ok" }
                    }
                    try decide(.complete,on:peer)
                }
            }
            if step.round == 2 {
                try await wait("接续单重连") {
                    peer.planTarget != nil && peer.planTarget?.binding != binding.binding && peer.jobs.first?.accepted == true
                }
                try await verifyReconnect(peer,previous:binding,phase:.acceptance)
            }
            try await wait("关闭回执") { peer.jobs.first?.closed == true && peer.pendingSync.isEmpty }
            guard let closed = peer.jobs.first, closed.id == job.id, (closed.accepted == true) == (step.result == .completed),
                  closed.state == step.result else { throw Problem("关闭结果不符") }
            if step.interrupt && index+1 < mine.count { peer.setIntake(.development,enabled:true,version:peer.intakeVersion) }
            peer.checkpoint("closed-\(step.round)",value:"ok")
            log("\(job.id.uuidString.prefix(8)) · \(closed.state.label) · 已关闭")
        }
        peer.setIntake(.development,enabled:false,version:peer.intakeVersion)
        guard try peer.historyStore().plans().isEmpty, peer.memberAlias.isEmpty,
              peer.jobs.map(\.text) == mine.reversed().map(\.text),
              peer.inbox.allSatisfy({ $0.attention == nil && $0.sync == nil }) else { throw Problem("成员隔离或待办核对失败") }
        guard let target = peer.planTarget else { throw Problem("核对摘要前已断开") }
        let digest = try PairAcceptance.digest(peer.jobs)
        peer.checkpoint("digest",value:digest)
        var responders = [Int]()
        if slot != TeamSession.Phase.acceptance.member(count:count) {
            try await wait("其他成员等待验收回执") { peer.checkpoints["during-ack"] == "check" }
            let db = try peer.historyStore()
            guard peer.planTarget == target, peer.pendingSync.isEmpty, peer.syncConflicts.isEmpty,
                  peer.jobs.allSatisfy({ $0.closed == true }),
                  try db.jobs(in:target.scope) == peer.jobs, try db.pendingJobs(in:target.scope).isEmpty,
                  try PairAcceptance.digest(peer.jobs) == digest else {
                throw Problem("其他成员等待验收回执期间本端绑定或已关闭单据变化")
            }
            peer.checkpoint("during-ack",value:digest)
            responders.append(slot)
        }
        try await wait("汇总确认") { peer.checkpoints["summary"] == "ok" }
        peer.checkpoint("done",value:"ok")
        if slot != count {
            try await wait("其他成员退出后复核") { peer.checkpoints["remaining"] == "check" }
            guard peer.planTarget == target, try PairAcceptance.digest(peer.jobs) == digest else {
                throw Problem("其他成员退出影响本机绑定或单据")
            }
            peer.checkpoint("retained",value:digest)
        }
        try await wait("协调者结束") { !peer.online && !peer.trustedMode }
        if slot == count {
            try await peer.revokeTrust(confirming:peer.removalConfirmation)
            guard (try? await stores[0].load()) == nil, peer.removalImpact == nil, peer.jobs.isEmpty else {
                throw Problem("退出后临时信任或历史核对失败")
            }
        }
        let db = try HistoryStore(url:historyURL)
        let old = try db.jobs(in:target.scope)
        guard try PairAcceptance.digest(old) == digest else { throw Problem("断开后原分区单据变化") }
        if slot == count { log("已撤销本机临时信任 · 原分区保留 \(old.count) 单") }
        guard let session else { throw Problem("待验 · 缺少启动会话记录") }
        try TeamReceipt(run:run,mode:mode,count:count,slot:slot,reconnects:session.verified,
                        ackResponders:responders,
                        jobs:old.reversed().map { .init(member:slot,job:$0) },
                        pending:db.pendingJobs(in:target.scope).count,
                        exitCheck:slot == count ? .trustRemoved : .bindingRetained,summary:nil).saveLive(in:receipts)
        log("PASS \(mode == "lan" ? "多机局域网" : "同机多进程（非多机）") · 本人 \(mine.count) 单 · 待办 0 · 待同步 0")
    }

    private func checkExit(plan: DevPlan, history: [DevPlan.Child]) async throws -> (departed: Int, retained: [Int]) {
        let leaving = peers[count-1], store = stores[count-1]
        let remaining = peers.dropLast()
        let bindings = remaining.compactMap(\.planTarget)
        guard bindings.count == count-1, let old = leaving.planTarget,
              leaving.removalImpact == .init(open:0,unsynced:0,affected:0) else { throw Problem("退出前仍有待处理的开发单") }
        try await leaving.revokeTrust(confirming:leaving.removalConfirmation)
        guard (try? await store.load()) == nil, !leaving.online, !leaving.trustedMode, leaving.planTarget == nil,
              leaving.jobs.isEmpty, leaving.memberAlias.isEmpty else { throw Problem("退出后原连接或信任残留") }

        // Exercise a different device entirely on loopback, even in a LAN run.
        // No new credential or member data is passed to any of the participants.
        let key = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        try await store.save(key)
        let replacement = Peer(store:SessionKey(data:key),historyURL:folder.appendingPathComponent("replacement.sqlite"),
                               quota:ModelQuota(limit:0))
        replacement.testing = true
        leaving.testing = true
        defer { replacement.stop(); leaving.stop() }
        try await leaving.hostTrusted("127.0.0.1")
        try await wait("本机替代节点监听") { !leaving.trustedAddress.isEmpty }
        try await replacement.joinTrusted(leaving.trustedAddress)
        try await wait("本机替代节点连接") { leaving.online && replacement.online }
        guard leaving.topic == nil, replacement.topic == nil else { throw Problem("替代节点继承旧主题") }
        try leaving.bind(topic)
        try replacement.bind(topic)
        try await wait("替代节点绑定同名主题") { leaving.planTarget != nil && replacement.planTarget != nil }
        guard let target = leaving.planTarget, target.scope != old.scope, target.alias.isEmpty,
              leaving.jobs.isEmpty, replacement.jobs.isEmpty, try replacement.historyStore().plans().isEmpty,
              !history.contains(where:{ $0.matches(target) }) else { throw Problem("替代节点继承原成员记录") }
        let db = try HistoryStore(url:historyURL)
        // Restore first so an archived-plan refusal cannot hide an ownership bug.
        let restored = try db.setArchived(false,plan:plan)
        do {
            try db.checkAssignment(restored,target:target,replacing:nil)
            throw Problem("旧父任务允许分派给替代节点")
        } catch let error as Problem where error.localizedDescription == "原成员的可信设备已变化，请核对分工" {}
        let archived = try db.setArchived(true,plan:restored)
        guard try db.children(of:archived) == history else { throw Problem("退出后交接历史变化") }
        try await leaving.revokeTrust(confirming:leaving.removalConfirmation)
        for peer in remaining { peer.checkpoint("remaining",value:"check") }
        try await wait("退出后其余成员回执") { remaining.allSatisfy { $0.checkpoints["retained"] != nil } }
        guard remaining.compactMap(\.planTarget) == bindings,
              try remaining.allSatisfy({ try PairAcceptance.digest($0.jobs) == $0.checkpoints["retained"] }) else {
            throw Problem("退出影响其他连接或单据")
        }
        log("成员 \(count) 退出 · 其余 \(bindings.count) 条连接复核通过 · 本机模拟替换设备隔离 · 历史 \(history.count) 条")
        return (leaving.member,bindings.map(\.member))
    }

    private func coordinatorRun(run: UUID) async throws {
        let db = try peers[0].historyStore()
        let plan = try DevPlan(title:"仅协调者可见",topic:topic)
        try db.createPlan(plan)
        var beforeACK: Int?
        var responders = [Int]()
        func progress() throws -> DevPlan.Progress {
            .init(children:try db.children(of:plan),conflicts:Set(peers.flatMap(\.syncConflicts)))
        }
        func finish(_ batch: [Step], round: Int) async throws {
            try await wait("接收任务结果") {
                batch.allSatisfy { step in
                    peers[step.member-1].jobs.first?.state == step.result
                }
            }
            let ready = try progress()
            guard ready.total == count, ready.awaitingReview == batch.filter({ $0.result == .completed }).count,
                  ready.chains[0].history.count == round else { throw Problem("交接进度错误") }
            for step in batch {
                let peer = peers[step.member-1]
                let review = step.result == .completed
                guard let previous = peer.planTarget,
                      let current = ready.chains.first(where:{ $0.current.id == peer.jobs.first?.id })?.current,
                      ready.reminder(for:current,connected:true,archived:false) == .inbox(review ? .reviewDelivery : .close)
                else { throw Problem("当前单提醒错误") }
                if review { try decide(.accept,on:peer) }
                guard try progress().accepted == ready.accepted else { throw Problem("回执到达前误计验收") }
                if round == 2 {
                    // Stay on the main actor from acceptance through disconnect, before the ACK is processed.
                    guard let revision = peer.pendingSync[current.id] else { throw Problem("缺少待确认的验收") }
                    let others = peers.filter { $0 !== peer }
                    let bindings = others.compactMap(\.planTarget)
                    let closed = others.map(\.jobs)
                    func checkOthers() throws {
                        guard bindings.count == count-1, others.compactMap(\.planTarget) == bindings,
                              others.map(\.jobs) == closed else { throw Problem("未中断成员的绑定或单据变化") }
                        for (other,target) in zip(others,bindings) {
                            guard !other.jobs.isEmpty, other.jobs.allSatisfy({ $0.closed == true }),
                                  other.pendingSync.isEmpty, other.syncConflicts.isEmpty,
                                  try db.jobs(in:target.scope) == other.jobs, try db.pendingJobs(in:target.scope).isEmpty
                            else { throw Problem("未中断成员的已关闭单据或回执不符") }
                        }
                    }
                    try checkOthers()
                    peer.holdTestReconnect = true
                    peer.connectionLost("验收回执前中断")
                    let pending = try progress()
                    beforeACK = pending.accepted
                    guard pending.accepted == count-1, let latest = pending.chains.first?.current,
                          latest.id == current.id, latest.pending,
                          latest.job.accepted == true else { throw Problem("断线后验收计数错误") }
                    // Require a fresh response while the interrupted listener is still held.
                    for other in others { other.checkpoint("during-ack",value:"check") }
                    try await wait("未中断成员复核") { others.allSatisfy { $0.checkpoints["during-ack"] != nil } }
                    try checkOthers()
                    // Disconnect clears the live queue. Compare the original durable revision.
                    guard !peer.online, peer.planTarget == nil,
                          try db.pendingJobs(in:previous.scope)[current.id] == revision
                    else { throw Problem("中断期间原验收回执状态变化") }
                    for other in others {
                        guard try PairAcceptance.digest(other.jobs) == other.checkpoints["during-ack"]
                        else { throw Problem("验收回执中断期间其他成员核对失败") }
                        responders.append(other.member)
                    }
                    peer.holdTestReconnect = false
                    try await wait("恢复验收回执") { peer.planTarget != nil && peer.pendingSync.isEmpty }
                    try await verifyReconnect(peer,previous:previous,phase:.acceptance)
                    try checkOthers()
                    log("验收回执恢复 · 其余 \(others.count) 条原连接在线 · 已关闭单据与两端回执一致")
                    guard try progress().accepted == count, peer.jobs.first?.id == current.id,
                          peer.inbox.first?.attention == .close else { throw Problem("验收补发失败") }
                    log("验收回执前中断 · \(current.id.uuidString.prefix(8)) · 恢复前 \(count-1)/\(count) · 回执后 \(count)/\(count)")
                }
            }
            try await wait("验收回执") { peers.allSatisfy { $0.pendingSync.isEmpty } }
            for step in batch { try decide(.close,on:peers[step.member-1]) }
            try await wait("双方关闭") {
                batch.allSatisfy { step in
                    let peer = peers[step.member-1]
                    return peer.pendingSync.isEmpty && peer.checkpoints["closed-\(round)"] == "ok"
                }
            }
        }
        for peer in peers {
            guard let target = peer.planTarget else { throw Problem("连接失效") }
            try peer.renameMember("本机备注 \(peer.member)",target:target)
        }
        guard Set(peers.compactMap { $0.planTarget?.scope }).count == count else { throw Problem("成员未隔离") }
        for round in 0...2 {
            let batch = steps.filter { $0.round == round }
            let source = try round == 0 ? nil : progress().chains[0].current
            var delivered = [Int:Bool]()
            for step in batch {
                let peer = peers[step.member-1]
                guard let target = peer.planTarget else { throw Problem("可信成员已变化") }
                try peer.assign(to:target,plan:plan,repository:repository,text:step.text,replacing:source) { ok,_ in
                    delivered[step.member] = ok
                }
            }
            try await wait("第 \(round) 轮送达") { delivered.count == batch.count }
            guard delivered.values.allSatisfy({ $0 }) else { throw Problem("开发单未送达") }
            if round == 0 {
                let first = peers[0]
                try await wait("原单领取确认") { first.checkpoints["claimed"] == "ok" }
                guard let previous = first.planTarget, let original = first.jobs.first, original.state == .claimed else {
                    throw Problem("中断前原单未领取")
                }
                let others = peers.dropFirst().map(\.planTarget)
                first.holdTestReconnect = true
                try first.interruptAcceptanceTransport()
                try await wait("单成员连接中断") { !first.online && first.planTarget == nil }
                for peer in peers.dropFirst() { peer.checkpoint("deliver",value:"ok") }
                try await finish(batch.filter { !$0.interrupt },round:round)
                let partial = try progress()
                let child = partial.chains[0].current
                guard first.planTarget == nil, !first.online, child.job == original,
                      partial.reminder(for:child,connected:false,archived:false) == .reconnect,
                      partial.accepted == count-1, peers.dropFirst().map(\.planTarget) == others else {
                    throw Problem("单成员中断影响其他成员或原单")
                }
                log("成员 1 离线 · 其他成员已交付并关闭 · 已验收 \(partial.accepted)/\(count)")
                first.holdTestReconnect = false
                try await wait("原单重连") { first.planTarget != nil }
                try await verifyReconnect(first,previous:previous,phase:.progress)
                try await wait("原单补发") { first.checkpoints["replayed"] == "ok" }
                guard first.jobs.map(\.id) == [original.id], first.needsReview.contains(original.id),
                      first.jobs[0].progress?.seq == 2, first.jobs[0].progress?.phase == "testing",
                      first.jobs[0].progress?.message == "离线演练 testing" else { throw Problem("补发进度或原单不符") }
                first.checkpoint("verified",value:"ok")
                try await finish(batch.filter(\.interrupt),round:round)
            } else {
                try await finish(batch,round:round)
            }
            let saved = try progress()
            let reminders = saved.chains.compactMap { saved.reminder(for:$0.current,connected:true,archived:false) }
            guard saved.accepted == (round == 2 ? count : count-1), saved.children.count == count+round,
                  reminders == (round == 2 ? [] : [.handoff]) else { throw Problem("回执、待办或交接份额不符") }
            log("交接 \(round) 次 · 已验收 \(saved.accepted)/\(count) · 历史 \(saved.children.count) · 待处理 \(reminders.count)")
        }
        let archived = try db.setArchived(true,plan:plan)
        let reopened = try HistoryStore(url:historyURL)
        let saved = DevPlan.Progress(children:try reopened.children(of:archived),conflicts:[])
        let chain = saved.chains[0]
        let ids = (chain.history + [chain.current]).map(\.id)
        guard try reopened.plans() == [archived], archived.archived, saved.accepted == count, saved.total == count,
              chain.history.map(\.member) == [1,2], chain.current.member == steps.last?.member,
              ids.allSatisfy({ chain.matches($0.uuidString.lowercased()) }) else { throw Problem("归档或历史查询失败") }
        try await wait("成员摘要") { peers.allSatisfy { $0.checkpoints["digest"] != nil } }
        for peer in peers {
            guard try PairAcceptance.digest(peer.jobs) == peer.checkpoints["digest"],
                  peer.inbox.allSatisfy({ $0.attention == nil && $0.sync == nil }) else { throw Problem("成员原单不一致") }
        }
        log("原单及接续单 · " + ids.map { String($0.uuidString.prefix(8)) }.joined(separator:" → "))
        for peer in peers { peer.checkpoint("summary",value:"ok") }
        try await wait("所有成员确认") { peers.allSatisfy { $0.checkpoints["done"] == "ok" } }
        let exit = try await checkExit(plan:archived,history:saved.children)
        for peer in peers { peer.stop() }
        try await Task.sleep(for:.seconds(1))
        guard let beforeACK, let session, saved.conflicts.isEmpty else { throw Problem("待验 · 缺少计数或存在冲突") }
        let summary = TeamReceipt.Summary(distinctBoots:session.distinctBoots,handoff:ids.map { String($0.uuidString.prefix(8)) },
                                          beforeACK:beforeACK,afterACK:saved.accepted,archived:archived.archived,
                                          departed:exit.departed,retained:exit.retained)
        try TeamReceipt(run:run,mode:mode,count:count,slot:slot,reconnects:session.verified,
                        ackResponders:responders,
                        jobs:saved.children.map { .init(member:$0.member,job:$0.job) },
                        pending:saved.children.filter(\.pending).count,
                        exitCheck:.replacementIsolated,summary:summary).saveLive(in:receipts)
        log("PASS \(mode == "lan" ? "多机局域网" : "同机多进程（非多机）") · \(mode) · \(count) 名成员 · 已验收 \(count)/\(count) · 交接 2 次 · 历史 \(count+2) · 已归档")
    }

    func run() async throws {
        defer { for peer in peers { peer.stop() } }
        do {
            let id = try await connect()
            if coordinator { try await coordinatorRun(run:id) }
            else { try await memberRun(peers[0],run:id) }
        } catch { throw Problem("[\(role)] \(error.localizedDescription)") }
    }
}
