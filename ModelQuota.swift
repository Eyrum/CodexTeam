import Combine
import Foundation

// One per running app. Peers use the local trusted-device identity, never a
// member number, alias, or a value supplied in an incoming request.
@MainActor final class ModelQuota: ObservableObject {
    nonisolated static let maximum = 8

    struct Project: Hashable {
        let device: String
        let projectId: String
    }

    struct Charge: Identifiable, Equatable {
        enum Action: String {
            case ask = "提问"
            case delegate = "文本委派"
            case draft = "起草求助建议"
        }

        let id = UUID()
        let date = Date()
        let action: Action
        let topic: String
    }

    struct Usage: Equatable {
        var limit = ModelQuota.maximum
        // At most eight entries across this app session. Do not retain
        // request IDs, prompts, replies or credentials in the usage detail.
        var charges: [Charge] = []
        var used: Int { charges.count }
    }

    @Published private(set) var remaining: Int
    @Published private var usage = [Project:Usage]()
    @Published private var history = IntakeHistory()

    init(limit: Int = ModelQuota.maximum) {
        precondition((0...Self.maximum).contains(limit))
        remaining = limit
    }

    func current(_ project: Project) -> Usage {
        usage[project] ?? Usage()
    }

    func available(_ project: Project?) -> Int {
        guard let project else { return remaining }
        let entry = current(project)
        return min(remaining, max(0, entry.limit - entry.used))
    }

    func setLimit(_ limit: Int, for project: Project) throws {
        guard (0...Self.maximum).contains(limit) else { throw Problem("项目上限须为 0 到 8 次") }
        let previous = current(project).limit
        guard limit != previous else { return }
        usage[project,default:Usage()].limit = limit
        record(.limit(from:previous,to:limit),for:project)
    }

    func record(_ change: IntakeHistory.Change, for project: Project) {
        history.append(change,for:project)
    }

    func changes(for project: Project) -> [IntakeHistory.Entry] {
        history.recent(for:project)
    }

    // The local event/draft must be reserved before charging. No suspension
    // between the budget check and debit, even when two members request help.
    func consume(_ project: Project?, topic: Topic?, action: Charge.Action, reserve: () throws -> Void) throws {
        if let project, topic?.projectId != project.projectId { throw Problem("项目已变化，请重新核对") }
        guard remaining > 0 else { throw Problem("本次启动的接单次数已用完") }
        guard available(project) > 0 else { throw Problem("当前成员在此项目的接单次数已用完") }
        try reserve()
        if let project, let topic {
            usage[project,default:Usage()].charges.append(Charge(action:action,topic:topic.conversationId))
        }
        remaining -= 1
    }
}
