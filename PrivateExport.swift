import Darwin
import Foundation

// Write validated JSON only. Pin the local parent and stage directory, check
// each file, then publish without replacing anything that appeared meanwhile.
enum PrivateExport {
    enum Failure: Error { case invalid, occupied, write }

    static func publish(_ files: [(String,Data)], to target: URL) throws {
        try stageAndPublish(files,to:target,single:false)
    }

    static func publishFile(_ data: Data, to target: URL) throws {
        try stageAndPublish([(target.lastPathComponent,data)],to:target,single:true)
    }

    private static func stageAndPublish(_ files: [(String,Data)], to target: URL, single: Bool) throws {
        let invalid = Failure.invalid, failed = Failure.write
        guard target.isFileURL, !target.path.utf8.contains(0), !files.isEmpty else { throw invalid }
        let parent = target.deletingLastPathComponent()
        let name = target.lastPathComponent
        guard !name.isEmpty, !["/",".",".."].contains(name), !name.utf8.contains(0) else { throw invalid }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let fd = open(parent.path,flags)
        guard fd >= 0 else { throw invalid }
        defer { close(fd) }
        var volume = statfs()
        guard fstatfs(fd,&volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { throw invalid }
        let stage = ".CodexTeam-" + UUID().uuidString
        guard mkdirat(fd,stage,0o700) == 0 else { throw invalid }
        let dir = openat(fd,stage,flags)
        guard dir >= 0 else {
            unlinkat(fd,stage,AT_REMOVEDIR)
            throw failed
        }
        var written = [String]()
        var published = false
        defer {
            if !published {
                for file in written { unlinkat(dir,file,0) }
            }
            // A single-file rename leaves the empty staging directory behind.
            if !published || single { unlinkat(fd,stage,AT_REMOVEDIR) }
            close(dir)
        }
        for (filename,data) in files {
            guard !data.isEmpty, filename.hasSuffix(".json"), !filename.contains("/"), !filename.utf8.contains(0)
            else { throw failed }
            let file = openat(dir,filename,O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC,0o600)
            guard file >= 0 else { throw failed }
            written.append(filename)
            let handle = FileHandle(fileDescriptor:file,closeOnDealloc:true)
            do {
                try handle.write(contentsOf:data)
                try handle.synchronize()
                try handle.seek(toOffset:0)
                guard try handle.readToEnd() == data else { throw failed }
                try handle.close()
            } catch {
                try? handle.close()
                throw failed
            }
        }
        let source = single ? dir : fd
        let entry = single ? name : stage
        guard renameatx_np(source,entry,fd,name,UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST || errno == ENOTEMPTY {
                throw Failure.occupied
            }
            throw failed
        }
        published = true
    }
}
