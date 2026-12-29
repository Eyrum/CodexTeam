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
        precondition(b.intakeHistory == nil)
        try await bind(topic)
        b.setIntake(.text,enabled:true,version:unbound)
        precondition(b.intake.isEmpty && b.intakeHistory?.isEmpty == true)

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
        precondition(b.intakeHistory?.map(\.change) == [
            .closed([.review],topic:"alpha",reason:.manual),
            .enabled(.text,topic:"alpha"), .enabled(.review,topic:"alpha")
        ])
        precondition(a.intakeHistory?.isEmpty == true)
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

        let beforeClose = b.history
        let saved = try inbox.recent(in:scope,limit:30,pending:false)
        for permission in Peer.Intake.allCases { set(permission) }
        b.closeIntake(version:stale)
        precondition(b.intake.count == 3)
        let closing = b.intakeVersion
        b.closeIntake(version:closing)
        let afterClose = b.intakeHistory!.map(\.id)
        b.closeIntake(version:b.intakeVersion)
        b.setIntake(.text,enabled:true,version:closing)
        guard b.intake.isEmpty, b.intakeHistory?.map(\.id) == afterClose,
              b.intakeHistory?.first?.change == .closed(Peer.Intake.allCases,topic:"alpha",reason:.all),
              b.history == beforeClose, try inbox.recent(in:scope,limit:30,pending:false) == saved
        else { throw Problem("关闭接单重复记账或写入共享历史") }
        try await send("ask",ok:false,contains:"未开启文本任务")
        try await send("review",ok:false,contains:"未开启共享评审")
        try await send("dev_submit",#"{"repository":"demo/project","text":"closed"}"#,ok:false,contains:"未开启新开发单")
        let refused = try pending("delegate")
        try await send("recover",reference:refused,ok:false)
        try await send("dev_status",#"{"taskId":"\#(orderID.uuidString)"}"#,ok:true)
        precondition(b.jobs.map(\.id) == [orderID] && b.intakeHistory?.map(\.id) == afterClose)
        for permission in Peer.Intake.allCases { set(permission) }
        let original = b.intakeVersion
        try a.bind(nil)
        try await wait("remote intake revoked") { b.lifecycleBinding == nil && b.intake.isEmpty }
        precondition(b.intakeHistory?.first?.change == .closed(Peer.Intake.allCases,topic:"alpha",reason:.remote))
        let previous = b.intakeHistory!.map(\.id)
        try b.bind(nil)
        precondition(b.intakeHistory == nil)
        try await bind(Topic("release","beta"))
        precondition(b.intakeHistory?.map(\.id) == previous)
        set(.development)
        try b.bind(nil)
        precondition(b.intake.isEmpty)
        try a.bind(nil)
        try await bind(Topic("different","alpha"))
        b.setIntake(.development,enabled:true,version:original)
        precondition(b.jobs.isEmpty && b.intake.isEmpty && b.intakeHistory?.isEmpty == true)
        try await send("dev_submit",order,ok:false,contains:"未开启新开发单")
        try a.bind(nil)
        try b.bind(nil)
        try await bind(topic)
        precondition(b.jobs.map(\.id) == [orderID] && b.history.contains { $0.contains("allowed review") })
        precondition(b.intakeHistory?.first?.change == .closed([.development],topic:"beta",reason:.unbound))
        set(.review)
        try b.bind(topic)
        try await wait("same topic rebound") { b.lifecycleBinding != nil }
        precondition(b.intakeHistory?.first?.change == .closed([.review],topic:"alpha",reason:.rebound))
        set(.development)
        let audit = b.intakeHistory!
        func filtered(_ filter: IntakeHistory.Filter, _ topic: String?) -> [IntakeHistory.Entry] {
            audit.filter { filter.matches($0.change,topic:topic) }
        }
        precondition(filtered(.all,nil).map(\.id) == audit.map(\.id))
        precondition(filtered(.permission(.development),"beta").map(\.change) == [
            .closed([.development],topic:"beta",reason:.unbound), .enabled(.development,topic:"beta")
        ])
        precondition(filtered(.permission(.review),"beta").isEmpty)
        precondition(filtered(.permission(.review),"alpha").first?.change == .closed([.review],topic:"alpha",reason:.rebound))
        for permission in Peer.Intake.allCases {
            let rows = filtered(.permission(permission),"alpha")
            precondition(rows.filter { $0.change == .closed(Peer.Intake.allCases,topic:"alpha",reason:.remote) }.count == 1)
        }
        let limit = IntakeHistory.Change.limit(from:8,to:0)
        precondition(IntakeHistory.Filter.all.matches(limit,topic:"alpha"))
        precondition(IntakeHistory.Filter.limits.matches(limit,topic:"beta"))
        precondition(!IntakeHistory.Filter.permission(.text).matches(limit,topic:nil))
        precondition(filtered(.limits,nil).isEmpty && b.intakeHistory!.map(\.id) == audit.map(\.id))
        print("PASS intake audit · topic, individual switches, grouped closure and project limits")
        let oldDevice = b.intakeVersion
        try await b.revokeTrust(confirming:b.removalConfirmation)
        precondition(b.intakeHistory == nil && b.intake.isEmpty && !b.online)
        try await a.revokeTrust(confirming:a.removalConfirmation)
        // Only the in-memory fixture can reload the old identity to inspect
        // the final row. No real device key is restored or exported.
        try await left.save(key)
        try await right.save(key)
        try await connect()
        try await wait("restored fixture") { a.lifecycleBinding != nil && b.lifecycleBinding != nil }
        precondition(b.intakeHistory?.first?.change == .closed([.development],topic:"alpha",reason:.revoking))
        precondition(b.intake.isEmpty)
        try await send("dev_submit",#"{"repository":"demo/project","text":"revoked"}"#,ok:false,contains:"未开启新开发单")
        try await b.revokeTrust(confirming:b.removalConfirmation)
        try await a.revokeTrust(confirming:a.removalConfirmation)
        let replacement = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        try await left.save(replacement)
        try await right.save(replacement)
        try await connect()
        try await bind(topic)
        b.setIntake(.development,enabled:true,version:oldDevice)
        try await send("dev_submit",order,ok:false,contains:"未开启新开发单")
        guard b.jobs.isEmpty, b.intake.isEmpty, b.intakeHistory?.isEmpty == true,
              try inbox.jobs(in:scope).map(\.id) == [orderID] else {
            throw Problem("更换设备后接单授权或单据隔离失败")
        }
        let count = IntakeHistory.capacity
        for i in 0...count { set(.review, i.isMultiple(of:2)) }
        precondition(b.intakeHistory?.count == count &&
                     b.intakeHistory?.first?.change == .enabled(.review,topic:"alpha") &&
                     b.intakeHistory?.last?.change == .closed([.review],topic:"alpha",reason:.manual))
        print("PASS intake history · close all, scoped visibility, reasons, revocation, local only and bounded")
        print("PASS scoped intake · text, reviews, receipts, orders, stale controls, rebind and replacement")
    }
}
