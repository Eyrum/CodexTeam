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
    var appVersion: String?
    var appBuild: String?
    var trustPublicKey: Data?
    var trustResume: Bool?
    var resumeScope: String?
    var syncBinding: UUID?
    var syncRevision: UUID?
    var syncNeedsReview: Bool?

    static var hello: Packet {
        Packet(id: UUID(), kind: "hello", text: "1",
               capabilities: RuntimeInfo.supported,
               appVersion: AppVersion.version, appBuild: AppVersion.build)
    }

    var event: SharedEvent {
        SharedEvent(id: id.uuidString, kind: kind, text: text, parent: parentTaskId, review: reviewId)
    }
}

struct RuntimeInfo: Encodable, Equatable {
    static let supported = TopicInvites.capabilities + ["developmentV1", "progress_v1", "deviceTrustV1", "trustedRetryV1", "discoveryV1", "topicResumeV1", "legacyImportV1", "devSyncV1", "devLifecycleV1", "devClarificationV1", "devHelpV1", "devPRReviewV1", "codeupMRV1"]
    static let local = RuntimeInfo(hello: .hello)
    let version: String?
    let build: String?
    let capabilities: [String]

    init(hello: Packet) {
        self.init(version:hello.appVersion, build:hello.appBuild, capabilities:hello.capabilities ?? [])
    }

