struct SharedEvent: Codable, Equatable, Sendable {
    let id: String
    let kind: String
    let text: String
    let parent: String?
}
