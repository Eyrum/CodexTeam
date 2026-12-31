import Foundation

func testPairReceipts() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
    try files.createDirectory(at:root,withIntermediateDirectories:false)
    defer { try? files.removeItem(at:root) }
    let id = UUID()
    let ids = ["A1000001","B2000002","C3000003","D4000004"]
    func sample(_ role: String) -> PairReceipt {
        let points: [PairReceipt.Point] = PairReceipt.steps.map { step in
            let item = role == "A" ? step.a : step.b
            return .init(label:step.label,prefix:ids[step.task-1],incoming:step.task == 3 ? role == "A" : role == "B",
                         state:step.state,seq:step.seq,needsReview:step.recovered,accepted:step.accepted,
                         review:step.reviews == 1 ? "FFABC123" : nil,reply:step.responses == 1 ? "FFABC123" : nil,
                         attention:item,total:step.task,todo:item == nil ? 0 : 1,pending:0,
                         closed:step.closed ? step.task : step.task-1)
        }
        return PairReceipt(run:id,mode:"local",role:role,distinctBoots:[1,1],points:points)
    }
    let a = sample("A"), b = sample("B")
    let copy = root.appendingPathComponent("本轮 副本")
    func reject(_ name: String, missing: String? = nil, repeated: String? = nil, conflict: String? = nil) {
        do {
            _ = try PairReceipt.verify(in:root,savingTo:copy.path)
            require(false,name)
        } catch {
            require(!files.fileExists(atPath:copy.path),name + " published")
            let message = error.localizedDescription
            require(message.contains("待验") && !message.contains("private") && !message.contains(root.path)
                    && !message.contains(id.uuidString) && !ids.contains(where:message.contains),name)
            require(missing.map { message.contains("请补交「\($0)」的记录") }
                    ?? !message.contains("请补交"),name + " missing")
            require(repeated.map { message.contains("「\($0)」的记录重复") }
                    ?? !message.contains("的记录重复"),name + " repeated")
            require(conflict.map { message.contains("「\($0)」的记录内容不同") }
                    ?? !message.contains("的记录内容不同"),name + " conflict")
        }
    }
    reject("empty")
    try a.saveLive(in:root,destination:copy.path)
    require(!files.fileExists(atPath:copy.path),"no partial local copy")
    reject("missing B",missing:"B 端")
    try b.save(in:root)
    require((try? b.save(in:root)) == nil,"pair overwrite")
    let report = try PairReceipt.verify(in:root)
    require(report.contains("双机待验") && report.contains("26 个检查点") && report.contains("关闭 4")
            && ids.allSatisfy { report.contains($0) },"pair agreement")
    let first = root.appendingPathComponent(a.filename)
    let second = root.appendingPathComponent(b.filename)
    let original = try Data(contentsOf:second)
    let log = root.appendingPathComponent("private.log")
    try Data("private".utf8).write(to:log)
    let saved = try PairReceipt.verify(in:root,savingTo:copy.path)
    let names = try files.contentsOfDirectory(atPath:copy.path)
    require(saved == report && Set(names) == [a.filename,b.filename],"only the verified pair")
    func permissions(_ file: URL) throws -> Int {
        let attributes = try files.attributesOfItem(atPath:file.path)
        return attributes[.posixPermissions] as? Int ?? -1
    }
    let copied = copy.appendingPathComponent(b.filename)
    let modes = try [permissions(copy),permissions(copied)]
    require(modes == [0o700,0o600],"private directory and file")
    let link = root.appendingPathComponent("private-link")
    try files.createSymbolicLink(at:link,withDestinationURL:copy)
    for path in [copy.path,log.path,link.path,link.path + "/new","relative","/",copy.path + "/../new",
                 root.path + "/missing/new"] {
        do {
            _ = try PairReceipt.verify(in:root,savingTo:path)
            require(false,"accepted invalid destination")
        } catch {
            let message = error.localizedDescription
            require(message.contains("未另存") && !message.contains(root.path) && !message.contains("private"),
                    "redacted copy error")
        }
    }
    let preserved = try [Data(contentsOf:copied),Data(contentsOf:second),Data(contentsOf:log)]
    require(preserved == [original,original,Data("private".utf8)],"preserve existing results")
    try files.removeItem(at:copy)
    require((try? PairReceipt.saveCopies([a,b],to:link.path)) == nil,"dangling link")
    require((try? PairReceipt.saveCopies([a,a],to:copy.path)) == nil,"staged write failure")
    let remaining = try files.contentsOfDirectory(atPath:root.path)
    require(Set(remaining) == [a.filename,b.filename,"private.log","private-link"],"no partial copies")
    let lan = PairReceipt(run:id,mode:"lan",role:"A",distinctBoots:[2,2],points:a.points)
    let source = root.appendingPathComponent("source")
    try files.createDirectory(at:source,withIntermediateDirectories:false)
    require((try? lan.saveLive(in:source,destination:log.path)) == nil,"save collision")
    let temporary = source.appendingPathComponent(lan.filename)
    let retained = try Data(contentsOf:temporary)
    try files.removeItem(at:temporary)
    try lan.saveLive(in:source,destination:copy.path)
    let single = try files.contentsOfDirectory(atPath:copy.path)
    let bytes = try Data(contentsOf:copy.appendingPathComponent(lan.filename))
    require(single == [lan.filename] && bytes == retained,"LAN fixture keeps one role and original")
    let header = "单份记录 · 整轮待验 · 构建 \(AppVersion.build) · 轮次 \(id.uuidString) · "
    let lanReport = try PairReceipt.inspect(path:temporary.path)
    require(lanReport == header + "A 端 · 局域网","single LAN fixture cannot confirm a pair")
    require((try? PairReceipt.verify(in:copy)) == nil,"single LAN file is not a set")
    let renamed = copy.appendingPathComponent("private-A.JSON")
    try original.write(to:renamed)
    let invalid = copy.appendingPathComponent("private.json")
    try Data("private".utf8).write(to:invalid)
    let renamedReport = try PairReceipt.inspect(path:renamed.path)
    require(renamedReport == header + "B 端 · 本机回环","inspect only selected file by content")
    let alias = copy.appendingPathComponent("private-link.json")
    try files.createSymbolicLink(at:alias,withDestinationURL:renamed)
    for path in [alias.path,invalid.path,renamed.lastPathComponent,log.path] {
        do {
            _ = try PairReceipt.inspect(path:path)
            require(false,"invalid single pair file")
        } catch {
            let message = error.localizedDescription
            require(message.contains("待验") && !message.contains("private") && !message.contains(root.path)
                    && !message.contains(id.uuidString),"redacted single file failure")
        }
    }
    require((try? TeamReceipt.inspect(path:renamed.path)) == nil,"wrong single receipt type")
    print("PASS pair inspect · role from content, redaction, isolation and incomplete LAN fixture")
    try files.removeItem(at:copy)
    print("PASS pair save · local set, LAN fixture, redacted failures, no overwrite or partial copies")
    let text = String(decoding:original,as:UTF8.self)
    func change(_ from: String, _ to: String) throws {
        require(text.contains(from),"missing pair fixture field " + from)
        try Data(text.replacingOccurrences(of:from,with:to).utf8).write(to:second)
        reject(from)
    }
    let failures = [
        (text.replacingOccurrences(of:"check_execution",with:"private")
             .replacingOccurrences(of:"\"needsReview\":true",with:"\"needsReview\":false"),
         "04 · 恢复复核标记、待办类型不符"),
        (text.replacingOccurrences(of:"\"seq\":1",with:"\"seq\":2"),"03 · 进度序号不符"),
        (text.replacingOccurrences(of:"\"label\":\"04\"",with:"\"label\":\"private\""),"04 · 检查点顺序不符"),
        (text.replacingOccurrences(of:"\"reply\":\"FFABC123\"",with:"\"reply\":\"EEABC123\""),"13 · 回应编号不符"),
        (text.replacingOccurrences(of:"\"closed\":4",with:"\"closed\":3"),"14b · 关闭数不符")
    ]
    for (payload,reason) in failures {
        try Data(payload.utf8).write(to:second)
        reject(reason)
        do {
            _ = try PairReceipt.inspect(path:second.path)
            require(false,"accepted invalid checkpoint")
        } catch {
            require(error.localizedDescription == "待验 · B 端步骤 " + reason,"wrong or unredacted checkpoint diagnostic")
        }
    }
    print("PASS pair checkpoint diagnostics · progress, recovery, attention, reply and closure")
    try change(id.uuidString,UUID().uuidString)
    try change("local","bonjour")
    try change(AppVersion.version,"private")
    try change("\"build\":\"\(AppVersion.build)\"","\"build\":\"0\"")
    try change("[1,1]","[1,2]")
    try change("\"label\":\"04\"","\"label\":\"03d\"")
    try change("\"needsReview\":true","\"needsReview\":false")
    try change("\"seq\":1","\"seq\":2")
    try change("check_execution","claim")
    try change("\"incoming\":false","\"incoming\":true")
    try change("C3000003","A1000001")
    try change("A1000001","EE000001")
    try change("FFABC123","AAABC123")
    try change("\"reply\":\"FFABC123\"","\"reply\":\"EEABC123\"")
    try change("\"pending\":0","\"pending\":1")
    try change("\"accepted\":true","\"accepted\":false")
    try change("\"closed\":4","\"closed\":3")
    try change("\"role\":\"B\"","\"role\":\"B\",\"private\":1")
    require((try? PairReceipt.inspect(path:second.path)) == nil,"extra field in single file")
    let host = try Data(contentsOf:first)
    try files.removeItem(at:first)
    try original.write(to:second)
    reject("missing A",missing:"A 端")
    try host.write(to:first)
    try host.write(to:second)
    reject("duplicate role",missing:"B 端",repeated:"A 端")
    try Data(String(decoding:host,as:UTF8.self).replacingOccurrences(of:id.uuidString,with:UUID().uuidString).utf8)
        .write(to:second)
    reject("different runs with duplicate role")
    try Data(text.replacingOccurrences(of:"local",with:"lan").utf8).write(to:second)
    try Data(String(decoding:host,as:UTF8.self).replacingOccurrences(of:"local",with:"lan").utf8).write(to:first)
    reject("both relabelled as LAN")
    try host.write(to:first)
    try original.write(to:second)
    let extra = root.appendingPathComponent("private.json")
    try Data(text.replacingOccurrences(of:"FFABC123",with:"EEABC123").utf8).write(to:extra)
    reject("conflicting review",conflict:"B 端")
    try original.write(to:extra)
    reject("extra JSON",repeated:"B 端")
    try host.write(to:root.appendingPathComponent("wrong-name-B.JSON"))
    reject("duplicate set",repeated:"A 端、B 端")
    try original.write(to:root.appendingPathComponent("fifth.json"))
    reject("too many records")
    print("PASS pair role diagnostics · missing, duplicate, mixed runs, empty and excessive input")
    print("PASS pair receipts · 26 checkpoints, reconnect, reversed roles, PR reply, counts and isolation")
}
