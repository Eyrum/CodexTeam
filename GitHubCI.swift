import Foundation

// A local view of the latest Checks and commit statuses for one head SHA.
// Keep run IDs, not just counts: a rerun must be reviewed even if it also passed.
struct GitHubCI: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case missing, passed, pending, failed, inconclusive, unknown

        var allowsReview: Bool {
            switch self {
            case .passed, .missing, .inconclusive: true
            case .pending, .failed, .unknown: false
            }
        }
    }

    struct Item: Equatable, Sendable, Identifiable {
        let id: String
        let name: String
        let state: State
        let detail: String
        let timestamp: String?
        var run: Run?

        fileprivate var identity: Identity? {
            if let run { return .job(run,name) }
            if id.hasPrefix("status-") { return .context(name.lowercased()) }
            return nil
        }
    }

    struct Run: Hashable, Sendable {
        let repository: String
        let app: Int
        let number: Int
    }

    fileprivate enum Identity: Hashable {
        case job(Run,String)
        case context(String)
    }

    struct Change: Identifiable, Equatable, Sendable {
        enum Kind { case added, removed, updated, rerun }
        let kind: Kind
        let item: Item
        let previous: Item?
        var id: String { item.id }

        var label: String {
            switch kind {
            case .added: return "新增 · " + item.detail
            case .removed: return "不再返回 · 原为 " + item.detail
            case .updated, .rerun:
                let prefix = kind == .rerun ? "重跑" : "更新"
                if previous?.detail == item.detail { return prefix + " · " + item.detail }
                return prefix + " · " + (previous?.detail ?? "") + " → " + item.detail
            }
        }
    }

    // GitHub allocates another check ID on rerun. Only pair unambiguous
    // replacements within the same workflow run, never by display name alone.
    func changes(since older: Self) -> [Change] {
        let prior = Dictionary(uniqueKeysWithValues:older.items.map { ($0.id,$0) })
        let current = Set(items.map(\.id))
        let before = Dictionary(grouping:older.items,by:\.identity)
        let after = Dictionary(grouping:items,by:\.identity)
        var paired = Set<String>()
        var changes = [Change]()
        for item in items {
            if let exact = prior[item.id] {
                if item != exact { changes.append(Change(kind:.updated,item:item,previous:exact)) }
            } else if let key = item.identity, after[key]?.count == 1,
                      let group = before[key], group.count == 1, let match = group.first,
                      !current.contains(match.id) {
                paired.insert(match.id)
                changes.append(Change(kind:item.run == nil ? .updated : .rerun,item:item,previous:match))
            } else {
                changes.append(Change(kind:.added,item:item,previous:nil))
            }
        }
        for item in older.items where !current.contains(item.id) && !paired.contains(item.id) {
            changes.append(Change(kind:.removed,item:item,previous:nil))
        }
        return changes
    }

    let items: [Item]

    var state: State {
        if items.isEmpty { return .missing }
        for result in [State.failed, .unknown, .pending, .inconclusive] {
            if items.contains(where:{ $0.state == result }) { return result }
        }
        return .passed
    }

    var summary: String {
        let passed = items.filter { $0.state == .passed }.count
        switch state {
        case .missing: return "未找到此提交的 CI 记录"
        case .passed: return "已读取的 \(passed) 项检查均通过"
        case .pending: return "CI 尚未结束 · \(passed)/\(items.count) 通过"
        case .failed: return "CI 有失败或取消 · \(passed)/\(items.count) 通过"
        case .inconclusive: return "含跳过或中性结果 · \(passed)/\(items.count) 通过"
        case .unknown: return "CI 返回未知状态，请到 GitHub 核实"
        }
    }

    private struct Check: Decodable {
        let id: Int
        let name, head_sha, status: String
        let conclusion, completed_at: String?
        let app_id: Int?
        let details_url: String?

        // Treat the URL strictly as metadata. Never open or follow a check URL.
        var run: Run? {
            let prefix = "https://github.com/"
            guard let app_id, app_id > 0, let details_url, details_url.hasPrefix(prefix) else { return nil }
            let parts = details_url.dropFirst(prefix.count).split(separator:"/",omittingEmptySubsequences:false)
            guard parts.count == 7, parts[2] == "actions", parts[3] == "runs",
                  let number = Int(parts[4]), number > 0, String(number) == parts[4],
                  parts[5] == "job", parts[6] == String(id) else { return nil }
            let repo = parts.prefix(2).joined(separator:"/")
            guard DevJob.validRepository(repo) else { return nil }
            return Run(repository:repo.lowercased(),app:app_id,number:number)
        }

        var outcome: State {
            guard status == "completed" else {
                return ["queued","in_progress","requested","waiting","pending"].contains(status) ? .pending : .unknown
            }
            switch conclusion {
            case "success": return .passed
            case "skipped","neutral": return .inconclusive
            case "failure","cancelled","timed_out","action_required","startup_failure","stale": return .failed
            default: return .unknown
            }
        }
    }

    private struct Status: Decodable {
        let id: Int
        let context, state: String
        let updated_at: String?

        var outcome: State {
            switch state {
            case "success": .passed
            case "failure","error": .failed
            case "pending": .pending
            default: .unknown
            }
        }
    }

    private struct Checks: Decodable { let total_count: Int; let check_runs: [Check] }
    private struct Statuses: Decodable { let total_count: Int; let sha, state: String; let statuses: [Status] }

    typealias Load = @Sendable (GitHubPR.Resource) async throws -> Data

    static func fetch(sha: String, load: @escaping Load) async throws -> Self {
        async let checks = pages(checks:true,sha:sha,load:load)
        async let statuses = pages(checks:false,sha:sha,load:load)
        let all = try await checks + statuses
        return Self(items:all.sorted { $0.id < $1.id })
    }

    private static func pages(checks: Bool, sha: String, load: Load) async throws -> [Item] {
        let incomplete = Problem("CI 返回的提交或检查列表不完整，无法确认。请重新核对。")
        var result = [Item]()
        var total: Int?
        var combined: String?
        var seen = Set<String>()
        let decoder = JSONDecoder()
        for page in 1...10 {
            try Task.checkCancellation()
            let data = try await load(checks ? .checks(page) : .statuses(page))
            try Task.checkCancellation()
            let count: Int
            let items: [Item]
            if checks {
                guard let value = try? decoder.decode(Checks.self,from:data),
                      value.check_runs.allSatisfy({ $0.head_sha.lowercased() == sha.lowercased() && $0.id > 0 })
                else { throw incomplete }
                count = value.total_count
                items = value.check_runs.map {
                    Item(id:"check-\($0.id)",name:$0.name,state:$0.outcome,
                         detail:$0.conclusion ?? $0.status,timestamp:$0.completed_at,run:$0.run)
                }
            } else {
                guard let value = try? decoder.decode(Statuses.self,from:data),
                      value.sha.lowercased() == sha.lowercased(),
                      combined == nil || combined == value.state,
                      value.statuses.allSatisfy({ $0.id > 0 }) else { throw incomplete }
                combined = value.state
                count = value.total_count
                items = value.statuses.map {
                    Item(id:"status-\($0.id)",name:$0.context,state:$0.outcome,detail:$0.state,timestamp:$0.updated_at)
                }
            }
            guard (0...1000).contains(count), total == nil || count == total,
                  items.count == min(100,count - result.count),
                  items.allSatisfy({ seen.insert($0.id).inserted && DevLifecycle.validText($0.name) && DevLifecycle.validText($0.detail) })
            else { throw incomplete }
            total = count
            result.append(contentsOf:items)
            if result.count == count {
                if let combined {
                    let failed = result.contains { $0.state == .failed }
                    let pending = result.isEmpty || result.contains { $0.state == .pending }
                    guard combined == (failed ? "failure" : pending ? "pending" : "success") else { throw incomplete }
                }
                return result
            }
        }
        throw incomplete
    }
}
