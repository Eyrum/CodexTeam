import Foundation

// Local, per-binding view of a job. Never persist or send these hints to the other Mac.
struct DevInboxItem: Identifiable {
    enum Filter: String, CaseIterable {
        case all, attention, sync, closed

        var label: String {
            switch self {
            case .all: "全部"
            case .attention: "待我处理"
            case .sync: "待同步"
            case .closed: "已关闭"
            }
        }
    }

    enum Attention: String {
        case conflict
        case restoreBinding = "restore_binding"
        case checkDelivery = "check_delivery"
        case reviewRequest = "review_request"
        case claim
        case reviewCancellation = "review_cancellation"
        case checkExecution = "check_execution"
        case answerQuestion = "answer_question"
        case reviewAnswer = "review_answer"
        case respondHelp = "respond_help"
        case reviewAdvice = "review_advice"
        case helpDeclined = "help_declined"
        case reviewChanges = "review_changes"
        case reviewDelivery = "review_delivery"
        case respondReview = "respond_review"
        case reviewRevision = "review_revision"
        case close

        var hint: String {
            switch self {
            case .conflict: "状态冲突，已保留本机记录。请双方核对原单。"
            case .restoreBinding: "请核对双方版本并恢复同一可信主题。"
            case .checkDelivery: "请先刷新状态，确认未送达后再按原 ID 重试。"
            case .reviewRequest: "请核对需求和仓库，决定是否批准。"
            case .claim: "已批准，请在对应仓库的项目会话中领取。"
            case .reviewCancellation: "请核对取消请求和会话。确认取消前请先停止执行。"
            case .checkExecution: "请核对分支、改动与会话后决定是否继续，勿重复领取。"
            case .answerQuestion: "接单方有疑问，请核对原需求并回复。"
            case .reviewAnswer: "发单方已回复，请核对后再继续。"
            case .respondHelp: "接单方请求协助，请本人决定是否提供建议。"
            case .reviewAdvice: "已收到协助建议，请先核实可行性和授权范围。"
            case .helpDeclined: "对方暂不协助，请本人决定如何继续。"
            case .reviewChanges: "请审查本机改动和测试。发布需另行授权。"
            case .reviewDelivery: "请核对交付内容和验收条件，决定是否验收。"
            case .respondReview: "请核对评审和原提交，回应意见或回传修复。推送需另行授权。"
            case .reviewRevision: "已收到评审回应，请重新核对当前提交、测试和 CI。"
            case .close: "请核对结果，确认可以关闭本单。"
            }
        }
    }

    enum Sync: String { case pending, conflict }
    enum Execution: String { case needsReview = "needs_review", running = "running_local" }

    let job: DevJob
    let sync: Sync?
    let replaying: Bool
    let execution: Execution?
    let attention: Attention?
    var id: UUID { job.id }

    init(job: DevJob, sync: Sync?, execution: Execution?, waking: Bool, lifecycleReady: Bool,
         replaying: Bool = false) {
        self.job = job
        self.sync = sync
        self.replaying = replaying && sync == .pending
        self.execution = execution
        // A closed job may still have a conflicting result or an outstanding receipt.
        if sync == .conflict {
            attention = .conflict
        } else if self.replaying {
            // Suppress action hints such as claim until the restored revision is confirmed.
            attention = lifecycleReady ? nil : .restoreBinding
        } else if !lifecycleReady && job.requiresLifecycle && (job.closed != true || sync == .pending) {
            attention = .restoreBinding
        } else if job.closed == true {
            attention = nil
        } else if job.incoming {
            if job.cancelRequest != nil && job.permits(.cancel) {
                attention = .reviewCancellation
            } else if waking || execution == .running {
                attention = nil
            } else {
                switch job.state {
                case .pending: attention = .reviewRequest
                case .approved: attention = .claim
                case .submitted where job.pendingPRReview != nil: attention = .respondReview
                case .claimed where execution == .needsReview: attention = .checkExecution
                case .claimed where job.unanswered != nil: attention = nil
                case .claimed where job.answers?.last?.questionId != job.progress?.answeredThrough:
                    switch job.answers?.last?.kind {
                    case .advice: attention = .reviewAdvice
                    case .declined: attention = .helpDeclined
                    default: attention = .reviewAnswer
                    }
                case .claimed where job.progress?.phase == "waiting_approval": attention = .reviewChanges
                default: attention = nil
                }
            }
        } else if job.state == .sending {
            attention = .checkDelivery
        } else if job.canAnswer {
            attention = job.helpToReview == nil ? .answerQuestion : .respondHelp
        } else if lifecycleReady && job.permits(.accept) {
            attention = job.prReplies == nil ? .reviewDelivery : .reviewRevision
        } else if lifecycleReady && job.permits(.close) {
            attention = .close
        } else {
            attention = nil
        }
    }

