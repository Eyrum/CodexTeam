import Foundation

func testContext() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let db = try HistoryStore(url: dir.appendingPathComponent("context.db"))
    let topic = try Topic("mall", "login")
    let scope = topic.scope(key: Data(repeating: 3, count: 32))
    func check(_ condition: Bool) throws { if !condition { throw Problem("上下文测试失败") } }
    try check(scope != topic.scope(key: Data(repeating: 4, count: 32)))
    try check(scope != Topic("orders", "login").scope(key: Data(repeating: 3, count: 32)))
    try check(scope != Topic("mall", "pay").scope(key: Data(repeating: 3, count: 32)))
    for bad in ["", "a/b", "..", "/Users/me", "foo bar", "a\nb"] {
        try check((try? Topic(bad, "login")) == nil)
    }
    let task = SharedEvent(id: UUID().uuidString, kind: "delegate", text: "设计登录接口", parent: nil)
    let request = UUID(), key = Data(repeating:3,count:32)
    let tag = try task.receiptTag(request:request,scope:scope,key:key)
    try check(task.receiptTag(request:UUID(),scope:scope,key:key) != tag)
    try check(task.receiptTag(request:request,scope:"other",key:key) != tag)
    try check(task.receiptTag(request:request,scope:scope,key:Data(repeating:4,count:32)) != tag)
    let otherTask = SharedEvent(id:UUID().uuidString,kind:task.kind,text:task.text,parent:nil)
    try check(otherTask.receiptTag(request:request,scope:scope,key:key) != tag)
    let legacy = Packet(id:request,kind:"recover",text:"",topic:topic,parentTaskId:task.id)
    try check(!String(decoding:JSONEncoder().encode(legacy),as:UTF8.self).contains("receiptTag"))
    try check(RuntimeInfo.local.capabilities.contains("receiptMatchV1"))
    try check(RuntimeInfo(version:nil,build:nil,capabilities:["receiptMatchV1"]).capabilities.isEmpty)
    print("PASS receipt scope · request, task, topic and pairing key isolation, legacy packet")
    let review = SharedEvent(id: UUID().uuidString, kind: "review", text: "R1 有条件通过", parent: task.id)
    try db.put(task, in: scope, pending: false)
    try db.put(SharedEvent(id: task.id + ":result", kind: "result", text: "V1", parent: task.id), in: scope, pending: false)
    try db.put(review, in: scope, pending: false)
    try db.put(SharedEvent(id: "x", kind: "review", text: "PRIVATE", parent: nil), in: scope, pending: true)
    for i in 0..<20 {
        try db.put(SharedEvent(id: String(i), kind: "review", text: String(repeating: "甲", count: 1800), parent: nil), in: scope, pending: false)
    }
    let text = try db.context(in: scope, parent: task.id, review: review.id)
    try check(text.contains("R1 有条件通过") && text.contains("V1") && !text.contains("PRIVATE"))
    try check(text.utf8.count <= 48000)
    try check((try? db.context(in: "other", parent: nil, review: review.id)) == nil)
    try check((try? db.context(in: scope, parent: nil, review: task.id)) == nil)
    try check((try? db.context(in: scope, parent: nil, review: "x")) == nil)
    let other = "pending"
    try db.put(task, in: other, pending: true)
    try db.put(SharedEvent(id: task.id + ":result", kind: "result", text: "已存", parent: task.id), in: other, pending: false)
    try check((try? db.finish(task, result: "冲突", in: other)) == nil)
    try check(db.get(task.id, in: other) == nil)
    try check(db.unconfirmed(task.id, in: other) == task)
    try db.finish(task, result: "已存", in: other)
    try check(db.get(task.id, in: other) == task)
    print("Context 测试通过")
}
