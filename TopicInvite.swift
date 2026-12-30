import Foundation

/// One negotiation per encrypted connection. A reply never doubles as a task receipt.
struct TopicInvites {
    static let capabilities = ["sharedHistoryV1", "topicInviteV1"]
    // Older peers ignore the text of a rejection. Never display arbitrary peer text.
    private enum Rejection: String { case expired, declined }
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
                switch Rejection(rawValue: packet.text) {
                case .expired: status = "对端邀请已超时，请确认对方在场后重新邀请"
                case .declined: status = "对端已拒绝主题邀请"
                case nil: status = "邀请未接受，请核对双方主题、忙碌状态或邀请是否超时"
                }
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
        if accept {
            do {
                guard bound == nil || bound == topic else { throw Problem("请先解除现有绑定") }
                if bound == nil { try bind(topic) }
                reply.kind = "topic_accept"
                status = "已接受邀请"
            } catch { status = "未接受邀请 · " + error.localizedDescription }
        } else {
            reply.text = Rejection.declined.rawValue
            status = "已拒绝邀请"
        }
        incoming = nil
        replies[id] = reply
        return reply
    }

    mutating func expire(_ id: UUID) -> Packet? {
        if outgoing?.id == id {
            outgoing = nil
            status = "邀请超时，请核对双方绑定状态"
        } else if let request = incoming, request.id == id {
            let reply = Packet(id: id, kind: "topic_reject", text: Rejection.expired.rawValue, topic: request.topic)
            incoming = nil
            replies[id] = reply
            status = "收到的主题邀请已超时，请对方重新邀请"
            return reply
        }
        return nil
    }
}
