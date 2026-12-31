import Foundation
import CryptoKit

extension InviteLoopback {
    static func inboxCountLine(_ side: String, _ counts: InboxRecord.Counts) -> String {
        "\(side) 端 · 全部 \(counts.total) · 已关闭 \(counts.closed) · 待同步 \(counts.syncing)"
            + "（待发 \(counts.pending) · 冲突 \(counts.conflicts) · 重叠 \(counts.overlap)）"
    }

    // The integration variant runs the shipped MCP executable and Python
    // checker against this test's temporary inbox, never the user's app.
    private static func auditInbox(_ peer: Peer, topic: Topic, expect: String, rebind: Bool = false,
                                   conflict: String? = nil) async throws {
        let args = ["Tests/check_inbox.py",topic.projectId,topic.conversationId]
        let text = try await runInboxTool(peer,topic:topic,arguments:args,rebind:rebind,expectFailure:rebind)
        guard text.contains(expect), text.contains("PASS 本机") == !rebind,
              conflict.map({ text.contains($0) }) ?? true else {
            throw Problem("收件箱核对结果异常，请先构建本版应用 · " + expect)
        }
        print("PASS inbox script · " + expect)
    }

    static func runInboxTool(_ peer: Peer, topic: Topic, arguments: [String],
                             rebind: Bool = false, expectFailure: Bool = false) async throws -> String {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath:"/usr/bin/env")
        process.arguments = ["python3","-B"] + arguments
        process.standardOutput = output
        process.standardError = output
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        var rebound = false
        let deadline = ProcessInfo.processInfo.systemUptime + 25
        while process.isRunning {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw Problem("收件箱脚本超时") }
            if rebind && !rebound {
                // Hold each request until we can inspect it. Rebind between the
                // first scoped probe and list, keeping the same empty inbox.
                let files = try FileManager.default.contentsOfDirectory(at:Bridge.folder,includingPropertiesForKeys:nil)
                if let file = files.first(where:{ ["request","scoped"].contains($0.pathExtension) }) {
                    let request = try JSONDecoder().decode(Packet.self,from:Data(contentsOf:file))
                    if request.kind == "dev_list" {
                        try peer.bind(topic)
                        rebound = true
                    }
                    Bridge.drain(peer)
                }
            } else { Bridge.drain(peer) }
            try await Task.sleep(for:.milliseconds(20))
        }
        let text = String(decoding:output.fileHandleForReading.readDataToEndOfFile(),as:UTF8.self)
        guard rebound == rebind, (process.terminationStatus == 0) == !expectFailure,
              !text.contains("fixture/project"), !peer.jobs.contains(where:{ text.contains($0.id.uuidString) })
        else { throw Problem("收件箱脚本退出状态或脱敏异常，请先构建本版应用") }
        if arguments.count == 4, arguments[1] == "compare" {
            let expected: String
            do {
                let first = try InboxRecord.load(URL(fileURLWithPath:arguments[2]))
                let second = try InboxRecord.load(URL(fileURLWithPath:arguments[3]))
                // Read in reverse order to exercise A/B role normalization.
                let report = try InboxComparison(second,first)
                let (a,b) = first.side == .coordinator ? (first,second) : (second,first)
                expected = report.matched
                    ? report.summary + " · 设备身份、平台提交和 CI 仍需独立核对"
                    : ([inboxCountLine("A",a.counts),inboxCountLine("B",b.counts)]
                        + report.issues.map { "待核对 · " + $0 }).joined(separator:"\n")
            } catch let problem as Problem {
                expected = "待核对 · " + problem.localizedDescription
            }
            guard text == expected + "\n" else { throw Problem("应用和脚本的清单核对结果不同") }
            print("PASS offline comparison · Swift and Python agree · \(expectFailure ? "blocked" : "matched")")
        }
        return text
    }

    static func exportInbox(_ peer: Peer, topic: Topic, scope: String, side: String, round: String) async throws -> String {
        let file = Bridge.folder.appendingPathComponent(UUID().uuidString + ".json")
        let args = ["Tests/compare_inbox.py","export",topic.projectId,topic.conversationId,side,round,file.path]
        let output = try await runInboxTool(peer,topic:topic,arguments:args)
        let json = try String(contentsOf:file,encoding:.utf8)
        var restricted = [round,topic.projectId,topic.conversationId,peer.bindingID.uuidString,scope,"private-","retest-",
                          "conflictDirection","alsoPending"]
        for job in peer.jobs {
            restricted += [job.id.uuidString,job.repository]
            restricted += [job.prURL,job.headSHA,job.tests,job.originalDelivery?.headSHA].compactMap { $0 }
            restricted += (job.prReviews ?? []).map { $0.reviewId.uuidString }
        }
        guard output.contains("已导出"), !restricted.contains(where:{ json.contains($0) || output.contains($0) })
        else { throw Problem("交换文件或终端输出包含不应导出的内容") }
        if side == "B" {
            // The app and the existing CLI must emit exactly the same bytes.
            // Each simulated member has a separate destination, as on real Macs.
            guard let target = peer.planTarget else { throw Problem("主连接没有就绪") }
            let folder = Bridge.folder.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
            let original = peer.jobs, pending = peer.pendingSync, intake = peer.intake
            let native = try peer.exportMemberInbox(target,request:.reply(round.lowercased()),to:folder)
            let permissions = try FileManager.default.attributesOfItem(atPath:native.file.path)[.posixPermissions] as? Int
            guard native.side == .participant, native.round.uuidString == round.uppercased(),
                  native.file.lastPathComponent.hasPrefix("CodexTeam-B-"), permissions == 0o600,
                  native.mapping.count == original.count, peer.jobs == original,
                  peer.pendingSync == pending, peer.intake == intake,
                  (try? peer.exportMemberInbox(target,request:.reply(round),to:folder)) == nil,
                  try Data(contentsOf:native.file) == Data(contentsOf:file)
            else { throw Problem("B 端窗口导出和脚本不一致，或导出改变了原单") }
            print("PASS inbox B · \(original.count) · native and MCP files identical")
            return native.file.path
        }
        return file.path
    }

    // Both providers exercise the same local replay after a reviewed fix.
    // This must preserve the entire history, including the initial delivery.
    static func checkDeliveryReplay(_ owner: Peer, _ worker: Peer) async throws {
        let sent = owner.jobs, received = worker.jobs
        guard let job = sent.first, job.state == .submitted, job.closed == true, job.accepted == true,
              job.originalDelivery != nil, job.prReplies?.isEmpty == false,
              let target = owner.planTarget else { throw Problem("缺少已关闭的修复交付") }
        try owner.resendDecision(job,to:target)
        guard owner.pendingSync[job.id] != nil else { throw Problem("未保留重发版本") }
        try await wait("delivery replay") {
            owner.tick(); worker.tick()
            return owner.pendingSync.isEmpty && worker.pendingSync.isEmpty
        }
        guard owner.jobs == sent, worker.jobs == received, owner.syncConflicts.isEmpty, worker.syncConflicts.isEmpty,
              owner.waking == nil, worker.waking == nil else { throw Problem("重发改变了交付或评审历史") }
        print("PASS delivery replay · \(job.provider) · \(job.headSHA?.prefix(12) ?? "") · original and reviewed fix preserved")
    }

    // Capture real decisions before their ACKs. The first copy predates close,
    // the second predates the acknowledgement of an explicit replay.
    static func checkDecisionReplay(audit: Bool = false) async throws {
        try Bridge.prepare()
        let dir = Bridge.folder.appendingPathComponent("decision-replay")
        let ownerURL = dir.appendingPathComponent("owner.sqlite")
        let workerURL = dir.appendingPathComponent("worker.sqlite")
        let early = dir.appendingPathComponent("accepted-copy")
        let replay = dir.appendingPathComponent("replay-copy")
        let topic = try Topic("recovery","decisions")
        let plan = try DevPlan(title:"decision recovery",topic:topic)
        let repo = "fixture/project"
        let key = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        let left = TestKeyStore(key:key), right = TestKeyStore(key:key)
        let scope = topic.scope(key:key)
        let member = audit ? 1 : 2
        var owner = Peer(member:member,store:left,historyURL:ownerURL)
        var worker = Peer(store:right,historyURL:workerURL)
        defer { owner.stop(); worker.stop() }

        func waitFor(_ label: String, _ ready: () -> Bool) async throws {
            try await wait("decision " + label,seconds:8) {
                owner.tick(); worker.tick()
                return ready()
            }
        }
        func connect(_ restart: URL? = nil) async throws {
            if let restart {
                owner.stop()
                worker.stop()
                owner = Peer(member:member,store:left,historyURL:restart)
                worker = Peer(store:right,historyURL:workerURL)
            }
            owner.testing = true
            worker.testing = true
            try await owner.hostTrusted("127.0.0.1")
            try await wait("decision listener") { !owner.trustedAddress.isEmpty }
            try await worker.joinTrusted(owner.trustedAddress)
            try await waitFor("connected") { owner.online && worker.online }
            if restart == nil {
                try owner.bind(topic)
                if audit {
                    try await auditInbox(owner,topic:topic,expect:"等待对方绑定同一主题")
                    let report = try await runInboxTool(owner,topic:topic,arguments:[
                        "Tests/check_inbox.py",topic.projectId,topic.conversationId,
                        "--require-ready","--expect","0","0","0","0"
                    ],expectFailure:true)
                    guard report.contains("无法确认双方已就绪"), !report.contains("PASS 本机") else {
                        throw Problem("单端绑定通过了双方就绪断言")
                    }
                }
                try worker.bind(topic)
            }
            try await waitFor("binding") { owner.planTarget?.scope == scope && worker.lifecycleBinding != nil }
        }
        func settle() async throws {
            try await waitFor("receipt") { owner.pendingSync.isEmpty && worker.pendingSync.isEmpty }
            guard owner.syncConflicts.isEmpty, worker.syncConflicts.isEmpty else { throw Problem("决定仍有冲突") }
        }
        func call(_ peer: Peer, _ name: String, _ id: UUID) async throws {
            let fields = ["taskId":id.uuidString,"repository":repo]
            let text = String(decoding:try JSONEncoder().encode(fields),as:UTF8.self)
            let (ok, result) = await withCheckedContinuation { c in
                peer.submit(Packet(id:UUID(),kind:name,text:text,topic:topic)) { c.resume(returning:($0,$1)) }
            }
            guard ok else { throw Problem("决定核对 \(name) · \(result)") }
        }
        func act(_ peer: Peer, _ action: DevLifecycle.Action) throws {
            guard let item = peer.jobs.first, let binding = peer.lifecycleBinding else { throw Problem("缺少原单") }
            try peer.confirmLifecycle(action,job:item,binding:binding,note:"fixture")
        }
        func progress() throws -> DevPlan.Progress {
            .init(children:try owner.historyStore().children(of:plan),conflicts:owner.syncConflicts)
        }
        func export(_ peer: Peer, _ side: String, _ round: String) async throws -> String {
            try await exportInbox(peer,topic:topic,scope:scope,side:side,round:round)
        }
        func compare(_ a: String, _ b: String, _ expected: [String] = [], counts: [String] = []) async throws {
            let args = ["Tests/compare_inbox.py","compare",a,b]
            let text = try await runInboxTool(owner,topic:topic,arguments:args,expectFailure:!expected.isEmpty)
            guard text.contains("两份收件箱记录一致") == expected.isEmpty,
                  text.contains("仅核对状态，无 PR/MR 交付") == expected.isEmpty,
                  expected.allSatisfy({ text.contains($0) }),
                  text.components(separatedBy:"\n").filter({ $0.contains("端 · 全部") }) == counts,
                  !text.contains(a), !text.contains(b) else { throw Problem("双端核对结果与原单不符") }
            print("PASS inbox compare · " + (expected.isEmpty ? "matched" : expected.joined(separator:" / ")))
        }

        try await connect()
        if audit {
            try await auditInbox(owner,topic:topic,expect:"主题绑定或开发单发生变化",rebind:true)
            try await waitFor("same topic rebound") { owner.planTarget != nil && worker.planTarget != nil }
            try await auditInbox(owner,topic:topic,expect:"双方已绑定同一主题")
        }
        guard let firstTarget = owner.planTarget else { throw Problem("缺少原成员") }
        try owner.historyStore().createPlan(plan)
        worker.setIntake(.development,enabled:true,version:worker.intakeVersion)
        var delivered = false
        try owner.assign(to:firstTarget,plan:plan,repository:repo,text:"decision") { ok,_ in delivered = ok }
        try await waitFor("delivery") { delivered && worker.jobs.count == 1 }
        let id = worker.jobs[0].id
        try worker.decide(worker.jobs[0],approve:true)
        try await call(worker,"dev_claim",id)
        try await settle()
        try act(worker,.complete)
        try await settle()
        guard (try? owner.resendDecision(owner.jobs[0],to:firstTarget)) == nil else { throw Problem("允许重发未验收单") }
        try act(owner,.accept)
        guard let acceptance = owner.pendingSync[id] else { throw Problem("未生成验收回执版本") }
        precondition(owner.removalConfirmation.impact == .init(open:1,unsynced:1,affected:1))
        try runSnapshot("create",ownerURL,early)
        try await settle()
        let accepted = owner.jobs[0]
        try owner.resendDecision(accepted,to:firstTarget)
        guard owner.pendingSync[id] != nil, owner.pendingSync[id] != acceptance,
              (try? act(owner,.close)) == nil, owner.jobs == [accepted] else { throw Problem("重发时决定被覆盖") }
        try await settle()
        try act(owner,.close)
        try await settle()
        precondition(owner.removalConfirmation.impact == .init(open:0,unsynced:0,affected:0))
        let closed = owner.jobs[0], result = worker.jobs[0]
        guard result.closed == true, result.accepted == true, try progress().accepted == 1 else {
            throw Problem("关闭决定未确认")
        }

        let stale = dir.appendingPathComponent("before-close")
        try runSnapshot("restore",early,stale)
        try await connect(stale.appendingPathComponent("events.sqlite"))
        try await waitFor("stale acceptance") { worker.syncConflicts == [id] && owner.syncConflicts == [id] }
        try checkSyncStatus(owner,topic:topic,state:"ready",pending:1,conflicts:1,overlap:1)
        try checkSyncStatus(worker,topic:topic,state:"ready",conflicts:1)
        guard let ownerReport = owner.recoveryOverview(for:owner.bindingID),
              let workerReport = worker.recoveryOverview(for:worker.bindingID),
              ownerReport.sync == 1, ownerReport.pending == 1, ownerReport.conflicts == 1, ownerReport.alsoPending == [id],
              workerReport.sync == 1, workerReport.pending == 0, workerReport.conflicts == 1, workerReport.alsoPending.isEmpty
        else { throw Problem("旧副本恢复后待发与冲突重叠统计不符") }
        print("PASS recovery sync overlap · outgoing conflict counted once, inbound conflict separate")
        precondition(owner.removalConfirmation.impact == .init(open:1,unsynced:1,affected:1))
        precondition(worker.removalConfirmation.impact == .init(open:0,unsynced:1,affected:1))
        print("PASS removal impact · open pending, settled, overlapping and closed conflict")
        let staleRound = UUID().uuidString
        var staleFile: String?
        if audit {
            let prefix = String(id.uuidString.prefix(8)) + " · "
            try await auditInbox(owner,topic:topic,expect:"待发 1 · 冲突 1 · 两项重叠 1",
                                 conflict:prefix + "发送冲突，请先确认对端有对应原单，再核对状态 · 同时待发")
            try await auditInbox(worker,topic:topic,expect:"待发 0 · 冲突 1 · 两项重叠 0",
                                 conflict:prefix + "接收冲突，请核对本机原单与对端发来的版本 · 无待发")
            print("PASS inbox conflict direction · per-task pending and rejected sends distinguished from inbound conflicts")
            let a = try await export(owner,"A",staleRound)
            let b = try await export(worker,"B",staleRound)
            let counts = [
                "A 端 · 全部 1 · 已关闭 0 · 待同步 1（待发 1 · 冲突 1 · 重叠 1）",
                "B 端 · 全部 1 · 已关闭 1 · 待同步 1（待发 0 · 冲突 1 · 重叠 0）"
            ]
            try await compare(a,b,["A 端有冲突","B 端有冲突","关闭不一致"],counts:counts)
            try await compare(b,a,["A 端有冲突","B 端有冲突","关闭不一致"],counts:counts)
            print("PASS inbox conflict comparison · A/B summaries preserve overlap, ordering and issues")
            staleFile = a
        }
        guard owner.pendingSync[id] == acceptance, owner.jobs == [accepted], worker.jobs == [result],
              worker.pendingSync.isEmpty else { throw Problem("旧决定覆盖了关闭结果") }
        guard owner.resumeNote.contains("待同步 1 单"), owner.resumeNote.contains("冲突 1 单"),
              worker.resumeNote.contains("冲突 1 单"), !worker.resumeNote.contains("待同步")
        else { throw Problem("本机待同步与接收冲突未分开提示") }

        // The correct copy has no outbox. Neither a new binding nor an
        // execution-only query can confirm the owner's saved decision.
        try await connect(ownerURL)
        try await call(worker,"dev_status",id)
        try await call(owner,"dev_status",id)
        guard let target = owner.planTarget, let reverse = worker.planTarget,
              owner.pendingSync.isEmpty, worker.pendingSync.isEmpty, owner.syncConflicts.isEmpty,
              worker.syncConflicts == [id], worker.inbox.first?.sync == .conflict,
              (try? owner.resendDecision(closed,to:firstTarget)) == nil,
              (try? owner.resendDecision(accepted,to:target)) == nil,
              (try? worker.resendDecision(result,to:reverse)) == nil else { throw Problem("连接或决定校验失效") }
        try owner.resendDecision(closed,to:target)
        try checkSyncStatus(owner,topic:topic,state:"ready",pending:1)
        guard let revision = owner.pendingSync[id], owner.syncBlocksEdits(id),
              owner.resumeNote.contains("待同步 1 单"), !owner.resumeNote.contains("冲突"),
              (try? owner.resendDecision(closed,to:target)) == nil, owner.pendingSync[id] == revision,
              try progress().pendingCount == 1, try progress().accepted == 0,
              try owner.historyStore().pendingJobs(in:scope) == [id:revision] else {
            throw Problem("重复重发替换了待发版本或提前计入验收")
        }
        try runSnapshot("create",ownerURL,replay)
        try await settle()
        func verify() throws {
            for peer in [owner,worker] {
                try checkSyncStatus(peer,topic:topic,state:"ready")
                guard peer.resumeNote.contains("双方已绑定"), !peer.resumeNote.contains("待同步"),
                      !peer.resumeNote.contains("冲突") else { throw Problem("回执后仍显示旧待发或冲突提示") }
            }
            guard owner.jobs == [closed], worker.jobs == [result],
                  owner.waking == nil, worker.waking == nil, owner.intake.isEmpty, worker.intake.isEmpty,
                  try owner.historyStore().pendingJobs(in:scope).isEmpty,
                  try worker.historyStore().inboundConflicts(in:scope).isEmpty,
                  try progress().accepted == 1, try progress().pendingCount == 0 else {
                throw Problem("决定重发改变了结果、权限或分工")
            }
        }
        try verify()
        if let staleFile {
            try await auditInbox(owner,topic:topic,expect:"待发 0 · 冲突 0 · 两项重叠 0")
            let args = ["Tests/check_inbox.py",topic.projectId,topic.conversationId,"--require-ready","--expect"]
            for peer in [owner,worker] {
                let counts = args + ["1","0","0","1","--expect-builds"]
                let build = AppVersion.build, alternate = AppVersion.build == "1" ? "2" : "1"
                let passed = try await runInboxTool(peer,topic:topic,arguments:counts + [build,build])
                let version = AppVersion.version
                let versions = ["本机 \(version) \(build)","对端 \(version) \(build)",
                                "本次脚本 MCP \(version) \(build) 与本机应用一致"]
                for (local,remote,side) in [(alternate,build,"本机"),(build,alternate,"对端")] {
                    let mismatch = try await runInboxTool(peer,topic:topic,arguments:counts + [local,remote],expectFailure:true)
                    let failure = "未通过 · \(side)应用构建号缺失或与预期不符"
                    let lines = mismatch.split(separator:"\n").map(String.init)
                    // The launcher merges buffered stdout with stderr.
                    guard lines == [failure] + versions || lines == versions + [failure] else {
                        throw Problem("错误\(side)构建号未被拦截")
                    }
                }
                guard passed.hasPrefix((versions + ["双方应用构建号符合预期，本次脚本 MCP 与本机应用一致"])
                    .joined(separator:"\n") + "\n"), passed.contains("PASS 本机"),
                    passed.contains("全部 1 · 待我处理 0 · 待同步 0 · 已关闭 1") else {
                    throw Problem("恢复后的双端清单计数不符")
                }
                let rejected = try await runInboxTool(peer,topic:topic,arguments:args + ["1","0","0","0"],expectFailure:true)
                guard rejected.contains("清单计数不符"), !rejected.contains("PASS 本机") else {
                    throw Problem("已关闭计数不匹配却通过核对")
                }
            }
            print("PASS inbox build baseline · local MCP and both apps, wrong local and remote rejected")
            print("PASS inbox readiness and counts · both ends, waiting and wrong baseline blocked")
            let otherBinding = try await export(worker,"B",staleRound)
            try await compare(staleFile,otherBinding,["不同绑定"])
            let fresh = UUID().uuidString
            let a = try await export(owner,"A",fresh)
            let b = try await export(worker,"B",fresh)
            try await compare(staleFile,b,["轮次不同"])
            try await compare(a,b)
        }

        let duplicate = dir.appendingPathComponent("before-receipt")
        try runSnapshot("restore",replay,duplicate)
        let copy = duplicate.appendingPathComponent("events.sqlite")
        guard try HistoryStore(url:copy).pendingJobs(in:scope) == [id:revision] else {
            throw Problem("恢复时丢失重发版本")
        }
        try await connect(copy)
        try await settle()
        try verify()
        print("PASS decision replay · \(id.uuidString.prefix(8)) · stale acceptance, closed result, manual replay, duplicate ACK, preserved 1/1")
    }
}
