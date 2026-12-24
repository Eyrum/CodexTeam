import Foundation
import CryptoKit

extension InviteLoopback {
    // Only the negative handoff/archiving probes vary. Production writes always validate.
    enum PlanTestMode: String { case observe, enforce }

    static func checkPlans(mode: PlanTestMode = .observe) async throws {
        try Bridge.prepare()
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
            worker.setIntake(.development,enabled:member != 3,version:worker.intakeVersion)
        }
        let unnamed = owners[0].planTarget!
        try owners[0].renameMember("  前端  ",target:unnamed)
        try owners[1].renameMember("API",target:owners[1].planTarget!)
        try owners[3].renameMember("QA",target:owners[3].planTarget!)
        precondition(owners[0].memberAlias == "前端" && workers.allSatisfy { $0.memberAlias.isEmpty })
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
        try stale(owners[0],unnamed,plan)
        try rejects { try owners[0].renameMember("过期",target:unnamed) }
        try rejects { try owners[0].renameMember("a\nb",target:targets[0]) }
        try rejects { try owners[0].renameMember(String(repeating:"x",count:21),target:targets[0]) }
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
        precondition(owners.allSatisfy { $0.removalImpact == .init(open:1,unsynced:0) })
        let ids = initial.children.map(\.id)
        precondition(Set(ids).count == 4 && initial.accepted == 0 && initial.stage(initial.children[2]) == .delivery)
        workers[2].setIntake(.development,enabled:true,version:workers[2].intakeVersion)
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
        precondition(owners[0].removalImpact == nil)
        try await wait("one member offline") { !workers[0].online }
        precondition(owners[0].memberAlias.isEmpty)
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
        precondition(owners[1].removalImpact == .init(open:0,unsynced:1))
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
        precondition(owners[0].memberAlias == "前端")
        try stale(owners[0],targets[0],plan)
        try act(workers[0],.cancel)
        try await settle(0)
        let reopened = try HistoryStore(url:url)
        try check(reopened.plans() == [plan])
        let final = DevPlan.Progress(children:try reopened.children(of:plan),conflicts:[])
        precondition(final.children.map(\.id) == ids && final.accepted == 1 && final.exceptions == 3)
        precondition(final.children.map(final.stage) == [.cancelled,.accepted,.rejected,.blocked])
        // Additional coordinator connections cannot grant incoming execution or orders.
        for permission in Peer.Intake.allCases {
            owners[1].setIntake(permission,enabled:true,version:owners[1].intakeVersion)
        }
        precondition(owners[1].intake.isEmpty)
        try await call(workers[1],"dev_submit",["repository":repo,"text":"reverse"],ok:false)
        precondition(owners[1].jobs.count == 1)

