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
    func reject(_ name: String, missing: String? = nil, repeated: String? = nil, conflict: String? = nil) {
        do {
            _ = try PairReceipt.verify(in:root)
            require(false,name)
        } catch {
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
    try a.save(in:root)
    reject("missing B",missing:"B 端")
    try b.save(in:root)
    require((try? b.save(in:root)) == nil,"pair overwrite")
    let report = try PairReceipt.verify(in:root)
    require(report.contains("双机待验") && report.contains("26 个检查点") && report.contains("关闭 4")
            && ids.allSatisfy { report.contains($0) },"pair agreement")
    let first = root.appendingPathComponent(a.filename)
    let second = root.appendingPathComponent(b.filename)
    let original = try Data(contentsOf:second)
    let text = String(decoding:original,as:UTF8.self)
    func change(_ from: String, _ to: String) throws {
        require(text.contains(from),"missing pair fixture field " + from)
        try Data(text.replacingOccurrences(of:from,with:to).utf8).write(to:second)
        reject(from)
    }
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
