import SwiftUI

struct PRRecheckBanner: View {
    let job: DevJob
    let reopen: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing:10) {
            Image(systemName:"arrow.clockwise.circle").font(.title2).foregroundStyle(Color.accentColor)
            VStack(alignment:.leading,spacing:3) {
                Text("已重连 · 上次 \(job.deliveryName) 核对中断").fontWeight(.medium)
                Text(verbatim:"\(job.repository) · \(job.id.uuidString.prefix(8)) · \(job.headSHA?.prefix(12) ?? "")")
                    .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Button("重新核对…",action:reopen).buttonStyle(.borderedProminent)
            Button(action:dismiss) { Image(systemName:"xmark") }
                .buttonStyle(.plain).help("忽略提醒，仍可从开发单打开").accessibilityLabel("忽略核对提醒")
        }.padding(10).background(.quaternary.opacity(0.5),in:RoundedRectangle(cornerRadius:10))
    }
}

struct GitHubCIHistory: View {
    let entries: [GitHubCI.History.Entry]

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            Text("本次窗口的核对记录").font(.headline)
            Text("按本机读取时间倒序显示。两次查询之间的变化可能没有读到。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            Divider()
            ScrollView {
                VStack(alignment:.leading,spacing:10) {
                    ForEach(entries.reversed()) { entry in
                        VStack(alignment:.leading,spacing:3) {
                            HStack {
                                Text("#\(entry.id) · \(entry.source.rawValue)").fontWeight(.medium)
                                Spacer()
                                Text(entry.time.formatted(date:.omitted,time:.standard)).monospacedDigit()
                            }
                            Text(verbatim:entry.summary)
                            Text(verbatim:entry.detail).font(.callout)
                                .foregroundStyle(entry.alreadyFinished + entry.removed > 0 ? Color.orange : Color.secondary)
                        }.fixedSize(horizontal:false,vertical:true)
                        if entry.id != entries.first?.id { Divider() }
                    }
                }.padding(.trailing,6)
            }.frame(height:min(270,CGFloat(entries.count)*90))
            if let first = entries.first, first.id > 1 {
                Text("仅保留最近 \(entries.count) 次核对").font(.caption).foregroundStyle(.secondary)
            }
        }.padding(14).frame(width:416).textSelection(.enabled)
    }
}

struct GitHubCISummary: View {
    let ci: GitHubCI
    let history: GitHubCI.History
    @State private var showingHistory = false
    @State private var hidePassed = true

