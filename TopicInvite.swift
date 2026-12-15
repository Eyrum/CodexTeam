import Foundation

/// One negotiation per encrypted connection. A reply never doubles as a task receipt.
struct TopicInvites {
    static let capabilities = ["sharedHistoryV1", "topicInviteV1"]
    let supported: Bool
    private(set) var incoming: Packet?
    private(set) var outgoing: Packet?
    private(set) var status = ""
    private var replies: [UUID: Packet] = [:]
    var pending: Bool { incoming != nil || outgoing != nil }

    init(remote: [String] = []) {
        supported = Self.capabilities.allSatisfy(remote.contains)
    }

    mutating func clearStatus() { status = "" }
    mutating func propose(_ topic: Topic) throws -> Packet {
        guard supported, !pending else { throw Problem("无法发送邀请，请检查对端版本和待处理邀请") }
        let request = Packet(id: UUID(), kind: "topic_invite", text: "", topic: topic)
        outgoing = request
        status = "等待对方确认 · \(topic.projectId) / \(topic.conversationId)"
        return request
    }

    mutating func receive(_ packet: Packet, bound: Topic?, available: Bool,
                          bind: (Topic) throws -> Void) -> Packet? {
        guard supported, let raw = packet.topic,
              let topic = try? Topic(raw.projectId, raw.conversationId) else { return nil }
        let id = packet.id
        switch packet.kind {
        case "topic_invite":
            let refusal = Packet(id: id, kind: "topic_reject", text: "", topic: topic)
            if let prior = replies[id] {
                guard prior.topic == topic, prior.kind != "topic_accept" || bound == topic else { return refusal }
                return prior
            }
            if incoming?.id == id { return incoming?.topic == topic ? nil : refusal }
            // Never evict an ID and treat a replay as a fresh request on the same connection.
            guard replies.count < 512 else { return refusal }
            guard available, !pending, bound == nil || bound == topic else {
                replies[id] = refusal
                return refusal
            }
            incoming = Packet(id: id, kind: packet.kind, text: "", topic: topic)
            status = ""
        case "topic_accept", "topic_reject":
            guard let request = outgoing, request.id == id, request.topic == topic else { return nil }
            outgoing = nil
            guard packet.kind == "topic_accept" else {
                status = "对方拒绝邀请或主题冲突，可重新邀请或手动绑定"
                return nil
            }
            do {
                guard available, bound == nil || bound == topic else { throw Problem("主题冲突") }
                if bound == nil { try bind(topic) }
                status = "对方已确认主题"
            } catch {
                status = "对方已接受，本机绑定失败，请核对后手动绑定"
            }
        default: break
        }
        return nil
    }

    mutating func respond(to id: UUID, accept: Bool, bound: Topic?,
                          bind: (Topic) throws -> Void) -> Packet? {
        guard let request = incoming, request.id == id, let topic = request.topic else { return nil }
        var reply = Packet(id: id, kind: "topic_reject", text: "", topic: topic)
        status = "已拒绝邀请"
        if accept {
            do {
                guard bound == nil || bound == topic else { throw Problem("请先解除现有绑定") }
                if bound == nil { try bind(topic) }
                reply.kind = "topic_accept"
                status = "已接受邀请"
            } catch { status = "未接受邀请 · " + error.localizedDescription }
        }
        incoming = nil
        replies[id] = reply
        return reply
    }

    mutating func expire(_ id: UUID) -> Packet? {
        if outgoing?.id == id {
            outgoing = nil
            status = "邀请超时，请核对双方绑定状态"
        } else if incoming?.id == id {
            return respond(to: id, accept: false, bound: nil) { _ in }
        }
        return nil
    }
}
