import Foundation

struct DevSync {
    struct Attempt: Equatable, Sendable {
        let taskID: UUID
        let revision: UUID
        let id: UUID
    }

    private struct Flight {
        let attempt: Attempt
        let deadline: Double
        let timeout: Double
    }

    // Keep the latest revision even after ACK for idempotence within this binding.
    private var latest: [UUID: UUID] = [:]
    private var waiting: [(taskID: UUID, timeout: Double)] = []
    private var flights: [Flight] = []

    init() {}

    mutating func enqueue(taskID: UUID, revision: UUID) {
        guard latest[taskID] != revision else { return }
        if latest.updateValue(revision, forKey: taskID) != nil {
            flights.removeAll { $0.attempt.taskID == taskID }
            if let index = waiting.firstIndex(where: { $0.taskID == taskID }) {
                waiting[index].timeout = 3
                return
            }
        }
        waiting.append((taskID, 3))
    }

    // Attempts target one remote binding. Retain the revisions, but retire
    // their receipt IDs and retry delays when that binding goes away.
    mutating func remoteBindingEnded() {
        for index in waiting.indices { waiting[index].timeout = 3 }
        for flight in flights {
            waiting.append((flight.attempt.taskID, 3))
        }
        flights.removeAll()
    }

    mutating func poll(now: Double) -> [Attempt] {
        // Expired attempts rejoin behind all waiting tasks in dispatch order.
        for flight in flights where flight.deadline <= now {
            waiting.append((flight.attempt.taskID, min(60, flight.timeout * 2)))
        }
        flights.removeAll { $0.deadline <= now }

        let count = min(4 - flights.count, waiting.count)
        var result: [Attempt] = []
        for item in waiting.prefix(count) {
            let attempt = Attempt(taskID: item.taskID, revision: latest[item.taskID]!, id: UUID())
            flights.append(Flight(attempt: attempt, deadline: now + item.timeout, timeout: item.timeout))
            result.append(attempt)
        }
        waiting.removeFirst(count)
        return result
    }

    enum Stage: Equatable {
        case queued
        case active(timeoutSeconds: Int)
    }

    func stage(taskID: UUID, revision: UUID) -> Stage? {
        guard latest[taskID] == revision else { return nil }
        if let flight = flights.first(where: { $0.attempt.taskID == taskID }) {
            return .active(timeoutSeconds: Int(flight.timeout))
        }
        return waiting.contains { $0.taskID == taskID } ? .queued : nil
    }

    func matches(_ attempt: Attempt) -> Bool {
        flights.contains { $0.attempt == attempt }
    }

    mutating func acknowledge(_ attempt: Attempt) -> Bool {
        guard let index = flights.firstIndex(where: { $0.attempt == attempt }) else { return false }
        flights.remove(at: index)
        return true
    }
}
