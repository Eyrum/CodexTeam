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
        for file in files where ["request","reply"].contains(file.pathExtension) {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { continue }
            if Date().timeIntervalSince(date) > (file.pathExtension == "request" ? 5 : 150) {
                try? fm.removeItem(at: file)
                continue
            }
            guard file.pathExtension == "request", let data = try? Data(contentsOf: file),
                  let msg = try? JSONDecoder().decode(Packet.self, from: data), msg.id == id,
                  (try? fm.removeItem(at: file)) != nil else { continue }
            peer.submit(msg) { ok, text in
                let result = Packet(id: id, kind: ok ? "ok" : "error", text: text)
                try? JSONEncoder().encode(result).write(to: url(id, "reply"), options: .atomic)
            }
        }
    }

    static func call(_ name: String, _ text: String) throws -> Packet {
        guard ["team_ask","task_delegate"].contains(name), !text.isEmpty, text.utf8.count <= 6000 else {
            throw Problem("请选择 team_ask 或 task_delegate，正文为 1 至 6000 字节")
        }
        try prepare()
        let id = UUID()
        let msg = Packet(id: id, kind: name == "team_ask" ? "ask" : "delegate", text: text)
        let ask = url(id, "request"), reply = url(id, "reply")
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
                    "capabilities":["tools":[String:Bool]()],"serverInfo":["name":"codex-team","version":"0.1.2"]] as [String:Any]
            case "ping": response["result"] = [String:Any]()
            case "tools/list":
                let schema: [String:Any] = ["type":"object","properties":["text":["type":"string"]],"required":["text"],"additionalProperties":false]
                response["result"] = ["tools":[["name":"team_ask","description":"向已配对的同事发送一个文本问题并等待答复。仅发送获准分享的内容。","inputSchema":schema],
                    ["name":"task_delegate","description":"委派自包含文本任务给配对的 Codex 并等待结果。无代码库访问。仅发送获准分享的内容。","inputSchema":schema]]]
            case "tools/call":
                let args = params["arguments"] as? [String:Any]
                do {
                    let result = try call(params["name"] as? String ?? "", args?["text"] as? String ?? "")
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
