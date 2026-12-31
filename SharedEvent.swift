import CryptoKit
import Foundation

struct SharedEvent: Codable, Equatable, Sendable {
    let id: String
    let kind: String
    let text: String
    let parent: String?
    var review: String? = nil

    // Bind a recovery query to the stored request without resending its text.
    // A fixed order and explicit nulls distinguish parent and review references.
    func receiptTag(request: UUID, scope: String, key: Data) throws -> Data {
        let fields: [String?] = ["CodexTeam/receipt/1", scope, request.uuidString, id, kind, text, parent, review]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return Data(HMAC<SHA256>.authenticationCode(for: try encoder.encode(fields), using: SymmetricKey(data:key)))
    }
}

struct Topic: Codable, Equatable, Sendable {
    let projectId: String
    let conversationId: String

    private static func validSpelling(_ name: String) -> Bool {
        name.range(of: #"\A[\p{L}\p{N}][\p{L}\p{N}_.-]{0,63}\z"#, options:.regularExpression) != nil
    }

    // Some valid letters (e.g. U+0958) expand in NFC. After trying the
    // original input rule, count complete expansions as one letter each.
    private static let expansions: [String] = {
        let ranges = [0x0900...0x0FFF, 0xFB1D...0xFB4E] // Indic, Tibetan and Hebrew exclusions
        var values = [String]()
        for range in ranges {
            for value in range {
                guard let scalar = Unicode.Scalar(value) else { continue }
                let saved = String(scalar).precomposedStringWithCanonicalMapping
                if saved.unicodeScalars.count > 1 && validSpelling(String(scalar)) { values.append(saved) }
            }
        }
        return values.sorted { $0.unicodeScalars.count > $1.unicodeScalars.count }
    }()

    private static func validName(_ name: String) -> Bool {
        if validSpelling(name) { return true }
        guard name.unicodeScalars.count <= 64 * 3,
              name.unicodeScalars.contains(where:{ $0.properties.generalCategory == .nonspacingMark }),
              name.utf8.elementsEqual(name.precomposedStringWithCanonicalMapping.utf8) else { return false }
        let compact = expansions.reduce(name) { $0.replacingOccurrences(of:$1, with:"X", options:.literal) }
        return compact.unicodeScalars.count < name.unicodeScalars.count && validSpelling(compact)
    }

    init(_ project: String, _ conversation: String) throws {
        let project = project.trimmingCharacters(in: .whitespacesAndNewlines)
        let conversation = conversation.trimmingCharacters(in: .whitespacesAndNewlines)
        for name in [project, conversation] {
            guard Self.validName(name) else {
                throw Problem("项目和主题使用 1–64 个字母、汉字、数字或 _.-，以文字或数字开头")
            }
        }
        projectId = project.precomposedStringWithCanonicalMapping
        conversationId = conversation.precomposedStringWithCanonicalMapping
    }

    func scope(key: Data) -> String {
        let label = "CodexTeam/history/1/\(projectId)/\(conversationId)"
        return Data(HMAC<SHA256>.authenticationCode(for: Data(label.utf8), using: SymmetricKey(data: key))).base64EncodedString()
    }
}

extension HistoryStore {
    func context(in scope: String, parent: String?, review: String?) throws -> String {
        var rows = [SharedEvent]()
        if let review {
            guard let item = try get(review, in: scope), item.kind == "review" else {
                throw Problem("原评审未在当前主题确认，请先发布或核对 reviewId")
            }
            rows.append(item)
        }
        if let parent {
            guard let item = try get(parent, in: scope) else { throw Problem("当前主题找不到引用的任务") }
            if item.id != review { rows.append(item) }
            if let result = try confirmedResult(for:item, in:scope) { rows.append(result) }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(rows)
        guard data.count <= 48000 else { throw Problem("引用内容过长，请减少引用") }
        for item in try recent(in: scope, limit: 12, pending: false).reversed() {
            if rows.contains(where: { $0.id == item.id }) { continue }
            let next = try encoder.encode(rows + [item])
            if next.count > 48000 { break }
            rows.append(item)
            data = next
        }
        return String(decoding: data, as: UTF8.self)
    }
}
