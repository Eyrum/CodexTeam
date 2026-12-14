import Foundation
import Network
import CryptoKit
import Combine

struct Packet: Codable, Sendable {
    var id: UUID
    var kind: String
    var text: String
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

    func join(_ code: String) throws {
        let parts = code.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: { $0 == ":" || $0 == "#" })
        guard parts.count == 3, let ip = IPv4Address(String(parts[0])),
              let port = NWEndpoint.Port(String(parts[1])), port.rawValue != 0,
              let key = Data(base64Encoded: String(parts[2])), key.count == 32 else { throw Problem("邀请格式无效") }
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
            self.send(Packet(id: UUID(), kind: "hello", text: "1"))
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
                    self.online = true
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
        guard pending.isEmpty, ["ask","delegate"].contains(msg.kind),
              !msg.text.isEmpty, msg.text.utf8.count <= 6000 else { reply(false, "请等待上次结果，内容限 6000 字节"); return }
        pending[msg.id] = reply
        record("发出 · \(msg.kind) · \(msg.text)")
        send(msg)
        DispatchQueue.main.asyncAfter(deadline: .now() + 125) { [weak self] in
            self?.pending.removeValue(forKey: msg.id)?(false, "等待超时，结果未知")
        }
    }

    private func handle(_ msg: Packet) {
        let id = msg.id
        switch msg.kind {
        case "ping": return
        case "ok","error":
            if let cb = pending.removeValue(forKey: id) {
                record("回执 · \(msg.text)")
                cb(msg.kind == "ok", msg.text)
            }
        case "accepted":
            if pending[id] != nil { record("对端已接单") }
        case "ask","delegate":
            if checking {
                send(Packet(id: id, kind: "error", text: "对端正在自检，请稍后重试"))
                return
            }
            guard allow, !busy, remaining > 0, !msg.text.isEmpty, msg.text.utf8.count <= 6000,
                  seen.insert(id).inserted else {
                send(Packet(id: id, kind: "error", text: "对端未开启接单、正忙、达到上限或请求重复"))
                return
            }
            busy = true
            remaining -= 1
            record("接单 · \(msg.kind) · \(msg.text)")
            send(Packet(id: id, kind: "accepted", text: ""))
            Task { [weak original = link] in
                let run = await Task.detached { Codex.execute(kind: msg.kind, text: msg.text) }.value
                busy = false
                updateHealth(run.ok, run.health)
                let result = Packet(id: id, kind: run.ok ? "ok" : "error", text: run.reply)
                record("本机结果 · \(result.text)")
                if let original, original === link { send(result) }
            }
        default: break
        }
    }
}
