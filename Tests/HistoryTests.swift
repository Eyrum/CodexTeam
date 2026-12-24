import Foundation
import SQLite3

func testHistoryStore() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let url = dir.appendingPathComponent("history.db")
    let s = "p1/a"
    func check(_ ok: Bool, _ msg: String) throws {
        if !ok { throw Problem(msg) }
    }
    func event(_ id: String, _ text: String, _ parent: String? = nil) -> SharedEvent {
        SharedEvent(id: id, kind: parent == nil ? "message" : "review",
                    text: text, parent: parent)
    }
    let a = event("1", "中文\n第二行")
    let b = event("2", "评审", "1")
    let c = event("3", "完成")
    do {
        let db = try HistoryStore(url: url)
        try check(db.put(a, in: s, pending: true), "首次写入")
        try check(db.get("1", in: s) == nil, "未确认的事件不可引用")
        try check(db.recent(in: s, limit: 10, pending: true) == [a], "pending")
        try check(db.recent(in: s, limit: 10, pending: false).isEmpty, "未确认泄漏")
        try db.confirm("1", in: s)
        try check(db.get("1", in: s) == a, "确认后保留中文换行")
        try check(!db.put(a, in: s, pending: true), "重复事件")
        try check(db.recent(in: s, limit: 10, pending: true).isEmpty, "重复降级")
        try check(db.recent(in: s, limit: 10, pending: false) == [a], "confirm")
        var rejected = false
        do {
            try db.put(event("1", "冲突"), in: s, pending: false)
        } catch { rejected = true }
        try check(rejected, "未拒绝冲突")
        for scope in ["p2/a", "p1/b"] {
            try check(db.get("1", in: scope) == nil, "隔离")
            try db.put(event("1", scope), in: scope, pending: false)
        }
        try db.put(b, in: s, pending: false)
        try db.put(c, in: s, pending: false)
    }
    let db = try HistoryStore(url: url)
    try check(db.get("1", in: s) == a, "重开")
    let rows = try db.recent(in: s, limit: 10, pending: false)
    try check(rows == [a,b,c], "持久化与隔离")
    try check(rows.reversed().first { $0.kind == "review" && $0.parent == a.id } == b, "逆查评审")
    try check(db.recent(in: s, limit: 2, pending: false) == [b,c], "正序限量")
    let future = dir.appendingPathComponent("future.db")
    var handle: OpaquePointer?
    try check(sqlite3_open(future.path, &handle) == SQLITE_OK, "建库")
    try check(sqlite3_exec(handle, "PRAGMA user_version=2", nil, nil, nil) == SQLITE_OK, "设置版本")
    sqlite3_close(handle)
    try check((try? HistoryStore(url: future)) == nil, "不能覆盖未来版本")
    let remembered = try Topic("CodexTeam","restore")
    try db.remember(remembered, for: "device-A")
    try check(HistoryStore(url: url).remembered(for: "device-A") == remembered, "重启恢复")
    try check(db.remembered(for: "device-B") == nil, "设备隔离")
    try db.remember(nil, for: "device-A")
    try check(db.remembered(for: "device-A") == nil, "显式解除绑定")
    let fresh = "trusted", source = "legacy"
    let draft = try DevJob(request:["repository":"org/repo","text":"test"]).received()
    let ended = try DevJob(request:["repository":"org/repo","text":"closed"]).received().changing("reject")
    try db.saveJob(draft, in:source)
    try db.saveJob(ended, in:source)
    try db.put(a,in:source,pending:false)
    try db.put(b,in:source,pending:true)
    try db.importConfirmed(from:source, into:fresh)
    try db.importConfirmed(from:source, into:fresh)
    try check(db.jobs(in:fresh) == [ended], "仅复制终态且幂等")
    try check(db.recent(in:fresh,limit:10,pending:false) == [a], "只迁移确认事件")
    try check(db.unconfirmed(b.id,in:fresh) == nil, "不带入未确认记录")
    try check(db.jobs(in:source).count == 2, "源分区未改动")
    try db.put(event(a.id,"collision"),in:"collision",pending:false)
    try check((try? db.importConfirmed(from:source,into:"collision")) == nil,"拒绝同 ID 冲突")
    try check(db.jobs(in:"collision").isEmpty,"冲突回滚")
    let old = dir.appendingPathComponent("build25.sqlite")
    let parent = UUID().uuidString
    try check(sqlite3_open(old.path,&handle) == SQLITE_OK,"旧版父任务库")
    let schema = """
        PRAGMA user_version=1;
        CREATE TABLE dev_plan(id TEXT PRIMARY KEY,j TEXT NOT NULL);
        INSERT INTO dev_plan VALUES('\(parent)','{"id":"\(parent)","title":"旧任务","topic":{"projectId":"product","conversationId":"release"}}');
        """
    try check(sqlite3_exec(handle,schema,nil,nil,nil) == SQLITE_OK,"旧版父任务记录")
    sqlite3_close(handle)
    let upgraded = try HistoryStore(url:old)
    guard let original = try upgraded.plans().first else { throw Problem("旧版父任务丢失") }
    try check(!original.archived && original.revision == nil && original.title == "旧任务","旧父任务默认进行中")
    let saved = try upgraded.setArchived(true,plan:original)
    try check(HistoryStore(url:old).plans() == [saved] && saved.archived,"重启保留归档")
    try upgraded.setAlias("  后端  ",for:"device-A")
    try check(HistoryStore(url:old).alias(for:"device-A") == "后端" && upgraded.alias(for:"device-B").isEmpty,"备注随设备保留")
    try upgraded.setAlias(" ",for:"device-A")
    try check(upgraded.alias(for:"device-A").isEmpty,"清除原备注")
    print("HistoryStore 测试通过")
}
