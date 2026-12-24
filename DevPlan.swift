import Foundation

// These records belong to the coordinator. Only ordinary DevJobs cross a connection.
struct DevPlan: Codable, Equatable, Identifiable {
    static let members = 1...4
    let id: UUID
    let title: String
    let topic: Topic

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
    }

    struct Child: Decodable, Identifiable, Equatable {
        let member: Int
        let scope: String
        let id: UUID
        let job: DevJob
        let pending: Bool

        func matches(_ target: Target?) -> Bool {
            target?.member == member && target?.scope == scope
        }
    }

    struct Progress {
        let children: [Child]
        let conflicts: Set<UUID>

        enum Stage: String {
            case delivery = "待确认送达", approval = "待对方批准", approved = "待领取", working = "开发中"
            case revision = "待回应评审", review = "待验收", accepted = "已验收"
            case rejected = "已拒绝", blocked = "已阻塞", cancelled = "已取消"
            case conflict = "同步冲突", syncing = "待同步"
        }

        func stage(_ child: Child) -> Stage {
            if conflicts.contains(child.id) { return .conflict }
            if child.pending { return .syncing }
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

        var accepted: Int { children.filter { stage($0) == .accepted }.count }
        var awaitingReview: Int { children.filter { stage($0) == .review }.count }
        var exceptions: Int {
            children.filter { [.blocked,.rejected,.cancelled,.conflict].contains(stage($0)) }.count
        }
    }
}
