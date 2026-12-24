import CryptoKit
import Foundation

extension InviteLoopback {
    static func checkIntake() async throws {
        let key = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        let left = TestKeyStore(key:key), right = TestKeyStore(key:key)
        let a = Peer(store:left,historyURL:Bridge.folder.appendingPathComponent("intake-a.sqlite"))
        // A permitted text probe reaches the quota check without starting Codex.
        let b = Peer(store:right,historyURL:Bridge.folder.appendingPathComponent("intake-b.sqlite"),
                     quota:ModelQuota(limit:0))
        let topic = try Topic("release","alpha")
        let scope = topic.scope(key:key)
        a.testing = true
        b.testing = true
        defer { a.stop(); b.stop() }

        func set(_ permission: Peer.Intake, _ enabled: Bool = true) {
            b.setIntake(permission,enabled:enabled,version:b.intakeVersion)
        }
        func connect() async throws {
            try await a.hostTrusted("127.0.0.1")
            try await wait("intake host") { !a.trustedAddress.isEmpty }
            try await b.joinTrusted(a.trustedAddress)
            try await wait("intake online") { a.online && b.online }
        }
        func bind(_ selected: Topic) async throws {
            try a.bind(selected)
            try b.bind(selected)
            try await wait("intake binding") { a.lifecycleBinding != nil && b.lifecycleBinding != nil }
            precondition(b.intake.isEmpty)
        }
        func send(_ kind: String, _ text: String = "sample", reference: String? = nil,
                  ok: Bool, contains expected: String = "") async throws {
            let packet = Packet(id:UUID(),kind:kind,text:text,topic:a.topic,parentTaskId:reference)
            let (success, response) = await withCheckedContinuation { c in
                a.submit(packet) { c.resume(returning:($0,$1)) }
            }
            guard success == ok, expected.isEmpty || response.contains(expected) else {
                throw Problem("intake \(kind) · \(response)")
            }
        }

        set(.text)
        precondition(b.intake.isEmpty)
        try await connect()
        set(.development)
        set(.review)
        set(.text)
        precondition(b.intake == [.text])
        try await send("ask",ok:false,contains:"次数已用完")
        let unbound = b.intakeVersion
        try await bind(topic)
        b.setIntake(.text,enabled:true,version:unbound)
        precondition(b.intake.isEmpty)

        let inbox = try b.historyStore(), outbox = try a.historyStore()
        func pending(_ kind: String) throws -> String {
            let id = UUID().uuidString
            let event = SharedEvent(id:id,kind:kind,text:"saved",parent:nil)
            try outbox.put(event,in:scope,pending:true)
            try inbox.put(event,in:scope,pending:false)
            if kind == "delegate" {
                try inbox.put(SharedEvent(id:id + ":result",kind:"result",text:"receipt",parent:id),
                              in:scope,pending:false)
            }
            return id
        }
        let review = try pending("review"), task = try pending("delegate")
        let orderID = UUID()
        let order = #"{"taskId":"\#(orderID.uuidString)","repository":"demo/project","text":"manual"}"#
        set(.review)
        try await send("review","allowed review",ok:true)
        try await send("recover",reference:review,ok:true,contains:"评审已发布")
        try await send("recover",reference:task,ok:false)
        try await send("ask",ok:false,contains:"未开启文本任务")
        try await send("dev_submit",order,ok:false,contains:"未开启新开发单")
        precondition(b.jobs.isEmpty)

        set(.text)
        let stale = b.intakeVersion
        set(.review,false)
        b.setIntake(.review,enabled:true,version:stale)
        precondition(b.intake == [.text])
        try await send("review","blocked review",ok:false,contains:"未开启共享评审")
        try await send("delegate",ok:false,contains:"次数已用完")
        try await send("recover",reference:task,ok:true,contains:"receipt")
        set(.text,false)
        set(.development)
        try await send("delegate",ok:false,contains:"未开启文本任务")
        try await send("dev_submit",order,ok:true)
        try await wait("intake order") { a.tick(); b.tick(); return b.pendingSync.isEmpty }
        set(.development,false)
        try await send("dev_status",#"{"taskId":"\#(orderID.uuidString)"}"#,ok:true)
        try await send("dev_submit",order,ok:true)
        try await send("dev_submit",#"{"repository":"demo/project","text":"different"}"#,ok:false)
        guard b.jobs.map(\.id) == [orderID], b.remaining == 0, !b.busy,
              try !inbox.recent(in:scope,limit:30,pending:false).contains(where:{ $0.text == "blocked review" })
        else { throw Problem("拒绝的请求写入历史或影响已有开发单") }

        for permission in Peer.Intake.allCases { set(permission) }
        let original = b.intakeVersion
        try a.bind(nil)
        try await wait("remote intake revoked") { b.lifecycleBinding == nil && b.intake.isEmpty }
        try b.bind(nil)
        try await bind(Topic("release","beta"))
        set(.development)
        try b.bind(nil)
        precondition(b.intake.isEmpty)
        try a.bind(nil)
        try await bind(Topic("different","alpha"))
        b.setIntake(.development,enabled:true,version:original)
        precondition(b.jobs.isEmpty && b.intake.isEmpty)
        try await send("dev_submit",order,ok:false,contains:"未开启新开发单")
        try a.bind(nil)
        try b.bind(nil)
        try await bind(topic)
        precondition(b.jobs.map(\.id) == [orderID] && b.history.contains { $0.contains("allowed review") })
        set(.development)
        let oldDevice = b.intakeVersion
        try await b.revokeTrust()
        try await a.revokeTrust()
        let replacement = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        try await left.save(replacement)
        try await right.save(replacement)
        try await connect()
        try await bind(topic)
        b.setIntake(.development,enabled:true,version:oldDevice)
        try await send("dev_submit",order,ok:false,contains:"未开启新开发单")
        guard b.jobs.isEmpty, b.intake.isEmpty, try inbox.jobs(in:scope).map(\.id) == [orderID] else {
            throw Problem("更换设备后接单授权或单据隔离失败")
        }
        print("PASS scoped intake · text, reviews, receipts, orders, stale controls, rebind and replacement")
    }
}
