import CryptoKit
import Darwin
import Foundation

// Local join keys are never encoded directly, even in an MCP status reply.
struct InboxTags {
    struct Delivery: Encodable {
        let delivery, reviews: String
    }

    let round: UUID
    let pair: String
    let deliveries: [UUID:Delivery]

    var scopedDeliveries: [String:Delivery] {
        var result: [String:Delivery] = [:]
        for (id,tags) in deliveries {
            let locator = Data("CodexTeam/inbox/item/1|\(round.uuidString)|\(id.uuidString)".utf8)
            let label = SHA256.hash(data:locator).map { String(format:"%02x",$0) }.joined()
            result[label] = tags
        }
        return result
    }
}

// Only the file goes through the offline comparison tool. The round and
// local mapping stay out of the file. See Tests/compare_inbox.py for v2.
struct MemberInboxExport {
    enum Side: String, Decodable, Sendable { case coordinator = "A", participant = "B" }
    enum Request { case start, reply(String) }

    let side: Side
    let round: UUID
    let file: URL
    let mapping: [String]

    // Match the CLI's canonical UUIDv4 input, including the RFC variant.
    // A well-formed round still needs to match the other file at comparison.
    static func parseRound(_ text: String) -> UUID? {
        guard text.utf8.count == 36, let id = UUID(uuidString:text),
              id.uuidString.lowercased() == text.lowercased(),
              id.uuid.6 & 0xf0 == 0x40, id.uuid.8 & 0xc0 == 0x80 else { return nil }
        return id
    }
}

// Build the same canonical bytes for a single export or a batch. Keep
// the unredacted mapping and the round UUID out of the output directory.
struct MemberInboxPayload {
    let side: MemberInboxExport.Side
    let round: UUID
    let filename: String
    let mapping: [String]
    let data: Data

    init(side: MemberInboxExport.Side, topic: Topic, tags: InboxTags, items: [DevInboxItem],
         pending: Set<UUID>, conflicts: Set<UUID>) throws {
        guard !items.isEmpty else { throw Problem("当前主题没有可核对的开发单") }
        let ids = Set(items.map(\.id))
        guard ids.count == items.count, pending.isSubset(of:ids), conflicts.isSubset(of:ids),
              Set(tags.deliveries.keys) == Set(items.filter { $0.job.state == .submitted }.map(\.id))
        else { throw Problem("同步或交付记录与清单不符，请核对原单") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let key = withUnsafeBytes(of:tags.round.uuid) { SymmetricKey(data:Data($0)) }
        func tag(_ parts: String...) throws -> String {
            // Match Python's compact ensure_ascii encoding, including UTF-16
            // surrogate pairs for supplementary characters in topic names.
            let json = String(decoding:try encoder.encode([InboxRecord.version] + parts),as:UTF8.self)
            var ascii = Data()
            for unit in json.utf16 {
                if unit < 127 { ascii.append(UInt8(unit)) }
                else { ascii.append(contentsOf:String(format:"\\u%04x",unit).utf8) }
            }
            return HMAC<SHA256>.authenticationCode(for:ascii,using:key).map { String(format:"%02x",$0) }.joined()
        }
        let topicTag = try tag("topic",topic.projectId,topic.conversationId)
        let roundTag = try tag("round")
        var rows: [String:InboxRecord.Row] = [:], labels: [String] = []
        for item in items {
            let job = item.job
            let label = try tag("job",topicTag,job.id.uuidString)
            let accepted = job.accepted == true, closed = job.closed == true
            let sync: DevInboxItem.Sync? = conflicts.contains(job.id) ? .conflict :
                pending.contains(job.id) ? .pending : nil
            guard item.sync == sync else { throw Problem("开发单状态有变化，请重新核对") }
            let delivery = tags.deliveries[job.id]
            rows[label] = .init(direction:job.incoming ? "incoming" : "outgoing",state:job.state.rawValue,
                                sync:sync?.rawValue,accepted:accepted,closed:closed,
                                delivery:delivery?.delivery,reviews:delivery?.reviews)
            labels.append("\(label.prefix(12)) · \(job.id.uuidString.prefix(8))")
        }
        let record = InboxRecord(format:InboxRecord.version,side:side,round:roundTag,topic:topicTag,
                                 pair:tags.pair,state:"ready",overlap:pending.intersection(conflicts).count,jobs:rows)
        data = try record.encoded()
        self.side = side
        round = tags.round
        mapping = labels
        filename = "CodexTeam-\(side.rawValue)-\(roundTag.prefix(12)).json"
    }

    fileprivate func result(in folder: URL) -> MemberInboxExport {
        .init(side:side,round:round,file:folder.appendingPathComponent(filename),mapping:mapping)
    }

    func save(in folder: URL) throws -> MemberInboxExport {
        let output = result(in:folder)
        let fd = open(output.file.path,O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,0o600)
        guard fd >= 0 else { throw Problem("无法新建文件，请检查目录权限或选择其他文件夹") }
        let handle = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        do {
            try handle.write(contentsOf:data)
            try handle.close()
        } catch {
            throw Problem("写入未完成，请勿使用本次文件。请选择其他文件夹重新导出。")
        }
        return output
    }
}

@MainActor struct InboxSelection {
    let peer: Peer
    let target: DevPlan.Target
    private let jobs: [DevJob]
    private let pending: [UUID:UUID]
    private let conflicts: Set<UUID>

    init?(_ peer: Peer) {
        guard let target = peer.planTarget, !peer.jobs.isEmpty else { return nil }
        self.peer = peer
        self.target = target
        jobs = peer.jobs
        pending = peer.pendingSync
        conflicts = peer.syncConflicts
    }

    var isCurrent: Bool {
        peer.planTarget == target && peer.jobs == jobs && peer.pendingSync == pending && peer.syncConflicts == conflicts
    }

    struct Result {
        let target: DevPlan.Target
        let output: MemberInboxExport
        let original: InboxReplyComparison.Original
    }

    // No suspension between checking the user's selections and publishing.
    static func export(_ selection: [Self], in folder: URL) throws -> [Result] {
        let ordered = selection.sorted { $0.target.member < $1.target.member }
        guard (2...4).contains(ordered.count), Set(ordered.map { $0.target.member }).count == ordered.count,
              Set(ordered.map { $0.target.scope }).count == ordered.count
        else { throw Problem("请选择 2–4 条不同的可信连接") }
        for item in ordered where !item.isCurrent {
            throw Problem("成员 \(item.target.member) 的连接或开发单已变化，请重新选择")
        }
        let payloads = try ordered.map { try $0.peer.prepareMemberInbox($0.target,request:.start) }
        let destination = folder.appendingPathComponent("CodexTeam-Inboxes-" + UUID().uuidString,isDirectory:true)
        do {
            try PrivateExport.publish(payloads.map { ($0.filename,$0.data) },to:destination)
        } catch {
            throw Problem("未导出本批清单，请选择本人可写的本机文件夹重试")
        }
        return zip(ordered,payloads).map { selection,payload in
            let output = payload.result(in:destination)
            let original = InboxReplyComparison.Original(member:selection.target.member,file:output.file,data:payload.data)
            return Result(target:selection.target,output:output,original:original)
        }
    }
}
