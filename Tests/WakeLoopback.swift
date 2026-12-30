import Foundation
import CryptoKit

#if OFFLINE_WAKE
@MainActor final class OfflineWakePreferences {
    static let shared = OfflineWakePreferences()
    private var values: [String:String] = [:]

    func string(forKey key: String) -> String? { values[key] }
    func set(_ value: String, forKey key: String) { values[key] = value }
}
#endif

@main @MainActor enum WakeLoopback {
    static func main() async throws {
        guard let folder = ProcessInfo.processInfo.environment["TEAM_BOX"] else { throw Problem("Missing TEAM_BOX") }
        let base = URL(fileURLWithPath:folder).deletingLastPathComponent()
        let repo = base.appendingPathComponent("demo")
        try FileManager.default.createDirectory(at:repo,withIntermediateDirectories:false)
        let app = URL(fileURLWithPath:FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Codex Team.app/Contents/MacOS/CodexTeam")
        func git(_ args: String...) throws { _ = try ProjectWake.git(repo,args) }
        try git("init","-q","-b","main")
        try git("remote","add","origin","git@github.com:fixture-bob/demo.git")
        try git("remote","add","upstream","https://github.com/fixture-org/demo.git")
        let test = "from labels import normalize\nassert normalize('  a b ') == 'a b'\nprint('WAKE-PASS')\n"
        try test.write(to:repo.appendingPathComponent("test_labels.py"),atomically:true,encoding:.utf8)
        try "def normalize(name):\n    return name\n".write(to:repo.appendingPathComponent("labels.py"),atomically:true,encoding:.utf8)
        try git("add","labels.py","test_labels.py")
        try git("-c","user.name=Fixture","-c","user.email=fixture@example.invalid","-c","commit.gpgSign=false","commit","-qm","initial")
        let b = Peer()
        b.testing = true
        let key = SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) }
        try b.host(address:"127.0.0.1",key:key,port:0)
        let poll = Task {
            while !Task.isCancelled {
                Bridge.drain(b)
                b.tick()
                try await Task.sleep(for:.milliseconds(150))
            }
        }
        defer { poll.cancel(); b.stop() }
        for _ in 0..<100 where b.invitation.isEmpty { try await Task.sleep(for:.milliseconds(50)) }
        guard !b.invitation.isEmpty else { throw Problem("No test listener") }
        let senderBox = base.appendingPathComponent("sender")
        var env = ProcessInfo.processInfo.environment
        env["TEAM_TEST_KEY"] = key.base64EncodedString()
        env["TEAM_TEST_ALLOW"] = "1"
        env["TEAM_TEST_TOPIC"] = "wake"
        env["TEAM_BOX"] = senderBox.path
        env["TEAM_PORT"] = String(b.invitation.split(separator:"#")[0].split(separator:":")[1])
        let a = Process()
        a.executableURL = app
        a.environment = env
        a.arguments = ["--loopback"]
        try a.run()
        defer { if a.isRunning { a.terminate() } }
        for _ in 0..<150 where !b.online { try await Task.sleep(for:.milliseconds(50)) }
        let topic = try Topic("fixture","wake")
        try b.bind(topic)
        b.setIntake(.development,enabled:true,version:b.intakeVersion)
        let id = UUID()
        let goal = "仅修复 labels.py 中 normalize 函数的首尾空白处理，保持内部空格。只改 labels.py。运行 python3 -B test_labels.py。不要提交或发布。"
        let fields = ["taskId":id.uuidString,"text":goal,"repository":"fixture-org/demo","projectId":"fixture","conversationId":"wake"]
        let text = String(decoding:try JSONEncoder().encode(fields),as:UTF8.self)
        let packet = Packet(id:UUID(),kind:"dev_submit",text:text,topic:topic)
        let file = senderBox.appendingPathComponent(packet.id.uuidString + ".scoped")
        try FileManager.default.createDirectory(at:senderBox,withIntermediateDirectories:true)
        try JSONEncoder().encode(packet).write(to:file,options:.atomic)
        for _ in 0..<150 where b.jobs.isEmpty { try await Task.sleep(for:.milliseconds(50)) }
        guard let job = b.jobs.first, job.text == goal, job.id == id else { throw Problem("Fixture not delivered") }
        guard let binding = b.wakeBinding else { throw Problem("Missing wake binding") }
        let plan = try ProjectWake(directory:repo,job:job,topic:topic)
        guard b.supportsProgress else { throw Problem("Progress capability missing") }
        let mirror = try HistoryStore(url:senderBox.appendingPathComponent("History/events.sqlite"))
        let scope = topic.scope(key:key)
        try git("remote","remove","upstream")
        do {
            try await b.approveAndWake(plan,binding:binding,executable:app.path)
            throw Problem("Approved a stale repository")
        } catch is ProjectWake.MissingUpstream {
            guard b.jobs.first == job, try mirror.jobs(in:scope).first?.state == .pending,
                  b.sessionURL(job) == nil, try ProjectWake.git(repo,["branch","--show-current"]) == "main" else {
                throw Problem("Failed inspection changed order or branch")
            }
            print("Missing upstream left both nodes pending")
        }
        try git("remote","add","upstream","https://github.com/fixture-org/demo.git")
        let retry = try ProjectWake(directory:repo,job:job,topic:topic)
        try git("branch",retry.branch)
        try git("pack-refs","--all")
        do {
            try await b.approveAndWake(retry,binding:binding,executable:app.path)
            throw Problem("Approved despite an existing task branch")
        } catch let issue as Problem where issue.localizedDescription.contains("本单任务分支已存在") {
            guard b.jobs.first == job, try mirror.jobs(in:scope).first?.state == .pending,
                  b.waking == nil, b.runningJob == nil, b.sessionURL(job) == nil,
                  try ProjectWake.git(repo,["branch","--show-current"]) == "main",
                  try ProjectWake.git(repo,["rev-parse","refs/heads/" + retry.branch]) == retry.head,
                  try ProjectWake.git(repo,["status","--porcelain"]).isEmpty else {
                throw Problem("Task branch collision changed either order, launched a session or changed the repo")
            }
        }
        try git("branch","-m",retry.branch,"fixture-preserved")
        print("PASS E2E wake branch collision · both orders pending, no session, packed branch preserved")
        let observe = Task {
            var phases = [String]()
            var seq = 0
            while !Task.isCancelled {
                if let event = try mirror.jobs(in:scope).first?.progress, event.seq > seq {
                    seq = event.seq
                    phases.append(event.phase)
                    print("Pushed",seq,event.phase)
#if OFFLINE_WAKE
                    let acknowledgement = base.appendingPathComponent("wake-progress")
                    try Data(String(seq).utf8).write(to:acknowledgement,options:.atomic)
#endif
                    if event.phase == "waiting_approval" { break }
                }
                try await Task.sleep(for:.milliseconds(100))
            }
            return phases
        }
        defer { observe.cancel() }
        let launch = Task { try await b.approveAndWake(retry,binding:binding,executable:app.path) }
        for _ in 0..<100 where b.waking == nil { try await Task.sleep(for:.milliseconds(10)) }
        guard b.waking == id else { throw Problem("Missing in-flight wake") }
        do {
            try await b.approveAndWake(retry,binding:binding,executable:app.path)
            fatalError("Concurrent wake")
        } catch { print("Concurrent wake refused") }
        try await launch.value
        for _ in 0..<30 where try mirror.jobs(in:scope).first?.progress?.phase != "waiting_approval" {
            try await Task.sleep(for:.milliseconds(100))
        }
        guard let progress = b.jobs.first?.progress, progress.phase == "waiting_approval",
              try mirror.jobs(in:scope).first?.progress == progress else { throw Problem("Missing live progress") }
        let phases = try await observe.value
#if OFFLINE_WAKE
        guard phases == ["developing","testing","waiting_approval"], progress.seq == 3 else {
            throw Problem("Unexpected offline wake phases")
        }
#endif
        guard phases.contains("developing"), phases.contains("testing") else { throw Problem("Missing phase") }
        guard b.sessionURL(job) != nil, b.jobs.first?.state == .claimed,
              try ProjectWake.git(repo,["branch","--show-current"]) == plan.branch,
              try ProjectWake.git(repo,["diff","--name-only"]) == "labels.py" else { throw Problem("Unexpected project state") }
        let check = Process()
        check.executableURL = URL(fileURLWithPath:"/usr/bin/python3")
        check.arguments = ["-B","test_labels.py"]
        check.currentDirectoryURL = repo
        try check.run()
        check.waitUntilExit()
        precondition(check.terminationStatus == 0)
        do { try await b.approveAndWake(plan,binding:binding,executable:app.path); fatalError("Duplicate wake") }
        catch { print("Duplicate wake refused") }
#if OFFLINE_WAKE
        guard b.savedDirectory(job)?.resolvingSymlinksInPath().path == repo.resolvingSymlinksInPath().path,
              try mirror.jobs(in:scope).first?.state == .claimed,
              try ProjectWake.git(repo,["rev-parse","HEAD"]) == plan.head,
              try ProjectWake.git(repo,["status","--porcelain","--untracked-files=all"]) == "M labels.py",
              try ProjectWake.git(repo,["diff","--cached","--name-only"]).isEmpty else {
            throw Problem("Offline wake changed unexpected project state or lost the approved job")
        }
        print("PASS E2E offline project wake")
#else
        print("Project wake loopback passed")
#endif
    }
}
