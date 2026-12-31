import Foundation

struct DevProgress: Codable, Equatable, Sendable {
    let seq: Int
    let phase: String
    let message: String
    let updatedAt: Date
    // Only a progress change made after a reply can clear its inbox reminder.
    let answeredThrough: UUID?

    static let phases = ["developing", "testing", "waiting_approval", "publishing", "network_issue"]

    func validate() throws {
        guard seq > 0, Self.phases.contains(phase), updatedAt.timeIntervalSinceReferenceDate.isFinite,
              !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              message.utf8.count <= 240,
              message.rangeOfCharacter(from: .newlines) == nil,
              message.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Problem("请使用有效阶段及 1–240 字节的可共享单行摘要")
        }
    }
}

struct DevClarification: Codable, Equatable, Sendable {
    // No kind on either side preserves the original build 16 question/answer format.
    enum Kind: String, Codable, Sendable { case help, advice, declined }
    let questionId: UUID
    let text: String
    let kind: Kind?
    static let limit = 3
    static let refusal = "本次暂不协助"

    init(questionId: UUID, text: String, kind: Kind? = nil) {
        self.questionId = questionId
        self.text = text
        self.kind = kind
    }

    func matches(_ request: Self) -> Bool {
        guard questionId == request.questionId else { return false }
        switch (request.kind, kind) {
        case (nil,nil), (.help,.advice): return true
        case (.help,.declined): return text == Self.refusal
        default: return false
        }
    }
}

struct DevPRReview: Codable, Equatable, Sendable {
    static let limit = 3
    let reviewId: UUID
    let reviewedSHA: String
    let text: String
}

struct DevPRDelivery: Codable, Equatable, Sendable {
    let headSHA: String
    let tests: String
}

struct DevPRReply: Codable, Equatable, Sendable {
    let reviewId: UUID
    let text: String
    let delivery: DevPRDelivery?
}

// The provider is part of the immutable repository string. Old clients that
// only understand owner/repo cannot mistake a new order for a GitHub order.
struct CodeupRepository: Equatable, Sendable {
    static let prefix = "codeup:"
    let path: String

