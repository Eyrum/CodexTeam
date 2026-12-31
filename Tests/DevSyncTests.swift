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
    precondition(sync.stage(taskID:tasks[0], revision:revision) == .active(timeoutSeconds:3))
    precondition(sync.stage(taskID:tasks[4], revision:revision) == .queued)
    precondition(sync.poll(now: 2).isEmpty)
    let second = sync.poll(now: 3)
    precondition(second.map(\.taskID) == Array(tasks[4..<8]))
    precondition(sync.stage(taskID:tasks[0], revision:revision) == .queued)
    precondition(!sync.acknowledge(first[0]))
    precondition(sync.acknowledge(second[0]))
    precondition(sync.poll(now: 3).map(\.taskID) == [tasks[8]])
    precondition(sync.poll(now: 6).map(\.taskID) == Array(tasks.prefix(4)))

    precondition(sync.stage(taskID:tasks[4], revision:revision) == nil)
    precondition(sync.stage(taskID:tasks[0], revision:revision) == .active(timeoutSeconds:6))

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

    // A new remote binding must not wait out the old 60-second deadline.
    var rebound = sync
    rebound.remoteBindingEnded()
    precondition(!rebound.matches(current))
    precondition(rebound.stage(taskID:task, revision:revision) == .queued)
    let restarted = rebound.poll(now:214)
    precondition(restarted.count == 1 && restarted[0].revision == revision && restarted[0].id != current.id)
    precondition(!rebound.acknowledge(current) && rebound.matches(restarted[0]))
    precondition(rebound.poll(now:216.99).isEmpty && rebound.poll(now:217).count == 1)

    let replacement = UUID()
    sync.enqueue(taskID: task, revision: replacement)
    precondition(!sync.matches(current))
    let fresh = sync.poll(now: 213)[0]
    precondition(sync.stage(taskID:task, revision:revision) == nil)
    precondition(sync.stage(taskID:task, revision:replacement) == .active(timeoutSeconds:3))
    print("PASS sync diagnostics · queue, retry, settlement, rebind and revision replacement")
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

    // Preserve queue order and the four-attempt cap. Settled items (including
    // explicit conflicts) stay settled; only outstanding work is rescheduled.
    var mixed = DevSync()
    for id in tasks { mixed.enqueue(taskID:id,revision:revision) }
    let initial = mixed.poll(now:0)
    precondition(mixed.acknowledge(initial[0]))
    let outstanding = mixed.poll(now:3)
    precondition(outstanding.map(\.taskID) == Array(tasks[4...7]))
    mixed.remoteBindingEnded()
    mixed.remoteBindingEnded()
    mixed.enqueue(taskID:tasks[0],revision:revision)
    mixed.enqueue(taskID:tasks[1],revision:replacement)
    let queued = mixed.poll(now:4)
    precondition(queued.map(\.taskID) == [tasks[8],tasks[1],tasks[2],tasks[3]])
    precondition(queued[1].revision == replacement)
    precondition(mixed.poll(now:4).isEmpty)
    for attempt in queued { precondition(mixed.acknowledge(attempt)) }
    let resent = mixed.poll(now:4)
    precondition(resent.map(\.taskID) == outstanding.map(\.taskID))
    for stale in outstanding { precondition(!mixed.acknowledge(stale)) }
    for attempt in resent { precondition(mixed.acknowledge(attempt)) }
    precondition(mixed.poll(now:100).isEmpty)
    print("PASS sync rebind · retire stale receipts, reset backoff, preserve queue order and revisions")
}
