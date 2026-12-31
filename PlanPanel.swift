import SwiftUI
import UniformTypeIdentifiers

@MainActor struct PlanPanel: View {
    let members: [Peer]
    @Environment(\.dismiss) private var dismiss
    @State private var store: HistoryStore?
    @State private var planList = DevPlan.List()
    @State private var progress = DevPlan.Progress(children:[],conflicts:[])
    @State private var targets = [DevPlan.Target]()
    @State private var creating = false
    @State private var exporting = false
    @State private var confirmArchive = false
    @State private var handoff: Handoff?
    @State private var opened: OpenJob?
    @State private var query = ""
    @State private var filter = Filter.all
    @State private var expanded = Set<UUID>()
    @State private var problem = ""
    @State private var notice = ""

    private var selected: DevPlan? { planList.selected }

    private enum Filter { case all, attention, handoffs, pending, exceptions, review, revision }
    private struct OpenJob: Identifiable {
        let id: UUID
        let target: DevPlan.Target
        let peer: Peer
    }

    private struct Handoff: Identifiable {
        let id = UUID()
        let plan: DevPlan
        let source: DevPlan.Child
        let target: DevPlan.Target
        let peer: Peer
    }

    private func loadPlans(select plan: DevPlan? = nil) {
        do {
            guard let primary = members.first else { return }
            let db = try store ?? primary.historyStore()
            store = db
            try planList.reload(from:db,select:plan?.id)
            problem = ""
            refreshChildren()
        } catch {
            progress = .init(children:[],conflicts:[])
            confirmArchive = false
            handoff = nil
            opened = nil
            problem = error.localizedDescription
        }
    }

    private func refreshChildren() {
        do {
            guard let store, let selected else { return }
            let current = try store.children(of:selected)
            targets = members.compactMap(\.planTarget)
            if let opened, opened.peer.planTarget != opened.target { self.opened = nil }
            let conflicts = Set<UUID>(current.compactMap { child in
                guard let peer = members.first(where:{ child.matches($0.planTarget) }),
                      peer.syncConflicts.contains(child.id) else { return nil }
                return child.id
            })
            progress = .init(children:current,conflicts:conflicts)
            problem = ""
        } catch {
            progress = .init(children:[],conflicts:[])
            handoff = nil
            problem = error.localizedDescription
        }
    }

    private func toggleArchive(_ plan: DevPlan) {
        do {
            guard let store, progress.conflicts.isEmpty else { throw Problem("请先核对同步冲突") }
            let updated = try store.setArchived(!plan.archived,plan:plan)
            loadPlans(select:updated)
            notice = updated.archived ? "已归档，仍可从父任务菜单查看或恢复。" : "已恢复，可以继续分派。"
        } catch {
            loadPlans()
            notice = error.localizedDescription
        }
    }

