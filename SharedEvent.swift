import CryptoKit
import Foundation

struct SharedEvent: Codable, Equatable, Sendable {
    let id: String
    let kind: String
    let text: String
    let parent: String?
    var review: String? = nil
}

struct Topic: Codable, Equatable, Sendable {
    let projectId: String
    let conversationId: String

    init(_ project: String, _ conversation: String) throws {
        let project = project.trimmingCharacters(in: .whitespacesAndNewlines)
        let conversation = conversation.trimmingCharacters(in: .whitespacesAndNewlines)
        for name in [project, conversation] {
            guard name.range(of: #"\A[\p{L}\p{N}][\p{L}\p{N}_.-]{0,63}\z"#,
                             options: .regularExpression) != nil else {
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
            if let result = try get(parent + ":result", in: scope) { rows.append(result) }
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
