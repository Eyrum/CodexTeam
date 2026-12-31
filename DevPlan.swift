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

    private static func validTitle(_ title: String) -> Bool {
        title.utf8.count <= 180 && DevLifecycle.validText(title)
    }

    init(title: String, topic: Topic) throws {
        let title = title.trimmingCharacters(in:.whitespacesAndNewlines)
        guard Self.validTitle(title) else {
            throw Problem("父任务名称须为 1–180 字节的单行文字")
        }
        self.id = UUID()
        self.title = title
        self.topic = topic
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy:CodingKeys.self)
        id = try fields.decode(UUID.self, forKey:.id)
        title = try fields.decode(String.self, forKey:.title)
        topic = try fields.decode(Topic.self, forKey:.topic)
        archivedAt = try fields.decodeIfPresent(Date.self, forKey:.archivedAt)
        revision = try fields.decodeIfPresent(UUID.self, forKey:.revision)
        // Build 25 omits both fields. Unarchiving removes only the date.
        guard Self.validTitle(title), try Topic(topic.projectId, topic.conversationId) == topic,
              archivedAt == nil || (revision != nil && archivedAt?.timeIntervalSinceReferenceDate.isFinite == true)
        else { throw Problem("父任务名称、主题或归档记录异常") }
    }

    struct List {
        private(set) var plans = [DevPlan]()
        private(set) var selected: DevPlan?

        mutating func reload(from store: HistoryStore, select preferred: UUID? = nil) throws {
            let selectedID = preferred ?? selected?.id
            do {
                plans = try store.plans()
                selected = plans.first { $0.id == selectedID } ?? plans.first { !$0.archived } ?? plans.first
            } catch {
                self = .init()
                throw error
            }
        }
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
        let conflict: Bool
        let previous: UUID?
        let successor: UUID?

        var closedWithoutDelivery: Bool {
            job.closed == true && job.accepted != true && [.cancelled,.rejected,.blocked].contains(job.state)
        }

        var canHandOff: Bool { successor == nil && !pending && !conflict && closedWithoutDelivery }

        func matches(_ target: Target?) -> Bool {
            target?.member == member && target?.scope == scope
        }
    }

    struct Chain: Identifiable {
        let id: UUID
        fileprivate(set) var history: [Child] = []
        fileprivate(set) var current: Child

        func matches(_ query: String) -> Bool {
            let prefix = query.trimmingCharacters(in:.whitespacesAndNewlines).uppercased()
            return prefix.isEmpty || current.id.uuidString.hasPrefix(prefix) || matchesHistory(prefix)
        }

        func matchesHistory(_ prefix: String) -> Bool {
            !prefix.isEmpty && history.contains { $0.id.uuidString.hasPrefix(prefix) }
        }
    }

    enum Reminder: Equatable {
        case inbox(DevInboxItem.Attention), reconnect, handoff, checkHistory

        var hint: String {
            switch self {
            case .inbox(let attention): attention.hint
            case .reconnect: "恢复原可信连接和主题后，核对上次记录。"
            case .handoff: "本项未交付，可交接给其他成员，或保留结果后归档。"
            case .checkHistory: "请展开交接历史，核对原单的同步状态和回执。"
            }
        }
    }

    struct ArchiveBlocker: Identifiable {
        let id: UUID
        let member: Int
        let historical: Bool
        let open: Bool
        let pending: Bool
        let conflict: Bool

        var label: String {
            var reasons = [String]()
            if conflict { reasons.append("同步冲突") }
            if pending { reasons.append("待回执") }
            if open { reasons.append("未关闭") }
            let source = historical ? "交接历史" : "当前单"
            return "\(source) · \(id.uuidString.prefix(8)) · " + reasons.joined(separator:"、")
        }
    }

    struct MemberBlockers: Identifiable {
        let id: Int
        let items: [ArchiveBlocker]
    }

    struct Progress {
        let archiveBlockers: [ArchiveBlocker]
        let children: [Child]
        let conflicts: Set<UUID>
        private let pending: Set<UUID>
        private let unsettledHistory: Set<UUID>
        private let awaitingDelivery: Set<UUID>
        let chains: [Chain]

        init(children: [Child], conflicts: Set<UUID>) {
            self.children = children
            awaitingDelivery = Set(children.compactMap { $0.job.state == .sending ? $0.previous : nil })
            // HistoryStore validates insertion order. Independent assignments can
            // interleave even when they go to the same member.
            var groups = [Chain](), positions = [UUID:Int]()
            for child in children {
                if let previous = child.previous, let index = positions.removeValue(forKey:previous) {
                    let prior = groups[index].current
                    groups[index].history.append(prior)
                    groups[index].current = child
                    positions[child.id] = index
                } else {
                    positions[child.id] = groups.count
                    groups.append(Chain(id:child.id,current:child))
                }
            }
            chains = groups
            // An acknowledged successor cannot settle a disputed predecessor.
            // Keep each historical row's own status for locating the problem.
            var disputed = conflicts.union(children.filter(\.conflict).map(\.id))
            var waiting = Set(children.filter(\.pending).map(\.id))
            // Archive checks use individual records before history flags propagate to successors.
            archiveBlockers = children.compactMap { child in
                let conflict = disputed.contains(child.id)
                let open = child.job.closed != true
                guard open || child.pending || conflict else { return nil }
                return ArchiveBlocker(id:child.id,member:child.member,historical:child.successor != nil,
                                      open:open,pending:child.pending,conflict:conflict)
            }
            var unsettled = Set<UUID>()
            for chain in groups where !chain.history.isEmpty {
                let id = chain.current.id
                if chain.history.contains(where:{ disputed.contains($0.id) }) {
                    disputed.insert(id)
                    unsettled.insert(id)
                }
                if chain.history.contains(where:\.pending) {
                    waiting.insert(id)
                    unsettled.insert(id)
                }
            }
            self.conflicts = disputed
            pending = waiting
            unsettledHistory = unsettled
        }

        // Attribute disputed history to its original member, not the successor.
        func blockersByMember(archived: Bool) -> [MemberBlockers] {
            let items = archiveBlockers.filter { !archived || $0.conflict }
            return Dictionary(grouping:items,by:\.member).map { MemberBlockers(id:$0.key,items:$0.value) }
                .sorted { $0.id < $1.id }
        }

        func canHandOff(_ child: Child) -> Bool {
            child.canHandOff && !conflicts.contains(child.id) && !pending.contains(child.id)
        }

        // Hints never grant permission to act. The member's development panel
        // still checks the live binding and job before making any change.
        func reminder(for child: Child, connected: Bool, archived: Bool) -> Reminder? {
            guard !archived, child.successor == nil else { return nil }
            if unsettledHistory.contains(child.id) { return .checkHistory }
            if conflicts.contains(child.id) { return .inbox(.conflict) }
            if child.canHandOff { return .handoff }
            if child.job.closed == true && !child.pending { return nil }
            if !connected { return .reconnect }
            guard !child.pending else { return nil }
            let item = DevInboxItem(job:child.job,sync:nil,execution:nil,waking:false,lifecycleReady:true)
            return item.attention.map(Reminder.inbox)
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
            if pending.contains(child.id) { return .syncing }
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
        var total: Int { chains.count }
        var accepted: Int { chains.filter { stage($0.current) == .accepted }.count }
        var reviewChains: [Chain] { chains.filter { stage($0.current) == .review } }
        var revisionChains: [Chain] { chains.filter { stage($0.current) == .revision } }
        var awaitingReview: Int { reviewChains.count }
        // A conflict wins the display stage but must not hide a pending receipt.
        func isPending(_ child: Child) -> Bool { pending.contains(child.id) }
        var pendingChains: [Chain] { chains.filter { isPending($0.current) } }
        var exceptionChains: [Chain] {
            chains.filter { [.blocked,.rejected,.cancelled,.conflict].contains(stage($0.current)) }
        }
        var pendingCount: Int { pendingChains.count }
        var exceptions: Int { exceptionChains.count }
    }
}