    init(version: String?, build: String?, capabilities: [String] = []) {
        func validated(_ value: String?, _ pattern: String) -> String? {
            guard let value, value.utf8.count <= 32,
                  value.range(of: pattern, options: .regularExpression) != nil else { return nil }
            return value
        }
        self.version = validated(version, #"\A[0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5}(?:-(?:alpha|beta|rc)\.[0-9]{1,4})?\z"#)
        self.build = validated(build, #"\A[1-9][0-9]{0,8}\z"#)
        let offered = Set(capabilities)
        let stages = ["devSyncV1","devLifecycleV1","devClarificationV1","devHelpV1"]
        self.capabilities = Self.supported.filter { name in
            // Delivery and review both depend on lifecycle sync, independently of questions or help.
            let prerequisite = ["devPRReviewV1","codeupMRV1"].contains(name) ? "devLifecycleV1" : name
            if let stage = stages.firstIndex(of:prerequisite) {
                return offered.contains(name) && offered.isSuperset(of:stages[...stage]) &&
                    offered.isSuperset(of:["deviceTrustV1","sharedHistoryV1","developmentV1","progress_v1","topicResumeV1"])
            }
            if name == "discoveryV1" {
                return offered.contains(name) && offered.contains("trustedRetryV1") && offered.contains("deviceTrustV1")
            }
            if name == "trustedRetryV1" { return offered.contains(name) && offered.contains("deviceTrustV1") }
            if name == "topicResumeV1" || name == "legacyImportV1" {
                return offered.contains(name) && offered.contains("sharedHistoryV1") && offered.contains("deviceTrustV1")
            }
            if name == "deviceTrustV1" { return offered.contains(name) }
            guard offered.contains("sharedHistoryV1"), offered.contains(name) else { return false }
            return name != "progress_v1" || offered.contains("developmentV1")
        }
    }

    var label: String {
        guard let version else { return "未知" }
        return "\(version) (\(build ?? "构建未知"))"
    }
}

@MainActor final class Peer: ObservableObject {
    @Published var status = "未连接"
    @Published var online = false
    @Published var history = [String]()
    enum Intake: String, CaseIterable {
        case text = "文本任务"
        case review = "共享评审"
        case development = "新开发单"
    }
    @Published private(set) var intake = Set<Intake>()
    @Published private(set) var intakeVersion = UUID()
    @Published var busy = false
    private let quota: ModelQuota
    private var quotaChanges: AnyCancellable?
    var quotaRestriction: ModelQuota.Restriction? { quota.restriction(for:quotaProject) }
    private var quotaProject: ModelQuota.Project? {
        guard online, trustedMode, let topic else { return nil }
        return ModelQuota.Project(device:deviceID,projectId:topic.projectId)
    }
    var sessionRemaining: Int { quota.remaining }
    var remaining: Int { quota.available(quotaProject) }
    var hasDiscardedIntakeEntries: Bool { quota.hasDiscardedIntakeEntries }
    var intakeHistory: [IntakeHistory.Entry]? {
        guard let project = quotaProject else { return nil }
        return quota.changes(for:project)
    }

    struct ProjectBudget: Equatable {
        let version: UUID
        let usage: ModelQuota.Usage
        let sessionRemaining: Int
    }

    var projectBudget: ProjectBudget? {
        guard let project = quotaProject else { return nil }
        return ProjectBudget(version:intakeVersion,usage:quota.current(project),sessionRemaining:sessionRemaining)
    }

    func setProjectLimit(_ value: Int, for budget: ProjectBudget) throws {
        guard let project = quotaProject, budget.version == intakeVersion,
              budget.usage == quota.current(project), !invites.pending else {
            throw Problem("连接、主题或用量已变化，请重新核对")
        }
        guard value != budget.usage.limit else { return }
        // A debit on another connection changes the shared balance without
        // changing this project's usage. Still allow the owner to lower its cap.
        if value > budget.usage.limit && budget.sessionRemaining != sessionRemaining {
            throw Problem("其他连接已使用接单次数，请核对本次启动剩余次数后重新选择上限")
        }
        try quota.setLimit(value,for:project)
        intakeVersion = UUID()
    }
    @Published var invitation = ""
    @Published var login = "正在检查登录…"
    @Published var checking = false
    @Published var health = "尚未验证模型连接"
    @Published var healthy: Bool?
    @Published private(set) var topic: Topic?
    @Published private(set) var remoteInfo: RuntimeInfo?
    @Published var lastMCPQuery: (check: MCPVersionCheck, time: Date)?
    var supportsHistory: Bool { remoteInfo?.capabilities.contains("sharedHistoryV1") == true }
    @Published private(set) var jobs = [DevJob]()
    var supportsDevelopment: Bool { remoteInfo?.capabilities.contains("developmentV1") == true }
    var supportsProgress: Bool { remoteInfo?.capabilities.contains("progress_v1") == true }
    var supportsSync: Bool { trustedMode && remoteInfo?.capabilities.contains("devSyncV1") == true }
    var supportsLifecycle: Bool { supportsSync && remoteInfo?.capabilities.contains("devLifecycleV1") == true }
    var supportsClarification: Bool { supportsLifecycle && remoteInfo?.capabilities.contains("devClarificationV1") == true }
    var supportsHelp: Bool { supportsClarification && remoteInfo?.capabilities.contains("devHelpV1") == true }
    var supportsPRReview: Bool { supportsLifecycle && remoteInfo?.capabilities.contains("devPRReviewV1") == true }
    var supportsCodeup: Bool { supportsLifecycle && remoteInfo?.capabilities.contains("codeupMRV1") == true }
    private func checkProvider(_ job: DevJob) throws {
        guard !job.isCodeup || (supportsCodeup && lifecycleBinding != nil) else {
            throw Problem("Codeup 开发单需要双方支持 codeupMRV1 并绑定同一可信主题")
        }
    }
    // Report the first unmet prerequisite, not every dependent feature.
    // Ordinary jobs can still use the legacy flow without trusted replay.
    private func missingCapability(for job: DevJob, replay: Bool = false) -> String? {
        if replay && !supportsSync { return "可信开发单补发（devSyncV1）" }
        if (job.requiresLifecycle || (replay && !job.incoming)) && !supportsLifecycle {
            return "开发单生命周期（devLifecycleV1）"
        }
        if job.isCodeup && !supportsCodeup { return "Codeup MR（codeupMRV1）" }
        if job.requiresClarification && !supportsClarification { return "原单澄清（devClarificationV1）" }
        if job.requiresHelp && !supportsHelp { return "原单求助（devHelpV1）" }
        if job.requiresPRReview && !supportsPRReview { return "交付评审（devPRReviewV1）" }
        return nil
    }

    func supports(_ job: DevJob) -> Bool {
        missingCapability(for:job) == nil
    }
    @Published private(set) var lifecycleBinding: UUID?
    @Published private(set) var pendingSync = [UUID:UUID]()
    // Rejected local revisions stay in the outbox for retry on rebind.
    // Conflicting incoming snapshots need an independent durable marker.
    @Published private var rejectedSync = Set<UUID>()
    @Published private var inboundConflicts = Set<UUID>()
    var syncConflicts: Set<UUID> { inboundConflicts.union(rejectedSync) }
    // Neither a restored revision nor an explicitly resent decision may be
    // replaced before the other device acknowledges this exact replay.
    private var replaying = Set<UUID>()
    func syncBlocksEdits(_ id: UUID) -> Bool {
        inboundConflicts.contains(id) || rejectedSync.contains(id) || replaying.contains(id)
    }

    // Local diagnostics only. Incoming conflicts and outgoing receipts are
    // independent even when the inbox shows a single conflict row.
    func syncDiagnosis(for job: DevJob) -> String? {
        let id = job.id
        var notes = [String]()
        if inboundConflicts.contains(id) {
            notes.append("接收冲突：本机无法合并对端记录，请核对双方原单和历史版本。")
        }
        if rejectedSync.contains(id) {
            notes.append("发送冲突：对端未接受本机版本。请先确认对端有对应原单，再核对状态。")
        } else if let revision = pendingSync[id] {
            if let missing = missingCapability(for:job,replay:true) {
                notes.append("本机有待发记录，双方未协商\(missing)。请核对可信连接和双方版本后重连。")
            } else if remoteBinding == nil {
                notes.append("本机有待发记录，正在等待对端绑定同一主题。")
            } else {
                switch syncQueue.stage(taskID:id, revision:revision) {
                case .queued:
                    notes.append("本机版本排队等待补发，暂未占用同步名额。")
                case .active(let seconds):
                    notes.append("本机版本同步中，本轮等待回执最多 \(seconds) 秒，超时后自动重新排队。")
                case nil:
                    notes.append("本机版本待对端确认。")
                }
            }
        }
        if replaying.contains(id) && !inboundConflicts.contains(id) && !rejectedSync.contains(id) {
            notes.append("收到回执前暂停更新此单。")
        }
        return notes.isEmpty ? nil : notes.joined(separator:"\n")
    }

    private func checkEdits(_ id: UUID) throws {
        if syncConflicts.contains(id) { throw Problem("开发单同步冲突，请保留双方记录并核对原单") }
        if replaying.contains(id) { throw Problem("正在补发已保存的记录，请等待对端确认后再更新") }
    }
    @Published private(set) var needsReview = Set<UUID>()
    // Local navigation only. A disconnect drops the window, including its
    // inputs, checked results and confirmation. Nothing goes into sync data.
    private var prWindow: (id: UUID, binding: UUID, job: DevJob)?
    @Published private var prReminder: (scope: String, task: UUID, sha: String, replies: Int)?
    private var offline: (topic: Topic, scope: String, db: HistoryStore, claimed: Set<UUID>)?
    private var syncQueue = DevSync()
    private(set) var bindingID = UUID()
    // Local read-only checks can detect a rebind without seeing either
    // device's protocol identifiers, including when the list stays empty.
    private(set) var inboxRevision = UUID() {
        didSet { refusedOffers.removeAll() }
    }
    // Evidence about the last offer only, never a live view of remote permissions.
    @Published private(set) var refusedOffers = Set<UUID>()
    @Published private var remoteBinding: UUID?
    private func updateRemoteBinding(_ value: UUID?) {
        guard value != remoteBinding else { return }
        if remoteBinding != nil { syncQueue.remoteBindingEnded() }
        inboxRevision = UUID()
        if remoteBinding != nil { clearIntake(.remote) }
        else { intakeVersion = UUID() } // Discard actions from the waiting state.
        invalidateImportConsent()
        remoteBinding = value
        lifecycleBinding = value != nil && supportsLifecycle ? UUID() : nil
    }
    @Published private(set) var invites = TopicInvites() {
        didSet {
            // A declined, expired or same-topic invitation can end without
            // resetting the binding. Discard queued switch and quota actions
            // from before the pause, preserving the user's actual choices.
            if oldValue.pending && !invites.pending { intakeVersion = UUID() }
        }
    }
    @Published private(set) var waking: UUID?
    @Published private(set) var wakeNotes: [UUID:String] = [:]
    var runningJob: UUID? { wakeProcess?.isRunning == true && !wakeCancelled ? waking : nil }
    private var wakeProcess: Process?
    private var wakeCancelled = false
    private var db: HistoryStore?
    private var scope: String?
    var testing = false
    var testIntakeOnConnect = false
#if LOOPBACK_TEST
    var omitCodeupCapability = false
    var testTextResult: (ok: Bool, reply: String, health: String)?
    var testConnectionTime: ContinuousClock.Instant?
    private(set) var testPingsReceived = 0
#endif
    private var connectionTime: ContinuousClock.Instant {
#if LOOPBACK_TEST
        if let testConnectionTime { return testConnectionTime }
#endif
        return .now
    }
    private var listener: NWListener?
    private var link: NWConnection?
    private var retryTarget: NWEndpoint?
    private var discovery: TrustedDiscovery?
    @Published private(set) var discoveryStopped = false
    private let discoveryFailure = "局域网发现已停止，请在设备信任中重新查找"
    private var candidateEndpoint: NWEndpoint?
    private var reconnect = Reconnect()
    // All retry events use the heartbeat clock, including time spent asleep.
    private let reconnectOrigin = ContinuousClock.now
    private var reconnectTime: Double {
        let elapsed = reconnectOrigin.duration(to:connectionTime).components
        return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
    }
    private var uptime: Double { ProcessInfo.processInfo.systemUptime }
    var canRetry: Bool {
        trustedMode && remoteInfo?.capabilities.contains("trustedRetryV1") == true
    }
    private var secret = Data()
    private let store: any DeviceKeyStore
    private var ephemeral: Curve25519.KeyAgreement.PrivateKey?
    private var sessionSalt = Data()
    private var candidate: TrustCandidate?
    @Published private(set) var trustedMode = false
    @Published private(set) var trustedAddress = ""
    @Published private(set) var localConfirmed = false
    @Published private(set) var remoteConfirmed = false
    @Published private(set) var savedLocally = false
    @Published private(set) var savedRemotely = false
    @Published private(set) var accessingKeychain = false
    var trustCode: String? { candidate?.code }

    private let historyURL: URL
    private var lastTopic: Topic?
    @Published private var restoreNotice = ""
    // A matching resume scope only lets us load our own records. The other
    // device confirms its binding after its own history has passed validation.
    var waitingForTopic: Bool {
        online && supportsSync && topic != nil && remoteBinding == nil
    }
    var resumeNote: String {
        guard online, supportsSync, topic != nil else { return restoreNotice }
        if waitingForTopic {
            return "本机记录已加载，等待对方绑定同一主题。补发和接单已暂停。"
        }
        var note = "双方已绑定同一主题，可以同步开发单。"
        if !pendingSync.isEmpty { note += "待同步 \(pendingSync.count) 单。" }
        if !syncConflicts.isEmpty { note += "冲突 \(syncConflicts.count) 单，请核对原单。" }
        if member == 1 && intake.isEmpty { note += "接单未开启。" }
        return note
    }
    @Published private(set) var importNote = ""
    private var localImport: (scope: String, expected: String)?
    private var remoteImport: String?
    // The two-minute consent window includes time spent asleep.
    private var importUntil: ContinuousClock.Instant?
#if LOOPBACK_TEST
    var testImportTime: ContinuousClock.Instant?
#endif
    private var importNow: ContinuousClock.Instant {
#if LOOPBACK_TEST
        if let testImportTime { return testImportTime }
#endif
        return .now
    }

    private func expireImportIfNeeded() {
        if let importUntil, importNow >= importUntil {
            clearImport("迁移确认已超时，请双方重新确认。")
        }
    }

    var hasRemoteImport: Bool { remoteImport != nil }
    struct ImportTarget: Equatable, Identifiable {
        let id: UUID
        let remote: UUID?
        let topic: Topic
    }

    var importTarget: ImportTarget? {
        guard online, trustedMode, let topic, !waitingForTopic,
              remoteInfo?.capabilities.contains("legacyImportV1") == true else { return nil }
        return ImportTarget(id:bindingID,remote:remoteBinding,topic:topic)
    }

    let member: Int
    @Published private(set) var memberAlias = ""
    func canEnable(_ permission: Intake) -> Bool {
        guard member == 1, online, !invites.pending, !waitingForTopic else { return false }
        switch permission {
        case .text: return true
        case .review: return topic != nil && supportsHistory
        case .development: return topic != nil && supportsDevelopment
        }
    }

    // Local UI actions carry the revision they were displayed for. An old
    // menu or toggle must not grant intake to a new binding or undo revocation.
    func setIntake(_ permission: Intake, enabled: Bool, version: UUID) {
        guard version == intakeVersion, enabled != intake.contains(permission) else { return }
        if enabled {
            guard canEnable(permission) else { return }
            intake.insert(permission)
        } else {
            intake.remove(permission)
        }
        if let project = quotaProject, let topic {
            quota.record(enabled ? .enabled(permission,topic:topic.conversationId)
                                 : .closed([permission],topic:topic.conversationId,reason:.manual),for:project)
        }
        intakeVersion = UUID()
    }

    func closeIntake(version: UUID) {
        guard version == intakeVersion, !intake.isEmpty else { return }
        clearIntake(.all)
    }

    private func clearIntake(_ reason: IntakeHistory.Reason) {
        if !intake.isEmpty, let project = quotaProject, let topic {
            let active = Intake.allCases.filter { intake.contains($0) }
            quota.record(.closed(active,topic:topic.conversationId,reason:reason),for:project)
        }
        intake.removeAll()
        intakeVersion = UUID()
    }

    private func accepting(_ permission: Intake) -> Bool {
        intake.contains(permission) && canEnable(permission)
    }

    private func acceptingEvent(_ kind: String) -> Bool {
        switch kind {
        case "ask", "delegate": return accepting(.text)
        case "review": return accepting(.review)
        default: return false
        }
    }

    init(member: Int = 1, store: (any DeviceKeyStore)? = nil, historyURL: URL? = nil,
         quota: ModelQuota? = nil) {
        precondition(DevPlan.members.contains(member))
        self.member = member
        self.store = store ?? DeviceKeychain(member:member)
        self.historyURL = historyURL ?? Bridge.folder.appendingPathComponent("History/events.sqlite")
        self.quota = quota ?? ModelQuota()
        quotaChanges = self.quota.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    private var sender: SymmetricKey?
    private var receiver: SymmetricKey?
    private var tx: UInt64 = 0
    private var rx: UInt64 = 0
    private var pending: [UUID:(Bool, String) -> Void] = [:]
    private var seen = Set<UUID>()
    private var heartbeat = ConnectionHeartbeat()

    private var canNegotiate: Bool { online && !busy && waking == nil && pending.isEmpty }

    func invite(_ selection: Topic) throws {
        guard canNegotiate, topic == nil || topic == selection else { throw Problem("请先完成任务或解除现有绑定") }
        let request = try invites.propose(selection, now:connectionTime)
        send(request)
        expireInvite(request.id, at:invites.deadline)
    }

    private func expireInvite(_ id: UUID, at deadline: ContinuousClock.Instant?) {
        guard let deadline else { return }
        Task { [weak self, weak connection = link] in
            try await Task.sleep(until:deadline, clock:.continuous)
            guard let self, let connection, self.link === connection, self.invites.deadline == deadline else { return }
            if let reply = self.invites.expire(id) { self.send(reply) }
        }
    }

    func respond(to id: UUID, accept: Bool) {
        var state = invites
        let reply = state.respond(to: id, accept: accept, bound: topic, now:connectionTime) { try applyBinding($0) }
        invites = state
        if let reply { send(reply) }
    }

    func bind(_ selection: Topic?) throws {
        guard !invites.pending else { throw Problem("请先处理主题邀请") }
        guard topic == nil || selection == nil || selection == topic else { throw Problem("请先解除现有绑定") }
        try applyBinding(selection)
        invalidateImportConsent()
        invites.clearStatus()
    }

    private var deviceID: String {
        Data(HMAC<SHA256>.authenticationCode(for: Data("CodexTeam/last-topic/1".utf8),
                                              using: SymmetricKey(data: secret))).base64EncodedString()
    }

    func historyStore() throws -> HistoryStore {
        if let db { return db }
        try FileManager.default.createDirectory(at: historyURL.deletingLastPathComponent(),
                                               withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return try HistoryStore(url: historyURL)
    }

    private func restoreBinding(_ hello: Packet) {
        defer { lastTopic = nil }
        guard trustedMode, remoteInfo?.capabilities.contains("topicResumeV1") == true,
              lastTopic != nil || hello.resumeScope != nil else { return }
        guard let lastTopic, hello.resumeScope == lastTopic.scope(key: secret) else {
            restoreNotice = "双方上次主题不一致或有一端未绑定，请重新邀请确认。"
            return
        }
        do {
            try applyBinding(lastTopic, restoring:true)
            restoreNotice = "已恢复上次主题和本机记录。接单需重新开启。"
        } catch let issue as HistoryStore.InvalidJob {
            restoreNotice = issue.localizedDescription
        } catch {
            restoreNotice = "上次主题加载失败，请核对后手动绑定。"
        }
    }

    private func clearImport(_ note: String = "") {
        localImport = nil
        remoteImport = nil
        importUntil = nil
        importNote = note
    }

    private func invalidateImportConsent() {
        if localImport != nil || remoteImport != nil {
            clearImport("绑定已变化，旧历史迁移需双方重新确认。")
        }
    }

    func confirmImport(_ invitation: String, for target: ImportTarget) throws {
        guard target == importTarget else { throw Problem("绑定已变化，请重新核对迁移对象") }
        guard canNegotiate, !invites.pending, let topic, let scope, sessionSalt.count == 64 else {
            throw Problem("请在空闲的可信连接中绑定同一主题")
        }
        let (_, _, key) = try Self.parseInvitation(invitation)
        let old = topic.scope(key: key)
        guard old != scope else { throw Problem("旧邀请与当前密钥相同") }
        func proof(host: Bool) -> String {
            let context = Data("CodexTeam/import/1/\(scope)/\(host)".utf8) + sessionSalt
            return Data(HMAC<SHA256>.authenticationCode(for: context, using: SymmetricKey(data: key))).base64EncodedString()
        }
        expireImportIfNeeded()
        localImport = (old, proof(host: listener == nil))
        importUntil = importNow.advanced(by:.seconds(120))
        importNote = "已确认本机迁移，等待对端确认原邀请。"
        send(Packet(id: UUID(), kind: "history_import", text: proof(host: listener != nil), topic: topic, syncBinding:target.remote))
        finishImport()
    }

    private func finishImport() {
        guard let localImport, let remoteImport, let db, let scope, let topic else { return }
        guard localImport.expected == remoteImport else {
            clearImport("双方的原邀请不匹配，未导入。")
            return
        }
        guard canNegotiate, !invites.pending else { clearImport("主题忙，请稍后重新确认。"); return }
        do {
            try db.importConfirmed(from: localImport.scope, into: scope)
            clearImport("本机迁移完成，未确认记录和未结束开发单保留在原分区。")
            do { try applyBinding(topic) }
            catch { importNote = "已迁移，请重新绑定主题以刷新记录。" }
        } catch { clearImport(error.localizedDescription) }
    }

    // Drop in-memory access and pending transmissions, not the stored topic
    // or outbox. A failed refresh must not leave the old binding actionable.
    private func clearBinding() {
        if supportsSync, topic != nil { send(Packet(id:bindingID, kind:"dev_sync_end", text:"")) }
        resetSync(.unbound)
        prReminder = nil
        memberAlias = ""
        topic = nil
        db = nil
        scope = nil
        jobs = []
        history.removeAll()
        wakeNotes = [:]
        clearImport()
    }

    private func applyBinding(_ selection: Topic?, restoring: Bool = false) throws {
        guard canNegotiate || (restoring && online && pending.isEmpty) else { throw Problem("请先连接并等待当前任务完成") }
        if let selection {
            guard supportsHistory else { throw Problem("对端不支持共享主题，请升级") }
            let store = try historyStore()
            let key = selection.scope(key: secret)
            let rows = try store.recent(in: key, limit: 30, pending: false)
            let uncertain = try store.recent(in: key, limit: 30, pending: true)
            let loadedJobs: [DevJob]
            let pending: [UUID:UUID]
            let conflicts: Set<UUID>
            do {
                loadedJobs = try store.jobs(in:key)
                pending = try store.pendingJobs(in:key)
                conflicts = try store.inboundConflicts(in:key)
            } catch let issue as HistoryStore.InvalidJob {
                clearBinding()
                restoreNotice = issue.localizedDescription
                throw issue
            }
            let alias = trustedMode ? try store.alias(for:deviceID) : ""
            if trustedMode {
                try store.remember(selection, for: deviceID)
                visitedScopes[deviceID,default:[]].insert(key)
            }
            resetSync(.rebound)
            memberAlias = alias
            inboundConflicts = conflicts
            replaying = Set(pending.keys)
            pendingSync = pending
            if supportsSync {
                for item in loadedJobs.reversed() where missingCapability(for:item,replay:true) == nil {
                    if let revision = pending[item.id] { syncQueue.enqueue(taskID:item.id, revision:revision) }
                }
            }
            needsReview = Set(loadedJobs.filter { $0.state == .claimed }.map { $0.id })
            jobs = loadedJobs
            db = store
            scope = key
            if prReminder?.scope != key { prReminder = nil }
            history = rows.map { "\($0.kind) · \($0.id)\n\($0.text)" }
            for entry in uncertain { record("未确认 · \(entry.id) · 不自动重发") }
        } else {
            if trustedMode { try historyStore().remember(nil, for: deviceID) }
            clearBinding()
            restoreNotice = ""
            return
        }
        if selection != topic {
            wakeNotes = [:]
            restoreNotice = ""
            clearImport()
        }
        topic = selection
        if supportsSync, let scope {
            send(Packet(id:bindingID, kind:"dev_sync_ready", text:scope))
        }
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

    var canRecoverReceipt: Bool {
        online && supportsHistory && topic != nil && !waitingForTopic && !invites.pending
    }

    func pendingReceipts(for binding: UUID) throws -> [HistoryStore.PendingReceipt] {
        guard member == 1, online, bindingID == binding, topic != nil,
              supportsHistory, let db, let scope else { throw Problem("绑定已变化，请重新查看未确认回执") }
        return try db.pendingReceipts(in:scope)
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

    func confirmTrust(_ code: String) {
        guard online, code == trustCode, !localConfirmed else { return }
        localConfirmed = true
        send(Packet(id: UUID(), kind: "trust_confirm", text: code))
    }

    func saveTrust(_ code: String) async throws {
        guard !accessingKeychain, online, let candidate, candidate.code == code,
              localConfirmed, remoteConfirmed, !savedLocally else { throw Problem("请双方先核对并确认本次配对码") }
        accessingKeychain = true
        defer { accessingKeychain = false }
        try await store.save(candidate.key)
        guard online, code == trustCode else { throw Problem("密钥已保存，连接已变化，请与对方核对保存结果") }
        savedLocally = true
        send(Packet(id: UUID(), kind: "trust_saved", text: code))
    }

    // The loaded jobs describe one trusted topic only. An invitation, an unbound
    // connection or a disconnected peer cannot supply a zero-work guarantee.
    struct RemovalImpact: Equatable {
        let open: Int
        let unsynced: Int
        let affected: Int
    }

    private static func removalCounts(_ jobs: [DevJob], pending: [UUID:UUID], conflicts: Set<UUID>) -> RemovalImpact {
        let open = Set(jobs.lazy.filter { $0.closed != true }.map(\.id))
        let unsynced = Set(pending.keys).union(conflicts)
        return RemovalImpact(open:open.count,unsynced:unsynced.count,affected:open.union(unsynced).count)
    }

    var removalImpact: RemovalImpact? {
        guard online, trustedMode, topic != nil, scope != nil else { return nil }
        return Self.removalCounts(jobs,pending:pendingSync,conflicts:syncConflicts)
    }

    // A scope cannot be attributed to a device by scanning the history database.
    // Remember only partitions successfully opened under this slot's trusted key.
    private var visitedScopes = [String:Set<String>]()

    struct OtherTopics: Equatable {
        private struct State: Equatable {
            let jobsDigest: Data
            let pending: [UUID:UUID]
            let conflicts: Set<UUID>
            let eventIDs: [String]
        }
        private var states = [String:State]()
        private var failures = Set<String>()
        var checked: Int { states.count }
        var unavailable: Int { failures.count }
        private(set) var open = 0
        private(set) var unsynced = 0
        private(set) var affected = 0
        private(set) var unconfirmed = 0

        @MainActor fileprivate init(scopes: Set<String>, db: HistoryStore) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            for scope in scopes {
                do {
                    let jobs = try db.jobs(in:scope)
                    let pending = try db.pendingJobs(in:scope)
                    let conflicts = try db.inboundConflicts(in:scope)
                    let events = try db.unconfirmedIDs(in:scope)
                    // Compare the original jobs on confirmation without retaining
                    // text from other topics in the dialog or merging equal IDs.
                    let digest = SHA256.hash(data:try encoder.encode(jobs))
                    states[scope] = State(jobsDigest:Data(digest),pending:pending,conflicts:conflicts,eventIDs:events)
                    let counts = Peer.removalCounts(jobs,pending:pending,conflicts:conflicts)
                    open += counts.open
                    unsynced += counts.unsynced
                    affected += counts.affected
                    unconfirmed += events.count
                } catch {
                    failures.insert(scope)
                }
            }
        }
    }

    struct RemovalConfirmation: Equatable {
        let binding: UUID
        let inbox: UUID
        let online: Bool
        let trusted: Bool
        let saved: Bool
        let jobs: [DevJob]
        let revisions: [UUID:UUID]
        let conflicts: Set<UUID>
        let offlineRevision: UUID
        let topic: Topic?
        let impact: RemovalImpact?
        let otherTopics: OtherTopics?
        fileprivate let eventIDs: [String]?
        var unconfirmedCount: Int? { eventIDs?.count }
    }

    private var offlineRevision = UUID()
    var removalConfirmation: RemovalConfirmation {
        let impact = removalImpact
        // Unknown is distinct from an empty list. Keep revocation available
        // even when the history store is unreadable or the device is offline.
        var eventIDs: [String]?
        var others: OtherTopics?
        if impact != nil, let db, let scope {
            eventIDs = try? db.unconfirmedIDs(in:scope)
            let prior = (visitedScopes[deviceID] ?? []).subtracting([scope])
            others = OtherTopics(scopes:prior,db:db)
        }
        return RemovalConfirmation(binding:bindingID,inbox:inboxRevision,online:online,trusted:trustedMode,
                                   saved:savedLocally,jobs:jobs,revisions:pendingSync,conflicts:syncConflicts,
                                   offlineRevision:offlineRevision,topic:topic,impact:impact,otherTopics:others,eventIDs:eventIDs)
    }

    func revokeTrust(confirming snapshot: RemovalConfirmation) async throws {
        guard !accessingKeychain else { throw Problem("钥匙串正在使用") }
        guard snapshot == removalConfirmation else { throw Problem("设备绑定、开发单、待同步记录或未确认事件已变化，请重新核对并确认撤销") }
        accessingKeychain = true
        defer { accessingKeychain = false }
        stop("已断开",reason:.revoking)
        try await store.remove()
        status = "已撤销本机信任"
        visitedScopes.removeAll()
    }

    private func trustedKey() async throws -> Data {
        guard !accessingKeychain, !trustedMode, listener == nil, link == nil else { throw Problem("请先断开或取消原邀请") }
        accessingKeychain = true
        defer { accessingKeychain = false }
        // A menu disconnect can finish while Keychain is waiting for the user.
        // The idle endpoints then look unchanged, but stop() rotated bindingID.
        let requestBinding = bindingID
        let key = try await store.load()
        guard requestBinding == bindingID, !Task.isCancelled else {
            throw Problem("可信连接请求已取消，请按需重新发起")
        }
        guard listener == nil, link == nil, key.count == 32 else { throw Problem("连接已变化或密钥无效") }
        return key
    }

    func hostTrusted(_ address: String) async throws {
        guard IPv4Address(address) != nil else { throw Problem("请输入本机局域网 IPv4") }
        let key = try await trustedKey()
        try host(address: address, key: key, port: 0, trusted: true)
    }

    func findTrusted() async throws {
        let key = try await trustedKey()
        stop()
        trustedMode = true
        secret = key
        status = "正在寻找可信设备…"
        browseTrusted()
    }

    private func browseTrusted() {
        guard discovery == nil, !testing else { return }
        discoveryStopped = false
        let browser = TrustedDiscovery()
        discovery = browser
        browser.startBrowsing(key:secret, stopped:{ [weak self, weak browser] in
            guard let self, let browser, self.discovery === browser else { return }
            self.discoveryDidStop()
        }) { [weak self, weak browser] endpoint in
            guard let self, let browser, self.discovery === browser else { return }
            self.updateCandidate(endpoint)
        }
    }

    func discoveryDidStop() {
        guard trustedMode, listener == nil else { return }
        stopDiscovery()
        discoveryStopped = true
        if link == nil && retryTarget == nil { status = discoveryFailure }
    }

    func restartDiscovery() {
        guard discoveryStopped, trustedMode, listener == nil, discovery == nil else { return }
        discoveryStopped = false
        if link == nil && retryTarget == nil { status = "正在寻找可信设备…" }
        browseTrusted()
    }

    func updateCandidate(_ endpoint: NWEndpoint?) {
        guard trustedMode, listener == nil else { return }
        candidateEndpoint = endpoint
        guard link == nil, reconnect.state == .idle, let endpoint,
              reconnect.handle(.start, now: reconnectTime).connect != nil else { return }
        connect(NWConnection(to: endpoint, using: .tcp), host: false)
    }

    private func stopDiscovery() {
        discoveryStopped = false
        let previous = discovery
        discovery = nil
        candidateEndpoint = nil
        previous?.stop()
    }

    func joinTrusted(_ endpoint: String) async throws {
        let parts = endpoint.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let ip = IPv4Address(String(parts[0])),
              let number = UInt16(parts[1]), number != 0, let port = NWEndpoint.Port(rawValue: number)
        else { throw Problem("请输入可信主持端显示的 IPv4:端口") }
        let key = try await trustedKey()
        stop()
        trustedMode = true
        secret = key
        connect(NWConnection(host: .ipv4(ip), port: port, using: .tcp), host: false)
    }

    func stop(_ message: String = "已断开", reason: IntakeHistory.Reason = .stopped) {
        // Capture the old project before discarding its trusted identity.
        if !intake.isEmpty { clearIntake(reason) }
        if listener != nil, online, canRetry {
            send(Packet(id: UUID(), kind: "trusted_stop", text: ""), final: true)
        }
        stopDiscovery()
        retryTarget = nil
        reconnect = Reconnect()
        listener?.cancel()
        listener = nil
        invitation = ""
        trustedAddress = ""
        trustedMode = false
        secret = Data()
        connectionLost(message)
    }

    func connectionLost(_ message: String, authenticationFailed: Bool = false) {
        let now = reconnectTime
        var retryAt: Double?
        if reconnect.state == .online || reconnect.state == .connecting {
            let event: Reconnect.Event = authenticationFailed
                ? .authenticationFailed(reconnect.attempt) : .lost(reconnect.attempt)
            retryAt = reconnect.handle(event, now: now, jitter: .random(in: -0.2...0.2)).retryAt
        }
        if !trustedMode || authenticationFailed || (listener == nil && retryAt == nil) {
            prReminder = nil
        } else if let window = prWindow, window.binding == lifecycleBinding,
                  let scope, let sha = window.job.headSHA, jobs.contains(window.job),
                  !syncBlocksEdits(window.job.id) {
            prReminder = (scope,window.job.id,sha,window.job.prReplies?.count ?? 0)
        }
        if !trustedMode || authenticationFailed {
            offline = nil
        } else if online, supportsSync, remoteBinding != nil, let topic, let scope, let db {
            let claimed = Set(jobs.filter {
                $0.incoming && $0.state == .claimed && supports($0) && !syncBlocksEdits($0.id)
            }.map { $0.id })
            if !claimed.isEmpty { offline = (topic,scope,db,claimed) }
        }
        resetSync(.lost)
        stopWake()
        link?.cancel()
        link = nil
        sender = nil
        receiver = nil
        online = false
        wakeNotes = [:]
        lastTopic = nil
        restoreNotice = ""
        clearImport()
        remoteInfo = nil
        ephemeral = nil
        sessionSalt = Data()
        candidate = nil
        localConfirmed = false
        remoteConfirmed = false
        savedLocally = false
        savedRemotely = false
        memberAlias = ""
        if listener == nil && retryAt == nil {
            stopDiscovery()
            retryTarget = nil
            reconnect = Reconnect()
            offline = nil
            trustedMode = false
            secret = Data()
        }
        jobs = []
        invites = TopicInvites()
        topic = nil
        db = nil
        scope = nil
        history.removeAll()
        status = reconnect.waitingStatus(now:now,hasTarget:candidateEndpoint != nil || retryTarget != nil) ?? message
        let waiting = pending
        pending.removeAll()
        for cb in waiting.values { cb(false, "连接中断，执行结果未知") }
    }

    func host(address: String, key: Data, port: UInt16, trusted: Bool = false) throws {
        stop()
        let params = NWParameters.tcp
        if testing { params.requiredInterfaceType = .loopback }
        let server = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
        secret = key
        trustedMode = trusted
        listener = server
        status = "正在监听…"
        server.stateUpdateHandler = { [weak self, weak server] state in
            DispatchQueue.main.async { [weak self, weak server] in
                guard let self, let server, self.listener === server else { return }
                switch state {
                case .ready:
                    self.status = "等待另一台 Mac"
                    let endpoint = "\(address):\(server.port!.rawValue)"
                    if trusted {
                        self.trustedAddress = endpoint
                        self.status = "等待可信设备"
                    } else {
                        self.invitation = endpoint + "#" + key.base64EncodedString()
                    }
                    if self.testing { self.record("LISTEN \(server.port!.rawValue)") }
                case .failed(let e): self.stop(e.localizedDescription,reason:.lost)
                default: break
                }
            }
        }
        server.newConnectionHandler = { [weak self, weak server] conn in
            DispatchQueue.main.async { [weak self, weak server] in
                guard let self, let server, self.listener === server, self.link == nil else { conn.cancel(); return }
#if PAIR_ACCEPTANCE
                if self.holdTestReconnect { conn.cancel(); return }
#endif
                self.connect(conn, host: true)
            }
        }
        if trusted && !testing {
            let publisher = TrustedDiscovery()
            discovery = publisher
            publisher.startHosting(on: server, key: key)
        }
        server.start(queue: .main)
    }

    private static func parseInvitation(_ code: String) throws -> (IPv4Address, NWEndpoint.Port, Data) {
        let parts = code.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: { $0 == ":" || $0 == "#" })
        guard parts.count == 3, let ip = IPv4Address(String(parts[0])),
              let port = NWEndpoint.Port(String(parts[1])), port.rawValue != 0,
              let key = Data(base64Encoded: String(parts[2])), key.count == 32 else { throw Problem("邀请格式无效") }
        return (ip,port,key)
    }

    func join(_ code: String, restoreAt address: String? = nil) throws {
        let (ip,port,key) = try Self.parseInvitation(code)
        if let address {
            guard IPv4Address(address) != nil else { throw Problem("请输入本机局域网 IPv4") }
            try host(address: address, key: key, port: 0)
            return
        }
        stop()
        secret = key
        connect(NWConnection(host: .ipv4(ip), port: port, using: .tcp), host: false)
    }

    private var handshakeDeadline = ContinuousClock.now

    // A network callback can reach the main actor before the timeout task
    // after wake. Only the current connection may finish its handshake.
    private func acceptsCallback(_ c: NWConnection) -> Bool {
        guard link === c else { return false }
        guard online || connectionTime < handshakeDeadline else {
            connectionLost("连接超时")
            return false
        }
        return true
    }

    private func connect(_ c: NWConnection, host: Bool) {
        let deadline = connectionTime.advanced(by:.seconds(12))
        handshakeDeadline = deadline
        status = "正在验证对端…"
        link = c
        tx = 0
        rx = 0
        c.stateUpdateHandler = { [weak self, weak c] state in
            DispatchQueue.main.async { [weak self, weak c] in
                guard let self, let c, self.acceptsCallback(c) else { return }
                switch state {
                case .ready where self.sender == nil: self.handshake(c, host: host)
                case .waiting where self.online && self.canRetry: self.connectionLost("网络连接中断")
                case .failed, .cancelled: self.connectionLost("连接失败，请检查地址和防火墙")
                default: break
                }
            }
        }
        c.start(queue: .main)
        Task { [weak self, weak c] in
            try await Task.sleep(until:deadline,clock:.continuous)
            guard let self, let c, self.link === c, !self.online else { return }
            self.connectionLost("连接超时")
        }
    }

    private func read(_ c: NWConnection, size: Int, then: @escaping @MainActor (Data) throws -> Void) {
        c.receive(minimumIncompleteLength: size, maximumLength: size) { [weak self, weak c] data, _, _, _ in
            DispatchQueue.main.async { [weak self, weak c] in
                guard let self, let c, self.acceptsCallback(c) else { return }
                guard let data, data.count == size else { self.connectionLost("连接已关闭"); return }
                do { try then(data) }
                catch { self.connectionLost("配对失败或消息校验失败", authenticationFailed: true) }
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
            var hello = Packet.hello
#if LOOPBACK_TEST
            if self.omitCodeupCapability { hello.capabilities?.removeAll { $0 == "codeupMRV1" } }
#endif
            if self.trustedMode {
                hello.trustResume = true
                self.sessionSalt = salt
                do {
                    self.lastTopic = try self.historyStore().remembered(for: self.deviceID)
                    hello.resumeScope = self.lastTopic?.scope(key: self.secret)
                } catch {
                    self.restoreNotice = "无法读取上次主题，请手动绑定。"
                }
            } else {
                let local = Curve25519.KeyAgreement.PrivateKey()
                self.ephemeral = local
                self.sessionSalt = salt
                hello.trustPublicKey = local.publicKey.rawRepresentation
            }
            self.send(hello)
            self.readFrame(c)
        }
    }

    private func send(_ msg: Packet, final: Bool = false) {
        guard let c = link, let sender else { return }
        do {
            tx += 1
            let frame = try ChaChaPoly.seal(JSONEncoder().encode(msg), using: sender,
                                            authenticating: Data(String(tx).utf8)).combined
            let head = withUnsafeBytes(of: UInt32(frame.count).bigEndian) { Data($0) }
            if final {
                link = nil
                // Allow the peer to read trusted_stop while binding frames are still arriving.
                c.send(content: head + frame, contentContext: .finalMessage, isComplete: true,
                       completion: .idempotent)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { c.cancel() }
            } else {
                c.send(content: head + frame, completion: .idempotent)
            }
        } catch { connectionLost("加密失败", authenticationFailed: true) }
    }

    private func readFrame(_ c: NWConnection) {
        read(c, size: 4) { [weak self] header in
            let size = header.reduce(0) { $0 * 256 + Int($1) }
            // Full acceptance contains original tests, three reviews and three
            // responses, all escaped twice in JSON. Keep the old pre-hello cap.
            let limit = self?.supportsPRReview == true ? 160_000 : 110_000
            guard (28...limit).contains(size) else { throw Problem("长度错误") }
            self?.read(c, size: size) { [weak self] data in
                guard let self, let receiver = self.receiver else { return }
                self.rx += 1
                let body = try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: data), using: receiver,
                                               authenticating: Data(String(self.rx).utf8))
                let msg = try JSONDecoder().decode(Packet.self, from: body)
                if !self.online {
                    guard msg.kind == "hello", msg.text == "1" else { throw Problem("握手失败") }
                    let info = RuntimeInfo(hello: msg)
                    guard (msg.trustResume == true) == self.trustedMode else { throw Problem("连接模式不匹配") }
                    if self.trustedMode {
                        guard info.capabilities.contains("deviceTrustV1"), msg.trustPublicKey == nil else {
                            throw Problem("可信设备验证失败")
                        }
                    } else if info.capabilities.contains("deviceTrustV1") {
                        guard let local = self.ephemeral, let remote = msg.trustPublicKey else { throw Problem("缺少配对公钥") }
                        self.candidate = try TrustCandidate(local: local, remote: remote, salt: self.sessionSalt)
                    }
                    self.ephemeral = nil
                    if !self.trustedMode { self.sessionSalt = Data() }
                    self.remoteInfo = info
                    if self.listener == nil && self.canRetry {
                        let now = self.reconnectTime
                        if self.reconnect.state == .idle {
                            self.retryTarget = c.endpoint
                            _ = self.reconnect.handle(.start, now: now)
                        }
                        if info.capabilities.contains("discoveryV1") {
                            self.browseTrusted()
                        } else {
                            self.stopDiscovery()
                        }
                        _ = self.reconnect.handle(.connected(self.reconnect.attempt), now: now)
                    } else {
                        if self.listener == nil { self.stopDiscovery() }
                        self.retryTarget = nil
                        self.reconnect = Reconnect()
                    }
                    self.invites = TopicInvites(remote: info.capabilities)
                    self.offline = nil
                    self.heartbeat = ConnectionHeartbeat(now:self.connectionTime)
                    self.online = true
                    self.restoreBinding(msg)
                    if self.testing, let name = ProcessInfo.processInfo.environment["TEAM_TEST_TOPIC"] {
                        try self.bind(Topic("fixture", name))
                    }
                    if self.testing && self.testIntakeOnConnect {
                        self.testIntakeOnConnect = false
                        for kind in Intake.allCases {
                            self.setIntake(kind,enabled:true,version:self.intakeVersion)
                        }
                    }
                    self.status = self.trustedMode ? "可信设备已连接" : "已加密连接"
                    self.record("已配对")
                } else {
                    self.heartbeat.received(at:self.connectionTime)
                    self.handle(msg)
                }
                if self.link === c { self.readFrame(c) }
            }
        }
    }

    func tick() {
        expireImportIfNeeded()
        if discoveryStopped, link == nil, retryTarget == nil {
            if status != discoveryFailure { status = discoveryFailure }
            return
        }
        if trustedMode, link == nil, listener == nil, reconnect.state == .backoff {
            let now = reconnectTime
            let target = candidateEndpoint ?? retryTarget
            if let target, reconnect.handle(.timer(reconnect.attempt), now:now).connect != nil {
                connect(NWConnection(to:target,using:.tcp),host:false)
            } else if let waiting = reconnect.waitingStatus(now:now,hasTarget:target != nil), status != waiting {
                status = waiting
            }
        }
        guard online else { return }
        let action = heartbeat.poll(at:connectionTime)
        if action == .timeout { connectionLost("对端超时，请重新连接"); return }
        flushSync()
        if action == .ping {
            send(Packet(id: UUID(), kind: "ping", text: ""))
        }
    }

    func submit(_ msg: Packet, reply: @escaping (Bool, String) -> Void) {
        guard online else {
            do { reply(true, try offlineUpdate(msg)) }
            catch { reply(false, error.localizedDescription) }
            return
        }
        let original: SharedEvent
        do {
            try validate(msg)
            if msg.kind.hasPrefix("dev_") {
                try developmentCall(msg, reply:reply)
                return
            }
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

#if PAIR_ACCEPTANCE
    // Cancel only this acceptance connection. Let the production callbacks
    // detect the loss on both ends and schedule the normal reconnect.
    func interruptAcceptanceTransport() throws {
        guard trustedMode, online, canRetry, let link, case .ready = link.state else {
            throw Problem("验收连接尚未就绪")
        }
        link.forceCancel()
    }

    // Keep just this test listener unavailable until the other members finish.
    var holdTestReconnect = false
    // Only the standalone test executable exchanges checkpoints. They carry no commands.
    private(set) var checkpoints = [String:String]()
    var usesLAN: Bool {
        guard let path = link?.currentPath, !path.usesInterfaceType(.loopback) else { return false }
        return path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
    }

    func checkpoint(_ name: String, value: String) {
        send(Packet(id:UUID(), kind:"test_checkpoint", text:value, parentTaskId:name))
    }
#endif

    private func runText(_ msg: Packet, context: String) async -> (ok: Bool, reply: String, health: String) {
#if LOOPBACK_TEST
        if let testTextResult { return testTextResult }
#endif
        return await Task.detached {
            Codex.execute(kind:msg.kind,text:msg.text,context:context,parent:msg.parentTaskId,review:msg.reviewId)
        }.value
    }

    private func handle(_ msg: Packet) {
        let id = msg.id
        switch msg.kind {
#if PAIR_ACCEPTANCE
        case "test_checkpoint":
            if let name = msg.parentTaskId, name.utf8.count < 64, msg.text.utf8.count < 256 {
                checkpoints[name] = msg.text
            }
#endif
        case "dev_sync_ready", "dev_sync_bound", "dev_sync_end", "dev_sync", "dev_review", "dev_sync_ack", "dev_sync_conflict":
            receiveSync(msg)
        case "dev_offer", "dev_query", "dev_update":
            receiveDevelopment(msg)
        case "topic_invite", "topic_accept", "topic_reject":
            var state = invites
            let reply = state.receive(msg, bound: topic, available: canNegotiate, now:connectionTime) { try applyBinding($0) }
            if let request = state.incoming, invites.incoming?.id != request.id {
                expireInvite(request.id, at:state.deadline)
            }
            invites = state
            if let reply { send(reply) }
        case "history_import":
            // Older legacyImportV1 senders omit the destination binding.
            guard importTarget != nil, msg.topic == topic, msg.text.utf8.count == 44,
                  msg.syncBinding == nil || msg.syncBinding == bindingID else { return }
            expireImportIfNeeded()
            remoteImport = msg.text
            if localImport == nil {
                importUntil = importNow.advanced(by:.seconds(120))
                importNote = "对端请求迁移旧历史，请核对原邀请后决定。"
            }
            finishImport()
        case "trust_confirm":
            if msg.text == trustCode { remoteConfirmed = true }
        case "trust_saved":
            if msg.text == trustCode && localConfirmed && remoteConfirmed { savedRemotely = true }
        case "trusted_stop":
            if listener == nil && canRetry { stop("对端已主动断开",reason:.remoteStop) }
        case "ping":
#if LOOPBACK_TEST
            testPingsReceived += 1
#endif
            return
        case "ok","error":
            guard let cb = pending.removeValue(forKey: id) else { return }
            if msg.kind == "ok" && msg.topic != topic { cb(false, "对端未确认主题"); return }
            cb(msg.kind == "ok", msg.text)
        case "accepted":
            if pending[id] != nil { record("对端已接单") }
        case "recover":
            do {
                try validate(msg)
                guard let db, let scope, let ref = msg.parentTaskId,
                      let saved = try db.get(ref, in: scope), acceptingEvent(saved.kind)
                else { throw Problem("对端没有对应记录或未开启相应接单权限") }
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
                guard acceptingEvent(msg.kind) else {
                    throw Problem(msg.kind == "review" ? "对端未开启共享评审" : "对端未开启文本任务")
                }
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
                func reserveEvent() throws {
                    guard !seen.contains(id) else { throw Problem("重复请求") }
                    if let db, let scope {
                        guard try db.put(msg.event, in: scope, pending: false) else { throw Problem("事件已存在") }
                    }
                    seen.insert(id)
                }
                if msg.kind == "review" {
                    try reserveEvent()
                    record("评审 · \(id.uuidString)\n\(msg.text)")
                    send(Packet(id: id, kind: "ok", text: "评审已发布", topic: topic))
                    return
                }
                try quota.consume(quotaProject,topic:topic,action:msg.kind == "ask" ? .ask : .delegate,reserve:reserveEvent)
                busy = true
                record("接单 · \(msg.kind) · \(msg.text)")
                send(Packet(id: id, kind: "accepted", text: "", topic: topic))
                Task { [weak original = link, db, scope] in
                    let run = await runText(msg,context:context)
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

extension Peer {
    func recoveryOverview(for binding: UUID) -> RecoveryOverview? {
        guard binding == bindingID, online, supportsSync, topic != nil, !waitingForTopic,
              !invites.pending else { return nil }
        return RecoveryOverview(inbox,pendingIDs:Set(pendingSync.keys))
    }

    var inbox: [DevInboxItem] {
        let running = runningJob
        let conflicts = syncConflicts
        return jobs.map { job in
            let sync: DevInboxItem.Sync? = conflicts.contains(job.id) ? .conflict :
                (pendingSync[job.id] != nil ? .pending : nil)
            let execution: DevInboxItem.Execution? = running == job.id ? .running :
                (needsReview.contains(job.id) ? .needsReview : nil)
            return DevInboxItem(job:job, sync:sync, execution:execution, waking:waking == job.id,
                                lifecycleReady:lifecycleBinding != nil && supports(job),replaying:replaying.contains(job.id))
        }
    }

    private func resetSync(_ reason: IntakeHistory.Reason) {
        prWindow = nil
        clearIntake(reason)
        remoteBinding = nil
        lifecycleBinding = nil
        bindingID = UUID()
        inboxRevision = UUID()
        syncQueue = DevSync()
        replaying.removeAll()
        pendingSync = [:]
        rejectedSync = []
        inboundConflicts = []
        needsReview = []
    }

    private func flushSync() {
        guard online, supportsSync, let topic, let remoteBinding else { return }
        let attempts = syncQueue.poll(now:uptime)
        // A retry can change the displayed stage without changing pendingSync.
        if !attempts.isEmpty { objectWillChange.send() }
        for attempt in attempts {
            guard pendingSync[attempt.taskID] == attempt.revision,
                  let item = try? job(attempt.taskID),
                  missingCapability(for:item,replay:true) == nil,
                  let payload = try? (item.incoming ? item.executionOnly : item.reviewPacket()).json() else { continue }
            send(Packet(id:attempt.id, kind:item.incoming ? "dev_sync" : "dev_review", text:payload, topic:topic,
                        syncBinding:remoteBinding, syncRevision:attempt.revision,
                        syncNeedsReview:needsReview.contains(item.id)))
        }
    }

    private func receiveSync(_ msg: Packet) {
        guard supportsSync, let topic, let scope, let db else { return }
        switch msg.kind {
        case "dev_sync_end":
            if remoteBinding == msg.id { updateRemoteBinding(nil) }
        case "dev_sync_ready", "dev_sync_bound":
            guard msg.text == scope, msg.kind == "dev_sync_ready" || msg.syncBinding == bindingID else { return }
            updateRemoteBinding(msg.id)
            if msg.kind == "dev_sync_ready" {
                send(Packet(id:bindingID, kind:"dev_sync_bound", text:scope, syncBinding:msg.id))
            }
            flushSync()
        case "dev_sync", "dev_review":
            let review = msg.kind == "dev_review"
            guard !review || supportsLifecycle, msg.topic == topic, msg.syncBinding == bindingID, let remoteBinding,
                  let revision = msg.syncRevision,
                  let snapshot = try? JSONDecoder().decode(DevJob.self,from:Data(msg.text.utf8)),
                  !snapshot.isCodeup || supportsCodeup,
                  snapshot.incoming != review else { return }
            var response = Packet(id:msg.id,kind:"dev_sync_ack",text:snapshot.id.uuidString,topic:topic,
                                  syncBinding:remoteBinding,syncRevision:revision)
            guard let current = try? job(snapshot.id), current.incoming == review,
                  !current.isCodeup || supportsCodeup,
                  let updated = try? (review ? current.receivingReview(snapshot, supportsClarification:supportsClarification,
                                                                      supportsHelp:supportsHelp, supportsPRReview:supportsPRReview, supportsCodeup:supportsCodeup)
                                              : current.mirroring(snapshot, supportsLifecycle:supportsLifecycle,
                                                                  supportsClarification:supportsClarification, supportsHelp:supportsHelp,
                                                                  supportsPRReview:supportsPRReview, supportsCodeup:supportsCodeup)) else {
                if jobs.contains(where: { $0.id == snapshot.id && $0.incoming == review }) {
                    inboundConflicts.insert(snapshot.id)
                    do { try db.recordInboundConflict(snapshot.id,in:scope) }
                    catch {
                        // Leave the peer's attempt outstanding so it will retry.
                        record("同步冲突未能保存，请检查历史库并保留双方记录。")
                        return
                    }
                }
                response.kind = "dev_sync_conflict"
                send(response)
                return
            }
            do { try save(updated,validatedInbound:true) } catch { return }
            if !review && updated.state == .claimed && msg.syncNeedsReview == true { needsReview.insert(current.id) }
            send(response)
        case "dev_sync_ack", "dev_sync_conflict":
            guard msg.topic == topic, msg.syncBinding == bindingID, let id = UUID(uuidString:msg.text),
                  let revision = msg.syncRevision, pendingSync[id] == revision else { return }
            let attempt = DevSync.Attempt(taskID:id,revision:revision,id:msg.id)
            guard syncQueue.matches(attempt) else { return }
            if msg.kind == "dev_sync_conflict" {
                rejectedSync.insert(id)
            } else {
                guard (try? db.acknowledge(id,revision:revision,in:scope)) == true else { return }
                replaying.remove(id)
                pendingSync.removeValue(forKey:id)
                rejectedSync.remove(id)
            }
            // Refill the freed slot immediately. Stale replies and failed durable
            // acknowledgements must not advance the queue.
            if syncQueue.acknowledge(attempt) { flushSync() }
        default: break
        }
    }

    private func offlineUpdate(_ msg: Packet) throws -> String {
        guard trustedMode, let offline, msg.topic == offline.topic,
              ["dev_progress","dev_block","dev_report"].contains(msg.kind) else { throw Problem("请先配对") }
        let fields = try JSONDecoder().decode([String:String].self,from:Data(msg.text.utf8))
        guard let id = UUID(uuidString:fields["taskId"] ?? ""), offline.claimed.contains(id),
              let item = try offline.db.jobs(in:offline.scope).first(where:{ $0.id == id && $0.incoming })
        else { throw Problem("仅可更新断线前本机已领取、没有冲突且无需等待恢复回执的原任务") }
        let changed = try item.changing(msg.kind,fields)
        if changed != item {
            try offline.db.saveJob(changed,replacing:item,in:offline.scope,pending:UUID())
            offlineRevision = UUID()
        }
        return try changed.queuedJSON()
    }

    private func job(_ id: UUID) throws -> DevJob {
        guard let item = jobs.first(where: { $0.id == id }) else { throw Problem("当前主题没有该开发单") }
        return item
    }

    private func save(_ item: DevJob, enqueue: Bool = false, validatedInbound: Bool = false) throws {
        guard let db, let scope else { throw Problem("请绑定共享主题") }
        let receivedConflict = inboundConflicts.contains(item.id)
        if enqueue || (receivedConflict && !validatedInbound) { try checkEdits(item.id) }
        let old = jobs.first { $0.id == item.id }
        if old == item && !receivedConflict { return }
        let revision = supportsSync && enqueue ? UUID() : nil
        do {
            if receivedConflict, let old {
                try db.reconcileInbound(item,replacing:old,in:scope)
                inboundConflicts.remove(item.id)
            } else {
                try db.saveJob(item, replacing:old, in:scope, pending:revision)
            }
        } catch {
            jobs = try db.jobs(in:scope)
            throw error
        }
        if item.state != .sending && refusedOffers.contains(item.id) { refusedOffers.remove(item.id) }
        if prReminder?.task == item.id { prReminder = nil }
        // A clarification is not evidence that an interrupted session resumed.
        if old?.state != item.state || old?.progress != item.progress { needsReview.remove(item.id) }
        if let revision {
            pendingSync[item.id] = revision
            syncQueue.enqueue(taskID:item.id,revision:revision)
        }
        if let index = jobs.firstIndex(where: { $0.id == item.id }) {
            jobs[index] = item
        } else {
            jobs.insert(item, at:0)
        }
    }

    private func validateDecision(_ item: DevJob, binding: UUID) throws {
        guard online, binding == lifecycleBinding, !invites.pending, !syncBlocksEdits(item.id),
              supports(item), try job(item.id) == item else { throw Problem("连接、主题或原单已变化，请重新核对") }
    }

    func codeupReviewArguments(_ item: DevJob, binding: UUID) throws -> String {
        try validateDecision(item,binding:binding)
        guard let review = CodeupReview(item) else { throw Problem("请核对待验收的 Codeup 原单") }
        return review.arguments
    }

    @discardableResult
    func clarify(_ action: String, job item: DevJob, binding: UUID, questionId: UUID, text: String) throws -> DevJob {
        try validateDecision(item,binding:binding)
        guard supportsClarification, waking != item.id else { throw Problem("请核对双方澄清能力并等待自动会话结束") }
        let updated = try item.clarifying(action,questionId:questionId,text:text)
        guard supports(updated) else { throw Problem("原单求助需双方升级到支持求助的版本") }
        try save(updated,enqueue:true)
        flushSync()
        return updated
    }

    func usedHelpDraft(job item: DevJob, binding: UUID) throws -> Bool {
        try validateDecision(item,binding:binding)
        guard let db, let scope else { throw Problem("请核对原主题") }
        return try db.usedHelpDraft(item,in:scope)
    }

    // Only a local button can request a draft. Pass just the approved help text
    // to a tool-free session and return the draft to the reviewer, never to sync.
    func draftHelp(job item: DevJob, binding: UUID,
                   generate: @Sendable (String) async throws -> String = { text in
                       let run = await Task.detached { Codex.execute(kind:"help",text:text) }.value
                       guard run.ok else { throw Problem(run.reply) }
                       return run.reply
                   }) async throws -> String {
        try validateDecision(item,binding:binding)
        guard supportsHelp, let request = item.helpToReview, let db, let scope else { throw Problem("当前无法处理求助") }
        guard !checking, !busy, waking == nil else { throw Problem("本机正在处理其他任务") }
        try quota.consume(quotaProject,topic:topic,action:.draft) { try db.reserveHelpDraft(item,in:scope) }
        busy = true
        defer { busy = false }
        let text = try await generate(request.text)
        try validateDecision(item,binding:binding)
        return text.components(separatedBy:.newlines).joined(separator:" ").trimmingCharacters(in:.whitespaces)
    }

    func resolveHelp(job item: DevJob, binding: UUID, advice: String?) throws {
        try validateDecision(item,binding:binding)
        guard supportsHelp, let request = item.helpToReview else { throw Problem("当前没有待处理的求助") }
        let changed = try item.resolvingHelp(questionId:request.questionId,advice:advice)
        try save(changed,enqueue:true)
        flushSync()
    }

    enum PRAction {
        case request(DevPRReview)
        case respond(DevPRReply, reviewedSHA: String)
    }

    @discardableResult
    func reviewPR(_ action: PRAction, job item: DevJob, binding: UUID) throws -> DevJob {
        try validateDecision(item,binding:binding)
        guard supportsPRReview, waking != item.id else { throw Problem("请核对双方 PR 评审能力和本机会话") }
        let updated: DevJob
        switch action {
        case .request(let review):
            updated = try item.requestingReview(review)
            // A worker may have restored a snapshot taken before the acknowledged review.
            if updated == item, pendingSync[item.id] == nil {
                guard let db, let scope else { throw Problem("请核对原主题") }
                let revision = try db.queuePendingReview(item,in:scope)
                enqueueReplay(item.id,revision:revision)
                return item
            }
        case .respond(let reply,let sha): updated = try item.respondingToReview(reply,reviewedSHA:sha)
        }
        try save(updated,enqueue:true)
        flushSync()
        return updated
    }

    struct PRRecheck: Identifiable {
        let job: DevJob
        let topic: Topic
        let binding: UUID
        var id: UUID { binding }
    }

    var prRecheck: PRRecheck? {
        guard let reminder = prReminder, reminder.scope == scope, let topic, let binding = lifecycleBinding,
              online, trustedMode, !invites.pending, !syncBlocksEdits(reminder.task),
              let item = jobs.first(where:{ $0.id == reminder.task }), supports(item),
              item.state == .submitted, item.permits(.accept), item.headSHA == reminder.sha,
              (item.prReplies?.count ?? 0) == reminder.replies else { return nil }
        return PRRecheck(job:item,topic:topic,binding:binding)
    }

    func dismissPRRecheck(_ target: PRRecheck) {
        guard target.binding == lifecycleBinding, prReminder?.task == target.job.id else { return }
        prReminder = nil
    }

    func openPRWindow(_ id: UUID, job: DevJob, binding: UUID) {
        guard job.state == .submitted, job.permits(.accept),
              (try? validateDecision(job,binding:binding)) != nil else { return }
        prWindow = (id,binding,job)
        if prReminder?.task == job.id { prReminder = nil }
    }

    func closePRWindow(_ id: UUID) {
        if prWindow?.id == id { prWindow = nil }
    }

    // A first page can arrive after disconnect. Do not start another page
    // or the final metadata request on behalf of the old binding.
    private func boundPRReader(_ read: @escaping GitHubPR.Reader) -> GitHubPR.Reader {
        { request,resource in
            try Task.checkCancellation()
            do {
                try await self.validateDecision(request.job,binding:request.binding)
            } catch let problem as Problem where resource != .metadata {
                throw GitHubCI.PreflightFailure(problem:problem)
            }
            return try await read(request,resource)
        }
    }

    // The first read is for inspection only. A second, uncached read is required
    // for the GitHub acceptance button, even if the first response was recent.
    func checkPR(_ request: GitHubPR, read: @escaping GitHubPR.Reader = GitHubPR.read) async throws -> GitHubPR.Checked {
        try Task.checkCancellation()
        try validateDecision(request.job,binding:request.binding)
        let checked = try await request.inspect(final:false,read:boundPRReader(read))
        try Task.checkCancellation()
        try validateDecision(request.job,binding:request.binding)
        return checked
    }

    func acceptPR(_ checked: GitHubPR.Checked, read: @escaping GitHubPR.Reader = GitHubPR.read) async throws {
        try Task.checkCancellation()
        try validateDecision(checked.request.job,binding:checked.request.binding)
        guard checked.ci.state.allowsReview else { throw Problem("请先处理 CI 状态并重新核对。") }
        let latest = try await checked.request.inspect(final:true,read:boundPRReader(read))
        try Task.checkCancellation()
        try validateDecision(checked.request.job,binding:checked.request.binding)
        guard latest.baseSHA == checked.baseSHA else {
            throw Problem("目标分支的基准提交已变化，请重新核对差异和测试。")
        }
        guard latest.ci == checked.ci else {
            throw GitHubPR.CIChanged(latest:latest)
        }
        try confirmLifecycle(.accept,job:checked.request.job,binding:checked.request.binding)
    }

    func confirmLifecycle(_ action: DevLifecycle.Action, job item: DevJob, binding: UUID, note: String = "") throws {
        try validateDecision(item,binding:binding)
        let updated = try item.applying(action, note:note, executing:waking == item.id)
        try save(updated, enqueue:true)
        flushSync()
    }

    // The member window and the loopback tests use the same selection and confirmation.
    struct SavedResend: Identifiable, Equatable {
        let job: DevJob
        let target: DevPlan.Target
        var id: UUID { job.id }
        var title: String { job.pendingPRReview == nil ? "重发原决定" : "补发原评审" }
    }

    func savedResend(for item: DevJob, topic: Topic) -> SavedResend? {
        guard let target = planTarget, target.topic == topic, supports(item),
              !item.incoming, pendingSync[item.id] == nil, !syncBlocksEdits(item.id),
              item.canResendDecision || (supportsPRReview && item.pendingPRReview != nil && waking != item.id),
              jobs.contains(item) else { return nil }
        return SavedResend(job:item,target:target)
    }

    func confirmResend(_ saved: SavedResend) throws {
        guard savedResend(for:saved.job,topic:saved.target.topic) == saved else {
            throw Problem("成员、原单或同步状态已变化，请重新核对")
        }
        if let review = saved.job.pendingPRReview {
            try reviewPR(.request(review),job:saved.job,binding:saved.target.binding)
        } else {
            try resendDecision(saved.job,to:saved.target)
        }
    }

    // Local confirmation only. Reuse the review channel and its exact ACK
    // checks without applying a lifecycle action or starting project work.
    func resendDecision(_ item: DevJob, to target: DevPlan.Target) throws {
        guard target == planTarget, let db else { throw Problem("成员或主题已变化，请重新核对") }
        try validateDecision(item,binding:target.binding)
        guard pendingSync[item.id] == nil else { throw Problem("请等待原决定的回执") }
        let revision = try db.queueSavedDecision(item,in:target.scope)
        enqueueReplay(item.id,revision:revision)
    }

    private func enqueueReplay(_ id: UUID, revision: UUID) {
        replaying.insert(id)
        pendingSync[id] = revision
        syncQueue.enqueue(taskID:id,revision:revision)
        flushSync()
    }

    private func updateLocal(_ item: DevJob) throws {
        try checkProvider(item)
        guard supports(item) else { throw Problem("此单需双方升级并使用可信连接") }
        try save(item, enqueue:true)
        if supportsSync { flushSync() }
        else if online, supportsDevelopment {
            send(Packet(id:UUID(), kind:"dev_update", text:try item.wireJSON(supportsProgress:supportsProgress), topic:topic))
        }
    }

    func decide(_ item: DevJob, approve: Bool, binding: UUID) throws {
        // A remote rebind can reload the exact same job. Never accept a click
        // from the old view. A fresh rejection can still withdraw approval.
        guard online, binding == inboxRevision, try job(item.id) == item else {
            throw Problem("主题绑定或原单已变化，请重新查看开发单")
        }
        if approve { try requireClaimReady() }
        try updateLocal(item.changing(approve ? "approve" : "reject"))
    }

    private func requireClaimReady() throws {
        guard wakeBinding != nil else {
            throw Problem("请先处理主题邀请并等待双方绑定同一主题，再批准或领取开发单")
        }
    }

    var planTarget: DevPlan.Target? {
        guard online, trustedMode, supportsDevelopment, !invites.pending,
              let binding = lifecycleBinding, let scope, let topic else { return nil }
        return .init(member:member,topic:topic,scope:scope,binding:binding,alias:memberAlias)
    }

    func renameMember(_ name: String, target: DevPlan.Target) throws {
        guard target == planTarget, let db else { throw Problem("可信连接已变化，请重新选择成员") }
        memberAlias = try db.setAlias(name,for:deviceID)
    }

    func assign(to target: DevPlan.Target, plan: DevPlan, repository: String, text: String,
                replacing source: DevPlan.Child? = nil,
                reply: @escaping (Bool,String) -> Void) throws {
        guard target == planTarget, target.topic == plan.topic, let db else {
            throw Problem("可信连接或主题已变化，请重新选择成员")
        }
        guard pending.isEmpty else { throw Problem("请等待该成员的上次回执") }
        let item = try DevJob(request:["repository":repository,"text":text])
        try checkProvider(item)
        try db.addChild(item,to:plan,target:target,replacing:source)
        jobs.insert(item,at:0)
        try sendDevelopment(item,offer:true,id:UUID(),topic:target.topic,reply:reply)
    }

    // Capture a single pinned connection after the folder chooser returns.
    // No bridge request, cross-member lookup or suspension before writing.
    func exportMemberInbox(_ target: DevPlan.Target, request: MemberInboxExport.Request = .start,
                           to folder: URL) throws -> MemberInboxExport {
        try prepareMemberInbox(target,request:request).save(in:folder)
    }

    func prepareMemberInbox(_ target: DevPlan.Target, request: MemberInboxExport.Request) throws -> MemberInboxPayload {
        let side: MemberInboxExport.Side
        let round: UUID
        switch request {
        case .reply(let number):
            guard member == 1 else { throw Problem("请在主连接上填写收到的核对轮次") }
            guard let parsed = MemberInboxExport.parseRound(number) else {
                throw Problem("请粘贴对方提供的本轮 UUID，不要输入邀请码或设备密钥")
            }
            side = .participant
            round = parsed
        case .start:
            side = .coordinator
            round = UUID()
        }
        guard DevPlan.members.contains(member), target == planTarget, let tags = try inboxTags(round:round) else {
            throw Problem("成员连接或主题已变化，请重新打开该成员的开发单")
        }
        return try MemberInboxPayload(side:side,topic:target.topic,tags:tags,items:inbox,
                                      pending:Set(pendingSync.keys),conflicts:syncConflicts)
    }

    private func inboxTags(round: UUID) throws -> InboxTags? {
        guard supportsSync, let remoteBinding, let scope else { return nil }
        // Both sides know the two fresh binding IDs in opposite order.
        let ids = [bindingID.uuidString,remoteBinding.uuidString].sorted()
        let context = (["CodexTeam/inbox/1",round.uuidString,scope] + ids).joined(separator:"|")
        let pair = SHA256.hash(data:Data(context.utf8)).map { String(format:"%02x",$0) }.joined()
        // The round and binding are public to the participants. Keep the key
        // for comparing potentially guessable text local to the trusted peers.
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial:SymmetricKey(data:secret),
                                         salt:Data(pair.utf8),info:Data("CodexTeam/inbox/delivery/1".utf8),
                                         outputByteCount:32)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        var result: [UUID:InboxTags.Delivery] = [:]
        for job in jobs where job.state == .submitted {
            let id = job.id.uuidString
            let fields = try job.deliveryFields()
            func tag(_ kind: String, _ rows: [[String]]) throws -> String {
                let data = try encoder.encode([[id,kind]] + rows)
                return HMAC<SHA256>.authenticationCode(for:data,using:key).map { String(format:"%02x",$0) }.joined()
            }
            result[job.id] = try .init(delivery:tag("delivery",fields.current),reviews:tag("reviews",fields.history))
        }
        return InboxTags(round:round,pair:pair,deliveries:result)
    }

    private func developmentCall(_ msg: Packet, reply: @escaping (Bool,String) -> Void) throws {
        guard let topic else { throw Problem("请先绑定项目和主题") }
        let fields = try JSONDecoder().decode([String:String].self, from:Data(msg.text.utf8))
        if msg.kind == "dev_sync_status" {
            struct Status: Encodable {
                let state: String
                let revision: UUID
                let pending, conflicts, overlap: Int
                let pairTag: String?
                let deliveries: [String:InboxTags.Delivery]?
            }
            let conflicts = syncConflicts
            let state = !trustedMode ? "invitation" : !supportsSync ? "unsupported" :
                waitingForTopic ? "waiting" : "ready"
            var tags: InboxTags?
            if let raw = fields["roundId"] {
                guard let round = UUID(uuidString:raw) else { throw Problem("核对轮次须为 UUID") }
                tags = try inboxTags(round:round)
            }
            let status = Status(state:state,revision:inboxRevision,pending:pendingSync.count,
                                conflicts:conflicts.count,overlap:conflicts.intersection(pendingSync.keys).count,
                                pairTag:tags?.pair,deliveries:tags?.scopedDeliveries)
            reply(true,String(decoding:try JSONEncoder().encode(status),as:UTF8.self))
            return
        }
        if msg.kind == "dev_list" {
            guard let filter = DevInboxItem.Filter(rawValue:fields["filter"] ?? "all") else {
                throw Problem("开发单筛选须为 all、attention、sync 或 closed")
            }
            let list = inbox.filter { $0.matches(filter) }.map(\.summary)
            reply(true,String(decoding:try JSONEncoder().encode(list),as:UTF8.self))
            return
        }
        let item: DevJob
        if msg.kind == "dev_submit" {
            item = try DevJob(request:fields)
            try checkProvider(item)
            if let existing = jobs.first(where: { $0.id == item.id }) {
                guard !existing.incoming, existing.repository == item.repository, existing.text == item.text else {
                    throw Problem("开发单 ID 冲突")
                }
                if existing.state != .sending {
                    reply(true,try pendingSync[existing.id] == nil ? existing.json() : existing.queuedJSON())
                    return
                }
            }
        } else {
            guard let id = UUID(uuidString:fields["taskId"] ?? "") else { throw Problem("缺少有效 taskId") }
            item = try job(id)
            try checkProvider(item)
            if msg.kind == "dev_request_changes" || msg.kind == "dev_respond_review" {
                guard let binding = lifecycleBinding, supportsPRReview else { throw Problem("PR 评审需双方升级并确认同一可信主题") }
                guard let reviewId = UUID(uuidString:fields["reviewId"] ?? ""),
                      let base = fields["reviewedSHA"], let text = fields["text"] else {
                    throw Problem("请提供评审 UUID、原提交 SHA 及说明")
                }
                let action: PRAction
                if msg.kind == "dev_request_changes" {
                    guard fields["headSHA"] == nil, fields["tests"] == nil else { throw Problem("仅接单人可回传修复") }
                    action = .request(DevPRReview(reviewId:reviewId,reviewedSHA:base,text:text))
                } else {
                    let delivery: DevPRDelivery?
                    switch (fields["headSHA"],fields["tests"]) {
                    case (nil,nil): delivery = nil
                    case (let sha?,let tests?): delivery = DevPRDelivery(headSHA:sha,tests:tests)
                    default: throw Problem("修复提交和测试摘要须同时提供")
                    }
                    action = .respond(DevPRReply(reviewId:reviewId,text:text,delivery:delivery),reviewedSHA:base)
                }
                let changed = try reviewPR(action,job:item,binding:binding)
                reply(true,try pendingSync[id] == nil ? changed.json() : changed.queuedJSON())
                return
            }
            if ["dev_clarify","dev_answer","dev_request_help"].contains(msg.kind) {
                guard let binding = lifecycleBinding, supportsClarification else { throw Problem("澄清需双方升级并确认同一可信主题") }
                guard let questionId = UUID(uuidString:fields["questionId"] ?? ""), let text = fields["text"]
                else { throw Problem("请提供问题 UUID 和可共享正文") }
                let changed = try clarify(msg.kind,job:item,binding:binding,questionId:questionId,text:text)
                reply(true,try pendingSync[id] == nil ? changed.json() : changed.queuedJSON())
                return
            }
            if ["dev_claim","dev_progress","dev_report","dev_block"].contains(msg.kind) {
                if msg.kind == "dev_claim" {
                    try requireClaimReady()
                    if let revision = fields["wakeRevision"], revision != inboxRevision.uuidString {
                        throw Problem("唤醒时的主题绑定已变化，请核对原单后手动领取")
                    }
                }
                try checkEdits(id)
                guard supports(item) else { throw Problem("此单需双方升级并使用可信连接") }
                let changed = try item.changing(msg.kind,fields)
                if changed != item {
                    if msg.kind == "dev_progress" && !supportsProgress { try save(changed) }
                    else { try updateLocal(changed) }
                }
                reply(true,try pendingSync[changed.id] == nil ? changed.json() : changed.queuedJSON())
                return
            }
            guard msg.kind == "dev_status" else { throw Problem("不支持的开发单操作") }
            if item.incoming {
                reply(true,try pendingSync[item.id] == nil ? item.json() : item.queuedJSON())
                return
            }
        }
        guard !invites.pending else { throw Problem("请先处理主题邀请") }
        guard supportsDevelopment else { throw Problem("请先将对端升级至支持开发单的版本") }
        guard pending.isEmpty else { throw Problem("请等待上次回执") }
        let offer = msg.kind == "dev_submit"
        if offer { try save(item) }
        try sendDevelopment(item,offer:offer,id:msg.id,topic:topic,reply:reply)
    }

    private func sendDevelopment(_ item: DevJob, offer: Bool, id: UUID, topic: Topic,
                                 reply: @escaping (Bool,String) -> Void) throws {
        let request = Packet(id:id,kind:offer ? "dev_offer":"dev_query",
                             text:offer ? try item.json() : item.id.uuidString,topic:topic)
        let revision = inboxRevision
        if offer { refusedOffers.remove(item.id) }
        // Only a fresh status check on the same trusted binding may reconcile.
        // A legacy peer might not echo the complete progress.
        let check = !offer && supportsProgress && inboundConflicts.contains(item.id) ? lifecycleBinding : nil
        pending[id] = { [weak self] ok, text in
            if let self, offer, !ok, text == "对端未开启新开发单",
               self.inboxRevision == revision, self.topic == topic,
               self.jobs.contains(where: { $0.id == item.id && !$0.incoming && $0.state == .sending }) {
                self.refusedOffers.insert(item.id)
            }
            guard let self, ok, self.topic == topic else {
                reply(false,"taskId=\(item.id) · \(text)")
                return
            }
            do {
                try self.checkProvider(item)
                let remote = try JSONDecoder().decode(DevJob.self,from:Data(text.utf8))
                let updated = try self.job(item.id).mirroring(remote, supportsProgress:self.supportsProgress,
                                                            supportsLifecycle:self.supportsLifecycle, supportsClarification:self.supportsClarification,
                                                            supportsHelp:self.supportsHelp, supportsPRReview:self.supportsPRReview,
                                                            supportsCodeup:self.supportsCodeup)
                try self.save(updated,validatedInbound:check != nil && check == self.lifecycleBinding)
                reply(true,try self.pendingSync[updated.id] == nil ? updated.json() : updated.queuedJSON())
            } catch { reply(false,"taskId=\(item.id) · \(error.localizedDescription)") }
        }
        send(request)
        DispatchQueue.main.asyncAfter(deadline:.now()+12) { [weak self] in
            self?.pending.removeValue(forKey:id)?(false,"结果未知，请按原 taskId 查询")
        }
    }

    private func receiveDevelopment(_ msg: Packet) {
        do {
            try validate(msg)
            guard supportsDevelopment, let topic else { throw Problem("请先绑定共享主题") }
            let item: DevJob
            switch msg.kind {
            case "dev_update":
                guard !supportsSync else { return }
                let update = try JSONDecoder().decode(DevJob.self,from:Data(msg.text.utf8))
                try save(job(update.id).mirroring(update, supportsProgress:supportsProgress))
                return
            case "dev_query":
                guard let id = UUID(uuidString:msg.text), try job(id).incoming else { throw Problem("没有该接单记录") }
                item = try job(id)
                try checkProvider(item)
            case "dev_offer":
                guard !invites.pending else { throw Problem("对端正在确认主题") }
                let offer = try JSONDecoder().decode(DevJob.self,from:Data(msg.text.utf8)).received()
                try checkProvider(offer)
                if let existing = jobs.first(where: { $0.id == offer.id }) {
                    guard existing.incoming, existing.repository == offer.repository, existing.text == offer.text else {
                        throw Problem("开发单 ID 冲突")
                    }
                    item = existing
                } else {
                    guard accepting(.development) else { throw Problem("对端未开启新开发单") }
                    guard jobs.filter({ $0.incoming && $0.state == .pending }).count < 20 else {
                        throw Problem("对端待批准开发单已满")
                    }
                    item = offer
                    try save(item, enqueue:true)
                    record("收到开发单 · \(item.repository) · 请在「开发单」中审核")
                }
            default: return
            }
            let payload = try item.wireJSON(supportsProgress:supportsProgress, supportsLifecycle:supportsLifecycle,
                                            supportsClarification:supportsClarification, supportsHelp:supportsHelp,
                                            supportsPRReview:supportsPRReview, supportsCodeup:supportsCodeup)
            send(Packet(id:msg.id,kind:"ok",text:payload,topic:topic))
        } catch {
            if msg.kind != "dev_update" { send(Packet(id:msg.id,kind:"error",text:error.localizedDescription)) }
        }
    }
}

extension Peer {
#if OFFLINE_WAKE
    private var wakePreferences: OfflineWakePreferences { .shared }
#else
    private var wakePreferences: UserDefaults { .standard }
#endif

    private func wakeKey(_ field: String) -> String {
        "CodexTeam.wake.\(scope ?? "").\(field)"
    }

    func savedDirectory(_ job: DevJob) -> URL? {
        guard scope != nil, let path = wakePreferences.string(forKey:wakeKey(job.repository)) else { return nil }
        return URL(fileURLWithPath:path, isDirectory:true)
    }

    func sessionURL(_ job: DevJob) -> URL? {
        guard scope != nil, job.incoming,
              let value = wakePreferences.string(forKey:wakeKey(job.id.uuidString)),
              let id = UUID(uuidString:value) else { return nil }
        return URL(string:"codex://threads/" + id.uuidString.lowercased())
    }

    func stopWake() {
        wakeCancelled = true
        if let process = wakeProcess, process.isRunning { process.terminate() }
    }

    // The same topic and job can return after a rebind. A repository inspection
    // belongs to the original binding, including the remote side on sync peers.
    var wakeBinding: UUID? {
        guard online, topic != nil, !waitingForTopic, !invites.pending else { return nil }
        return inboxRevision
    }

    func checkWakeBinding(_ binding: UUID) throws {
        guard binding == wakeBinding else { throw Problem("主题绑定已变化或尚未就绪，请重新检查仓库并确认启动") }
    }

    func approveAndWake(_ plan: ProjectWake, binding: UUID, executable: String) async throws {
        try checkWakeBinding(binding)
        let item = plan.job
        try checkEdits(item.id)
        guard waking == nil, online, !invites.pending, topic == plan.topic,
              let scope, let connection = link, try job(item.id) == item else {
            throw Problem("请核对当前连接、开发单和正在运行的会话")
        }
        guard let cli = Codex.path else { throw Problem("找不到 Codex CLI") }
        wakeCancelled = false
        waking = item.id
        defer { waking = nil; wakeProcess = nil }
        let network = try await Task.detached {
            let network = try Codex.network()
            _ = try Codex.check(network)
            try plan.recheck()
            return network
        }.value
        try checkWakeBinding(binding)
        guard !wakeCancelled, link === connection, self.scope == scope, topic == plan.topic else {
            throw Problem("连接或主题已变化，请重新确认")
        }
        let process = try plan.process(cli:cli, executable:executable, network:network, revision:binding)
        let output = Pipe()
        process.standardOutput = output
        let threadKey = wakeKey(item.id.uuidString)
        try decide(item,approve:true,binding:binding)
        do {
            try await Task.detached { try plan.prepareBranch() }.value
            guard binding == wakeBinding, !wakeCancelled, link === connection, self.scope == scope, !syncBlocksEdits(item.id),
                  try job(item.id).state == .approved else {
                throw Problem("连接或开发单已变化，请检查本机任务分支")
            }
            wakePreferences.set(plan.directory.path, forKey:wakeKey(item.repository))
            try process.run()
            wakeProcess = process
            wakeNotes[item.id] = "已启动，等待项目会话领取"
            let watchdog = Task {
                try await Task.sleep(for:.seconds(120))
                if self.scope == scope && self.jobs.first(where:{ $0.id == item.id })?.state == .approved {
                    self.stopWake()
                }
                try await Task.sleep(for:.seconds(1680))
                self.stopWake()
            }
            defer { watchdog.cancel() }
            var completed = false
            var thread: UUID?
            for try await line in output.fileHandleForReading.bytes.lines {
                guard let event = try? JSONSerialization.jsonObject(with:Data(line.utf8)) as? [String:Any],
                      let type = event["type"] as? String else { continue }
                if type == "thread.started", thread == nil, let raw = event["thread_id"] as? String,
                   let id = UUID(uuidString:raw) {
                    thread = id
                    wakePreferences.set(id.uuidString, forKey:threadKey)
                    if self.scope == scope { wakeNotes[item.id] = "项目会话已启动" }
                }
                if type == "turn.completed" { completed = true }
                if type == "turn.failed" { completed = false }
            }
            await Task.detached { process.waitUntilExit() }.value
            guard self.scope == scope else { return }
            guard try job(item.id).state != .approved else { throw Problem("会话未领取，请核对分支并手动领取") }
            guard !wakeCancelled, completed, process.terminationStatus == 0 else { throw Problem("会话已停止，请核对改动并继续处理") }
            wakeNotes[item.id] = "本轮已结束，请核对改动和测试。发布需本人另行授权。"
        } catch {
            stopWake()
            if self.scope == scope {
                wakeNotes[item.id] = (error as? Problem)?.localizedDescription ?? "唤醒中断，请检查任务分支和本机会话"
            }
            throw error
        }
    }
}