        // Observe only reads the policy verdict. Enforce also drives the real write paths
        // against the temporary stores, and requires the expected refusal with no changes.
        var probes = 0
        func probe(_ reason: String, read: () throws -> Void, write: () throws -> Void) throws {
            let before = try db.children(of:plan)
            let jobs = (owners + workers).map(\.jobs)
            let plans = try db.plans()
            do {
                switch mode {
                case .observe: try read()
                case .enforce: try write()
                }
                throw Problem("unexpectedly allowed: " + reason)
            } catch let error as Problem where error.localizedDescription == reason {
                probes += 1
            }
            try check(db.children(of:plan) == before && db.plans() == plans)
            precondition((owners + workers).map(\.jobs) == jobs)
        }
        func blocked(_ parent: DevPlan, _ source: DevPlan.Child?, _ index: Int, _ reason: String) throws {
            let peer = owners[index], target = peer.planTarget!
            try probe(reason,read:{
                try db.checkAssignment(parent,target:target,replacing:source)
            },write:{
                try peer.assign(to:target,plan:parent,repository:repo,text:"must not send",replacing:source) { _,_ in
                    preconditionFailure("unexpected callback")
                }
            })
        }
        func prematureArchive() throws {
            try probe("请先关闭所有开发单并等待回执",read:{
                try db.checkArchive(plan,archive:true)
            },write:{ try db.setArchived(true,plan:plan) })
        }
        let invalid = "原单已变化或不可交接，请重新核对"
        try prematureArchive()
        try blocked(plan,final.children[0],1,invalid)
        try blocked(plan,final.children[1],0,invalid)
        try blocked(plan,final.children[2],2,"请交接给其他成员")
        try act(owners[0],.close)
        try act(owners[3],.close)
        try blocked(plan,db.children(of:plan)[0],1,invalid)
        try prematureArchive()
        try await settle(0)
        try await settle(3)
        let source = try db.children(of:plan)[2]
        let other = try DevPlan(title:"separate",topic:topic)
        try db.createPlan(other)
        try blocked(other,source,1,invalid)
        workers[1].setIntake(.development,enabled:false,version:workers[1].intakeVersion)
        var delivered: Bool?
        let successorText = "only this new description"
        try owners[1].assign(to:targets[1],plan:plan,repository:repo,text:successorText,replacing:source) { ok,_ in
            delivered = ok
        }
        try await wait("handoff refused") { delivered != nil }
        let uncertain = try snapshot()
        let reservedID = uncertain.children[4].id
        precondition(delivered == false && uncertain.total == 4 && uncertain.children.count == 5
                     && uncertain.stage(uncertain.children[2]) == .replacing
                     && !workers[1].jobs.contains { $0.id == reservedID })
        workers[1].setIntake(.development,enabled:true,version:workers[1].intakeVersion)
        for _ in 0..<2 {
            try await call(owners[1],"dev_submit",["taskId":reservedID.uuidString,"repository":repo,"text":successorText])
        }
        try await settle(1)
        let replacementJob = workers[1].jobs[0]
        let visible = try replacementJob.json()
        precondition(replacementJob.state == .pending && replacementJob.id != source.id && replacementJob.id == reservedID
                     && workers[1].jobs.filter({ $0.id == reservedID }).count == 1
                     && replacementJob.text == successorText && !visible.contains(source.id.uuidString)
                     && !visible.contains(source.job.text) && !visible.contains(plan.title) && !visible.contains("API"))
        let handoff = try snapshot()
        precondition(handoff.total == 4 && handoff.children.count == 5 && handoff.exceptions == 2
                     && handoff.children[2].successor == replacementJob.id && handoff.children[4].previous == source.id
                     && handoff.stage(handoff.children[2]) == .replaced && handoff.accepted == 1)
        try blocked(plan,source,1,invalid)
        try prematureArchive()
        try workers[1].decide(replacementJob,approve:true)
        try await call(workers[1],"dev_claim",["taskId":replacementJob.id.uuidString,"repository":repo])
        try await settle(1)
        try act(workers[1],.complete)
        try await settle(1)
        try act(owners[1],.accept)
        try await settle(1)
        try act(owners[1],.close)
        try await settle(1)
        let closed = try snapshot()
        precondition(owners.allSatisfy { $0.removalImpact == .init(open:0,unsynced:0) })
        precondition(closed.total == 4 && closed.accepted == 2 && closed.children[2].job == source.job)
        let archived = try db.setArchived(true,plan:plan)
        try check(reopened.plans().contains(archived) && archived.archived)
        try blocked(archived,nil,1,"请先恢复已归档的父任务")
        let restored = try reopened.setArchived(false,plan:archived)
        try check(db.plans().contains(restored) && !restored.archived && restored != plan)
        try blocked(plan,nil,1,"父任务已变化，请重新核对")
        try check(probes == 11 && db.children(of:restored) == closed.children)
        print("PASS plan controls · \(mode.rawValue) · \(probes) probes · retry and handoff 2/4 · archive and restore")

        // Change only the fourth saved device. Identical topic names never transfer ownership.
        let fourth = owners[3]
        try await fourth.revokeTrust()
        precondition(fourth.removalImpact == nil)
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
        precondition(fourth.memberAlias.isEmpty)
        try stale(fourth,targets[3],restored)
        try stale(fourth,fourth.planTarget!,restored)
        precondition(fourth.jobs.isEmpty && replacementWorker.jobs.isEmpty)
        try check(db.children(of:restored) == closed.children)
        let another = try DevPlan(title:"second plan",topic:topic)
        try db.createPlan(another)
        replacementWorker.setIntake(.development,enabled:true,version:replacementWorker.intakeVersion)
        var received = false
        try fourth.assign(to:fourth.planTarget!,plan:another,repository:repo,text:"new work") { ok,_ in received = ok }
        try await wait("new assignment only") { received }
        try check(db.children(of:another).count == 1 && db.children(of:restored) == closed.children)
        precondition(replacementWorker.jobs.count == 1 && replacementWorker.jobs[0].text == "new work")
        print("PASS local plans: 4 isolated members, offline recovery, stale draft, retry, receipt-based 1/4 and replacement")
    }
}
