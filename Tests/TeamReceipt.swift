import Foundation

// Only the standalone exercise exports these fields. Never encode DevJob,
// transport credentials, the boot comparison, or a digest of the database.
struct TeamReceipt: AcceptanceReceipt {
    static let byteLimit = 4096

    struct Job: Codable, Equatable {
        let member: Int
        let prefix: String
        let state: DevJob.State
        let accepted: Bool
        let closed: Bool
    }

    struct Summary: Codable {
        let distinctBoots: Int
        let handoff: [String]
        let beforeACK: Int
        let afterACK: Int
        let archived: Bool
        let departed: Int
        let retained: [Int]
    }

    enum ExitCheck: String, Codable { case replacementIsolated, trustRemoved, bindingRetained }

    var version = AppVersion.version
    var build = AppVersion.build
    let run: UUID
    let mode: String
    let count: Int
    let slot: Int  // 0 is the coordinator
    let jobs: [Job]  // insertion order, including both handoffs
    let pending: Int
    let exitCheck: ExitCheck
    let summary: Summary?

    func validate() throws {
        guard version == AppVersion.version, build == AppVersion.build,
              ["local","bonjour","lan"].contains(mode), (2...4).contains(count), (0...count).contains(slot)
        else { throw Problem("待验 · 构建、模式或角色无效") }
        guard pending == 0, Set(jobs.map(\.prefix)).count == jobs.count,
              jobs.allSatisfy({ $0.closed && $0.accepted == ($0.state == .completed) &&
                  Self.validPrefix($0.prefix) })
        else { throw Problem("待验 · 单号、关闭状态或回执不符") }
        // A member inspecting just their own file must also see exactly the
        // assigned steps, including any handoffs, in the original order.
        let members = Array(1...count) + [2,count == 2 ? 1 : 3]
        let states: [DevJob.State] = [.cancelled] + Array(repeating:.completed,count:count-1) + [.rejected,.completed]
        let steps = members.indices.filter { slot == 0 || members[$0] == slot }
        guard jobs.map(\.member) == steps.map({ members[$0] }),
              jobs.map(\.state) == steps.map({ states[$0] })
        else { throw Problem("待验 · 分派或交接单据的数量、顺序或状态不符") }
        if slot == 0 {
            guard let summary, summary.distinctBoots == (mode == "lan" ? count+1 : 1)
            else { throw Problem("待验 · 模式与系统启动会话数不符") }
            guard summary.handoff == [jobs[0].prefix,jobs[count].prefix,jobs[count+1].prefix],
                  summary.beforeACK == count-1, summary.afterACK == count, summary.archived,
                  exitCheck == .replacementIsolated, summary.departed == count, summary.retained == Array(1..<count)
            else { throw Problem("待验 · 交接、验收回执、归档或退出记录不符") }
        } else {
            guard summary == nil,
                  exitCheck == (slot == count ? .trustRemoved : .bindingRetained)
            else { throw Problem("待验 · 成员单据或退出记录不符") }
        }
    }

    var filename: String {
        let name = slot == 0 ? "coordinator" : "member-\(slot)"
        return "team-\(run.uuidString)-\(name).json"
    }

    var roleDescription: String {
        let role = slot == 0 ? "协调者" : "成员 \(slot)"
        return "\(role) · \(count) 名成员"
    }

    static func verify(in folder: URL, savingTo destination: String? = nil) throws -> String {
        let records = try load(in:folder,maximumRoles:5).sorted { $0.slot < $1.slot }
        let first = records[0]
        guard records.allSatisfy({ $0.run == first.run && $0.count == first.count && $0.mode == first.mode })
        else { throw Problem("待验 · 混用了不同轮次、人数或模式的记录") }
        try requireRoles(records,by:\.slot,expected:Array(0...first.count)) {
            $0 == 0 ? "协调者" : "成员 \($0)"
        }
        let host = records[0]
        guard let summary = host.summary else { throw Problem("待验 · 协调者记录缺少汇总") }
        for member in records.dropFirst() {
            guard member.jobs == host.jobs.filter({ $0.member == member.slot })
            else { throw Problem("待验 · 成员 \(member.slot) 与协调者记录不一致") }
        }
        if let destination { try saveCopies(records,to:destination) }
        let kind = host.mode == "lan" ? "多机局域网记录一致 · 现场仍需人工核对"
            : (host.mode == "bonjour" ? "同机 Bonjour " : "本机回环") + "记录一致 · 多机待验"
        return "\(kind) · 构建 \(host.build) · 轮次 \(host.run.uuidString) · \(host.count) 名成员 · 启动会话 \(summary.distinctBoots)\n"
            + "交接 \(summary.handoff.joined(separator:" → ")) · 回执前后 \(summary.beforeACK)/\(host.count) → \(summary.afterACK)/\(host.count) · 已归档 · 成员 \(summary.departed) 退出 · 保留 \(summary.retained.count) 条连接"
    }
}

extension TeamReceipt.Job {
    init(member: Int, job: DevJob) {
        self.init(member:member,prefix:String(job.id.uuidString.prefix(8)),state:job.state,
                  accepted:job.accepted == true,closed:job.closed == true)
    }
}
