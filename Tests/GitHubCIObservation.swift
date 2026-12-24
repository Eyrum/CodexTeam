import Foundation

// This probe never constructs a DevJob, Peer or Checked. It cannot accept
// a delivery, even when the commit is green. Only compare stable PR scopes.
enum GitHubCIObservation {
    // Only follow an unambiguous Actions job across consecutive samples.
    // The old and new IDs must each have been observed actually running.
    private struct Recovery {
        struct Key: Hashable {
            let run: GitHubCI.Run
            let name: String
        }
        struct Failure {
            let id: String
            let start, end: Int
        }
        struct Attempt {
            let id: String
            let prior: Failure?
            var start: Int?
            var failure: Failure?
        }
        private var attempts = [Key:Attempt]()

        mutating func record(_ ci: GitHubCI, sample: Int, repository: String) -> String? {
            var groups = [Key:[GitHubCI.Item]]()
            for item in ci.items {
                guard let run = item.run, run.repository == repository.lowercased() else { continue }
                groups[Key(run:run,name:item.name),default:[]].append(item)
            }
            var next = [Key:Attempt]()
            for (key,items) in groups where items.count == 1 {
                let item = items[0]
                var current: Attempt
                if let prior = attempts[key], prior.id == item.id { current = prior }
                else { current = Attempt(id:item.id,prior:attempts[key]?.failure) }
                switch (item.state,item.detail) {
                case (.pending,"in_progress"):
                    guard current.failure == nil else { continue }
                    if current.start == nil { current.start = sample }
                case (.pending,_):
                    guard current.start == nil else { continue }
                case (.failed,"failure"):
                    guard let start = current.start else { continue }
                    if current.failure == nil { current.failure = Failure(id:item.id,start:start,end:sample) }
                case (.passed,"success"):
                    guard let old = current.prior, let start = current.start, current.failure == nil,
                          old.id != item.id else { continue }
                    return "run \(key.run.number) · \(old.id) → \(item.id) · 运行 #\(old.start) → 失败 #\(old.end) → 重跑 #\(start) → 成功 #\(sample)"
                default: continue
                }
                next[key] = current
            }
            attempts = next
            return nil
        }
    }

    static func run(_ arguments: [String], fixture: GitHubCI.Load? = nil,
                    pause: @Sendable () async throws -> Void = {
                        try await Task.sleep(for:.seconds(GitHubPR.Review.refreshSeconds))
                    }) async throws -> [GitHubCI.History.Entry] {
        let strict = arguments.last == "--require-recovery"
        let args = strict ? Array(arguments.dropLast()) : arguments
        let limit = GitHubPR.Review.refreshLimit
        guard (3...4).contains(args.count), DevJob.validRepository(args[0]),
              let number = Int(args[1]), number > 0, String(number) == args[1],
              DevJob.validSHA(args[2]), let extra = Int(args.count == 4 ? args[3] : (strict ? String(limit) : "2")),
              ((strict ? 3 : 0)...limit).contains(extra) else {
            throw Problem("用法 ./build.sh --observe-pr-ci owner/repo PR编号 完整headSHA [追加次数 0 到 10] [--require-recovery]（严格模式至少追加 3 次）")
        }
        let repo = args[0], sha = args[2].lowercased()
        let read: GitHubCI.Load = fixture ?? { resource in
            try await GitHubPR.fetch(resource,repository:repo,number:number,sha:sha)
        }
        func baseline() async throws -> GitHubPR.Pull.Branch {
            try Task.checkCancellation()
            let pr = try await GitHubPR.openPull(read(.metadata),repository:repo,number:number)
            guard pr.head.sha.lowercased() == sha else { throw Problem("PR 当前提交与指定的 SHA 不符，已停止观察。") }
            return pr.base
        }
        func validate(_ base: GitHubPR.Pull.Branch) async throws {
            let current = try await baseline()
            guard current.sha == base.sha, current.ref.utf8.elementsEqual(base.ref.utf8) else {
                throw Problem("目标分支或基准已变化，已停止观察。")
            }
        }
        let base = try await baseline()
        var history = GitHubCI.History()
        var recovery = Recovery()
        if fixture == nil { print("GitHub GET · \(repo)#\(number) · head \(sha) · base \(base.sha)") }
        for index in 0...extra {
            if index > 0 {
                try await pause()
                try await validate(base)
            }
            let ci = try await GitHubCI.fetch(sha:sha,load:read)
            try await validate(base)
            try Task.checkCancellation()
            history.record(ci,source:index == 0 ? .manual : .scheduled)
            if fixture == nil, let row = history.entries.last {
                print("\(row.time.ISO8601Format()) · #\(row.id) \(row.source.rawValue) · \(row.summary) · \(row.detail)")
            }
            if strict, let proof = recovery.record(ci,sample:index+1,repository:repo) {
                if fixture == nil { print("OBSERVED CI recovery · \(proof)") }
                return history.entries
            }
            if !ci.state.canFollow { break }
        }
        if strict { throw Problem("未连续观察到同一作业的运行、失败、重跑中和成功，无法确认完整恢复。") }
        return history.entries
    }
}
