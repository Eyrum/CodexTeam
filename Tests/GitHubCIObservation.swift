import Foundation

// This probe never constructs a DevJob, Peer or Checked. It cannot accept
// a delivery, even when the commit is green. Only compare stable PR scopes.
enum GitHubCIObservation {
    static func run(_ args: [String], fixture: GitHubCI.Load? = nil,
                    pause: @Sendable () async throws -> Void = {
                        try await Task.sleep(for:.seconds(GitHubPR.Review.refreshSeconds))
                    }) async throws -> [GitHubCI.History.Entry] {
        guard (3...4).contains(args.count), DevJob.validRepository(args[0]),
              let number = Int(args[1]), number > 0, String(number) == args[1],
              DevJob.validSHA(args[2]), let extra = Int(args.count == 4 ? args[3] : "2"),
              (0...GitHubPR.Review.refreshLimit).contains(extra) else {
            throw Problem("用法 ./build.sh --observe-pr-ci owner/repo PR编号 完整headSHA [追加次数 0 到 10]")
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
            if !ci.state.canFollow { break }
        }
        return history.entries
    }
}
