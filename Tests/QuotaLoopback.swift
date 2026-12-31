import CryptoKit
import Foundation
import SQLite3

extension InviteLoopback {
    private static func rebuildDraftsWithoutKey(_ file: URL) throws {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2(file.path,&handle,SQLITE_OPEN_READWRITE,nil) == SQLITE_OK,
              sqlite3_exec(handle,"""
                  BEGIN IMMEDIATE;
                  CREATE TABLE saved_drafts AS SELECT s,i,q FROM help_draft_attempt;
                  DROP TABLE help_draft_attempt;
                  ALTER TABLE saved_drafts RENAME TO help_draft_attempt;
                  COMMIT;
                  """,nil,nil,nil) == SQLITE_OK else { throw Problem("重建临时起草记录失败") }
    }

    static func checkQuota() async throws {
        let first = try Topic("mobile","first")
        let second = try Topic("mobile","next")
        let other = try Topic("backend","first")
        let shared = ModelQuota()
        let key = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        let alternate = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        let left = TestKeyStore(key:key), right = TestKeyStore(key:key)
        let folder = Bridge.folder
        let local = folder.appendingPathComponent("budget-local.sqlite")
        let a = Peer(store:left,historyURL:local,quota:shared)
        let b = Peer(store:right,historyURL:folder.appendingPathComponent("budget-b.sqlite"))
        let c = Peer(member:2,store:TestKeyStore(key:alternate),historyURL:local,quota:shared)
        let d = Peer(store:TestKeyStore(key:alternate),historyURL:folder.appendingPathComponent("budget-d.sqlite"))
        let peers = [a,b,c,d]
        for peer in peers {
            peer.testing = true
            peer.testTextResult = (true,"simulated","fixture")
        }
        defer { for peer in peers { peer.stop() } }

        func bind(_ host: Peer, _ guest: Peer, _ topic: Topic) async throws {
            if host.topic != topic || guest.topic != topic {
                if host.topic != nil { try host.bind(nil) }
                if guest.topic != nil { try guest.bind(nil) }
                try host.bind(topic)
                try guest.bind(topic)
            }
            try await wait("quota binding") { host.lifecycleBinding != nil && guest.lifecycleBinding != nil }
        }
        func connect(_ host: Peer, _ guest: Peer, _ topic: Topic) async throws {
            try await host.hostTrusted("127.0.0.1")
            try await wait("quota host") { !host.trustedAddress.isEmpty }
            try await guest.joinTrusted(host.trustedAddress)
            try await wait("quota nodes") { host.online && guest.online }
            if host.topic == nil { precondition(host.projectBudget == nil) }
            try await bind(host,guest,topic)
        }
        func settle() async throws {
            try await wait("quota receipts") {
                peers.forEach { $0.tick() }
                return peers.allSatisfy { $0.pendingSync.isEmpty }
            }
        }
        func send(_ peer: Peer, _ kind: String, _ fields: [String:String] = [:],
                  id: UUID = UUID(), ok: Bool = true, contains: String = "") async throws {
            let text = fields.isEmpty ? "quota" : String(decoding:try JSONEncoder().encode(fields),as:UTF8.self)
            let packet = Packet(id:id,kind:kind,text:text,topic:peer.topic)
            let (success, reply) = await withCheckedContinuation { c in
                peer.submit(packet) { c.resume(returning:($0,$1)) }
            }
            guard success == ok, contains.isEmpty || reply.contains(contains) else {
                throw Problem("quota \(kind) · \(reply)")
            }
        }
        func requestHelp(_ owner: Peer, _ worker: Peer) async throws -> DevJob {
            worker.setIntake(.development,enabled:true,version:worker.intakeVersion)
            let id = UUID().uuidString
            let fields = ["repository":"demo/app","taskId":id]
            try await send(owner,"dev_submit",fields.merging(["text":"manual"]){ l,_ in l })
            try worker.decide(worker.jobs[0],approve:true)
            try await send(worker,"dev_claim",fields)
            try await settle()
            try await send(worker,"dev_request_help",["questionId":UUID().uuidString,"taskId":id,"text":"fixture"])
            try await settle()
            guard let job = owner.jobs.first, job.helpToReview != nil else { throw Problem("quota missing help") }
            return job
        }
        try await connect(a,b,first)
        try await connect(c,d,first)
        let initial = a.projectBudget!
        try a.setProjectLimit(8,for:initial)
        precondition((try? a.setProjectLimit(-1,for:initial)) == nil)
        precondition((try? a.setProjectLimit(9,for:initial)) == nil)
        try a.setProjectLimit(1,for:initial)
        precondition((try? a.setProjectLimit(8,for:initial)) == nil)
        precondition(a.intakeHistory?.map(\.change) == [.limit(from:8,to:1)])
        precondition(c.intakeHistory?.isEmpty == true)
        precondition(c.remaining == 8 && a.remaining == 1 && a.intake.isEmpty)
        a.setIntake(.text,enabled:true,version:a.intakeVersion)
        func charges(_ peer: Peer) -> [ModelQuota.Charge] { peer.projectBudget!.usage.charges }
        let beforeCharge = a.projectBudget!
        try await send(b,"ask",contains:"simulated")
        precondition(a.quotaRestriction == .project && c.quotaRestriction == nil)
        precondition(a.remaining == 0 && a.sessionRemaining == 7 && c.remaining == 7 && b.remaining == 8)
        precondition((try? a.setProjectLimit(8,for:beforeCharge)) == nil)
        let refused = UUID()
        try await send(b,"delegate",id:refused,ok:false,contains:"当前成员")
        let db = try a.historyStore(), scope = first.scope(key:key)
        guard try db.get(refused.uuidString,in:scope) == nil else { throw Problem("超额请求已入库") }
        // A cached result and a review remain readable even with no project allowance.
        let cached = Packet(id:UUID(),kind:"ask",text:"quota",topic:first)
        try db.put(cached.event,in:scope,pending:false)
        try db.put(SharedEvent(id:cached.id.uuidString + ":result",kind:"result",text:"cached",
                               parent:cached.id.uuidString),in:scope,pending:false)
        try await send(b,"ask",id:cached.id,contains:"cached")
        a.setIntake(.review,enabled:true,version:a.intakeVersion)
        try await send(b,"review")
        let job = try await requestHelp(a,b)
        let binding = a.lifecycleBinding!
        let denied = try? await a.draftHelp(job:job,binding:binding) { _ in fatalError("draft exceeded quota") }
        let reserved = try a.usedHelpDraft(job:job,binding:binding)
        precondition(denied == nil && !reserved && shared.remaining == 7)
        precondition(charges(a).map(\.action) == [.ask] && charges(c).isEmpty)
        try a.setProjectLimit(2,for:a.projectBudget!)
        // Another connection flags a conflict without changing the stored job.
        let writer = try HistoryStore(url:local)
        try writer.recordInboundConflict(job.id,in:scope)
        do {
            _ = try await a.draftHelp(job:job,binding:binding) { _ in fatalError("draft despite conflict") }
            throw Problem("同步冲突未阻止起草")
        } catch let issue as Problem where issue.localizedDescription.contains("请先核对同步冲突") {}
        guard try writer.inboundConflicts(in:scope) == [job.id],
              try !a.usedHelpDraft(job:job,binding:binding) else { throw Problem("冲突标记或起草机会丢失") }
        precondition(shared.remaining == 7 && a.remaining == 1 && charges(a).map(\.action) == [.ask])
        try writer.reconcileInbound(job,replacing:job,in:scope)
        print("PASS help draft conflict · preserves quota and one-time attempt")
        _ = try await a.draftHelp(job:job,binding:binding) { _ in "local" }
        precondition(a.remaining == 0 && a.projectBudget?.usage.used == 2 && shared.remaining == 6)
        try a.setProjectLimit(0,for:a.projectBudget!)
        precondition(a.quotaRestriction == .paused && a.intake.contains(.text))
        try a.setProjectLimit(3,for:a.projectBudget!)
        precondition(a.quotaRestriction == nil && a.intake.contains(.text))
        let duplicate = try? await a.draftHelp(job:job,binding:binding) { _ in fatalError("draft repeated") }
        precondition(duplicate == nil && a.remaining == 1 && shared.remaining == 6)
        // A restored table without UNIQUE still has to enforce the saved attempt.
        // Keep an allowance available to ensure it is the history that refuses.
        try rebuildDraftsWithoutKey(local)
        guard try writer.usedHelpDraft(job,in:scope) else { throw Problem("重建后起草记录丢失") }
        do {
            _ = try await a.draftHelp(job:job,binding:binding) { _ in fatalError("draft repeated after restore") }
            throw Problem("重建后重复起草未被拒绝")
        } catch let issue as Problem where issue.localizedDescription.contains("已尝试起草") {}
        precondition(a.remaining == 1 && shared.remaining == 6)
        precondition(charges(a).map(\.action) == [.ask,.draft])
        print("PASS help draft restored without key · one attempt and one charge")
        try a.resolveHelp(job:job,binding:binding,advice:nil)
        try await settle()

        // The second slot has its own trusted device and can draft, but does not
        // get another eight requests just because it uses a separate connection.
        try c.setProjectLimit(1,for:c.projectBudget!)
        precondition(c.intakeHistory?.map(\.change) == [.limit(from:8,to:1)])
        precondition(a.intakeHistory?.first?.change == .limit(from:0,to:3))
        let beforeOtherDraft = a.projectBudget!
        let previousChanges = a.intakeHistory!.map(\.id)
        let secondJob = try await requestHelp(c,d)
        _ = try await c.draftHelp(job:secondJob,binding:c.lifecycleBinding!) { _ in "local" }
        precondition(c.remaining == 0 && c.projectBudget?.usage.used == 1 && a.sessionRemaining == 5)
        precondition(beforeOtherDraft.usage == a.projectBudget?.usage && beforeOtherDraft.sessionRemaining == 6)
        precondition((try? a.setProjectLimit(8,for:beforeOtherDraft)) == nil)
        precondition(a.intakeHistory!.map(\.id) == previousChanges && a.remaining == 1)
        try a.setProjectLimit(0,for:beforeOtherDraft)
        precondition(a.remaining == 0 && a.quotaRestriction == .paused && a.intake.contains(.text))
        precondition(charges(a).map(\.action) == [.ask,.draft] && shared.remaining == 5)
        precondition(a.intakeHistory?.first?.change == .limit(from:3,to:0))
        try a.setProjectLimit(3,for:a.projectBudget!)
        precondition(a.remaining == 1 && a.quotaRestriction == nil && shared.remaining == 5)
        let stale = a.projectBudget!
        try await bind(a,b,second)
        precondition(a.remaining == 1 && a.intake.isEmpty && (try? a.setProjectLimit(8,for:stale)) == nil)
        precondition((try? a.setProjectLimit(0,for:stale)) == nil && a.quotaRestriction == nil)
        print("PASS quota menu revision · shared debit, stale increase, valid decrease and rebind")
        a.setIntake(.text,enabled:true,version:a.intakeVersion)
        a.testTextResult = (false,"fixture failure","fixture")
        try await send(b,"delegate",ok:false,contains:"fixture failure")
        precondition(a.remaining == 0 && a.projectBudget?.usage.used == 3 && shared.remaining == 4)
        let debits = charges(a)
        precondition(debits.map(\.action) == [.ask,.draft,.delegate])
        precondition(debits.map(\.topic) == ["first","first","next"])
        precondition(charges(c).map(\.action) == [.draft])
        let usage = a.projectBudget!.usage
        precondition(usage.recentCharges(topic:nil) == Array(debits.reversed()))
        precondition(usage.recentCharges(topic:"first") == [debits[1],debits[0]])
        precondition(usage.recentCharges(topic:"next") == [debits[2]])
        precondition(usage.recentCharges(topic:"fir").isEmpty)
        precondition(usage.used == 3 && a.remaining == 0 && shared.remaining == 4)
        print("PASS quota topic history · exact topic, newest first, unchanged limits")
        let previous = a.projectBudget!
        b.stop()
        a.stop()
        precondition(a.intakeHistory == nil && a.projectBudget == nil)
        try await connect(a,b,second)
        precondition(a.intakeHistory?.first?.change == .closed([.text],topic:"next",reason:.stopped))
        let changes = a.intakeHistory!.map(\.id)
        precondition(a.remaining == 0 && a.intake.isEmpty && (try? a.setProjectLimit(8,for:previous)) == nil)
        try await bind(a,b,other)
        precondition(a.projectBudget?.usage.used == 0 && a.remaining == 4 && a.intakeHistory?.isEmpty == true)
        try await bind(a,b,first)
        precondition(a.intakeHistory?.map(\.id) == changes)
        precondition(a.remaining == 0 && a.projectBudget?.usage.used == 3)
        precondition(charges(a) == debits)
        let oldDevice = a.projectBudget!
        try await b.revokeTrust(confirming:b.removalConfirmation)
        try await a.revokeTrust(confirming:a.removalConfirmation)
        let replacement = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        try await left.save(replacement)
        try await right.save(replacement)
        try await connect(a,b,first)
        precondition(a.projectBudget?.usage.used == 0 && a.remaining == 4)
        precondition((try? a.setProjectLimit(1,for:oldDevice)) == nil)
        precondition(a.intakeHistory?.isEmpty == true)
        try c.setProjectLimit(8,for:c.projectBudget!)
        a.setIntake(.text,enabled:true,version:a.intakeVersion)
        a.testTextResult = (true,"simulated","fixture")
        for _ in 0..<4 { try await send(b,"ask",contains:"simulated") }
        try await send(b,"ask",ok:false,contains:"本次启动")
        precondition(a.remaining == 0 && c.remaining == 0 && shared.remaining == 0 && b.remaining == 8)
        precondition(a.quotaRestriction == .session && c.quotaRestriction == .session)
        try c.setProjectLimit(0,for:c.projectBudget!)
        precondition(c.quotaRestriction == .session && b.quotaRestriction == nil)
        precondition(charges(a).map(\.action) == [.ask,.ask,.ask,.ask])
        precondition(Set(charges(a).map(\.id)).isDisjoint(with:debits.map(\.id)))
        print("PASS quota detail · action, topic, cache, failure, draft, rebind and device isolation")
        // Returning to an ordinary invitation never creates a second app budget.
        b.stop()
        a.stop()
        let temporary = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        try a.host(address:"127.0.0.1",key:temporary,port:0)
        try await wait("quota invitation") { !a.invitation.isEmpty }
        try b.join(a.invitation)
        try await wait("quota invitation ready") { a.online && b.online }
        precondition(a.projectBudget == nil && a.remaining == 0 && a.topic == nil && a.quotaRestriction == .session)
        a.setIntake(.text,enabled:true,version:a.intakeVersion)
        try await send(b,"ask",ok:false,contains:"本次启动")
        // A regular invitation binds locally and never negotiates trusted sync.
        try a.bind(first)
        try b.bind(first)
        precondition(a.topic == first && b.topic == first && a.lifecycleBinding == nil)
        precondition(a.projectBudget == nil && a.intake.isEmpty)
        a.setIntake(.text,enabled:true,version:a.intakeVersion)
        try await send(b,"delegate",ok:false,contains:"本次启动")
        precondition(a.intakeHistory == nil && b.intakeHistory == nil)
        print("PASS model quota · 8 shared calls, text and drafts, failure, cache, topics, rebind, replacement and invitation")
    }
}