    @ViewBuilder private func planMenu(_ current: DevPlan) -> some View {
        Menu {
            ForEach([false,true],id:\.self) { archived in
                let group = planList.plans.filter { $0.archived == archived }
                if !group.isEmpty {
                    Section(archived ? "已归档" : "进行中") {
                        ForEach(group) { plan in
                            Button("\(plan.title) · \(plan.topic.projectId) / \(plan.topic.conversationId) · \(plan.id.uuidString.prefix(8))") {
                                notice = ""
                                loadPlans(select:plan)
                            }
                        }
                    }
                }
            }
        } label: { Text(verbatim:current.title).lineLimit(1) }.frame(maxWidth:265)
        Text(verbatim:"\(current.topic.projectId) / \(current.topic.conversationId)")
            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
        Spacer()
        Text(current.id.uuidString.prefix(8)).font(.caption.monospaced()).foregroundStyle(.secondary)
        if problem.isEmpty {
            let groups = progress.blockersByMember(archived:current.archived)
            let count = groups.reduce(0) { $0 + $1.items.count }
            if !groups.isEmpty {
                Menu(current.archived ? "恢复前核对（\(count)）" : "归档前核对（\(count)）") {
                    ForEach(groups) { group in
                        Section("成员 \(group.id) · \(group.items.count) 单") {
                            ForEach(group.items) { item in
                                Button(item.label) {
                                    filter = .all
                                    query = item.id.uuidString
                                    expanded = Set(progress.chains.filter { $0.matchesHistory(query) }.map(\.id))
                                }
                            }
                        }
                    }
                }.fixedSize()
            }
        }
        Button(current.archived ? "恢复归档…" : "归档…") { confirmArchive = true }
            .disabled(!problem.isEmpty || (current.archived ? !progress.conflicts.isEmpty : !progress.archiveBlockers.isEmpty))
            .confirmationDialog(current.archived ? "恢复父任务并允许继续分派？" : "归档父任务并停止新分派？",
                                isPresented:$confirmArchive,titleVisibility:.visible) {
                Button(current.archived ? "恢复" : "归档") { toggleArchive(current) }
                Button("取消",role:.cancel) {}
            } message: {
                Text("仅影响本机分工表。归档前需关闭所有开发单，并收到回执。历史和验收记录会保留。")
            }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            HStack {
                Label("任务分工",systemImage:"person.3").font(.title2.bold())
                Spacer()
                Button("批量导出清单…") { exporting = true }
                Button("新建父任务") { creating = true }.disabled(store == nil)
                Button("返回") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let selected {
                HStack { planMenu(selected) }
            } else if problem.isEmpty {
                Text("新建本机父任务，再为每位成员分别写一张开发单。").foregroundStyle(.secondary)
            }
            VStack(spacing:9) {
                ForEach(members,id:\.member) { peer in
                    PlanMemberRow(peer:peer,plan:problem.isEmpty ? selected : nil,children:progress.children) { result in
                        if let result { notice = result }
                        loadPlans()
                    }
                }
            }.padding(12).background(.quaternary.opacity(0.55),in:RoundedRectangle(cornerRadius:12))
            Text(selected?.archived == true ? "已归档 · 恢复后可继续分派和交接。各成员的开发单仍可独立查看。" :
                 "成员 1 是主连接，只有主连接接入本机 MCP 和自动接单。返回后仍保持连接。")
                .font(.callout).foregroundStyle(.secondary)
            if !problem.isEmpty {
                HStack {
                    Text(problem).foregroundStyle(.orange)
                    Button("重新读取") { loadPlans() }
                }
            } else if selected != nil {
                summary(progress)
            } else { Spacer() }
            if !notice.isEmpty { Text(notice).lineLimit(2).textSelection(.enabled) }
            Text("父任务和分工表仅保存在本机。成员仅收到各自的开发单，须分别批准和验收。")
                .foregroundStyle(.secondary)
        }
        .padding(22).frame(width:740,height:650)
        .onAppear { loadPlans() }
        .onChange(of:selected) { _,_ in
            query = ""
            filter = .all
            expanded.removeAll()
        }
        .sheet(item:$opened) { item in
            DevelopmentPanel(peer:item.peer,topic:item.target.topic,initialTask:item.id)
        }
        .sheet(isPresented:$exporting) { BatchExportPanel(members:members) }
        .sheet(isPresented:$creating) {
            NewPlanPanel(topic:members.compactMap { $0.planTarget?.topic }.first) { plan in
                guard let store else { throw Problem("无法读取本机历史") }
                try store.createPlan(plan)
                notice = ""
                loadPlans(select:plan)
            }
        }
        .sheet(item:$handoff) { item in
            AssignmentPanel(peer:item.peer,plan:item.plan,target:item.target,source:item.source,
                            sourceConflict:!progress.canHandOff(item.source)) { result in
                notice = result
                loadPlans()
            }
        }
    }

    @ViewBuilder private func handoffMenu(_ child: DevPlan.Child) -> some View {
        if let selected, !selected.archived, progress.canHandOff(child) {
            let options = targets.filter { target in
                target.topic == selected.topic && target.member != child.member && target.scope != child.scope
                    && !progress.children.contains { $0.member == target.member && !$0.matches(target) }
            }
            Menu("交接…") {
                ForEach(options,id:\.member) { target in
                    Button(target.label) {
                        guard let peer = members.first(where:{ $0.planTarget == target }) else {
                            notice = "连接已变化，请重新选择成员。"
                            return
                        }
                        handoff = Handoff(plan:selected,source:child,target:target,peer:peer)
                    }
                }
            }.fixedSize().disabled(options.isEmpty)
                .help("交接给同一主题下的其他可信成员，按新单重新批准。")
        }
    }

    private func reminder(_ child: DevPlan.Child, _ progress: DevPlan.Progress) -> DevPlan.Reminder? {
        progress.reminder(for:child,connected:targets.contains { child.matches($0) },archived:selected?.archived == true)
    }

