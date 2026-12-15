import SwiftUI
import CryptoKit
import AppKit

@main enum Team {
    @MainActor static func start(_ peer: Peer) {
        do { try Bridge.prepare() } catch { peer.record("MCP 目录不可用") }
        peer.refreshLogin()
        Task {
            while !Task.isCancelled {
                Bridge.drain(peer)
                peer.tick()
                try? await Task.sleep(for: .milliseconds(350))
            }
        }
    }

    @MainActor static func main() {
        let env = ProcessInfo.processInfo.environment
        switch CommandLine.arguments.dropFirst().first {
        case "--mcp": Bridge.serve()
        case "--self-check":
            let result = Codex.selfCheck()
            print(result.health)
            if !result.ok { exit(1) }
        case "--probe":
            do { print(try Codex.check()) } catch { print(error.localizedDescription); exit(1) }
        case "--loopback":
            guard let encoded = env["TEAM_TEST_KEY"], let key = Data(base64Encoded: encoded), key.count == 32,
                  env["TEAM_BOX"] != nil else { exit(2) }
            let peer = Peer()
            peer.testing = true
            do {
                if let port = env["TEAM_PORT"] { try peer.join("127.0.0.1:\(port)#\(encoded)") }
                else { try peer.host(address: "127.0.0.1", key: key, port: 0) }
                peer.allow = env["TEAM_TEST_ALLOW"] == "1"
                start(peer)
                RunLoop.main.run()
            } catch { print(error.localizedDescription); exit(1) }
        default: TeamApp.main()
        }
    }
}

@MainActor struct TeamApp: App {
    @StateObject private var peer: Peer
    init() {
        let node = Peer()
        _peer = StateObject(wrappedValue: node)
        Team.start(node)
    }
    var body: some Scene {
        Window("Codex Team", id: "team") { Dashboard(peer: peer) }
            .windowResizability(.contentMinSize).defaultSize(width: 640, height: 660)
        MenuBarExtra("Codex Team", systemImage: peer.busy ? "bolt.horizontal.circle.fill" : "bubble.left.and.bubble.right") {
            TeamMenu(peer: peer)
        }
    }
}

struct TeamMenu: View {
    @ObservedObject var peer: Peer
    @Environment(\.openWindow) var openWindow
    var body: some View {
        Text(peer.checking ? "模型自检中…" : peer.busy ? "Codex 正在处理任务" : peer.status)
        Button("打开协作窗口") {
            openWindow(id: "team")
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
        Toggle("允许自动接单", isOn: $peer.allow).disabled(!peer.online)
        Button("断开连接") { peer.stop() }
        Divider()
        Button("退出 Codex Team") { peer.stopWake(); NSApp.terminate(nil) }
    }
}

struct Dashboard: View {
    @ObservedObject var peer: Peer
    @State private var code = ""
    @State private var message = ""
    @State private var mode = "ask"
    @State private var tip = ""
    @State private var waiting = false
    @State private var project = ""
    @State private var conversation = ""
    @State private var parent = ""
    @State private var review = ""
    @State private var showJobs = false
    @State private var address = Dashboard.localIP()

    static func localIP() -> String {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return "" }
        defer { freeifaddrs(first) }
        var fallback = ""
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let i = p.pointee
            guard let a = i.ifa_addr, a.pointee.sa_family == AF_INET, String(cString:i.ifa_name).hasPrefix("en") else { continue }
            var ip = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if getnameinfo(a, socklen_t(a.pointee.sa_len), &ip, socklen_t(ip.count), nil, 0, NI_NUMERICHOST) == 0 {
                fallback = String(decoding: ip.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
                if String(cString:i.ifa_name) == "en0" { return fallback }
            }
        }
        return fallback
    }

