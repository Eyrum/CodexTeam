import Foundation

func testDevInbox() throws {
    var draft = DevSubmissionDraft()
    draft.repository = "org/repo"
    draft.text = "first"
    let firstSend = draft.fields
    let sentJob = try DevJob(request:firstSend)
    let repeatedJob = try DevJob(request:draft.fields)
    precondition(sentJob == repeatedJob && sentJob.id == draft.taskID)
    draft.text = "next"
    precondition(!draft.acknowledge(firstSend) && draft.text == "next")
    draft.text = "first"
    precondition(!draft.acknowledge(firstSend) && draft.text == "first")
    let beforeRepoEdit = draft.fields
    draft.repository = "org/second"
    precondition(!draft.acknowledge(beforeRepoEdit) && draft.text == "first")
    let submittedDraft = draft.fields
    let sameText = draft.text
    draft.text = sameText
    precondition(draft.fields == submittedDraft)
    precondition(draft.acknowledge(submittedDraft) && draft.text.isEmpty && draft.repository == "org/second")
    draft.text = "first"
    precondition(!draft.acknowledge(submittedDraft) && draft.text == "first")
    print("PASS submission draft · stable retry ID, delayed receipt, repository edit and duplicate ACK")

    typealias Item = DevInboxItem
    func item(_ job: DevJob, _ sync: Item.Sync? = nil, execution: Item.Execution? = nil,
              waking: Bool = false, ready: Bool = true) -> Item {
        Item(job:job, sync:sync, execution:execution, waking:waking, lifecycleReady:ready)
    }
    let original = try DevJob(request:["repository":"org/Project", "text":"private fixture"])
    let incoming = try original.received()
    let approved = try incoming.changing("approve")
    let claimed = try approved.changing("dev_claim",["repository":incoming.repository])
    let review = try claimed.changing("dev_progress",["phase":"waiting_approval","message":"done"])
    let sender = try original.mirroring(review)
    let request = try sender.applying(.requestCancel,note:"changed scope")
    let requested = try review.receivingReview(request.reviewPacket())
    let completed = try requested.applying(.complete,note:"passed")
    let delivered = try request.mirroring(completed.executionOnly,supportsLifecycle:true)
    let accepted = try delivered.applying(.accept)
    let closed = try accepted.applying(.close)
    let rejected = try original.mirroring(incoming.changing("reject"))
    let submitted = try original.mirroring(claimed.changing("dev_report",[
        "prURL":"https://github.com/org/Project/pull/1","headSHA":String(repeating:"a",count:40),"tests":"ok"]))

    // A round may reuse an ID from another job. Never widen a task deep link.
    let roundID = UUID()
    let asked = try claimed.clarifying("dev_clarify",questionId:roundID,text:"private question")
    let questionOwner = try original.mirroring(asked,supportsLifecycle:true,supportsClarification:true)
    let answered = try questionOwner.clarifying("dev_answer",questionId:roundID,text:"private answer")
    let seen = try asked.receivingReview(answered.reviewPacket(),supportsClarification:true)
    let helpID = UUID()
    let help = try seen.clarifying("dev_request_help",questionId:helpID,text:"private help")
    let reviewTask = try DevJob(request:["taskId":roundID.uuidString,"repository":"org/Project","text":"different job"])
    let reviewWorker = try reviewTask.received().changing("approve").changing("dev_claim",["repository":reviewTask.repository])
    let reviewDelivery = try reviewWorker.changing("dev_report",[
        "prURL":"https://github.com/org/Project/pull/2","headSHA":String(repeating:"a",count:40),"tests":"ok"])
    let reviewed = try reviewTask.mirroring(reviewDelivery).requestingReview(DevPRReview(reviewId:roundID,
        reviewedSHA:String(repeating:"a",count:40),text:"private review"))
    let reviewOnWorker = try reviewDelivery.receivingReview(reviewed.reviewPacket(),supportsPRReview:true)
    let replied = try reviewOnWorker.respondingToReview(DevPRReply(reviewId:roundID,text:"historical review reply",delivery:nil),
                                                        reviewedSHA:String(repeating:"a",count:40))
    precondition(item(closed).summary["progressSeq"] == "1" && item(original).summary["progressSeq"] == nil)
    precondition(item(asked).summary["answerCount"] == "0" && item(help).summary["answerCount"] == "1")
    precondition(item(reviewed).summary["reviewReplyCount"] == "0" && item(replied).summary["reviewReplyCount"] == "1")
    precondition(item(original).summary["answerCount"] == nil && item(original).summary["reviewReplyCount"] == nil)
    precondition(!item(help).summary.values.contains("private answer") && !item(replied).summary.values.contains("historical review reply"))
    print("PASS recovery counters · progress, answers and review replies without text")
    let prefix = roundID.uuidString.prefix(8).lowercased()
    for job in [asked,questionOwner,answered,seen,help] {
        let row = item(job)
        precondition(row.matchesSearch(" Q: " + prefix + " ") && row.matchesSearch("q:" + roundID.uuidString))
        precondition(!row.matchesSearch("r:" + prefix) && !row.matchesSearch(roundID.uuidString))
        precondition(!row.matchesSearch("private") && !row.matchesSearch("q: "))
    }
    precondition(item(help).matchesSearch("q:" + helpID.uuidString))
    let differentOrders = [item(help),item(reviewed)]
    precondition(differentOrders.filter { $0.matchesSearch("q:" + prefix) }.map(\.id) == [original.id])
    precondition(differentOrders.filter { $0.matchesSearch("R:" + prefix) }.map(\.id) == [reviewTask.id])
    precondition(differentOrders.filter { $0.matchesSearch(roundID.uuidString) }.map(\.id) == [reviewTask.id])
    precondition(replied.pendingPRReview == nil && item(replied).matchesSearch("r:" + roundID.uuidString))
    precondition(!item(reviewed).matchesSearch("q:" + prefix) && !item(reviewed).matchesSearch("r:"))
    precondition(!item(reviewed).matchesSearch("private review"))
    precondition(!item(original).matchesSearch("q:" + original.id.uuidString))
    print("PASS inbox search · question, help and review IDs, historical rounds and task isolation")

    let cases: [(Item, Item.Attention?)] = [
        (item(original), .checkDelivery), (item(incoming), .reviewRequest),
        (item(approved,ready:false), .claim), (item(approved,waking:true), nil),
        (item(claimed), nil), (item(claimed,.pending), nil),
        (item(review), .reviewChanges), (item(review,execution:.running,waking:true), nil),
        (item(review,execution:.needsReview), .checkExecution),
        (item(sender,execution:.needsReview), nil), (item(request), nil),
        (item(requested,execution:.running,waking:true), .reviewCancellation),
        (item(requested,execution:.needsReview), .reviewCancellation),
        (item(requested,ready:false), .restoreBinding),
        (item(completed), nil), (item(delivered), .reviewDelivery),
        (item(submitted), .reviewDelivery), (item(submitted,ready:false), nil),
        (item(accepted), .close), (item(rejected), .close), (item(rejected,ready:false), nil),
        (item(closed), nil), (item(closed,.pending), nil),
        (item(closed,.pending,ready:false), .restoreBinding),
        (item(requested,.conflict), .conflict), (item(closed,.conflict), .conflict)
    ]
    for (row, expected) in cases {
        precondition(row.attention == expected && row.summary["attention"] == expected?.rawValue)
        precondition(row.matches(.all) && row.matches(.attention) == (expected != nil))
        precondition(row.matches(.sync) == (row.sync != nil))
        precondition(row.matches(.closed) == (row.job.closed == true))
        precondition(row.summary["execution"] == row.execution?.rawValue)
        precondition(row.summary["sync"] == row.sync?.rawValue)
        precondition(row.matchesSearch(" \(original.id.uuidString.prefix(8).lowercased()) "))
        precondition(row.matchesSearch("ORG/pro") && row.matchesSearch("  "))
        precondition(!row.matchesSearch("private fixture"))
    }
    let recovered = RecoveryOverview([item(closed,.conflict)])
    precondition(recovered.rows.count == 1 && recovered.closed == 1 && recovered.sync == 1 && recovered.attention == 1)
    precondition(recovered.rows.first?.sequence == review.progress?.seq && review.progress?.seq == 1)
    let combined = RecoveryOverview([item(closed,.conflict),item(replied)])
    precondition(combined.visible(.all).map(\.id) == [closed.id,replied.id])
    for filter in [Item.Filter.closed,.sync,.attention] {
        precondition(combined.visible(filter).map(\.id) == [closed.id])
    }
    precondition(combined.rows[0].status == "发单方 · 已关闭 · 待我处理 · 同步冲突")
    precondition(combined.rows[1].reviews == 1 && combined.rows[1].replies == 1)
    precondition(combined.rows[1].status == "接单方" && RecoveryOverview([]).visible(.all).isEmpty)
    let question = try claimed.clarifying("dev_clarify",questionId:UUID(),text:"private question")
    let openRound = RecoveryOverview([item(question)])
    precondition(openRound.rows.first?.questions == 1 && openRound.rows.first?.answers == 0)
    precondition(openRound.visible(.all,missingReplyOnly:true).first?.id == question.id)
    let rounds = RecoveryOverview([item(help,.pending),item(reviewed)])
    let missing = rounds.visible(.all,missingReplyOnly:true)
    precondition(missing.map(\.id) == [help.id,reviewed.id])
    precondition(missing[0].status.contains("提问未见回复") && missing[1].status.contains("评审未见回应"))
    precondition(rounds.visible(.sync,missingReplyOnly:true).map(\.id) == [help.id])
    precondition(rounds.visible(.closed,missingReplyOnly:true).isEmpty)
    precondition(RecoveryOverview([item(seen),item(replied)]).visible(.all,missingReplyOnly:true).isEmpty)
    print("PASS recovery missing replies · questions, help, reviews and intersecting filters")
    print("PASS recovery overview · overlapping counts, progress and open questions")
    let mixed = RecoveryOverview([item(closed,.conflict),item(replied,.pending)],
                                 pendingIDs:[closed.id,replied.id,UUID()])
    precondition(mixed.pending == 2 && mixed.conflicts == 1 && mixed.sync == 2)
    precondition(mixed.alsoPending == [closed.id] && recovered.alsoPending.isEmpty && recovered.pending == 0)
    do {
        let baseline = try RecoveryBaseline([item(answered),item(replied)])
        let reversed = try baseline.compare([item(replied),item(answered)])
        precondition(reversed.isEmpty)
        precondition((try? RecoveryBaseline([])) == nil)
        precondition((try? RecoveryBaseline([item(asked),item(answered)])) == nil)
        precondition((try? baseline.compare([item(replied),item(reviewed)])) == nil)
        let empty = try baseline.compare([])
        precondition(Set(empty.map(\.id)) == [answered.id,replied.id] && empty.allSatisfy { $0.reasons == ["缺少原单"] })
        let replaced = try baseline.compare([item(replied),item(sentJob)])
        precondition(replaced.count == 2)
        precondition(replaced.contains { $0.id == answered.id && $0.reasons == ["缺少原单"] })
        precondition(replaced.contains { $0.id == sentJob.id && $0.reasons == ["新增开发单"] })

        let otherAnswer = try questionOwner.clarifying("dev_answer",questionId:roundID,text:"another answer")
        let otherProgress = try claimed.changing("dev_progress",["phase":"waiting_approval","message":"different"])
        let otherTask = try DevJob(request:["taskId":original.id.uuidString,"repository":original.repository,"text":"edited"])
        let changes: [(Item,Item,String)] = [
            (item(original),item(otherTask),"任务"), (item(accepted),item(closed),"状态与结果"),
            (item(review),item(otherProgress),"进度"), (item(answered),item(otherAnswer),"问答"),
            (item(reviewOnWorker),item(replied),"交付与评审"), (item(closed),item(closed,.pending),"待办与同步"),
            (item(approved),item(approved,waking:true),"待办与同步")
        ]
        for (before,after,label) in changes {
            let diff = try RecoveryBaseline([before]).compare([after])
            precondition(diff.count == 1 && diff[0].id == before.id && diff[0].reasons.contains(label))
        }
        let conflict = [item(closed,.conflict)]
        let overlap = try RecoveryBaseline(conflict,pendingIDs:[closed.id])
        let same = try overlap.compare(conflict,pendingIDs:[closed.id])
        let cleared = try overlap.compare(conflict)
        precondition(same.isEmpty && cleared.first?.reasons == ["待办与同步"])
        precondition(overlap.total == 1 && overlap.attention == 1 && overlap.sync == 1 && overlap.closed == 1)
        print("PASS local recovery baseline · exact IDs, reordered rows, content, replies and sync changes")
    }
    let replayCases: [(Item.Sync, Bool, Item.Attention?)] = [
        (.pending, true, nil), (.pending, false, .restoreBinding), (.conflict, true, .conflict)
    ]
    for (sync, ready, expected) in replayCases {
        let restored = Item(job:approved,sync:sync,execution:nil,waking:false,lifecycleReady:ready,replaying:true)
        let row = RecoveryOverview([restored]).visible(.sync).first!
        precondition(row.status.contains(sync == .pending ? "补发待确认" : "同步冲突"))
        precondition(restored.attention == expected && restored.matches(.sync))
        precondition(restored.summary["replaying"] == (sync == .pending ? "true" : nil))
    }
    precondition(item(approved,.pending).attention == .claim && item(approved,.pending).summary["replaying"] == nil)
    let summary = item(closed,.conflict).summary
    precondition(summary == ["taskId":original.id.uuidString,"repository":"org/Project","direction":"outgoing",
                            "state":"completed","closed":"true","accepted":"true","cancelRequested":"true",
                            "sync":"conflict","attention":"conflict","progressSeq":"1"])
    print("Development inbox: \(cases.count) role, recovery, filter and summary checks passed")

    let number = "01234567-89AB-4CDE-8FAB-0123456789AB"
    for variant in ["8","9","A","B"] {
        let valid = number.replacingOccurrences(of:"8FAB",with:variant + "FAB")
        precondition(MemberInboxExport.parseRound(valid)?.uuidString == valid)
        precondition(MemberInboxExport.parseRound(valid.lowercased())?.uuidString == valid)
    }
    for invalid in ["", "invitation", " " + number, number + "\n", number + "\0",
                    number.replacingOccurrences(of:"-",with:""), "{\(number)}",
                    number.replacingOccurrences(of:"4CDE",with:"1CDE"),
                    number.replacingOccurrences(of:"8FAB",with:"7FAB"),
                    number.replacingOccurrences(of:"8FAB",with:"CFAB"),
                    number.replacingOccurrences(of:"8FAB",with:"FFAB")] {
        precondition(MemberInboxExport.parseRound(invalid) == nil)
    }
    print("PASS inbox round · canonical UUIDv4, case, variant, version and delimiters")

    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at:folder,withIntermediateDirectories:false)
    defer { try? fm.removeItem(at:folder) }
    let tags = InboxTags(round:UUID(),pair:String(repeating:"d",count:64),deliveries:[:])
    func export(_ rows: [Item], pending: Set<UUID> = [], conflicts: Set<UUID> = []) throws -> MemberInboxExport {
        try MemberInboxPayload(side:.coordinator,topic:Topic("private","member"),tags:tags,items:rows,
                               pending:pending,conflicts:conflicts).save(in:folder)
    }
    let overlap = [item(closed,.conflict)]
    let both: Set<UUID> = [original.id]
    for invalid in [[], [item(closed),item(closed)], [item(submitted)], overlap] as [[Item]] {
        precondition((try? export(invalid)) == nil)
    }
    precondition((try? export([item(closed)],pending:[UUID()])) == nil)
    let file = try export(overlap,pending:both,conflicts:both).file
    let raw = try String(contentsOf:file,encoding:.utf8)
    precondition(raw.contains("\"overlap\":1") && raw.contains("\"sync\":\"conflict\""))
    precondition(!raw.contains("private") && !raw.contains(original.id.uuidString))
    precondition((try? export([item(closed)])) == nil)
    let saved = folder.appendingPathComponent("original")
    try fm.moveItem(at:file,to:saved)
    try fm.createSymbolicLink(at:file,withDestinationURL:saved)
    precondition((try? export([item(closed)])) == nil)
    let after = try String(contentsOf:saved,encoding:.utf8)
    precondition(raw == after)
    print("PASS member export file · overlap, missing tags, invalid lists, exclusive creation and symlink")

    let owner = folder.appendingPathComponent("本机 清单")
    try fm.createDirectory(at:owner,withIntermediateDirectories:false)
    let target = owner.appendingPathComponent("batch")
    let data = Data(raw.utf8)
    let single = owner.appendingPathComponent("单份 清单.json")
    try PrivateExport.publishFile(data,to:single)
    let attributes = try fm.attributesOfItem(atPath:single.path)
    precondition(attributes[.posixPermissions] as? Int == 0o600)
    do {
        try PrivateExport.publishFile(Data("different".utf8),to:single)
        preconditionFailure("替换了已有清单")
    } catch PrivateExport.Failure.occupied {}
    let unchanged = try Data(contentsOf:single)
    let names = try fm.contentsOfDirectory(atPath:owner.path)
    precondition(unchanged == data && names == [single.lastPathComponent])
    try fm.removeItem(at:single)
    precondition((try? PrivateExport.publishFile(Data(),to:single)) == nil)
    precondition(!fm.fileExists(atPath:single.path))
    print("PASS atomic single inbox · verified bytes, private mode, no replacement and failure cleanup")
    let docs = [("a.json",data),("b.json",data)]
    for invalid in [[docs[0],docs[0]], [docs[0],("../escape.json",data)], [docs[0],("bad\0.json",data)]] {
        precondition((try? PrivateExport.publish(invalid,to:target)) == nil)
    }
    let leftovers = try fm.contentsOfDirectory(atPath:owner.path)
    precondition(leftovers.isEmpty && !fm.fileExists(atPath:owner.appendingPathComponent("escape.json").path))
    try fm.createDirectory(at:target,withIntermediateDirectories:false)
    precondition((try? PrivateExport.publish(docs,to:target)) == nil)
    let files = try fm.contentsOfDirectory(atPath:target.path)
    precondition(files.isEmpty)
    let link = owner.appendingPathComponent("link")
    try fm.createSymbolicLink(at:link,withDestinationURL:target)
    precondition((try? PrivateExport.publish(docs,to:link)) == nil)
    precondition((try? PrivateExport.publish(docs,to:link.appendingPathComponent("new"))) == nil)
    try fm.removeItem(at:target)
    precondition((try? PrivateExport.publish(docs,to:link)) == nil)
    try PrivateExport.publish(docs,to:target)
    precondition((try? PrivateExport.publish([("a.json",Data())],to:target)) == nil)
    let finalNames = try fm.contentsOfDirectory(atPath:owner.path).sorted()
    let copies = try docs.map { try Data(contentsOf:target.appendingPathComponent($0.0)) }
    precondition(finalNames == ["batch","link"] && copies == [data,data])
    print("PASS private export · atomic set, duplicate and unsafe names, existing paths and failure cleanup")
}
