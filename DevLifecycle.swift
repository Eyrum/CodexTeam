import Foundation

enum DevLifecycle {
    enum Action: Equatable, Sendable {
        case complete, cancel, requestCancel, accept, close
    }

    static func permits(_ action: Action, incoming: Bool, state: String, requested: Bool,
                        accepted: Bool, closed: Bool, executing: Bool) -> Bool {
        guard !executing, !closed,
              validReview(state: state, accepted: accepted, closed: closed) else { return false }

        switch state {
        case "pending", "approved", "claimed":
            if incoming {
                return action == .cancel || (state == "claimed" && action == .complete)
            }
            // A request prevents only another request. It does not cancel the job.
            return action == .requestCancel && !requested
        case "completed", "submitted":
            return !incoming && action == (accepted ? .close : .accept)
        case "cancelled", "rejected", "blocked":
            return !incoming && action == .close
        default:
            return false
        }
    }

    static func validText(_ text: String) -> Bool {
        guard text.utf8.count <= 600 else { return false }
        let forbidden = CharacterSet.controlCharacters.union(.newlines)
        return text.rangeOfCharacter(from: forbidden) == nil
            && text.rangeOfCharacter(from: .whitespacesAndNewlines.inverted) != nil
    }

    static func validReview(state: String, accepted: Bool, closed: Bool) -> Bool {
        switch state {
        case "completed", "submitted":
            return !closed || accepted
        case "cancelled", "rejected", "blocked":
            return !accepted
        case "sending", "pending", "approved", "claimed":
            return !accepted && !closed
        default:
            return false
        }
    }
}
