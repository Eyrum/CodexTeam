import Foundation

// A local view of the latest Checks and commit statuses for one head SHA.
// Keep run IDs, not just counts: a rerun must be reviewed even if it also passed.
struct GitHubCI: Equatable, Sendable {
    // Order by review priority. Missing is used for empty snapshots and removals.
    enum State: Int, CaseIterable, Sendable {
        case failed, unknown, pending, missing, inconclusive, passed

        var title: String {
            switch self {
            case .failed: "失败或取消"
            case .unknown: "未知"
            case .pending: "进行中"
            case .missing: "无记录"
            case .inconclusive: "跳过或中性"
            case .passed: "通过"
            }
        }

        var allowsReview: Bool {
            switch self {
            case .passed, .missing, .inconclusive: true
            case .pending, .failed, .unknown: false
            }
        }

        var canFollow: Bool { self == .pending || self == .failed }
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
        var priority: Int { (kind == .removed ? State.missing : item.state).rawValue }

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

    // Keep one full snapshot for comparison. Earlier samples contain counts
    // and local read times only, never job names, response bodies or URLs.
    struct History: Sendable {
        enum Source: String, Sendable {
            case manual = "手动", scheduled = "定时", confirmation = "复核"
        }

        struct Entry: Identifiable, Sendable {
            let id: Int
            let time: Date
            let source: Source
            let state: State
            let summary: String
            let changes, reruns, alreadyFinished, removed: Int

            var detail: String {
                if id == 1 { return "首次核对" }
                if changes == 0 { return "与上次一致" }
                var parts = [String]()
                if changes != reruns && changes != removed { parts.append("\(changes) 项变化") }
                if reruns > 0 { parts.append("\(reruns) 项重跑") }
                if removed > 0 { parts.append("\(removed) 项不再返回") }
                if alreadyFinished > 0 {
                    parts.append(alreadyFinished == reruns ? "重跑首次读到时均已结束" : "其中 \(alreadyFinished) 项首次读到时已结束")
                }
                return parts.joined(separator:" · ")
            }
        }

        // One initial read, a full follow cycle and a changed final check.
        static let limit = GitHubPR.Review.refreshLimit + 2
        private var latest: GitHubCI?
        private(set) var entries = [Entry]()
        private(set) var changes = [Change]()

        mutating func record(_ ci: GitHubCI, source: Source, at time: Date = Date()) {
            changes = latest.map { ci.changes(since:$0) } ?? []
            let reruns = changes.filter { $0.kind == .rerun }
            let finished = reruns.filter { [.passed,.failed,.inconclusive].contains($0.item.state) }
            let entry = Entry(id:(entries.last?.id ?? 0) + 1,time:time,source:source,state:ci.state,
                              summary:ci.summary,changes:changes.count,reruns:reruns.count,
                              alreadyFinished:finished.count,removed:changes.filter { $0.kind == .removed }.count)
            entries.append(entry)
            if entries.count > Self.limit { entries.removeFirst() }
            latest = ci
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
        return changes.sorted { $0.priority < $1.priority }
    }

    let items: [Item]

    var state: State {
        items.lazy.map(\.state).min { $0.rawValue < $1.rawValue } ?? .missing
    }

    // Filtering is presentation-only. Keep all IDs and timestamps for the final read.
    func reviewItems(hidePassed: Bool) -> [Item] {
        let grouped = Dictionary(grouping:items,by:\.state)
        return State.allCases.flatMap { state -> [Item] in
            if state == .passed && hidePassed && grouped.count > 1 { return [] }
            return grouped[state] ?? []
        }
    }

