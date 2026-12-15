import Foundation
import CryptoKit

private actor TestKeyStore: DeviceKeyStore {
    var key: Data?
    func load() throws -> Data {
        guard let key else { throw Problem("missing") }
        return key
    }
    func save(_ value: Data) throws {
        guard key == nil else { throw Problem("duplicate") }
        key = value
    }
    func remove() { key = nil }
}

@main @MainActor enum InviteLoopback {
    static func wait(_ label: String, until ready: () -> Bool) async throws {
        for _ in 0..<250 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Problem("Timeout: " + label)
    }

    static func main() async throws {
        guard ProcessInfo.processInfo.environment["TEAM_BOX"] != nil else { throw Problem("Missing test inbox") }
        let legacy = try JSONDecoder().decode(Packet.self, from: Data("""
            {"id":"\(UUID())","kind":"hello","text":"1","capabilities":["sharedHistoryV1","future"]}
            """.utf8))
        let old = RuntimeInfo(hello: legacy)
        precondition(old.label == "未知" && old.capabilities == ["sharedHistoryV1"])
        var message = Packet.hello
        precondition(message.text == "1" && message.kind == "hello")
        message.capabilities = ["progress_v1", "topicInviteV1", "developmentV1"]
        precondition(RuntimeInfo(hello: message).capabilities.isEmpty)
        message.capabilities = ["trustedRetryV1", "topicResumeV1", "legacyImportV1"]
        precondition(RuntimeInfo(hello: message).capabilities.isEmpty)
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
        try b.join(a.invitation)
        try await wait("hello") { a.invites.supported && b.invites.supported }
        precondition(a.supportsDevelopment && b.supportsDevelopment)
        for node in [a,b] {
            precondition(node.remoteInfo == RuntimeInfo.local && !node.canRetry)
            precondition(node.remoteInfo?.label != "未知" && node.supportsProgress)
        }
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
        try a.invite(topic)
        try await wait("retry") { b.invites.incoming != nil }
        b.respond(to: b.invites.incoming!.id, accept: true)
        try await wait("accept") { a.topic == topic && b.topic == topic }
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
            precondition(node.canRetry && node.trustedMode && node.trustCode == nil && node.topic == nil && !node.allow)
        }
        let request = Packet(id: UUID(), kind: "connection_status", text: "")
        let inbox = Bridge.folder.appendingPathComponent(request.id.uuidString)
        try JSONEncoder().encode(request).write(to: inbox.appendingPathExtension("request"))
        Bridge.drain(c)
        let reply = try JSONDecoder().decode(Packet.self, from: Data(contentsOf: inbox.appendingPathExtension("reply")))
        let status = try JSONSerialization.jsonObject(with: Data(reply.text.utf8)) as? [String:Any]
        precondition(status?["trusted"] as? Bool == true && status?["online"] as? Bool == true)
        precondition(!reply.text.contains(code) && !reply.text.contains(l.base64EncodedString()))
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
        try c.confirmImport(oldInvite)
        try await wait("first consent") { d.hasRemoteImport }
        precondition(!d.history.contains { $0.contains(note.text) })
        try d.confirmImport("127.0.0.1:12345#" + Data(repeating: 58, count:32).base64EncodedString())
        try await wait("mismatch") { c.importNote.contains("不匹配") && d.importNote.contains("不匹配") }
        precondition(!c.history.contains { $0.contains(note.text) })
        try c.confirmImport(oldInvite)
        try d.confirmImport(oldInvite)
        try await wait("verified import") {
            [c,d].allSatisfy { $0.history.contains { $0.contains(note.text) } }
        }
        c.allow = true; d.allow = true
        c.connectionLost("test drop")
        try await wait("guest backoff") { !d.online && d.trustedMode }
        precondition(!c.allow && !d.allow && c.topic == nil && d.topic == nil)
        try await wait("automatic trusted reconnect") {
            d.tick(); d.tick()
            return c.online && d.online
        }
        for node in [c,d] {
            precondition(!node.allow && node.topic == topic && node.jobs == [job])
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
        try await d.revokeTrust()
        try await wait("revoked") { !c.online && !d.online }
        do { try await d.joinTrusted(c.trustedAddress); fatalError("revoked credential reused") } catch {}
        precondition(!d.trustedMode)
        print("Encrypted invitation, device trust and reconnect loopback passed")
    }
}
