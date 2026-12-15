import Foundation

func testWake() throws {
    func check(_ ok: Bool) throws { if !ok { throw Problem("项目唤醒断言失败") } }
    let repo = "org/demo"
    let job = try DevJob(request:["repository":repo,"text":"DO_NOT_INJECT"]).received()
    let topic = try Topic("demo","session")
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:dir, withIntermediateDirectories:false)
    defer { try? FileManager.default.removeItem(at:dir) }
    func git(_ args: String...) throws {
        _ = try ProjectWake.git(dir,args)
    }
    try git("init","-q","-b","main")
    try git("-c","user.name=Test","-c","user.email=test@example.invalid","-c","commit.gpgSign=false","commit","--allow-empty","-qm","fixture")
    try git("remote","add","origin","git@github.com:alice/demo.git")
    try git("remote","add","upstream","https://github.com/org/demo.git")
    let plan = try ProjectWake(directory:dir, job:job, topic:topic)
    try check(plan.origin == "alice/demo")
    try check(!plan.prompt.contains(job.text) && plan.prompt.contains(job.id.uuidString))
    try check(plan.branch == "codex-team/" + job.id.uuidString.lowercased())
    try check((try? ProjectWake(directory:dir, job:job.changing("approve"),topic:topic)) == nil)
    try git("remote","set-url","upstream","https://evil.invalid/org/demo.git")
    try check((try? plan.prepareBranch()) == nil)
    try git("remote","set-url","upstream","https://github.com/org/demo.git")
    try git("remote","set-url","--add","--push","origin","git@github.com:alice/demo.git")
    try git("remote","set-url","--add","--push","origin","git@github.com:other/demo.git")
    try check((try? plan.prepareBranch()) == nil)
    try git("config","--unset-all","remote.origin.pushurl")
    try git("config","status.showUntrackedFiles","no")
    let extra = dir.appendingPathComponent("local.txt")
    try Data([1]).write(to:extra)
    try check((try? plan.prepareBranch()) == nil)
    try FileManager.default.removeItem(at:extra)
    let argsCLI = try plan.process(cli:"/usr/bin/false",executable:"/tmp/Team App",network:Codex.network([:],[:]),progress:true).arguments ?? []
    try check(argsCLI.contains("workspace-write") && argsCLI.contains("--ignore-user-config"))
    try check(!argsCLI.joined().contains(job.text) && !argsCLI.joined().contains("dev_report"))
    try plan.prepareBranch()
    try check((try? plan.prepareBranch()) == nil)
    try check(try ProjectWake.git(dir,["branch","--show-current"]) == plan.branch)
    var args = ["taskId":job.id.uuidString,"projectId":"demo","conversationId":"session","repository":repo]
    try check(ProjectWake.allowed("dev_claim",args,plan.binding))
    try check(!ProjectWake.allowed("dev_report",args,plan.binding))
    args["taskId"] = UUID().uuidString
    try check(!ProjectWake.allowed("dev_claim",args,plan.binding))
    args["taskId"] = job.id.uuidString
    args["conversationId"] = "other"
    try check(!ProjectWake.allowed("dev_progress",args,plan.binding))
    print("项目唤醒检查通过")
}