    @ViewBuilder private func record(_ child: DevPlan.Child, _ progress: DevPlan.Progress) -> some View {
        let connected = targets.first { child.matches($0) }
        HStack {
            Text(connected?.label ?? "成员 \(child.member)").bold().lineLimit(1)
            Text(child.id.uuidString.prefix(8)).font(.caption.monospaced()).help(child.id.uuidString)
            if connected != nil { Text(verbatim:child.job.repository).lineLimit(1) }
            else { Text("原连接未就绪 · 上次记录").foregroundStyle(.secondary).lineLimit(1) }
            Spacer()
            if child.successor != nil { Text(child.job.stateLabel).foregroundStyle(.secondary) }
            else if child.job.closed == true { Text("已关闭").foregroundStyle(.secondary) }
            let stage = progress.stage(child)
            if stage == .conflict && progress.isPending(child) {
                Text("同步冲突 · 待同步").bold()
            } else {
                Text(stage == .delivery && child.previous != nil ? "交接待送达" : stage.rawValue).bold()
            }
            if let connected {
                Button("查看单据") {
                    guard let peer = members.first(where:{ $0.planTarget == connected }),
                          peer.jobs.contains(where:{ $0.id == child.id }) else {
                        notice = "原连接或开发单已变化，请重新核对。"
                        loadPlans()
                        return
                    }
                    opened = OpenJob(id:child.id,target:connected,peer:peer)
                }.controlSize(.small)
            }
            handoffMenu(child)
        }
        if connected != nil {
            Text(verbatim:child.job.text).lineLimit(2)
            if child.job.state == .claimed, let last = child.job.progress {
                Text(verbatim:"最近进度 · " + last.message).foregroundStyle(.secondary).lineLimit(2)
            }
        }
    }

    @ViewBuilder private func summary(_ progress: DevPlan.Progress) -> some View {
        let attention = progress.chains.filter { reminder($0.current,progress) != nil }
        let transfers = progress.chains.filter { !$0.history.isEmpty }
        let reviews = progress.reviewChains
        let revisions = progress.revisionChains
        let pending = progress.pendingChains
        let exceptions = progress.exceptionChains
        let rows = switch filter {
        case .all: progress.chains
        case .attention: attention
        case .handoffs: transfers
        case .pending: pending
        case .exceptions: exceptions
        case .review: reviews
        case .revision: revisions
        }
        let visible = rows.filter { $0.matches(query) }
        HStack {
            Text("已验收 \(progress.accepted) / \(progress.total)").font(.headline)
            ProgressView(value:Double(progress.accepted),total:Double(max(1,progress.total))).tint(.teal)
            Text("待验收 \(reviews.count)　待同步 \(pending.count)　异常 \(exceptions.count)").monospacedDigit()
        }
        if !progress.children.isEmpty {
            Picker("范围",selection:$filter) {
                Text("全部 \(progress.total)").tag(Filter.all)
                Text("待处理 \(attention.count)").tag(Filter.attention)
                Text("待验收 \(reviews.count)").tag(Filter.review)
                Text("待回应评审 \(revisions.count)").tag(Filter.revision)
                Text("有交接 \(transfers.count)").tag(Filter.handoffs)
                Text("待同步 \(pending.count)").tag(Filter.pending)
                Text("异常 \(exceptions.count)").tag(Filter.exceptions)
            }.labelsHidden().pickerStyle(.segmented)
            HStack {
                TextField("原单或接续单号前缀",text:$query).textFieldStyle(.roundedBorder)
                    .onChange(of:query) { _,text in
                        let prefix = text.trimmingCharacters(in:.whitespacesAndNewlines).uppercased()
                        expanded = Set(transfers.filter { $0.matchesHistory(prefix) }.map(\.id))
                    }
                if !query.isEmpty { Button("清除") { query = "" } }
            }
        }
        ScrollView {
            LazyVStack(alignment:.leading,spacing:10) {
                if progress.children.isEmpty {
                    Text(selected?.archived == true ? "归档时没有子任务。" : "选择已绑定同一可信主题的成员，点「分派」添加子任务。")
                        .foregroundStyle(.secondary).padding(.vertical,20)
                } else if visible.isEmpty {
                    Text(query.isEmpty && filter == .attention ? "当前没有待处理事项。" : "没有符合条件的子任务。")
                        .foregroundStyle(.secondary).padding(.vertical,20)
                }
                ForEach(visible) { chain in
                    VStack(alignment:.leading,spacing:5) {
                        record(chain.current,progress)
                        if let action = reminder(chain.current,progress) {
                            Label(action.hint,systemImage:"bell").font(.callout).foregroundStyle(Color.accentColor)
                        }
                        if !chain.history.isEmpty {
                            DisclosureGroup("交接历史 · \(chain.history.count) 次 · 从原单到当前单",
                                            isExpanded:Binding(get:{ expanded.contains(chain.id) },set:{ open in
                                if open { expanded.insert(chain.id) } else { expanded.remove(chain.id) }
                            })) {
                                ForEach(chain.history) { prior in
                                    VStack(alignment:.leading,spacing:4) {
                                        record(prior,progress)
                                        if let next = prior.successor {
                                            Text("转交至 \(next.uuidString.prefix(8))").font(.caption).foregroundStyle(.secondary)
                                        }
                                    }.padding(.vertical,4).frame(maxWidth:.infinity,alignment:.leading)
                                }
                            }.font(.callout)
                        }
                    }.textSelection(.enabled)
                    Divider()
                }
            }.frame(maxWidth:.infinity,alignment:.leading)
        }
    }
}