    func matches(_ filter: Filter) -> Bool {
        switch filter {
        case .all: true
        case .attention: attention != nil
        case .sync: sync != nil
        case .closed: job.closed == true
        }
    }

    func matchesSearch(_ query: String) -> Bool {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // Keep unqualified IDs scoped to tasks, including deep links from a plan.
        let upper = term.uppercased()
        if upper.hasPrefix("Q:") || upper.hasPrefix("R:") {
            let prefix = upper.dropFirst(2).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prefix.isEmpty else { return false }
            if upper.hasPrefix("Q:") {
                return job.questions?.contains { $0.questionId.uuidString.hasPrefix(prefix) } == true
            }
            return job.prReviews?.contains { $0.reviewId.uuidString.hasPrefix(prefix) } == true
        }
        return term.isEmpty || id.uuidString.hasPrefix(upper)
            || job.repository.localizedCaseInsensitiveContains(term)
    }

    var summary: [String:String] {
        var fields = ["taskId":id.uuidString, "repository":job.repository,
                      "direction":job.incoming ? "incoming":"outgoing", "state":job.state.rawValue]
        if job.cancelRequest != nil { fields["cancelRequested"] = "true" }
        if job.accepted == true { fields["accepted"] = "true" }
        if job.closed == true { fields["closed"] = "true" }
        if let questions = job.questions { fields["questionCount"] = String(questions.count) }
        if job.canAnswer { fields["questionId"] = job.unanswered?.questionId.uuidString }
        if let reviews = job.prReviews { fields["reviewCount"] = String(reviews.count) }
        fields["reviewId"] = job.pendingPRReview?.reviewId.uuidString
        fields["sync"] = sync?.rawValue
        if replaying { fields["replaying"] = "true" }
        fields["execution"] = execution?.rawValue
        fields["attention"] = attention?.rawValue
        return fields
    }
}

// Local-only details for a visual check after binding. Do not export task text.
struct RecoveryOverview {
    struct Row: Identifiable {
        let id: UUID
        let sequence: Int?
        let questions: Int
        let answers: Int
    }

    let rows: [Row]
    let attention, sync, closed: Int

    init(_ items: [DevInboxItem]) {
        rows = items.map { item in
            Row(id:item.id,sequence:item.job.progress?.seq,
                questions:item.job.questions?.count ?? 0,answers:item.job.answers?.count ?? 0)
        }
        attention = items.filter { $0.matches(.attention) }.count
        sync = items.filter { $0.matches(.sync) }.count
        closed = items.filter { $0.matches(.closed) }.count
    }
}

// Keep a task ID across uncertain sends of the same draft. Editing either
// field starts a new draft, even if the user later restores the old text.
struct DevSubmissionDraft {
    private(set) var taskID = UUID()
    var repository = "" {
        didSet { if !repository.utf8.elementsEqual(oldValue.utf8) { taskID = UUID() } }
    }
    var text = "" {
        didSet { if !text.utf8.elementsEqual(oldValue.utf8) { taskID = UUID() } }
    }

    var fields: [String:String] {
        ["taskId":taskID.uuidString, "repository":repository, "text":text]
    }

    mutating func acknowledge(_ sent: [String:String]) -> Bool {
        guard sent == fields else { return false }
        text = ""
        return true
    }
}
