import Foundation

struct DevProgress: Codable, Equatable, Sendable {
    let seq: Int
    let phase: String
    let message: String
    let updatedAt: Date

    static let phases = ["developing", "testing", "waiting_approval", "publishing", "network_issue"]

    func validate() throws {
        guard seq > 0, Self.phases.contains(phase),
              !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              message.utf8.count <= 240,
              message.rangeOfCharacter(from: .newlines) == nil,
              message.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Problem("请使用有效阶段及 1–240 字节的可共享单行摘要")
        }
    }
}

struct DevJob: Codable, Identifiable, Equatable, Sendable {
    enum State: String, Codable, Sendable {
        case sending, pending, approved, claimed, rejected, submitted, blocked, completed, cancelled

        var label: String {
            switch self {
            case .sending: "待确认送达"
            case .pending: "待本机批准"
            case .approved: "待领取"
            case .claimed: "开发中"
            case .rejected: "已拒绝"
            case .submitted: "已回报 PR"
            case .blocked: "已阻塞"
            case .completed: "已完成"
            case .cancelled: "已取消"
            }
        }
    }

    let taskId: UUID
    var id: UUID { taskId }
    let repository: String
    let text: String
    private(set) var incoming = false
    private(set) var state = State.sending
    private(set) var progress: DevProgress?
    private(set) var prURL: String?
    private(set) var headSHA: String?
    private(set) var tests: String?
    private(set) var reason: String?
    private(set) var completion: String?
    private(set) var cancelRequest: String?
    private(set) var accepted: Bool?
    private(set) var closed: Bool?

    var hasReview: Bool { cancelRequest != nil || accepted != nil || closed != nil }
    var requiresLifecycle: Bool { state == .completed || state == .cancelled || hasReview }

    func permits(_ action: DevLifecycle.Action, executing: Bool = false) -> Bool {
        DevLifecycle.permits(action, incoming:incoming, state:state.rawValue, requested:cancelRequest != nil,
                             accepted:accepted == true, closed:closed == true, executing:executing)
    }

    func applying(_ action: DevLifecycle.Action, note: String = "", executing: Bool = false) throws -> Self {
        guard permits(action, executing:executing) else { throw Problem("当前角色或任务状态不允许此操作") }
        if action == .complete || action == .cancel || action == .requestCancel {
            guard DevLifecycle.validText(note) else { throw Problem("请输入可共享的单行说明，最多 600 字节") }
        }
        var job = self
        switch action {
        case .complete: job.state = .completed; job.completion = note
        case .cancel: job.state = .cancelled; job.reason = note
        case .requestCancel: job.cancelRequest = note
        case .accept: job.accepted = true
        case .close: job.closed = true
        }
        return job
    }

    var executionOnly: Self {
        var value = self
        value.cancelRequest = nil
        value.accepted = nil
        value.closed = nil
        return value
    }

    // Requests are independent of progress. Acceptance and closure bind the full result.
    func reviewPacket() throws -> Self {
        guard !incoming, hasReview else { throw Problem("无发单端决定") }
        if accepted != nil || closed != nil { return self }
        var request = try Self(request:["taskId":id.uuidString,"repository":repository,"text":text])
        request.cancelRequest = cancelRequest
        return request
    }

    func receivingReview(_ update: Self) throws -> Self {
        guard incoming, !update.incoming, update.hasReview, update.accepted != false, update.closed != false,
              cancelRequest == nil || cancelRequest == update.cancelRequest,
              accepted == nil || update.accepted == true, closed == nil || update.closed == true,
              update.cancelRequest.map(DevLifecycle.validText) ?? true,
              DevLifecycle.validReview(state:state.rawValue, accepted:update.accepted == true, closed:update.closed == true)
        else { throw Problem("验收、关闭或取消请求冲突") }
        var merged = self
        merged.cancelRequest = update.cancelRequest
        merged.accepted = update.accepted
        merged.closed = update.closed
        var expected = merged
        expected.incoming = false
        guard try expected.reviewPacket() == update else { throw Problem("发单端确认的内容与本机结果不一致") }
        return merged
    }

    private static func valid(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.utf8.count <= 6000
    }

