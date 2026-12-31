import Foundation

func testTopicInvites() throws {
    let topic = try Topic(" 项目\n", "  reverse-review\t")
    let other = try Topic("项目", "other")
    require(topic.projectId == "项目" && topic.conversationId == "reverse-review", "trim")
    for bad in ["  ", " a b ", "a/b", "-name", String(repeating: "a", count: 65),
                "\u{093C}", String(repeating:"\u{0915}\u{093C}", count:65)] {
        require((try? Topic("p", bad)) == nil, "invalid id")
    }
    for scalar in ["\u{0958}", "\u{0F43}", "\u{FB2C}"] {
        let full = try Topic("p", String(repeating:scalar,count:64))
        let normalized = try Topic("p", full.conversationId)
        require(normalized == full, "NFC topic did not round trip")
    }
    func fresh() -> TopicInvites { TopicInvites(remote: TopicInvites.capabilities) }
    var a = fresh(), b = fresh()
    let request = try a.propose(topic)
    var invalid = request
    invalid.topic = try JSONDecoder().decode(Topic.self, from: Data(#"{"projectId":"a/b","conversationId":"c"}"#.utf8))
    func never(_ value: Topic) throws { fatalError("unexpected binding") }
    // Deliver the click or the reply before the scheduled timeout handler runs.
    let start = ContinuousClock.Instant.now
    for delay in [60, 3600] {
        var sender = fresh(), receiver = fresh()
        let request = try sender.propose(topic,now:start)
        _ = receiver.receive(request,bound:nil,available:true,now:start,bind:never)
        let late = start.advanced(by:.seconds(delay))
        let reply = receiver.respond(to:request.id,accept:true,bound:nil,now:late,bind:never)
        require(reply?.text == "expired" && receiver.deadline == nil, "late approval")
        let replay = receiver.receive(request,bound:nil,available:true,now:late,bind:never)
        require(replay?.text == "expired" && !receiver.pending, "expired invitation replay")
    }
    for delay in [74, 75, 3600] {
        var sender = fresh(), receiver = fresh()
        let request = try sender.propose(topic,now:start)
        _ = receiver.receive(request,bound:nil,available:true,now:start,bind:never)
        let reply = receiver.respond(to:request.id,accept:true,bound:nil,now:start.advanced(by:.seconds(59))) { _ in }!
        var selected: Topic?
        _ = sender.receive(reply,bound:nil,available:true,now:start.advanced(by:.seconds(delay))) { selected = $0 }
        require((selected == topic) == (delay < 75) && !sender.pending && sender.deadline == nil, "sender deadline")
    }
    print("PASS invitation deadlines · delayed acceptance, receiver timeout and replay")
    for caps in [[], ["sharedHistoryV1"], ["topicInviteV1"]] {
        var old = TopicInvites(remote: caps)
        require((try? old.propose(topic)) == nil, "old peer")
        _ = old.receive(request, bound: nil, available: true, bind: never)
        require(!old.pending, "ignore unsupported offer")
    }
    func deliver(_ state: inout TopicInvites, _ packet: Packet, _ bound: Topic? = nil,
                 available: Bool = true) -> Packet? {
        state.receive(packet, bound: bound, available: available, bind: never)
    }
    require(deliver(&b, invalid) == nil && !b.pending, "invalid wire topic")
    require(deliver(&b, request) == nil && b.incoming?.topic == topic, "explicit approval")
    require(deliver(&b, request) == nil, "duplicate while pending")
    var conflict = request
    conflict.topic = other
    require(deliver(&b, conflict)?.kind == "topic_reject", "same UUID different topic")
    require(b.respond(to: UUID(), accept: true, bound: nil, bind: never) == nil, "stale button")
    var left: Topic?, right: Topic?
    let accepted = b.respond(to: request.id, accept: true, bound: nil) { right = $0 }!
    var wrong = accepted
    wrong.id = UUID()
    _ = deliver(&a, wrong)
    wrong.id = request.id
    wrong.topic = other
    _ = deliver(&a, wrong)
    require(a.pending && right == topic, "mismatched receipts")
    _ = a.receive(accepted, bound: nil, available: true) { left = $0 }
    require(left == topic && !a.pending && !b.pending, "accept")
    _ = deliver(&a, accepted)
    require(deliver(&b, request, topic)?.kind == "topic_accept", "repeat receipt")
    require(deliver(&b, request)?.kind == "topic_reject", "unbound replay")
    for bound in [other, nil] {
        let offer = try a.propose(topic)
        let rejected = deliver(&b, offer, bound, available: bound != nil)!
        require(rejected.kind == "topic_reject" && rejected.text.isEmpty, "conflict or busy")
        _ = deliver(&a, rejected)
    }
    let invite = try a.propose(topic)
    _ = deliver(&b, invite)
    let no = b.respond(to: invite.id, accept: false, bound: nil, bind: never)!
    _ = deliver(&a, no)
    require(!a.pending && deliver(&b, invite)?.kind == "topic_reject", "decline")
    require(a.status.contains("已拒绝") && no.text == "declined", "explicit decline")
    let timed = try a.propose(topic)
    _ = deliver(&b, timed)
    let expired = b.expire(timed.id)!
    require(expired.kind == "topic_reject" && expired.text == "expired" && b.status.contains("超时"), "receiver timeout")
    require(deliver(&b, timed)?.text == expired.text && !b.pending, "replay preserves timeout")
    require(b.respond(to: timed.id, accept: true, bound: nil, bind: never) == nil, "stale approval")
    let wire = try JSONDecoder().decode(Packet.self, from: JSONEncoder().encode(expired))
    _ = deliver(&a, wire)
    require(!a.pending && a.status.contains("超时") && !a.status.contains("拒绝"), "sender sees expiry")
    for reason in ["", "private-text"] {
        var legacy = try a.propose(topic)
        _ = deliver(&a, wire)
        require(a.pending, "old timeout cannot cancel new request")
        legacy.kind = "topic_reject"
        legacy.text = reason
        _ = deliver(&a, legacy)
        require(!a.pending && a.status.contains("未接受") && !a.status.contains("private"), "unknown rejection")
    }
    let first = try a.propose(topic), second = try b.propose(other)
    let r1 = deliver(&b, first)!, r2 = deliver(&a, second)!
    _ = deliver(&a, r1)
    _ = deliver(&b, r2)
    require(!a.pending && !b.pending && a.status.contains("同时邀请") && b.status.contains("同时邀请"),
            "crossed invitations")
    require(deliver(&b,first)?.text == "crossed" && deliver(&a,second)?.text == "crossed",
            "crossed replay changed result")
    for delay in [74, 75, 3600] {
        var receiver = fresh(), sender = fresh()
        let previous = try receiver.propose(topic,now:start)
        let now = start.advanced(by:.seconds(delay))
        let offer = try sender.propose(other,now:now)
        let reply = receiver.receive(offer,bound:nil,available:true,now:now,bind:never)
        if delay < 75 {
            require(reply?.text == "crossed" && receiver.outgoing?.id == previous.id,
                    "live outgoing invitation lost")
        } else {
            require(reply == nil && receiver.outgoing == nil && receiver.incoming?.id == offer.id,
                    "expired outgoing invitation blocked a fresh incoming invitation")
            _ = receiver.expire(previous.id)
            require(receiver.incoming?.id == offer.id && receiver.deadline == now.advanced(by:.seconds(60)),
                    "old timer changed the fresh incoming invitation")
        }
    }
    for delay in [59, 60, 3600] {
        var receiver = fresh(), original = fresh(), next = fresh()
        let old = try original.propose(topic,now:start)
        _ = receiver.receive(old,bound:nil,available:true,now:start,bind:never)
        let now = start.advanced(by:.seconds(delay))
        let offer = try next.propose(other,now:now)
        let reply = receiver.receive(offer,bound:nil,available:true,now:now,bind:never)
        if delay < 60 {
            require(reply?.kind == "topic_reject" && receiver.incoming?.id == old.id, "live incoming lost")
        } else {
            require(reply == nil && receiver.incoming?.id == offer.id, "expired incoming blocked replacement")
            let replay = receiver.receive(old,bound:nil,available:true,now:now,bind:never)
            require(replay?.text == "expired" && receiver.expire(old.id) == nil, "old decision lost")
            require(receiver.incoming?.id == offer.id && receiver.deadline == now.advanced(by:.seconds(60)),
                    "stale callback changed replacement")
        }
    }
    print("PASS crossed invitation deadline · live offers preserved, expired offers replaced")
    var full = fresh(), sender = fresh()
    let declined = try sender.propose(topic)
    _ = deliver(&full,declined)
    let refusal = full.respond(to:declined.id,accept:false,bound:nil,bind:never)!
    _ = deliver(&sender,refusal)
    for _ in 1..<512 {
        let attempt = try sender.propose(topic)
        let busy = deliver(&full,attempt,available:false)!
        require(busy.text.isEmpty,"premature capacity")
        _ = deliver(&sender,busy)
    }
    let overflow = try sender.propose(topic)
    let limit = deliver(&full,overflow)!
    _ = deliver(&sender,limit)
    require(!sender.pending && !full.pending && sender.status.contains("手动绑定") && limit.text == "capacity",
            "capacity recovery hint")
    require(deliver(&full,declined)?.text == "declined" && deliver(&full,overflow)?.text == "capacity",
            "capacity must not evict prior decisions")
    print("PASS invitation recovery · crossed requests, capacity and preserved decisions")
    let late = try a.propose(topic)
    _ = deliver(&b, late)
    _ = a.expire(late.id)
    require(b.expire(late.id)?.kind == "topic_reject", "timeout")
    var stale = late
    stale.kind = "topic_accept"
    _ = deliver(&a, stale)
    let retry = try a.propose(topic)
    _ = deliver(&b, retry)
    let failed = b.respond(to: retry.id, accept: true, bound: nil) { _ in throw Problem("db") }
    require(failed?.kind == "topic_reject" && failed?.text == "", "failed bind")
    print("Topic invitation checks passed")
}