private struct RevealReplies: View {
    let title: String
    let files: [URL]

    var body: some View {
        if !files.isEmpty {
            Button(title) {
                let scoped = files.filter { $0.startAccessingSecurityScopedResource() }
                defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
                NSWorkspace.shared.activateFileViewerSelecting(files)
            }.controlSize(.small)
        }
    }
}

private struct BatchExportPanel: View {
    let members: [Peer]
    @Environment(\.dismiss) private var dismiss
    @State private var selection = [Int:InboxSelection]()
    @State private var results = [InboxSelection.Result]()
    @State private var choosing = false
    @State private var choosingReplies = false
    @State private var comparing = false
    @State private var report: InboxReplyComparison?
    @State private var issue = ""

    private func invalidateReport() {
        report = nil
        issue = "连接或开发单已变化，请重新核实并导出本批"
    }

    private func compareReplies(_ files: [URL]) {
        guard selection.values.allSatisfy(\.isCurrent) else { invalidateReport(); return }
        let originals = results.map(\.original)
        comparing = true
        Task { @MainActor in
            defer { comparing = false }
            do {
                let comparison = try await Task.detached(priority:.userInitiated) {
                    try InboxReplyComparison(originals:originals,replies:files)
                }.value
                guard selection.values.allSatisfy(\.isCurrent) else { invalidateReport(); return }
                report = comparison
            } catch let problem as Problem { issue = problem.localizedDescription }
            catch { issue = "无法核对清单，请检查原始文件" }
        }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            Text(results.isEmpty ? "批量导出 A 端清单" : "核对本批成员清单").font(.title2.bold())
            if results.isEmpty {
                Text("选择 2–4 条可信连接。每组导出当前主题的全部开发单，含其他父任务、已关闭和筛选隐藏的单。")
                    .fixedSize(horizontal:false,vertical:true)
                VStack(alignment:.leading,spacing:10) {
                    ForEach(members,id:\.member) { peer in
                        BatchSelectionRow(peer:peer,selected:selection[peer.member]) { enabled in
                            selection[peer.member] = enabled ? InboxSelection(peer) : nil
                            issue = ""
                        }
                    }
                }.padding(12).background(.quaternary.opacity(0.55),in:RoundedRectangle(cornerRadius:12))
                    .disabled(choosing)
                Text("每组生成独立轮次。清单包含状态、回执和交付核对值，未签名或加密。请选择本人控制的非同步本机文件夹。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                if !issue.isEmpty { Text(issue).foregroundStyle(.orange) }
            } else {
                if comparing {
                    ProgressView("正在核对本批原件和回传清单…").controlSize(.small)
                } else if !issue.isEmpty {
                    Label(issue,systemImage:"exclamationmark.triangle").foregroundStyle(.orange)
                } else if let report {
                    Label(report.summary,systemImage:report.matched ? "checkmark.circle" : "exclamationmark.triangle")
                        .font(.headline).foregroundStyle(report.matched ? Color.green : .orange)
                    RevealReplies(title:"在访达中显示非本批清单",files:report.foreignFiles)
                } else {
                    Label("已保存 \(results.count) 份 A 端清单",systemImage:"checkmark.circle").font(.headline)
                }
                Text("请私下把轮次交给对应成员。每次选齐已收到的 B 端清单，顺序不限。保留本批 A 端原件，勿移动或修改。")
                    .fixedSize(horizontal:false,vertical:true)
                ScrollView {
                    VStack(alignment:.leading,spacing:12) {
                        ForEach(results,id:\.target.member) { item in
                            if let source = selection[item.target.member] {
                                BatchResultRow(peer:source.peer,source:source,item:item,
                                               entry:report?.entries[item.target.member],invalidate:invalidateReport)
                            }
                        }
                    }.frame(maxWidth:.infinity,alignment:.leading)
                }.frame(height:300)
                Text("清单未签名，结果仅反映导出时的记录。请另行确认身份、提交和 CI。轮次和单号对照表仅在本窗口显示，请勿分享截图。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            HStack {
                if results.isEmpty {
                    Text("已选 \(selection.count) 组").foregroundStyle(.secondary)
                } else {
                    Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting(results.map { $0.output.file }) }
                }
                Spacer()
                Button("返回") { dismiss() }.keyboardShortcut(.cancelAction)
                    .disabled(comparing || choosingReplies)
                if results.isEmpty {
                    Button("选择文件夹…") {
                        issue = ""
                        choosing = true
                    }.buttonStyle(.borderedProminent).disabled(!(2...4).contains(selection.count) || choosing)
                } else {
                    Button("核对 B 端清单…") {
                        issue = ""
                        report = nil
                        choosingReplies = true
                    }.buttonStyle(.borderedProminent).disabled(comparing || choosingReplies)
                        .fileImporter(isPresented:$choosingReplies,allowedContentTypes:[.json],allowsMultipleSelection:true) { response in
                            guard case .success(let files) = response else {
                                issue = "无法打开 B 端清单，请重新选择"
                                return
                            }
                            compareReplies(files)
                        }
                }
            }
        }.padding(22).frame(width:560)
        .fileImporter(isPresented:$choosing,allowedContentTypes:[.folder]) { response in
            guard case .success(let folder) = response else {
                issue = "无法打开文件夹，请重新选择"
                return
            }
            let access = folder.startAccessingSecurityScopedResource()
            defer { if access { folder.stopAccessingSecurityScopedResource() } }
            do { results = try InboxSelection.export(Array(selection.values),in:folder) }
            catch let error as Problem { issue = error.localizedDescription }
            catch { issue = "导出失败，请重新核对成员和文件夹" }
        }
    }
}

