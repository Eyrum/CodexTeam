import Foundation

// These records belong to the coordinator. Only ordinary DevJobs cross a connection.
struct DevPlan: Codable, Equatable, Identifiable {
    static let members = 1...4
    let id: UUID
    let title: String
    let topic: Topic
    // Absent in build 25. Change revision on restore too, so a pre-archive
    // confirmation cannot become valid again.
    private(set) var archivedAt: Date?
    private(set) var revision: UUID?
    var archived: Bool { archivedAt != nil }

    func settingArchive(_ archive: Bool) -> Self {
        var updated = self
        updated.archivedAt = archive ? Date() : nil
        updated.revision = UUID()
        return updated
    }

    init(title: String, topic: Topic) throws {
        let title = title.trimmingCharacters(in:.whitespacesAndNewlines)
        guard DevLifecycle.validText(title), title.utf8.count <= 180 else {
            throw Problem("父任务名称须为 1–180 字节的单行文字")
        }
        self.id = UUID()
        self.title = title
        self.topic = topic
    }

    // Freeze the connection at the time the user starts writing a child task.
    struct Target: Equatable {
        let member: Int
        let topic: Topic
        let scope: String
        let binding: UUID
        var alias = ""
        var label: String { alias.isEmpty ? "成员 \(member)" : "成员 \(member) · \(alias)" }
    }

    struct Child: Decodable, Identifiable, Equatable {
        let member: Int
        let scope: String
        let id: UUID
        let job: DevJob
        let pending: Bool
        let previous: UUID?
        let successor: UUID?

        var canHandOff: Bool {
            successor == nil && !pending && job.closed == true && job.accepted != true
                && [.cancelled,.rejected,.blocked].contains(job.state)
        }

        func matches(_ target: Target?) -> Bool {
            target?.member == member && target?.scope == scope
        }
    }

    struct Progress {
        let children: [Child]
        let conflicts: Set<UUID>
        private let awaitingDelivery: Set<UUID>

        init(children: [Child], conflicts: Set<UUID>) {
            self.children = children
            self.conflicts = conflicts
            awaitingDelivery = Set(children.compactMap { $0.job.state == .sending ? $0.previous : nil })
        }

        enum Stage: String {
            case replacing = "交接待送达", replaced = "已交接"
            case delivery = "待确认送达", approval = "待对方批准", approved = "待领取", working = "开发中"
            case revision = "待回应评审", review = "待验收", accepted = "已验收"
            case rejected = "已拒绝", blocked = "已阻塞", cancelled = "已取消"
            case conflict = "同步冲突", syncing = "待同步"
        }

        func stage(_ child: Child) -> Stage {
            if conflicts.contains(child.id) { return .conflict }
            if child.pending { return .syncing }
            if child.successor != nil { return awaitingDelivery.contains(child.id) ? .replacing : .replaced }
            switch child.job.state {
            case .sending: return .delivery
            case .pending: return .approval
            case .approved: return .approved
            case .claimed: return .working
            case .completed, .submitted:
                if child.job.pendingPRReview != nil { return .revision }
                return child.job.accepted == true ? .accepted : .review
            case .rejected: return .rejected
            case .blocked: return .blocked
            case .cancelled: return .cancelled
            }
        }

        // Each handoff keeps the terminal record but replaces its share of the work.
        var total: Int { children.filter { $0.successor == nil }.count }
        var accepted: Int { children.filter { stage($0) == .accepted }.count }
        var awaitingReview: Int { children.filter { stage($0) == .review }.count }
        var exceptions: Int {
            children.filter { [.blocked,.rejected,.cancelled,.conflict].contains(stage($0)) }.count
        }
    }
}
