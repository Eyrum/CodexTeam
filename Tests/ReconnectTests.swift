func runReconnectTests() {
    let start = ContinuousClock.now
    var heartbeat = ConnectionHeartbeat(now:start)
    func at(_ seconds: Int) -> ContinuousClock.Instant { start.advanced(by:.seconds(seconds)) }
    precondition(heartbeat.poll(at:at(10)) == .wait)
    precondition(heartbeat.poll(at:at(11)) == .ping)
    precondition(heartbeat.poll(at:at(11)) == .wait)
    heartbeat.received(at:at(20))
    precondition(heartbeat.poll(at:at(22)) == .ping)
    precondition(heartbeat.poll(at:at(65)) == .ping)
    precondition(heartbeat.poll(at:at(66)) == .timeout)
    // An overdue ping must never delay a timeout after long sleep.
    precondition(heartbeat.poll(at:at(3600)) == .timeout)
    heartbeat = ConnectionHeartbeat(now:at(3600))
    precondition(heartbeat.poll(at:at(3601)) == .wait)
    precondition(heartbeat.poll(at:at(3611)) == .ping)
    print("PASS connection heartbeat · ping cadence, receive timeout, sleep and fresh handshake")

    var policy = Reconnect()
    func send(_ event: Reconnect.Event, _ time: Double, _ jitter: Double = 0,
              connect: UInt64? = nil, retry: Double? = nil) {
        let result = policy.handle(event, now: time, jitter: jitter)
        precondition(result.connect == connect && result.retryAt == retry,
                     "Unexpected reconnect decision for \(event) at \(time)")
    }

    precondition(policy.state == .idle)
    send(.timer(0), 0)
    send(.start, 0, connect: 1)
    precondition(policy.state == .connecting)
    send(.start, 0)
    var time = 0.0
    for delay in [1.0, 2, 4, 8, 16, 32, 60, 60] {
        let id = policy.attempt
        let due = time + delay
        send(.lost(id), time, retry: due)
        precondition(policy.state == .backoff)
        precondition(policy.waitingStatus(now:time,hasTarget:true) == "约 \(Int(delay)) 秒后重连")
        precondition(policy.waitingStatus(now:due-0.25,hasTarget:true) == "约 1 秒后重连")
        precondition(policy.waitingStatus(now:due,hasTarget:false) == "正在寻找可信设备…")
        precondition(policy.waitingStatus(now:due,hasTarget:true) == nil)
        precondition(policy.waitingStatus(now:.nan,hasTarget:true) == nil)
        send(.lost(id), time, 1, retry: due)
        send(.timer(id), due - 0.1, retry: due)
        send(.timer(id - 1), due, retry: due)
        send(.timer(id), due, connect: id + 1)
        precondition(policy.waitingStatus(now:due,hasTarget:false) == nil)
        send(.timer(id), due)
        time = due
    }
    send(.connected(8), time)
    send(.authenticationFailed(8), time)
    send(.lost(9), time - 1)
    precondition(policy.state == .connecting)
    send(.connected(9), time)
    precondition(policy.state == .online)
    send(.lost(9), time + 29, 1, retry: time + 89)
    time += 89
    send(.timer(9), time, connect: 10)
    send(.connected(10), time)
    send(.connected(10), time + 20)
    time += 30
    send(.lost(10), time, 1, retry: time + 1.2)
    precondition(policy.waitingStatus(now:time,hasTarget:true) == "约 2 秒后重连")
    time += 1.2
    send(.timer(10), time, connect: 11)
    send(.lost(11), time, -1, retry: time + 1.6)

    for event in [Reconnect.Event.disconnect, .trustRevoked, .authenticationFailed(13)] {
        let id = policy.attempt
        send(event, time)
        time += 100
        send(.timer(id), time)
        send(.connected(id), time)
        send(.lost(id), time)
        send(.start, time)
        precondition(policy.state == .paused)
        precondition(policy.waitingStatus(now:time,hasTarget:true) == nil)
        send(.restart, time, connect: id + 1)
        send(.restart, time)
    }
}
