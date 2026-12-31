import Foundation
import CryptoKit
import Network

// Simulate a keychain prompt that returns a valid key even after cancellation.
private actor DelayedTrustStore: DeviceKeyStore {
    private var released = false
    private var waiting: CheckedContinuation<Void,Never>?

    func load() async throws -> Data {
        if !released { await withCheckedContinuation { waiting = $0 } }
        return Data(repeating:7,count:32)
    }
    func release() {
        released = true
        waiting?.resume()
        waiting = nil
    }
    func save(_ key: Data) throws { throw Problem("unexpected save") }
    func remove() throws { throw Problem("unexpected removal") }
}

@main @MainActor enum InviteLoopback {
    static func checkCancelledTrustLoad() async throws {
        for action in ["host","join","find","cancel"] {
            let store = DelayedTrustStore()
            let peer = Peer(store:store)
            peer.testing = true
            defer { peer.stop() }
            let request = Task { @MainActor in
                switch action {
                case "host": try await peer.hostTrusted("127.0.0.1")
                case "join": try await peer.joinTrusted("127.0.0.1:12345")
                default: try await peer.findTrusted()
                }
            }
            try await wait("delayed trust load") { peer.accessingKeychain }
            if action == "cancel" { request.cancel() } else { peer.stop() }
            let binding = peer.bindingID
            await store.release()
            do {
                try await request.value
                throw Problem("cancelled trust request started")
            } catch let error as Problem where error.localizedDescription.contains("请求已取消") {}
            guard !peer.accessingKeychain, !peer.trustedMode, !peer.online, peer.bindingID == binding,
                  peer.intake.isEmpty, peer.topic == nil else { throw Problem("stale trust load changed peer") }
            try await peer.findTrusted()
            guard peer.trustedMode else { throw Problem("fresh trust request blocked") }
        }
        print("PASS delayed trust load · stop host/join/find, cancel task and retry explicitly")
    }

