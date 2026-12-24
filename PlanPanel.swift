import SwiftUI

@MainActor struct PlanPanel: View {
    let members: [Peer]
    @Environment(\.dismiss) private var dismiss
    @State private var store: HistoryStore?
    @State private var plans = [DevPlan]()
    @State private var selected: DevPlan?
    @State private var children = [DevPlan.Child]()
    @State private var targets = [DevPlan.Target]()
    @State private var conflicts = Set<UUID>()
    @State private var creating = false
    @State private var problem = ""
    @State private var notice = ""

    private func loadPlans(select plan: DevPlan? = nil) {
        do {
            guard let primary = members.first else { return }
            let db = try store ?? primary.historyStore()
            store = db
            plans = try db.plans()
            selected = plan ?? selected ?? plans.first
            problem = ""
            refresh()
        } catch { problem = error.localizedDescription }
    }

    private func refresh() {
        do {
            guard let store, let selected else { return }
            let current = try store.children(of:selected)
            children = current
            targets = members.compactMap(\.planTarget)
            conflicts = Set(current.compactMap { child in
                guard let peer = members.first(where:{ child.matches($0.planTarget) }),
                      peer.syncConflicts.contains(child.id) else { return nil }
                return child.id
            })
            problem = ""
        } catch { children = []; problem = error.localizedDescription }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            HStack {
                Label("任务分工",systemImage:"person.3").font(.title2.bold())
                Spacer()
                Button("新建父任务") { creating = true }.disabled(store == nil)
                Button("返回") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let selected {
                HStack {
                    Menu {
                        ForEach(plans) { plan in
                            Button("\(plan.title) · \(plan.topic.projectId) / \(plan.topic.conversationId) · \(plan.id.uuidString.prefix(8))") {
                                self.selected = plan
                                notice = ""
                                refresh()
                            }
                        }
                    } label: { Text(verbatim:selected.title).lineLimit(1) }.frame(maxWidth:310)
                    Text(verbatim:"\(selected.topic.projectId) / \(selected.topic.conversationId)")
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    Spacer()
                    Text(selected.id.uuidString.prefix(8)).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            } else if problem.isEmpty {
                Text("新建本机父任务，再为每位成员分别写一张开发单。").foregroundStyle(.secondary)
            }
            VStack(spacing:9) {
                ForEach(members,id:\.member) { peer in
                    PlanMemberRow(peer:peer,plan:problem.isEmpty ? selected : nil,children:children) { result in
                        if let result { notice = result }
                        refresh()
                    }
                }
            }.padding(12).background(.quaternary.opacity(0.55),in:RoundedRectangle(cornerRadius:12))
            Text("成员 1 是主连接，只有主连接接入本机 MCP 和自动接单。退出分工窗口后仍保持各连接。")
                .font(.callout).foregroundStyle(.secondary)
            if !problem.isEmpty {
                HStack {
                    Text(problem).foregroundStyle(.orange)
                    Button("重新读取") { loadPlans() }
                }
            } else if selected != nil {
                summary(.init(children:children,conflicts:conflicts))
            } else { Spacer() }
            if !notice.isEmpty { Text(notice).lineLimit(2).textSelection(.enabled) }
            Text("父任务和分工表仅保存在本机。成员仅收到各自的开发单，须分别批准和验收。")
                .foregroundStyle(.secondary)
        }
        .padding(22).frame(width:720,height:610)
        .onAppear { loadPlans() }
        .sheet(isPresented:$creating) {
            NewPlanPanel(topic:members.compactMap { $0.planTarget?.topic }.first) { plan in
                guard let store else { throw Problem("无法读取本机历史") }
                try store.createPlan(plan)
                notice = ""
                loadPlans(select:plan)
            }
        }
    }

    @ViewBuilder private func summary(_ progress: DevPlan.Progress) -> some View {
        HStack {
            Text("已验收 \(progress.accepted) / \(children.count)").font(.headline)
            ProgressView(value:Double(progress.accepted),total:Double(max(1,children.count))).tint(.teal)
            Text("待验收 \(progress.awaitingReview)　异常 \(progress.exceptions)").monospacedDigit()
        }
        ScrollView {
            VStack(alignment:.leading,spacing:10) {
                if children.isEmpty {
                    Text("选择已绑定同一可信主题的成员，点「分派」添加子任务。")
                        .foregroundStyle(.secondary).padding(.vertical,20)
                }
                ForEach(children) { child in
                    let connected = targets.contains { child.matches($0) }
                    VStack(alignment:.leading,spacing:5) {
                        HStack {
                            Text("成员 \(child.member)").bold()
                            Text(child.id.uuidString.prefix(8)).font(.caption.monospaced())
                            if connected { Text(verbatim:child.job.repository).lineLimit(1) }
                            else { Text("原连接未就绪 · 上次记录").foregroundStyle(.secondary) }
                            Spacer()
                            if child.job.closed == true { Text("已关闭").foregroundStyle(.secondary) }
                            Text(progress.stage(child).rawValue).bold()
                        }
                        if connected {
                            Text(verbatim:child.job.text).lineLimit(2)
                            if child.job.state == .claimed, let last = child.job.progress {
                                Text(verbatim:"最近进度 · " + last.message).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                    }.textSelection(.enabled)
                    Divider()
                }
            }.frame(maxWidth:.infinity,alignment:.leading)
        }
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

    struct Draft: Identifiable {
        let id = UUID()
        let plan: DevPlan
        let target: DevPlan.Target
    }

    private var status: String {
        guard peer.online else { return peer.status }
        guard peer.trustedMode else { return "邀请连接 · 请核对设备" }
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
            Text("成员 \(peer.member)").bold()
            Text(status).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            Spacer()
            Button(peer.trustCode != nil ? "核对设备" : "连接设置") { settings = true }
            Button("开发单") { inbox = true }.disabled(peer.planTarget == nil)
            Button("分派…") {
                if let plan, let target = peer.planTarget { draft = Draft(plan:plan,target:target) }
            }.disabled(plan == nil || peer.planTarget?.topic != plan?.topic || replaced)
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
        .sheet(item:$draft) { item in
            AssignmentPanel(peer:peer,plan:item.plan,target:item.target) { report($0) }
        }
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
    let report: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var repository = ""
    @State private var request = ""
    @State private var problem = ""

    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            Text("分派给成员 \(target.member)").font(.title2.bold())
            Text(verbatim:"\(plan.title) · \(target.topic.projectId) / \(target.topic.conversationId)")
            TextField("GitHub 上游，如 owner/repo",text:$repository)
            TextField("仅填写该成员可见的开发目标、限制和验收要求",text:$request,axis:.vertical).lineLimit(4...9)
            Text("只发送仓库和本张开发单。未确认送达时，在该成员的「开发单」里刷新或按原 ID 重试。")
                .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            if peer.planTarget != target { Text("连接已变化，请返回并重新选择成员。").foregroundStyle(.orange) }
            if !problem.isEmpty { Text(problem).foregroundStyle(.orange) }
            HStack {
                Text("\(request.utf8.count) / 6000 字节").foregroundStyle(.secondary)
                Spacer()
                Button("返回") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("发送给成员 \(target.member)") {
                    do {
                        try peer.assign(to:target,plan:plan,repository:repository,text:request) { ok, result in
                            report("成员 \(target.member) · " + (ok ? "已送达" : result))
                        }
                        dismiss()
                    } catch { problem = error.localizedDescription }
                }.buttonStyle(.borderedProminent)
                    .disabled(peer.planTarget != target || repository.isEmpty || request.isEmpty || request.utf8.count > 6000)
            }
        }.textFieldStyle(.roundedBorder).padding(22).frame(width:500)
    }
}