    @ViewBuilder private func icon(_ state: GitHubCI.State) -> some View {
        switch state {
        case .passed: Image(systemName:"checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName:"xmark.circle.fill").foregroundStyle(.red)
        case .pending: Image(systemName:"clock").foregroundStyle(.secondary)
        case .missing,.inconclusive,.unknown: Image(systemName:"exclamationmark.triangle").foregroundStyle(.orange)
        }
    }

    var body: some View {
        let changes = history.changes
        let visible = ci.reviewItems(hidePassed:hidePassed)
        let mixed = ci.state != .passed && ci.items.contains { $0.state == .passed }
        return VStack(alignment:.leading,spacing:5) {
            HStack {
                Label {
                    Text(verbatim:ci.summary).fontWeight(.medium).fixedSize(horizontal:false,vertical:true)
                } icon: { icon(ci.state) }
                Spacer()
                Button("核对记录（\(history.entries.last?.id ?? 0)）") { showingHistory.toggle() }
                    .controlSize(.small).fixedSize()
                    .popover(isPresented:$showingHistory) { GitHubCIHistory(entries:history.entries) }
            }
            if !changes.isEmpty {
                HStack {
                    Text("与上次核对相比 · \(changes.count) 项变化").foregroundStyle(.secondary)
                    if changes.contains(where:{ $0.kind == .removed }) {
                        Text("有检查不再返回，请核实原因").foregroundStyle(.orange)
                    }
                }.font(.caption)
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:0) {
                        ForEach(changes) { change in
                            HStack {
                                if change.kind == .removed {
                                    Image(systemName:"minus.circle").foregroundStyle(.orange)
                                } else {
                                    icon(change.item.state)
                                }
                                Text(verbatim:change.item.name).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(verbatim:change.label).font(.caption).lineLimit(1).layoutPriority(1)
                            }.frame(height:22).help(change.item.name + " · " + change.label)
                        }
                    }
                }.frame(height:min(66,CGFloat(changes.count)*22))
            }
            if !ci.items.isEmpty {
                DisclosureGroup {
                    ScrollView {
                        LazyVStack(alignment:.leading,spacing:0) {
                            ForEach(visible) { item in
                                HStack {
                                    icon(item.state)
                                    Text(verbatim:item.name).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Text(verbatim:item.detail).font(.caption.monospaced()).lineLimit(1).layoutPriority(1)
                                }.frame(height:24).help(item.name + " · " + item.detail)
                            }
                        }
                    }.frame(height:min(96,CGFloat(visible.count)*24))
                } label: {
                    Text("查看检查与提交状态（\(visible.count)/\(ci.items.count)）")
                    Spacer()
                    if mixed {
                        Toggle("隐藏已通过",isOn:$hidePassed).toggleStyle(.checkbox)
                    }
                }.font(.callout)
            }
            if !ci.state.allowsReview {
                Text("请在 GitHub 查看原因，处理后重新核对。").font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

// All verification state belongs to this presentation. It expires on dismissal
// and is never saved with the development order or sent to the other device.
struct PRAcceptancePanel: View {
    @ObservedObject var peer: Peer
    let job: DevJob
    let binding: UUID
    let topic: Topic
    let finish: (String) -> Void

    @State private var windowID = UUID()
    @State private var fork = ""
    @State private var author = ""
    @State private var base = "main"
    @State private var manualGitHub = false
    private var manual: Bool { job.isCodeup || manualGitHub }
    @State private var manualSHA = ""
    @State private var copiedArguments = false
    @State private var review = GitHubPR.Review()
    private var checked: GitHubPR.Checked? { review.checked }
    @State private var operation: Task<Void,Never>?
    @State private var error = ""

    private var stale: Bool {
        peer.lifecycleBinding != binding || !peer.jobs.contains(job) ||
            peer.syncBlocksEdits(job.id) || peer.invites.pending
    }

    private var request: GitHubPR? {
        try? GitHubPR(job:job,binding:binding,fork:fork,author:author,base:base)
    }

    private var manualMatch: Bool {
        (!job.isCodeup || CodeupReview(job) != nil) && job.matchesManualReview(manualSHA)
    }

    private func copyCodeupArguments() {
        copiedArguments = false
        guard !stale else { return }
        do {
            let text = try peer.codeupReviewArguments(job,binding:binding)
            let board = NSPasteboard.general
            board.clearContents()
            guard board.setString(text,forType:.string) else { throw Problem("无法复制核对参数，请重试") }
            copiedArguments = true
            error = ""
        } catch { self.error = error.localizedDescription }
    }

    private var acknowledgement: String {
        switch checked?.ci.state {
        case .missing: return "我已审查差异和测试结果，了解此提交没有可见的 CI 记录"
        case .inconclusive: return "我已审查差异和测试结果，并核实跳过或中性结果的原因"
        default: return "我已审查当前差异、测试结果和 CI 情况"
        }
    }

    private func reset() {
        review = GitHubPR.Review()
        error = ""
    }

    private func verify(_ source: GitHubCI.History.Source) {
        guard !stale, operation == nil, let request, !manual else { return }
        error = ""
        operation = Task { @MainActor in
            defer { operation = nil }
            do {
                if source == .confirmation {
                    guard let checked, review.reviewed, checked.request == request else { return }
                    try await peer.acceptPR(checked)
                    finish("已复核 GitHub 并验收，请核对同步状态。")
                } else {
                    review.reviewed = false
                    let latest = try await peer.checkPR(request)
                    review.replace(with:latest,source:source)
                }
            } catch let change as GitHubPR.CIChanged {
                guard !Task.isCancelled, !stale else { reset(); return }
                review.replace(with:change.latest,source:source)
                error = change.localizedDescription
            } catch {
                reset()
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func acceptManually() {
        guard manual, manualMatch, review.reviewed, !stale, operation == nil else { return }
        do {
            try peer.confirmLifecycle(.accept,job:job,binding:binding)
            finish("已按本人独立核对结果验收，请核对同步状态。")
        } catch { self.error = error.localizedDescription }
    }

    // The sheet owns the delay. Leaving it, changing scope, or starting any
    // read cancels that delay. A follow-up read can never request acceptance.
    private var followControl: some View {
        let seconds = GitHubPR.Review.refreshSeconds
        let limit = GitHubPR.Review.refreshLimit
        let following = review.remaining > 0
        let next = stale || operation != nil ? 0 : review.remaining
        let title = following ? "停止定时核对（剩 \(review.remaining) 次）" : "每 \(seconds) 秒核对（最多 \(limit) 次）"
        return Button(title) { review.follow(!following) }
            .controlSize(.small)
            .help("仅在此窗口只读核对。不会启动工作流或自动验收。")
            .task(id:next) {
                guard next > 0 else { return }
                do { try await Task.sleep(for:.seconds(seconds)) } catch { return }
                guard !Task.isCancelled, review.remaining == next, review.canFollow else { return }
                verify(.scheduled)
            }
    }

    private func codeupDetails(_ mr: CodeupReview) -> some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Text(verbatim:"Codeup MR · \(mr.localID)").font(.headline)
                Text(mr.fixes == 0 ? "首次交付" : "已修复 \(mr.fixes) 次").foregroundStyle(.secondary)
                Spacer()
                Button(copiedArguments ? "已复制 · 再次复制" : "复制核对参数",action:copyCodeupArguments)
                    .disabled(stale)
                    .help("复制 verify_mr.py 的 --task、--upstream、--url 和 --sha 参数。含仓库、链接和单号，请勿公开。")
            }
            Grid(alignment:.leading,horizontalSpacing:12,verticalSpacing:5) {
                GridRow {
                    Text("目标仓库")
                    Text(verbatim:mr.upstream).fixedSize(horizontal:false,vertical:true)
                }
                GridRow {
                    Text("任务编号")
                    Text(verbatim:mr.task.uuidString)
                }
                GridRow {
                    Text("当前源提交")
                    Text(verbatim:mr.sha)
                }
            }.font(.callout.monospaced())
            Text(verbatim:mr.url).font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).help(mr.url)
        }
    }

    private var details: some View {
        VStack(alignment:.leading,spacing:6) {
            if let mr = CodeupReview(job) {
                codeupDetails(mr)
            } else {
                Text(verbatim:job.prURL ?? "").fontWeight(.medium)
                Text(verbatim:"交付  " + (job.headSHA ?? "")).font(.callout.monospaced())
            }
            Text(verbatim:"回报测试　" + (job.tests ?? "")).lineLimit(2)
            DisclosureGroup("查看完整需求、测试与评审记录") {
                ScrollView {
                    VStack(alignment:.leading,spacing:6) {
                        Text(verbatim:job.text)
                        Text(verbatim:"回报测试　" + (job.tests ?? ""))
                        PRReviewHistory(job:job)
                    }.frame(maxWidth:.infinity,alignment:.leading).fixedSize(horizontal:false,vertical:true)
                }.frame(height:142)
            }
        }.padding(12).background(.background,in:RoundedRectangle(cornerRadius:8))
    }

    @ViewBuilder private var verification: some View {
        if manual {
            Text(job.isCodeup
                 ? "请在 Codeup 核对 MR 状态、任务编号、作者、仓库、分支、最新源提交与 CI。复制的参数仅供 verify_mr.py 只读复核。应用不访问 Codeup。"
                 : "应用不会访问 GitHub。请独立确认 PR 开放且非草稿，核对任务编号、仓库、作者、来源 fork 与目标分支。")
                .fixedSize(horizontal:false,vertical:true)
            TextField(job.isCodeup ? "从 Codeup 复制最新源提交的 40 位 SHA" : "粘贴刚从 GitHub 核对的完整 head SHA",text:$manualSHA)
                .onChange(of:manualSHA) { reset() }
            if !manualSHA.isEmpty && !manualMatch {
                Text("提交与原单不符，请重新核对。").foregroundStyle(.orange)
            }
        } else {
            Text("填写事先约定的来源。通过本机 gh 只读查询 PR 和当前提交的 CI，验收时再次核对。")
                .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            HStack(alignment:.top,spacing:10) {
                VStack(alignment:.leading) {
                    Text("来源 fork").fontWeight(.medium)
                    TextField("owner/repo",text:$fork)
                }
                VStack(alignment:.leading) {
                    Text("PR 作者").fontWeight(.medium)
                    TextField("GitHub 账号",text:$author)
                }.frame(width:145)
                VStack(alignment:.leading) {
                    Text("目标分支").fontWeight(.medium)
                    TextField("分支名",text:$base)
                }.frame(width:125)
            }.onChange(of:[fork,author,base]) { reset() }
            if let checked {
                VStack(alignment:.leading,spacing:6) {
                    HStack {
                        Text("元数据匹配 · 基准 \(checked.baseSHA.prefix(12))").font(.callout)
                        Spacer()
                        if review.canFollow { followControl }
                        Button("重新核对") { verify(.manual) }.controlSize(.small)
                    }
                    GitHubCISummary(ci:checked.ci,history:review.history)
                }.padding(10).background(.background,in:RoundedRectangle(cornerRadius:8))
            } else if operation == nil {
                if !fork.isEmpty && !author.isEmpty && request == nil {
                    Text("请核对来源 fork、作者和目标分支格式。").foregroundStyle(.orange)
                }
            }
        }
    }

    var body: some View {
        let working = operation != nil
        let ready = manual ? manualMatch : checked?.ci.state.allowsReview == true
        return VStack(alignment:.leading,spacing:12) {
            Text("验收 \(job.deliveryName)").font(.title2.bold())
            Text(verbatim:topic.projectId + " / " + topic.conversationId + (job.isCodeup ? "" : " · " + job.id.uuidString))
                .font(.caption).foregroundStyle(.secondary)
            details
            VStack(alignment:.leading,spacing:10) {
                if !job.isCodeup {
                    Picker("核对方式",selection:$manualGitHub) {
                        Text("GitHub 在线核对").tag(false)
                        Text("本人独立核对").tag(true)
                    }.pickerStyle(.segmented).labelsHidden().onChange(of:manual) { reset(); manualSHA = "" }
                }
                verification
                Toggle(acknowledgement,isOn:$review.reviewed)
                    .disabled(!ready)
            }.disabled(stale || working)
            if stale {
                Text("连接、主题或原单已变化。请返回重新核对。").foregroundStyle(.orange)
            } else if !error.isEmpty {
                Text(verbatim:error).foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true)
            }
            Divider()
            HStack {
                if working {
                    ProgressView().controlSize(.small)
                    Text(checked == nil ? "正在读取 PR 与 CI…" : "正在复核提交和 CI…")
                } else {
                    Text("验收不可撤销，不会合并 \(job.deliveryName)。").foregroundStyle(.secondary)
                }
                Spacer()
                Button("返回") { operation?.cancel(); finish("") }.keyboardShortcut(.cancelAction)
                if !manual && checked == nil {
                    Button("核对 GitHub") { verify(.manual) }
                        .buttonStyle(.borderedProminent).disabled(working || stale || request == nil)
                } else {
                    Button(manual ? "确认人工验收" : "复核并验收") {
                        if manual { acceptManually() } else { verify(.confirmation) }
                    }.buttonStyle(.borderedProminent).disabled(working || stale || !ready || !review.reviewed)
                }
            }
        }.onAppear { peer.openPRWindow(windowID,job:job,binding:binding) }
            .onChange(of:stale) { _,invalid in
                guard invalid else { return }
                operation?.cancel()
                reset()
                copiedArguments = false
                manualSHA = ""
            }
            .onDisappear {
                peer.closePRWindow(windowID)
                operation?.cancel()
                reset()
            }
            .textFieldStyle(.roundedBorder).textSelection(.enabled).padding(20).frame(width:580)
    }
}
