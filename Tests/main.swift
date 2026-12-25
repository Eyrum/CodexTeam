import Foundation
let done = #"{"type":"turn.completed"}"#
let answer = #"{"type":"item.completed","item":{"id":"a","type":"agent_message","phase":"final_answer","text":"TEAM-703"}}"#
let warning = #"{"type":"item.completed","item":{"id":"w","type":"error","message":"private","severity":"warning"}}"#
let progress = #"{"type":"item.updated","item":{"id":"p","type":"todo_list","items":[]}}"#
let note = #"{"type":"item.completed","item":{"id":"n","type":"agent_message","phase":"commentary","text":"private"}}"#
var failed = 0
var total = 0
#if compiler(>=6.0)
@MainActor
#endif
func test(_ name: String, _ lines: [String], _ expected: String? = nil) {
    total += 1
    do {
        let out = try Codex.parse(Data(lines.joined(separator:"\n").utf8)).text
        if expected != out { failed += 1; print("FAIL",name,"wrong output") }
    } catch {
        if expected != nil || error.localizedDescription.contains("private") { failed += 1; print("FAIL",name,error.localizedDescription) }
    }
}
test("ordinary",[answer,done],"TEAM-703")
test("warning",[warning,answer,done],"TEAM-703")
test("progress",[progress,answer,done],"TEAM-703")
test("legacy",[#"{"type":"item.completed","item":{"type":"agent_message","text":"TEAM-703"}}"#,done],"TEAM-703")
test("commentary",[note,done])
test("commentary after final",[answer,note,done],"TEAM-703")
test("partial",[answer.replacingOccurrences(of: "item.completed",with: "item.started"),done])
test("incomplete",[answer])
test("failed",[answer,#"{"type":"turn.failed"}"#,done])
test("warning only",[warning,done])
test("too long",[answer.replacingOccurrences(of:"TEAM-703",with:String(repeating:"x",count:16001)),done])
for type in ["mcp_tool_call","command_execution","file_change","web_search","tool_call","unknown","collab_tool_call","hook_prompt"] {
    test(type,[#"{"type":"item.started","item":{"type":"\#(type)","text":"private"}}"#,answer,done])
}
let retry = #"{"type":"error","message":"Reconnecting... 1/5: private"}"#
test("retry recovered", [retry,answer,done],"TEAM-703")
test("retry twice", [retry,retry,answer,done],"TEAM-703")
test("retry missing answer", [retry,done])
test("retry stale", [answer,retry,done])
test("retry failed", [retry,answer,#"{"type":"turn.failed"}"#,done])
test("fatal error", [#"{"type":"error","message":"status 401 private"}"#,answer,done])
test("retry plus tool", [retry,#"{"type":"item.started","item":{"type":"tool_call"}}"#,answer,done])
test("after completion", [done,answer])
let recovered = try Codex.parse(Data([retry,answer,done].joined(separator:"\n").utf8))
if !recovered.retried { failed += 1 }
total += 1
print("Event checks:",total,"failures:",failed)
if failed != 0 { exit(1) }
let local: [String:Any] = ["HTTPSEnable":1,"HTTPSProxy":"127.0.0.1","HTTPSPort":20080,"ExceptionsList":["localhost","*.test"]]
func require(_ ok: Bool, _ name: String) {
    if !ok { print("FAIL",name); exit(1) }
}
let system = try Codex.network([:],local)
require(system.env["HTTPS_PROXY"]=="http://127.0.0.1:20080","system")
require(system.env["NO_PROXY"]=="localhost,.test","exceptions")
let changed = try Codex.network([:],local.merging(["HTTPSPort":9999]) { _,n in n })
require(changed.env["HTTPS_PROXY"]=="http://127.0.0.1:9999","port change")
let inherited = try Codex.network(["https_proxy":"http://test:private@localhost:8000","OPENAI_API_KEY":"private","NO_PROXY":"example.org"],local)
require(inherited.env["HTTPS_PROXY"]=="http://test:private@localhost:8000" && !inherited.source.contains("private") && inherited.env["OPENAI_API_KEY"]==nil && inherited.env["NO_PROXY"]=="example.org","explicit")
let off = try Codex.network([:],[:])
require(off.env["HTTPS_PROXY"]==nil,"off")
for v in [0,65536] { require((try? Codex.network([:],["HTTPSEnable":1,"HTTPSProxy":"localhost","HTTPSPort":v]))==nil,"invalid port") }
let pac = try Codex.network([:],["ProxyAutoConfigEnable":1])
require(pac.env["HTTPS_PROXY"]==nil && pac.source.contains("PAC"),"pac")
let cases = [("status 401","认证"),("status 429","限流"),("status 403","拒绝"),("status 407","代理"),("certificate","证书"),("dns","域名"),("timed out","超时"),("connection refused","连接"),("workspace routing discovery failed","路由"),("unexpected status 503","服务"),("no match","执行失败")]
for (input,expected) in cases {
    let err = Codex.failure(input + " private").localizedDescription
    require(err.contains(expected) && !err.contains("private"),input)
}
print("8 proxy cases and 11 error cases passed")

try testHistoryStore()
try testContext()
try testDevelopment()
try testTopicInvites()
try testDevelopmentProgress()
try testWake()
runReconnectTests()
try MainActor.assumeIsolated { try runTrustedDiscoveryTests() }
try runDevSyncTests()
try runDevLifecycleTests()
try testDevInbox()
try testInboxComparison()
try testClarifications()
try testPRReviews()
try testTeamReceipts()
try testPairReceipts()

func testMCPVersionCheck() throws {
    func check(_ version: String?, _ build: String?, _ state: String) throws {
        var local = [String:String]()
        local["version"] = version
        local["build"] = build
        let raw = try JSONSerialization.data(withJSONObject:["local":local, "mcp":["version":"ignored"]])
        let annotated = try MCPVersionCheck.annotate(String(decoding:raw,as:UTF8.self))
        let status = try JSONSerialization.jsonObject(with:Data(annotated.utf8)) as? [String:[String:String]]
        precondition(status?["local"] == local)
        let info = status?["mcp"]
        precondition(info?["version"] == AppVersion.version && info?["build"] == AppVersion.build)
        precondition(info?["state"] == state && (info?["hint"] == nil) == (state == "matched"))
    }
    try check(AppVersion.version,AppVersion.build,"matched")
    try check("0.9.0-alpha.1",AppVersion.build,"different")
    try check(AppVersion.version,"2","different")
    try check(nil,AppVersion.build,"unknown")
    try check(AppVersion.version,"0","unknown")
    try check("0.9.0-alpha.1\n","2","unknown")
    precondition((try? MCPVersionCheck.annotate("{}")) == nil)
    print("PASS MCP versions · tool identity, application version, build and unknown fields")
}
try testMCPVersionCheck()

func testInboxOwner() throws {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let inbox = folder.appendingPathComponent("inbox")
    let alias = folder.appendingPathComponent("alias")
    let moved = folder.appendingPathComponent("moved")
    defer { try? fm.removeItem(at:folder) }

    try withExtendedLifetime(InboxOwner(directory:inbox)) { first in
        try fm.createSymbolicLink(at:alias, withDestinationURL:inbox)
        for path in [inbox, alias] {
            do {
                _ = try InboxOwner(directory:path)
                throw Problem("重复打开了收件箱")
            } catch let problem as Problem {
                precondition(problem.localizedDescription.contains("另一份 Codex Team 或历史备份与还原工具"))
            }
        }
        precondition(first.isCurrent)
        try fm.moveItem(at:inbox, to:moved)
        precondition(!first.isCurrent)
        let replacement = try InboxOwner(directory:inbox)
        precondition(!first.isCurrent && replacement.isCurrent)
        precondition((try? InboxOwner(directory:moved)) == nil)
    }
    let reopened = try InboxOwner(directory:moved)
    precondition(reopened.isCurrent)
    let file = folder.appendingPathComponent("private-file")
    try Data("fixture".utf8).write(to:file)
    precondition((try? InboxOwner(directory:file)) == nil)
    let original = try Data(contentsOf:file)
    precondition(original == Data("fixture".utf8))
    print("PASS inbox ownership · alias, directory replacement, release and invalid path")
}
try testInboxOwner()
