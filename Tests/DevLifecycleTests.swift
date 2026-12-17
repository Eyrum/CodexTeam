import Foundation

private struct LifecycleFailure: Error {
    let context: String
}

func runDevLifecycleTests() throws {
    typealias Action = DevLifecycle.Action
    let actions: [Action] = [.complete, .cancel, .requestCancel, .accept, .close]
    // Review codes are bit 1 for accepted and bit 0 for closed.
    let reviews = [
        "sending": [0], "pending": [0], "approved": [0], "claimed": [0],
        "submitted": [0, 2, 3], "completed": [0, 2, 3],
        "cancelled": [0, 1], "blocked": [0, 1], "rejected": [0, 1],
        "unknown": [], "": [], "Claimed": [], "claimed ": [], "completed\0": []
    ]
    for (state, validCodes) in reviews {
        for bits in 0..<32 {
            let closed = bits & 1 != 0
            let accepted = bits & 2 != 0
            let requested = bits & 4 != 0
            let incoming = bits & 8 != 0
            let executing = bits & 16 != 0
            let valid = validCodes.contains(bits & 3)
            let context = "state=\(state.debugDescription) incoming=\(incoming) requested=\(requested) "
                + "accepted=\(accepted) closed=\(closed) executing=\(executing)"
            guard DevLifecycle.validReview(state: state, accepted: accepted, closed: closed) == valid else {
                throw LifecycleFailure(context: "review \(context)")
            }

            var expected: [Action] = []
            if valid && !closed && !executing {
                if incoming {
                    if state == "claimed" { expected.append(.complete) }
                    if ["pending", "approved", "claimed"].contains(state) { expected.append(.cancel) }
                } else {
                    if !requested && ["pending", "approved", "claimed"].contains(state) {
                        expected.append(.requestCancel)
                    }
                    if !accepted && ["completed", "submitted"].contains(state) { expected.append(.accept) }
                    if accepted || ["cancelled", "blocked", "rejected"].contains(state) { expected.append(.close) }
                }
            }
            let actual = actions.filter {
                DevLifecycle.permits($0, incoming: incoming, state: state, requested: requested,
                                     accepted: accepted, closed: closed, executing: executing)
            }
            guard actual == expected else {
                throw LifecycleFailure(context: "\(context) expected \(expected), got \(actual)")
            }
        }
    }

    let prefix = String(repeating: "中", count: 199)  // 597 UTF-8 bytes
    for text in [" 完成 ", prefix + "ab", prefix + "中", String(repeating: "😀", count: 150)] {
        guard DevLifecycle.validText(text) else {
            throw LifecycleFailure(context: "rejected valid text of \(text.utf8.count) bytes")
        }
    }
    // Count the original bytes, including trailing whitespace, before any trimming.
    for text in ["", " 　\u{a0}", prefix + "😀", prefix + "中 ", String(repeating: "a", count: 601)] {
        guard !DevLifecycle.validText(text) else { throw LifecycleFailure(context: text.debugDescription) }
    }
    // C0, DEL, C1 (including NEL), Unicode line and paragraph separators.
    for value in Array(0...31) + Array(127...159) + [0x2028, 0x2029] {
        let text = "a\(Unicode.Scalar(value)!)b"
        guard !DevLifecycle.validText(text) else { throw LifecycleFailure(context: text.debugDescription) }
    }
}
