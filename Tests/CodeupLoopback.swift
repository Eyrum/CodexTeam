import CryptoKit
import Foundation

extension InviteLoopback {
    static func checkCodeup() async throws {
        let repository = "codeup:demo/product/mobile"
        let url = "https://codeup.aliyun.com/demo/product/mobile/change/12"
        let sha = String(repeating:"a",count:40), fix = String(repeating:"b",count:40)
        let id = UUID(), topic = try Topic("fixture","codeup")
        let fields = ["taskId":id.uuidString,"repository":repository]
        let request = fields.merging(["text":"isolated MR"]) { value,_ in value }
        let report = ["taskId":id.uuidString,"prURL":url,"headSHA":sha,"tests":"fixture tests"]
        let order = try DevJob(request:request)
        let incoming = try order.received()
        let worker = try incoming.changing("approve").changing("dev_claim",fields)
        let result = try worker.changing("dev_report",report)
        let mirrored = try order.mirroring(result,supportsLifecycle:true,supportsCodeup:true)
        let expected = "--task \(id.uuidString) --upstream \(repository) --url \(url) --sha "
        guard let initial = CodeupReview(mirrored), initial.localID == 12, initial.fixes == 0,
              initial.arguments == expected + sha, CodeupReview(order) == nil, CodeupReview(result) == nil,
              CodeupReview(try mirrored.applying(.accept)) == nil else { throw Problem("MR 核对参数错误") }
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        guard var stored = try JSONSerialization.jsonObject(with:encoder.encode(mirrored)) as? [String:Any] else {
            throw Problem("无法读取模拟交付")
        }
        func details(_ field: String, _ value: String) throws -> CodeupReview? {
            var copy = stored
            copy[field] = value
            return CodeupReview(try decoder.decode(DevJob.self,from:JSONSerialization.data(withJSONObject:copy)))
        }
        stored["tests"] = "private --task ignored"
        stored["text"] = "private --base ignored"
        guard try details("headSHA",sha.uppercased()) == initial,
              try details("headSHA",sha + " --base ignored") == nil,
              try details("repository",repository + " --url ignored") == nil else { throw Problem("MR 参数字段未隔离") }
        precondition(CodeupRepository(repository)?.localID(url) == 12)
        precondition(CodeupRepository("codeup:demo/App_1.0") != nil && !DevJob.validRepository(repository))
        precondition(mirrored.matchesManualReview(sha.uppercased()) && !mirrored.matchesManualReview(fix))
        precondition(!mirrored.matchesManualReview("aaaa") && mirrored.stateLabel == "已回报 MR")
        precondition((try? GitHubPR(job:mirrored,binding:UUID(),fork:"dev/mobile",author:"dev",base:"main")) == nil)
        precondition((try? order.mirroring(result,supportsLifecycle:true)) == nil)
        precondition((try? result.wireJSON(supportsProgress:true,supportsLifecycle:true)) == nil)
        precondition((try? result.receivingReview(mirrored.applying(.accept))) == nil)
        do {
            _ = try ProjectWake(directory:Bridge.folder,job:incoming,topic:topic)
            throw Problem("Codeup 允许了自动唤醒")
        } catch let error as Problem where error.localizedDescription.contains("Codeup 暂仅支持手动领取") {}
        for path in ["demo","demo/","demo//app","demo/../app","demo/./app","demo/app.git","demo/app.GIT",
                     "demo/abc%2Fapp","demo/app?secret","demo/app#frag","a@b/app","demo/\napp",String(repeating:"x",count:512)+"/app"] {
            precondition((try? DevJob(request:["repository":"codeup:" + path,"text":"bad"])) == nil)
        }
        let badURLs = [url + "?secret",url + "#frag",url + "/",url + "\n",url + "0/1",
                       url.replacingOccurrences(of:"/12",with:"/012"),url.replacingOccurrences(of:"/12",with:"/0"),
                       url.replacingOccurrences(of:"/12",with:"/9999999999999999999"),
                       url.replacingOccurrences(of:"product",with:"other"),url.replacingOccurrences(of:"demo",with:"Demo"),
                       url.replacingOccurrences(of:"https:",with:"http:"),url.replacingOccurrences(of:"//",with:"//user@"),
                       url.replacingOccurrences(of:".com/",with:".com.invalid/"),"https://github.com/demo/mobile/pull/12"]
        for bad in badURLs {
            var changed = report
            changed["prURL"] = bad
            precondition((try? worker.changing("dev_report",changed)) == nil)
            guard try details("prURL",bad) == nil else { throw Problem("异常 MR 链接生成了核对参数") }
        }
        let gh = try DevJob(request:["repository":"demo/mobile","text":"PR"])
        let github = try gh.received()
            .changing("approve").changing("dev_claim",["repository":"demo/mobile"])
        precondition((try? github.changing("dev_report",report)) == nil)
        let ghDelivery = try github.changing("dev_report",["prURL":"https://github.com/demo/mobile/pull/12","headSHA":sha,"tests":"ok"])
        guard try CodeupReview(gh.mirroring(ghDelivery,supportsLifecycle:true)) == nil else {
            throw Problem("GitHub 单据生成了 Codeup 参数")
        }
        print("PASS Codeup identity: nested target, strict URL and local ID, manual SHA, GitHub isolation")

        let key = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        let a = Peer(store:TestKeyStore(key:key),historyURL:Bridge.folder.appendingPathComponent("mr-a.sqlite"))
        let b = Peer(store:TestKeyStore(key:key),historyURL:Bridge.folder.appendingPathComponent("mr-b.sqlite"))
        a.testing = true
        b.testing = true
        defer { a.stop(); b.stop() }
        func connect(legacy: Bool = false) async throws {
            for peer in [a,b] {
                peer.stop()
                peer.omitCodeupCapability = legacy
            }
            try await a.hostTrusted("127.0.0.1")
            try await wait("Codeup host") { !a.trustedAddress.isEmpty }
            try await b.joinTrusted(a.trustedAddress)
            try await wait("Codeup peers") { a.online && b.online }
            if a.topic == nil { try a.bind(topic); try b.bind(topic) }
            try await wait("Codeup binding") { a.lifecycleBinding != nil && b.lifecycleBinding != nil }
            precondition(a.supportsCodeup == !legacy && b.supportsCodeup == !legacy)
            b.setIntake(.development,enabled:true,version:b.intakeVersion)
        }
        func settle() async throws {
            try await wait("Codeup sync") {
                a.tick(); b.tick()
                return a.pendingSync.isEmpty && b.pendingSync.isEmpty
            }
            precondition(a.syncConflicts.isEmpty && b.syncConflicts.isEmpty)
        }
        @discardableResult
        func call(_ peer: Peer, _ name: String, _ args: [String:String], ok: Bool = true) async throws -> String {
            let text = String(decoding:try JSONEncoder().encode(args),as:UTF8.self)
            let msg = Packet(id:UUID(),kind:name,text:text,topic:topic)
            let (success,reply) = await withCheckedContinuation { c in
                peer.submit(msg) { c.resume(returning:($0,$1)) }
            }
            guard success == ok else { throw Problem("Codeup \(name) 结果不符") }
            return reply
        }
        try await connect(legacy:true)
        try await call(a,"dev_submit",request,ok:false)
        let plan = try DevPlan(title:"mixed",topic:topic)
        let db = try a.historyStore()
        try db.createPlan(plan)
        do {
            try a.assign(to:a.planTarget!,plan:plan,repository:repository,text:order.text) { _,_ in preconditionFailure() }
            throw Problem("旧端接受了 Codeup 分派")
        } catch let error as Problem where error.localizedDescription.contains("codeupMRV1") {}
        guard try db.children(of:plan).isEmpty, a.jobs.isEmpty, b.jobs.isEmpty else { throw Problem("旧端残留 MR 单据") }

        try await connect()
        try await call(a,"dev_submit",request)
        try await settle()
        try b.decide(b.jobs[0],approve:true)
        try await call(b,"dev_claim",["taskId":id.uuidString,"repository":"demo/mobile"],ok:false)
        try await call(b,"dev_claim",fields)
        try await settle()
        a.connectionLost("MR offline")
        try await wait("Codeup drop") { !b.online && b.trustedMode }
        let queued = try await call(b,"dev_report",report)
        precondition(queued.contains("\"syncPending\":true"))
        try await call(b,"dev_report",report)
        try await connect(legacy:true)
        try await call(b,"dev_status",fields,ok:false)
        try await call(a,"dev_status",fields,ok:false)
        try await call(b,"dev_report",report,ok:false)
        a.tick(); b.tick()
        precondition(b.pendingSync[id] != nil && a.jobs.first?.state == .claimed && !a.supports(a.jobs[0]))
        guard let hint = b.syncDiagnosis(for:b.jobs[0]), hint.contains("Codeup MR（codeupMRV1）"),
              !hint.contains(id.uuidString), !hint.contains(repository), !hint.contains(sha),
              a.syncDiagnosis(for:a.jobs[0]) == nil, b.supports(github) else {
            throw Problem("补发能力提示遗漏、泄露原单或影响普通单")
        }
        try await connect()
        try await settle()
        precondition(b.syncDiagnosis(for:b.jobs[0]) == nil)
        print("PASS sync capability hint · missing Codeup, local only, cleared after replay")
        try await call(a,"dev_status",fields)
        precondition(a.jobs == [mirrored] && b.jobs == [result])
        let binding = a.lifecycleBinding!
        guard try a.codeupReviewArguments(mirrored,binding:binding) == initial.arguments,
              (try? b.codeupReviewArguments(result,binding:b.lifecycleBinding!)) == nil else {
            throw Problem("MR 参数方向错误")
        }
        let reviewId = UUID().uuidString
        let review = ["taskId":id.uuidString,"reviewId":reviewId,"reviewedSHA":sha,"text":"retest"]
        try await call(a,"dev_request_changes",review)
        try await settle()
        precondition(!a.jobs[0].permits(.accept))
        precondition(CodeupReview(a.jobs[0]) == nil && (try? a.codeupReviewArguments(mirrored,binding:binding)) == nil)
        try await call(b,"dev_respond_review",review.merging(["headSHA":fix,"tests":"retested"]) { value,_ in value })
        try await settle()
        guard let current = a.jobs.first, current.prURL == url, current.originalDelivery?.headSHA == sha,
              !current.matchesManualReview(sha), current.matchesManualReview(fix) else { throw Problem("MR 修复记录不符") }
        let old = a.lifecycleBinding!
        guard let revised = CodeupReview(current), revised.fixes == 1, revised.arguments == expected + fix,
              try a.codeupReviewArguments(current,binding:old) == revised.arguments,
              (try? a.codeupReviewArguments(mirrored,binding:old)) == nil,
              (try? a.confirmLifecycle(.accept,job:mirrored,binding:old)) == nil else {
            throw Problem("MR 修复后仍可使用旧交付")
        }
        try await connect()
        guard (try? a.codeupReviewArguments(current,binding:old)) == nil,
              try a.codeupReviewArguments(current,binding:a.lifecycleBinding!) == revised.arguments else {
            throw Problem("MR 核对参数未隔离旧连接")
        }
        precondition((try? a.confirmLifecycle(.accept,job:current,binding:old)) == nil)
        try a.confirmLifecycle(.accept,job:current,binding:a.lifecycleBinding!)
        try await settle()
        try a.confirmLifecycle(.close,job:a.jobs[0],binding:a.lifecycleBinding!)
        try await settle()
        precondition((try? a.codeupReviewArguments(current,binding:a.lifecycleBinding!)) == nil)
        print("PASS Codeup review arguments · target, local ID, full task, current head, stale delivery and binding")
        for peer in [a,b] {
            precondition(peer.jobs.count == 1 && peer.jobs[0].accepted == true && peer.jobs[0].closed == true)
            precondition(peer.jobs[0].prURL == url && peer.jobs[0].headSHA == fix)
        }
        try await checkDeliveryReplay(a,b)
        print("PASS Codeup trusted delivery: legacy refusal, queued MR, resume, revision, stale binding and close")
    }
}
