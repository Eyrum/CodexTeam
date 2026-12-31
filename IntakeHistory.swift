import Foundation

// Local policy changes only. Never include a packet, error message, address,
// alias or key in the entries returned to the UI.
struct IntakeHistory {
    static let capacity = 100

    enum Reason: String, CaseIterable {
        case manual = "手动关闭"
        case all = "关闭全部接单"
        case unbound = "本机解除绑定"
        case rebound = "本机重新绑定"
        case remote = "对端解除或更换绑定"
        case stopped = "本机断开"
        case remoteStop = "对端主动断开"
        case lost = "连接中断"
        case revoking = "本机发起撤销信任"
    }

    enum Change: Equatable {
        case enabled(Peer.Intake, topic: String)
        case closed([Peer.Intake], topic: String, reason: Reason)
        case limit(from: Int, to: Int)

        var summary: String {
            switch self {
            case let .enabled(permission, topic):
                return "开启\(permission.rawValue) · 主题 \(topic)"
            case let .closed(permissions, topic, reason):
                let names = permissions.map(\.rawValue).joined(separator:"、")
                return "关闭\(names) · \(reason.rawValue) · 主题 \(topic)"
            case let .limit(from, to):
                return "项目上限从 \(from) 次调整为 \(to) 次 · 所有主题"
            }
        }
    }

    enum Filter: Hashable {
        case all, permission(Peer.Intake), limits

        func matches(_ change: Change, topic: String?, closedBy reason: Reason? = nil) -> Bool {
            if let reason {
                guard case let .closed(_, _, actual) = change, actual == reason else { return false }
            }
            switch change {
            case .limit:
                // A limit applies to the whole project, including the selected topic.
                return self == .all || self == .limits
            case let .enabled(permission, name):
                return (topic == nil || topic == name) && (self == .all || self == .permission(permission))
            case let .closed(permissions, name, _):
                guard topic == nil || topic == name else { return false }
                if case let .permission(permission) = self { return permissions.contains(permission) }
                return self == .all
            }
        }
    }

    struct Entry: Identifiable {
        let id = UUID()
        let date = Date()
        let change: Change
    }

    private(set) var hasDiscardedEntries = false
    private var entries: [(project: ModelQuota.Project, entry: Entry)] = []

    mutating func append(_ change: Change, for project: ModelQuota.Project) {
        if entries.count == Self.capacity {
            entries.removeFirst()
            hasDiscardedEntries = true
        }
        entries.append((project, Entry(change:change)))
    }

    func recent(for project: ModelQuota.Project) -> [Entry] {
        entries.reversed().compactMap { $0.project == project ? $0.entry : nil }
    }
}
