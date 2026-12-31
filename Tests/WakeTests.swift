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
    func expectIssue(_ label:String, at root:URL? = nil) throws {
        do {
            _ = try ProjectWake(directory:root ?? dir, job:job, topic:topic)
            throw Problem("未拦截错误")
        } catch {
            let missing = error as? ProjectWake.MissingUpstream
            try check((missing != nil) == (label == "缺少 upstream"))
            if let missing { try check(missing.command == "git remote add upstream https://github.com/org/demo.git") }
            let detail = error.localizedDescription
            guard detail.contains(label), !detail.contains("PRIVATE_TOKEN"), !detail.contains(dir.path) else {
                throw Problem("预期 \(label)，实际 \(detail)")
            }
        }
    }
    try expectIssue("Git 工作区")
    try git("init","-q","-b","main")
    try git("-c","user.name=Test","-c","user.email=test@example.invalid","-c","commit.gpgSign=false","commit","--allow-empty","-qm","fixture")
    try expectIssue("上一级", at:dir.appendingPathComponent(".git"))
    try expectIssue("缺少 origin")
    try git("remote","add","origin","git@github.com:alice/demo.git")
    try expectIssue("缺少 upstream")
    try check(try ProjectWake.git(dir,["remote"]) == "origin")
    try check(try ProjectWake.git(dir,["branch","--show-current"]) == "main")
    try git("remote","add","upstream","https://github.com/org/demo.git")
    let plan = try ProjectWake(directory:dir, job:job, topic:topic)
    try check(plan.origin == "alice/demo")
    let moved = dir.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
    try FileManager.default.moveItem(at:dir,to:moved)
    defer { try? FileManager.default.removeItem(at:moved) }
    try expectIssue("Git",at:dir)
    try FileManager.default.copyItem(at:moved,to:dir)
    try check((try? plan.recheck()) == nil)
    let planAfterCopy = try ProjectWake(directory:dir,job:job,topic:topic)
    try planAfterCopy.recheck()
    // Same tree, different commit: porcelain is empty even with a pending merge.
    try git("switch","-q","-c","fixture-merge")
    try git("-c","user.name=Test","-c","user.email=test@example.invalid","-c","commit.gpgSign=false",
            "commit","--allow-empty","-qm","merge fixture")
    try git("switch","-q","main")
    try git("-c","user.name=Test","-c","user.email=test@example.invalid","merge","--no-ff","--no-commit","fixture-merge")
    try check(try ProjectWake.git(dir,["status","--porcelain"]).isEmpty)
    try expectIssue("合并尚未结束")
    try check((try? planAfterCopy.prepareBranch()) == nil)
    try check(try ProjectWake.git(dir,["rev-parse","MERGE_HEAD"]) == ProjectWake.git(dir,["rev-parse","fixture-merge"]))
    try check(try ProjectWake.git(dir,["branch","--show-current"]) == "main")
    try git("merge","--quit")
    try planAfterCopy.recheck()
    print("PASS wake unfinished merge · clean index, late operation and retained merge state")
    try git("remote","set-url","upstream","https://github.com/other/demo.git")
    try expectIssue("上游不匹配")
    try git("remote","set-url","upstream","https://PRIVATE_TOKEN@github.com/org/demo.git")
    try expectIssue("upstream 地址")
    try git("remote","set-url","upstream","https://github.com/org/demo.git")
    try git("switch","-q","-c","feature")
    try expectIssue("main 分支")
    try git("switch","-q","main")
    try check(!plan.prompt.contains(job.text) && plan.prompt.contains(job.id.uuidString))
    try check(plan.branch == "codex-team/" + job.id.uuidString.lowercased())
    try check((try? ProjectWake(directory:dir, job:job.changing("approve"),topic:topic)) == nil)
    try git("remote","set-url","upstream","https://evil.invalid/org/demo.git")
    try check((try? planAfterCopy.prepareBranch()) == nil)
    try git("remote","set-url","upstream","https://github.com/org/demo.git")
    try git("remote","set-url","--add","--push","origin","git@github.com:alice/demo.git")
    try git("remote","set-url","--add","--push","origin","git@github.com:other/demo.git")
    try check((try? planAfterCopy.prepareBranch()) == nil)
    try expectIssue("多个推送")
    try git("config","--unset-all","remote.origin.pushurl")
    try git("config","status.showUntrackedFiles","no")
    let extra = dir.appendingPathComponent("local.txt")
    try Data([1]).write(to:extra)
    try check((try? planAfterCopy.prepareBranch()) == nil)
    try expectIssue("未提交")
    try FileManager.default.removeItem(at:extra)
    let launch = UUID()
    let process = try plan.process(cli:"/usr/bin/false",executable:"/tmp/Team App",
                                   network:Codex.network([:],[:]),launch:launch)
    let argsCLI = process.arguments ?? []
    try check(!plan.prompt.contains(launch.uuidString) && plan.binding["launchId"] == nil)
    try check(process.environment?["CODEX_TEAM_WAKE"] == nil)
    try check(argsCLI.contains("workspace-write") && argsCLI.contains("--ignore-user-config"))
    try check(!argsCLI.joined().contains(job.text) && !argsCLI.joined().contains("dev_report"))
    // Simulate a conflicting branch appearing after the confirmation page opened.
    for (index,name) in ["codex-team",plan.branch + "/draft",plan.branch].enumerated() {
        try git("branch",name)
        if name == plan.branch { try git("pack-refs","--all") }
        try expectIssue(name == plan.branch ? "任务分支已存在" : "分支名称与任务分支冲突")
        try check((try? planAfterCopy.recheck()) == nil)
        try check((try? planAfterCopy.prepareBranch()) == nil)
        try check(try ProjectWake.git(dir,["branch","--show-current"]) == "main")
        try check(try ProjectWake.git(dir,["rev-parse","refs/heads/" + name]) == planAfterCopy.head)
        try git("branch","-m",name,"preserved-" + String(index))
    }
    try git("branch",plan.branch + "-other")
    try git("tag",plan.branch)
    try planAfterCopy.recheck()
    print("PASS wake branch preflight · packed branch, namespace, late collision and unrelated refs")
    try planAfterCopy.prepareBranch()
    try check((try? planAfterCopy.prepareBranch()) == nil)
    try check(try ProjectWake.git(dir,["branch","--show-current"]) == plan.branch)
    var args = ["taskId":job.id.uuidString,"projectId":"demo","conversationId":"session","repository":repo]
    try check(ProjectWake.allowed("dev_claim",args,plan.binding))
    try check(!ProjectWake.allowed("dev_sync_status",["projectId":"demo","conversationId":"session"],plan.binding))
    try check(!ProjectWake.allowed("dev_report",args,plan.binding))
    let question = ["taskId":job.id.uuidString,"projectId":"demo","conversationId":"session",
                    "questionId":UUID().uuidString,"text":"scope?"]
    try check(!ProjectWake.allowed("dev_clarify",question,plan.binding))
    try check(!ProjectWake.allowed("dev_answer",question,plan.binding))
    try check(!ProjectWake.allowed("dev_request_help",question,plan.binding))
    let review = ["taskId":job.id.uuidString,"projectId":"demo","conversationId":"session",
                  "reviewId":UUID().uuidString,"reviewedSHA":String(repeating:"a",count:40),"text":"review"]
    try check(!ProjectWake.allowed("dev_request_changes",review,plan.binding))
    try check(!ProjectWake.allowed("dev_respond_review",review,plan.binding))
    args["taskId"] = UUID().uuidString
    try check(!ProjectWake.allowed("dev_claim",args,plan.binding))
    args["taskId"] = job.id.uuidString
    args["conversationId"] = "other"
    try check(!ProjectWake.allowed("dev_progress",args,plan.binding))
    // Use a separate local fixture so no submodule clone or network is needed.
    let parent = dir.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
    try FileManager.default.copyItem(at:moved,to:parent)
    defer { try? FileManager.default.removeItem(at:parent) }
    let child = parent.appendingPathComponent("module")
    try FileManager.default.createDirectory(at:child,withIntermediateDirectories:false)
    func commitFixture(_ root: URL) throws {
        _ = try ProjectWake.git(root,["add","."])
        _ = try ProjectWake.git(root,["-c","user.name=Test","-c","user.email=test@example.invalid",
                                      "-c","commit.gpgSign=false","commit","-qm","fixture"])
    }
    _ = try ProjectWake.git(child,["init","-q","-b","main"])
    let tracked = child.appendingPathComponent("tracked.txt")
    try Data([1]).write(to:tracked)
    try commitFixture(child)
    try Data("[submodule \"module\"]\n path = module\n url = ../module\n".utf8)
        .write(to:parent.appendingPathComponent(".gitmodules"))
    try commitFixture(parent)
    _ = try ProjectWake.git(parent,["config","submodule.module.ignore","all"])
    let clean = try ProjectWake(directory:parent,job:job,topic:topic)
    for file in [tracked,child.appendingPathComponent("untracked.txt")] {
        try Data([2]).write(to:file)
        try check(try ProjectWake.git(parent,["status","--porcelain"]).isEmpty)
        try expectIssue("子模块",at:parent)
        try check((try? clean.prepareBranch()) == nil)
        try check(try Data(contentsOf:file) == Data([2]))
        try check(try ProjectWake.git(parent,["branch","--show-current"]) == "main")
        if file == tracked { try Data([1]).write(to:file) }
    }
    print("PASS wake submodule · ignored changes and untracked files preserved")
    print("项目唤醒检查通过")
}
