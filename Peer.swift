import Foundation
import Network
import CryptoKit
import Combine

struct Packet: Codable, Sendable {
    var id: UUID
    var kind: String
    var text: String
    var topic: Topic?
    var parentTaskId: String?
    var reviewId: String?
    var capabilities: [String]?

    var event: SharedEvent {
        SharedEvent(id: id.uuidString, kind: kind, text: text, parent: parentTaskId, review: reviewId)
    }
}

@MainActor final class Peer: ObservableObject {
    @Published var status = "未连接"
    @Published var online = false
    @Published var history = [String]()
    @Published var allow = false
    @Published var busy = false
    @Published var remaining = 8
    @Published var invitation = ""
    @Published var login = "正在检查登录…"
    @Published var checking = false
    @Published var health = "尚未验证模型连接"
    @Published var healthy: Bool?
    @Published private(set) var topic: Topic?
    @Published private(set) var supportsHistory = false
    @Published private(set) var invites = TopicInvites()
    private var db: HistoryStore?
    private var scope: String?
    var testing = false
    private var listener: NWListener?
    private var link: NWConnection?
    private var secret = Data()
    private var sender: SymmetricKey?
    private var receiver: SymmetricKey?
    private var tx: UInt64 = 0
    private var rx: UInt64 = 0
    private var pending: [UUID:(Bool, String) -> Void] = [:]
    private var seen = Set<UUID>()
    private var lastReceived = Date()
    private var lastPing = Date()

    private var canNegotiate: Bool { online && !busy && pending.isEmpty }

    func invite(_ selection: Topic) throws {
        guard canNegotiate, topic == nil || topic == selection else { throw Problem("请先完成任务或解除现有绑定") }
        let request = try invites.propose(selection)
        send(request)
        expireInvite(request.id, after: 75)
    }

