import CryptoKit
import Darwin
import Foundation

// This executable uses a separate, temporary trust domain. No application keychain or MCP inbox.
struct SessionKey: DeviceKeyStore {
    let data: Data
    func load() async throws -> Data { data }
    func save(_ key: Data) async throws { throw Problem("验收禁止保存设备密钥") }
    func remove() async throws { throw Problem("验收禁止撤销设备信任") }
}

@main @MainActor final class PairAcceptance {
    private let peer: Peer
    private let host: Bool
    private let mode: String
    private let topic: Topic
    private let box: URL
    private let receipts: URL
    private let bootTag: String
    private var distinctBoots = [Int]()
    private var points = [PairReceipt.Point]()
    private let repo = "fixture/inbox"
    private let start = ProcessInfo.processInfo.systemUptime
    private var ids: [UUID] = []
    private var requests: [String] = []
    private var replies: [String] = []
    private var stage = "启动"
    private var role: String { host ? "A" : "B" }

    static func main() async {
        do {
            let args = CommandLine.arguments
            if args.count == 2, args[1] == "--version" {
                print("CodexTeamPair \(AppVersion.version) \(AppVersion.build)")
                return
            }
            if args.dropFirst().first == "field-team" {
                guard args.count == 2 || (args.count == 3 && args[2].hasPrefix("/")) else {
                    throw Problem("待验 · 请留空或指定一份多人记录目录的完整路径")
                }
                let folder = args.count == 3 ? URL(fileURLWithPath:args[2],isDirectory:true) : nil
                print(try TeamReceipt.fieldChecklist(in:folder))
                return
            }
            if let action = args.dropFirst().first, ["inspect-team","inspect-pair"].contains(action) {
                guard args.count == 3 else { throw Problem("待验 · 请指定一份 JSON 文件") }
                if action == "inspect-pair" { print(try PairReceipt.inspect(path:args[2])) }
                else { print(try TeamReceipt.inspect(path:args[2])) }
                return
            }
            if let action = args.dropFirst().first, ["verify-team","verify-pair"].contains(action) {
                let save = args.count == 4 && args[3] == "--save"
                guard (args.count == 3 || save), !args[2].isEmpty else { throw Problem("待验 · 请指定本轮记录目录") }
                let destination = save ? ProcessInfo.processInfo.environment["CODEXTEAM_RECEIPT_DESTINATION"] : nil
                if save && destination == nil { throw Problem("未另存 · 请指定本机新目录") }
                let folder = URL(fileURLWithPath:args[2],isDirectory:true)
                if action == "verify-pair" { print(try PairReceipt.verify(in:folder,savingTo:destination)) }
                else { print(try TeamReceipt.verify(in:folder,savingTo:destination)) }
                return
            }
            if let role = CommandLine.arguments.dropFirst().first, ["coordinator","member"].contains(role) {
                try await TeamAcceptance().run()
                return
            }
            let runner = try PairAcceptance()
            defer { runner.peer.stop() }
            do { try await runner.run() }
            catch { throw Problem("[\(runner.role)] \(runner.stage) · \(error.localizedDescription)") }
        } catch {
            FileHandle.standardError.write(Data("FAIL \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    private init() throws {
        let args = CommandLine.arguments
        guard let output = ProcessInfo.processInfo.environment["PAIR_RECEIPTS"], !output.isEmpty,
              args.count == 4, ["host","join"].contains(args[1]), ["local","bonjour","lan"].contains(args[2]),
              let line = readLine(), let key = Data(base64Encoded:line), key.count == 32 else {
            throw Problem("验收参数或临时配对码无效")
        }
        host = args[1] == "host"
        mode = args[2]
        box = URL(fileURLWithPath:args[3],isDirectory:true)
        receipts = URL(fileURLWithPath:output,isDirectory:true)
        topic = try Topic("CodexTeam","inbox-" + AppVersion.build)
        let path = box.appendingPathComponent(UUID().uuidString + ".sqlite")
        peer = Peer(store:SessionKey(data:key),historyURL:path,quota:ModelQuota(limit:0))
        peer.testing = mode == "local"
        bootTag = try Self.bootTag(key:key)
    }

    static func bootTag(key: Data) throws -> String {
        // A boot-scoped, per-run comparison only. Do not share network addresses or hardware IDs.
        var boot = [CChar](repeating:0,count:128)
        var length = boot.count
        guard sysctlbyname("kern.bootsessionuuid",&boot,&length,nil,0) == 0,
              let uuid = UUID(uuidString:String(decoding:boot.prefix(while: { $0 != 0 }).map { UInt8(bitPattern:$0) },as:UTF8.self))
        else { throw Problem("无法区分两端系统启动会话") }
        return Data(HMAC<SHA256>.authenticationCode(for:Data(uuid.uuidString.utf8),
                                                    using:SymmetricKey(data:key))).base64EncodedString()
    }

    static var native: Bool {
        var virtual: Int32 = -1
        var size = MemoryLayout.size(ofValue:virtual)
        return sysctlbyname("kern.hv_vmm_present",&virtual,&size,nil,0) == 0 && virtual == 0
    }

    private func log(_ message: String) {
        print("[\(role)] \(message)")
        fflush(nil)
    }

    private func wait(_ label: String, seconds: Double = 15, until condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while !condition() {
            guard peer.syncConflicts.isEmpty else { throw Problem("同步冲突 · " + label) }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw Problem("等待超时 · " + label + " · " + peer.status)
            }
            peer.tick()
            try await Task.sleep(for:.milliseconds(40))
        }
    }

    // B signals after checking its local state. A replies only after its own checks have finished.
    private func exchange(_ name: String, _ value: String) async throws -> String {
        if !host { peer.checkpoint(name,value:value) }
        try await wait("对端核对 " + name) { peer.checkpoints[name] != nil }
        guard let remote = peer.checkpoints[name] else { throw Problem("缺少对端核对结果") }
        if host { peer.checkpoint(name,value:value) }
        return remote
    }

    private func verifyConnection(_ label: String) async throws {
        guard peer.trustedMode, peer.remoteInfo == RuntimeInfo.local, peer.canRetry,
              peer.lifecycleBinding != nil, peer.supportsHelp, peer.supportsPRReview, peer.intake.isEmpty, peer.waking == nil else {
            throw Problem("连接能力、构建、主题或接单状态不符")
        }
        let other = try await exchange(label,bootTag)
        guard Data(base64Encoded:other)?.count == 32 else { throw Problem("无法核对对端系统") }
        if !distinctBoots.isEmpty, peer.checkpoints["首次连接"] != other {
            throw Problem("重连后对端启动会话变化")
        }
        distinctBoots.append(other == bootTag ? 1 : 2)
        let distinctLAN = other != bootTag && Self.native && peer.usesLAN
        if mode == "lan" {
            guard distinctLAN else { throw Problem("双机验收要求不同的启动会话、非虚拟机和非回环的局域网连接") }
        } else {
            guard other == bootTag && !distinctLAN else { throw Problem("本机自测未能排除双机判定") }
        }
        log("\(label) · \(RuntimeInfo.local.label) · 可信连接 · \(mode == "lan" ? "不同系统，局域网" : "同机，排除双机通过")")
    }

    private func connect() async throws {
        stage = "建立可信连接"
        let address = box.appendingPathComponent("listener")
        if host {
            try await peer.hostTrusted(mode == "local" ? "127.0.0.1" : "0.0.0.0")
            try await wait("启动监听") { !peer.trustedAddress.isEmpty }
            if mode == "local" { try Data(peer.trustedAddress.utf8).write(to:address,options:.atomic) }
        } else if mode == "local" {
            try await wait("本机监听地址") { FileManager.default.fileExists(atPath:address.path) }
            try await peer.joinTrusted(String(contentsOf:address,encoding:.utf8))
        } else {
            try await peer.findTrusted()
        }
        log(mode == "local" ? "等待回环连接" : "等待 Bonjour 可信连接")
        try await wait("连接另一端",seconds:mode == "lan" ? 180 : 30) { peer.online }
        try peer.bind(topic)
        try await wait("确认测试主题") { peer.lifecycleBinding != nil }
        try await verifyConnection("首次连接")
        guard peer.jobs.isEmpty else { throw Problem("测试主题不为空") }
    }

    private func call(_ name: String, _ fields: [String:String], expect: Bool = true, in selection: Topic? = nil) async throws -> String {
        let text = String(decoding:try JSONEncoder().encode(fields),as:UTF8.self)
        let message = Packet(id:UUID(),kind:name,text:text,topic:selection ?? topic)
        let (ok,response) = await withCheckedContinuation { continuation in
            peer.submit(message) { continuation.resume(returning:($0,$1)) }
        }
        guard ok == expect else { throw Problem(name + " 返回了非预期的执行结果") }
        return response
    }

    private func list(_ filter: DevInboxItem.Filter, in selection: Topic? = nil) async throws -> [[String:String]] {
        let json = try await call("dev_list",["filter":filter.rawValue],in:selection)
        return try JSONDecoder().decode([[String:String]].self,from:Data(json.utf8))
    }

    private func begin(_ number: Int) async throws {
        stage = "发送 T\(number)"
        let incoming = number == 3 ? host : !host
        peer.setIntake(.development,enabled:incoming,version:peer.intakeVersion)
        let subject = number == 4 ? "T4 · 模拟 PR 评审，无真实提交" : "T\(number) · Codex Team 只读验收"
        guard try await exchange(stage,"ready") == "ready" else { throw Problem("对端未准备接单") }
        if !incoming {
            _ = try await call("dev_submit",["repository":repo,"text":subject])
        }
        try await wait("原单送达") { peer.jobs.count == number }
        guard let job = peer.jobs.first, job.repository == repo, job.text == subject, job.incoming == incoming,
              !ids.contains(job.id) else { throw Problem("开发单方向、内容或编号错误") }
        ids.append(job.id)
        peer.setIntake(.development,enabled:false,version:peer.intakeVersion)
    }

    private func decide(_ action: DevLifecycle.Action, note: String = "") throws {
        guard let job = peer.jobs.first, let binding = peer.lifecycleBinding else { throw Problem("原单或绑定已失效") }
        try peer.confirmLifecycle(action,job:job,binding:binding,note:note)
    }

    // Match every stored field, including the progress timestamp, except the local direction.
    static func digest(_ jobs: [DevJob]) throws -> String {
        let normalized = try jobs.map { job -> [String:Any] in
            guard var fields = try JSONSerialization.jsonObject(with:JSONEncoder().encode(job)) as? [String:Any]
            else { throw Problem("无法比较原单") }
            fields.removeValue(forKey:"incoming")
            return fields
        }
        let data = try JSONSerialization.data(withJSONObject:normalized,options:.sortedKeys)
        return Data(SHA256.hash(data:data)).base64EncodedString()
    }

    private func check(_ label: String) async throws {
        stage = label
        guard PairReceipt.steps.indices.contains(points.count) else { throw Problem("多余的检查点") }
        let step = PairReceipt.steps[points.count]
        guard step.label == label, step.task == ids.count else { throw Problem("检查点顺序错误") }
        let state = step.state, phase = step.phase, requested = step.requested
        let reviews = step.reviews, responses = step.responses
        let accepted = step.accepted, closed = step.closed, recovered = step.recovered
        let expected = host ? step.a : step.b
        try await wait("状态推送和回执") {
            guard let row = peer.jobs.first else { return false }
            return row.state == state && row.progress?.phase == phase && (row.cancelRequest != nil) == requested
                && (row.questions?.count ?? 0) == requests.count && (row.answers?.count ?? 0) == replies.count
                && (row.prReviews?.count ?? 0) == reviews && (row.prReplies?.count ?? 0) == responses
                && (row.accepted == true) == accepted && (row.closed == true) == closed && peer.pendingSync.isEmpty
        }
        guard let job = peer.jobs.first, peer.jobs.map(\.id) == Array(ids.reversed()),
              peer.syncConflicts.isEmpty, peer.waking == nil, !peer.busy, peer.remaining == 0,
              job.progress?.seq == step.seq,
              job.cancelRequest == (requested ? "无需继续" : nil),
              job.completion == (state == .completed ? "已核对原单和进度" : nil),
              job.reason == (state == .cancelled ? "确认未执行" : nil) else { throw Problem("原单、进度或结果不符") }
        let all = try await list(.all)
        if reviews > 0 {
            guard all.first?["reviewCount"] == String(reviews),
                  all.first?["reviewId"] == (reviews > responses ? job.prReviews?.last?.reviewId.uuidString : nil),
                  job.prURL == "https://github.com/\(repo)/pull/1",
                  job.headSHA == String(repeating:responses == 0 ? "a" : "b",count:40),
                  job.tests == (responses == 0 ? "模拟初测" : "模拟复测"),
                  responses == 0 || job.originalDelivery == DevPRDelivery(headSHA:String(repeating:"a",count:40),tests:"模拟初测")
            else { throw Problem("评审轮数、原单交付或修复记录不符") }
        }
        if !requests.isEmpty {
            let questions = job.questions ?? [], answers = job.answers ?? []
            let pending = host && requests.count > replies.count ? questions.last?.questionId.uuidString : nil
            guard questions.map(\.text) == requests, answers.map(\.text) == replies,
                  questions.map(\.questionId).starts(with:answers.map(\.questionId)),
                  questions.last?.kind == (requests.count == 2 ? .help : nil),
                  answers.last?.kind == (replies.count == 2 ? .advice : nil),
                  all.first?["questionCount"] == String(requests.count), all.first?["questionId"] == pending
            else { throw Problem("澄清、求助内容或摘要不符") }
        }
        let attention = try await list(.attention)
        let sync = try await list(.sync)
        let archived = try await list(.closed)
        let closedIDs = closed ? ids : Array(ids.dropLast())
        guard all == peer.inbox.map(\.summary),
              all.first?["execution"] == (recovered ? "needs_review" : nil),
              all.first?["attention"] == expected,
              attention == (expected == nil ? [] : Array(all.prefix(1))), sync.isEmpty,
              archived.compactMap({ $0["taskId"] }) == closedIDs.reversed().map(\.uuidString)
        else { throw Problem("待办、执行状态或筛选结果不一致") }
        let value = try Self.digest(peer.jobs)
        guard try await exchange(label,value) == value else { throw Problem("两端完整结果不一致") }
        points.append(.init(label:label,prefix:String(job.id.uuidString.prefix(8)),incoming:job.incoming,
                            state:job.state,seq:job.progress?.seq,needsReview:all.first?["execution"] == "needs_review",
                            accepted:job.accepted == true,
                            review:job.prReviews?.first.map { String($0.reviewId.uuidString.prefix(8)) },
                            reply:job.prReplies?.first.map { String($0.reviewId.uuidString.prefix(8)) },
                            attention:all.first?["attention"],total:all.count,todo:attention.count,
                            pending:sync.count,closed:archived.count))
        log("\(label) · \(job.id.uuidString.prefix(8)) · \(state.rawValue) · 待办 \(expected ?? "-") · 已关闭 \(archived.count)")
    }

    private func reconnect() async throws {
        stage = "中断与重连"
        let old = peer.lifecycleBinding
        // Only the guest severs this test session, after receiving A's validation of step 3.
        if !host { try peer.interruptAcceptanceTransport() }
        try await wait("断线") { !peer.online }
        guard peer.intake.isEmpty else { throw Problem("断线未关闭接收") }
        try await wait("自动恢复",seconds:35) {
            peer.online && peer.topic == topic && peer.lifecycleBinding != nil && peer.lifecycleBinding != old
        }
        try await verifyConnection("自动重连")
        guard peer.intake.isEmpty, peer.intakeHistory?.first?.change ==
            .closed(Peer.Intake.allCases,topic:topic.conversationId,reason:.lost)
        else { throw Problem("三项接收未因连接中断一并关闭") }
        log("传输中断后自动恢复 · 三项接收因连接中断关闭")
    }

    private func checkPRReview() async throws {
        try await begin(4)
        try await check("11a")
        let task = ids[3].uuidString
        let original = String(repeating:"a",count:40)
        let fix = String(repeating:"b",count:40)
        if !host {
            guard let job = peer.jobs.first else { throw Problem("未找到 T4") }
            try peer.decide(job,approve:true)
            _ = try await call("dev_claim",["taskId":task,"repository":repo])
            _ = try await call("dev_report",["taskId":task,"prURL":"https://github.com/\(repo)/pull/1",
                                             "headSHA":original,"tests":"模拟初测"])
        }
        try await check("11b")
        if host {
            let request = ["taskId":task,"reviewId":UUID().uuidString,"reviewedSHA":original,"text":"请补充重连测试"]
            _ = try await call("dev_request_changes",request)
            _ = try await call("dev_request_changes",request)
            guard (try? decide(.accept)) == nil else { throw Problem("未回应时不应验收") }
        }
        try await check("12")
        if !host {
            guard let review = peer.jobs.first?.pendingPRReview else { throw Problem("未找到评审") }
            let response = ["taskId":task,"reviewId":review.reviewId.uuidString,"reviewedSHA":original,
                            "text":"已补充重连用例","headSHA":fix,"tests":"模拟复测"]
            _ = try await call("dev_respond_review",response)
            _ = try await call("dev_respond_review",response)
        }
        try await check("13")
        if host {
            _ = try await call("dev_request_changes",["taskId":task,"reviewId":UUID().uuidString,
                                                      "reviewedSHA":original,"text":"旧提交"],expect:false)
            try decide(.accept)
        }
        try await check("14a")
        if host { try decide(.close) }
        try await check("14b")
    }

    private func run() async throws {
        try await connect()
        // Public run ID is independent of the session key and boot comparison.
        let proposed = UUID()
        let remote = try await exchange("receipt-\(mode)",host ? proposed.uuidString : "ready")
        guard let runID = host ? proposed : UUID(uuidString:remote), !host || remote == "ready"
        else { throw Problem("缺少本轮记录编号") }
        try await begin(1)
        try await check("01")
        if !host {
            guard let job = peer.jobs.first else { throw Problem("未找到 T1") }
            try peer.decide(job,approve:true)
        }
        try await check("02")
        let id = ids[0].uuidString
        if !host {
            let fields = ["taskId":id,"repository":repo]
            _ = try await call("dev_claim",fields)
            _ = try await call("dev_claim",fields,expect:false)
            _ = try await call("dev_progress",["taskId":id,"phase":"testing","message":"核对重连"])
        }
        try await check("03")
        requests.append("验收覆盖哪些场景？")
        if !host {
            let fields = ["taskId":id,"questionId":UUID().uuidString,"text":requests[0]]
            _ = try await call("dev_clarify",fields)
            _ = try await call("dev_clarify",fields)
        }
        try await check("03a")
        replies.append("核对断线恢复")
        if host {
            guard let question = peer.jobs.first?.unanswered else { throw Problem("缺少待答问题") }
            _ = try await call("dev_answer",["taskId":id,"questionId":question.questionId.uuidString,"text":replies[0]])
        }
        try await check("03b")
        requests.append("如何判断原单恢复成功？")
        if !host {
            let fields = ["taskId":id,"questionId":UUID().uuidString,"text":requests[1]]
            _ = try await call("dev_request_help",fields)
            _ = try await call("dev_request_help",fields)
        }
        try await check("03c")
        replies.append("比较原任务 ID、进度序号及两端问答")
        if host {
            guard let job = peer.jobs.first, let help = job.helpToReview, let binding = peer.lifecycleBinding else {
                throw Problem("未找到原单求助")
            }
            _ = try await call("dev_answer",["taskId":id,"questionId":help.questionId.uuidString,"text":"跳过确认"],expect:false)
            try peer.resolveHelp(job:job,binding:binding,advice:replies[1])
        }
        // Both sides must be ready before step 03d releases the guest.
        for permission in Peer.Intake.allCases {
            peer.setIntake(permission,enabled:true,version:peer.intakeVersion)
        }
        guard peer.intake == Set(Peer.Intake.allCases) else { throw Problem("未能准备三项接收") }
        try await check("03d")
        try await reconnect()
        try await check("04")
        if !host {
            _ = try await call("dev_progress",["taskId":id,"phase":"waiting_approval","message":"核对完成"])
        }
        try await check("05")
        if !host { try decide(.complete,note:"已核对原单和进度") }
        try await check("06")
        if host { try decide(.accept) }
        try await check("07a")
        if host { try decide(.close) }
        try await check("07b")

        requests = []
        replies = []
        try await begin(2)
        try await check("08a")
        if host { try decide(.requestCancel,note:"无需继续") }
        try await check("08b")
        if !host { try decide(.cancel,note:"确认未执行") }
        try await check("09a")
        if host { try decide(.close) }
        try await check("09b")

        try await begin(3)
        try await check("10a")
        if host {
            guard let job = peer.jobs.first else { throw Problem("未找到 T3") }
            try peer.decide(job,approve:false)
        }
        try await check("10b")
        if !host { try decide(.close) }
        try await check("10c")
        try await checkPRReview()

        stage = "搜索和主题隔离"
        let saved = peer.jobs
        guard peer.inbox.filter({ $0.matchesSearch(String(id.prefix(8)).lowercased()) }).map(\.id) == [ids[0]],
              peer.inbox.allSatisfy({ $0.matchesSearch("FIXTURE/") }),
              !peer.inbox.contains(where:{ $0.matchesSearch("other/project") }) else { throw Problem("搜索不匹配") }
        let audit = peer.intakeHistory?.map(\.id)
        let empty = try Topic("CodexTeam","isolated")
        try peer.bind(nil)
        try peer.bind(empty)
        try await wait("空白主题") { peer.lifecycleBinding != nil }
        let binding = peer.lifecycleBinding
        func verifyEmpty() async throws {
            for filter in DevInboxItem.Filter.allCases {
                guard try await list(filter,in:empty).isEmpty else { throw Problem("空主题筛选结果非空") }
            }
            guard peer.topic == empty, peer.lifecycleBinding == binding, peer.jobs.isEmpty,
                  peer.intake.isEmpty, peer.intakeHistory?.map(\.id) == audit else {
                throw Problem("空主题绑定、清单或接收授权变化")
            }
        }
        try await verifyEmpty()
        let refusal = try await call("dev_list",["filter":"all"],expect:false)
        try await verifyEmpty()
        guard refusal.contains("项目或主题未绑定或不匹配"), try await exchange("empty","ok") == "ok"
        else { throw Problem("旧主题请求未按绑定规则拒绝") }
        try peer.bind(nil)
        try peer.bind(topic)
        try await wait("原主题") { peer.lifecycleBinding != nil }
        guard peer.jobs == saved, peer.intake.isEmpty, peer.intakeHistory?.map(\.id) == audit
        else { throw Problem("重绑后原记录或接收授权变化") }
        try await check("恢复原主题")
        if host {
            try await wait("对端最终确认") { peer.checkpoints["done"] == "ok" }
            peer.stop()
            try await Task.sleep(for:.seconds(1))
        } else {
            peer.checkpoint("done",value:"ok")
            try await wait("主持端主动停止") { !peer.online && !peer.trustedMode }
        }
        stage = "保存本端脱敏记录"
        try PairReceipt(run:runID,mode:mode,role:role,distinctBoots:distinctBoots,points:points).saveLive(in:receipts)
        let elapsed = Int(ProcessInfo.processInfo.systemUptime - start)
        let result = mode == "lan" ? "双机局域网协议" : "本机双进程（非双机）"
        log("PASS \(result) · \(mode) · 14 步 · 全部 4 / 待办 0 / 待同步 0 / 关闭 4 · \(elapsed)s")
    }
}
