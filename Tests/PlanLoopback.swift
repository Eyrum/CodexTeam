import Foundation
import CryptoKit

extension InviteLoopback {
    // Only the negative handoff/archiving probes vary. Production writes always validate.
    enum PlanTestMode: String { case observe, enforce }

    static func checkPlans(mode: PlanTestMode = .observe, audit: Bool = false) async throws {
        try Bridge.prepare()
        let topic = try audit ? Topic("团队𠀀","发布_50") : Topic("product","release")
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
        let exports = folder.appendingPathComponent("exports")
        try FileManager.default.createDirectory(at:exports,withIntermediateDirectories:true)
        func check(_ ok: Bool, line: Int = #line) throws {
            if !ok { throw Problem("unexpected plan result at PlanLoopback.swift:\(line)") }
        }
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
        precondition(owners.allSatisfy { $0.removalImpact == .init(open:1,unsynced:0,affected:1) })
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
        // Only the main connection can consume an MCP request, even when
        // all four members are bound to identically named topics.
        let packet = Packet(id:UUID(),kind:"dev_list",text:"{}",topic:topic)
        let request = folder.appendingPathComponent(packet.id.uuidString)
        let scoped = request.appendingPathExtension("scoped")
        try JSONEncoder().encode(packet).write(to:scoped)
        for owner in owners.dropFirst() { Bridge.drain(owner) }
        try check(FileManager.default.fileExists(atPath:scoped.path))
        Bridge.drain(owners[0])
        let reply = try JSONDecoder().decode(Packet.self,from:Data(contentsOf:request.appendingPathExtension("reply")))
        try check(reply.text.contains(ids[0].uuidString) && !ids.dropFirst().contains { reply.text.contains($0.uuidString) })
        try rejects { _ = try owners[0].exportMemberInbox(targets[0],request:.reply(""),to:exports) }
        try rejects { _ = try owners[1].exportMemberInbox(targets[2],to:exports) }
        let round = UUID().uuidString
        let participant = workers[1], participantTarget = participant.planTarget!
        try rejects { _ = try owners[1].exportMemberInbox(targets[1],request:.reply(round),to:exports) }
        try rejects { _ = try participant.exportMemberInbox(participantTarget,request:.reply("not-a-round"),to:exports) }
        try rejects { _ = try participant.exportMemberInbox(workers[2].planTarget!,request:.reply(round),to:exports) }
        try check(FileManager.default.contentsOfDirectory(atPath:exports.path).isEmpty)
        if audit {
            let beforeUpdate = owners.compactMap { InboxSelection($0) }
            try check(beforeUpdate.count == 4)
            // Keep all pairs live. Each worker exports from the primary
            // connection using both the app action and Python/MCP.
            let sha = String(repeating:"a",count:40)
            try await call(workers[1],"dev_report",["taskId":ids[1].uuidString,"prURL":"https://github.com/fixture/project/pull/12",
                                                     "headSHA":sha,"tests":"private-tests"])
            try await settle(1)
            let review = DevPRReview(reviewId:UUID(),reviewedSHA:sha,text:"private-review")
            _ = try owners[1].reviewPR(.request(review),job:owners[1].jobs[0],binding:targets[1].binding)
            try await settle(1)
            let fix = DevPRDelivery(headSHA:String(repeating:"b",count:40),tests:"private-retest")
            let response = DevPRReply(reviewId:review.reviewId,text:"private-reply",delivery:fix)
            _ = try workers[1].reviewPR(.respond(response,reviewedSHA:sha),job:workers[1].jobs[0],
                                        binding:workers[1].lifecycleBinding!)
            try await settle(1)
            for _ in 0..<8 {
                var arrived = false
                try owners[1].assign(to:targets[1],plan:plan,repository:repo,text:"private-extra") { ok,_ in arrived = ok }
                try await wait("extra assignment") { arrived }
            }
            try await settle(1)
            var batchFiles = [String]()
            var wrongMember = ""
            for i in owners.indices {
                let owner = owners[i], worker = workers[i], target = targets[i]
                let original = owner.jobs
                let a = try owner.exportMemberInbox(target,to:exports)
                if i == 0 {
                    let path = try await exportInbox(owner,topic:topic,scope:target.scope,side:"A",round:a.round.uuidString)
                    try check(Data(contentsOf:a.file) == Data(contentsOf:URL(fileURLWithPath:path)))
                    print("PASS inbox A · primary native and MCP files identical")
                }
                let raw = try String(contentsOf:a.file,encoding:.utf8)
                let permissions = try FileManager.default.attributesOfItem(atPath:a.file.path)[.posixPermissions] as? Int
                let sensitive = [topic.projectId,topic.conversationId,plan.title,repo,"private-","confidential",
                                 sha,fix.headSHA,a.round.uuidString,target.scope,target.binding.uuidString,
                                 review.reviewId.uuidString] + owners.flatMap { $0.jobs.map { $0.id.uuidString } }
                try check(permissions == 0o600 && !sensitive.contains { raw.contains($0) })
                try check(a.mapping.count == original.count && original.allSatisfy { job in
                    a.mapping.contains { $0.hasSuffix(job.id.uuidString.prefix(8)) }
                })
                let b = try await exportInbox(worker,topic:topic,scope:target.scope,side:"B",round:a.round.uuidString)
                batchFiles += [a.file.path,b]
                let args = ["Tests/compare_inbox.py","compare",a.file.path,b]
                let text = try await runInboxTool(worker,topic:topic,arguments:args)
                try check(text.contains("两份收件箱记录一致 · \(original.count) 单"))
                try check(text.contains("交付与评审记录一致 1 单") == (i == 1))
                try check(owner.jobs == original && owner.pendingSync.isEmpty && owner.intake.isEmpty)
                if i == 1 {
                    let first = try InboxRecord.load(a.file)
                    let second = try InboxRecord.load(URL(fileURLWithPath:b))
                    let total = first.counts.total, closed = first.counts.closed
                    let baseline = ["--expect-counts",String(total),String(closed)]
                    let accepted = try await runInboxTool(worker,topic:topic,arguments:args + baseline)
                    try check(accepted == text)
                    let originalPair = try InboxComparison(second,first)
                    try check(originalPair.checkingCounts(total:String(total),closed:String(closed)).matched)
                    guard total > 1, let omitted = first.jobs.first(where:{ !$0.value.closed })?.key,
                          second.jobs[omitted] != nil else { throw Problem("缺少可用于核对共同缺单的原单") }
                    let reduced = try [first,second].map { record in
                        let copy = InboxRecord(format:record.format,side:record.side,round:record.round,
                                               topic:record.topic,pair:record.pair,state:record.state,overlap:record.overlap,
                                               jobs:record.jobs.filter { $0.key != omitted })
                        let path = folder.appendingPathComponent(UUID().uuidString + ".json")
                        try copy.encoded().write(to:path,options:.withoutOverwriting)
                        return path.path
                    }
                    let reducedArgs = Array(args.prefix(2)) + reduced
                    let matched = try await runInboxTool(worker,topic:topic,arguments:reducedArgs)
                    try check(matched.contains("两份收件箱记录一致 · \(total-1) 单"))
                    let blocked = try await runInboxTool(worker,topic:topic,arguments:reducedArgs + baseline,expectFailure:true)
                    let countIssues = ["A","B"].map {
                        "\($0) 端预期共 \(total) 单、关闭 \(closed) 单，实际共 \(total-1) 单、关闭 \(closed) 单"
                    }
                    let countLines = ["A","B"].map {
                        "\($0) 端 · 全部 \(total-1) · 已关闭 \(closed) · 待同步 0（待发 0 · 冲突 0 · 重叠 0）"
                    }
                    let expected = (countLines + countIssues.map { "待核对 · " + $0 }).joined(separator:"\n") + "\n"
                    try check(blocked == expected)
                    print("PASS offline inbox baseline · exact counts and both sides missing the same job")

                    let reducedA = try InboxRecord.load(URL(fileURLWithPath:reduced[0]))
                    let reducedB = try InboxRecord.load(URL(fileURLWithPath:reduced[1]))
                    let reducedPair = try InboxComparison(reducedA,reducedB)
                    let checkedPair = reducedPair.checkingCounts(total:String(total),closed:String(closed))
                    try check(reducedPair.matched && !checkedPair.matched && checkedPair.issues == countIssues)
                    let missingB = try InboxComparison(first,reducedB)
                    try check(missingB.issues.contains { $0.contains("B 端缺单") })
                    let checkedMissingB = missingB.checkingCounts(total:String(total),closed:String(closed))
                    try check(checkedMissingB.issues == missingB.issues + Array(countIssues.suffix(1)))
                    let invalid = originalPair.checkingCounts(total:String(total),closed:String(total+1))
                    try check(!invalid.matched && invalid.issues.count == 1)

                    let otherRecord = try InboxRecord.load(URL(fileURLWithPath:batchFiles[0]))
                    let otherCounts = otherRecord.counts
                    try check(otherCounts.total != total)
                    let reducedBatch = Array(batchFiles.prefix(2)) + reduced
                    let batchCommand = ["Tests/compare_inbox.py","compare-many","2"]
                    let rank = first.round < otherRecord.round ? 1 : 2
                    let label = "第 \(rank) 组 · 轮次 \(first.round.prefix(12)) · "
                    for order in [[0,1,2,3],[3,0,1,2]] {
                        let otherA = order.firstIndex(of:0)! + 1
                        let recoveryA = order.firstIndex(of:2)! + 1
                        let recoveryB = order.firstIndex(of:3)! + 1
                        let expectations = ["--expect-counts",String(recoveryB),String(total),String(closed),
                                            "--expect-counts",String(otherA),String(otherCounts.total),String(otherCounts.closed)]
                        let full = try await runInboxTool(worker,topic:topic,
                            arguments:batchCommand + order.map { batchFiles[$0] } + expectations)
                        try check(full.hasPrefix("2 组清单分别一致\n"))
                        let reducedCommand = batchCommand + order.map { reducedBatch[$0] }
                        let withoutCounts = try await runInboxTool(worker,topic:topic,arguments:reducedCommand)
                        try check(withoutCounts.hasPrefix("2 组清单分别一致\n"))
                        let difference = try await runInboxTool(worker,topic:topic,
                            arguments:reducedCommand + expectations,expectFailure:true)
                        try check(difference.hasPrefix("待核对 · 2 个轮次中 1 组一致\n"))
                        let expectedLines = ["输入位置 · A 端第 \(recoveryA) 份，B 端第 \(recoveryB) 份"]
                            + countLines + countIssues.map { "待核对 · " + $0 }
                        try check(difference.components(separatedBy:"\n").filter { $0.hasPrefix(label) }
                            == expectedLines.map { label + $0 })
                        try check(!difference.contains(folder.path) && !difference.contains(first.round))
                    }
                    print("PASS E2E batch recovery counts · reordered exported records, shared omissions and Swift issue preservation")
                    let other = try await exportInbox(workers[2],topic:topic,scope:targets[2].scope,side:"B",round:a.round.uuidString)
                    wrongMember = other
                    let wrong = try await runInboxTool(worker,topic:topic,arguments:Array(args.dropLast()) + [other],expectFailure:true)
                    try check(wrong.contains("不同绑定"))
                }
                print("PASS member inbox · \(target.member) · \(ids[i].uuidString.prefix(8)) · jobs=\(original.count) · native A and B")
            }
            func compareBatch(_ paths: [String], _ expected: Int, _ marker: String, blocked: Bool = false) async throws {
                let files = paths.map { URL(fileURLWithPath:$0) }
                let batch = try InboxBatchComparison(files:files.reversed(),expected:expected)
                let lines = [batch.summary] + batch.lines + ["仅反映导出时的记录，成员身份、平台提交和 CI 仍需独立核对"]
                let failedLabels = Set(batch.entries.filter { !$0.matched }.map(\.label))
                for order in [paths,Array(paths.reversed())] {
                    let args = ["Tests/compare_inbox.py","compare-many",String(expected)] + order
                    let result = try await runInboxTool(participant,topic:topic,arguments:args,expectFailure:blocked)
                    let records = try order.map { try InboxRecord.load(URL(fileURLWithPath:$0)) }
                    let rounds = Set(records.map(\.round)).sorted()
                    let positions = rounds.enumerated().compactMap { index, round -> String? in
                        let label = "第 \(index+1) 组 · 轮次 \(round.prefix(12))"
                        guard rounds.count != expected || failedLabels.contains(label) else { return nil }
                        let sources = ["A","B"].compactMap { side -> String? in
                            let numbers = records.indices.filter {
                                records[$0].round == round && records[$0].side.rawValue == side
                            }.map { String($0+1) }
                            return numbers.isEmpty ? nil : "\(side) 端第 \(numbers.joined(separator:"、")) 份"
                        }
                        return label + " · 输入位置 · " + sources.joined(separator:"，")
                    }
                    let reported = result.components(separatedBy:"\n")
                    try check(batch.matched == !blocked && result.contains(marker))
                    try check(reported.filter { $0.contains(" · 输入位置 · ") } == positions)
                    try check(reported.filter { !$0.contains(" · 输入位置 · ") }.joined(separator:"\n") == lines.joined(separator:"\n") + "\n")
                    try check(!result.contains(folder.path) && !result.contains("private-") && !result.contains(topic.projectId))
                }
                print("PASS batch inbox · \(batch.summary) · \(marker)")
            }
            for count in 2...4 {
                try await compareBatch(Array(batchFiles.prefix(2*count)),count,"交付与评审记录一致 1 单")
            }
            try await compareBatch(Array(batchFiles.dropLast()),4,"缺少 B 端",blocked:true)
            try await compareBatch(Array(batchFiles.dropLast(2)),4,"实际 3 个",blocked:true)
            try await compareBatch(batchFiles + Array(batchFiles.prefix(2)),4,"轮次重复",blocked:true)
            var mismatched = batchFiles
            mismatched[3] = wrongMember
            try await compareBatch(mismatched,4,"不同绑定",blocked:true)
            print("PASS batch inbox positions · exact input indices in both orders")
            let invalidFile = folder.appendingPathComponent("private-malformed.json")
            let missingFile = folder.appendingPathComponent("private-missing.json")
            try Data("private-malformed".utf8).write(to:invalidFile,options:.withoutOverwriting)
            let files = [invalidFile,URL(fileURLWithPath:batchFiles[0]),missingFile,
                         URL(fileURLWithPath:batchFiles[1]),exports]
            for (order,positions) in [(files,"1、3、5"),([files[1],files[2],files[0],files[3],files[4]],"2、3、5")] {
                let expected = "第 \(positions) 份清单无法读取或格式无效，请检查原始文件"
                do {
                    _ = try InboxBatchComparison(files:order,expected:2)
                    throw Problem("批量核对错误地接受了异常文件")
                } catch let problem as Problem {
                    try check(problem.localizedDescription == expected)
                }
                let args = ["Tests/compare_inbox.py","compare-many","2"] + order.map(\.path)
                let text = try await runInboxTool(participant,topic:topic,arguments:args,expectFailure:true)
                try check(text == "待核对 · \(expected)\n")
            }
            print("PASS batch invalid files · Swift and CLI report all input positions without file details")
            let selected = owners.compactMap { InboxSelection($0) }
            try check(selected.count == 4 && !beforeUpdate[1].isCurrent)
            let batches = folder.appendingPathComponent("batches")
            let replies = folder.appendingPathComponent("replies")
            let fm = FileManager.default
            try fm.createDirectory(at:batches,withIntermediateDirectories:false)
            try fm.createDirectory(at:replies,withIntermediateDirectories:false)
            for invalid in [beforeUpdate, [selected[0]], [selected[0],selected[0]]] {
                try rejects { _ = try InboxSelection.export(invalid,in:batches) }
            }
            try rejects { _ = try InboxSelection.export(selected,in:batches.appendingPathComponent("absent")) }
            try check(fm.contentsOfDirectory(atPath:batches.path).isEmpty)
            var issued = Set<UUID>()
            for indices in [[3,1],[1,0,3],[3,2,1,0]] {
                let chosen = indices.map { selected[$0] }
                let results = try InboxSelection.export(chosen,in:batches)
                try check(results.map(\.target.member) == indices.sorted().map { $0+1 })
                let directory = results[0].output.file.deletingLastPathComponent()
                let names = try fm.contentsOfDirectory(atPath:directory.path)
                try check(Set(names) == Set(results.map { $0.output.file.lastPathComponent }))
                try check(fm.attributesOfItem(atPath:directory.path)[.posixPermissions] as? Int == 0o700)
                var paths = [URL]()
                for item in results {
                    let i = item.target.member-1, a = item.output
                    try check(a.side == .coordinator && issued.insert(a.round).inserted)
                    try check(fm.attributesOfItem(atPath:a.file.path)[.posixPermissions] as? Int == 0o600)
                    let raw = try String(contentsOf:a.file,encoding:.utf8)
                    let sensitive = [repo,topic.projectId,topic.conversationId,plan.title,sha,fix.headSHA,"private-",
                                     item.target.scope,item.target.binding.uuidString] + results.map { $0.output.round.uuidString }
                        + owners.flatMap { $0.jobs.map { $0.id.uuidString } }
                    try check(!sensitive.contains { raw.contains($0) } && !raw.contains(item.target.label))
                    let b = try workers[i].exportMemberInbox(workers[i].planTarget!,request:.reply(a.round.uuidString),to:replies)
                    try check(Set(a.mapping) == Set(b.mapping) && a.mapping.count == owners[i].jobs.count)
                    paths += [a.file,b.file]
                }
                let report = try InboxBatchComparison(files:paths,expected:indices.count)
                try check(report.matched && report.lines.contains { $0.contains("交付与评审记录一致 1 单") })
                let originals = results.map(\.original)
                let responses = paths.enumerated().compactMap { $0.offset % 2 == 1 ? $0.element : nil }
                let pinned = try InboxReplyComparison(originals:originals,replies:responses.reversed())
                try check(pinned.matched && Set(pinned.entries.keys) == Set(indices.map { $0+1 }))
                try check(pinned.entries[2]?.message.contains("交付与评审记录一致 1 单") == true)
                let incomplete = try InboxReplyComparison(originals:originals,replies:Array(responses.dropFirst()))
                try check(!incomplete.matched && incomplete.entries[results[0].target.member]?.message.contains("缺少") == true)
                let extra = try InboxReplyComparison(originals:originals,replies:responses + [URL(fileURLWithPath:wrongMember)])
                try check(!extra.matched && extra.foreign == 1 && extra.entries.values.allSatisfy(\.matched))
                if results.count == 4 {
                    let b = try InboxRecord.load(responses[1])
                    guard b.jobs.count > 1, let omitted = b.jobs.keys.sorted().first else { throw Problem("缺少可核对的回传单") }
                    let different = InboxRecord(format:b.format,side:b.side,round:b.round,topic:b.topic,pair:b.pair,
                                                state:b.state,overlap:b.overlap,jobs:b.jobs.filter { $0.key != omitted })
                    let disputed = replies.appendingPathComponent("private-disputed.json")
                    try different.encoded().write(to:disputed,options:.withoutOverwriting)
                    let mixed = try InboxReplyComparison(originals:originals.reversed(),replies:[disputed,responses[0],responses[0]])
                    try check(!mixed.matched && mixed.summary == "待核对 · 0/4 组一致\n缺件 · 成员 3、4\n重复 · 成员 1\n差异 · 成员 2")
                    try check(mixed.entries[1]?.filesToInspect == [responses[0],responses[0]] &&
                              mixed.entries[2]?.filesToInspect == [disputed] && mixed.entries[2]?.message.contains("B 端缺单") == true &&
                              mixed.entries[3]?.filesToInspect.isEmpty == true && mixed.entries[4]?.filesToInspect.isEmpty == true)
                    print("PASS batch reply diagnostics · ordered missing, duplicate and differing members")
                }
                print("PASS batch replies · members \(results.map(\.target.member)) · reversed, missing and foreign")
                let args = ["Tests/compare_inbox.py","compare-many",String(indices.count)] + paths.reversed().map(\.path)
                let text = try await runInboxTool(participant,topic:topic,arguments:args)
                try check(text.hasPrefix(([report.summary]+report.lines).joined(separator:"\n") + "\n"))
                try check(selected.allSatisfy { $0.isCurrent } && owners.allSatisfy { $0.intake.isEmpty })
                print("PASS batch export · members \(results.map(\.target.member)) · independent rounds, Swift and Python")
            }
            try check(issued.count == 9)
            let savedBatches = try fm.contentsOfDirectory(atPath:batches.path).sorted()
            try check(savedBatches.count == 3)
            let staleTarget = targets[1]
            try owners[1].bind(nil)
            try await wait("export unbind") { participant.waitingForTopic }
            try rejects { _ = try InboxSelection.export(selected,in:batches) }
            try rejects { _ = try owners[1].exportMemberInbox(staleTarget,to:exports) }
            try rejects { _ = try participant.exportMemberInbox(participantTarget,request:.reply(round),to:exports) }
            try owners[1].bind(topic)
            try await wait("export rebound") { owners[1].planTarget != nil && participant.planTarget != nil }
            try rejects { _ = try InboxSelection.export(selected,in:batches) }
            let reboundSelections = owners.compactMap { InboxSelection($0) }
            try check(reboundSelections.count == 4)
            try rejects { _ = try owners[1].exportMemberInbox(staleTarget,to:exports) }
            try rejects { _ = try participant.exportMemberInbox(participantTarget,request:.reply(round),to:exports) }
            let rebound = participant.planTarget!
            try participant.bind(nil)
            try await wait("export reverse unbind") { owners[1].waitingForTopic }
            try rejects { _ = try participant.exportMemberInbox(rebound,request:.reply(round),to:exports) }
            try participant.bind(topic)
            try await wait("export reverse rebound") { owners[1].planTarget != nil && participant.planTarget != nil }
            try rejects { _ = try InboxSelection.export(reboundSelections,in:batches) }
            try check(fm.contentsOfDirectory(atPath:batches.path).sorted() == savedBatches)
            print("PASS batch selection · changed jobs, duplicate, missing parent, local and remote rebind")
            try rejects { _ = try participant.exportMemberInbox(rebound,request:.reply(round),to:exports) }
            try check(FileManager.default.contentsOfDirectory(atPath:exports.path).count == 4)
            print("PASS member inbox isolation · main only, wrong member, same round, local and remote rebind")
            return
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
        precondition(owners[1].removalImpact == .init(open:0,unsynced:1,affected:1))
        let pending = try owners[1].exportMemberInbox(targets[1],to:exports)
        try check(String(contentsOf:pending.file,encoding:.utf8).contains("\"sync\":\"pending\""))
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
        // Snapshot on the main actor before the close acknowledgement can be handled.
        let pendingCopy = folder.appendingPathComponent("plan-pending")
        let archivedCopy = folder.appendingPathComponent("plan-archived")
        guard let revision = owners[1].pendingSync[replacementJob.id] else { throw Problem("缺少关闭回执的待发版本") }
        if mode == .observe { try runSnapshot("create",url,pendingCopy) }
        try await settle(1)
        let closed = try snapshot()
        precondition(owners.allSatisfy { $0.removalImpact == .init(open:0,unsynced:0,affected:0) })
        precondition(closed.total == 4 && closed.accepted == 2 && closed.children[2].job == source.job)
        let disputed = DevPlan.Progress(children:closed.children,conflicts:[source.id])
        guard disputed.accepted == 1 && disputed.stage(closed.children[4]) == .conflict else {
            throw Problem("交接原单冲突仍计入验收")
        }
        try check(disputed.exceptions == 3 && disputed.reminder(for:closed.children[4],connected:true,archived:false) == .checkHistory)
        try check(DevPlan.Progress(children:closed.children,conflicts:[source.id,replacementJob.id]).exceptions == 3)
        let archived = try db.setArchived(true,plan:plan)
        if mode == .observe { try runSnapshot("create",url,archivedCopy) }
        try check(reopened.plans().contains(archived) && archived.archived)
        try blocked(archived,nil,1,"请先恢复已归档的父任务")
        let restored = try reopened.setArchived(false,plan:archived)
        try check(db.plans().contains(restored) && !restored.archived && restored != plan)
        try blocked(plan,nil,1,"父任务已变化，请重新核对")
        try check(probes == 11 && db.children(of:restored) == closed.children)
        print("PASS plan controls · \(mode.rawValue) · \(probes) probes · retry and handoff 2/4 · archive and restore")

        // Change only the fourth saved device. Identical topic names never transfer ownership.
        let fourth = owners[3], former = workers[3].planTarget!
        let previousBatch = owners.compactMap { InboxSelection($0) }
        try check(previousBatch.count == 4)
        try await fourth.revokeTrust(confirming:fourth.removalConfirmation)
        try rejects { _ = try InboxSelection.export(previousBatch,in:exports) }
        try rejects { _ = try fourth.exportMemberInbox(targets[3],to:exports) }
        precondition(fourth.removalImpact == nil)
        try await wait("revoke one") { !workers[3].online }
        try rejects { _ = try workers[3].exportMemberInbox(former,request:.reply(round),to:exports) }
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
        try check(InboxSelection(fourth) == nil)
        try check(db.children(of:restored) == closed.children)
        let another = try DevPlan(title:"second plan",topic:topic)
        try db.createPlan(another)
        replacementWorker.setIntake(.development,enabled:true,version:replacementWorker.intakeVersion)
        var received = false
        try fourth.assign(to:fourth.planTarget!,plan:another,repository:repo,text:"new work") { ok,_ in received = ok }
        try await wait("new assignment only") { received }
        try check(db.children(of:another).count == 1 && db.children(of:restored) == closed.children)
        precondition(replacementWorker.jobs.count == 1 && replacementWorker.jobs[0].text == "new work")
        try rejects { _ = try InboxSelection.export(previousBatch,in:exports) }
        print("PASS batch replacement · revoked, empty and replaced connections isolated")
        try rejects { _ = try fourth.exportMemberInbox(targets[3],to:exports) }
        let newExport = try fourth.exportMemberInbox(fourth.planTarget!,to:exports)
        try check(newExport.mapping.count == 1 && newExport.mapping[0].hasSuffix(fourth.jobs[0].id.uuidString.prefix(8)))
        let number = newExport.round.uuidString
        try rejects { _ = try replacementWorker.exportMemberInbox(former,request:.reply(number),to:exports) }
        let b = try replacementWorker.exportMemberInbox(replacementWorker.planTarget!,request:.reply(number),to:exports)
        try check(b.mapping == newExport.mapping && b.side == .participant && b.round == newExport.round)
        try check(FileManager.default.contentsOfDirectory(atPath:exports.path).count == 3)
        print("PASS member export · pending ACK, revocation, stale targets and replacement A/B")
        print("PASS local plans: 4 isolated members, offline recovery, stale draft, retry, receipt-based 1/4 and replacement")

        guard mode == .observe else { return }
        // The refused reverse offer is also kept locally as an outgoing draft.
        let workerRecords = workers[1].jobs
        try check(workerRecords.filter(\.incoming).count == 2)
        try check(workerRecords.contains { $0.id == replacementJob.id && $0.closed == true })
        owners[1].stop()
        workers[1].stop()
        let worker = workers[1], target = targets[1]
        let pendingDir = folder.appendingPathComponent("restored-pending")
        let archiveDir = folder.appendingPathComponent("restored-archive")
        try runSnapshot("restore",pendingCopy,pendingDir)
        try runSnapshot("restore",archivedCopy,archiveDir)
        let pendingURL = pendingDir.appendingPathComponent("events.sqlite")
        let pendingDB = try HistoryStore(url:pendingURL)
        let archiveDB = try HistoryStore(url:archiveDir.appendingPathComponent("events.sqlite"))
        let waiting = DevPlan.Progress(children:try pendingDB.children(of:plan),conflicts:[])
        let saved = DevPlan.Progress(children:try archiveDB.children(of:archived),conflicts:[])
        try check(pendingDB.plans().contains(plan) && pendingDB.pendingJobs(in:target.scope) == [replacementJob.id:revision])
        try check(waiting.children.count == 5 && waiting.pendingCount == 1 && waiting.accepted == 1 && waiting.total == 4)
        try check(waiting.stage(waiting.children[4]) == .syncing && waiting.exceptions == 2)
        try rejects { try pendingDB.setArchived(true,plan:plan) }
        try check(archiveDB.plans().contains(archived) && saved.children == closed.children && saved.pendingCount == 0)
        try check(saved.accepted == 2 && saved.total == 4 && saved.exceptions == 2)
        let chain = saved.chains.first { $0.matches(source.id.uuidString) }
        try check(chain?.history.map(\.id) == [source.id] && chain?.current.id == replacementJob.id)
        try rejects { try archiveDB.checkAssignment(archived,target:target,replacing:nil) }

        // Replay the earlier copy to the original member, who has already seen the close.
        let recovered = Peer(member:target.member,store:stores[1],historyURL:pendingURL)
        recovered.testing = true
        defer { recovered.stop() }
        try await recovered.hostTrusted("127.0.0.1")
        try await wait("restored plan listener") { !recovered.trustedAddress.isEmpty }
        try await worker.joinTrusted(recovered.trustedAddress)
        try await wait("restored plan receipt",seconds:10) {
            recovered.tick(); worker.tick()
            return recovered.planTarget?.scope == target.scope && worker.lifecycleBinding != nil
                && recovered.pendingSync.isEmpty && worker.pendingSync.isEmpty
        }
        try check(recovered.syncConflicts.isEmpty && worker.syncConflicts.isEmpty)
        try check(recovered.memberAlias == target.alias)
        try check(worker.jobs == workerRecords)
        try check(worker.historyStore().plans().isEmpty)
        try check(pendingDB.pendingJobs(in:target.scope).isEmpty)
        let after = DevPlan.Progress(children:try pendingDB.children(of:plan),conflicts:[])
        try check(after.children == saved.children)
        try check(after.pendingCount == 0 && after.accepted == 2)
        try check(archiveDB.plans().contains(archived) && db.plans().contains(restored))
        print("PASS plan restore · \(source.id.uuidString.prefix(8)) → \(replacementJob.id.uuidString.prefix(8)) · pending 1 → 0 · accepted 1/4 → 2/4 · archived 2/4")
    }
}
