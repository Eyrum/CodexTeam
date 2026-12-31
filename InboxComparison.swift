import Darwin
import Foundation

// The same whitelist and compact representation apply to both export
// and import. Neither reading nor comparison has access to a live Peer.
struct InboxRecord: Decodable, Sendable {
    struct Row: Decodable, Sendable {
        let direction, state: String
        let sync: String?
        let accepted, closed: Bool
        let delivery, reviews: String?
        var progress: String? = nil
        var dialogue: String? = nil
    }

    struct Counts: Equatable, Sendable {
        let total, closed, pending, conflicts, overlap: Int
        var syncing: Int { pending + conflicts - overlap }
    }

    var counts: Counts {
        // Conflict takes precedence in each row. Only the aggregate overlap
        // tells us how many of those rows also await a receipt.
        var closed = 0, pending = overlap, conflicts = 0
        for row in jobs.values {
            if row.closed { closed += 1 }
            if row.sync == "pending" { pending += 1 }
            if row.sync == "conflict" { conflicts += 1 }
        }
        return Counts(total:jobs.count,closed:closed,pending:pending,conflicts:conflicts,overlap:overlap)
    }

    static let version = "CodexTeam.inbox.2"
    static let recoveryVersion = "CodexTeam.inbox.3"
    private static let limit = 1024 * 1024
    private static var invalid: Problem { Problem("记录格式无效，请保留原文件并重新导出") }

    let format: String
    let side: MemberInboxExport.Side
    let round, topic: String
    let pair: String?
    let state: String
    let overlap: Int
    let jobs: [String:Row]

    private static func digest(_ value: String?) -> Bool {
        guard let value, value.utf8.count == 64 else { return false }
        return value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    // Foundation's .sortedKeys can order digit runs numerically on macOS.
    // The Python reader requires lexicographic order, including job keys.
    private static func object(_ fields: [String:Data]) throws -> Data {
        let encoder = JSONEncoder()
        var data = Data("{".utf8)
        for (key,value) in fields.sorted(by:{ $0.key < $1.key }) {
            if data.count > 1 { data.append(UInt8(ascii:",")) }
            data.append(try encoder.encode(key))
            data.append(UInt8(ascii:":"))
            data.append(value)
        }
        data.append(UInt8(ascii:"}"))
        return data
    }

    fileprivate func validateRecovery() throws {
        switch format {
        case Self.version:
            guard jobs.values.allSatisfy({ $0.progress == nil && $0.dialogue == nil })
            else { throw Self.invalid }
        case Self.recoveryVersion:
            guard state == "ready" else { throw Self.invalid }
            guard jobs.values.allSatisfy({ Self.digest($0.progress) && Self.digest($0.dialogue) })
            else { throw Problem("进度或问答核对值无效，请重新导出") }
        default:
            throw Self.invalid
        }
    }

    func encoded() throws -> Data {
        if format == "CodexTeam.inbox.1" { throw Problem("旧文件仅含状态，请双方用构建 48 或更新版本重新导出") }
        try validateRecovery()
        guard Self.digest(round), Self.digest(topic),
              (state == "ready" && Self.digest(pair)) || (state == "waiting" && pair == nil),
              overlap >= 0, overlap <= jobs.values.filter({ $0.sync == "conflict" }).count
        else { throw Self.invalid }
        let encoder = JSONEncoder()
        var rows: [String:Data] = [:]
        for (key,row) in jobs {
            guard Self.digest(key), row.direction == "incoming" || row.direction == "outgoing",
                  row.state != "sending" || row.direction == "outgoing",
                  row.sync == nil || row.sync == "pending" || row.sync == "conflict",
                  DevLifecycle.validReview(state:row.state,accepted:row.accepted,closed:row.closed)
            else { throw Self.invalid }
            var fields = try [
                "direction":encoder.encode(row.direction), "state":encoder.encode(row.state),
                "sync":encoder.encode(row.sync), "accepted":encoder.encode(row.accepted),
                "closed":encoder.encode(row.closed)
            ]
            if format == Self.recoveryVersion {
                fields["progress"] = try encoder.encode(row.progress)
                fields["dialogue"] = try encoder.encode(row.dialogue)
            }
            if state == "ready" && row.state == "submitted" {
                guard Self.digest(row.delivery), Self.digest(row.reviews)
                else { throw Problem("交付或评审核对值无效，请重新导出") }
                fields["delivery"] = try encoder.encode(row.delivery)
                fields["reviews"] = try encoder.encode(row.reviews)
            } else if row.delivery != nil || row.reviews != nil { throw Self.invalid }
            rows[key] = try Self.object(fields)
        }
        let data = try Self.object([
            "format":encoder.encode(format), "side":encoder.encode(side.rawValue), "state":encoder.encode(state),
            "topic":encoder.encode(topic), "round":encoder.encode(round), "pair":encoder.encode(pair),
            "overlap":encoder.encode(overlap), "jobs":Self.object(rows)
        ])
        guard data.count <= Self.limit else { throw Problem("清单超过 1 MiB，请保留原单并人工核对") }
        return data
    }

    static func load(_ file: URL, matching original: Data? = nil) throws -> Self {
        guard file.isFileURL else { throw Self.invalid }
        let fd = open(file.path,O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Problem("无法读取清单，请选择本机原始 JSON 文件") }
        let handle = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd,&info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (1...off_t(limit)).contains(info.st_size),
              let data = try? handle.read(upToCount:limit+1), data.count == info.st_size,
              original == nil || original == data,
              let record = try? JSONDecoder().decode(Self.self,from:data)
        else { throw Self.invalid }
        // Reject duplicate or unknown keys, missing nulls and rewritten files.
        guard try record.encoded() == data else { throw Self.invalid }
        return record
    }

    static func loadSelection(_ file: URL) throws -> Self {
        let access = file.startAccessingSecurityScopedResource()
        defer { if access { file.stopAccessingSecurityScopedResource() } }
        return try load(file)
    }
}

struct InboxComparison: Sendable {
    let total, submitted: Int
    private let countsA, countsB: InboxRecord.Counts
    private let comparedRecovery: Bool
    private(set) var issues: [String]
    var matched: Bool { issues.isEmpty }

