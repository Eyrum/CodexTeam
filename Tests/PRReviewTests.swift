import Foundation

func testPRReviews() throws {
    func check(_ ok: Bool, line: Int = #line) throws {
        if !ok { throw Problem("PR 评审断言失败 · \(line)") }
    }
    func ownerView(_ owner: DevJob, _ worker: DevJob) throws -> DevJob {
        try owner.mirroring(worker.executionOnly,supportsLifecycle:true,supportsPRReview:true)
    }
    func receive(_ worker: DevJob, _ owner: DevJob) throws -> DevJob {
        try worker.receivingReview(owner.reviewPacket(),supportsPRReview:true)
    }
    func edit(_ job: DevJob, _ key: String, _ value: Any) throws -> DevJob {
        var fields = try JSONSerialization.jsonObject(with:JSONEncoder().encode(job)) as! [String:Any]
        fields[key] = value
        return try JSONDecoder().decode(DevJob.self,from:JSONSerialization.data(withJSONObject:fields))
    }
    func inbox(_ job: DevJob, ready: Bool = true) -> DevInboxItem {
        DevInboxItem(job:job,sync:nil,execution:nil,waking:false,lifecycleReady:ready)
    }
    let first = String(repeating:"a",count:40)
    let second = String(repeating:"b",count:40)
    let third = String(repeating:"c",count:40)
    let request = try DevJob(request:["repository":"org/project","text":"check reconnect"])
    let worker = try request.received().changing("approve").changing("dev_claim",["repository":request.repository])
    let report = ["prURL":"https://github.com/org/project/pull/2","headSHA":first,"tests":"original tests"]
    let submitted = try worker.changing("dev_report",report)
    let owner = try request.mirroring(submitted)
    let id = UUID()
    let review = DevPRReview(reviewId:id,reviewedSHA:first,text:"add retry coverage")
    let reply = DevPRReply(reviewId:id,text:"covered",delivery:DevPRDelivery(headSHA:second,tests:"tests 2"))
    let waiting = try owner.requestingReview(review)
    let pending = try receive(submitted,waiting)
    let initial = try owner.deliveryFields()
    try check(initial.history.isEmpty)
    try check(try initial.current == submitted.deliveryFields().current)
    try check(try edit(owner,"headSHA",first.uppercased()).deliveryFields().current == initial.current)
    try check(try edit(owner,"tests","different").deliveryFields().current != initial.current)
    try check((try? edit(owner,"prURL","https://github.com/other/project/pull/2").deliveryFields()) == nil)
    try check((try? edit(owner,"tests","").deliveryFields()) == nil)
    try check((try? worker.deliveryFields()) == nil)
    try check(try waiting.deliveryFields().history == pending.deliveryFields().history)
    try check(try waiting.deliveryFields().history != initial.history)
    let otherRound = try owner.requestingReview(.init(reviewId:UUID(),reviewedSHA:first,text:review.text))
    try check(try waiting.deliveryFields().history != otherRound.deliveryFields().history)
    try check(try waiting.requestingReview(review) == waiting)
    try check(try receive(pending,waiting) == pending)
    try check(try ownerView(waiting,pending) == waiting)
    try check(inbox(waiting).attention == nil && inbox(pending).attention == .respondReview)
    try check(inbox(pending).summary["reviewId"] == id.uuidString && !inbox(pending).summary.values.contains(review.text))
    try check(inbox(pending,ready:false).attention == .restoreBinding)
    try check((try? submitted.requestingReview(review)) == nil)
    try check((try? request.requestingReview(review)) == nil)
    try check((try? waiting.applying(.accept)) == nil && !waiting.canRequestReview)
    try check((try? waiting.respondingToReview(reply,reviewedSHA:first)) == nil)
    try check((try? submitted.respondingToReview(reply,reviewedSHA:first)) == nil)
    try check((try? submitted.receivingReview(waiting.reviewPacket())) == nil)
    try check((try? pending.wireJSON(supportsProgress:true,supportsLifecycle:true)) == nil)
    try check((try? waiting.mirroring(pending.executionOnly,supportsLifecycle:true)) == nil)
    try check((try? receive(pending,owner.applying(.accept))) == nil)
    for bad in ["", "line\nbreak",String(repeating:"字",count:201)] {
        try check((try? owner.requestingReview(.init(reviewId:id,reviewedSHA:first,text:bad))) == nil)
        try check((try? pending.respondingToReview(.init(reviewId:id,text:bad,delivery:nil),reviewedSHA:first)) == nil)
        try check((try? pending.respondingToReview(.init(reviewId:id,text:"fix",delivery:.init(headSHA:second,tests:bad)),reviewedSHA:first)) == nil)
    }
    for bad in [first,first.uppercased(),"invalid",""] {
        try check((try? pending.respondingToReview(.init(reviewId:id,text:"fix",delivery:.init(headSHA:bad,tests:"ok")),reviewedSHA:first)) == nil)
    }
    try check((try? pending.respondingToReview(reply,reviewedSHA:second)) == nil)
    try check((try? pending.respondingToReview(.init(reviewId:UUID(),text:"fix",delivery:nil),reviewedSHA:first)) == nil)
    let fixed = try pending.respondingToReview(reply,reviewedSHA:first)
    try check(try fixed.respondingToReview(reply,reviewedSHA:first) == fixed)
    try check(try receive(fixed,waiting) == fixed)
    let revised = try ownerView(waiting,fixed)
    try check(try ownerView(revised,fixed) == revised)
    try check(revised.originalDelivery == DevPRDelivery(headSHA:first,tests:report["tests"]!))
    try check(revised.headSHA == second && revised.tests == "tests 2" && revised.prURL == report["prURL"])
    try check(inbox(revised).attention == .reviewRevision && inbox(fixed).attention == nil)
    try check((try? ownerView(owner,fixed)) == nil)
    try check((try? ownerView(revised,submitted)) == nil)
    try check((try? revised.requestingReview(review)) == nil)
    try check((try? revised.requestingReview(.init(reviewId:id,reviewedSHA:second,text:"reuse"))) == nil)
    try check((try? fixed.changing("dev_report",report)) == nil)
    for (key,value) in [("prURL","https://github.com/org/project/pull/3"),("tests","overwrite"),("headSHA",third)] {
        try check((try? ownerView(waiting,edit(fixed,key,value))) == nil)
    }
    try check((try? ownerView(waiting,edit(fixed,"originalDelivery",["headSHA":first,"tests":"overwritten"]))) == nil)
    try check((try? waiting.mirroring(fixed,supportsLifecycle:true,supportsPRReview:true)) == nil)
    let r2 = DevPRReview(reviewId:UUID(),reviewedSHA:second,text:"why?")
    let secondRequest = try revised.requestingReview(r2)
    let pending2 = try receive(fixed,secondRequest)
    let explanation = DevPRReply(reviewId:r2.reviewId,text:"already tested",delivery:nil)
    let unchanged = try pending2.respondingToReview(explanation,reviewedSHA:second)
    let explained = try ownerView(secondRequest,unchanged)
    try check(try explained.deliveryFields().current == secondRequest.deliveryFields().current)
    try check(try explained.deliveryFields().history != secondRequest.deliveryFields().history)
    try check(explained.headSHA == second && explained.tests == "tests 2" && explained.prReplies?.count == 2)
    try check((try? receive(unchanged,waiting)) == nil)
    let r3 = DevPRReview(reviewId:UUID(),reviewedSHA:second,text:"one more test")
    let thirdRequest = try explained.requestingReview(r3)
    let pending3 = try receive(unchanged,thirdRequest)
    let rollback = DevPRReply(reviewId:r3.reviewId,text:"undo",delivery:.init(headSHA:first,tests:"old"))
    try check((try? pending3.respondingToReview(rollback,reviewedSHA:second)) == nil)
    let final = try pending3.respondingToReview(.init(reviewId:r3.reviewId,text:"added",delivery:.init(headSHA:third,tests:"tests 3")),reviewedSHA:second)
    let finished = try ownerView(thirdRequest,final)
    try check(!finished.canRequestReview && finished.prReplies?.first == reply && finished.originalDelivery == revised.originalDelivery)
    try check((try? finished.requestingReview(.init(reviewId:UUID(),reviewedSHA:third,text:"fourth"))) == nil)
    let accepted = try finished.applying(.accept)
    let closed = try accepted.applying(.close)
    let archived = try receive(final,closed)
    try check(try closed.deliveryFields().current == archived.deliveryFields().current)
    try check(try closed.deliveryFields().history == archived.deliveryFields().history)
    try check(try closed.deliveryFields().history != edit(closed,"originalDelivery",["headSHA":first,"tests":"updated"]).deliveryFields().history)
    try check((try? edit(closed,"headSHA",first).deliveryFields()) == nil)
    try check(try ownerView(closed,archived) == closed && archived.closed == true && archived.headSHA == third)
    try check((try? ownerView(closed,fixed)) == nil && (try? receive(archived,thirdRequest)) == nil)
    try check((try? owner.applying(.accept).requestingReview(review)) == nil)
    print("PR review: roles, revision chain, retries, stale SHA, tampering, limits and closure passed")
}