    static func wait(_ label: String, seconds: Int = 5, until ready: () -> Bool) async throws {
        for _ in 0..<(seconds * 50) {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Problem("Timeout: " + label)
    }

    // Only the clock is advanced. Invitations, heartbeats and the second
    // handshake still travel over the two peers' encrypted TCP connections.
    static func checkConnectionTiming() async throws {
        let key = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        let topic = try Topic("timing","invitation")
        let a = Peer(store:TestKeyStore(key:key),historyURL:Bridge.folder.appendingPathComponent("clock-a.sqlite"))
        let b = Peer(store:TestKeyStore(key:key),historyURL:Bridge.folder.appendingPathComponent("clock-b.sqlite"))
        defer { b.stop(); a.stop() }
        let start = ContinuousClock.Instant.now
        func advance(_ seconds: Int) {
            for peer in [a,b] { peer.testConnectionTime = start.advanced(by:.seconds(seconds)) }
        }
        a.testing = true
        b.testing = true
        advance(0)
        try await a.hostTrusted("127.0.0.1")
        try await wait("timing listener") { !a.trustedAddress.isEmpty }
        try await b.joinTrusted(a.trustedAddress)
        try await wait("timing handshake") { a.online && b.online }
        // Issue an already-due receiver deadline to exercise the scheduled
        // timeout (no click) independently of the delayed button path below.
        b.testConnectionTime = start.advanced(by:.seconds(-60))
        try a.invite(topic)
        try await wait("automatic expiry receipt") { !a.invites.pending }
        guard !b.invites.pending, a.invites.status.contains("已超时"), b.invites.status.contains("已超时"),
              a.topic == nil, b.topic == nil else { throw Problem("接收端未自动退回过期邀请") }
        advance(0)
        try a.invite(topic)
        try await wait("incoming timed invitation") { b.invites.incoming != nil }
        guard let timed = b.invites.incoming else { throw Problem("未收到邀请") }
        advance(60)
        b.respond(to:timed.id,accept:true)
        try await wait("expiry receipt") { !a.invites.pending }
        guard a.invites.status.contains("已超时"), b.invites.status.contains("已超时"),
              a.topic == nil, b.topic == nil else { throw Problem("迟到的确认绑定了主题或误报拒绝") }
        try a.invite(topic)
        try await wait("second invitation") { b.invites.incoming != nil }
        b.respond(to:timed.id,accept:true)
        guard let second = b.invites.incoming, second.id != timed.id else { throw Problem("旧确认影响新邀请") }
        b.respond(to:second.id,accept:false)
        try await wait("decline receipt") { !a.invites.pending }
        guard a.invites.status.contains("已拒绝"), a.topic == nil, b.topic == nil,
              a.intake.isEmpty, b.intake.isEmpty else { throw Problem("手动拒绝或接收授权状态错误") }
        print("PASS E2E invitation timeout · late click, stale confirmation and explicit refusal")

        advance(71)
        a.tick()
        try await wait("first heartbeat") { b.testPingsReceived == 1 }
        // Last receive on B is now at 71. B's own ping must not extend its deadline.
        advance(116)
        b.tick()
        try await wait("heartbeat at silence boundary") { a.testPingsReceived == 1 }
        guard b.online else { throw Problem("心跳提前超时") }
        advance(117)
        b.tick()
        guard !b.online else { throw Problem("静默超过 45 秒仍在线") }
        try await wait("peer detects timeout") { !a.online }
        b.tick()
        guard b.status.contains("秒后重连") else { throw Problem("未到重试期限就开始连接") }
        advance(3600)
        b.tick()
        guard b.status == "正在验证对端…" else { throw Problem("睡眠期间已到期的重连仍在倒计时") }
        print("PASS reconnect sleep · first tick after deadline starts handshake")
        try await wait("fresh handshake", seconds:12) {
            a.tick()
            b.tick()
            return a.online && b.online
        }
        advance(3611)
        a.tick()
        b.tick()
        try await wait("post-reconnect heartbeats") { a.testPingsReceived == 2 && b.testPingsReceived == 2 }
        guard a.online, b.online, a.trustedMode, b.trustedMode, a.topic == nil, b.topic == nil,
              a.intake.isEmpty, b.intake.isEmpty else { throw Problem("重连未重置会话计时或权限") }
        print("PASS E2E heartbeat reconnect · receive deadline, silent peer timeout, fresh handshake and ping")
    }

    static func checkBonjour() async throws {
        let left = TestKeyStore(), right = TestKeyStore()
        let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        try await left.save(key)
        try await right.save(key)
        let topic = try Topic("local", "recovery")
        let path = Bridge.folder
        let host = Peer(store:left, historyURL:path.appendingPathComponent("first.db"))
        let guest = Peer(store:right, historyURL:path.appendingPathComponent("second.db"))
        defer { guest.stop(); host.stop() }
        try await guest.findTrusted()
        try await host.hostTrusted("127.0.0.1")
        try await wait("Bonjour first handshake", seconds: 25) {
            guest.tick(); host.tick(); return guest.online && host.online
        }
        guard guest.canRetry && host.canRetry else { throw Problem("no retry") }
        let first = host.trustedAddress
        try host.bind(topic)
        try guest.bind(topic)
        try await wait("Bonjour topic binding") { host.lifecycleBinding != nil && guest.lifecycleBinding != nil }
        guest.setIntake(.review,enabled:true,version:guest.intakeVersion)
        guest.setIntake(.development,enabled:true,version:guest.intakeVersion)
        let review = Packet(id: UUID(), kind: "review", text: "bonjour fixture", topic: topic)
        let order = Packet(id: UUID(), kind: "dev_submit",
                           text: #"{"repository":"fixture/demo","text":"read only"}"#, topic: topic)
        for request in [review, order] {
            var accepted: Bool?
            host.submit(request) { ok, _ in accepted = ok }
            try await wait("fixture receipt") { accepted != nil }
            guard accepted == true else { throw Problem("fixture not accepted") }
        }
        let ids = host.jobs.map { $0.id }
        guard ids.count == 1 else { throw Problem("missing development order") }
        host.connectionLost("test")
        host.stop()
        try await wait("disconnected") { !guest.online && guest.trustedMode }
        try await host.hostTrusted("127.0.0.1")
        try await wait("Bonjour on another port", seconds: 40) {
            guest.tick(); host.tick(); return guest.online && host.online
        }
        guard first != host.trustedAddress, guest.topic == topic && host.topic == topic,
              guest.intake.isEmpty, host.intake.isEmpty else { throw Problem("restoration mismatch") }
        guard guest.intakeHistory?.first?.change == .closed([.review,.development],topic:"recovery",reason:.lost),
              guest.intakeHistory?.count == 3, host.intakeHistory?.isEmpty == true
        else { throw Problem("断线后授权记录异常") }
        for node in [host, guest] {
            guard node.jobs.map({ $0.id }) == ids, node.jobs.first?.state == .pending,
                  node.waking == nil, node.history.contains(where: { $0.contains(review.id.uuidString) })
            else { throw Problem("review or order not restored") }
        }
        print("Bonjour discovery, port change, topic and records passed")
        host.stop()
        try await wait("explicit stop") { !guest.online && !guest.trustedMode }
        print("Stop PASS")
    }

    static func main() async throws {
        guard ProcessInfo.processInfo.environment["TEAM_BOX"] != nil else { throw Problem("Missing test inbox") }
        if CommandLine.arguments.dropFirst().first == "--test-stored-reviews" {
            do { try await checkStoredReviews() }
            catch {
                print("FAIL stored reviews · " + error.localizedDescription)
                exit(1)
            }
            return
        }
        if CommandLine.arguments.dropFirst().first == "--test-review-restore" {
            do { try await checkReviewRestore() }
            catch {
                print("FAIL review restore · " + error.localizedDescription)
                exit(1)
            }
            return
        }
        let audit = CommandLine.arguments.dropFirst().first == "--test-inbox-sync"
        if audit || CommandLine.arguments.dropFirst().first == "--test-decision-replay" {
            do {
                try await checkDecisionReplay(audit:audit)
                if audit {
                    try await checkConnectionTiming()
                    try await checkStoredReviews(audit:true)
                    try await checkTopicRoundTrip()
                }
            }
            catch {
                print("FAIL decision replay · " + error.localizedDescription)
                exit(1)
            }
            return
        }
        if CommandLine.arguments.dropFirst().first == "--test-restore" {
            do { try await checkRestore() }
            catch {
                print("FAIL trusted restore · " + error.localizedDescription)
                exit(1)
            }
            return
        }
        if let flag = CommandLine.arguments.dropFirst().first, ["--test-plan-blocks","--test-plan-restore","--test-member-inbox"].contains(flag) {
            let enforce = flag == "--test-plan-blocks"
            do { try await checkPlans(mode:enforce ? .enforce : .observe,audit:flag == "--test-member-inbox") }
            catch {
                print("FAIL \(flag) · " + error.localizedDescription)
                exit(1)
            }
            return
        }
        if CommandLine.arguments.dropFirst().first == "--test-discovery" {
            try await checkBonjour()
            return
        }
        if let mode = CommandLine.arguments.dropFirst().first, ["--test-pr","--test-ci-recovery","--observe-pr-ci"].contains(mode) {
            do {
                let args = Array(CommandLine.arguments.dropFirst(2))
                if mode == "--observe-pr-ci" {
                    let entries = try await GitHubCIObservation.run(args)
                    print("观察结束 · \(entries.count) 次读取 · 仅观察 CI，未验收开发单")
                } else if mode == "--test-ci-recovery" {
                    let replay = try GitHubCIReplay.load(args)
                    try await checkGitHub(TestKeyStore(), TestKeyStore(), replay:replay)
                } else {
                    try await checkGitHub(TestKeyStore(), TestKeyStore(), live:args)
                }
            } catch {
                print("FAIL · " + error.localizedDescription)
                exit(1)
            }
            return
        }
        try await checkCancelledTrustLoad()
        try await testGitHubCI()
        try await checkGitHub(TestKeyStore(), TestKeyStore())
        try await checkPlans()
        try await checkIntake()
        try await checkQuota()
        try await checkSync(TestKeyStore(), TestKeyStore())
        try await checkRestore()
        try await checkDecisionReplay()
        try await checkReviewRestore()
        try await checkStoredReviews()
        try await checkLifecycle(TestKeyStore(), TestKeyStore())
        try await checkCodeup()
        let legacy = try JSONDecoder().decode(Packet.self, from: Data("""
            {"id":"\(UUID())","kind":"hello","text":"1","capabilities":["sharedHistoryV1","future"]}
            """.utf8))
        let old = RuntimeInfo(hello: legacy)
        precondition(old.label == "未知" && old.capabilities == ["sharedHistoryV1"])
        var message = Packet.hello
        precondition(message.text == "1" && message.kind == "hello")
        message.capabilities = ["progress_v1", "topicInviteV1", "developmentV1"]
        precondition(RuntimeInfo(hello: message).capabilities.isEmpty)
        message.capabilities = ["deviceTrustV1", "discoveryV1"]
        precondition(RuntimeInfo(hello: message).capabilities == ["deviceTrustV1"])
        message.capabilities = ["trustedRetryV1", "topicResumeV1", "legacyImportV1", "discoveryV1", "devSyncV1"]
        precondition(RuntimeInfo(hello: message).capabilities.isEmpty)
        message.capabilities = RuntimeInfo.supported.filter { $0 != "devSyncV1" }
        precondition(!RuntimeInfo(hello:message).capabilities.contains("devLifecycleV1"))
        for needed in ["devSyncV1","deviceTrustV1","progress_v1","sharedHistoryV1","developmentV1","topicResumeV1","devLifecycleV1"] {
            message.capabilities = RuntimeInfo.supported.filter { $0 != needed }
            precondition(!RuntimeInfo(hello:message).capabilities.contains("devClarificationV1"))
            precondition(!RuntimeInfo(hello:message).capabilities.contains("devHelpV1"))
            precondition(!RuntimeInfo(hello:message).capabilities.contains("devPRReviewV1"))
            precondition(!RuntimeInfo(hello:message).capabilities.contains("codeupMRV1"))
        }
        message.capabilities = RuntimeInfo.supported.filter { $0 != "devClarificationV1" }
        precondition(RuntimeInfo(hello:message).capabilities.contains("devLifecycleV1"))
        precondition(!RuntimeInfo(hello:message).capabilities.contains("devHelpV1"))
        message.capabilities = RuntimeInfo.supported.filter { $0 != "devHelpV1" }
        precondition(RuntimeInfo(hello:message).capabilities.contains("devClarificationV1"))
        precondition(!RuntimeInfo(hello:message).capabilities.contains("devHelpV1"))
        precondition(RuntimeInfo(hello:message).capabilities.contains("devPRReviewV1"))
        message.capabilities = RuntimeInfo.supported.filter { $0 != "devPRReviewV1" }
        precondition(RuntimeInfo(hello:message).capabilities.contains("devHelpV1"))
        precondition(!RuntimeInfo(hello:message).capabilities.contains("devPRReviewV1"))
        message.appVersion = "0.4.1\n"
        message.appBuild = "8\t"
        message.capabilities = ["sharedHistoryV1", "developmentV1", "progress_v1", "progress_v1"]
        let malformed = RuntimeInfo(hello: message)
        precondition(malformed.label == "未知")
        precondition(malformed.capabilities == ["sharedHistoryV1","developmentV1","progress_v1"])
        message.appVersion = "0.4.1"
        precondition(RuntimeInfo(hello: message).label == "0.4.1 (构建未知)")
        message.appBuild = "7"
        precondition(RuntimeInfo(hello: message).label == "0.4.1 (7)")
        let left = TestKeyStore(), right = TestKeyStore()
        let a = Peer(store: left), b = Peer(store: right)
        a.testing = true
        b.testing = true
        defer { a.stop(); b.stop() }
        let topic = try Topic(" CodexTeam ", " reverse-review ")
        let other = try Topic("CodexTeam", "other")
        try a.host(address: "127.0.0.1", key: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }, port: 0)
        try await wait("listener") { !a.invitation.isEmpty }
        // Reach the deadline before the queued network callbacks run.
        let handshakeStart = ContinuousClock.now
        b.testConnectionTime = handshakeStart
        try b.join(a.invitation)
        b.testConnectionTime = handshakeStart.advanced(by:.seconds(12))
        try await wait("expired handshake") { b.status == "连接超时" }
        precondition(!b.online && b.remoteInfo == nil && b.trustCode == nil && b.intake.isEmpty)
        b.testConnectionTime = nil
        try a.host(address:"127.0.0.1",key:SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) },port:0)
        try await wait("fresh listener") { !a.invitation.isEmpty }
        try b.join(a.invitation)
        try await wait("hello") { a.invites.supported && b.invites.supported }
        precondition(a.supportsDevelopment && b.supportsDevelopment)
        for node in [a,b] {
            precondition(node.remoteInfo == RuntimeInfo.local && !node.canRetry)
            precondition(node.remoteInfo?.label != "未知" && node.supportsProgress)
        }
        print("PASS handshake deadline · expired callback rejected and fresh connection accepted")
        let firstCode = a.trustCode!
        precondition(firstCode == b.trustCode)
        a.confirmTrust(firstCode)
        try await wait("one confirmation") { b.remoteConfirmed }
        do { try await a.saveTrust(firstCode); fatalError("one-sided trust") } catch {}
        try a.invite(topic)
        try await wait("incoming") { b.invites.incoming != nil }
        precondition(a.topic == nil && b.topic == nil)
        b.respond(to: b.invites.incoming!.id, accept: false)
        try await wait("reject") { !a.invites.pending }
        precondition(a.topic == nil && b.topic == nil)
        b.setIntake(.text,enabled:true,version:b.intakeVersion)
        precondition(b.intake == [.text])
        try a.invite(topic)
        try await wait("retry") { b.invites.incoming != nil }
        b.respond(to: b.invites.incoming!.id, accept: true)
        try await wait("accept") { a.topic == topic && b.topic == topic }
        precondition(b.intake.isEmpty, "接受主题邀请不能沿用未绑定时的接单授权")
        precondition(a.removalImpact == nil && b.removalImpact == nil, "邀请下的主题不能代表已保存的设备")
        try a.bind(nil)
        try a.invite(other)
        try await wait("conflict") { !a.invites.pending }
        precondition(a.topic == nil && b.topic == topic)
        try a.bind(topic)
        try b.invite(topic)
        try await wait("same topic") { a.invites.incoming != nil }
        for node in [a,b] {
            let packet = Packet(id: UUID(), kind: "dev_submit",
                                text: #"{"repository":"org/repo","text":"pending invitation"}"#, topic: topic)
            var denied = false
            node.submit(packet) { ok, message in denied = !ok && message.contains("邀请") }
            guard denied && node.jobs.isEmpty else { throw Problem("开发单绕过了待确认邀请") }
        }
        b.stop()
        try await wait("disconnect") { !a.online }
        for node in [a,b] {
            precondition(node.trustCode == nil && !node.remoteConfirmed && !node.localConfirmed)
            precondition(node.remoteInfo == nil && !node.supportsHistory && !node.supportsProgress)
            precondition(node.topic == nil && !node.invites.pending && !node.invites.supported)
        }
        try b.join(a.invitation)
        try await wait("reconnect") { a.online && b.online }
        precondition(!a.invites.pending && !b.invites.pending)
        try a.bind(other)
        try b.bind(other)
        let code = a.trustCode!
        precondition(code != firstCode && code == b.trustCode)
        a.confirmTrust(firstCode)
        precondition(!a.localConfirmed)
        a.confirmTrust(code)
        b.confirmTrust(code)
        try await wait("mutual confirmation") { a.remoteConfirmed && b.remoteConfirmed }
        try await a.saveTrust(code)
        try await wait("first save") { b.savedRemotely }
        precondition(!a.savedRemotely && !b.savedLocally)
        try await b.saveTrust(code)
        try await wait("both saved") { a.savedRemotely }
        let l = try await left.load(), r = try await right.load()
        precondition(l == r && l.count == 32 && !a.invitation.contains(l.base64EncodedString()))
        b.stop()
        try await wait("new invitation session") { !a.online }
        try b.join(a.invitation)
        try await wait("same invitation is not trust") { a.online && b.online }
        precondition(!a.trustedMode && !b.trustedMode && !a.savedLocally && !a.remoteConfirmed)
        let replacement = a.trustCode!
        a.confirmTrust(replacement); b.confirmTrust(replacement)
        try await wait("second candidate") { a.remoteConfirmed && b.remoteConfirmed }
        do { try await a.saveTrust(replacement); fatalError("overwrote existing key") } catch {}
        let original = try await left.load()
        precondition(l == original && !a.savedLocally)
        a.stop(); b.stop()
        let firstDB = Bridge.folder.appendingPathComponent("first.sqlite")
        let secondDB = Bridge.folder.appendingPathComponent("second.sqlite")
        let c = Peer(store: left, historyURL: firstDB), d = Peer(store: right, historyURL: secondDB)
        c.testing = true; d.testing = true
        defer { c.stop(); d.stop() }
        try await c.hostTrusted("127.0.0.1")
        try await wait("trusted listener") { !c.trustedAddress.isEmpty }
        precondition(c.invitation.isEmpty && !c.trustedAddress.contains("#"))
        let intruder = Peer()
        intruder.testing = true
        try intruder.join(c.trustedAddress + "#" + Data(repeating:7,count:32).base64EncodedString())
        try await wait("wrong device") { intruder.status.contains("失败") || intruder.status.contains("关闭") }
        precondition(!c.online && !intruder.online)
        intruder.stop()
        try await d.joinTrusted(c.trustedAddress)
        try await wait("trusted reconnect") { c.online && d.online }
        for node in [c,d] {
            precondition(node.canRetry && node.trustedMode && node.trustCode == nil && node.topic == nil && node.intake.isEmpty)
        }
        let request = Packet(id: UUID(), kind: "connection_status", text: "")
        precondition(c.lastMCPQuery == nil && d.lastMCPQuery == nil)
        let inbox = Bridge.folder.appendingPathComponent(request.id.uuidString)
        try JSONEncoder().encode(request).write(to: inbox.appendingPathExtension("request"))
        Bridge.drain(c)
        let reply = try JSONDecoder().decode(Packet.self, from: Data(contentsOf: inbox.appendingPathExtension("reply")))
        let status = try JSONSerialization.jsonObject(with: Data(reply.text.utf8)) as? [String:Any]
        precondition(status?["trusted"] as? Bool == true && status?["online"] as? Bool == true)
        precondition(c.lastMCPQuery?.check.state == .unknown && status?["mcp"] == nil)
        precondition(!reply.text.contains(code) && !reply.text.contains(l.base64EncodedString()))
        let beforeQuery = (c.jobs, c.intake, c.history, c.sessionRemaining)
        func queryVersion(_ version: String?, _ build: String?, expect: MCPVersionCheck.State) throws {
            let query = Packet(id:UUID(), kind:"connection_status", text:"", appVersion:version, appBuild:build)
            let file = Bridge.folder.appendingPathComponent(query.id.uuidString)
            try JSONEncoder().encode(query).write(to:file.appendingPathExtension("request"))
            Bridge.drain(c)
            let result = try JSONDecoder().decode(Packet.self, from:Data(contentsOf:file.appendingPathExtension("reply")))
            precondition(result.kind == "ok" && c.lastMCPQuery?.check.state == expect)
            precondition(!result.text.contains("private") && c.lastMCPQuery?.check.tool.label.contains("private") == false)
            precondition(c.jobs == beforeQuery.0 && c.intake == beforeQuery.1 && c.history == beforeQuery.2 && c.sessionRemaining == beforeQuery.3)
            precondition(d.lastMCPQuery == nil)
        }
        try queryVersion(AppVersion.version, AppVersion.build, expect:.matched)
        try queryVersion("0.0.1", AppVersion.build, expect:.different)
        try queryVersion(AppVersion.version, "1", expect:.different)
        try queryVersion("private-path", AppVersion.build, expect:.unknown)
        try queryVersion(AppVersion.version, "7\nprivate", expect:.unknown)
        try queryVersion(AppVersion.version, nil, expect:.unknown)
        try queryVersion(AppVersion.version, AppVersion.build, expect:.matched)
        print("PASS MCP query · local only, legacy, version, build, malformed, recovery, no history or quota change")
        // A dropped transport leaves the trusted listener alive. Only the guest retries.
        try c.bind(topic)
        try d.bind(topic)
        let oldKey = Data(repeating: 57, count: 32)
        let oldInvite = "127.0.0.1:12345#" + oldKey.base64EncodedString()
        let note = SharedEvent(id: UUID().uuidString, kind:"review", text:"old review", parent:nil)
        let job = try DevJob(request:["repository":"org/repo", "text":"review"]).received()
        for path in [firstDB,secondDB] {
            let db = try HistoryStore(url:path)
            try db.put(note, in:topic.scope(key:oldKey), pending:false)
            try db.saveJob(job,in:topic.scope(key:l))
        }
        try await wait("import ready") { c.importTarget != nil && d.importTarget != nil }
        let start = ContinuousClock.now
        c.testImportTime = start
        d.testImportTime = start
        try c.confirmImport(oldInvite,for:c.importTarget!)
        try await wait("consent before simulated sleep") { d.hasRemoteImport }
        d.testImportTime = start.advanced(by:.seconds(119))
        d.tick()
        precondition(d.hasRemoteImport)
        c.testImportTime = start.advanced(by:.seconds(120))
        d.testImportTime = c.testImportTime
        c.tick()
        precondition(c.importNote.contains("超时"))
        // No timer tick on d: the confirmation action itself must reject the old proof.
        try d.confirmImport(oldInvite,for:d.importTarget!)
        try await wait("new confirmation after expiry") { c.hasRemoteImport }
        precondition(!d.hasRemoteImport && d.importNote.contains("等待对端"))
        precondition([c,d].allSatisfy { !$0.history.contains { $0.contains(note.text) } })
        for node in [c,d] {
            node.testImportTime = start.advanced(by:.seconds(240))
            node.tick()
            precondition(!node.hasRemoteImport && node.importNote.contains("超时"))
            node.testImportTime = nil
        }
        print("PASS import timeout · continuous deadline, expired remote proof and fresh consent")
        let originalC = c.importTarget!, originalD = d.importTarget!
        try c.confirmImport(oldInvite,for:originalC)
        try await wait("pending import before rebind") { d.hasRemoteImport }
        try d.bind(topic)
        precondition(!d.hasRemoteImport && d.importTarget == nil)
        try await wait("rebound import ready") {
            c.importTarget != nil && c.importTarget != originalC && d.importTarget != nil
        }
        for (peer,stale) in [(c,originalC),(d,originalD)] {
            precondition((try? peer.confirmImport(oldInvite,for:stale)) == nil)
            precondition(peer.importNote.contains("重新确认") && peer.intake.isEmpty)
        }
        try d.confirmImport(oldInvite,for:d.importTarget!)
        try await wait("fresh consent only") { c.hasRemoteImport }
        precondition(!c.history.contains { $0.contains(note.text) })
        try c.bind(topic)
        try await wait("reset migration") { c.importTarget != nil && d.importTarget != nil && !d.hasRemoteImport }
        print("PASS import consent · same-topic rebind invalidates local and remote confirmation")
        try c.confirmImport(oldInvite,for:c.importTarget!)
        try await wait("first consent") { d.hasRemoteImport }
        precondition(!d.history.contains { $0.contains(note.text) })
        try d.confirmImport("127.0.0.1:12345#" + Data(repeating: 58, count:32).base64EncodedString(),for:d.importTarget!)
        try await wait("mismatch") { c.importNote.contains("不匹配") && d.importNote.contains("不匹配") }
        precondition(!c.history.contains { $0.contains(note.text) })
        try c.confirmImport(oldInvite,for:c.importTarget!)
        try d.confirmImport(oldInvite,for:d.importTarget!)
        try await wait("verified import") {
            [c,d].allSatisfy { $0.history.contains { $0.contains(note.text) } }
        }
        try await wait("verified import binding") { c.lifecycleBinding != nil && d.lifecycleBinding != nil }
        for node in [c,d] {
            node.setIntake(.text,enabled:true,version:node.intakeVersion)
            precondition(node.intake == [.text])
        }
        c.connectionLost("test drop")
        try await wait("guest backoff") { !d.online && d.trustedMode }
        precondition(c.intake.isEmpty && d.intake.isEmpty && c.topic == nil && d.topic == nil)
        try await wait("automatic trusted reconnect") {
            d.tick(); d.tick()
            return c.online && d.online && c.lifecycleBinding != nil && d.lifecycleBinding != nil
        }
        for node in [c,d] {
            precondition(node.resumeNote.contains("双方已绑定") && node.resumeNote.contains("接单未开启"))
            precondition(node.intake.isEmpty && node.topic == topic && node.jobs == [job])
            precondition(node.history.contains { $0.contains(note.text) } && node.waking == nil)
        }
        try d.bind(nil)
        try d.bind(other)
        c.connectionLost("second test drop")
        try await wait("cancel in backoff") { !d.online && d.trustedMode }
        d.stop()
        try await Task.sleep(for: .seconds(2.6))
        d.tick()
        precondition(!d.trustedMode && !d.online && !c.online)
        try await d.joinTrusted(c.trustedAddress)
        try await wait("manual restart") { c.online && d.online }
        precondition(c.topic == nil && d.topic == nil && c.resumeNote.contains("不一致"))
        try d.bind(other)
        try d.bind(nil)
        c.stop()
        try await wait("host requested disconnect") { !d.online && !d.trustedMode }
        try await c.hostTrusted("127.0.0.1")
        try await wait("host restarted") { !c.trustedAddress.isEmpty }
        try await d.joinTrusted(c.trustedAddress)
        try await wait("trusted again") { c.online && d.online }
        precondition(c.topic == nil && d.topic == nil && d.resumeNote.contains("不一致"))
        d.connectionLost("invalid packet", authenticationFailed: true)
        try await wait("authentication failure") { !c.online && !d.online }
        precondition(!d.trustedMode && !d.canRetry)
        try await d.joinTrusted(c.trustedAddress)
        try await wait("rejoin after manual approval") { c.online && d.online }
        c.connectionLost("drop before revoke")
        try await wait("revoke in backoff") { !d.online && d.trustedMode }
        try await d.revokeTrust(confirming:d.removalConfirmation)
        try await wait("revoked") { !c.online && !d.online }
        do { try await d.joinTrusted(c.trustedAddress); fatalError("revoked credential reused") } catch {}
        precondition(!d.trustedMode)
        try await right.save(l)
        try await d.findTrusted()
        d.discoveryDidStop()
        d.tick()
        precondition(d.discoveryStopped && d.trustedMode && d.status.contains("发现已停止"))
        d.restartDiscovery()
        precondition(!d.discoveryStopped && d.status.contains("正在寻找"))
        func target(_ address: String, _ host: NWEndpoint.Host) -> NWEndpoint {
            let port = UInt16(address.split(separator: ":").last!)!
            return .hostPort(host: host, port: NWEndpoint.Port(rawValue: port)!)
        }
        let firstTarget = target(c.trustedAddress, .ipv4(.loopback))
        d.updateCandidate(firstTarget)
        d.updateCandidate(firstTarget)
        try await wait("find trusted host") { d.online && c.online }
        try c.bind(topic)
        try d.bind(topic)
        let replacementHost = Peer(store: left,historyURL:firstDB)
        replacementHost.testing = true
        defer { replacementHost.stop() }
        try await replacementHost.hostTrusted("127.0.0.1")
        try await wait("new listener") { !replacementHost.trustedAddress.isEmpty }
        let changed = target(replacementHost.trustedAddress, .ipv6(.loopback))
        precondition(changed != firstTarget)
        d.updateCandidate(changed)
        precondition(c.online && d.online && !replacementHost.online)
        let originalBinding = d.bindingID
        d.discoveryDidStop()
        precondition(d.discoveryStopped && d.online && d.bindingID == originalBinding && d.topic == topic)
        c.connectionLost("network switch")
        try await wait("new endpoint backoff") { !d.online && d.trustedMode }
        d.updateCandidate(nil)
        try await Task.sleep(for: .seconds(1.3))
        d.tick()
        precondition(!c.online && !d.online && !replacementHost.online)
        precondition(d.status.contains("发现已停止"))
        d.restartDiscovery()
        precondition(d.status.contains("正在寻找"))
        d.updateCandidate(changed)
        try await wait("new address and topic recovered") {
            d.tick()
            return d.online && replacementHost.online
        }
        precondition(!c.online && d.topic == topic && replacementHost.topic == topic)
        precondition(d.intake.isEmpty && replacementHost.intake.isEmpty && d.jobs == [job])
        d.stop()
        try await wait("intentional disconnect") { !replacementHost.online }
        d.updateCandidate(changed)
        d.tick()
        precondition(!d.online && !d.trustedMode)
        d.restartDiscovery()
        precondition(!d.discoveryStopped && !d.trustedMode)
        print("PASS discovery restart · initial failure, connected binding, backoff and explicit stop")
        print("Encrypted recovery, migration and endpoint switch passed")
    }
}