    var summary: String {
        guard matched else { return "待核对 · \(issues.count) 项" }
        let prefix = "两份收件箱记录一致 · \(total) 单"
        let delivery = submitted > 0 ? "PR/MR 交付与评审记录一致 \(submitted) 单" : "无 PR/MR 交付"
        if comparedRecovery { return "\(prefix) · 进度和问答记录一致 · \(delivery)" }
        let legacy = submitted > 0 ? delivery : "仅核对状态，" + delivery
        return "\(prefix) · \(legacy) · 未核对进度和问答"
    }

    // Only compare cached counts while typing. Keep all original pair issues.
    func checkingCounts(total: String, closed: String) -> Self {
        func parse(_ text: String) -> Int? {
            let value = text.trimmingCharacters(in:.whitespacesAndNewlines)
            guard value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(value)
        }
        var result = self
        guard let total = parse(total), let closed = parse(closed), closed <= total else {
            result.issues.append("请填写恢复前的总单数和关闭数，均为非负整数，关闭数不能超过总单数。")
            return result
        }
        for (side, counts) in [("A", countsA), ("B", countsB)] {
            if counts.total != total || counts.closed != closed {
                result.issues.append("\(side) 端预期共 \(total) 单、关闭 \(closed) 单，实际共 \(counts.total) 单、关闭 \(counts.closed) 单")
            }
        }
        return result
    }

