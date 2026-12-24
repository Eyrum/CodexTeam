import Foundation
import CryptoKit

extension InviteLoopback {
    static func checkPlans() async throws {
        let topic = try Topic("product","release")
        let repo = "fixture/project"
        let folder = Bridge.folder
        let url = folder.appendingPathComponent("coordinator.sqlite")
        let db = try HistoryStore(url:url)
        let plan = try DevPlan(title:"  coordinator only  ",topic:topic)
        precondition(plan.title == "coordinator only")
        for invalid in [" ", "x\ny", String(repeating:"甲",count:61)] {
            precondition((try? DevPlan(title:invalid,topic:topic)) == nil)
        }
        try db.createPlan(plan)
        let accounts = DevPlan.members.map { DeviceKeychain(member:$0).account }
        precondition(accounts.first == "paired-mac" && Set(accounts).count == 4)
        var owners = [Peer](), workers = [Peer]()
        var stores = [TestKeyStore]()
        defer { for peer in owners + workers { peer.stop() } }
        for member in DevPlan.members {
            let key = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
            let left = TestKeyStore(), right = TestKeyStore()
            stores.append(left)
            try await left.save(key)
            try await right.save(key)
            let owner = Peer(member:member,store:left,historyURL:url)
            let worker = Peer(store:right,historyURL:folder.appendingPathComponent("worker-\(member).sqlite"))
            owner.testing = true
            worker.testing = true
            owners.append(owner)
            workers.append(worker)
            try await owner.hostTrusted("127.0.0.1")
            try await wait("member listener") { !owner.trustedAddress.isEmpty }
            try await worker.joinTrusted(owner.trustedAddress)
            try await wait("member pairing") { owner.online && worker.online }
            try owner.bind(topic)
            precondition(owner.planTarget == nil)
            try worker.bind(topic)
            try await wait("member binding") { owner.planTarget != nil && worker.lifecycleBinding != nil }
            worker.allow = member != 3
        }
        let targets = owners.map { $0.planTarget! }
        precondition(Set(targets.map(\.scope)).count == 4)
        func check(_ ok: Bool) throws { if !ok { throw Problem("unexpected plan result") } }
        func rejects(_ operation: () throws -> Void) throws {
            do { try operation() } catch { return }
            throw Problem("unsafe assignment succeeded")
        }
        func snapshot() throws -> DevPlan.Progress {
            .init(children:try db.children(of:plan),conflicts:[])
        }
        func settle(_ index: Int) async throws {
            let a = owners[index], b = workers[index]
            try await wait("plan sync") {
                a.tick(); b.tick()
                return a.pendingSync.isEmpty && b.pendingSync.isEmpty
            }
            precondition(a.syncConflicts.isEmpty && b.syncConflicts.isEmpty)
        }
        @discardableResult
        func call(_ peer: Peer, _ name: String, _ fields: [String:String], ok: Bool = true) async throws -> String {
            let text = String(decoding:try JSONEncoder().encode(fields),as:UTF8.self)
            let packet = Packet(id:UUID(),kind:name,text:text,topic:topic)
            let (success,result) = await withCheckedContinuation { c in
                peer.submit(packet) { c.resume(returning:($0,$1)) }
            }
            guard success == ok else { throw Problem("plan \(name) \(result)") }
            return result
        }
        func stale(_ peer: Peer, _ target: DevPlan.Target, _ parent: DevPlan) throws {
            try rejects {
                try peer.assign(to:target,plan:parent,repository:repo,text:"never send") { _,_ in preconditionFailure() }
            }
        }
        try stale(owners[0],targets[1],plan)
        try stale(owners[0],targets[0],DevPlan(title:"other",topic:Topic("product","other")))
        try stale(owners[0],targets[0],DevPlan(title:"not saved",topic:topic))
        try check(db.children(of:plan).isEmpty)

        let messages = ["UI confidential","API confidential","Docs confidential","Test confidential"]
        var receipts = [Int:Bool]()
        for i in owners.indices {
            try owners[i].assign(to:targets[i],plan:plan,repository:repo,text:messages[i]) { ok,_ in receipts[i] = ok }
        }
        try await wait("four deliveries") { receipts.count == 4 }
        precondition(receipts == [0:true,1:true,2:false,3:true])
        let initial = try snapshot()
        let ids = initial.children.map(\.id)
        precondition(Set(ids).count == 4 && initial.accepted == 0 && initial.stage(initial.children[2]) == .delivery)
        workers[2].allow = true
        for _ in 0..<2 {
            try await call(owners[2],"dev_submit",["taskId":ids[2].uuidString,"repository":repo,"text":messages[2]])
        }
        for i in workers.indices {
            try await settle(i)
            let worker = workers[i]
            try check(worker.historyStore().plans().isEmpty)
            try check(worker.historyStore().children(of:plan).isEmpty)
            for peer in [worker,owners[i]] {
                precondition(peer.jobs.count == 1 && peer.jobs[0].id == ids[i] && peer.jobs[0].text == messages[i])
                let list = try await call(peer,"dev_list",[:])
                precondition(list.contains(ids[i].uuidString) && !list.contains(plan.title) && !list.contains(plan.id.uuidString))
                for other in workers.indices where other != i {
                    precondition(!list.contains(ids[other].uuidString) && !list.contains(messages[other]))
                }
            }
            try worker.decide(worker.jobs[0],approve:i != 2)
            if i != 2 {
                try await call(worker,"dev_claim",["taskId":ids[i].uuidString,"repository":repo])
            }
            try await settle(i)
        }
        let fake = try DevJob(request:["repository":repo,"text":"collision"])
        let replacement = DevPlan.Target(member:1,topic:topic,scope:"changed",binding:UUID())
        try rejects { try db.addChild(fake,to:plan,target:replacement) }
        try rejects { try db.addChild(fake.received(),to:plan,target:targets[0]) }
        try rejects { try db.addChild(initial.children[0].job,to:plan,target:targets[1]) }
        try check(db.jobs(in:"changed").isEmpty && db.jobs(in:targets[1].scope).count == 1)

        owners[0].connectionLost("fixture")
        try await wait("one member offline") { !workers[0].online }
        try stale(owners[0],targets[0],plan)
        try await call(workers[0],"dev_progress",["taskId":ids[0].uuidString,"phase":"testing","message":"offline"])
        func act(_ peer: Peer, _ action: DevLifecycle.Action) throws {
            try peer.confirmLifecycle(action,job:peer.jobs[0],binding:peer.lifecycleBinding!,note:"fixture")
        }
        try act(workers[1],.complete)
        try await settle(1)
        try check(snapshot().awaitingReview == 1 && snapshot().accepted == 0)
        try act(owners[1],.accept)
        try check(snapshot().accepted == 0)
        try await settle(1)
        try act(owners[1],.close)
        try act(owners[2],.close)
        try await call(workers[3],"dev_block",["taskId":ids[3].uuidString,"text":"blocked"])
        for index in 1...3 { try await settle(index) }
        let partial = try snapshot()
        precondition(!owners[0].online && partial.accepted == 1 && partial.exceptions == 2)
        precondition(DevPlan.Progress(children:partial.children,conflicts:[ids[1]]).accepted == 0)
        try await wait("release plan recovery",seconds:10) {
            owners[0].tick(); workers[0].tick()
            return owners[0].planTarget != nil && owners[0].jobs.first?.progress?.message == "offline"
        }
        try await settle(0)
        try stale(owners[0],targets[0],plan)
        try act(workers[0],.cancel)
        try await settle(0)
        let reopened = try HistoryStore(url:url)
        try check(reopened.plans() == [plan])
        let final = DevPlan.Progress(children:try reopened.children(of:plan),conflicts:[])
        precondition(final.children.map(\.id) == ids && final.accepted == 1 && final.exceptions == 3)
        precondition(final.children.map(final.stage) == [.cancelled,.accepted,.rejected,.blocked])
        // Additional coordinator connections cannot grant incoming execution or orders.
        owners[1].allow = true
        try await call(workers[1],"dev_submit",["repository":repo,"text":"reverse"],ok:false)
        precondition(owners[1].jobs.count == 1)

        // Change only the fourth saved device. Identical topic names never transfer ownership.
        let fourth = owners[3]
        try await fourth.revokeTrust()
        try await wait("revoke one") { !workers[3].online }
        precondition(owners.prefix(3).allSatisfy { $0.planTarget != nil })
        let key = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        let newStore = TestKeyStore()
        try await stores[3].save(key)
        try await newStore.save(key)
        let replacementWorker = Peer(store:newStore,historyURL:folder.appendingPathComponent("replacement.sqlite"))
        replacementWorker.testing = true
        defer { replacementWorker.stop() }
        try await fourth.hostTrusted("127.0.0.1")
        try await wait("replacement listener") { !fourth.trustedAddress.isEmpty }
        try await replacementWorker.joinTrusted(fourth.trustedAddress)
        try await wait("replacement pairing") { fourth.online && replacementWorker.online }
        try fourth.bind(topic)
        try replacementWorker.bind(topic)
        try await wait("replacement binding") { fourth.planTarget != nil && replacementWorker.lifecycleBinding != nil }
        try stale(fourth,targets[3],plan)
        try stale(fourth,fourth.planTarget!,plan)
        precondition(fourth.jobs.isEmpty && replacementWorker.jobs.isEmpty)
        try check(db.children(of:plan) == final.children)
        let another = try DevPlan(title:"second plan",topic:topic)
        try db.createPlan(another)
        replacementWorker.allow = true
        var received = false
        try fourth.assign(to:fourth.planTarget!,plan:another,repository:repo,text:"new work") { ok,_ in received = ok }
        try await wait("new assignment only") { received }
        try check(db.children(of:another).count == 1 && db.children(of:plan) == final.children)
        precondition(replacementWorker.jobs.count == 1 && replacementWorker.jobs[0].text == "new work")
        print("PASS local plans: 4 isolated members, offline recovery, stale draft, retry, receipt-based 1/4 and replacement")
    }
}