private struct BatchSelectionRow: View {
    @ObservedObject var peer: Peer
    let selected: InboxSelection?
    let change: (Bool) -> Void

    var body: some View {
        let target = selected?.target ?? peer.planTarget
        Toggle(isOn:Binding(get:{ selected != nil },set:change)) {
            VStack(alignment:.leading,spacing:3) {
                HStack {
                    Text(verbatim:target?.label ?? "成员 \(peer.member)").bold()
                    Spacer()
                    if let selected, !selected.isCurrent {
                        Text("已变化，请取消勾选后重选").foregroundStyle(.orange)
                    } else if target != nil {
                        Text("\(peer.jobs.count) 单").monospacedDigit()
                    }
                }
                if let target {
                    Text(verbatim:"\(target.topic.projectId) / \(target.topic.conversationId)")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("请先连接可信设备并绑定主题").font(.callout).foregroundStyle(.secondary)
                }
            }
        }.toggleStyle(.checkbox).disabled(selected == nil && (target == nil || peer.jobs.isEmpty))
    }
}

private struct BatchResultRow: View {
    @ObservedObject var peer: Peer
    let source: InboxSelection
    let item: InboxSelection.Result
    let entry: InboxReplyComparison.Entry?
    let invalidate: () -> Void
    var body: some View {
        let output = item.output
        VStack(alignment:.leading,spacing:5) {
            Text(verbatim:"\(item.target.label) · \(output.mapping.count) 单").font(.headline)
            Text(verbatim:"\(item.target.topic.projectId) / \(item.target.topic.conversationId)")
            Text(verbatim:output.file.lastPathComponent).font(.callout.monospaced()).foregroundStyle(.secondary)
            if peer.planTarget == item.target && source.isCurrent {
                if let entry {
                    Label(entry.message,systemImage:entry.matched ? "checkmark.circle" : "exclamationmark.triangle")
                        .foregroundStyle(entry.matched ? Color.green : .orange)
                        .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                    RevealReplies(title:"在访达中显示待核对的 B 端清单",files:entry.filesToInspect)
                }
                HStack {
                    Text(verbatim:output.round.uuidString).font(.callout.monospaced()).textSelection(.enabled)
                    Spacer()
                    Button("复制轮次") {
                        guard source.isCurrent else { return }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(output.round.uuidString,forType:.string)
                    }
                }
                DisclosureGroup("核对码与本机单号前缀") {
                    Text(verbatim:output.mapping.joined(separator:"\n")).font(.callout.monospaced()).textSelection(.enabled)
                }
            } else {
                Text("连接或开发单已变化，请重新导出。").foregroundStyle(.orange)
            }
        }.padding(10).background(.quaternary.opacity(0.55),in:RoundedRectangle(cornerRadius:10))
            .onChange(of:source.isCurrent) { _,current in if !current { invalidate() } }
    }
}

