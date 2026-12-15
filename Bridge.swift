import Foundation

enum Bridge {
    static let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TEAM_BOX"] ??
        NSHomeDirectory() + "/Library/Application Support/CodexTeam/Inbox", isDirectory: true)

    static func prepare() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    private static func url(_ id: UUID, _ ext: String) -> URL {
        folder.appendingPathComponent(id.uuidString).appendingPathExtension(ext)
    }

    @MainActor static func drain(_ peer: Peer) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for file in files where ["request","scoped","reply"].contains(file.pathExtension) {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { continue }
            if Date().timeIntervalSince(date) > (file.pathExtension == "reply" ? 150 : 5) {
                try? fm.removeItem(at: file)
                continue
            }
            guard file.pathExtension != "reply", let data = try? Data(contentsOf: file),
                  let msg = try? JSONDecoder().decode(Packet.self, from: data), msg.id == id,
                  (try? fm.removeItem(at: file)) != nil else { continue }
            peer.submit(msg) { ok, text in
                let result = Packet(id: id, kind: ok ? "ok" : "error", text: text)
                try? JSONEncoder().encode(result).write(to: url(id, "reply"), options: .atomic)
            }
        }
    }

    private static let kinds = ["team_ask":"ask", "task_delegate":"delegate",
                                "receipt_recover":"recover", "context_publish":"review", "conversation_history":"history"]

    static func call(_ name: String, _ args: [String:Any]) throws -> Packet {
        guard let kind = kinds[name], let fields = args as? [String:String],
              Set(fields.keys).isSubset(of: ["text","projectId","conversationId","parentTaskId","reviewId"]) else {
            throw Problem("工具名或参数无效")
        }
        let text = fields["text"] ?? ""
        guard ["history","recover"].contains(kind) || (!text.isEmpty && text.utf8.count <= 6000) else { throw Problem("正文限 1 至 6000 字节") }
        var topic: Topic?
        if fields["projectId"] != nil || fields["conversationId"] != nil || fields["reviewId"] != nil ||
            fields["parentTaskId"] != nil || ["history","recover","review"].contains(kind) {
            topic = try Topic(fields["projectId"] ?? "", fields["conversationId"] ?? "")
        }
        try prepare()
        let id = UUID()
        let msg = Packet(id: id, kind: kind, text: text, topic: topic,
                         parentTaskId: fields["parentTaskId"]?.uppercased(), reviewId: fields["reviewId"]?.uppercased())
        let ask = url(id, topic == nil ? "request" : "scoped"), reply = url(id, "reply")
        defer { try? FileManager.default.removeItem(at: ask); try? FileManager.default.removeItem(at: reply) }
        try JSONEncoder().encode(msg).write(to: ask, options: .atomic)
        for i in 0..<660 {
            if let data = try? Data(contentsOf: reply) { return try JSONDecoder().decode(Packet.self, from: data) }
            if i == 20 && FileManager.default.fileExists(atPath: ask.path) { throw Problem("请启动 Codex Team") }
            Thread.sleep(forTimeInterval: 0.2)
        }
        throw Problem("回执超时，请检查本机协作记录")
    }

    static func serve() {
        while let line = readLine() {
            guard let req = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String:Any],
                  let id = req["id"] else { continue }
            let params = req["params"] as? [String:Any] ?? [:]
            var response: [String:Any] = ["jsonrpc":"2.0", "id":id]
            switch req["method"] as? String {
            case "initialize":
                let version = params["protocolVersion"] as? String ?? ""
                let supported = ["2024-11-05","2025-03-26","2025-06-18","2025-11-25"]
                response["result"] = ["protocolVersion":supported.contains(version) ? version : "2025-11-25",
                    "capabilities":["tools":[String:Bool]()],"serverInfo":["name":"codex-team","version":"0.2.0"]] as [String:Any]
            case "ping": response["result"] = [String:Any]()
            case "tools/list":
                let descriptions = [
                    "team_ask":"向对端提问", "task_delegate":"向对端委派文本任务",
                    "context_publish":"发布获准共享的评审原文，成功后返回 reviewId。不自动分享私人聊天。",
                    "receipt_recover":"用 parentTaskId 取回待确认事件的已保存回执，不重新执行",
                    "conversation_history":"只读本机当前绑定主题的已确认记录。可按 reviewId 或 parentTaskId 精确查找。"
                ]
                let tools = kinds.keys.sorted().map { name -> [String:Any] in
                    let fields = ["text","projectId","conversationId","parentTaskId","reviewId"].filter {
                        !["conversation_history","receipt_recover"].contains(name) || $0 != "text"
                    }
                    var required: [String] = fields.contains("text") ? ["text"] : []
                    if name == "receipt_recover" { required.append("parentTaskId") }
                    if !["team_ask","task_delegate"].contains(name) { required += ["projectId","conversationId"] }
                    let properties = Dictionary(uniqueKeysWithValues: fields.map { ($0, ["type":"string"]) })
                    let schema: [String:Any] = ["type":"object","properties":properties,"required":required,"additionalProperties":false]
                    return ["name":name, "inputSchema":schema,
                            "description":(descriptions[name] ?? "") + "。绑定后须同时传 projectId、conversationId。引用原评审传 reviewId，续接任务传 parentTaskId。仅处理获准共享的文本。"]
                }
                response["result"] = ["tools":tools]
            case "tools/call":
                let args = params["arguments"] as? [String:Any]
                do {
                    let result = try call(params["name"] as? String ?? "", args ?? [:])
                    response["result"] = ["content":[["type":"text","text":result.text]],"isError":result.kind != "ok"] as [String:Any]
                } catch {
                    response["result"] = ["content":[["type":"text","text":error.localizedDescription]],"isError":true] as [String:Any]
                }
            default: response["error"] = ["code":-32601,"message":"Method not found"] as [String:Any]
            }
            if let data = try? JSONSerialization.data(withJSONObject: response) {
                FileHandle.standardOutput.write(data + Data([10]))
            }
        }
    }
}
