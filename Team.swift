import SwiftUI
import CryptoKit
import AppKit
import UniformTypeIdentifiers

@main enum Team {
    // Initialized only by an app or loopback launch, before creating any Peer.
    @MainActor private static let inboxOwner = Result { try InboxOwner(directory:Bridge.folder) }

    @MainActor static func start(_ peer: Peer, additional: [Peer] = []) {
        guard case .success(let owner) = inboxOwner else { return }
        peer.refreshLogin()
        Task {
            var receiving = true
            while !Task.isCancelled {
                if receiving {
                    if owner.isCurrent {
                        Bridge.drain(peer)
                    } else {
                        receiving = false
                        peer.record("收件箱目录已变化，已停止接收本机 MCP 请求。请核对目录后重启应用。")
                    }
                }
                peer.tick()
                for member in additional { member.tick() }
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
            do {
                _ = try inboxOwner.get()
                let peer = Peer()
                peer.testing = true
                if let port = env["TEAM_PORT"] { try peer.join("127.0.0.1:\(port)#\(encoded)") }
                else { try peer.host(address: "127.0.0.1", key: key, port: 0) }
                peer.testIntakeOnConnect = env["TEAM_TEST_ALLOW"] == "1"
                start(peer)
                RunLoop.main.run()
            } catch { print(error.localizedDescription); exit(1) }
        default:
            if case .failure(let error) = inboxOwner {
                NSApplication.shared.activate()
                let alert = NSAlert()
                alert.messageText = "无法启动 Codex Team"
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle:"关闭")
                alert.runModal()
                exit(1)
            }
            TeamApp.main()
        }
    }
}

@MainActor struct TeamApp: App {
    @StateObject private var peer: Peer
    private let additional: [Peer]
    init() {
        let quota = ModelQuota()
        let node = Peer(quota:quota)
        _peer = StateObject(wrappedValue: node)
        additional = DevPlan.members.dropFirst().map { Peer(member:$0,quota:quota) }
        Team.start(node,additional:additional)
    }
    var body: some Scene {
        Window("Codex Team", id: "team") { Dashboard(peer:peer,additional:additional) }
            .windowResizability(.contentMinSize).defaultSize(width: 640, height: 660)
        MenuBarExtra("Codex Team", systemImage: peer.busy ? "bolt.horizontal.circle.fill" : "bubble.left.and.bubble.right") {
            TeamMenu(peer:peer,additional:additional)
        }
    }
}

struct IntakeControls: View {
    @ObservedObject var peer: Peer

    var body: some View {
        let version = peer.intakeVersion
        ForEach(Peer.Intake.allCases, id:\.self) { permission in
            Toggle(permission.rawValue, isOn:Binding(
                get: { peer.intake.contains(permission) },
                set: { peer.setIntake(permission,enabled:$0,version:version) }
            )).disabled(!peer.intake.contains(permission) && !peer.canEnable(permission))
        }
    }
}

private struct ProjectCharges: View {
    let usage: ModelQuota.Usage
    let topic: String
    @State private var currentOnly = false

    var body: some View {
        let visible = usage.recentCharges(topic:currentOnly ? topic : nil)
        DisclosureGroup("本次启动 · 此成员在本项目已用 \(usage.used) 次") {
            HStack {
                Toggle("仅看当前主题的扣减",isOn:$currentOnly)
                Spacer()
                Text("\(visible.count) / \(usage.used) 次").monospacedDigit()
            }
            if visible.isEmpty {
                Text("当前主题未扣减次数。").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment:.leading,spacing:6) {
                        ForEach(visible) { charge in
                            HStack(alignment:.firstTextBaseline) {
                                Text(charge.date.formatted(date:.omitted,time:.standard))
                                    .monospacedDigit().foregroundStyle(.secondary)
                                Text(verbatim:"\(charge.action.rawValue) · \(charge.topic)")
                                    .textSelection(.enabled)
                            }
                        }
                    }.frame(maxWidth:.infinity,alignment:.leading)
                }.frame(height:min(120,CGFloat(visible.count) * 32))
            }
            Text("每条扣 1 次，启动后失败也计入。仅本机可见。")
                .font(.caption).foregroundStyle(.secondary)
        }.font(.callout)
    }
}

struct IntakeHistoryButton: View {
    @ObservedObject var peer: Peer
    let binding: UUID
    @State private var showing = false
    @State private var filter = IntakeHistory.Filter.all
    @State private var closeReason: IntakeHistory.Reason?
    @State private var currentOnly = false