    init?(_ repository: String) {
        guard repository.hasPrefix(Self.prefix), repository.utf8.count <= 512 else { return nil }
        let path = String(repository.dropFirst(Self.prefix.count))
        let parts = path.split(separator:"/",omittingEmptySubsequences:false)
        guard parts.count >= 2, !path.lowercased().hasSuffix(".git"),
              parts.allSatisfy({ $0.range(of:#"\A[A-Za-z0-9][A-Za-z0-9_.-]*\z"#,options:.regularExpression) != nil })
        else { return nil }
        self.path = path
    }

    // localId is scoped to the target repository. Match the whole path and
    // canonical decimal ID without resolving aliases, redirects or escapes.
    func localID(_ url: String) -> Int? {
        let prefix = "https://codeup.aliyun.com/\(path)/change/"
        guard url.utf8.starts(with:prefix.utf8), url.utf8.count <= prefix.utf8.count + 19,
              let value = Int(url.dropFirst(prefix.count)), value > 0,
              url.utf8.elementsEqual((prefix + String(value)).utf8) else { return nil }
        return value
    }
}

// Expected values from the order, not an observation of the platform.
// Keep the author's identity, branches and numeric repository IDs independent.
struct CodeupReview: Equatable, Sendable {
    let task: UUID
    let upstream: String
    let localID: Int
    let url: String
    let sha: String
    let fixes: Int

    init?(_ job: DevJob) {
        guard job.state == .submitted, job.permits(.accept), job.validStoredReview,
              let repo = CodeupRepository(job.repository), let url = job.prURL, let localID = repo.localID(url),
              let head = job.headSHA, DevJob.validSHA(head) else { return nil }
        task = job.id
        upstream = job.repository
        self.localID = localID
        self.url = url
        sha = head.lowercased()
        fixes = job.prReplies?.compactMap(\.delivery).count ?? 0
    }

    // Only canonical ASCII fields validated above. Never include free text,
    // a command, a token, or options supplied by the other participant.
    var arguments: String {
        "--task \(task.uuidString) --upstream \(upstream) --url \(url) --sha \(sha)"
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
    var isCodeup: Bool { repository.hasPrefix(CodeupRepository.prefix) }
    var deliveryName: String { isCodeup ? "MR" : "PR" }
    var provider: String { isCodeup ? "Codeup" : "GitHub" }
    var stateLabel: String { state == .submitted ? "已回报 " + deliveryName : state.label }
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
    private(set) var questions: [DevClarification]?
    private(set) var answers: [DevClarification]?
    private(set) var prReviews: [DevPRReview]?
    private(set) var prReplies: [DevPRReply]?
    private(set) var originalDelivery: DevPRDelivery?

    var hasReview: Bool { cancelRequest != nil || accepted != nil || closed != nil || answers != nil || prReviews != nil }
    // Only final decisions bind the full delivery. Never replay a question,
    // cancellation request or review comment as an acceptance.
    var canResendDecision: Bool {
        !incoming && (accepted == true || closed == true) && accepted != false && closed != false
            && pendingPRReview == nil
            && DevLifecycle.validReview(state:state.rawValue,accepted:accepted == true,closed:closed == true)
    }
    var requiresPRReview: Bool { prReviews != nil || prReplies != nil || originalDelivery != nil }

    // Only complete local records have both sides of the review. Network
    // packets intentionally omit either the requests or the replies.
    var validStoredReview: Bool {
        guard requiresPRReview else { return true }
        guard state == .submitted, let prURL, let headSHA, let tests,
              let reviews = prReviews, (1...DevPRReview.limit).contains(reviews.count),
              (0...1).contains(reviews.count - (prReplies?.count ?? 0)) else { return false }
        let original = originalDelivery ?? DevPRDelivery(headSHA:headSHA,tests:tests)
        var replay = self
        replay.incoming = true
        replay.state = .claimed
        replay.prReviews = nil
        replay.prReplies = nil
        replay.originalDelivery = nil
        replay.accepted = nil
        replay.closed = nil
        do {
            replay = try replay.changing("dev_report",["prURL":prURL,"headSHA":original.headSHA,"tests":original.tests])
            for (index,review) in reviews.enumerated() {
                replay.incoming = false
                replay = try replay.requestingReview(review)
                if let replies = prReplies, index < replies.count {
                    replay.incoming = true
                    replay = try replay.respondingToReview(replies[index],reviewedSHA:review.reviewedSHA)
                }
            }
            replay.incoming = false
            if accepted == true { replay = try replay.applying(.accept) }
            if closed == true { replay = try replay.applying(.close) }
            replay.incoming = incoming
            return replay == self
        } catch { return false }
    }
    var requiresClarification: Bool { questions != nil || answers != nil || progress?.answeredThrough != nil }
    var requiresHelp: Bool {
        questions?.contains { $0.kind != nil } == true || answers?.contains { $0.kind != nil } == true
    }
    var requiresLifecycle: Bool { isCodeup || state == .completed || state == .cancelled || hasReview || requiresClarification || requiresPRReview }

    func permits(_ action: DevLifecycle.Action, executing: Bool = false) -> Bool {
        pendingPRReview == nil && DevLifecycle.permits(action, incoming:incoming, state:state.rawValue, requested:cancelRequest != nil,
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
        value.answers = nil
        value.prReviews = nil
        return value
    }

    // Requests are independent of progress. Acceptance and closure bind the full result.
    func reviewPacket() throws -> Self {
        guard !incoming, hasReview else { throw Problem("无发单端决定") }
        if accepted != nil || closed != nil { return self }
        var request = try Self(request:["taskId":id.uuidString,"repository":repository,"text":text])
        request.cancelRequest = cancelRequest
        request.answers = answers
        request.prReviews = prReviews
        return request
    }

    func receivingReview(_ update: Self, supportsClarification: Bool = false, supportsHelp: Bool = false,
                         supportsPRReview: Bool = false, supportsCodeup: Bool = false) throws -> Self {
        guard supportsCodeup || (!isCodeup && !update.isCodeup) else { throw Problem("未协商 Codeup MR") }
        guard incoming, !update.incoming, update.hasReview, update.accepted != false, update.closed != false,
              cancelRequest == nil || cancelRequest == update.cancelRequest,
              accepted == nil || update.accepted == true, closed == nil || update.closed == true,
              update.cancelRequest.map(DevLifecycle.validText) ?? true,
              DevLifecycle.validReview(state:state.rawValue, accepted:update.accepted == true, closed:update.closed == true)
        else { throw Problem("验收、关闭或取消请求冲突") }
        guard supportsClarification || (!requiresClarification && !update.requiresClarification),
              supportsHelp || (!requiresHelp && !update.requiresHelp),
              (closed == nil && accepted == nil && cancelRequest == nil) || answers == update.answers,
              (update.answers ?? []).starts(with:answers ?? []) else { throw Problem("澄清回复冲突或对端版本不支持") }
        guard supportsPRReview || (!requiresPRReview && !update.requiresPRReview) else { throw Problem("未协商 PR 评审") }
        var merged = self
        if update.prReviews != prReviews {
            guard let review = update.prReviews?.last else { throw Problem("评审记录丢失") }
            var owner = self
            owner.incoming = false
            merged.prReviews = try owner.requestingReview(review).prReviews
        }
        guard merged.pendingPRReview == nil || (update.accepted == nil && update.closed == nil)
        else { throw Problem("还有待回应的评审，不能验收或关闭") }
        merged.answers = update.answers
        try merged.validateClarifications()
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

    // GitHub-only validator, also used before building gh API paths.
    static func validRepository(_ repo: String) -> Bool {
        repo.range(of: #"\A[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9_.-]{1,100}\z"#, options:.regularExpression) != nil
            && !repo.hasSuffix("/.") && !repo.hasSuffix("/..")
    }

    func matchesDelivery(_ url: String) -> Bool {
        if isCodeup { return CodeupRepository(repository)?.localID(url) != nil }
        let prefix = "https://github.com/\(repository)/pull/"
        return Self.validRepository(repository) && url.utf8.starts(with:prefix.utf8)
            && String(url.dropFirst(prefix.count)).range(of:#"\A[1-9][0-9]{0,18}\z"#,options:.regularExpression) != nil
    }

    func matchesManualReview(_ sha: String) -> Bool {
        state == .submitted && prURL.map(matchesDelivery) == true &&
            Self.validSHA(sha) && sha.lowercased() == headSHA?.lowercased()
    }

    // Compare only shared delivery data. Direction and local UI state differ
    // between peers. Keep field boundaries and the order of every review.
    func deliveryFields() throws -> (current: [[String]], history: [[String]]) {
        guard state == .submitted, let prURL, matchesDelivery(prURL),
              let headSHA, Self.validSHA(headSHA), let tests, Self.valid(tests),
              validStoredReview else { throw Problem("交付或评审记录不完整，请核对原单") }
        var history: [[String]] = []
        if let originalDelivery {
            history.append(["original",originalDelivery.headSHA.lowercased(),originalDelivery.tests])
        }
        for (index,review) in (prReviews ?? []).enumerated() {
            history.append(["review",review.reviewId.uuidString,review.reviewedSHA.lowercased(),review.text])
            if let replies = prReplies, index < replies.count {
                let reply = replies[index]
                history.append(["reply",reply.reviewId.uuidString,reply.text])
                if let fix = reply.delivery {
                    history.append(["fix",fix.headSHA.lowercased(),fix.tests])
                }
            }
        }
        return ([[repository,prURL,headSHA.lowercased(),tests]],history)
    }

    init(request: [String:String]) throws {
        if let raw = request["taskId"] {
            guard let uuid = UUID(uuidString: raw) else { throw Problem("开发单 taskId 须为 UUID") }
            taskId = uuid
        } else { taskId = UUID() }
        guard let repo = request["repository"], Self.validRepository(repo) || CodeupRepository(repo) != nil,
              let description = request["text"], Self.valid(description) else {
            throw Problem("请提供 GitHub 上游 owner/repo 或 Codeup 上游 codeup:组织/仓库，以及 1–6000 字节的开发要求")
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
            let update = DevProgress(seq: seq + 1, phase: phase, message: message, updatedAt: Date(),
                                     answeredThrough:answers?.last?.questionId)
            try update.validate()
            job.progress = update
        case (.claimed,"dev_block"):
            guard let value = fields["text"], Self.valid(value) else { throw Problem("请填写可共享的阻塞原因") }
            job.state = .blocked
            job.reason = value
        case (.claimed,"dev_report"):
            guard let url = fields["prURL"], let sha = fields["headSHA"], let summary = fields["tests"],
                  matchesDelivery(url),
                  Self.validSHA(sha), Self.valid(summary) else {
                throw Problem("需要对应上游的 \(provider) \(deliveryName) 链接、40 位 headSHA 和测试摘要")
            }
            job.state = .submitted
            job.prURL = url
            job.headSHA = sha
            job.tests = summary
        default: throw Problem("开发单当前为「\(stateLabel)」，不允许此操作")
        }
        return job
    }

    func wireJSON(supportsProgress: Bool, supportsLifecycle: Bool = false, supportsClarification: Bool = false,
                  supportsHelp: Bool = false, supportsPRReview: Bool = false, supportsCodeup: Bool = false) throws -> String {
        guard supportsCodeup || !isCodeup else { throw Problem("未协商 Codeup MR") }
        guard supportsPRReview || !requiresPRReview else { throw Problem("对端不支持 PR 评审") }
        guard supportsHelp || !requiresHelp else { throw Problem("对端不支持原单求助") }
        guard supportsClarification || !requiresClarification else { throw Problem("对端不支持开发单澄清") }
        guard supportsLifecycle || !requiresLifecycle else { throw Problem("此单需双方升级并使用可信连接才能同步") }
        var snapshot = executionOnly
        if !supportsProgress { snapshot.progress = nil }
        return try snapshot.json()
    }

    func mirroring(_ snapshot: Self, supportsProgress: Bool = true, supportsLifecycle: Bool = false,
                   supportsClarification: Bool = false, supportsHelp: Bool = false, supportsPRReview: Bool = false,
                   supportsCodeup: Bool = false) throws -> Self {
        guard supportsCodeup || (!isCodeup && !snapshot.isCodeup) else { throw Problem("未协商 Codeup MR") }
        guard !snapshot.hasReview, supportsLifecycle || (!snapshot.requiresLifecycle && !requiresLifecycle)
        else { throw Problem("未协商生命周期或收到越权的发单端决定") }
        guard supportsClarification || (!requiresClarification && !snapshot.requiresClarification),
              supportsHelp || (!requiresHelp && !snapshot.requiresHelp),
              (snapshot.questions ?? []).starts(with:questions ?? []) else { throw Problem("澄清问题冲突或对端版本不支持") }
        guard supportsPRReview || (!requiresPRReview && !snapshot.requiresPRReview) else { throw Problem("未协商 PR 评审") }
        // A submitted result is immutable except for an exact response to our
        // outstanding review. Replay the one permitted change and compare all fields.
        if snapshot.prReplies != prReplies || snapshot.originalDelivery != originalDelivery {
            guard !incoming, let review = pendingPRReview, let reply = snapshot.prReplies?.last else {
                throw Problem("收到未经评审的 \(deliveryName) 变更")
            }
            var worker = self
            worker.incoming = true
            var updated = try worker.respondingToReview(reply,reviewedSHA:review.reviewedSHA)
            guard updated.executionOnly == snapshot else { throw Problem("评审回应与原单或交付历史不符") }
            updated.incoming = false
            return updated
        }
        var merged = try executionOnly.mirroringExecution(snapshot, supportsProgress:supportsProgress)
        merged.prReviews = prReviews
        merged.answers = answers
        try merged.validateClarifications()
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
            guard other.canRetainUpdates,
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
        verified.questions = other.questions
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

extension DevJob {
    var unanswered: DevClarification? {
        guard let last = questions?.last, last.questionId != answers?.last?.questionId else { return nil }
        return last
    }

    var canAsk: Bool {
        incoming && state == .claimed && cancelRequest == nil && unanswered == nil
            && (questions?.count ?? 0) < DevClarification.limit
    }

    var canAnswer: Bool { !incoming && state == .claimed && cancelRequest == nil && unanswered != nil }
    var helpToReview: DevClarification? { canAnswer && unanswered?.kind == .help ? unanswered : nil }

    func clarifying(_ action: String, questionId: UUID, text: String) throws -> Self {
        guard DevLifecycle.validText(text) else { throw Problem("请填写可共享的单行内容，最多 600 UTF-8 字节") }
        let entry = DevClarification(questionId:questionId,text:text,kind:action == "dev_request_help" ? .help : nil)
        var job = self
        switch (incoming,action) {
        case (true,"dev_clarify"), (true,"dev_request_help"):
            if questions?.contains(entry) == true { return self }
            guard canAsk, questions?.contains(where:{ $0.questionId == questionId }) != true else {
                throw Problem("仅开发中可发起新问题或求助。请核对待答项、取消请求和每单共 \(DevClarification.limit) 轮上限")
            }
            job.questions = (questions ?? []) + [entry]
        case (false,"dev_answer"):
            if answers?.contains(entry) == true { return self }
            guard helpToReview == nil else { throw Problem("求助须由发单方本人在开发单窗口处理") }
            guard canAnswer, unanswered?.questionId == questionId else { throw Problem("请核对原单当前待答的问题 ID") }
            job.answers = (answers ?? []) + [entry]
        default: throw Problem("仅接单方可提问，仅发单方可回复")
        }
        return job
    }

    // Only the local review window can send advice or decline. No model output
    // or unsent text is included when the reviewer declines.
    func resolvingHelp(questionId: UUID, advice: String?) throws -> Self {
        guard helpToReview?.questionId == questionId else { throw Problem("请重新核对待处理的求助") }
        let entry = DevClarification(questionId:questionId, text:advice ?? DevClarification.refusal,
                                     kind:advice == nil ? .declined : .advice)
        guard DevLifecycle.validText(entry.text) else { throw Problem("建议限非空单行、600 UTF-8 字节") }
        var job = self
        job.answers = (answers ?? []) + [entry]
        return job
    }

    private var canRetainUpdates: Bool {
        [.claimed, .submitted, .blocked, .completed, .cancelled].contains(state)
    }

    // Only a complete local job has both question and answer streams.
    // A wire snapshot can omit answers owned by the receiving peer.
    func validateStoredUpdates() throws {
        if let progress {
            guard canRetainUpdates else { throw Problem("开发单状态不能保留进度") }
            try progress.validate()
        }
        try validateClarifications()
    }

    // Each side owns an append-only stream. Validate their join after restoring
    // locally owned fields, including when a reply crosses a result or cancellation.
    private func validateClarifications() throws {
        guard requiresClarification else { return }
        let replies = answers ?? []
        guard let questions, (1...DevClarification.limit).contains(questions.count),
              canRetainUpdates,
              answers?.isEmpty != true, (0...1).contains(questions.count - replies.count),
              Set(questions.map(\.questionId)).count == questions.count,
              questions.allSatisfy({ $0.kind == nil || $0.kind == .help }),
              zip(questions,replies).allSatisfy({ $0.1.matches($0.0) }),
              (questions + replies).allSatisfy({ DevLifecycle.validText($0.text) }) else {
            throw Problem("开发单澄清记录不匹配")
        }
        if let id = progress?.answeredThrough, !replies.contains(where:{ $0.questionId == id }) {
            throw Problem("进度引用了未知的澄清回复")
        }
    }
}

extension DevJob {
    static func validSHA(_ value: String) -> Bool {
        value.range(of:#"\A[0-9a-fA-F]{40}\z"#, options:.regularExpression) != nil
    }

    var pendingPRReview: DevPRReview? {
        guard let last = prReviews?.last, last.reviewId != prReplies?.last?.reviewId else { return nil }
        return last
    }

    var canRequestReview: Bool {
        !incoming && state == .submitted && accepted == nil && closed == nil &&
            pendingPRReview == nil && (prReviews?.count ?? 0) < DevPRReview.limit
    }

    func requestingReview(_ review: DevPRReview) throws -> Self {
        guard !incoming, state == .submitted, accepted == nil, closed == nil,
              Self.validSHA(review.reviewedSHA), review.reviewedSHA.lowercased() == headSHA?.lowercased(),
              DevLifecycle.validText(review.text) else {
            throw Problem("请核对待验收 \(deliveryName) 的当前提交及评审内容，单行限 600 UTF-8 字节")
        }
        if pendingPRReview == review { return self }
        guard canRequestReview, prReviews?.contains(where:{ $0.reviewId == review.reviewId }) != true else {
            throw Problem("请使用新的评审 ID，每次只处理一轮，最多 \(DevPRReview.limit) 轮")
        }
        var job = self
        job.prReviews = (prReviews ?? []) + [review]
        return job
    }

    func respondingToReview(_ reply: DevPRReply, reviewedSHA: String) throws -> Self {
        guard incoming, state == .submitted, accepted == nil, closed == nil,
              let review = prReviews?.last, review.reviewId == reply.reviewId,
              Self.validSHA(reviewedSHA), reviewedSHA.lowercased() == review.reviewedSHA.lowercased(),
              DevLifecycle.validText(reply.text) else {
            throw Problem("请核对待回应的评审 ID、原提交和单行说明，最多 600 UTF-8 字节")
        }
        if prReplies?.last == reply { return self }
        guard pendingPRReview == review, let headSHA, let tests,
              headSHA.lowercased() == reviewedSHA.lowercased() else { throw Problem("评审已回应或原提交已变化") }
        var job = self
        if let delivery = reply.delivery {
            let sha = delivery.headSHA.lowercased()
            guard Self.validSHA(delivery.headSHA), DevLifecycle.validText(delivery.tests),
                  !((prReviews ?? []).contains { $0.reviewedSHA.lowercased() == sha }) else {
                throw Problem("修复需使用同一 \(deliveryName) 的新 40 位提交 SHA 和单行测试摘要，不能回退到已评审的提交")
            }
            job.originalDelivery = originalDelivery ?? DevPRDelivery(headSHA:headSHA,tests:tests)
            job.headSHA = delivery.headSHA
            job.tests = delivery.tests
        }
        job.prReplies = (prReplies ?? []) + [reply]
        return job
    }
}