    func copyConfig() {
        guard let path = Bundle.main.executableURL?.path,
              let value = try? JSONEncoder().encode(path) else { return }
        let quoted = String(decoding: value, as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
        let config = """
        [mcp_servers.codex_team]
        command = \(quoted)
        args = ["--mcp"]
        tool_timeout_sec = 140
        default_tools_approval_mode = "prompt"
        """
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(config, forType: .string)
        tip = "已复制 MCP 配置，可添加到 ~/.codex/config.toml 后重启 Codex"
    }

    var pairing: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("连接另一台 Mac").font(.headline)
            if peer.invitation.isEmpty {
                HStack {
                    TextField("本机局域网 IPv4", text: $address)
                    Button("创建邀请") {
                        do {
                            var ip = in_addr()
                            guard inet_pton(AF_INET, address, &ip) == 1 else { throw Problem("请输入本机 IPv4") }
                            try peer.host(address: address, key: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }, port: 0)
                            tip = ""
                        } catch { tip = error.localizedDescription }
                    }
                }
                HStack {
                    SecureField("或粘贴对方的邀请", text: $code)
                    Button("用原邀请恢复主持") {
                        do { try peer.join(code, restoreAt: address); code = ""; tip = "" }
                        catch { tip = error.localizedDescription }
                    }.disabled(code.isEmpty)
                    Button("加入连接") {
                        do { try peer.join(code); code = ""; tip = "" } catch { tip = error.localizedDescription }
                    }.disabled(code.isEmpty)
                }
            } else {
                HStack {
                    Text("邀请含配对密钥，仅私下发给同事。")
                    Spacer()
                    Button("复制邀请") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(peer.invitation, forType: .string)
                        tip = "邀请已复制，请通过可信渠道分享"
                    }.buttonStyle(.borderedProminent)
                    Button("取消邀请") { peer.stop(); tip = "" }
                }
            }
        }.textFieldStyle(.roundedBorder)
    }

    var bindingControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let request = peer.invites.incoming, let offer = request.topic {
                HStack {
                    Text("主题邀请 · " + offer.projectId + " / " + offer.conversationId)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("拒绝") { peer.respond(to: request.id, accept: false) }
                    Button("接受并绑定") { peer.respond(to: request.id, accept: true) }
                }
                Text("接受后，主题内的任务、结果和评审将保存在双方本机。").font(.caption)
            }
            if !peer.invites.status.isEmpty { Text(peer.invites.status).font(.caption) }
            if let topic = peer.topic {
                HStack {
                    Label(topic.projectId + " / " + topic.conversationId, systemImage: "link")
                        .font(.headline).textSelection(.enabled)
                    Spacer()
                    if peer.invites.supported {
                        Button("邀请对方") {
                            do { try peer.invite(topic); tip = "" }
                            catch { tip = error.localizedDescription }
                        }.disabled(peer.invites.pending)
                    }
                    Button("解除绑定") {
                        do { try peer.bind(nil); tip = ""; mode = "ask"; parent = ""; review = ""; message = "" }
                        catch { tip = error.localizedDescription }
                    }.disabled(peer.invites.pending)
                }
                HStack {
                    TextField("关联任务 ID（可选）", text: $parent)
                    Button("取回回执") {
                        waiting = true
                        peer.submit(Packet(id: UUID(), kind: "recover", text: "", topic: topic,
                                           parentTaskId: parent.uppercased())) { ok, text in
                            waiting = false
                            tip = ok ? "已取回原回执" : text
                        }
                    }.disabled(peer.invites.pending || parent.isEmpty || waiting)
                    TextField("引用评审 ID（可选）", text: $review)
                }
                Text("此主题的任务、结果和发布的评审会保存在双方本机。").font(.caption).foregroundStyle(.secondary)
            } else if peer.supportsHistory {
                HStack {
                    TextField("项目 ID", text: $project)
                    TextField("主题 ID", text: $conversation)
                    if peer.invites.supported {
                        Button("邀请对方") {
                            do { try peer.invite(Topic(project, conversation)); tip = "" }
                            catch { tip = error.localizedDescription }
                        }
                    }
                    Button("手动绑定") {
                        do { try peer.bind(Topic(project, conversation)); tip = ""; message = "" }
                        catch { tip = error.localizedDescription }
                    }.disabled(project.isEmpty || conversation.isEmpty)
                }.disabled(peer.invites.pending)
                Text(peer.invites.supported ? "邀请须对方确认。也可双方手动绑定相同项目和主题。" : "对端不支持邀请，请双方手动绑定相同项目和主题。").font(.caption).foregroundStyle(.secondary)
            } else {
                Text("旧版对端，仅支持无历史文本。").foregroundStyle(.secondary)
            }
        }.textFieldStyle(.roundedBorder)
        .onChange(of: peer.topic) { _, _ in
            mode = "ask"; parent = ""; review = ""; message = ""; tip = ""
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: "bubble.left.and.bubble.right.fill").font(.title).foregroundStyle(.teal)
                Text("Codex Team").font(.title.bold())
                Spacer()
                if peer.topic != nil {
                    let count = peer.jobs.filter { $0.incoming && $0.state == .pending }.count
                    Button(count == 0 ? "开发单" : "开发单 (\(count))") { showJobs = true }
                        .disabled(peer.invites.pending)
                }
                Button("复制 MCP 配置") { copyConfig() }
                Circle().fill(peer.online ? Color.green : Color.secondary).frame(width: 8, height: 8)
                Text(peer.status)
                if peer.online { Button("断开") { peer.stop(); tip = "" } }
            }
            HStack {
                Text("本机 \(RuntimeInfo.local.label)　对端 \(peer.remoteInfo?.label ?? "未连接")")
                    .textSelection(.enabled)
                Spacer()
                if peer.online {
                    let features = [peer.supportsHistory ? "历史" : nil, peer.invites.supported ? "主题邀请" : nil,
                                    peer.supportsDevelopment ? "开发单" : nil, peer.supportsProgress ? "进度" : nil]
                        .compactMap { $0 }.joined(separator: " · ")
                    Text(features.isEmpty ? "仅文本协作" : "共同能力　\(features)")
                }
            }.font(.caption).foregroundStyle(.secondary)
            HStack {
                Text(peer.login)
                Button("重新检查") { peer.refreshLogin() }.buttonStyle(.link)
                Spacer()
                Text(peer.busy ? "正在处理接到的任务…" : "本次启动还可接 \(peer.remaining) 单")
            }.foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Image(systemName: peer.healthy == nil ? "circle.dashed" : peer.healthy == true ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(peer.healthy == nil ? Color.secondary : peer.healthy == true ? .green : .orange)
                VStack(alignment: .leading, spacing: 3) {
                    Text("本机模型 · 最近一次请求").font(.callout.weight(.medium))
                    Text(peer.checking ? "正在验证登录并请求模型…" : peer.health)
                        .font(.callout).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                VStack(spacing: 3) {
                    Button(peer.checking ? "检查中…" : "一键自检") { peer.selfCheck() }
                        .disabled(peer.checking || peer.busy)
                    Text("使用一次模型请求").font(.caption).foregroundStyle(.secondary)
                }
            }.padding(12).background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
            Divider()
            if !peer.online { pairing }
            else {
                bindingControls
                Toggle("允许对方自动唤起本机 Codex", isOn: $peer.allow).toggleStyle(.switch)
                Text(peer.checking ? "自检时暂不接单，结束后恢复原设置。" : "接单会使用本机 ChatGPT 额度。仅发送可共享的文本，关闭窗口后仍可接单。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if peer.history.isEmpty { Text("配对后，双方的提问、委派和回执会显示在这里。").foregroundStyle(.secondary) }
                        ForEach(Array(peer.history.enumerated()), id: \.offset) { index, item in
                            Text(item).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10).background(.background, in: RoundedRectangle(cornerRadius: 9)).id(index)
                        }
                    }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                }.background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
                .onChange(of: peer.history) { _, _ in proxy.scrollTo(peer.history.count - 1, anchor: .bottom) }
            }
            TextField("输入问题或交付要求…", text: $message, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(2...5)
            HStack {
                Picker("", selection: $mode) {
                    Text("提问").tag("ask")
                    Text("委派任务").tag("delegate")
                    if peer.topic != nil { Text("发布评审").tag("review") }
                }.labelsHidden().pickerStyle(.segmented).frame(width: peer.topic == nil ? 160 : 242)
                Spacer()
                Button("填入验收题") {
                    mode = "delegate"
                    message = "请计算 37 × 19，只返回 TEAM- 加上计算结果。"
                }
                Button(waiting ? "等待回执…" : "发送") {
                    let msg = Packet(id: UUID(), kind: mode, text: message, topic: peer.topic,
                                     parentTaskId: parent.isEmpty ? nil : parent.uppercased(),
                                     reviewId: review.isEmpty ? nil : review.uppercased())
                    waiting = true
                    tip = ""
                    peer.submit(msg) { ok, text in
                        waiting = false
                        tip = ok ? "收到对端回执" : text
                    }
                    message = ""
                }.disabled(peer.invites.pending || !peer.online || waiting || message.isEmpty || message.utf8.count > 6000).buttonStyle(.borderedProminent)
            }
            Text(message.utf8.count > 6000 ? "消息超过 6000 字节" : tip).foregroundStyle(.secondary).lineLimit(2)
        }.padding(24).frame(minWidth: 630, minHeight: 650)
        .sheet(isPresented:$showJobs) {
            if let topic = peer.topic { DevelopmentPanel(peer:peer, topic:topic) }
        }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.willTerminateNotification)) { _ in peer.stopWake() }
        .onChange(of: peer.topic) { _,_ in showJobs = false }
        .onChange(of: peer.online) { _, online in
            tip = ""
            if !online { parent = ""; review = ""; mode = "ask"; message = "" }
        }
    }
}