    private func expireInvite(_ id: UUID, after seconds: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self, weak connection = link] in
            guard let self, let connection, self.link === connection else { return }
            if let reply = self.invites.expire(id) { self.send(reply) }
        }
    }

    func respond(to id: UUID, accept: Bool) {
        var state = invites
        let reply = state.respond(to: id, accept: accept, bound: topic) { try applyBinding($0) }
        invites = state
        if let reply { send(reply) }
    }

    func bind(_ selection: Topic?) throws {
        guard !invites.pending else { throw Problem("请先处理主题邀请") }
        guard topic == nil || selection == nil || selection == topic else { throw Problem("请先解除现有绑定") }
        try applyBinding(selection)
        invites.clearStatus()
    }

    private func applyBinding(_ selection: Topic?) throws {
        guard online, !busy, pending.isEmpty else { throw Problem("请先连接并等待当前任务完成") }
        if let selection {
            guard supportsHistory else { throw Problem("对端不支持共享主题，请升级") }
            let folder = Bridge.folder.appendingPathComponent("History", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let store = try HistoryStore(url: folder.appendingPathComponent("events.sqlite"))
            let key = selection.scope(key: secret)
            let rows = try store.recent(in: key, limit: 30, pending: false)
            let uncertain = try store.recent(in: key, limit: 30, pending: true)
            db = store
            scope = key
            history = rows.map { "\($0.kind) · \($0.id)\n\($0.text)" }
            for entry in uncertain { record("未确认 · \(entry.id) · 不自动重发") }
        } else {
            db = nil
            scope = nil
            history.removeAll()
        }
        topic = selection
    }

    private func validate(_ msg: Packet) throws {
        guard msg.topic == topic else { throw Problem("项目或主题未绑定或不匹配，已拒绝请求") }
        if msg.topic == nil {
            guard msg.parentTaskId == nil, msg.reviewId == nil, ["ask","delegate"].contains(msg.kind) else {
                throw Problem("请显式指定并绑定项目和主题")
            }
        } else {
            guard supportsHistory, db != nil, scope != nil else { throw Problem("未启用共享历史") }
            for ref in [msg.parentTaskId,msg.reviewId].compactMap({ $0 }) {
                guard UUID(uuidString: ref)?.uuidString == ref else { throw Problem("引用 ID 格式不正确") }
            }
        }
    }

    private func localHistory(_ msg: Packet) throws -> String {
        guard let db, let scope else { throw Problem("未绑定主题") }
        return try db.context(in: scope, parent: msg.parentTaskId, review: msg.reviewId)
    }

    func record(_ value: String) {
        if testing { print(value); fflush(nil) }
        history.append(value)
        if history.count > 60 { history.removeFirst() }
    }

    func refreshLogin() {
        Task {
            login = await Task.detached {
                do { return try Codex.check() } catch { return error.localizedDescription }
            }.value
        }
    }

    func selfCheck() {
        guard !busy, !checking else { return }
        checking = true
        Task {
            let result = await Task.detached { Codex.selfCheck() }.value
            checking = false
            updateHealth(result.ok, result.health)
            refreshLogin()
        }
    }

    private func updateHealth(_ ok: Bool, _ summary: String) {
        healthy = ok
        health = Date().formatted(date: .omitted, time: .standard) + " · " + summary
    }

    func stop(_ message: String = "已断开") {
        listener?.cancel()
        listener = nil
        invitation = ""
        secret = Data()
        allow = false
        disconnect(message)
    }

    private func disconnect(_ message: String) {
        link?.cancel()
        link = nil
        sender = nil
        receiver = nil
        online = false
        supportsHistory = false
        invites = TopicInvites()
        topic = nil
        db = nil
        scope = nil
        history.removeAll()
        allow = false
        status = message
        let waiting = pending
        pending.removeAll()
        for cb in waiting.values { cb(false, "连接中断，执行结果未知") }
    }

    func host(address: String, key: Data, port: UInt16) throws {
        stop()
        secret = key
        let params = NWParameters.tcp
        if testing { params.requiredInterfaceType = .loopback }
        let server = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
        listener = server
        status = "正在监听…"
        server.stateUpdateHandler = { [weak self, weak server] state in
            DispatchQueue.main.async {
                guard let self, let server, self.listener === server else { return }
                switch state {
                case .ready:
                    self.status = "等待另一台 Mac"
                    self.invitation = "\(address):\(server.port!.rawValue)#\(key.base64EncodedString())"
                    if self.testing { self.record("LISTEN \(server.port!.rawValue)") }
                case .failed(let e): self.stop(e.localizedDescription)
                default: break
                }
            }
        }
        server.newConnectionHandler = { [weak self, weak server] conn in
            DispatchQueue.main.async {
                guard let self, let server, self.listener === server, self.link == nil else { conn.cancel(); return }
                self.connect(conn, host: true)
            }
        }
        server.start(queue: .main)
    }

    func join(_ code: String, restoreAt address: String? = nil) throws {
        let parts = code.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: { $0 == ":" || $0 == "#" })
        guard parts.count == 3, let ip = IPv4Address(String(parts[0])),
              let port = NWEndpoint.Port(String(parts[1])), port.rawValue != 0,
              let key = Data(base64Encoded: String(parts[2])), key.count == 32 else { throw Problem("邀请格式无效") }
        if let address {
            guard IPv4Address(address) != nil else { throw Problem("请输入本机局域网 IPv4") }
            try host(address: address, key: key, port: 0)
            return
        }
        stop()
        secret = key
        connect(NWConnection(host: .ipv4(ip), port: port, using: .tcp), host: false)
    }

    private func connect(_ c: NWConnection, host: Bool) {
        status = "正在验证对端…"
        link = c
        tx = 0
        rx = 0
        c.stateUpdateHandler = { [weak self, weak c] state in
            DispatchQueue.main.async {
                guard let self, let c, self.link === c else { return }
                switch state {
                case .ready: self.handshake(c, host: host)
                case .failed, .cancelled: self.disconnect("连接失败，请检查地址和防火墙")
                default: break
                }
            }
        }
        c.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self, weak c] in
            if let self, let c, self.link === c, !self.online { self.disconnect("连接超时") }
        }
    }

    private func read(_ c: NWConnection, size: Int, then: @escaping @MainActor (Data) throws -> Void) {
        c.receive(minimumIncompleteLength: size, maximumLength: size) { [weak self, weak c] data, _, _, _ in
            DispatchQueue.main.async {
                guard let self, let c, self.link === c else { return }
                guard let data, data.count == size else { self.disconnect("连接已关闭"); return }
                do { try then(data) }
                catch { self.disconnect("配对失败或消息校验失败") }
            }
        }
    }

    private func handshake(_ c: NWConnection, host: Bool) {
        let challenge = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        c.send(content: challenge, completion: .idempotent)
        read(c, size: 32) { [weak self] other in
            guard let self else { return }
            let salt = host ? challenge + other : other + challenge
            @MainActor func key(_ sendingHost: Bool) -> SymmetricKey {
                HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: self.secret), salt: salt,
                    info: Data("CodexTeam/1/\(sendingHost)".utf8), outputByteCount: 32)
            }
            self.sender = key(host)
            self.receiver = key(!host)
            self.send(Packet(id: UUID(), kind: "hello", text: "1", capabilities: TopicInvites.capabilities))
            self.readFrame(c)
        }
    }

    private func send(_ msg: Packet) {
        guard let c = link, let sender else { return }
        do {
            tx += 1
            let frame = try ChaChaPoly.seal(JSONEncoder().encode(msg), using: sender,
                                            authenticating: Data(String(tx).utf8)).combined
            let head = withUnsafeBytes(of: UInt32(frame.count).bigEndian) { Data($0) }
            c.send(content: head + frame, completion: .idempotent)
        } catch { disconnect("加密失败") }
    }

    private func readFrame(_ c: NWConnection) {
        read(c, size: 4) { [weak self] header in
            let size = header.reduce(0) { $0 * 256 + Int($1) }
            guard (28...110000).contains(size) else { throw Problem("长度错误") }
            self?.read(c, size: size) { [weak self] data in
                guard let self, let receiver = self.receiver else { return }
                self.rx += 1
                let body = try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: data), using: receiver,
                                               authenticating: Data(String(self.rx).utf8))
                let msg = try JSONDecoder().decode(Packet.self, from: body)
                self.lastReceived = Date()
                if !self.online {
                    guard msg.kind == "hello", msg.text == "1" else { throw Problem("握手失败") }
                    self.supportsHistory = msg.capabilities?.contains("sharedHistoryV1") == true
                    self.invites = TopicInvites(remote: msg.capabilities ?? [])
                    self.online = true
                    if self.testing, let name = ProcessInfo.processInfo.environment["TEAM_TEST_TOPIC"] {
                        try self.bind(Topic("fixture", name))
                    }
                    self.status = "已加密连接"
                    self.record("已配对")
                } else { self.handle(msg) }
                if self.link === c { self.readFrame(c) }
            }
        }
    }

    func tick() {
        guard online else { return }
        if Date().timeIntervalSince(lastReceived) > 45 { disconnect("对端超时，请重新连接"); return }
        if Date().timeIntervalSince(lastPing) > 10 {
            lastPing = Date()
            send(Packet(id: UUID(), kind: "ping", text: ""))
        }
    }

    func submit(_ msg: Packet, reply: @escaping (Bool, String) -> Void) {
        guard online else { reply(false, "请先配对"); return }
        let original: SharedEvent
        do {
            try validate(msg)
            if msg.kind == "history" { reply(true, try localHistory(msg)); return }
            guard !invites.pending else { throw Problem("请先处理主题邀请") }
            guard pending.isEmpty else { throw Problem("请等待上次结果") }
            if msg.kind == "recover" {
                guard let db, let scope, let ref = msg.parentTaskId,
                      let saved = try db.unconfirmed(ref, in: scope) else { throw Problem("本主题没有该待确认事件") }
                original = saved
            } else {
                guard ["ask","delegate","review"].contains(msg.kind),
                      !msg.text.isEmpty, msg.text.utf8.count <= 6000 else { throw Problem("内容限 6000 字节") }
                original = msg.event
                if let db, let scope {
                    _ = try localHistory(msg)
                    guard try db.put(original, in: scope, pending: true) else { throw Problem("重复请求") }
                }
            }
        } catch { reply(false, error.localizedDescription); return }
        pending[msg.id] = { [weak self] ok, text in
            guard let self else { return }
            do {
                if ok, msg.topic != nil {
                    guard let db = self.db, let scope = self.scope else { throw Problem("绑定已失效") }
                    try db.finish(original, result: text, in: scope)
                }
                let prefix = msg.topic != nil ? "\(original.kind == "review" ? "reviewId" : "taskId")=\(original.id)\n" : ""
                self.record("回执 · \(prefix)\(text)")
                reply(ok, prefix + text)
            } catch { reply(false, original.id + " · " + error.localizedDescription) }
        }
        record("发出 · \(msg.kind) · \(msg.text)")
        send(msg)
        DispatchQueue.main.asyncAfter(deadline: .now() + 125) { [weak self] in
            self?.pending.removeValue(forKey: msg.id)?(false, "等待超时，结果未知")
        }
    }

    private func handle(_ msg: Packet) {
        let id = msg.id
        switch msg.kind {
        case "topic_invite", "topic_accept", "topic_reject":
            var state = invites
            let reply = state.receive(msg, bound: topic, available: canNegotiate) { try applyBinding($0) }
            if invites.incoming == nil, let request = state.incoming { expireInvite(request.id, after: 60) }
            invites = state
            if let reply { send(reply) }
        case "ping": return
        case "ok","error":
            guard let cb = pending.removeValue(forKey: id) else { return }
            if msg.kind == "ok" && msg.topic != topic { cb(false, "对端未确认主题"); return }
            cb(msg.kind == "ok", msg.text)
        case "accepted":
            if pending[id] != nil { record("对端已接单") }
        case "recover":
            do {
                try validate(msg)
                guard allow, let db, let scope, let ref = msg.parentTaskId,
                      let saved = try db.get(ref, in: scope) else { throw Problem("对端没有对应记录或未开启接单") }
                let text: String
                if saved.kind == "review" { text = "评审已发布" }
                else if let result = try db.get(ref + ":result", in: scope) { text = result.text }
                else { throw Problem("未找到已完成的结果，不会重新执行") }
                send(Packet(id: id, kind: "ok", text: text, topic: topic))
            } catch { send(Packet(id: id, kind: "error", text: error.localizedDescription)) }
        case "ask","delegate","review":
            do {
                try validate(msg)
                guard !invites.pending else { throw Problem("对端正在确认主题") }
                guard allow else { throw Problem("对端未开启接单") }
                guard !checking, !busy else { throw Problem("对端正忙，请稍后重试") }
                guard !msg.text.isEmpty, msg.text.utf8.count <= 6000 else { throw Problem("消息长度无效") }
                let context = msg.topic == nil ? "" : try localHistory(msg)
                if let db, let scope {
                    if let existing = try db.get(id.uuidString, in: scope) {
                        guard existing == msg.event else { throw Problem("事件 ID 冲突") }
                        if msg.kind == "review" { send(Packet(id: id, kind: "ok", text: "评审已发布", topic: topic)); return }
                        guard let cached = try db.get(id.uuidString + ":result", in: scope) else {
                            throw Problem("已有接单记录，未取得结果，不重复执行")
                        }
                        send(Packet(id: id, kind: "ok", text: cached.text, topic: topic))
                        return
                    }
                }
                guard remaining > 0 || msg.kind == "review" else { throw Problem("对端接单次数已用完") }
                guard seen.insert(id).inserted else { throw Problem("重复请求") }
                if let db, let scope {
                    guard try db.put(msg.event, in: scope, pending: false) else { throw Problem("事件已存在") }
                }
                if msg.kind == "review" {
                    record("评审 · \(id.uuidString)\n\(msg.text)")
                    send(Packet(id: id, kind: "ok", text: "评审已发布", topic: topic))
                    return
                }
                busy = true
                remaining -= 1
                record("接单 · \(msg.kind) · \(msg.text)")
                send(Packet(id: id, kind: "accepted", text: "", topic: topic))
                Task { [weak original = link, db, scope] in
                    let run = await Task.detached {
                        Codex.execute(kind: msg.kind, text: msg.text, context: context, parent: msg.parentTaskId, review: msg.reviewId)
                    }.value
                    busy = false
                    updateHealth(run.ok, run.health)
                    var result = Packet(id: id, kind: run.ok ? "ok" : "error", text: run.reply, topic: msg.topic)
                    if run.ok, let db, let scope {
                        do {
                            try db.put(SharedEvent(id: id.uuidString + ":result", kind: "result", text: run.reply,
                                                   parent: id.uuidString), in: scope, pending: false)
                        } catch { result = Packet(id: id, kind: "error", text: "接单端结果未能写入历史") }
                    }
                    guard let original, original === link else { return }
                    record("本机结果 · \(result.text)")
                    send(result)
                }
            } catch { send(Packet(id: id, kind: "error", text: error.localizedDescription)) }
        default: break
        }
    }
}
