import Foundation
import CryptoKit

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
        let a = Peer(), b = Peer()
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
            precondition(node.topic == nil && !node.invites.pending && !node.invites.supported)
        }
        try b.join(a.invitation)
        try await wait("reconnect") { a.online && b.online }
        precondition(!a.invites.pending && !b.invites.pending)
        try a.bind(other)
        try b.bind(other)
        print("Encrypted invitation loopback passed")
    }
}
