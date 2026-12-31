import Foundation

struct PairReceipt: AcceptanceReceipt {
    static let byteLimit = 8192

    // One list drives the live exercise and the offline checks. T3 reverses
    // direction. A and B have different inboxes even when the job agrees.
    struct Step: Sendable {
        let label: String
        let task: Int
        let state: DevJob.State
        let a, b, phase: String?
        let requested, accepted, closed, recovered: Bool
        let reviews, responses: Int

        init(_ label: String, _ task: Int, _ state: DevJob.State, a: String? = nil, b: String? = nil,
             phase: String? = nil, requested: Bool = false, accepted: Bool = false,
             closed: Bool = false, recovered: Bool = false, reviews: Int = 0, responses: Int = 0) {
            self.label = label
            self.task = task
            self.state = state
            self.a = a
            self.b = b
            self.phase = phase
            self.requested = requested
            self.accepted = accepted
            self.closed = closed
            self.recovered = recovered
            self.reviews = reviews
            self.responses = responses
        }

        var seq: Int? { phase == nil ? nil : (phase == "testing" ? 1 : 2) }
    }

    static let steps: [Step] = [
        .init("01",1,.pending,b:"review_request"),
        .init("02",1,.approved,b:"claim"),
        .init("03",1,.claimed,phase:"testing"),
        .init("03a",1,.claimed,a:"answer_question",phase:"testing"),
        .init("03b",1,.claimed,b:"review_answer",phase:"testing"),
        .init("03c",1,.claimed,a:"respond_help",phase:"testing"),
        .init("03d",1,.claimed,b:"review_advice",phase:"testing"),
        .init("04",1,.claimed,b:"check_execution",phase:"testing",recovered:true),
        .init("05",1,.claimed,b:"review_changes",phase:"waiting_approval"),
        .init("06",1,.completed,a:"review_delivery",phase:"waiting_approval"),
        .init("07a",1,.completed,a:"close",phase:"waiting_approval",accepted:true),
        .init("07b",1,.completed,phase:"waiting_approval",accepted:true,closed:true),
        .init("08a",2,.pending,b:"review_request"),
        .init("08b",2,.pending,b:"review_cancellation",requested:true),
        .init("09a",2,.cancelled,a:"close",requested:true),
        .init("09b",2,.cancelled,requested:true,closed:true),
        .init("10a",3,.pending,a:"review_request"),
        .init("10b",3,.rejected,b:"close"),
        .init("10c",3,.rejected,closed:true),
        .init("11a",4,.pending,b:"review_request"),
        .init("11b",4,.submitted,a:"review_delivery"),
        .init("12",4,.submitted,b:"respond_review",reviews:1),
        .init("13",4,.submitted,a:"review_revision",reviews:1,responses:1),
        .init("14a",4,.submitted,a:"close",accepted:true,reviews:1,responses:1),
        .init("14b",4,.submitted,accepted:true,closed:true,reviews:1,responses:1),
        .init("恢复原主题",4,.submitted,accepted:true,closed:true,reviews:1,responses:1)
    ]

    // Record observations, never the expected values or the full job digest.
    struct Point: Codable {
        let label, prefix: String
        let incoming: Bool
        let state: DevJob.State
        let seq: Int?
        let needsReview, accepted: Bool
        let review, reply, attention: String?
        let total, todo, pending, closed: Int
    }

    var version = AppVersion.version
    var build = AppVersion.build
    let run: UUID
    let mode, role: String
    let distinctBoots: [Int]  // first connection and reconnect, no identifiers
    let points: [Point]

    var filename: String { "pair-\(run.uuidString)-\(role).json" }
    var roleDescription: String { "\(role) 端" }

    func validate() throws {
        guard version == AppVersion.version, build == AppVersion.build, ["A","B"].contains(role),
              ["local","bonjour","lan"].contains(mode),
              distinctBoots == (mode == "lan" ? [2,2] : [1,1]) else {
            throw Problem("待验 · 构建、角色、模式或两次连接的启动会话数不符")
        }
        guard points.count == Self.steps.count else { throw Problem("待验 · 双机检查点缺失或重复") }
        var prefixes = [String]()
        var review: String?
        for (point,step) in zip(points,Self.steps) {
            if prefixes.count < step.task { prefixes.append(point.prefix) }
            if step.reviews > 0 && review == nil {
                guard let id = point.review, Self.validPrefix(id) else { throw Problem("待验 · \(role) 端步骤 \(step.label) · 评审编号缺失或无效") }
                review = id
            }
            let expected = role == "A" ? step.a : step.b
            // Only describe expected steps and field names. Never echo file values.
            let location = "待验 · \(role) 端步骤 \(step.label)"
            guard point.label == step.label else { throw Problem(location + " · 检查点顺序不符") }
            var issues = [String]()
            if point.prefix != prefixes[step.task-1] { issues.append("单号") }
            if point.incoming != (step.task == 3 ? role == "A" : role == "B") { issues.append("方向") }
            if point.state != step.state { issues.append("单据状态") }
            if point.seq != step.seq { issues.append("进度序号") }
            if point.needsReview != step.recovered { issues.append("恢复复核标记") }
            if point.accepted != step.accepted { issues.append("验收标记") }
            if point.review != review { issues.append("评审编号") }
            if point.reply != (step.responses == 0 ? nil : review) { issues.append("回应编号") }
            if point.attention != expected { issues.append("待办类型") }
            if point.total != step.task { issues.append("总单数") }
            if point.todo != (expected == nil ? 0 : 1) { issues.append("待办数") }
            if point.pending != 0 { issues.append("待同步数") }
            if point.closed != (step.closed ? step.task : step.task-1) { issues.append("关闭数") }
            if !issues.isEmpty { throw Problem(location + " · " + issues.joined(separator:"、") + "不符") }
        }
        guard Set(prefixes).count == 4, prefixes.allSatisfy(Self.validPrefix) else {
            throw Problem("待验 · 四张模拟单的编号无效或重复")
        }
    }

    static func verify(in folder: URL, savingTo destination: String? = nil) throws -> String {
        let records = try load(in:folder,maximumRoles:2).sorted { $0.role < $1.role }
        let first = records[0]
        guard records.allSatisfy({ $0.run == first.run && $0.mode == first.mode })
        else { throw Problem("待验 · 两端轮次或模式不一致") }
        try requireRoles(records,by:\.role,expected:["A","B"]) { "\($0) 端" }
        let a = records[0], b = records[1]
        for (left,right) in zip(a.points,b.points) {
            guard left.prefix == right.prefix, left.review == right.review, left.reply == right.reply
            else { throw Problem("待验 · 步骤 \(left.label) 的两端单号或评审编号不一致") }
        }
        if let destination { try saveCopies(records,to:destination) }
        let kind = a.mode == "lan" ? "双机局域网记录一致 · 现场仍需人工核对"
            : (a.mode == "bonjour" ? "同机 Bonjour " : "本机回环") + "记录一致 · 双机待验"
        let ids = a.points.filter { ["01","08a","10a","11a"].contains($0.label) }.map(\.prefix)
        let last = a.points[a.points.count-1]
        return "\(kind) · 构建 \(a.build) · 轮次 \(a.run.uuidString) · 14 步 · \(a.points.count) 个检查点\n"
            + "T1–T4 \(ids.joined(separator:" / ")) · 重连和评审回执一致 · 全部 \(last.total) / 待办 \(last.todo) / 待同步 \(last.pending) / 关闭 \(last.closed)"
    }
}