    var body: some View {
        Button("授权记录") {
            filter = .all
            closeReason = nil
            currentOnly = false
            showing = true
        }
            .popover(isPresented:$showing) {
                if binding == peer.bindingID, let topic = peer.topic, let entries = peer.intakeHistory {
                    VStack(alignment:.leading,spacing:12) {
                        HStack {
                            Text("成员 \(peer.member) · \(topic.projectId)").font(.headline)
                            Spacer()
                            Button("完成") { showing = false }.keyboardShortcut(.cancelAction)
                        }
                        if let usage = peer.projectBudget?.usage, !usage.charges.isEmpty {
                            ProjectCharges(usage:usage,topic:topic.conversationId)
                        }
                        if peer.member == 1 {
                            let version = peer.intakeVersion
                            let active = Peer.Intake.allCases.filter { peer.intake.contains($0) }
                            HStack {
                                Text("当前主题 \(topic.conversationId) · " + (active.isEmpty
                                     ? "接单已关闭" : active.map(\.rawValue).joined(separator:"、")))
                                Spacer()
                                Button("关闭全部接单") { peer.closeIntake(version:version) }
                                    .disabled(active.isEmpty)
                            }
                        }
                        Divider()
                        if peer.hasDiscardedIntakeEntries {
                            Label("本机已移除较早的授权记录。此项目的记录可能不完整。", systemImage:"exclamationmark.triangle")
                                .font(.callout).fixedSize(horizontal:false,vertical:true)
                        }
                        if entries.isEmpty {
                            Text("当前保留的记录中没有此设备在本项目的授权变更。").foregroundStyle(.secondary)
                        } else {
                            let visible = entries.filter {
                                filter.matches($0.change,topic:currentOnly ? topic.conversationId : nil,
                                               closedBy:filter == .limits ? nil : closeReason)
                            }
                            if peer.member == 1 {
                                Picker("变更类型",selection:$filter) {
                                    Text("全部").tag(IntakeHistory.Filter.all)
                                    ForEach(Peer.Intake.allCases,id:\.self) { item in
                                        Text(item.rawValue).tag(IntakeHistory.Filter.permission(item))
                                    }
                                    Text("项目上限").tag(IntakeHistory.Filter.limits)
                                }.labelsHidden().pickerStyle(.segmented)
                                if filter != .limits {
                                    Picker("关闭原因",selection:$closeReason) {
                                        Text("不限").tag(nil as IntakeHistory.Reason?)
                                        ForEach(IntakeHistory.Reason.allCases,id:\.self) { reason in
                                            Text(reason.rawValue).tag(Optional(reason))
                                        }
                                    }.pickerStyle(.menu)
                                }
                                HStack {
                                    Toggle(filter == .all && closeReason == nil ? "仅当前主题（含项目级调整）" : "仅当前主题",isOn:$currentOnly)
                                        .disabled(filter == .limits)
                                    Spacer()
                                    Text("\(visible.count) / \(entries.count) 条").monospacedDigit()
                                }
                            }
                            if visible.isEmpty {
                                Text("保留的记录中没有符合筛选条件的变更。").foregroundStyle(.secondary)
                            } else {
                                ScrollView {
                                    LazyVStack(alignment:.leading,spacing:10) {
                                        ForEach(visible) { entry in
                                            VStack(alignment:.leading,spacing:3) {
                                                Text(entry.date.formatted(date:.abbreviated,time:.standard))
                                                    .font(.caption).foregroundStyle(.secondary)
                                                Text(entry.change.summary)
                                            }
                                        }
                                    }.frame(maxWidth:.infinity,alignment:.leading)
                                }.frame(height:min(260,CGFloat(visible.count) * 72))
                            }
                        }
                        Text("仅保留本机本次运行最近 \(IntakeHistory.capacity) 条变更。仅显示此可信设备在本项目的记录，最新在前。")
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(18).frame(width:430).fixedSize(horizontal:false,vertical:true)
                }
            }
    }
}

private struct RecoveryChanges: View {
    let reference: RecoveryBaseline
    let items: [DevInboxItem]
    let alsoPending: Set<UUID>

    var body: some View {
        if let changes = try? reference.compare(items,pendingIDs:alsoPending) {
            if changes.isEmpty {
                Text("全部原单与本机参照一致。仍需核对接收开关和对端记录。")
            } else {
                Text("与本机参照有差异 · \(changes.count) 单").foregroundStyle(.orange)
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:9) {
                        ForEach(changes) { change in
                            VStack(alignment:.leading,spacing:2) {
                                Text(change.id.uuidString).font(.caption.monospaced())
                                Text(change.reasons.joined(separator:"、"))
                            }
                        }
                    }.frame(maxWidth:.infinity,alignment:.leading)
                }.frame(height:min(210,CGFloat(changes.count) * 62))
                Text("正常更新也可能产生差异。请对照单号核实原因，缺单时先保留原设备记录。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else {
            Text("无法核对本机参照，请检查原单记录。").foregroundStyle(.orange)
        }
    }
}

private struct RecoveryButton: View {
    @State private var missingReplyOnly = false
    @State private var comparing = false
    @State private var confirmClear = false
    @State private var baselineError = ""
    @State private var filter = DevInboxItem.Filter.all
    @ObservedObject var peer: Peer
    let binding: UUID
    @State private var showing = false

