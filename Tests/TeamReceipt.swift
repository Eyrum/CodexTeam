import Darwin
import Foundation

// Only the standalone exercise exports these fields. Never encode DevJob,
// transport credentials, the boot comparison, or a digest of the database.
struct TeamReceipt: Codable {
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

    private func validate() throws {
        guard version == AppVersion.version, build == AppVersion.build,
              ["local","bonjour","lan"].contains(mode), (2...4).contains(count), (0...count).contains(slot)
        else { throw Problem("待验 · 构建、模式或角色无效") }
        guard pending == 0, Set(jobs.map(\.prefix)).count == jobs.count,
              jobs.allSatisfy({ $0.closed && $0.accepted == ($0.state == .completed) &&
                  $0.prefix.utf8.count == 8 && $0.prefix.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) } })
        else { throw Problem("待验 · 单号、关闭状态或回执不符") }
        if slot == 0 {
            guard let summary, summary.distinctBoots == (mode == "lan" ? count+1 : 1)
            else { throw Problem("待验 · 模式与系统启动会话数不符") }
            guard jobs.count == count+2,
                  jobs.map(\.member) == Array(1...count) + [2,count == 2 ? 1 : 3],
                  jobs.map(\.state) == [.cancelled] + Array(repeating:.completed,count:count-1) + [.rejected,.completed],
                  summary.handoff == [jobs[0].prefix,jobs[count].prefix,jobs[count+1].prefix],
                  summary.beforeACK == count-1, summary.afterACK == count, summary.archived,
                  exitCheck == .replacementIsolated, summary.departed == count, summary.retained == Array(1..<count)
            else { throw Problem("待验 · 交接、验收回执、归档或退出记录不符") }
        } else {
            guard summary == nil, !jobs.isEmpty, jobs.allSatisfy({ $0.member == slot }),
                  exitCheck == (slot == count ? .trustRemoved : .bindingRetained)
            else { throw Problem("待验 · 成员单据或退出记录不符") }
        }
    }

    private func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    func save(in folder: URL) throws {
        try validate()
        let name = slot == 0 ? "coordinator" : "member-\(slot)"
        let file = folder.appendingPathComponent("team-\(run.uuidString)-\(name).json")
        do { try encoded().write(to:file,options:.withoutOverwriting) }
        catch { throw Problem("待验 · 无法新建本端记录，请检查目录和权限") }
    }

    private static func read(_ file: URL) throws -> Self {
        let invalid = Problem("待验 · 记录格式无效，请保留原始 JSON 文件")
        let fd = open(file.path,O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw invalid }
        let handle = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd,&info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (1...4096).contains(info.st_size),
              let data = try? handle.read(upToCount:4097), data.count == info.st_size,
              let record = try? JSONDecoder().decode(Self.self,from:data),
              // Reject extra fields, duplicate keys and unrecognized representations.
              try record.encoded() == data else { throw invalid }
        try record.validate()
        return record
    }

    static func verify(in folder: URL) throws -> String {
        let manager = FileManager.default
        guard let properties = try? folder.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey]),
              properties.isDirectory == true, properties.isSymbolicLink == false,
              let items = try? manager.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil)
        else { throw Problem("待验 · 无法读取记录目录") }
        let files = items.filter { $0.pathExtension.lowercased() == "json" }
        guard (3...5).contains(files.count) else { throw Problem("待验 · 请只放入同一轮每个角色各一份的记录") }
        let records = try files.map(read).sorted { $0.slot < $1.slot }
        let host = records[0]
        guard records.allSatisfy({ $0.run == host.run && $0.count == host.count && $0.mode == host.mode })
        else { throw Problem("待验 · 混用了不同轮次、人数或模式的记录") }
        guard records.map(\.slot) == Array(0...host.count), let summary = host.summary
        else { throw Problem("待验 · 缺少角色或角色重复") }
        for member in records.dropFirst() {
            guard member.jobs == host.jobs.filter({ $0.member == member.slot })
            else { throw Problem("待验 · 成员 \(member.slot) 与协调者记录不一致") }
        }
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