private struct PlanMemberRow: View {
    @ObservedObject var peer: Peer
    let plan: DevPlan?
    let children: [DevPlan.Child]
    let report: (String?) -> Void
    @State private var settings = false
    @State private var inbox = false
    @State private var draft: Draft?
    @State private var editing: DevPlan.Target?
    @State private var name = ""
    @State private var problem = ""

    struct Draft: Identifiable {
        let id = UUID()
        let plan: DevPlan
        let target: DevPlan.Target
    }

    private var status: String {
        guard peer.online else { return peer.status }
        guard peer.trustedMode else { return "邀请连接 · 请核对设备" }
        if peer.waitingForTopic { return "本机已加载，等待对方绑定" }
        guard let target = peer.planTarget else { return "请双方绑定同一可信主题" }
        if let plan, target.topic != plan.topic { return "与父任务主题不同" }
        if replaced { return "可信设备已更换" }
        return target.topic.projectId + " / " + target.topic.conversationId
    }

    private var replaced: Bool {
        children.contains { $0.member == peer.member && !$0.matches(peer.planTarget) }
    }

    var body: some View {
        HStack {
            Circle().fill(peer.planTarget != nil ? Color.green : Color.secondary).frame(width:8,height:8)
            Text(peer.planTarget?.label ?? "成员 \(peer.member)").bold().lineLimit(1)
                .frame(maxWidth:145,alignment:.leading)
            Button {
                guard let target = peer.planTarget else { return }
                name = target.alias
                problem = ""
                editing = target
            } label: { Image(systemName:"pencil") }
                .buttonStyle(.borderless).disabled(peer.planTarget == nil)
                .help("为这台可信设备设置本机备注")
                .popover(isPresented:Binding(get:{ editing != nil },set:{ if !$0 { editing = nil } })) {
                    if let target = editing { aliasEditor(target) }
                }
            Text(status).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            Spacer()
            Button(peer.trustCode != nil ? "核对设备" : "连接设置") { settings = true }
            Button("开发单") { inbox = true }.disabled(peer.planTarget == nil)
            Button("分派…") {
                if let plan, let target = peer.planTarget { draft = Draft(plan:plan,target:target) }
            }.disabled(plan?.archived != false || peer.planTarget?.topic != plan?.topic || replaced)
        }
        .sheet(isPresented:$settings) { Dashboard(peer:peer,memberSettings:true) }
        .sheet(isPresented:$inbox) {
            if let topic = peer.topic { DevelopmentPanel(peer:peer,topic:topic) }
        }
        .onChange(of:peer.lifecycleBinding) { _,_ in inbox = false }
        .onChange(of:peer.planTarget) { _,_ in report(nil) }
        .onChange(of:peer.jobs) { _,_ in report(nil) }
        .onChange(of:peer.pendingSync) { _,_ in report(nil) }
        .onChange(of:peer.syncConflicts) { _,_ in report(nil) }
        .onChange(of:plan) { _, current in if current == nil { draft = nil } }
        .sheet(item:$draft) { item in
            AssignmentPanel(peer:peer,plan:item.plan,target:item.target) { report($0) }
        }
    }

