import Foundation
import CryptoKit

extension InviteLoopback {
    static func checkLifecycle(_ left: any DeviceKeyStore, _ right: any DeviceKeyStore) async throws {
        let key = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        try await left.save(key)
        try await right.save(key)
        let topic = try Topic("lifecycle","check")
        let folder = Bridge.folder
        let senderURL = folder.appendingPathComponent("owner.sqlite")
        let receiverURL = folder.appendingPathComponent("worker.sqlite")
        var a = Peer(store:left,historyURL:senderURL)
        let b = Peer(store:right,historyURL:receiverURL)
        a.testing = true
        b.testing = true
        defer { b.stop(); a.stop() }
        let repo = "org/project"
        func connect() async throws {
            try await a.hostTrusted("127.0.0.1")
            try await wait("lifecycle listener") { !a.trustedAddress.isEmpty }
            try await b.joinTrusted(a.trustedAddress)
            try await wait("lifecycle online") { a.online && b.online }
            if a.topic == nil { try a.bind(topic); try b.bind(topic) }
            try await wait("mutual lifecycle binding") { a.lifecycleBinding != nil && b.lifecycleBinding != nil }
        }
        func settle() async throws {
            try await wait("both directions ACK") {
                a.tick(); b.tick()
                return a.pendingSync.isEmpty && b.pendingSync.isEmpty
            }
            precondition(a.syncConflicts.isEmpty && b.syncConflicts.isEmpty)
        }
        func call(_ peer: Peer, _ name: String, _ fields: [String:String], ok: Bool = true) async throws -> String {
            let msg = Packet(id:UUID(), kind:name, text:String(decoding:try JSONEncoder().encode(fields),as:UTF8.self), topic:topic)
            let (success, text) = await withCheckedContinuation { c in
                peer.submit(msg) { c.resume(returning:($0,$1)) }
            }
            guard success == ok else { throw Problem("lifecycle call " + name + " " + text) }
            return text
        }
        func checkList(_ peer: Peer, _ filter: String, _ ids: [UUID], hint: String? = nil) async throws {
            let text = try await call(peer,"dev_list",["filter":filter])
            let list = try JSONDecoder().decode([[String:String]].self,from:Data(text.utf8))
            precondition(list.compactMap { $0["taskId"] } == ids.map(\.uuidString))
            precondition(list.first?["attention"] == hint)
        }
        func claim(text: String = "read only") async throws -> UUID {
            b.setIntake(.development,enabled:true,version:b.intakeVersion)
            let task = UUID()
            let fields = ["taskId":task.uuidString,"repository":repo]
            _ = try await call(a,"dev_submit",fields.merging(["text":text]){x,_ in x})
            try b.decide(b.jobs[0],approve:true)
            _ = try await call(b,"dev_claim",fields)
            try await settle()
            precondition(a.jobs[0].state == .claimed && b.jobs[0].id == task)
            return task
        }
        func act(_ peer: Peer, _ action: DevLifecycle.Action, _ note: String = "") throws {
            try peer.confirmLifecycle(action,job:peer.jobs[0],binding:peer.lifecycleBinding!,note:note)
        }

        try await connect()
        let task = try await claim()
        _ = try await call(a,"dev_list",["filter":"invalid"],ok:false)
        let firstBinding = a.lifecycleBinding!
        try b.bind(nil)
        try await wait("remote unbound") { a.lifecycleBinding == nil }
        try b.bind(topic)
        try await wait("remote rebound") { a.lifecycleBinding != nil && b.lifecycleBinding != nil }
        precondition((try? a.confirmLifecycle(.requestCancel,job:a.jobs[0],binding:firstBinding,note:"expired")) == nil)
        let fields = ["taskId":task.uuidString]
        let obsolete = b.jobs[0]
        _ = try await call(b,"dev_progress",["taskId":task.uuidString,"phase":"waiting_approval","message":"done"])
        try await settle()
        try await checkList(b,"attention",[task],hint:"review_changes")
        try await checkList(a,"attention",[])
        precondition((try? b.confirmLifecycle(.complete,job:obsolete,binding:b.lifecycleBinding!,note:"stale")) == nil)
        precondition((try? act(a,.complete,"wrong owner")) == nil)
        _ = try await call(b,"dev_complete",fields,ok:false)
        try act(a,.requestCancel,"stop")
        let retry = try JSONEncoder().encode(["taskId":task.uuidString,"repository":repo,"text":"read only"])
        var stillPending = false
        a.submit(Packet(id:UUID(),kind:"dev_submit",text:String(decoding:retry,as:UTF8.self),topic:topic)) { ok, text in
            stillPending = ok && text.contains("\"syncPending\":true")
        }
        precondition(stillPending)
        try act(b,.complete,"read-only checks passed")
        try await settle()
        try await checkList(a,"attention",[task],hint:"review_delivery")
        try await checkList(b,"attention",[])
        for peer in [a,b] {
            let job = peer.jobs[0]
            precondition(job.state == .completed && job.cancelRequest == "stop" && job.progress?.seq == 1)
            precondition(job.completion == "read-only checks passed" && job.prURL == nil)
        }
        precondition((try? act(a,.close)) == nil)
        try act(a,.accept)
        try await settle()
        try await checkList(a,"attention",[task],hint:"close")
        precondition(b.jobs[0].accepted == true)
        let oldBinding = a.lifecycleBinding!
        try act(a,.close)
        let saved = a.jobs[0]
        precondition(a.pendingSync[task] != nil)
        precondition(a.inbox[0].matches(.closed) && a.inbox[0].matches(.sync) && !a.inbox[0].matches(.attention))
        a.stop()
        try await wait("disconnect before ACK") { !b.online }
        a = Peer(store:left,historyURL:senderURL)
        a.testing = true
        try await connect()
        try await settle()
        precondition(a.jobs[0] == saved && b.jobs[0].closed == true && b.jobs[0].accepted == true)
        for peer in [a,b] {
            try await checkList(peer,"attention",[])
            try await checkList(peer,"sync",[])
            try await checkList(peer,"closed",[task])
        }
        _ = try await call(b,"dev_progress",["taskId":task.uuidString,"phase":"testing","message":"late"],ok:false)
        let detail = try await call(a,"dev_status",fields)
        let decoded = try JSONDecoder().decode(DevJob.self,from:Data(detail.utf8))
        precondition(decoded == saved)
        let list = try await call(b,"dev_list",[:])
        precondition(list.contains("closed") && list.contains("accepted"))
        let cancelled = try await claim()
        precondition((try? a.confirmLifecycle(.requestCancel,job:a.jobs[0],binding:oldBinding,note:"stale")) == nil)
        try act(a,.requestCancel,"obsolete")
        try await settle()
        try await checkList(b,"attention",[cancelled],hint:"review_cancellation")
        precondition(b.jobs[0].state == .claimed && b.jobs[0].cancelRequest == "obsolete")
        try act(b,.cancel,"execution stopped")
        try await settle()
        try await checkList(a,"attention",[cancelled],hint:"close")
        precondition((try? act(a,.accept)) == nil)
        try act(a,.close)
        try await settle()
        try await checkList(b,"closed",[cancelled,task])
        for peer in [a,b] {
            precondition(peer.jobs.count == 2 && peer.jobs[0].state == .cancelled && peer.jobs[0].closed == true)
            precondition(peer.jobs[0].reason == "execution stopped" && peer.jobs[0].accepted == nil)
        }
        let delivery = try await claim()
        let report = ["taskId":delivery.uuidString, "prURL":"https://github.com/org/project/pull/7",
                      "headSHA":String(repeating:"a",count:40), "tests":"passed"]
        _ = try await call(b,"dev_report",report)
        try await settle()
        try act(a,.accept)
        try act(a,.close)
        try await settle()
        _ = try await call(b,"dev_report",report)
        for peer in [a,b] {
            let job = peer.jobs[0]
            precondition(job.state == .submitted && job.accepted == true && job.closed == true)
            precondition(job.prURL == report["prURL"] && job.headSHA == report["headSHA"] && job.tests == report["tests"])
        }
        let blocked = try await claim()
        _ = try await call(b,"dev_block",["taskId":blocked.uuidString,"text":"blocked"])
        try await settle()
        try await checkList(a,"attention",[blocked],hint:"close")
        precondition((try? act(a,.accept)) == nil)
        try act(a,.close)
        try await settle()
        precondition(b.jobs[0].closed == true && b.jobs[0].state == .blocked && b.jobs[0].reason == "blocked")
        print("Lifecycle completion, cancellation, acceptance, closure and restart passed")

        let reviewedTask = try await claim()
        let report2 = report.merging(["taskId":reviewedTask.uuidString]) { _,new in new }
        _ = try await call(b,"dev_report",report2)
        try await settle()
        let firstSHA = report2["headSHA"]!, fixSHA = String(repeating:"b",count:40)
        let review = DevPRReview(reviewId:UUID(),reviewedSHA:firstSHA,text:"add retry test")
        let baseJob = a.jobs[0], baseBinding = a.lifecycleBinding!
        try a.reviewPR(.request(review),job:baseJob,binding:baseBinding)
        precondition(a.pendingSync[reviewedTask] != nil)
        a.stop()
        try await wait("disconnect before review ACK") { !b.online }
        a = Peer(store:left,historyURL:senderURL)
        a.testing = true
        try await connect()
        try await settle()
        try await checkList(b,"attention",[reviewedTask],hint:"respond_review")
        try await checkList(a,"attention",[])
        precondition((try? a.reviewPR(.request(review),job:a.jobs[0],binding:baseBinding)) == nil)
        precondition((try? a.confirmLifecycle(.accept,job:baseJob,binding:a.lifecycleBinding!)) == nil)
        precondition((try? act(a,.accept)) == nil)
        let entry = ["taskId":reviewedTask.uuidString,"reviewedSHA":firstSHA,
                     "reviewId":review.reviewId.uuidString,"text":"reconnect test added"]
        _ = try await call(a,"dev_respond_review",entry,ok:false)
        _ = try await call(b,"dev_request_changes",entry,ok:false)
        _ = try await call(b,"dev_respond_review",entry.merging(["headSHA":fixSHA]) { _,new in new },ok:false)
        let fix = entry.merging(["headSHA":fixSHA,"tests":"passed 2"]) { _,new in new }
        let scopeFields = ["projectId":topic.projectId,"conversationId":topic.conversationId]
        let sending = Task.detached { try Bridge.call("dev_respond_review",fix.merging(scopeFields) { x,_ in x }) }
        try await wait("MCP fix") {
            Bridge.drain(b)
            return b.jobs[0].headSHA == fixSHA
        }
        let sent = try await sending.value
        precondition(sent.kind == "ok" && sent.text.contains("\"syncPending\":true"))
        try await settle()
        try await checkList(a,"attention",[reviewedTask],hint:"review_revision")
        _ = try await call(b,"dev_respond_review",fix)
        _ = try await call(b,"dev_report",report2,ok:false)
        let nextReview = ["taskId":reviewedTask.uuidString,"reviewedSHA":fixSHA,
                          "reviewId":UUID().uuidString,"text":"explain test"]
        let reviewing = Task.detached { try Bridge.call("dev_request_changes",nextReview.merging(scopeFields) { x,_ in x }) }
        try await wait("MCP review") {
            Bridge.drain(a)
            return a.jobs[0].prReviews?.count == 2
        }
        let started = try await reviewing.value
        precondition(started.kind == "ok" && started.text.contains("\"syncPending\":true"))
        try await settle()
        let explanation = nextReview.merging(["text":"covered by second case"]) { _,new in new }
        _ = try await call(b,"dev_respond_review",explanation)
        try await settle()
        try act(a,.accept)
        try act(a,.close)
        try await settle()
        for peer in [a,b] {
            let status = try await call(peer,"dev_status",["taskId":reviewedTask.uuidString])
            let result = try JSONDecoder().decode(DevJob.self,from:Data(status.utf8))
            precondition(result == peer.jobs[0] && result.originalDelivery?.headSHA == firstSHA && result.headSHA == fixSHA)
            precondition(result.prReplies?.count == 2 && result.prReplies?.last?.delivery == nil && result.closed == true)
        }
        print("Trusted PR review: restart before ACK, MCP repair, explanation, refresh and closure passed")

        // Regression: the fully escaped closure snapshot exceeds the legacy 110 KB frame.
        let large = String(repeating:"\u{1}",count:6000)
        let line = String(repeating:"\\",count:600)
        let boundary = try await claim(text:large)
        for _ in 1...DevClarification.limit {
            let fields = ["taskId":boundary.uuidString,"questionId":UUID().uuidString,"text":line]
            _ = try await call(b,"dev_clarify",fields)
            try await settle()
            _ = try await call(a,"dev_answer",fields)
            try await settle()
        }
        _ = try await call(b,"dev_report",["taskId":boundary.uuidString,"prURL":report["prURL"]!,
                                           "headSHA":firstSHA,"tests":large])
        try await settle()
        for n in 1...DevPRReview.limit {
            let fields = ["taskId":boundary.uuidString,"reviewId":UUID().uuidString,"reviewedSHA":a.jobs[0].headSHA!,"text":line]
            _ = try await call(a,"dev_request_changes",fields)
            try await settle()
            let delivery = ["headSHA":String(repeating:String(n),count:40),"tests":line]
            _ = try await call(b,"dev_respond_review",fields.merging(delivery){x,_ in x})
            try await settle()
        }
        try act(a,.accept)
        try await settle()
        try act(a,.close)
        try await settle()
        precondition(a.online && b.online && b.jobs[0].closed == true && b.jobs[0].originalDelivery?.tests == large)
        print("Escaped full review history and closure passed")

        let discussion = try await claim()
        let qid = UUID()
        let ask = ["taskId":discussion.uuidString,"questionId":qid.uuidString,"text":"confirm scope"]
        let answer = ["taskId":discussion.uuidString,"questionId":qid.uuidString,"text":"read only"]
        let original = b.jobs[0]
        precondition(a.supportsClarification && b.supportsClarification)
        _ = try await call(a,"dev_clarify",ask,ok:false)
        _ = try await call(b,"dev_clarify",["taskId":discussion.uuidString,"questionId":"bad","text":"x"],ok:false)
        let requestFields = ask.merging(["projectId":topic.projectId,"conversationId":topic.conversationId]) { x,_ in x }
        let asking = Task.detached { try Bridge.call("dev_clarify",requestFields) }
        try await wait("trusted MCP question") {
            Bridge.drain(b)
            return b.jobs[0].unanswered?.questionId == qid
        }
        let first = try await asking.value
        precondition(first.kind == "ok" && first.text.contains("\"syncPending\":true"))
        try await settle()
        _ = try await call(b,"dev_clarify",ask)
        precondition(b.pendingSync.isEmpty && b.jobs[0].questions?.count == 1)
        precondition((try? b.clarify("dev_clarify",job:original,binding:b.lifecycleBinding!,questionId:UUID(),text:"stale")) == nil)
        try await checkList(a,"attention",[discussion],hint:"answer_question")
        try await checkList(b,"attention",[])
        let summary = try await call(a,"dev_list",["filter":"attention"])
        precondition(summary.contains(qid.uuidString) && !summary.contains("confirm scope"))
        _ = try await call(b,"dev_answer",answer,ok:false)
        let query = try await call(a,"dev_status",["taskId":discussion.uuidString])
        precondition(query.contains("confirm scope"))
        let binding = a.lifecycleBinding!
        try a.clarify("dev_answer",job:a.jobs[0],binding:binding,questionId:qid,text:"read only")
        precondition(a.pendingSync[discussion] != nil)
        a.stop()
        try await wait("restart before answer ACK") { !b.online }
        _ = try await call(b,"dev_clarify",ask,ok:false)
        a = Peer(store:left,historyURL:senderURL)
        a.testing = true
        try await connect()
        try await settle()
        precondition(a.jobs[0].answers == b.jobs[0].answers && b.jobs[0].answers?.count == 1)
        precondition((try? a.clarify("dev_answer",job:a.jobs[0],binding:binding,questionId:qid,text:"read only")) == nil)
        try await checkList(b,"attention",[discussion],hint:"check_execution")
        _ = try await call(a,"dev_answer",answer)
        let nextId = UUID()
        try b.clarify("dev_clarify",job:b.jobs[0],binding:b.lifecycleBinding!,questionId:nextId,text:"which cases?")
        try await settle()
        try await checkList(b,"attention",[discussion],hint:"check_execution")
        _ = try await call(b,"dev_progress",["taskId":discussion.uuidString,"phase":"developing","message":"resumed"])
        try await settle()
        let replyFields = ["projectId":topic.projectId,"conversationId":topic.conversationId,
                           "taskId":discussion.uuidString,"questionId":nextId.uuidString,"text":"reconnect"]
        let replying = Task.detached { try Bridge.call("dev_answer",replyFields) }
        try await wait("trusted MCP reply") {
            Bridge.drain(a)
            return a.jobs[0].answers?.last?.questionId == nextId
        }
        let reply = try await replying.value
        precondition(reply.kind == "ok" && reply.text.contains("\"syncPending\":true"))
        try await settle()
        try await checkList(b,"attention",[discussion],hint:"review_answer")
        _ = try await call(b,"dev_progress",["taskId":discussion.uuidString,"phase":"testing","message":"checking reconnect"])
        try await settle()
        try await checkList(b,"attention",[])
        try act(b,.complete,"verified")
        try await settle()
        try act(a,.accept)
        try act(a,.close)
        try await settle()
        for node in [a,b] {
            let decoded = try await call(node,"dev_status",["taskId":discussion.uuidString])
            let value = try JSONDecoder().decode(DevJob.self,from:Data(decoded.utf8))
            precondition(value == node.jobs[0] && value.closed == true && value.questions?.count == 2)
            precondition(value.answers?.last?.text == "reconnect" && node.waking == nil)
        }
        print("Trusted clarifications, pending reply recovery, stale binding and closure passed")

        let support = try await claim()
        let helpID = UUID()
        let helpFields = ["taskId":support.uuidString,"questionId":helpID.uuidString,"text":"Suggest a test"]
        let helpRequest = helpFields.merging(["projectId":topic.projectId,"conversationId":topic.conversationId]) { x,_ in x }
        let askingHelp = Task.detached { try Bridge.call("dev_request_help",helpRequest) }
        try await wait("MCP assistance request") {
            Bridge.drain(b)
            return b.jobs[0].unanswered?.kind == .help
        }
        let helpResponse = try await askingHelp.value
        precondition(helpResponse.kind == "ok")
        try await settle()
        try await checkList(a,"attention",[support],hint:"respond_help")
        _ = try await call(b,"dev_request_help",helpFields)
        _ = try await call(a,"dev_answer",helpFields,ok:false)
        _ = try await call(a,"dev_request_help",helpFields,ok:false)
        _ = try await call(a,"dev_resolve_help",helpFields,ok:false)
        precondition(a.remaining == 8 && a.pendingSync.isEmpty && b.pendingSync.isEmpty)
        let pendingHelp = a.jobs[0]
        let helpBinding = a.lifecycleBinding!
        let attempted = try a.usedHelpDraft(job:pendingHelp,binding:helpBinding)
        precondition(!attempted)
        let never: @Sendable (String) async throws -> String = { _ in fatalError("unexpected model call") }
        try a.setProjectLimit(0,for:a.projectBudget!)
        let noBudget = try? await a.draftHelp(job:pendingHelp,binding:helpBinding,generate:never)
        let unused = try !a.usedHelpDraft(job:pendingHelp,binding:helpBinding)
        precondition(noBudget == nil && unused && a.sessionRemaining == 8)
        try a.setProjectLimit(1,for:a.projectBudget!)
        let draft = try await a.draftHelp(job:pendingHelp,binding:helpBinding) { text in
            precondition(text == "Suggest a test")
            return " Private\ndraft "
        }
        precondition(draft == "Private draft" && !a.busy && a.remaining == 0 && a.jobs[0] == pendingHelp)
        precondition(a.sessionRemaining == 7 && a.projectBudget?.usage.used == 1)
        try await settle()
        precondition(a.pendingSync.isEmpty && b.jobs[0].answers == nil)
        a.stop()
        try await wait("restart after local draft") { !b.online }
        a = Peer(store:left,historyURL:senderURL)
        a.testing = true
        try await connect()
        try await settle()
        precondition(a.jobs[0] == pendingHelp)
        let persisted = try a.usedHelpDraft(job:pendingHelp,binding:a.lifecycleBinding!)
        precondition(persisted)
        let repeated = try? await a.draftHelp(job:a.jobs[0],binding:a.lifecycleBinding!,generate:never)
        precondition(repeated == nil && a.remaining == 8)
        precondition((try? a.resolveHelp(job:pendingHelp,binding:helpBinding,advice:draft)) == nil)
        try a.resolveHelp(job:a.jobs[0],binding:a.lifecycleBinding!,advice:"check task identity after reconnect")
        try await settle()
        precondition(b.jobs[0].answers?.first?.text == "check task identity after reconnect")
        let status = try await call(b,"dev_status",["taskId":support.uuidString])
        precondition(!status.contains("Private") && !status.contains("draft"))
        _ = try await call(b,"dev_progress",["taskId":support.uuidString,"phase":"testing","message":"reconnected"])
        try await settle()
        let secondHelp = ["taskId":support.uuidString,"questionId":UUID().uuidString,"text":"Any more tests?"]
        _ = try await call(b,"dev_request_help",secondHelp)
        try await settle()
        try a.setProjectLimit(1,for:a.projectBudget!)
        let failure = try? await a.draftHelp(job:a.jobs[0],binding:a.lifecycleBinding!) { _ in throw Problem("fixture failure") }
        precondition(failure == nil && a.remaining == 0 && !a.busy && a.jobs[0].helpToReview != nil)
        precondition(a.sessionRemaining == 7 && a.projectBudget?.usage.used == 1)
        try a.resolveHelp(job:a.jobs[0],binding:a.lifecycleBinding!,advice:nil)
        try await settle()
        try await checkList(b,"attention",[support],hint:"help_declined")
        precondition(b.jobs[0].answers?.last?.kind == .declined)
        let finalQuestion = ["taskId":support.uuidString,"questionId":UUID().uuidString,"text":"Scope?"]
        _ = try await call(b,"dev_clarify",finalQuestion)
        try await settle()
        _ = try await call(a,"dev_answer",finalQuestion)
        try await settle()
        _ = try await call(b,"dev_request_help",["taskId":support.uuidString,"questionId":UUID().uuidString,"text":"fourth"],ok:false)
        try act(b,.complete,"tested")
        try await settle()
        try act(a,.accept)
        try act(a,.close)
        try await settle()
        precondition(b.jobs[0].closed == true && b.jobs[0].answers == a.jobs[0].answers && a.jobs[0].answers?.count == 3)

        // While the reviewer is drafting, a new result makes the original sheet stale.
        let crossing = try await claim()
        _ = try await call(b,"dev_request_help",["taskId":crossing.uuidString,"questionId":UUID().uuidString,"text":"advice?"])
        try await settle()
        try a.setProjectLimit(2,for:a.projectBudget!)
        let previous = a.jobs[0]
        let reviewer = a
        let waitForCompletion: @MainActor @Sendable () async throws -> Void = {
            try await wait("result before draft") { reviewer.jobs[0].state == .completed }
        }
        let drafting = Task { @MainActor in
            try? await reviewer.draftHelp(job:previous,binding:reviewer.lifecycleBinding!) { _ in
                try await waitForCompletion()
                return "late draft"
            }
        }
        try await wait("draft started") { a.busy }
        try act(b,.complete,"finished")
        try await settle()
        let lateDraft = await drafting.value
        precondition(lateDraft == nil && !a.busy && a.remaining == 0)
        precondition(a.sessionRemaining == 6 && a.projectBudget?.usage.used == 2)
        precondition((try? a.resolveHelp(job:previous,binding:a.lifecycleBinding!,advice:"late")) == nil)
        try act(a,.accept)
        try act(a,.close)
        try await settle()
        precondition(b.jobs[0].closed == true && b.jobs[0].answers == nil)
        print("Trusted help: MCP, draft isolation, consent, quota, restart, refusal and closure passed")
    }
}