    var summary: String {
        if items.isEmpty { return "未找到此提交的 CI 记录" }
        if state == .passed { return "已读取的 \(items.count) 项检查均通过" }
        let counts = Dictionary(grouping:items,by:\.state).mapValues(\.count)
        return State.allCases.compactMap { state in
            counts[state].map { "\(state.title) \($0)" }
        }.joined(separator:" · ")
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

    // The peer checks the local binding before starting each page. A failed
    // preflight is not a platform read failure and has its own recovery action.
    struct PreflightFailure: Error {
        let problem: Problem
    }

    static func fetch(sha: String, load: @escaping Load) async throws -> Self {
        async let checks = pages(checks:true,sha:sha,load:load)
        async let statuses = pages(checks:false,sha:sha,load:load)
        let all = try await checks + statuses
        return Self(items:all.sorted { $0.id < $1.id })
    }

    private static func pages(checks: Bool, sha: String, load: Load) async throws -> [Item] {
        let source = checks ? "检查运行" : "提交状态"
        var result = [Item]()
        var total: Int?
        var combined: String?
        var seen = Set<String>()
        let decoder = JSONDecoder()
        for page in 1...10 {
            try Task.checkCancellation()
            let data: Data
            do {
                data = try await load(checks ? .checks(page) : .statuses(page))
            } catch is CancellationError {
                throw CancellationError()
            } catch let failure as PreflightFailure {
                try Task.checkCancellation()
                throw failure.problem
            } catch {
                try Task.checkCancellation()
                let reason = (error as? GitHubPR.ReadFailure)?.rawValue ?? "读取失败，请重新核对。"
                throw Problem("CI \(source)第 \(page) 页 · \(reason)")
            }
            try Task.checkCancellation()
            // Report only local labels and page numbers, never the response payload.
            func issue(_ reason: String) -> Problem {
                Problem("CI \(source)第 \(page) 页 · \(reason)。请重新核对。")
            }
            let count: Int
            let items: [Item]
            if checks {
                guard let value = try? decoder.decode(Checks.self,from:data) else { throw issue("响应格式无效") }
                guard value.check_runs.allSatisfy({ $0.head_sha.lowercased() == sha.lowercased() })
                else { throw issue("与交付提交不符") }
                guard value.check_runs.allSatisfy({ $0.id > 0 }) else { throw issue("记录编号无效") }
                count = value.total_count
                items = value.check_runs.map {
                    Item(id:"check-\($0.id)",name:$0.name,state:$0.outcome,
                         detail:$0.status == "completed" ? ($0.conclusion ?? "unknown") : $0.status,
                         timestamp:$0.completed_at,run:$0.run)
                }
            } else {
                guard let value = try? decoder.decode(Statuses.self,from:data) else { throw issue("响应格式无效") }
                guard value.sha.lowercased() == sha.lowercased() else { throw issue("与交付提交不符") }
                guard combined == nil || combined == value.state else { throw issue("读取期间汇总状态变化") }
                guard value.statuses.allSatisfy({ $0.id > 0 }) else { throw issue("记录编号无效") }
                combined = value.state
                count = value.total_count
                items = value.statuses.map {
                    Item(id:"status-\($0.id)",name:$0.context,state:$0.outcome,detail:$0.state,timestamp:$0.updated_at)
                }
            }
            guard count >= 0 else { throw issue("记录总数无效") }
            guard count <= 1000 else { throw issue("超过 1000 项读取上限，请到平台核对全部记录") }
            guard total == nil || count == total else { throw issue("读取期间记录总数变化") }
            guard items.count == min(100,count - result.count) else { throw issue("分页条数与总数不符") }
            for item in items {
                guard seen.insert(item.id).inserted else { throw issue("记录编号重复") }
                guard DevLifecycle.validText(item.name), DevLifecycle.validText(item.detail)
                else { throw issue("名称或状态格式无效") }
            }
            total = count
            result.append(contentsOf:items)
            if result.count == count {
                if let combined {
                    let failed = result.contains { $0.state == .failed }
                    let pending = result.isEmpty || result.contains { $0.state == .pending }
                    guard combined == (failed ? "failure" : pending ? "pending" : "success") else { throw issue("汇总状态与明细不符") }
                }
                return result
            }
        }
        throw Problem("CI \(source)分页未完成，请重新核对。")
    }
}
