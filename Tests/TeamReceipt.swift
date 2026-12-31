import CryptoKit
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
    let reconnects: [TeamSession.Phase]
    let ackResponders: [Int] // coordinator's verified replies, or just this member's own slot
    let jobs: [Job]  // insertion order, including both handoffs
    let pending: Int
    let exitCheck: ExitCheck
    let summary: Summary?

    func validate() throws {
        guard version == AppVersion.version, build == AppVersion.build,
              ["local","bonjour","lan"].contains(mode), (2...4).contains(count), (0...count).contains(slot)
        else { throw Problem("待验 · 构建、模式或角色无效") }
        guard reconnects == TeamSession.Phase.expected(count:count,slot:slot)
        else { throw Problem("待验 · 重连启动会话的复核阶段与角色不符") }
        let interrupted = TeamSession.Phase.acceptance.member(count:count)
        let expected = (1...count).filter { $0 != interrupted && (slot == 0 || slot == $0) }
        guard ackResponders == expected else { throw Problem("待验 · 验收回执中断期间的响应成员与角色不符") }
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

    private static func checkedRound(in folder: URL) throws -> ([TeamReceipt], Summary) {
        let records = try load(in:folder,maximumRoles:5).sorted { $0.slot < $1.slot }
        let first = records[0]
        guard records.allSatisfy({ $0.run == first.run && $0.count == first.count && $0.mode == first.mode })
        else { throw Problem("待验 · 混用了不同轮次、人数或模式的记录") }
        try requireRoles(records,by:\.slot,expected:Array(0...first.count)) {
            $0 == 0 ? "协调者" : "成员 \($0)"
        }
        let host = records[0]
        guard let summary = host.summary else { throw Problem("待验 · 协调者记录缺少汇总") }
        guard records.dropFirst().flatMap(\.ackResponders) == host.ackResponders
        else { throw Problem("待验 · 响应成员与协调者记录不一致") }
        var differences = [String]()
        for member in records.dropFirst() {
            let steps = host.jobs.indices.filter { host.jobs[$0].member == member.slot }
            guard steps.count == member.jobs.count else { throw Problem("待验 · 成员单据数量与协调者不符") }
            // The first count jobs are initial assignments, followed by two handoffs.
            let phases = zip(steps,member.jobs).compactMap { index, job -> String? in
                guard host.jobs[index] != job else { return nil }
                return index < host.count ? "初次分派" : "第 \(index - host.count + 1) 次交接"
            }
            if !phases.isEmpty {
                differences.append("成员 \(member.slot) 与协调者记录不一致（" + phases.joined(separator:"、") + "）")
            }
        }
        if !differences.isEmpty { throw Problem("待验 · " + differences.joined(separator:" · ")) }
        return (records,summary)
    }

    private var responseReport: String {
        "验收回执中断期间 · 成员 " + ackResponders.map(String.init).joined(separator:"、") + " 的响应记录与协调者一致"
    }

    static func verify(in folder: URL, savingTo destination: String? = nil) throws -> String {
        let (records,summary) = try checkedRound(in:folder)
        let host = records[0]
        if let destination { try saveCopies(records,to:destination) }
        let kind = host.mode == "lan" ? "多机局域网记录一致 · 现场仍需人工核对"
            : (host.mode == "bonjour" ? "同机 Bonjour " : "本机回环") + "记录一致 · 多机待验"
        return "\(kind) · 构建 \(host.build) · 轮次 \(host.run.uuidString) · \(host.count) 名成员 · 启动会话 \(summary.distinctBoots)\n"
            + "交接 \(summary.handoff.joined(separator:" → ")) · 回执前后 \(summary.beforeACK)/\(host.count) → \(summary.afterACK)/\(host.count) · 已归档 · 成员 \(summary.departed) 退出 · 保留 \(summary.retained.count) 条连接\n"
            + "重连启动会话复核 · 进度补发与验收回执两端记录一致\n" + host.responseReport
    }

    // A complete LAN exercise still uses simulated jobs. Never infer a field
    // result, device identity or project delivery from these unsigned files.
    static func fieldChecklist(in folder: URL?) throws -> String {
        let exercise: String
        if let folder {
            let (records,summary) = try checkedRound(in:folder)
            let host = records[0]
            let mode = host.mode == "lan" ? "多机局域网" : host.mode == "bonjour" ? "同机 Bonjour" : "本机回环"
            let next = host.mode == "lan" ? "请当面核实设备与各端结果" : "仍需跨机演练"
            // checkedRound orders the full set by slot. Names and directory
            // order must not change the comparison code for a copied set.
            var code = ""
            if host.mode == "lan" {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let digest = SHA256.hash(data:try encoder.encode(records))
                let tag = digest.prefix(16).map { String(format:"%02x",$0) }.joined()
                code = "\n演练核对码 lan1-\(host.build)-\(records.count)-\(tag)"
            }
            exercise = """
            \(mode) · \(records.count) 份角色记录一致 · 启动会话 \(summary.distinctBoots) · \(next)
            模拟单回执前后 \(summary.beforeACK)/\(host.count) → \(summary.afterACK)/\(host.count) · 成员 \(summary.departed) 退出后保留 \(summary.retained.count) 条连接
            \(host.responseReport)\(code)
            模拟中断后已核对两次启动会话，实际断网仍待验。
            """
        } else {
            exercise = "未载入多人记录。用菜单 1 和 2 跨机演练，收齐同一轮全部 JSON 后再选 6。"
        }
        return """
        # Codex Team 现场核对清单

        验收程序 \(AppVersion.version)（构建 \(AppVersion.build)） · 日期 ____ · 项目代号 ____ · 复核人代号 ____

        \(exercise)

        演练记录未签名，只反映模拟流程。现场各项均待验。请在内部副本逐项填写结论和脱敏记录号，缺少权限或证据时保留待验。

        | 现场项目 | 需核实的记录 | 结论 | 记录号 |
        | --- | --- | --- | --- |
        | 物理设备 | 3–5 人及各自的 Mac、构建与包摘要、各端实际结果 | 待验 | |
        | 项目分工 | 真实任务、领取人、开发与测试结果、交接和关闭回执 | 待验 | |
        | 授权与撤销 | 各成员的项目范围、额度、撤销后拒绝新请求 | 待验 | |
        | 评审与交付 | 原单、差异、评审、修复后提交、验收及两端记录 | 待验 | |
        | GitHub PR | 任务、作者、来源与目标、提交、基准和可见 CI | 待验 | |
        | Codeup MR | 本人权限、任务、作者、分支、源提交及目标基准 | 待验 | |
        | Codeup CI | 对应源版本、检查明细、重跑和验收前复核结果 | 待验 | |
        | 断线恢复 | 实际断网时间、重连前后计数、补发无重复、其他成员可继续 | 待验 | |
        | 成员退出 | 专用配对撤销、其他连接保留、替换设备隔离 | 待验 | |
        | 升级 | 独立备份、旧版到新版、钥匙串与原主题、待同步和评审 | 待验 | |
        | 回退 | 保留新版副本、旧版独立还原、原单与进度、重启接单关闭 | 待验 | |

        发现越权、重复执行或数据回退时停止并记录失败。不要粘贴凭据、私有链接、原始 JSON 或日志。
        """
    }
}

extension TeamReceipt.Job {
    init(member: Int, job: DevJob) {
        self.init(member:member,prefix:String(job.id.uuidString.prefix(8)),state:job.state,
                  accepted:job.accepted == true,closed:job.closed == true)
    }
}
