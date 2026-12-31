import Foundation

// Only the repository, PR number and commit SHA go to GitHub. The expected identity, task,
// credentials and response body are never added to the job or its sync packets.
struct GitHubPR: Sendable, Equatable {
    let job: DevJob
    let binding: UUID
    let fork: String
    let author: String
    let base: String
    let number: Int

    struct Checked: Sendable {
        let request: GitHubPR
        let baseSHA: String
        let ci: GitHubCI
    }

    struct CIChanged: LocalizedError {
        let latest: Checked
        var errorDescription: String? { "CI 结果已变化，请核实最新结果后重新确认。" }
    }

    // Only compare two successful reads in one sheet, against exactly the
    // same delivery, base and trusted binding. Never carry over confirmation.
    struct Review {
        private(set) var checked: Checked?
        private(set) var history = GitHubCI.History()
        var changes: [GitHubCI.Change] { history.changes }
        var reviewed = false
        static let refreshLimit = 10
        static let refreshSeconds = 30
        private(set) var remaining = 0

        var canFollow: Bool { checked?.ci.state.canFollow == true }

        mutating func follow(_ enabled: Bool) {
            remaining = enabled && canFollow ? Self.refreshLimit : 0
        }

        mutating func replace(with latest: Checked, source: GitHubCI.History.Source = .manual) {
            reviewed = false
            if let old = checked, old.request == latest.request, old.baseSHA == latest.baseSHA {
                if remaining > 0 { remaining -= 1 }
            } else {
                history = GitHubCI.History()
                remaining = 0
            }
            history.record(latest.ci,source:source)
            checked = latest
            if !canFollow { remaining = 0 }
        }
    }