    init(_ first: InboxRecord, _ second: InboxRecord) throws {
        guard first.side != second.side else { throw Problem("缺少另一端记录，请分别提供 A 和 B") }
        let (a,b) = first.side == .coordinator ? (first,second) : (second,first)
        guard a.format == b.format else { throw Problem("清单版本不同，请双方用同一版本重新导出") }
        try a.validateRecovery()
        try b.validateRecovery()
        comparedRecovery = a.format == InboxRecord.recoveryVersion
        guard a.round == b.round else { throw Problem("核对轮次不同，请双方重新导出") }
        guard a.topic == b.topic else { throw Problem("项目或主题不同，请核对原绑定") }
        let ready = a.state == "ready" && b.state == "ready"
        guard !ready || a.pair == b.pair else { throw Problem("两份记录来自不同绑定，请核对原设备并重新导出") }
        var issues: [String] = []
        for record in [a,b] where record.state != "ready" {
            issues.append("\(record.side.rawValue) 端仍在等待对方绑定")
        }
        for record in [a,b] where record.overlap > 0 {
            issues.append("\(record.side.rawValue) 端有 \(record.overlap) 张冲突单同时待发")
        }
        let keys = Set(a.jobs.keys).union(b.jobs.keys)
        if keys.isEmpty { issues.append("双方均无可核对的开发单") }
        for key in keys.sorted() {
            var reasons: [String] = []
            let left = a.jobs[key], right = b.jobs[key]
            for (side,row) in [("A",left),("B",right)] {
                guard let row else { reasons.append(side + " 端缺单"); continue }
                if let sync = row.sync {
                    reasons.append(side + (sync == "conflict" ? " 端有冲突" : " 端待回执"))
                }
            }
            if let left, let right {
                if left.direction == right.direction { reasons.append("两端方向相同") }
                if left.state != right.state { reasons.append("状态不一致") }
                if left.accepted != right.accepted { reasons.append("验收不一致") }
                if left.closed != right.closed { reasons.append("关闭不一致") }
                if ready, comparedRecovery {
                    if left.progress != right.progress { reasons.append("进度不一致") }
                    if left.dialogue != right.dialogue { reasons.append("问答不一致") }
                }
                if ready, left.state == "submitted", right.state == "submitted" {
                    if left.delivery != right.delivery { reasons.append("交付记录不一致") }
                    if left.reviews != right.reviews { reasons.append("评审记录不一致") }
                }
            }
            if !reasons.isEmpty { issues.append("\(key.prefix(12)) · " + reasons.joined(separator:"、")) }
        }
        countsA = a.counts
        countsB = b.counts
        total = keys.count
        submitted = a.jobs.values.filter { $0.state == "submitted" }.count
        self.issues = issues
    }
}

// Only the exporting window knows which member produced each A record.
// Pin the exact bytes committed by the export, even if a different complete
// A/B pair is subsequently placed at the same paths.
struct InboxReplyComparison: Sendable {
    struct Original: Sendable {
        let member: Int
        let file: URL
        let data: Data
    }

    struct Entry: Sendable {
        enum Status: String, CaseIterable, Sendable {
            case missing = "缺件", duplicate = "重复", different = "差异", matched = "一致"
        }
        let status: Status
        var matched: Bool { status == .matched }
        let message: String
        // Local Finder selection only. Never include paths in messages or exports.
        let filesToInspect: [URL]
    }

    let entries: [Int:Entry]
    let foreignFiles: [URL]
    var foreign: Int { foreignFiles.count }
    var matched: Bool { foreign == 0 && entries.values.allSatisfy(\.matched) }
    var summary: String {
        if matched { return "本批 \(entries.count) 组导出记录一致" }
        let waiting = entries.values.filter { !$0.matched }.count
        let extra = foreign > 0 ? " · 另有 \(foreign) 份不属于本批，请重新选择" : ""
        var lines = ["待核对 · \(entries.count - waiting)/\(entries.count) 组一致" + extra]
        for status in Entry.Status.allCases where status != .matched {
            let members = entries.compactMap { $0.value.status == status ? $0.key : nil }.sorted()
            if !members.isEmpty {
                lines.append(status.rawValue + " · 成员 " + members.map(String.init).joined(separator:"、"))
            }
        }
        return lines.joined(separator:"\n")
    }

