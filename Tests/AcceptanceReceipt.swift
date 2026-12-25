import Darwin
import Foundation

// Shared by the two standalone exercises. Decode only the requested schema,
// validate both on export and import, and never echo paths or input text.
protocol AcceptanceReceipt: Codable {
    static var byteLimit: Int { get }
    var filename: String { get }
    func validate() throws
}

extension AcceptanceReceipt {
    static func validPrefix(_ text: String) -> Bool {
        text.utf8.count == 8 && text.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) }
    }

    private func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    func save(in folder: URL) throws {
        try validate()
        let data = try encoded()
        guard data.count <= Self.byteLimit else { throw Problem("待验 · 记录超出大小限制") }
        let file = folder.appendingPathComponent(filename)
        do { try data.write(to:file,options:.withoutOverwriting) }
        catch { throw Problem("待验 · 无法新建本端记录，请检查目录和权限") }
    }

    private static func read(_ file: URL) throws -> Self {
        let invalid = Problem("待验 · 记录格式无效，请保留原始 JSON 文件")
        let fd = open(file.path,O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw invalid }
        let handle = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd,&info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (1...off_t(byteLimit)).contains(info.st_size),
              let data = try? handle.read(upToCount:byteLimit+1), data.count == info.st_size,
              let record = try? JSONDecoder().decode(Self.self,from:data),
              // Reject extra fields, duplicate keys and unrecognized representations.
              try record.encoded() == data else { throw invalid }
        try record.validate()
        return record
    }

    static func load(in folder: URL, maximumRoles: Int) throws -> [Self] {
        let manager = FileManager.default
        guard let properties = try? folder.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey]),
              properties.isDirectory == true, properties.isSymbolicLink == false,
              let items = try? manager.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil)
        else { throw Problem("待验 · 无法读取记录目录") }
        let files = items.filter { $0.pathExtension.lowercased() == "json" }
        guard !files.isEmpty else { throw Problem("待验 · 请放入同一轮的原始 JSON 记录") }
        // Inspect up to two full sets to diagnose duplicates, without reading an unbounded folder.
        guard files.count <= 2 * maximumRoles else { throw Problem("待验 · 记录过多，请先按轮次整理") }
        return try files.map(read)
    }

    // Call only after validating all records and checking their run, mode and team size.
    // Labels always come from the expected roster, never from filenames or user text.
    static func requireRoles<Role: Hashable>(_ records: [Self], by role: KeyPath<Self, Role>, expected: [Role],
                                             label: (Role) -> String) throws {
        let groups = Dictionary(grouping:records,by:{ $0[keyPath:role] })
        guard Set(groups.keys).isSubset(of:expected) else { throw Problem("待验 · 记录角色无效") }
        var missing = [String](), repeated = [String](), conflicting = [String]()
        for key in expected {
            guard let copies = groups[key] else {
                missing.append(label(key))
                continue
            }
            guard copies.count > 1 else { continue }
            // read() already required each file to match its canonical encoding.
            if try Set(copies.map { try $0.encoded() }).count == 1 {
                repeated.append(label(key))
            } else {
                conflicting.append(label(key))
            }
        }
        var issues = [String]()
        if !conflicting.isEmpty {
            issues.append("「\(conflicting.joined(separator:"、"))」的记录内容不同，请保留全部原件并向原端核实")
        }
        if !missing.isEmpty {
            issues.append("请补交「\(missing.joined(separator:"、"))」的记录")
        }
        if !repeated.isEmpty {
            issues.append("「\(repeated.joined(separator:"、"))」的记录重复，核对目录中每个角色只放一份副本")
        }
        if !issues.isEmpty { throw Problem("待验 · " + issues.joined(separator:" · ")) }
    }
}