    init(job: DevJob, binding: UUID, fork: String, author: String, base: String) throws {
        let prefix = "https://github.com/\(job.repository)/pull/"
        guard job.state == .submitted, job.permits(.accept),
              let sha = job.headSHA, DevJob.validSHA(sha),
              let url = job.prURL, url.hasPrefix(prefix),
              let number = Int(url.dropFirst(prefix.count)), number > 0, url == prefix + String(number)
        else { throw Problem("请先确认原单为待验收的 GitHub PR，且评审均已回应。") }
        // Revalidate even restored records before constructing a gh endpoint.
        guard DevJob.validRepository(job.repository), DevJob.validRepository(fork),
              fork.lowercased() != job.repository.lowercased(),
              author.range(of:#"\A[A-Za-z0-9][A-Za-z0-9-]{0,38}\z"#,options:.regularExpression) != nil,
              DevLifecycle.validText(base), !base.contains(" ")
        else { throw Problem("请填写事先约定的来源 fork、作者账号和目标分支。") }
        self.job = job
        self.binding = binding
        self.fork = fork
        self.author = author
        self.base = base
        self.number = number
    }

    struct Pull: Decodable {
        struct User: Decodable { let login: String }
        struct Repo: Decodable { let full_name: String; let fork: Bool }
        struct Branch: Decodable { let repo: Repo?; let ref: String; let sha: String }
        let number: Int
        let user: User
        let head: Branch
        let base: Branch
        let state: String
        let draft: Bool
        let body: String?
    }

    static func openPull(_ data: Data, repository: String, number: Int) throws -> Pull {
        guard let pr = try? JSONDecoder().decode(Pull.self,from:data) else {
            throw Problem("GitHub 返回的 PR 信息不完整，请重试。")
        }
        guard pr.number == number, pr.base.repo?.full_name.lowercased() == repository.lowercased() else {
            throw Problem("PR 编号或上游仓库不符。")
        }
        guard pr.state == "open", !pr.draft else { throw Problem("PR 已关闭、已合并或仍为草稿。") }
        guard DevJob.validSHA(pr.base.sha), !pr.base.ref.isEmpty else { throw Problem("基准提交或目标分支无效。") }
        return pr
    }

    private func check(_ data: Data) throws -> String {
        let pr = try Self.openPull(data,repository:job.repository,number:number)
        guard pr.base.ref.utf8.elementsEqual(base.utf8) else {
            throw Problem("目标分支或基准提交不符。")
        }
        guard let source = pr.head.repo, source.fork, source.full_name.lowercased() == fork.lowercased() else {
            throw Problem("来源 fork 不符或已删除。")
        }
        guard pr.user.login.lowercased() == author.lowercased() else { throw Problem("PR 作者不符。") }
        guard DevJob.validSHA(pr.head.sha), pr.head.sha.lowercased() == job.headSHA?.lowercased() else {
            let current = DevJob.validSHA(pr.head.sha) ? String(pr.head.sha.prefix(12)) : "未知"
            throw Problem("GitHub 当前提交 \(current) 与原单不符。请核对差异，并在原单评审中回传实际修复。")
        }
        // Keep the ASCII identifier boundaries in sync with verify_pr.py.
        // A task embedded in a longer ticket name does not identify this PR.
        let pattern = "(?<![A-Za-z0-9_-])(?i:" + job.id.uuidString + ")(?![A-Za-z0-9_-])"
        guard pr.body?.range(of:pattern,options:.regularExpression) != nil else {
            throw Problem("请在 PR 正文中单独列出本单的完整 UUID，前后用空格或换行分隔。")
        }
        return pr.base.sha.lowercased()
    }

    enum Resource: Equatable, Sendable {
        case metadata, checks(Int), statuses(Int)
    }
    typealias Reader = @Sendable (GitHubPR, Resource) async throws -> Data

    // On initial inspection, validate the PR before querying its commit. At
    // confirmation, read the PR last so a push during the CI query is caught.
    func inspect(final: Bool, read: @escaping Reader) async throws -> Checked {
        guard let head = job.headSHA else { throw Problem("缺少交付提交号。") }
        let initial = final ? nil : try await check(read(self,.metadata))
        let ci = try await GitHubCI.fetch(sha:head) { resource in try await read(self,resource) }
        try Task.checkCancellation()
        let baseline: String
        if let initial { baseline = initial }
        else { baseline = try await check(read(self,.metadata)) }
        return Checked(request:self,baseSHA:baseline,ci:ci)
    }

    // Call gh directly, outside any project. No shell, stdin, cached responses or raw
    // diagnostics. Read the pipe off the main actor and limit both wait and output.
    static let read: Reader = { request,resource in
        try Task.checkCancellation()
        guard let sha = request.job.headSHA else { throw Problem("缺少交付提交号。") }
        return try await fetch(resource,repository:request.job.repository,number:request.number,sha:sha)
    }

    static let checkFields = "{id,name,head_sha,status,conclusion,completed_at,details_url,app_id:.app.id}"

    static func fetch(_ resource: Resource, repository: String, number: Int, sha: String) async throws -> Data {
        try Task.checkCancellation()
        guard DevJob.validRepository(repository), number > 0, DevJob.validSHA(sha) else {
            throw Problem("仓库、PR 编号或提交号无效。")
        }
        let root = "repos/\(repository)"
        let commit = root + "/commits/" + sha
        let path: String
        let fields: String?
        switch resource {
        case .metadata:
            path = "\(root)/pulls/\(number)"
            fields = nil
        case .checks(let page):
            path = "\(commit)/check-runs?filter=latest&per_page=100&page=\(page)"
            fields = "{total_count,check_runs:[.check_runs[] | \(Self.checkFields)]}"
        case .statuses(let page):
            path = "\(commit)/status?per_page=100&page=\(page)"
            fields = "{total_count,sha,state,statuses:[.statuses[] | {id,context,state,updated_at}]}"
        }
        return try await Task.detached(priority:.userInitiated) { try Self.get(path,fields:fields) }.value
    }

    // Only fixed, local diagnostics may be included in a CI page error.
    enum ReadFailure: String, LocalizedError {
        case missingCLI = "未找到 GitHub CLI。请安装 gh 并登录 github.com，或使用独立人工核对。"
        case launch = "无法运行 GitHub CLI，请检查本机安装。"
        case oversized = "GitHub 返回的数据过大，已停止核对。"
        case unavailable = "未能读取 GitHub，请核对 gh 登录、仓库权限和网络后重试。"

        var errorDescription: String? { rawValue }
    }

    static func get(_ path: String, fields: String? = nil) throws -> Data {
        guard path.hasPrefix("repos/") else { throw Problem("GitHub 请求路径无效。") }
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let candidates = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", home.appendingPathComponent(".local/bin/gh").path]
        guard let gh = candidates.first(where:fm.isExecutableFile(atPath:)) else {
            throw ReadFailure.missingCLI
        }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath:gh)
        process.currentDirectoryURL = home
        var arguments = ["api","--hostname","github.com","--method","GET",path]
        if let fields { arguments += ["--jq",fields] }
        process.arguments = arguments
        var environment = try Codex.network().env
        environment["GH_PROMPT_DISABLED"] = "1"
        environment["GH_NO_UPDATE_NOTIFIER"] = "1"
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = pipe
        do { try process.run() } catch { throw ReadFailure.launch }
        let timeout = DispatchWorkItem {
            if process.isRunning { kill(process.processIdentifier,SIGKILL) }
        }
        DispatchQueue.global().asyncAfter(deadline:.now() + 20,execute:timeout)
        defer { timeout.cancel() }
        var data = Data()
        while true {
            let chunk = pipe.fileHandleForReading.readData(ofLength:32_768)
            if chunk.isEmpty { break }
            data.append(chunk)
            if data.count > 1_048_576 {
                if process.isRunning { kill(process.processIdentifier,SIGKILL) }
                process.waitUntilExit()
                throw ReadFailure.oversized
            }
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ReadFailure.unavailable
        }
        return data
    }
}