    init(originals: [Original], replies: [URL]) throws {
        guard (2...4).contains(originals.count), Set(originals.map(\.member)).count == originals.count,
              originals.allSatisfy({ DevPlan.members.contains($0.member) }) else {
            throw Problem("成员清单不完整，请重新导出本批")
        }
        guard (1...16).contains(replies.count) else { throw Problem("请选择 1–16 份 B 端清单") }
        var byRound = [String:Int]()
        var records = [Int:InboxRecord]()
        for original in originals {
            guard let a = try? InboxRecord.load(original.file,matching:original.data),
                  a.side == .coordinator, byRound[a.round] == nil else {
                throw Problem("成员 \(original.member) 的 A 端原件缺失、已变化或轮次重复，请检查原件或重新导出")
            }
            byRound[a.round] = original.member
            records[original.member] = a
        }
        var responses = [Int:[(record:InboxRecord,file:URL)]]()
        var unrelated = [URL]()
        for (index,file) in replies.enumerated() {
            guard let b = try? InboxRecord.loadSelection(file), b.side == .participant else {
                throw Problem("第 \(index+1) 份不是可读取的 B 端原始清单，请重新选择")
            }
            guard let member = byRound[b.round] else { unrelated.append(file); continue }
            responses[member,default:[]].append((b,file))
        }
        foreignFiles = unrelated
        var result = [Int:Entry]()
        for (member,a) in records {
            let files = responses[member] ?? []
            guard files.count == 1, let b = files.first else {
                let message = files.isEmpty ? "缺少 B 端清单" : "B 端清单重复，共 \(files.count) 份"
                result[member] = Entry(status:files.isEmpty ? .missing : .duplicate,message:message,filesToInspect:files.map(\.file))
                continue
            }
            do {
                let report = try InboxComparison(a,b.record)
                result[member] = Entry(status:report.matched ? .matched : .different,
                                       message:report.matched ? report.summary : report.issues.joined(separator:"\n"),
                                       filesToInspect:report.matched ? [] : [b.file])
            } catch let problem as Problem {
                result[member] = Entry(status:.different,message:problem.localizedDescription,filesToInspect:[b.file])
            }
        }
        entries = result
    }
}

// Each connection uses a separate round. Pair tags and task labels are
// scoped to that round, so never use them to infer identities across groups.
struct InboxBatchComparison: Sendable {
    struct Entry: Sendable {
        let label: String
        let detail: String
        let matched: Bool
    }

    let matched: Bool
    let summary: String
    let entries: [Entry]
    var lines: [String] {
        entries.map { $0.label.isEmpty ? $0.detail : $0.label + " · " + $0.detail }
    }

    init(files: [URL], expected: Int) throws {
        guard (2...4).contains(expected), (1...16).contains(files.count) else {
            throw Problem("请选择 2–4 组，每组 A、B 各一份，最多检查 16 份清单")
        }
        var groups: [String:[InboxRecord]] = [:]
        var invalid = [String]()
        for (index,file) in files.enumerated() {
            let record: InboxRecord
            do { record = try InboxRecord.loadSelection(file) }
            catch {
                invalid.append(String(index + 1))
                continue
            }
            groups[record.round,default:[]].append(record)
        }
        guard invalid.isEmpty else {
            let positions = invalid.joined(separator:"、")
            throw Problem("第 \(positions) 份清单无法读取或格式无效，请检查原始文件")
        }
        var details = [Entry]()
        var valid = 0
        if groups.count != expected {
            details.append(Entry(label:"",detail:"应有 \(expected) 个独立轮次，实际 \(groups.count) 个，请核对选择范围",matched:false))
        }
        for (index,entry) in groups.sorted(by:{ $0.key < $1.key }).enumerated() {
            let (round,group) = entry
            let label = "第 \(index+1) 组 · 轮次 \(round.prefix(12))"
            var problems = [String]()
            for side in [MemberInboxExport.Side.coordinator,.participant] {
                let count = group.filter { $0.side == side }.count
                if count == 0 { problems.append("缺少 \(side.rawValue) 端清单") }
                if count > 1 { problems.append("轮次重复，\(side.rawValue) 端有 \(count) 份清单") }
            }
            if problems.isEmpty {
                do {
                    let report = try InboxComparison(group[0],group[1])
                    if report.matched {
                        valid += 1
                        details.append(Entry(label:label,detail:report.summary,matched:true))
                    } else {
                        problems = report.issues
                    }
                } catch let error as Problem {
                    problems = [error.localizedDescription]
                }
            }
            details += problems.map { Entry(label:label,detail:"待核对 · " + $0,matched:false) }
        }
        matched = groups.count == expected && valid == expected
        summary = matched ? "\(expected) 组清单分别一致" : "待核对 · \(groups.count) 个轮次中 \(valid) 组一致"
        entries = details
    }
}
