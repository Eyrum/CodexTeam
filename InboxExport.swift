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
    enum Side: String { case coordinator = "A", participant = "B" }

    let side: Side
    let round: UUID
    let file: URL
    let mapping: [String]

    private static let format = "CodexTeam.inbox.2"
    private static let limit = 1024 * 1024

    // Match the CLI's canonical UUIDv4 input, including the RFC variant.
    // A well-formed round still needs to match the other file at comparison.
    static func parseRound(_ text: String) -> UUID? {
        guard text.utf8.count == 36, let id = UUID(uuidString:text),
              id.uuidString.lowercased() == text.lowercased(),
              id.uuid.6 & 0xf0 == 0x40, id.uuid.8 & 0xc0 == 0x80 else { return nil }
        return id
    }

    // Foundation's .sortedKeys can order digit runs numerically on macOS.
    // The file reader requires plain lexicographic order, including job keys.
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

    init(folder: URL, side: Side, topic: Topic, tags: InboxTags, items: [DevInboxItem],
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
            let json = String(decoding:try encoder.encode([Self.format] + parts),as:UTF8.self)
            var ascii = Data()
            for unit in json.utf16 {
                if unit < 127 { ascii.append(UInt8(unit)) }
                else { ascii.append(contentsOf:String(format:"\\u%04x",unit).utf8) }
            }
            return HMAC<SHA256>.authenticationCode(for:ascii,using:key).map { String(format:"%02x",$0) }.joined()
        }
        let topicTag = try tag("topic",topic.projectId,topic.conversationId)
        let roundTag = try tag("round")
        var rows: [String:Data] = [:], labels: [String] = []
        for item in items {
            let job = item.job
            let label = try tag("job",topicTag,job.id.uuidString)
            let accepted = job.accepted == true, closed = job.closed == true
            let sync: DevInboxItem.Sync? = conflicts.contains(job.id) ? .conflict :
                pending.contains(job.id) ? .pending : nil
            guard item.sync == sync, !job.incoming || job.state != .sending,
                  DevLifecycle.validReview(state:job.state.rawValue,accepted:accepted,closed:closed)
            else { throw Problem("开发单状态有变化，请重新核对") }
            var fields = try [
                "direction":encoder.encode(job.incoming ? "incoming" : "outgoing"),
                "state":encoder.encode(job.state.rawValue), "sync":encoder.encode(sync?.rawValue),
                "accepted":encoder.encode(accepted), "closed":encoder.encode(closed)
            ]
            if let delivery = tags.deliveries[job.id] {
                fields["delivery"] = try encoder.encode(delivery.delivery)
                fields["reviews"] = try encoder.encode(delivery.reviews)
            }
            rows[label] = try Self.object(fields)
            labels.append("\(label.prefix(12)) · \(job.id.uuidString.prefix(8))")
        }
        let data = try Self.object([
            "format":encoder.encode(Self.format), "side":encoder.encode(side.rawValue), "state":encoder.encode("ready"),
            "topic":encoder.encode(topicTag), "round":encoder.encode(roundTag), "pair":encoder.encode(tags.pair),
            "overlap":encoder.encode(pending.intersection(conflicts).count), "jobs":Self.object(rows)
        ])
        guard data.count <= Self.limit else { throw Problem("清单超过 1 MiB，请保留原单并人工核对") }
        self.side = side
        round = tags.round
        mapping = labels
        file = folder.appendingPathComponent("CodexTeam-\(side.rawValue)-\(roundTag.prefix(12)).json")
        let fd = open(file.path,O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,0o600)
        guard fd >= 0 else { throw Problem("无法新建文件，请检查目录权限或选择其他文件夹") }
        let handle = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        do {
            try handle.write(contentsOf:data)
            try handle.close()
        } catch {
            throw Problem("写入未完成，请勿使用本次文件。请选择其他文件夹重新导出。")
        }
    }
}
