/// 每个对端持有一个实例，串行调用 handle，now 使用同一单调时钟的秒数。
/// 首次发送 .start，仅当 connect 返回编号时发起一次连接，回调带回该编号。
/// retryAt 非空时在该绝对时刻发送 .timer(失败的连接编号)，为空时取消定时器。
/// 暂停后仅用户明确要求 .restart 才恢复。调用方负责关闭连接和检查信任。
public struct Reconnect {
    public enum State: Equatable {
        case idle, connecting, online, backoff, paused
    }

    public enum Event {
        case start, restart, disconnect, trustRevoked
        case connected(UInt64), lost(UInt64), authenticationFailed(UInt64), timer(UInt64)
    }

    public private(set) var state: State = .idle
    public private(set) var attempt: UInt64 = 0
    private var deadline: Double?
    private var lastTime = -Double.infinity
    private var onlineSince = 0.0
    private var delay = 1.0

    public init() {}

    /// lost 同时表示连接失败和意外断线。jitter 是调用者采样的相对偏移，
    /// 限于 ±20%，最终等待 1～60 秒。连续在线满 30 秒后下次从 1 秒开始。
    public mutating func handle(_ event: Event, now: Double, jitter: Double = 0)
        -> (connect: UInt64?, retryAt: Double?) {
        guard now.isFinite, now >= lastTime else { return (nil, deadline) }
        lastTime = now
        switch event {
        case .disconnect, .trustRevoked:
            state = .paused
            deadline = nil
        case .authenticationFailed(attempt) where state != .idle:
            state = .paused
            deadline = nil
        case .start where state == .idle, .restart where state == .paused:
            delay = 1
            return begin()
        case .timer(attempt):
            if let deadline, now >= deadline { return begin() }
        case .connected(attempt) where state == .connecting:
            state = .online
            onlineSince = now
        case .lost(attempt) where state == .online || state == .connecting:
            if state == .online && now - onlineSince >= 30 { delay = 1 }
            let offset = jitter.isFinite ? min(0.2, max(-0.2, jitter)) : 0
            deadline = now + min(60, max(1, delay * (1 + offset)))
            delay = min(60, delay * 2)
            state = .backoff
        default:
            break
        }
        return (nil, deadline)
    }

    // Read the same deadline as the timer without advancing the retry policy.
    func waitingStatus(now: Double, hasTarget: Bool) -> String? {
        guard state == .backoff, let deadline, now.isFinite, now >= lastTime else { return nil }
        guard hasTarget else { return "正在寻找可信设备…" }
        guard deadline > now else { return nil }
        let seconds = Int(min(60, deadline - now).rounded(.up))
        return "约 \(seconds) 秒后重连"
    }

    private mutating func begin() -> (UInt64?, Double?) {
        attempt += 1
        state = .connecting
        deadline = nil
        return (attempt, nil)
    }
}

// Measure elapsed time across sleep without depending on calendar clock changes.
// A successful handshake starts both timers for this connection.
struct ConnectionHeartbeat {
    enum Action { case wait, ping, timeout }

    private var lastReceived: ContinuousClock.Instant
    private var lastPing: ContinuousClock.Instant

    init(now: ContinuousClock.Instant = .now) {
        lastReceived = now
        lastPing = now
    }

    mutating func received(at now: ContinuousClock.Instant = .now) {
        lastReceived = now
    }

    mutating func poll(at now: ContinuousClock.Instant = .now) -> Action {
        if lastReceived.duration(to:now) > .seconds(45) { return .timeout }
        guard lastPing.duration(to:now) > .seconds(10) else { return .wait }
        lastPing = now
        return .ping
    }
}