    @ViewBuilder private func baselineControls(_ reference: RecoveryBaseline?, empty: Bool) -> some View {
        if let reference {
            HStack {
                Text("本机参照 · " + reference.date.formatted(date:.abbreviated,time:.standard))
                Spacer()
                Button(comparing ? "返回原单" : "核对全部差异") { comparing.toggle() }
                Button("清除…") { confirmClear = true }
                    .confirmationDialog("清除本机参照？",isPresented:$confirmClear,titleVisibility:.visible) {
                        Button("清除参照",role:.destructive) {
                            peer.clearRecovery(for:binding,id:reference.id)
                            comparing = false
                        }
                    } message: {
                        Text("清除后无法再核对这次记录。开发单和接收开关保持不变。")
                    }
            }.font(.callout)
            Text("记录时 · 全部 \(reference.total)    待我处理 \(reference.attention)    待同步 \(reference.sync)    已关闭 \(reference.closed)")
                .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
        } else if !empty {
            HStack {
                Button("记下全部原单") {
                    do { try peer.rememberRecovery(for:binding); baselineError = "" }
                    catch { baselineError = error.localizedDescription }
                }
                Text("重绑前记下本机参照，仅在本次运行期间保留。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !baselineError.isEmpty { Text(baselineError).foregroundStyle(.orange) }
        }
    }

    var body: some View {
        Button("核对恢复") {
            filter = .all
            missingReplyOnly = false
            comparing = false
            confirmClear = false
            baselineError = ""
            showing = true
        }
            .popover(isPresented:$showing) {
                VStack(alignment:.leading,spacing:10) {
                    HStack {
                        Text("恢复核对 · 成员 \(peer.member)").font(.headline)
                        Spacer()
                        Button("完成") { showing = false }.keyboardShortcut(.cancelAction)
                    }
                    if binding == peer.bindingID, let topic = peer.topic {
                        Text(verbatim:topic.projectId + " / " + topic.conversationId)
                        if peer.member == 1 {
                            HStack(spacing:16) {
                                ForEach(Peer.Intake.allCases,id:\.self) { permission in
                                    Text(permission.rawValue + (peer.intake.contains(permission) ? " 开" : " 关"))
                                }
                            }
                        }
                        if let report = peer.recoveryOverview(for:binding) {
                            Text("双方已就绪 · 本机当前主题").foregroundStyle(.secondary)
                            Text("全部 \(report.rows.count)    待我处理 \(report.attention)    待同步 \(report.sync)    已关闭 \(report.closed)")
                                .font(.body.monospacedDigit())
                            if report.sync > 0 {
                                Text("待发 \(report.pending) · 冲突 \(report.conflicts) · 两项重叠 \(report.alsoPending.count) 单")
                                    .font(.callout.monospacedDigit())
                            }
                            let reference = peer.recoveryReference(for:binding)
                            baselineControls(reference,empty:report.rows.isEmpty)
                            Divider()
                            if comparing, let reference {
                                RecoveryChanges(reference:reference,items:peer.inbox,alsoPending:report.alsoPending)
                            } else if report.rows.isEmpty {
                                Text("本机没有开发单，请核对设备和主题。")
                            } else {
                                Picker("筛选原单",selection:$filter) {
                                    ForEach(DevInboxItem.Filter.allCases,id:\.self) { group in
                                        Text(group.label).tag(group)
                                    }
                                }.pickerStyle(.segmented).labelsHidden()
                                let unanswered = report.visible(filter,missingReplyOnly:true)
                                Toggle("仅看本机未见提问回复或评审回应的原单（\(unanswered.count)）",isOn:$missingReplyOnly)
                                    .toggleStyle(.checkbox)
                                let visible = missingReplyOnly ? unanswered : report.visible(filter)
                                ScrollView {
                                    LazyVStack(alignment:.leading,spacing:9) {
                                        if visible.isEmpty { Text("当前筛选没有匹配的原单。").foregroundStyle(.secondary) }
                                        ForEach(visible) { row in
                                            VStack(alignment:.leading,spacing:2) {
                                                Text(row.id.uuidString).font(.caption.monospaced())
                                                Text(row.status + (report.alsoPending.contains(row.id) ? " · 同时待发" : ""))
                                                    .foregroundStyle(row.groups.contains(.sync) ? Color.orange : Color.secondary)
                                                Text("进度 " + (row.sequence.map { "#\($0)" } ?? "未上报")
                                                     + " · 提问 \(row.questions) · 回复 \(row.answers)"
                                                     + " · 评审 \(row.reviews) · 回应 \(row.replies)")
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                    }.frame(maxWidth:.infinity,alignment:.leading)
                                }.frame(height:min(240,CGFloat(max(1,visible.count)) * 78))
                            }
                            Text("提问含求助，回复含建议和拒绝。请双方在开发单中核对正文和编号，计数一致不能证明内容一致。")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("请等待双方就绪后再核对原单。如有待处理的邀请，请先核对邀请。")
                        }
                    } else {
                        Text("绑定已变化，请重新打开核对。")
                    }
                }.textSelection(.enabled).padding(18).frame(width:440).fixedSize(horizontal:false,vertical:true)
            }
    }
}

struct TeamMenu: View {
    @ObservedObject var peer: Peer
    let additional: [Peer]
    @Environment(\.openWindow) var openWindow
    var body: some View {
        Text(peer.checking ? "模型自检中…" : peer.busy ? "Codex 正在处理任务" : peer.status)
        Button("打开协作窗口") {
            openWindow(id: "team")
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
        if peer.online {
            Divider()
            if peer.waitingForTopic {
                Text("等待对方绑定同一主题 · 接单已暂停")
            } else {
                Text(peer.topic.map { "允许接收 · \($0.projectId) / \($0.conversationId)" } ?? "允许接收 · 未绑定主题")
            }
            IntakeControls(peer:peer)
            if let restriction = peer.quotaRestriction {
                Text(restriction.rawValue + " · 暂停新文本处理")
            }
            let version = peer.intakeVersion
            Button("关闭全部接单") { peer.closeIntake(version:version) }.disabled(peer.intake.isEmpty)
            Divider()
        }
        Button("断开主连接") { peer.stop() }
        Button("断开全部连接") { for node in [peer] + additional { node.stop() } }
        Divider()
        Button("退出 Codex Team") { peer.stopWake(); NSApp.terminate(nil) }
    }
}

private struct PendingReceiptsButton: View {
    @ObservedObject var peer: Peer
    let binding: UUID
    let topic: Topic
    @Binding var waiting: Bool
    @Binding var tip: String
    @State private var showing = false
    @State private var receipts = [HistoryStore.PendingReceipt]()
    @State private var filter = HistoryStore.PendingReceipt.Filter.all
    @State private var prefix = ""
    @State private var error = ""

    private func refresh() {
        receipts = []
        error = ""
        do { receipts = try peer.pendingReceipts(for:binding) }
        catch { self.error = "无法读取未确认回执，请核对当前绑定和历史库。" }
    }

    private func recover(_ item: HistoryStore.PendingReceipt) {
        guard binding == peer.bindingID, peer.topic == topic, peer.canRecoverReceipt, !waiting else { return }
        showing = false
        waiting = true
        tip = ""
        peer.submit(Packet(id:UUID(),kind:"recover",text:"",topic:topic,parentTaskId:item.id)) { ok, text in
            waiting = false
            guard peer.bindingID == binding else { return }
            tip = ok ? "已取回原回执" : text
        }
    }

    var body: some View {
        Button("未确认…") { filter = .all; prefix = ""; refresh(); showing = true }
            .popover(isPresented:$showing) {
                VStack(alignment:.leading,spacing:10) {
                    HStack {
                        Text("本机未确认回执").font(.headline)
                        Spacer()
                        Button("刷新列表") { refresh() }
                        Button("完成") { showing = false }.keyboardShortcut(.cancelAction)
                    }
                    if binding != peer.bindingID || peer.topic != topic {
                        Text("绑定已变化，请重新打开列表。")
                    } else if !error.isEmpty {
                        Text(error)
                    } else if receipts.isEmpty {
                        Text("当前主题没有未确认的请求。")
                    } else {
                        let visible = filter.select(receipts,prefix:prefix)
                        Text(verbatim:topic.projectId + " / " + topic.conversationId + " · \(visible.count) / \(receipts.count) 条")
                        HStack {
                            Picker("类型",selection:$filter) {
                                ForEach(HistoryStore.PendingReceipt.Filter.allCases,id:\.self) { kind in
                                    Text(kind.label).tag(kind)
                                }
                            }.labelsHidden().pickerStyle(.segmented).fixedSize()
                            TextField("编号前缀",text:$prefix).textFieldStyle(.roundedBorder)
                            if filter != .all || !prefix.isEmpty {
                                Button("清除") { filter = .all; prefix = "" }
                            }
                        }
                        Text("列表只读本机。点「取回」只向对端查询该条已保存的结果，不会重新执行。")
                            .font(.callout).fixedSize(horizontal:false,vertical:true)
                        if peer.waitingForTopic { Text("请等待双方绑定同一主题。") }
                        ScrollView {
                            LazyVStack(spacing:8) {
                                if visible.isEmpty { Text("没有匹配的回执，请核对类型或编号。").foregroundStyle(.secondary) }
                                ForEach(visible) { item in
                                    HStack {
                                        Text(HistoryStore.PendingReceipt.Filter(rawValue:item.kind)?.label ?? "未知")
                                        Text(verbatim:item.id).font(.caption.monospaced()).textSelection(.enabled)
                                        Spacer()
                                        Button("取回") { recover(item) }
                                            .disabled(waiting || !peer.canRecoverReceipt)
                                    }
                                }
                            }
                        }.frame(height:min(260,CGFloat(max(1,visible.count)) * 36))
                    }
                }.padding(18).frame(width:460).fixedSize(horizontal:false,vertical:true)
            }
    }
}

struct Dashboard: View {
    @ObservedObject var peer: Peer
    var additional: [Peer] = []
    var memberSettings = false
    @Environment(\.dismiss) private var dismiss
    @State private var showPlans = false
    @State private var showComparison = false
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
    @State private var recheck: Peer.PRRecheck?
    @State private var showTrust = false
    @State private var importSelection: Peer.ImportTarget?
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
            if peer.trustedMode {
                HStack {
                    Text(peer.trustedAddress.isEmpty ? "仅连接已保存的可信设备" : "主持时的地址 " + peer.trustedAddress)
                        .textSelection(.enabled)
                    Spacer()
                    Button("停止连接") { peer.stop() }
                }
            } else if peer.invitation.isEmpty {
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
            if !peer.resumeNote.isEmpty {
                Text(peer.resumeNote).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal:false,vertical:true)
            }
            if !peer.importNote.isEmpty { Text(peer.importNote).font(.callout).foregroundStyle(.secondary) }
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
                    if peer.supportsSync {
                        RecoveryButton(peer:peer,binding:peer.bindingID).id(peer.bindingID)
                    }
                    if peer.invites.supported {
                        Button("邀请对方") {
                            do { try peer.invite(topic); tip = "" }
                            catch { tip = error.localizedDescription }
                        }.disabled(peer.invites.pending)
                    }
                    if !memberSettings, let target = peer.importTarget {
                        Button("迁移旧历史…") { importSelection = target }.disabled(peer.invites.pending)
                    }
                    Button("解除绑定") {
                        do { try peer.bind(nil); tip = ""; mode = "ask"; parent = ""; review = ""; message = "" }
                        catch { tip = error.localizedDescription }
                    }.disabled(peer.invites.pending)
                }
                if let budget = peer.projectBudget {
                    HStack(spacing:10) {
                        Picker("此成员在本项目的上限",selection:Binding(
                            get: { budget.usage.limit },
                            set: { limit in
                                do { try peer.setProjectLimit(limit,for:budget); tip = "" }
                                catch { tip = error.localizedDescription }
                            }
                        )) {
                            ForEach(0...ModelQuota.maximum,id:\.self) { value in Text("\(value) 次").tag(value) }
                        }.pickerStyle(.menu).fixedSize().disabled(peer.invites.pending)
                        VStack(alignment:.leading,spacing:2) {
                            Text("已用 \(budget.usage.used) 次 · 当前可用 \(peer.remaining) 次")
                            if memberSettings, let restriction = peer.quotaRestriction {
                                Text(restriction.rawValue).font(.caption)
                            }
                        }.font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        IntakeHistoryButton(peer:peer,binding:peer.bindingID).id(peer.bindingID)
                    }
                    .help("本次启动内，同一可信设备在此项目的所有主题共用上限。文本任务与起草建议各扣一次，所有成员合计最多 8 次。")
                }
                if !memberSettings {
                    let binding = peer.bindingID
                    HStack {
                        PendingReceiptsButton(peer:peer,binding:binding,topic:topic,waiting:$waiting,tip:$tip)
                            .id(binding)
                        TextField("关联任务 ID（可选）", text: $parent)
                        Button("取回回执") {
                            guard binding == peer.bindingID, peer.topic == topic, peer.canRecoverReceipt,
                                  !waiting, !parent.isEmpty else { return }
                            waiting = true
                            tip = ""
                            peer.submit(Packet(id: UUID(), kind: "recover", text: "", topic: topic,
                                               parentTaskId: parent.uppercased())) { ok, text in
                                waiting = false
                                guard peer.bindingID == binding else { return }
                                tip = ok ? "已取回原回执" : text
                            }
                        }.disabled(!peer.canRecoverReceipt || parent.isEmpty || waiting)
                        TextField("引用评审 ID（可选）", text: $review)
                    }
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

    @MainActor private var settings: some View {
        VStack(alignment:.leading,spacing:14) {
            HStack {
                Text("成员 \(peer.member) · 连接设置").font(.title2.bold())
                Text(peer.status).foregroundStyle(.secondary)
                Spacer()
                Button("返回") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack {
                Button(peer.trustCode != nil ? "核对设备" : "设备信任") { showTrust = true }
                if peer.online { Button("断开") { peer.stop() } }
                Spacer()
                Text(peer.remoteInfo?.label ?? "尚未连接可信设备").foregroundStyle(.secondary)
            }
            if peer.online {
                bindingControls
                if let target = peer.prRecheck {
                    PRRecheckBanner(job:target.job,reopen:{ recheck = target },
                                    dismiss:{ peer.dismissPRRecheck(target) })
                }
            } else { pairing }
            if !tip.isEmpty { Text(tip).foregroundStyle(.orange) }
            Divider()
            Text("双方核对设备并保存后，断开并使用可信连接重新加入。绑定父任务的项目和主题后即可分派。返回后保持连接。")
                .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }.padding(22).frame(width:640)
    }

    @MainActor private var mainPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: "bubble.left.and.bubble.right.fill").font(.title).foregroundStyle(.teal)
                Text("Codex Team").font(.title.bold())
                Spacer()
                if !additional.isEmpty { Button("任务分工") { showPlans = true } }
                if peer.topic != nil {
                    let count = peer.inbox.filter { $0.matches(.attention) }.count
                    Button(count == 0 ? "开发单" : "开发单 · 待我处理 \(count)") { showJobs = true }
                        .disabled(peer.invites.pending)
                }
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
                                    peer.supportsDevelopment ? "开发单" : nil, peer.supportsProgress ? "进度" : nil,
                                    peer.canRetry ? "重连" : nil, peer.supportsSync ? "补发" : nil, peer.supportsLifecycle ? "验收" : nil,
                                    peer.supportsClarification ? "澄清" : nil, peer.supportsHelp ? "求助" : nil,
                                    peer.supportsPRReview ? "PR 评审" : nil,
                                    peer.supportsCodeup ? "Codeup MR" : nil,
                                    peer.trustedMode && peer.remoteInfo?.capabilities.contains("discoveryV1") == true ? "发现" : nil]
                        .compactMap { $0 }.joined(separator: " · ")
                    Text(features.isEmpty ? "仅文本协作" : "共同能力　\(features)")
                }
                Button(peer.trustCode != nil ? "核对设备" : "设备信任") {
                    showTrust = true
                }.buttonStyle(.link)
            }.font(.caption).foregroundStyle(.secondary)
            HStack {
                Text(peer.login)
                Button("重新检查") { peer.refreshLogin() }.buttonStyle(.link)
                Button("复制 MCP 配置") { copyConfig() }.buttonStyle(.link)
                Spacer()
                Text(peer.busy ? "正在处理接到的任务…" : "本次启动合计剩余 \(peer.sessionRemaining) 次")
            }.foregroundStyle(.secondary)
            if let query = peer.lastMCPQuery {
                HStack(spacing:6) {
                    Text("上次查询")
                    Text(query.time, style:.time)
                    Text("· MCP \(query.check.tool.label)")
                    Text(query.check.hint ?? "与本机应用一致")
                        .foregroundStyle(query.check.hint == nil ? Color.secondary : Color.orange)
                }.font(.caption).textSelection(.enabled)
                    .help("仅显示本次启动后最后一次 connection_status 查询。脚本也可发起查询，无法据此确认其他会话的版本。")
            }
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
                if let target = peer.prRecheck {
                    PRRecheckBanner(job:target.job, reopen:{ recheck = target },
                                    dismiss:{ peer.dismissPRRecheck(target) })
                }
                HStack(spacing:16) {
                    Text("允许接收").font(.callout.weight(.medium))
                    IntakeControls(peer:peer).toggleStyle(.switch)
                }
                if let restriction = peer.quotaRestriction {
                    Label(restriction.rawValue + "。暂停处理新文本和起草建议，取回旧回执仍需对应授权。",
                          systemImage:"info.circle")
                        .font(.callout).fixedSize(horizontal:false,vertical:true)
                }
                Text(peer.topic == nil
                     ? "未绑定时仅可接收文本任务，会调用本机 Codex。绑定主题后需重新开启。"
                     : "文本任务会调用本机 Codex。新开发单仍需本人批准。关闭窗口后授权保留，换绑或断线后关闭。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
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
                Button("离线核对…") { showComparison = true }
                    .help("只读两份开发单清单，无需连接或运行模型")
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
    }

    var body: some View {
        Group {
            if memberSettings { settings } else { mainPanel }
        }
        .sheet(isPresented:$showPlans) { PlanPanel(members:[peer] + additional) }
        .sheet(isPresented:$showComparison) { InboxComparisonPanel() }
        .sheet(item:$importSelection) { target in
            HistoryImportPanel(peer:peer, target:target)
        }
        .sheet(isPresented: $showTrust) {
            DeviceTrustPanel(peer: peer, address: $address)
        }
        .sheet(isPresented:$showJobs) {
            if let topic = peer.topic { DevelopmentPanel(peer:peer, topic:topic) }
        }
        .sheet(item:$recheck) { target in
            PRAcceptancePanel(peer:peer,job:target.job,binding:target.binding,topic:target.topic) { result in
                recheck = nil
                tip = result
            }.id(target.id)
        }
        .onChange(of:peer.lifecycleBinding) { _,binding in
            if recheck?.binding != binding { recheck = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.willTerminateNotification)) { _ in peer.stopWake() }
        .onChange(of: peer.topic) { _,_ in showJobs = false }
        .onChange(of:peer.importTarget) { _,_ in importSelection = nil }
        .onChange(of: peer.online) { _, online in
            tip = ""
            if !online { parent = ""; review = ""; mode = "ask"; message = "" }
        }
    }
}

// Deliberately independent of Dashboard's peers, history and permissions.
private struct InboxComparisonPanel: View {
    @Environment(\.dismiss) private var dismiss
    @State private var records: [MemberInboxExport.Side:InboxRecord] = [:]
    @State private var side = MemberInboxExport.Side.coordinator
    @State private var choosing = false
    @State private var loading = false
    @State private var report: InboxComparison?
    @State private var checkCounts = false
    @State private var expectedTotal = ""
    @State private var expectedClosed = ""

    private var checkedReport: InboxComparison? {
        checkCounts ? report?.checkingCounts(total:expectedTotal,closed:expectedClosed) : report
    }

    @State private var multiple = false
    @State private var expectedGroups = 2
    @State private var batch: InboxBatchComparison?
    @State private var issue = ""

    private func clearResults() {
        records.removeAll()
        checkCounts = false
        expectedTotal = ""
        expectedClosed = ""
        report = nil
        batch = nil
        issue = ""
    }

    private func source(_ role: MemberInboxExport.Side) -> some View {
        HStack {
            Text(role == .coordinator ? "A 端 · 发起方" : "B 端 · 回应方").font(.headline)
            Spacer()
            if let record = records[role] {
                Text((record.state == "ready" ? "已就绪" : "等待绑定") + " · 轮次 \(record.round.prefix(12))")
                    .monospacedDigit()
            }
            Button(records[role] == nil ? "选择清单…" : "重新选择…") {
                side = role
                records[role] = nil
                expectedTotal = ""
                expectedClosed = ""
                report = nil
                issue = ""
                choosing = true
            }.disabled(loading || choosing)
        }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            Text("离线核对开发单").font(.title2.bold())
            Picker("核对范围",selection:$multiple) {
                Text("一组连接").tag(false)
                Text("多组连接").tag(true)
            }.pickerStyle(.segmented).labelsHidden().disabled(loading || choosing)
                .onChange(of:multiple) { _,_ in clearResults() }
            if multiple {
                Text("每组使用独立轮次。请一次选中各组的 A、B 两份 JSON，顺序不限。")
                    .foregroundStyle(.secondary)
                HStack {
                    Picker("预期组数",selection:$expectedGroups) {
                        ForEach(2...4,id:\.self) { Text("\($0) 组").tag($0) }
                    }.frame(width:160).onChange(of:expectedGroups) { _,_ in clearResults() }
                    Spacer()
                    Button("选择多份清单…") {
                        clearResults()
                        choosing = true
                    }
                }.disabled(loading || choosing)
            } else {
                Text("请选择同一轮的两份原始 JSON 文件。只读取所选文件，不连接设备或更改开发单。")
                    .foregroundStyle(.secondary)
                source(.coordinator)
                source(.participant)
                if !records.isEmpty {
                    Grid(horizontalSpacing:16,verticalSpacing:5) {
                        GridRow {
                            Text("导出端")
                            Text("全部")
                            Text("已关闭")
                            Text("待同步")
                            Text("待发")
                            Text("冲突")
                            Text("重叠")
                        }.foregroundStyle(.secondary)
                        ForEach([MemberInboxExport.Side.coordinator,.participant],id:\.self) { role in
                            if let counts = records[role]?.counts {
                                GridRow {
                                    Text(role.rawValue)
                                    Text("\(counts.total)")
                                    Text("\(counts.closed)")
                                    Text("\(counts.syncing)").bold()
                                    Text("\(counts.pending)")
                                    Text("\(counts.conflicts)")
                                    Text("\(counts.overlap)")
                                }
                            }
                        }
                    }.font(.callout).monospacedDigit()
                    if report != nil {
                        HStack {
                            Toggle("核对恢复前单数",isOn:$checkCounts)
                            if checkCounts {
                                Text("全部")
                                TextField("总单数",text:$expectedTotal).frame(width:70)
                                Text("已关闭")
                                TextField("关闭数",text:$expectedClosed).frame(width:70)
                            }
                        }
                    }
                    Text("待同步按单去重。待发和冲突都包含重叠单。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Divider()
            if loading {
                ProgressView("正在读取清单…").controlSize(.small)
            } else if !issue.isEmpty {
                Label(issue,systemImage:"exclamationmark.triangle").foregroundStyle(.orange)
            } else if let batch {
                Label(batch.summary,systemImage:batch.matched ? "checkmark.circle" : "exclamationmark.triangle")
                    .font(.headline).foregroundStyle(batch.matched ? Color.green : .orange)
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:10) {
                        ForEach(batch.entries.indices,id:\.self) { index in
                            let entry = batch.entries[index]
                            HStack(alignment:.firstTextBaseline,spacing:8) {
                                Image(systemName:entry.matched ? "checkmark.circle" : "exclamationmark.triangle")
                                    .foregroundStyle(entry.matched ? Color.green : .orange).accessibilityHidden(true)
                                VStack(alignment:.leading,spacing:3) {
                                    if !entry.label.isEmpty {
                                        Text(verbatim:entry.label).font(.headline).monospacedDigit()
                                    }
                                    Text(verbatim:entry.detail).font(.callout).fixedSize(horizontal:false,vertical:true)
                                }
                            }
                        }
                    }.frame(maxWidth:.infinity,alignment:.leading)
                }.frame(height:190)
            } else if let report = checkedReport {
                Label(report.summary,systemImage:report.matched ? "checkmark.circle" : "exclamationmark.triangle")
                    .font(.headline).foregroundStyle(report.matched ? Color.green : .orange)
                if !report.matched {
                    if self.report?.matched == false {
                        Text("用核对码查找各端保留的单号前缀，再核实原单。").foregroundStyle(.secondary)
                    }
                    ScrollView {
                        LazyVStack(alignment:.leading,spacing:8) {
                            ForEach(report.issues.indices,id:\.self) { index in
                                Text(verbatim:report.issues[index])
                            }
                        }.frame(maxWidth:.infinity,alignment:.leading)
                    }.frame(height:160)
                }
            }
            Text("文件未签名。结果只反映导出时的记录，设备身份、平台提交和 CI 仍需独立核对。")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("返回") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.textSelection(.enabled).padding(22).frame(width:540)
        .fileImporter(isPresented:$choosing,allowedContentTypes:[.json],allowsMultipleSelection:multiple) { selection in
            guard case .success(let files) = selection, let file = files.first else {
                issue = "无法打开清单，请重新选择"
                return
            }
            let expected = side
            let groups = multiple ? expectedGroups : nil
            loading = true
            Task { @MainActor in
                defer { loading = false }
                do {
                    if let groups {
                        batch = try await Task.detached(priority:.userInitiated) {
                            try InboxBatchComparison(files:files,expected:groups)
                        }.value
                        return
                    }
                    let record = try await Task.detached(priority:.userInitiated) {
                        try InboxRecord.loadSelection(file)
                    }.value
                    guard record.side == expected else { throw Problem("请为 \(expected.rawValue) 端选择对应的文件") }
                    records[expected] = record
                    if let a = records[.coordinator], let b = records[.participant] {
                        report = try InboxComparison(a,b)
                    }
                } catch let problem as Problem { issue = problem.localizedDescription }
                catch { issue = "清单读取失败，请检查两端原始文件" }
            }
        }
    }
}

private struct HistoryImportPanel: View {
    @ObservedObject var peer: Peer
    let target: Peer.ImportTarget
    @Environment(\.dismiss) private var dismiss
    @State private var invitation = ""
    @State private var problem = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("迁移旧历史").font(.title2.bold())
            Text(target.topic.projectId + " / " + target.topic.conversationId).font(.headline)
            Text("仅使用与当前同事配对的原邀请。双方须在两分钟内分别确认。邀请和记录留在本机，双方只交换本次验证所需的证明。")
            Text("复制本主题已确认的消息、评审和已结束的开发单，保留原记录。导入内容可用于后续模型请求。未结束的任务不会迁移。")
            SecureField("本机粘贴原邀请", text: $invitation)
            if !problem.isEmpty { Text(problem).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("确认迁移") {
                    do {
                        try peer.confirmImport(invitation,for:target)
                        invitation = ""
                        dismiss()
                    } catch { problem = error.localizedDescription }
                }.disabled(invitation.isEmpty)
            }
        }.frame(width: 430).padding(24)
    }
}

private struct DeviceTrustPanel: View {
    @ObservedObject var peer: Peer
    @Binding var address: String
    @Environment(\.dismiss) private var dismiss
    @State private var endpoint = ""
    @State private var problem = ""
    @State private var confirmRemoval = false
    @State private var removalSnapshot: Peer.RemovalConfirmation?

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        problem = ""
        Task { @MainActor in
            do { try await action() }
            catch { problem = error.localizedDescription }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("设备信任 · 成员 \(peer.member)").font(.title2.bold())
                Spacer()
                Button("完成") { dismiss() }
            }
            if peer.online, peer.trustedMode {
                Label("已使用保存的设备密钥验证对方", systemImage: "checkmark.shield")
                if !peer.discoveryStopped, peer.remoteInfo?.capabilities.contains("discoveryV1") == true {
                    Text("已启用局域网发现，重连时优先验证新发现的地址。")
                }
                if peer.canRetry {
                    Text("意外断线时由加入端重试。点「断开」可停止。")
                }
            } else if let code = peer.trustCode {
                if peer.savedLocally && peer.savedRemotely {
                    Text("双方均已保存。下次连接可在「设备信任」中主持或加入。")
                } else {
                    Text("通过当面或通话核对两台 Mac 的确认码。只有完全一致才确认，随后双方分别保存。")
                    Text(code).font(.title.monospaced()).textSelection(.enabled)
                    HStack {
                        Button(peer.localConfirmed ? "本机已确认" : "确认两端一致") { peer.confirmTrust(code) }
                            .disabled(peer.localConfirmed)
                        Text(peer.remoteConfirmed ? "对端已确认" : "等待对端确认")
                    }
                    HStack {
                        Button(peer.savedLocally ? "本机已保存" : "保存到钥匙串") {
                            perform { try await peer.saveTrust(code) }
                        }.disabled(!peer.localConfirmed || !peer.remoteConfirmed || peer.savedLocally)
                        Text(peer.savedRemotely ? "对端已保存" : "等待对端保存")
                    }
                }
                Text("本次仍为邀请连接。保存后请双方断开，再用可信设备连接。旧邀请下的历史保留隔离。")
            } else if peer.online {
                Text("对端未提供设备信任能力，请双方升级后重新配对。")
            } else if peer.trustedMode {
                Text(peer.status)
                if !peer.trustedAddress.isEmpty {
                    Text("对端可点「查找可信设备」。下方为主持时的地址。换网后若需手动加入，请先核对当前 IP。")
                    Text(peer.trustedAddress).font(.body.monospaced()).textSelection(.enabled)
                }
                if peer.trustedAddress.isEmpty {
                    Text("未找到设备时，请检查双方局域网权限，或停止后手动输入地址。").foregroundStyle(.secondary)
                }
                Button("停止连接") { peer.stop() }
            } else if !peer.invitation.isEmpty {
                Text("请在邀请配对成功后核对确认码。要使用已保存的密钥，请先取消邀请。")
            } else {
                Text("首次使用请先通过邀请配对并保存设备密钥。之后一端主持，另一端自动查找。找不到时可手动输入主持地址。")
                HStack {
                    TextField("本机局域网 IPv4", text: $address)
                    Button("主持可信连接") { perform { try await peer.hostTrusted(address) } }
                }
                HStack {
                    Button("查找可信设备") { perform { try await peer.findTrusted() } }
                    TextField("或输入对端 IPv4:端口", text: $endpoint)
                    Button("加入可信连接") { perform { try await peer.joinTrusted(endpoint) } }
                }
                Text(peer.status).foregroundStyle(.secondary)
            }
            if peer.discoveryStopped {
                Label("局域网发现已停止。请检查本地网络权限后重新查找。",systemImage:"exclamationmark.triangle")
                    .foregroundStyle(.orange)
                Button("重新查找可信设备") { peer.restartDiscovery() }
            }
            Divider()
            Text("每个成员位置仅保存一台可信 Mac。撤销只影响当前位置。双方上次绑定一致时可恢复主题，接单和项目执行仍需本人授权。")
                .foregroundStyle(.secondary)
            Button("撤销本机信任…", role: .destructive) {
                removalSnapshot = peer.removalConfirmation
                confirmRemoval = true
            }
                .confirmationDialog("断开成员 \(peer.member) 并删除本机保存的设备密钥？",
                                    isPresented: $confirmRemoval, titleVisibility: .visible, presenting: removalSnapshot) { snapshot in
                    Button("断开并撤销", role: .destructive) { perform { try await peer.revokeTrust(confirming:snapshot) } }
                    Button("取消", role: .cancel) {}
                } message: { snapshot in
                    Text(removalWarning(snapshot))
                }
            if !problem.isEmpty { Text(problem).foregroundStyle(.orange) }
        }
        .padding(24).frame(width: 490).textFieldStyle(.roundedBorder)
        .disabled(peer.accessingKeychain).interactiveDismissDisabled(peer.accessingKeychain)
    }

    private func removalWarning(_ snapshot: Peer.RemovalConfirmation) -> String {
        let scope: String
        if let impact = snapshot.impact, let topic = snapshot.topic {
            let events = snapshot.unconfirmedCount.map { "未确认共享事件 \($0) 条。" } ?? "无法核对未确认共享事件。"
            scope = "当前主题 \(topic.projectId) / \(topic.conversationId) 有 \(impact.affected) 张单需核对。"
                + "未关闭 \(impact.open) 张，待同步或有冲突 \(impact.unsynced) 张，重叠只计一次。"
                + events + "其他主题未检查。"
        } else {
            scope = "当前没有绑定的可信主题，无法核对该设备的未关闭单、待同步记录和未确认共享事件。"
        }
        return scope + "\n将请求停止已唤醒的会话。历史和对端副本会保留，但删除密钥后本机无法再通过原连接补发记录。其他成员的连接不受影响。"
    }
}
