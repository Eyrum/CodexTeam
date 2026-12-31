import CryptoKit
import Foundation

// Local join keys are never encoded directly, even in an MCP status reply.
struct InboxTags {
    struct Delivery: Encodable {
        let delivery, reviews: String
    }

    struct Recovery: Encodable {
        let progress, dialogue: String

        init(job: DevJob, key: SymmetricKey) throws {
            // Compare the latest progress and ordered history, including absent
            // values. Do not let a role or a local sync flag change the tags.
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            func tag(_ kind: String, _ rows: [[String]]) throws -> String {
                let data = try encoder.encode([[job.id.uuidString,kind]] + rows)
                return HMAC<SHA256>.authenticationCode(for:data,using:key).map { String(format:"%02x",$0) }.joined()
            }
            func rows(_ entries: [DevClarification]?, _ side: String) -> [[String]] {
                (entries ?? []).map { [side,$0.questionId.uuidString,$0.kind?.rawValue ?? "",$0.text] }
            }
            var latest = [[String]]()
            if let p = job.progress {
                latest.append([String(p.seq),p.phase,p.message,String(p.updatedAt.timeIntervalSinceReferenceDate.bitPattern),
                               p.answeredThrough?.uuidString ?? ""])
            }
            progress = try tag("progress",latest)
            dialogue = try tag("dialogue",rows(job.questions,"question") + rows(job.answers,"answer"))
        }
    }

    let round: UUID
    let pair: String
    let deliveries: [UUID:Delivery]
    let recovery: [UUID:Recovery]

    var scopedDeliveries: [String:Delivery] { scoped(deliveries) }
    var scopedRecovery: [String:Recovery] { scoped(recovery) }

    private func scoped<T>(_ items: [UUID:T]) -> [String:T] {
        var result: [String:T] = [:]
        for (id,tags) in items {
            let locator = Data("CodexTeam/inbox/item/1|\(round.uuidString)|\(id.uuidString)".utf8)
            let label = SHA256.hash(data:locator).map { String(format:"%02x",$0) }.joined()
            result[label] = tags
        }
        return result
    }
}

// Only the file goes through the offline comparison tool. The round and
// local mapping stay out of the file. Keep v2 round and job labels stable across formats.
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
        guard Set(tags.recovery.keys) == ids, ids.count == items.count, pending.isSubset(of:ids), conflicts.isSubset(of:ids),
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
                                delivery:delivery?.delivery,reviews:delivery?.reviews,
                                progress:tags.recovery[job.id]?.progress,dialogue:tags.recovery[job.id]?.dialogue)
            labels.append("\(label.prefix(12)) · \(job.id.uuidString.prefix(8))")
        }
        let record = InboxRecord(format:InboxRecord.recoveryVersion,side:side,round:roundTag,topic:topicTag,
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
        do {
            try PrivateExport.publishFile(data,to:output.file)
        } catch PrivateExport.Failure.occupied {
            throw Problem("清单已存在，请选择其他文件夹，原件已保留。")
        } catch {
            throw Problem("未导出清单，请检查本机文件夹权限和可用空间后重试。")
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