    init(request: [String:String]) throws {
        if let raw = request["taskId"] {
            guard let uuid = UUID(uuidString: raw) else { throw Problem("开发单 taskId 须为 UUID") }
            taskId = uuid
        } else { taskId = UUID() }
        guard let repo = request["repository"],
              repo.range(of: #"\A[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9_.-]{1,100}\z"#, options:.regularExpression) != nil,
              !repo.hasSuffix("/."), !repo.hasSuffix("/.."),
              let description = request["text"], Self.valid(description) else {
            throw Problem("请提供 GitHub 上游 owner/repo 和 1–6000 字节的开发要求")
        }
        repository = repo
        text = description
    }

    func received() throws -> Self {
        var job = try DevJob(request:["taskId":id.uuidString, "repository":repository, "text":text])
        guard self == job else { throw Problem("开发单初始状态无效") }
        job.incoming = true
        job.state = .pending
        return job
    }

    func changing(_ action: String, _ fields: [String:String] = [:]) throws -> Self {
        guard incoming else { throw Problem("仅接单端可更新开发单") }
        var job = self
        switch (state, action) {
        case (.submitted,"dev_report") where fields["prURL"] == prURL && fields["headSHA"] == headSHA && fields["tests"] == tests:
            return self
        case (.blocked,"dev_block") where fields["text"] == reason:
            return self
        case (.pending,"approve"): job.state = .approved
        case (.pending,"reject"), (.approved,"reject"): job.state = .rejected
        case (.approved,"dev_claim"):
            guard fields["repository"] == repository else { throw Problem("请核对项目的上游仓库") }
            job.state = .claimed
        case (.claimed,"dev_progress"):
            guard let phase = fields["phase"], let message = fields["message"] else {
                throw Problem("缺少进度阶段或摘要")
            }
            if let progress, progress.phase == phase && progress.message == message { return self }
            let seq = progress?.seq ?? 0
            guard seq < Int.max else { throw Problem("进度序号已达上限") }
            let update = DevProgress(seq: seq + 1, phase: phase, message: message, updatedAt: Date())
            try update.validate()
            job.progress = update
        case (.claimed,"dev_block"):
            guard let value = fields["text"], Self.valid(value) else { throw Problem("请填写可共享的阻塞原因") }
            job.state = .blocked
            job.reason = value
        case (.claimed,"dev_report"):
            let prefix = "https://github.com/\(repository)/pull/"
            guard let url = fields["prURL"], let sha = fields["headSHA"], let summary = fields["tests"],
                  url.hasPrefix(prefix),
                  String(url.dropFirst(prefix.count)).range(of:#"\A[1-9][0-9]{0,18}\z"#, options:.regularExpression) != nil,
                  sha.range(of:#"\A[0-9a-fA-F]{40}\z"#, options:.regularExpression) != nil, Self.valid(summary) else {
                throw Problem("需要对应上游的 GitHub PR 链接、40 位 headSHA 和测试摘要")
            }
            job.state = .submitted
            job.prURL = url
            job.headSHA = sha
            job.tests = summary
        default: throw Problem("开发单当前为「\(state.label)」，不允许此操作")
        }
        return job
    }

    func wireJSON(supportsProgress: Bool, supportsLifecycle: Bool = false) throws -> String {
        guard supportsLifecycle || !requiresLifecycle else { throw Problem("此单需双方升级并使用可信连接才能同步") }
        var snapshot = executionOnly
        if !supportsProgress { snapshot.progress = nil }
        return try snapshot.json()
    }

    func mirroring(_ snapshot: Self, supportsProgress: Bool = true, supportsLifecycle: Bool = false) throws -> Self {
        guard !snapshot.hasReview, supportsLifecycle || (!snapshot.requiresLifecycle && !requiresLifecycle)
        else { throw Problem("未协商生命周期或收到越权的发单端决定") }
        var merged = try executionOnly.mirroringExecution(snapshot, supportsProgress:supportsProgress)
        merged.cancelRequest = cancelRequest
        merged.accepted = accepted
        merged.closed = closed
        return merged
    }

    private func mirroringExecution(_ snapshot: Self, supportsProgress: Bool) throws -> Self {
        var other = snapshot
        if !supportsProgress {
            guard other.progress == nil else { throw Problem("对端未协商进度同步") }
            // An older peer cannot echo the last known progress.
            other.progress = progress
        }
        if let update = other.progress {
            try update.validate()
            guard [.claimed, .submitted, .blocked, .completed, .cancelled].contains(other.state),
                  update == progress || update.seq > (progress?.seq ?? 0) else {
                throw Problem("开发单进度冲突")
            }
        } else if progress != nil {
            throw Problem("开发单进度丢失")
        }
        guard !incoming, other.incoming, id == other.id, repository == other.repository, text == other.text,
              other.state != .sending else { throw Problem("开发单回执不匹配") }
        var next = other
        next.incoming = false
        if self == next { return self }
        switch state {
        case .sending, .pending: break
        case .approved where [.claimed,.submitted,.blocked,.rejected,.completed,.cancelled].contains(other.state): break
        case .claimed where [.claimed,.submitted,.blocked,.completed,.cancelled].contains(other.state): break
        default: throw Problem("开发单状态冲突")
        }
        var verified = self
        verified.incoming = true
        verified.state = other.state
        verified.progress = other.progress
        if other.state == .completed || other.state == .cancelled {
            verified.state = .claimed
            verified = try verified.applying(other.state == .completed ? .complete : .cancel,
                                             note:other.completion ?? other.reason ?? "")
        } else if other.state == .submitted {
            verified.state = .claimed
            verified = try verified.changing("dev_report", ["prURL":other.prURL ?? "", "headSHA":other.headSHA ?? "", "tests":other.tests ?? ""])
        } else if other.state == .blocked {
            verified.state = .claimed
            verified = try verified.changing("dev_block", ["text":other.reason ?? ""])
        }
        guard verified == other else { throw Problem("开发单回执无效") }
        return next
    }

    func queuedJSON() throws -> String {
        var fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(self)) as? [String:Any] ?? [:]
        fields["syncPending"] = true
        return String(decoding:try JSONSerialization.data(withJSONObject:fields,options:.sortedKeys),as:UTF8.self)
    }

    func json() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding:try encoder.encode(self),as:UTF8.self)
    }
}
