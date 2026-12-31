import CryptoKit
import Foundation

extension InviteLoopback {
    static func checkTopicRoundTrip() async throws {
        let key = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        let a = Peer(store:TestKeyStore(key:key),historyURL:Bridge.folder.appendingPathComponent("roundtrip-a.sqlite"),
                     quota:ModelQuota(limit:1))
        let b = Peer(store:TestKeyStore(key:key),historyURL:Bridge.folder.appendingPathComponent("roundtrip-b.sqlite"),
                     quota:ModelQuota(limit:1))
        let original = try Topic("release","original"), empty = try Topic("release","empty")
        let peers = [a,b]
        for peer in peers { peer.testing = true }
        a.testTextResult = (true,"BX-703","fixture")
        b.testTextResult = (true,"AX-391","fixture")
        defer { b.stop(); a.stop() }
        func ready(_ topic: Topic) -> Bool {
            for peer in peers { peer.tick() }
            return peers.allSatisfy {
                $0.online && $0.trustedMode && $0.topic == topic && $0.lifecycleBinding != nil &&
                $0.pendingSync.isEmpty && $0.syncConflicts.isEmpty
            }
        }
        let request = #"""
        import json
        import os
        import subprocess
        import sys
        sys.path.insert(0, "Tests")
        from check_inbox import APP
        name, fields, rejection, expected, wake = sys.argv[1:]
        if wake:
            os.environ["CODEX_TEAM_WAKE"] = wake
        request = dict(jsonrpc="2.0", id=1, method="tools/call",
                       params=dict(name=name, arguments=json.loads(fields)))
        raw = subprocess.check_output([APP, "--mcp"], input=json.dumps(request) + "\n", text=True, timeout=10)
        reply = json.loads(raw)
        result = reply.get("result", {})
        if reply.get("id") != 1 or result.get("isError") is not bool(rejection):
            sys.exit("MCP 回执状态不符")
        message = result["content"][0]["text"]
        if rejection:
            if name == "context_publish" and message.startswith("reviewId="):
                message = message.partition("\n")[2]
            if message != rejection:
                sys.exit("MCP 拒绝原因不符")
        if expected and message != expected:
            sys.exit("MCP 回执正文不符")
        print("ok")
        """#
        func callMCP(_ peer: Peer, _ name: String, _ fields: [String:String],
                     rejection: String = "", expected: String = "", wake: String = "") async throws {
            let json = String(decoding:try JSONEncoder().encode(fields),as:UTF8.self)
            let output = try await runInboxTool(peer,topic:original,arguments:["-c",request,name,json,rejection,expected,wake])
            guard output == "ok\n" else { throw Problem("主题往返 · \(name) 回执不符") }
        }
        func mcp(_ peer: Peer, _ name: String, _ fields: [String:String], topic: Topic? = nil,
                 rejection: String = "") async throws {
            let target = topic ?? original
            var arguments = fields
            arguments["projectId"] = target.projectId
            arguments["conversationId"] = target.conversationId
            try await callMCP(peer,name,arguments,rejection:rejection)
        }
        func checkLists(_ topic: Topic, closedOrder: UUID? = nil) async throws {
            let count = closedOrder == nil ? 0 : 1
            let summary = "全部 \(count) · 待我处理 0 · 待同步 0 · 已关闭 \(count)"
            for peer in peers {
                let args = [
                    "Tests/check_inbox.py",topic.projectId,topic.conversationId,
                    "--require-ready","--expect",String(count),"0","0",String(count)
                ]
                let prefix = closedOrder.map { String($0.uuidString.prefix(8)).lowercased() }
                let roundArgs = prefix.map { ["--expect-rounds",$0,"questions"] } ?? []
                let output = try await runInboxTool(peer,topic:topic,arguments:args + (prefix == nil ? [] : roundArgs + ["2"]))
                let details = output.components(separatedBy:"\n").filter { $0.contains(" · 提问 ") }
                let expected = closedOrder.map { ["\($0.uuidString.prefix(8)) · 进度序号 2 · 提问 2 轮 · 答复 2 轮"] } ?? []
                guard output.contains("可信连接"), output.contains("与本机应用一致"),
                      details == expected, output.contains("本机原单核对") == (closedOrder != nil),
                      output.contains("双方已绑定同一主题"), output.contains(summary),
                      output.contains("PASS 本机筛选与全量摘要一致"), ready(topic),
                      !output.contains("demo/project"), !output.contains("topic roundtrip fixture")
                else { throw Problem("主题往返 · \(topic.conversationId) 清单不符") }
                if let prefix {
                    let failure = try await runInboxTool(peer,topic:topic,arguments:args + roundArgs + ["1"],expectFailure:true)
                    guard failure.components(separatedBy:"\n").contains("未通过 · \(prefix) 提问轮数不符，预期 1，实际 2"),
                          !failure.contains("PASS 本机") else { throw Problem("错误提问轮数未被拦截") }
                }
            }
        }

        try await a.hostTrusted("127.0.0.1")
        try await wait("topic roundtrip listener") { !a.trustedAddress.isEmpty }
        try await b.joinTrusted(a.trustedAddress)
        try await wait("topic roundtrip connect") { a.online && b.online }
        func checkText(from sender: Peer, to receiver: Peer, tool: String, kind: String,
                       text: String, expected: String) async throws {
            guard receiver.intake.isEmpty, receiver.remaining == 1 else { throw Problem("文本接单初始状态不符") }
            receiver.setIntake(.text,enabled:true,version:receiver.intakeVersion)
            try await callMCP(sender,tool,["text":text],expected:expected)
            guard sender.history.suffix(3) == ["发出 · \(kind) · \(text)","对端已接单","回执 · \(expected)"],
                  receiver.history.suffix(2) == ["接单 · \(kind) · \(text)","本机结果 · \(expected)"],
                  receiver.remaining == 0, !receiver.busy
            else { throw Problem("双向文本 · \(tool) 的接单、结果或回执不符") }
            receiver.setIntake(.text,enabled:false,version:receiver.intakeVersion)
            let received = receiver.history
            try await callMCP(sender,tool,["text":"权限关闭后的合成请求"],rejection:"对端未开启文本任务")
            guard receiver.intake.isEmpty, receiver.history == received
            else { throw Problem("双向文本 · 关闭接单后仍收到请求") }
        }
        guard peers.allSatisfy({ $0.trustedMode && $0.topic == nil }) else { throw Problem("双向文本需要未绑定的可信连接") }
        try await checkText(from:a,to:b,tool:"team_ask",kind:"ask",text:"只返回 AX- 后接 23 × 17 的结果",expected:"AX-391")
        try await checkText(from:b,to:a,tool:"task_delegate",kind:"delegate",text:"只返回 BX- 后接 37 × 19 的结果",expected:"BX-703")
        print("PASS E2E bidirectional text · trusted unbound MCP, fixture results and intake refusal")

        for peer in peers { try peer.bind(original) }
        try await wait("topic roundtrip original") { ready(original) }

        let repository = "demo/project"
        var draft = DevSubmissionDraft()
        draft.repository = repository
        draft.text = "topic roundtrip fixture"
        let taskID = draft.taskID
        let task = ["taskId":taskID.uuidString]
        func current(_ peer: Peer) throws -> (job: DevJob, binding: UUID) {
            guard peer.jobs.count == 1, let job = peer.jobs.first, job.id == taskID,
                  let binding = peer.lifecycleBinding else { throw Problem("主题往返 · 原单或绑定不符") }
            return (job,binding)
        }
        func progress(_ sequence: Int, _ phase: String, _ message: String) async throws {
            try await mcp(b,"dev_progress",task.merging(["phase":phase,"message":message]) { old,_ in old })
            try await wait("topic roundtrip progress \(sequence)") {
                ready(original) && peers.allSatisfy {
                    $0.jobs.first?.progress?.seq == sequence &&
                    $0.jobs.first?.progress?.phase == phase &&
                    $0.jobs.first?.progress?.message == message
                }
            }
        }
        func confirm(_ peer: Peer, _ action: DevLifecycle.Action, note: String = "") throws {
            let (job,binding) = try current(peer)
            try peer.confirmLifecycle(action,job:job,binding:binding,note:note)
        }

        let sentDraft = draft.fields
        try await mcp(a,"dev_submit",sentDraft,rejection:"taskId=\(taskID) · 对端未开启新开发单")
        guard a.jobs.map(\.id) == [taskID], a.jobs.first?.state == .sending, b.jobs.isEmpty,
              a.refusedOffers == [taskID], draft.fields == sentDraft else { throw Problem("开发单草稿 · 拒收后原编号或草稿变化") }
        try await mcp(a,"dev_status",task,rejection:"taskId=\(taskID) · 当前主题没有该开发单")
        guard a.refusedOffers == [taskID], a.inbox.first?.attention == .checkDelivery,
              b.refusedOffers.isEmpty, b.jobs.isEmpty, b.intake.isEmpty else {
            throw Problem("刷新状态丢失拒收原因或意外发单")
        }
        let senderBinding = a.bindingID
        try b.bind(nil)
        try await wait("refusal scope remote unbind") { a.waitingForTopic }
        try b.bind(original)
        try await wait("refusal scope remote rebind") { ready(original) }
        guard a.bindingID == senderBinding, a.refusedOffers.isEmpty, b.refusedOffers.isEmpty,
              a.jobs.map(\.id) == [taskID], a.jobs.first?.state == .sending, b.jobs.isEmpty, b.intake.isEmpty else {
            throw Problem("对端重绑同一主题后仍保留旧拒收提示，或丢失发单原单")
        }
        try await mcp(a,"dev_submit",sentDraft,rejection:"taskId=\(taskID) · 对端未开启新开发单")
        guard a.refusedOffers == [taskID], b.jobs.isEmpty else { throw Problem("重绑后的新拒收没有记在发单原单") }
        b.setIntake(.development,enabled:true,version:b.intakeVersion)
        try await mcp(a,"dev_submit",draft.fields)
        guard a.refusedOffers.isEmpty else { throw Problem("原单重试成功后仍提示拒收") }
        draft.text = "edited before handling the receipt"
        guard !draft.acknowledge(sentDraft), draft.text == "edited before handling the receipt",
              draft.taskID != taskID else { throw Problem("开发单草稿 · 原回执清空了新草稿") }
        try await mcp(a,"dev_submit",sentDraft)
        guard a.jobs.map(\.id) == [taskID], a.jobs.first?.state == .pending, b.jobs.map(\.id) == [taskID] else {
            throw Problem("开发单草稿 · 按原编号重试产生重复单")
        }
        print("PASS E2E draft retry · same order ID on both peers after refusal and old receipt")
        print("PASS E2E refusal scope · failed refresh preserves evidence, remote rebind clears it, same ID retries")
        func checkOverviewFilters(_ overview: RecoveryOverview, groups: Set<DevInboxItem.Filter>,
                                  status: String?, phase: String) throws {
            for group in DevInboxItem.Filter.allCases {
                let expected = groups.contains(group) ? [taskID] : []
                guard overview.visible(group).map(\.id) == expected else {
                    throw Problem("恢复核对 · \(phase) · \(group.label) 原单编号不符")
                }
            }
            guard overview.rows.map(\.id) == (groups.contains(.all) ? [taskID] : []),
                  overview.attention == (groups.contains(.attention) ? 1 : 0),
                  overview.sync == (groups.contains(.sync) ? 1 : 0),
                  overview.closed == (groups.contains(.closed) ? 1 : 0),
                  overview.rows.first?.status == status else {
                throw Problem("恢复核对 · \(phase) · 总数、角色或同步原因不符")
            }
        }
        let incoming = try current(b).job
        guard incoming.incoming && incoming.state == .pending else { throw Problem("主题往返 · 原单方向或状态不符") }
        try b.decide(incoming,approve:true)
        guard let approval = b.recoveryOverview(for:b.bindingID) else { throw Problem("恢复核对 · 接单方批准后缺少摘要") }
        try checkOverviewFilters(approval,groups:[.all,.attention,.sync],
                                 status:"接单方 · 待我处理 · 等待回执",phase:"批准待回执")
        try await wait("topic roundtrip approval") { ready(original) && a.jobs.first?.state == .approved }
        try await mcp(b,"dev_claim",task.merging(["repository":repository]) { old,_ in old })
        try await progress(1,"testing","核对原单")

        let question = DevClarification(questionId:UUID(),text:"测试验收范围？")
        let answer = DevClarification(questionId:question.questionId,text:"只读检查")
        let help = DevClarification(questionId:UUID(),text:"如何核对恢复？",kind:.help)
        let advice = DevClarification(questionId:help.questionId,text:"比对进度和问答",kind:.advice)
        func checkOverview(expectOrder: Bool, staleBindings: [UUID]) throws {
            for (peer, stale) in zip(peers,staleBindings) {
                let version = peer.intakeVersion
                guard peer.canRecoverReceipt, peer.recoveryOverview(for:stale) == nil,
                      let overview = peer.recoveryOverview(for:peer.bindingID),
                      peer.intake.isEmpty, peer.intakeVersion == version else {
                    throw Problem("恢复核对 · 绑定或接单权限不符")
                }
                let role = peer === a ? "发单方" : "接单方"
                try checkOverviewFilters(overview,groups:expectOrder ? [.all,.closed] : [],
                                         status:expectOrder ? "\(role) · 已关闭" : nil,
                                         phase:expectOrder ? "\(role)恢复原单" : "切换至空主题")
                if expectOrder {
                    guard let row = overview.rows.first, row.id == taskID,
                          row.sequence == 2, row.questions == 2, row.answers == 2,
                          row.reviews == 0, row.replies == 0 else {
                        throw Problem("恢复核对 · 原单编号、进度、问答或评审数量不符")
                    }
                }
                for round in [question,help] {
                    let query = "q:" + round.questionId.uuidString.prefix(8).lowercased()
                    let matches = peer.inbox.filter { $0.matches(.closed) && $0.matchesSearch(query) }
                    guard matches.map(\.id) == (expectOrder ? [taskID] : []) else {
                        throw Problem("恢复核对 · 问答搜索未限定在当前主题")
                    }
                }
            }
        }
        func discuss(_ peer: Peer, _ name: String, _ item: DevClarification) async throws {
            try await mcp(peer,name,task.merging(["questionId":item.questionId.uuidString,"text":item.text]) { old,_ in old })
        }
        func checkUnanswered(_ unanswered: Bool) throws {
            for peer in peers {
                guard let overview = peer.recoveryOverview(for:peer.bindingID), let row = overview.rows.first,
                      overview.visible(.all,missingReplyOnly:true).map(\.id) == (unanswered ? [taskID] : []),
                      overview.visible(.attention,missingReplyOnly:true).map(\.id) == (unanswered && peer === a ? [taskID] : []),
                      overview.visible(.closed,missingReplyOnly:true).isEmpty,
                      row.status.contains("提问未见回复") == unanswered else { throw Problem("恢复核对 · 未答提问筛选不符") }
            }
        }
        try await discuss(b,"dev_clarify",question)
        try await wait("topic roundtrip question") { ready(original) && a.jobs.first?.unanswered == question }
        try checkUnanswered(true)
        try await discuss(a,"dev_answer",answer)
        try await wait("topic roundtrip answer") { ready(original) && b.jobs.first?.answers == [answer] }
        try checkUnanswered(false)
        print("PASS inbox unanswered questions · both peers, attention intersection and reply clears filter")
        try await discuss(b,"dev_request_help",help)
        try await wait("topic roundtrip help") { ready(original) && a.jobs.first?.helpToReview == help }
        let (helpJob,helpBinding) = try current(a)
        try a.resolveHelp(job:helpJob,binding:helpBinding,advice:advice.text)
        try await wait("topic roundtrip advice") { ready(original) && b.jobs.first?.answers == [answer,advice] }
        try await progress(2,"waiting_approval","只读核对完成")

        let completion = "保留原单、进度与两组问答"
        try confirm(b,.complete,note:completion)
        try await wait("topic roundtrip completion") { ready(original) && a.jobs.first?.state == .completed }
        try confirm(a,.accept)
        try await wait("topic roundtrip acceptance") { ready(original) && b.jobs.first?.accepted == true }
        try confirm(a,.close)
        guard let closing = a.recoveryOverview(for:a.bindingID) else { throw Problem("恢复核对 · 发单方关闭后缺少摘要") }
        try checkOverviewFilters(closing,groups:[.all,.sync,.closed],
                                 status:"发单方 · 已关闭 · 等待回执",phase:"关闭待回执")
        try await wait("topic roundtrip close") { ready(original) && b.jobs.first?.closed == true }
        for peer in peers {
            let job = try current(peer).job
            guard job.state == .completed, job.completion == completion, job.accepted == true, job.closed == true,
                  job.progress?.seq == 2, job.questions == [question,help], job.answers == [answer,advice] else {
                throw Problem("主题往返 · 完成单、进度或问答不符")
            }
        }
        let saved = peers.map(\.jobs)
        try await checkLists(original,closedOrder:taskID)
        b.setIntake(.development,enabled:false,version:b.intakeVersion)
        b.setIntake(.review,enabled:true,version:b.intakeVersion)
        try await mcp(a,"context_publish",["text":"original review"])
        let oldVersion = b.intakeVersion
        let originalBindings = peers.map(\.bindingID)

        try a.bind(nil)
        try a.bind(empty)
        try await wait("topic roundtrip waiting") {
            a.waitingForTopic && b.waitingForTopic && b.intake.isEmpty
        }
        guard peers.allSatisfy({ !$0.canRecoverReceipt && $0.recoveryOverview(for:$0.bindingID) == nil }) else {
            throw Problem("恢复核对 · 对端尚未就绪时可以取回回执或查看摘要")
        }
        let waitingVersion = b.intakeVersion
        b.setIntake(.review,enabled:true,version:waitingVersion)
        guard b.intake.isEmpty else { throw Problem("主题往返 · 等待对端时允许接单") }
        try b.bind(nil)
        try b.bind(empty)
        try await wait("topic roundtrip empty") { ready(empty) }
        for version in [oldVersion,waitingVersion] {
            b.setIntake(.review,enabled:true,version:version)
        }
        let closedHistory: [IntakeHistory.Change] = [
            .closed([.review],topic:original.conversationId,reason:.remote),
            .enabled(.review,topic:original.conversationId),
            .closed([.development],topic:original.conversationId,reason:.manual),
            .enabled(.development,topic:original.conversationId)
        ]
        func checkIntakeHistory(_ changes: [IntakeHistory.Change]) throws {
            guard peers.allSatisfy({ $0.intake.isEmpty }), a.intakeHistory?.isEmpty == true,
                  b.intakeHistory?.map(\.change) == changes
            else { throw Problem("主题往返 · 接单权限或授权记录不符") }
        }
        try checkIntakeHistory(closedHistory)
        try await checkLists(empty)
        try checkOverview(expectOrder:false,staleBindings:originalBindings)

        for peer in peers {
            try await mcp(peer,"dev_list",[:],rejection:"项目或主题未绑定或不匹配，已拒绝请求")
        }
        try await checkLists(empty)
        try await mcp(a,"context_publish",["text":"blocked review"],topic:empty,rejection:"对端未开启共享评审")
        try checkIntakeHistory(closedHistory)

        b.setIntake(.review,enabled:true,version:b.intakeVersion)
        try await mcp(a,"context_publish",["text":"allowed review"],topic:empty)
        b.setIntake(.review,enabled:false,version:b.intakeVersion)
        try await mcp(a,"context_publish",["text":"closed review"],topic:empty,rejection:"对端未开启共享评审")
        let reviews = try b.historyStore().recent(in:empty.scope(key:key),limit:30,pending:false)
        guard reviews.filter({ $0.kind == "review" }).map(\.text) == ["allowed review"] else {
            throw Problem("主题往返 · 共享评审保存记录不符")
        }
        let finalHistory: [IntakeHistory.Change] = [
            .closed([.review],topic:empty.conversationId,reason:.manual),
            .enabled(.review,topic:empty.conversationId)
        ] + closedHistory
        try checkIntakeHistory(finalHistory)

        a.connectionLost("topic roundtrip test")
        try await wait("topic roundtrip detached") { !a.online && !b.online }
        try await wait("topic roundtrip reconnected",seconds:10) { ready(empty) }
        try await checkLists(empty)
        try checkIntakeHistory(finalHistory)
        try checkOverview(expectOrder:false,staleBindings:originalBindings)
        let emptyBindings = peers.map(\.bindingID)
        for peer in peers { try peer.bind(nil) }
        for peer in peers { try peer.bind(original) }
        try await wait("topic roundtrip recovered") { ready(original) }
        try await checkLists(original,closedOrder:taskID)
        try checkIntakeHistory(finalHistory)
        try checkOverview(expectOrder:true,staleBindings:emptyBindings)
        guard peers.map(\.jobs) == saved else { throw Problem("主题往返 · 原单恢复不符") }
        let prefix = String(taskID.uuidString.prefix(8))
        let collision = prefix + "-1234-4567-8000-000000000001"
        let otherID = collision == taskID.uuidString ? prefix + "-1234-4567-8000-000000000002" : collision
        b.setIntake(.development,enabled:true,version:b.intakeVersion)
        try await mcp(a,"dev_submit",["taskId":otherID,"repository":repository,"text":"private-prefix-collision"])
        try await wait("topic roundtrip prefix collision") {
            ready(original) && peers.allSatisfy { $0.jobs.map(\.id.uuidString) == [otherID,taskID.uuidString] }
        }
        for peer in peers {
            let args = ["Tests/check_inbox.py",original.projectId,original.conversationId,"--require-ready"]
            let output = try await runInboxTool(peer,topic:original,arguments:args)
            let lines = output.components(separatedBy:"\n")
            let details = lines.filter { $0.hasPrefix(prefix + "#") }
            let direction = peer === a ? "outgoing" : "incoming"
            guard lines.contains("单号前缀重复，# 后为本次本机清单行号。跨端请打开原单核对完整编号。"),
                  details.count == 3, details[0] == "\(prefix)#2 · 进度序号 2 · 提问 2 轮 · 答复 2 轮",
                  details[1].hasPrefix("\(prefix)#1 \(direction) pending "),
                  details[2].hasPrefix("\(prefix)#2 \(direction) completed "), !output.contains("private-prefix-collision")
            else { throw Problem("恢复核对 · 重复前缀显示或脱敏不符") }
            let failure = try await runInboxTool(peer,topic:original,arguments:args + ["--expect-rounds",prefix,"questions","2"],expectFailure:true)
            guard failure.components(separatedBy:"\n").contains("未通过 · \(prefix) 未匹配唯一原单，请在本机核对完整单号"),
                  !failure.contains("PASS 本机")
            else { throw Problem("恢复核对 · 重复前缀被当作唯一原单") }
        }
        print("PASS inbox round baselines · positive, wrong count and ambiguous prefix on both peers")
        print("PASS E2E recovery overview · both peers, waiting gate, scoped search and restored order counts")
        print("PASS E2E recovery filters · both roles, overlapping groups, pending receipts and recovered original counts")
        print("PASS E2E topic roundtrip · stale intake, empty inbox, scoped refusal, reconnect and restored order")

        // The second order is still pending. Delay the first automatic claim
        // until a remote rebind has restored exactly the same topic and job.
        guard let job = b.jobs.first(where:{ $0.id.uuidString == otherID }), let revision = b.wakeBinding
        else { throw Problem("唤醒核对 · 缺少待批准单或绑定") }
        let fields = ["taskId":otherID, "repository":repository,
                      "projectId":original.projectId, "conversationId":original.conversationId]
        var launch = fields
        launch["wakeRevision"] = revision.uuidString
        let stale = try JSONEncoder().encode(launch).base64EncodedString()
        try b.decide(job,approve:true,binding:revision)
        try await wait("wake approval delivered") {
            ready(original) && a.jobs.contains { $0.id == job.id && $0.state == .approved }
        }
        try a.bind(nil)
        try await wait("wake remote unbound") { b.waitingForTopic }
        try a.bind(original)
        try await wait("wake remote rebound") { ready(original) && b.inboxRevision != revision }
        let approved = peers.map(\.jobs)
        try await callMCP(b,"dev_claim",fields,rejection:"唤醒时的主题绑定已变化，请核对原单后手动领取",wake:stale)
        guard peers.map(\.jobs) == approved, b.intake.isEmpty, ready(original) else {
            throw Problem("旧会话领取改变了原单或接单状态")
        }
        try await callMCP(b,"dev_claim",fields)
        try await wait("wake manual recovery") {
            ready(original) && peers.allSatisfy { peer in
                peer.jobs.contains { $0.id == job.id && $0.state == .claimed }
            }
        }
        print("PASS E2E wake rebind · old automatic claim refused, manual recovery confirmed on both peers")
    }

    static func checkIntake() async throws {
        let key = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        let left = TestKeyStore(key:key), right = TestKeyStore(key:key)
        let a = Peer(store:left,historyURL:Bridge.folder.appendingPathComponent("intake-a.sqlite"))
        // A permitted text probe reaches the quota check without starting Codex.
        let b = Peer(store:right,historyURL:Bridge.folder.appendingPathComponent("intake-b.sqlite"),
                     quota:ModelQuota(limit:0))
        let topic = try Topic("release","alpha")
        let scope = topic.scope(key:key)
        a.testing = true
        b.testing = true
        defer { a.stop(); b.stop() }

        func set(_ permission: Peer.Intake, _ enabled: Bool = true) {
            b.setIntake(permission,enabled:enabled,version:b.intakeVersion)
        }
        func connect() async throws {
            try await a.hostTrusted("127.0.0.1")
            try await wait("intake host") { !a.trustedAddress.isEmpty }
            try await b.joinTrusted(a.trustedAddress)
            try await wait("intake online") { a.online && b.online }
        }
        func bind(_ selected: Topic) async throws {
            try a.bind(selected)
            try b.bind(selected)
            try await wait("intake binding") { a.lifecycleBinding != nil && b.lifecycleBinding != nil }
            precondition(b.intake.isEmpty)
        }
        @discardableResult
        func send(_ kind: String, _ text: String = "sample", reference: String? = nil,
                  ok: Bool, contains expected: String = "") async throws -> String {
            let packet = Packet(id:UUID(),kind:kind,text:text,topic:a.topic,parentTaskId:reference)
            let (success, response) = await withCheckedContinuation { c in
                a.submit(packet) { c.resume(returning:($0,$1)) }
            }
            guard success == ok, expected.isEmpty || response.contains(expected) else {
                throw Problem("intake \(kind) · \(response)")
            }
            return response
        }

        set(.text)
        precondition(b.intake.isEmpty)
        try await connect()
        set(.development)
        set(.review)
        set(.text)
        precondition(b.intake == [.text])
        try await send("ask",ok:false,contains:"次数已用完")
        let unbound = b.intakeVersion
        precondition(b.intakeHistory == nil)
        try await bind(topic)
        b.setIntake(.text,enabled:true,version:unbound)
        precondition(b.intake.isEmpty && b.intakeHistory?.isEmpty == true)

        let inbox = try b.historyStore(), outbox = try a.historyStore()
        func pending(_ kind: String) throws -> String {
            let id = UUID().uuidString
            let event = SharedEvent(id:id,kind:kind,text:"saved",parent:nil)
            try outbox.put(event,in:scope,pending:true)
            try inbox.put(event,in:scope,pending:false)
            if kind == "delegate" {
                try inbox.put(SharedEvent(id:id + ":result",kind:"result",text:"receipt",parent:id),
                              in:scope,pending:false)
            }
            return id
        }
        let receiptBinding = a.bindingID
        let review = try pending("review"), task = try pending("delegate")
        let listed = try a.pendingReceipts(for:receiptBinding)
        precondition(listed.map(\.id) == [task,review] && listed.map(\.kind) == ["delegate","review"])
        precondition((try? a.pendingReceipts(for:UUID())) == nil)
        let incomingReceipts = try b.pendingReceipts(for:b.bindingID)
        precondition(incomingReceipts.isEmpty && b.intake.isEmpty)
        let orderID = UUID()
        let order = #"{"taskId":"\#(orderID.uuidString)","repository":"demo/project","text":"manual"}"#
        set(.review)
        // Resolving a negotiation without changing the topic must not make
        // the old menu actionable again on either side of the connection.
        for outcome in ["decline","expire","accept"] {
            let peers = [a,b]
            let before = peers.map { $0.projectBudget! }
            let audit = peers.map { $0.intakeHistory!.map(\.id) }
            try a.invite(topic)
            try await wait("intake same topic invite") { b.invites.incoming != nil }
            let paused = peers.map { $0.projectBudget! }
            if outcome == "expire" { b.testConnectionTime = b.invites.deadline }
            b.respond(to:b.invites.incoming!.id,accept:outcome != "decline")
            b.testConnectionTime = nil
            try await wait("intake invitation resolved") { !a.invites.pending && !b.invites.pending }
            for (index,peer) in peers.enumerated() {
                for stale in [before[index],paused[index]] {
                    peer.setIntake(.development,enabled:true,version:stale.version)
                    precondition((try? peer.setProjectLimit(0,for:stale)) == nil)
                }
                guard peer.topic == topic, peer.canEnable(.development),
                      peer.intake == (index == 0 ? [] : [.review]),
                      peer.projectBudget?.usage == before[index].usage,
                      peer.intakeHistory?.map(\.id) == audit[index]
                else { throw Problem("主题邀请结束后旧授权操作生效 · \(outcome)") }
            }
        }
        print("PASS invitation intake revision · both peers, decline, timeout and same-topic approval")
        try await send("review","allowed review",ok:true)
        try await send("recover",reference:review,ok:true,contains:"评审已发布")
        try await send("recover",reference:task,ok:false)
        let remainingReceipts = try a.pendingReceipts(for:receiptBinding)
        precondition(remainingReceipts.map(\.id) == [task])
        try await send("ask",ok:false,contains:"未开启文本任务")
        try await send("dev_submit",order,ok:false,contains:"未开启新开发单")
        precondition(b.jobs.isEmpty)

        set(.text)
        // Both permissions are open. Each fixture changes one field on the receiving side.
        func rejectReceipt(_ kind: String = "ask", remoteKind: String? = nil, text: String = "saved",
                           parent: String? = nil, reviewID: String? = nil, resultKind: String = "result",
                           resultParent: String? = nil, resultReview: String? = nil) async throws {
            let id = UUID().uuidString
            let original = SharedEvent(id:id,kind:kind,text:"saved",parent:nil)
            let remote = SharedEvent(id:id,kind:remoteKind ?? kind,text:text,parent:parent,review:reviewID)
            try outbox.put(original,in:scope,pending:true)
            try inbox.put(remote,in:scope,pending:false)
            if remote.kind != "review" {
                try inbox.put(SharedEvent(id:id + ":result",kind:resultKind,text:"private-receipt",
                                          parent:resultParent ?? id,review:resultReview),in:scope,pending:false)
            }
            let error = try await send("recover",reference:id,ok:false)
            guard !error.contains("private-"), try outbox.unconfirmed(id,in:scope) == original,
                  try outbox.get(id + ":result",in:scope) == nil else {
                throw Problem("不匹配的回执泄漏内容或改写待确认历史")
            }
        }
        try await rejectReceipt("review",text:"private-review")
        try await rejectReceipt(remoteKind:"delegate")
        try await rejectReceipt(text:"private-question")
        try await rejectReceipt(parent:task)
        try await rejectReceipt(reviewID:review)
        try await rejectReceipt(resultKind:"review")
        try await rejectReceipt(resultParent:task)
        try await rejectReceipt(resultReview:review)
        print("PASS receipt match · conflicting originals and unrelated results stay unconfirmed")
        let stale = b.intakeVersion
        set(.review,false)
        b.setIntake(.review,enabled:true,version:stale)
        precondition(b.intake == [.text])
        precondition(b.intakeHistory?.map(\.change) == [
            .closed([.review],topic:"alpha",reason:.manual),
            .enabled(.text,topic:"alpha"), .enabled(.review,topic:"alpha")
        ])
        precondition(a.intakeHistory?.isEmpty == true)
        try await send("review","blocked review",ok:false,contains:"未开启共享评审")
        try await send("delegate",ok:false,contains:"次数已用完")
        try await send("recover",reference:task,ok:true,contains:"receipt")
        let confirmed = try a.pendingReceipts(for:receiptBinding)
        precondition(!confirmed.contains { $0.id == task || $0.id == review })
        set(.text,false)
        set(.development)
        try await send("delegate",ok:false,contains:"未开启文本任务")
        try await send("dev_submit",order,ok:true)
        try await wait("intake order") { a.tick(); b.tick(); return b.pendingSync.isEmpty }
        set(.development,false)
        try await send("dev_status",#"{"taskId":"\#(orderID.uuidString)"}"#,ok:true)
        try await send("dev_submit",order,ok:true)
        try await send("dev_submit",#"{"repository":"demo/project","text":"different"}"#,ok:false)
        guard b.jobs.map(\.id) == [orderID], b.remaining == 0, !b.busy,
              try !inbox.recent(in:scope,limit:30,pending:false).contains(where:{ $0.text == "blocked review" })
        else { throw Problem("拒绝的请求写入历史或影响已有开发单") }

        let beforeClose = b.history
        let saved = try inbox.recent(in:scope,limit:30,pending:false)
        for permission in Peer.Intake.allCases { set(permission) }
        b.closeIntake(version:stale)
        precondition(b.intake.count == 3)
        let closing = b.intakeVersion
        b.closeIntake(version:closing)
        let afterClose = b.intakeHistory!.map(\.id)
        b.closeIntake(version:b.intakeVersion)
        b.setIntake(.text,enabled:true,version:closing)
        guard b.intake.isEmpty, b.intakeHistory?.map(\.id) == afterClose,
              b.intakeHistory?.first?.change == .closed(Peer.Intake.allCases,topic:"alpha",reason:.all),
              b.history == beforeClose, try inbox.recent(in:scope,limit:30,pending:false) == saved
        else { throw Problem("关闭接单重复记账或写入共享历史") }
        try await send("ask",ok:false,contains:"未开启文本任务")
        try await send("review",ok:false,contains:"未开启共享评审")
        try await send("dev_submit",#"{"repository":"demo/project","text":"closed"}"#,ok:false,contains:"未开启新开发单")
        let refused = try pending("delegate")
        try await send("recover",reference:refused,ok:false)
        try await send("dev_status",#"{"taskId":"\#(orderID.uuidString)"}"#,ok:true)
        precondition(b.jobs.map(\.id) == [orderID] && b.intakeHistory?.map(\.id) == afterClose)
        for permission in Peer.Intake.allCases { set(permission) }
        let original = b.intakeVersion
        let oldBinding = b.bindingID
        precondition(b.recoveryOverview(for:oldBinding)?.rows.first?.id == orderID)
        try a.bind(nil)
        try await wait("remote intake revoked") { b.lifecycleBinding == nil && b.intake.isEmpty }
        precondition(b.intakeHistory?.first?.change == .closed(Peer.Intake.allCases,topic:"alpha",reason:.remote))
        precondition(b.recoveryOverview(for:oldBinding) == nil)
        let previous = b.intakeHistory!.map(\.id)
        try b.bind(nil)
        precondition(b.intakeHistory == nil)
        try await bind(Topic("release","beta"))
        precondition(b.intakeHistory?.map(\.id) == previous)
        set(.development)
        try b.bind(nil)
        precondition(b.intake.isEmpty)
        try a.bind(nil)
        try await bind(Topic("different","alpha"))
        b.setIntake(.development,enabled:true,version:original)
        precondition(b.jobs.isEmpty && b.intake.isEmpty && b.intakeHistory?.isEmpty == true)
        try await send("dev_submit",order,ok:false,contains:"未开启新开发单")
        try a.bind(nil)
        try b.bind(nil)
        try await bind(topic)
        let version = b.intakeVersion
        guard b.recoveryOverview(for:oldBinding) == nil,
              let report = b.recoveryOverview(for:b.bindingID),
              report.rows.map(\.id) == [orderID], report.attention == 1, report.closed == 0,
              b.intake.isEmpty, b.intakeVersion == version else { throw Problem("恢复核对绑定或授权异常") }
        precondition((try? a.pendingReceipts(for:receiptBinding)) == nil)
        let restoredReceipts = try a.pendingReceipts(for:a.bindingID)
        precondition(restoredReceipts.contains { $0.id == refused })
        print("PASS receipt list · scoped pending IDs, denied recovery, confirmed results and stale binding")
        precondition(b.jobs.map(\.id) == [orderID] && b.history.contains { $0.contains("allowed review") })
        precondition(b.intakeHistory?.first?.change == .closed([.development],topic:"beta",reason:.unbound))
        set(.review)
        guard let localWake = b.wakeBinding else { throw Problem("缺少重新绑定后的启动标记") }
        try b.bind(topic)
        try await wait("same topic rebound") { b.lifecycleBinding != nil }
        precondition(b.intakeHistory?.first?.change == .closed([.review],topic:"alpha",reason:.rebound))
        precondition((try? b.checkWakeBinding(localWake)) == nil && b.wakeBinding != nil)
        guard let initialWake = b.wakeBinding else { throw Problem("缺少启动绑定") }
        try b.checkWakeBinding(initialWake)
        try a.bind(nil)
        try await wait("remote wake binding cleared") { b.wakeBinding == nil }
        precondition(b.wakeBinding == nil && (try? b.checkWakeBinding(initialWake)) == nil)
        try a.bind(topic)
        try await wait("remote wake binding renewed") { b.wakeBinding != nil && a.wakeBinding != nil }
        precondition((try? b.checkWakeBinding(initialWake)) == nil && b.jobs.first?.id == orderID)
        precondition(b.waking == nil && b.jobs.first?.state == .pending && b.intake.isEmpty)
        print("PASS wake confirmation · stale after remote and local same-topic rebind")
        set(.development)
        let audit = b.intakeHistory!
        func filtered(_ filter: IntakeHistory.Filter, _ topic: String?) -> [IntakeHistory.Entry] {
            audit.filter { filter.matches($0.change,topic:topic) }
        }
        precondition(filtered(.all,nil).map(\.id) == audit.map(\.id))
        precondition(filtered(.permission(.development),"beta").map(\.change) == [
            .closed([.development],topic:"beta",reason:.unbound), .enabled(.development,topic:"beta")
        ])
        precondition(filtered(.permission(.review),"beta").isEmpty)
        precondition(filtered(.permission(.review),"alpha").first?.change == .closed([.review],topic:"alpha",reason:.rebound))
        for permission in Peer.Intake.allCases {
            let rows = filtered(.permission(permission),"alpha")
            precondition(rows.filter { $0.change == .closed(Peer.Intake.allCases,topic:"alpha",reason:.remote) }.count == 1)
        }
        let limit = IntakeHistory.Change.limit(from:8,to:0)
        let remoteClosures = audit.filter {
            IntakeHistory.Filter.permission(.text).matches($0.change,topic:"alpha",closedBy:.remote)
        }
        precondition(remoteClosures.map(\.change) == [.closed(Peer.Intake.allCases,topic:"alpha",reason:.remote)])
        for reason in IntakeHistory.Reason.allCases {
            let closed = IntakeHistory.Change.closed([.review],topic:"alpha",reason:reason)
            precondition(IntakeHistory.Filter.all.matches(closed,topic:nil,closedBy:reason))
            precondition(!IntakeHistory.Filter.all.matches(closed,topic:"beta",closedBy:reason))
            precondition(!IntakeHistory.Filter.permission(.text).matches(closed,topic:nil,closedBy:reason))
            precondition(!IntakeHistory.Filter.all.matches(limit,topic:nil,closedBy:reason))
            precondition(!IntakeHistory.Filter.all.matches(.enabled(.review,topic:"alpha"),topic:nil,closedBy:reason))
        }
        print("PASS intake closure filter · reason, topic and grouped permissions")
        precondition(IntakeHistory.Filter.all.matches(limit,topic:"alpha"))
        precondition(IntakeHistory.Filter.limits.matches(limit,topic:"beta"))
        precondition(!IntakeHistory.Filter.permission(.text).matches(limit,topic:nil))
        precondition(filtered(.limits,nil).isEmpty && b.intakeHistory!.map(\.id) == audit.map(\.id))
        print("PASS intake audit · topic, individual switches, grouped closure and project limits")
        let oldDevice = b.intakeVersion
        try await b.revokeTrust(confirming:b.removalConfirmation)
        precondition(b.intakeHistory == nil && b.intake.isEmpty && !b.online)
        try await a.revokeTrust(confirming:a.removalConfirmation)
        // Only the in-memory fixture can reload the old identity to inspect
        // the final row. No real device key is restored or exported.
        try await left.save(key)
        try await right.save(key)
        try await connect()
        try await wait("restored fixture") { a.lifecycleBinding != nil && b.lifecycleBinding != nil }
        precondition(b.intakeHistory?.first?.change == .closed([.development],topic:"alpha",reason:.revoking))
        precondition(b.intake.isEmpty)
        try await send("dev_submit",#"{"repository":"demo/project","text":"revoked"}"#,ok:false,contains:"未开启新开发单")
        try await b.revokeTrust(confirming:b.removalConfirmation)
        try await a.revokeTrust(confirming:a.removalConfirmation)
        let replacement = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        try await left.save(replacement)
        try await right.save(replacement)
        try await connect()
        try await bind(topic)
        b.setIntake(.development,enabled:true,version:oldDevice)
        try await send("dev_submit",order,ok:false,contains:"未开启新开发单")
        guard b.jobs.isEmpty, b.intake.isEmpty, b.intakeHistory?.isEmpty == true,
              try inbox.jobs(in:scope).map(\.id) == [orderID] else {
            throw Problem("更换设备后接单授权或单据隔离失败")
        }
        let count = IntakeHistory.capacity
        let history = ModelQuota()
        let firstProject = ModelQuota.Project(device:"one", projectId:"release")
        let other = ModelQuota.Project(device:"two", projectId:"release")
        history.record(.enabled(.text,topic:"alpha"),for:firstProject)
        for _ in 1..<count { history.record(.enabled(.review,topic:"beta"),for:other) }
        precondition(!history.hasDiscardedIntakeEntries && history.changes(for:firstProject).count == 1)
        history.record(.closed([.review],topic:"beta",reason:.manual),for:other)
        precondition(history.hasDiscardedIntakeEntries && history.changes(for:firstProject).isEmpty)
        precondition(history.changes(for:other).count == count && !ModelQuota().hasDiscardedIntakeEntries)
        for i in 0...count { set(.review, i.isMultiple(of:2)) }
        precondition(b.hasDiscardedIntakeEntries && !a.hasDiscardedIntakeEntries &&
                     b.intakeHistory?.count == count &&
                     b.intakeHistory?.first?.change == .enabled(.review,topic:"alpha") &&
                     b.intakeHistory?.last?.change == .closed([.review],topic:"alpha",reason:.manual))
        print("PASS intake history · close all, scoped visibility, reasons, revocation, local only and bounded")
        print("PASS scoped intake · text, reviews, receipts, orders, stale controls, rebind and replacement")
    }
}
