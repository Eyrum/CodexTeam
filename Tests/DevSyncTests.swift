import Foundation

func runDevSyncTests() throws {
    var sync = DevSync()
    let tasks = (0..<9).map { _ in UUID() }
    let revision = UUID()
    for task in tasks {
        sync.enqueue(taskID: task, revision: revision)
    }
    let first = sync.poll(now: 0)
    precondition(first.map(\.taskID) == Array(tasks.prefix(4)))
    precondition(sync.poll(now: 2).isEmpty)
    let second = sync.poll(now: 3)
    precondition(second.map(\.taskID) == Array(tasks[4..<8]))
    precondition(!sync.acknowledge(first[0]))
    precondition(sync.acknowledge(second[0]))
    precondition(sync.poll(now: 3).map(\.taskID) == [tasks[8]])
    precondition(sync.poll(now: 6).map(\.taskID) == Array(tasks.prefix(4)))

    let task = tasks[0]
    sync = DevSync()
    sync.enqueue(taskID: task, revision: revision)
    var current = sync.poll(now: 0)[0]
    for deadline: Double in [3, 9, 21, 45, 93, 153, 213] {
        sync.enqueue(taskID: task, revision: revision)
        precondition(sync.poll(now: deadline - 0.01).isEmpty)
        precondition(sync.matches(current))
        let next = sync.poll(now: deadline)
        precondition(next.count == 1 && next[0].id != current.id)
        precondition(!sync.acknowledge(current))
        current = next[0]
    }

    let replacement = UUID()
    sync.enqueue(taskID: task, revision: replacement)
    precondition(!sync.matches(current))
    let fresh = sync.poll(now: 213)[0]
    precondition(fresh.revision == replacement && fresh.id != current.id)
    precondition(!sync.acknowledge(current))
    precondition(!sync.matches(.init(taskID: UUID(), revision: replacement, id: fresh.id)))
    precondition(!sync.acknowledge(.init(taskID: task, revision: revision, id: fresh.id)))
    let retry = sync.poll(now: 216)[0]
    precondition(retry.id != fresh.id)

    var rebuilt = DevSync()
    rebuilt.enqueue(taskID: task, revision: revision)
    rebuilt.enqueue(taskID: task, revision: replacement)
    let replay = rebuilt.poll(now: 216)
    precondition(replay.count == 1 && replay[0].revision == replacement)
    precondition(!rebuilt.matches(retry) && !rebuilt.acknowledge(retry))
    precondition(rebuilt.acknowledge(replay[0]))
    precondition(!rebuilt.acknowledge(replay[0]))
    rebuilt.enqueue(taskID: task, revision: replacement)
    precondition(rebuilt.poll(now: 300).isEmpty)
}