    private func aliasEditor(_ target: DevPlan.Target) -> some View {
        VStack(alignment:.leading,spacing:10) {
            Text("成员 \(target.member) · 本机备注").font(.headline)
            TextField("例如前端同事，留空清除",text:$name).textFieldStyle(.roundedBorder)
            Text("只保存在本机，跟随当前可信设备。").foregroundStyle(.secondary)
            if !problem.isEmpty { Text(problem).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("取消") { editing = nil }
                Button("保存") {
                    do {
                        try peer.renameMember(name,target:target)
                        editing = nil
                    } catch { problem = error.localizedDescription }
                }.buttonStyle(.borderedProminent)
            }
        }.padding(16).frame(width:295)
    }
}

private struct NewPlanPanel: View {
    let topic: Topic?
    let save: (DevPlan) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var project = ""
    @State private var conversation = ""
    @State private var problem = ""

    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            Text("新建本机父任务").font(.title2.bold())
            TextField("父任务名称，仅本机可见",text:$title)
            HStack {
                TextField("项目 ID",text:$project)
                TextField("主题 ID",text:$conversation)
            }
            Text("成员需分别绑定相同的项目和主题。创建时不会发送邀请或开发单。").foregroundStyle(.secondary)
            if !problem.isEmpty { Text(problem).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("创建") {
                    do {
                        try save(DevPlan(title:title,topic:Topic(project,conversation)))
                        dismiss()
                    } catch { problem = error.localizedDescription }
                }.buttonStyle(.borderedProminent)
            }
        }.textFieldStyle(.roundedBorder).padding(22).frame(width:490)
        .onAppear { project = topic?.projectId ?? ""; conversation = topic?.conversationId ?? "" }
    }
}

struct AssignmentPanel: View {
    @ObservedObject var peer: Peer
    let plan: DevPlan
    let target: DevPlan.Target
    var source: DevPlan.Child? = nil
    var sourceConflict = false
    let report: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var repository = ""
    @State private var request = ""
    @State private var problem = ""
    @State private var confirmed = false

    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            Text((source == nil ? "分派给" : "交接给") + target.label).font(.title2.bold())
            Text(verbatim:"\(plan.title) · \(target.topic.projectId) / \(target.topic.conversationId)")
            if let source {
                Text("原单 · 成员 \(source.member) · \(source.id.uuidString.prefix(8)) · \(source.job.stateLabel)")
                    .textSelection(.enabled)
                Text("请重新填写可分享的内容。原单和历史仍留在原连接，新成员需重新批准。新单接替原单的进度份额。")
                    .fixedSize(horizontal:false,vertical:true)
            }
            TextField("GitHub owner/repo 或 codeup:组织/仓库",text:$repository)
            TextField("仅填写该成员可见的开发目标、限制和验收要求",text:$request,axis:.vertical).lineLimit(4...9)
            Text("只发送仓库和本张开发单。未确认送达时，在该成员的「开发单」里刷新或按原 ID 重试。")
                .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            if peer.planTarget != target { Text("连接已变化，请返回并重新选择成员。").foregroundStyle(.orange) }
            if sourceConflict { Text("请先核对原单及交接历史的同步状态。").foregroundStyle(.orange) }
            if source != nil {
                Toggle("已核对接收成员与新单内容，确认交接",isOn:$confirmed)
                    .onChange(of:repository) { _,_ in confirmed = false }
                    .onChange(of:request) { _,_ in confirmed = false }
            }
            if !problem.isEmpty { Text(problem).foregroundStyle(.orange) }
            HStack {
                Text("\(request.utf8.count) / 6000 字节").foregroundStyle(.secondary)
                Spacer()
                Button("返回") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(source == nil ? "发送给成员 \(target.member)" : "确认交接并发送") {
                    do {
                        try peer.assign(to:target,plan:plan,repository:repository,text:request,replacing:source) { ok, result in
                            report(target.label + " · " + (ok ? "已送达" : result))
                        }
                        dismiss()
                    } catch { problem = error.localizedDescription }
                }.buttonStyle(.borderedProminent)
                    .disabled(peer.planTarget != target || repository.isEmpty || request.isEmpty || request.utf8.count > 6000
                              || sourceConflict || (source != nil && !confirmed))
            }
        }.textFieldStyle(.roundedBorder).padding(22).frame(width:500)
    }
}
