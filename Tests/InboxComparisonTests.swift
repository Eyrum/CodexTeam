import Foundation

func testInboxComparison() throws {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at:folder,withIntermediateDirectories:false)
    defer { try? fm.removeItem(at:folder) }
    let path = folder.appendingPathComponent("test.json")
    let id = String(repeating:"a",count:64), other = String(repeating:"a",count:63) + "b"
    let digest = String(repeating:"f",count:64)
    func check(_ ok: Bool, line: Int = #line) throws {
        if !ok { throw Problem("离线核对断言失败 · \(line)") }
    }
    func row(_ direction: String = "incoming", _ state: String = "completed",
             sync: String? = nil, accepted: Bool = true, closed: Bool = true) -> InboxRecord.Row {
        .init(direction:direction,state:state,sync:sync,accepted:accepted,closed:closed,delivery:nil,reviews:nil)
    }
    func read(_ side: MemberInboxExport.Side, _ jobs: [String:InboxRecord.Row],
              waiting: Bool = false, overlap: Int = 0, topic: String? = nil,
              format: String = InboxRecord.version) throws -> InboxRecord {
        let record = InboxRecord(format:format,side:side,round:digest,topic:topic ?? digest,
                                 pair:waiting ? nil : digest,state:waiting ? "waiting" : "ready",
                                 overlap:overlap,jobs:jobs)
        try record.encoded().write(to:path)
        return try InboxRecord.load(path)
    }
    let a = try read(.coordinator,[id:row("outgoing")])
    let b = try read(.participant,[id:row()])
    try check(try InboxComparison(a,b).matched)
    try check(try InboxComparison(b,a).summary.contains("仅核对状态"))
    try check(try InboxComparison(a,b).summary.hasSuffix("未核对进度和问答"))
    do {
        let version = InboxRecord.recoveryVersion
        var left = row("outgoing"), right = row()
        left.progress = id
        left.dialogue = other
        right.progress = left.progress
        right.dialogue = left.dialogue
        let first = try read(.coordinator,[id:left],format:version)
        let second = try read(.participant,[id:right],format:version)
        let result = try InboxComparison(second,first)
        try check(result.summary == "两份收件箱记录一致 · 1 单 · 进度和问答记录一致 · 无 PR/MR 交付")
        try check((try? InboxComparison(a,second)) == nil && (try? InboxComparison(first,b)) == nil)
        try check((try? read(.coordinator,[id:left])) == nil)
        try check((try? read(.participant,[id:right],waiting:true,format:version)) == nil)
        try check((try? read(.participant,[id:right,other:row()],format:version)) == nil)
        for invalid in [nil, "", id.uppercased(), String(id.dropFirst()), id + "a", String(repeating:"g",count:64)] {
            var bad = right
            bad.progress = invalid
            try check((try? read(.participant,[id:bad],format:version)) == nil)
            bad = right
            bad.dialogue = invalid
            try check((try? read(.participant,[id:bad],format:version)) == nil)
        }
        for (progress,dialogue,label) in [(digest,other,"进度不一致"),(id,digest,"问答不一致"),
                                          (digest,digest,"进度不一致、问答不一致")] {
            right.progress = progress
            right.dialogue = dialogue
            let changed = try read(.participant,[id:right],format:version)
            let diagnosis = try InboxComparison(first,changed)
            try check(diagnosis.issues == ["\(id.prefix(12)) · " + label])
            try check(!diagnosis.checkingCounts(total:"1",closed:"1").matched)
        }
        func delivered(_ direction: String) -> InboxRecord.Row {
            .init(direction:direction,state:"submitted",sync:nil,accepted:true,closed:true,
                  delivery:digest,reviews:id,progress:id,dialogue:other)
        }
        let outgoing = try read(.coordinator,[id:delivered("outgoing")],format:version)
        let incoming = try read(.participant,[id:delivered("incoming")],format:version)
        let delivery = try InboxComparison(outgoing,incoming)
        try check(delivery.summary == "两份收件箱记录一致 · 1 单 · 进度和问答记录一致 · PR/MR 交付与评审记录一致 1 单")
        let old = String(decoding:try b.encoded(),as:UTF8.self)
        let modern = String(decoding:try second.encoded(),as:UTF8.self)
        for raw in [old.replacingOccurrences(of:"\"direction\":",with:"\"dialogue\":null,\"direction\":"),
                    modern.replacingOccurrences(of:"\"progress\":\"\(id)\"",with:"\"progress\":null"),
                    modern.replacingOccurrences(of:version,with:InboxRecord.version)] {
            try Data(raw.utf8).write(to:path)
            try check((try? InboxRecord.load(path)) == nil)
        }
        print("PASS offline recovery tags · progress, dialogue, delivery, malformed records and mixed versions")
    }
    try check((try? InboxComparison(a,a)) == nil)
    let another = try read(.participant,[id:row()],topic:other)
    try check((try? InboxComparison(a,another)) == nil)
    let missing = try read(.participant,[other:row()])
    let gaps = try InboxComparison(a,missing).issues
    try check(gaps.count == 2 && gaps[0].contains("B 端缺单") && gaps[1].contains("A 端缺单"))
    try check(!gaps.joined().contains(id))
    let empty = try InboxComparison(read(.coordinator,[:]),read(.participant,[:]))
    try check(!empty.matched && empty.issues.first?.contains("均无") == true)
    let waiting = try read(.participant,[id:row()],waiting:true)
    try check(try InboxComparison(a,waiting).issues == ["B 端仍在等待对方绑定"])
    let conflicts = try read(.coordinator,[id:row("outgoing",sync:"conflict")],overlap:1)
    let pending = try read(.participant,[id:row("outgoing","claimed",sync:"pending",accepted:false,closed:false)])
    let base = try InboxComparison(b,a)
    try check(base.checkingCounts(total:" 1 ",closed:"1").matched)
    let short = base.checkingCounts(total:"6",closed:"6")
    try check(!short.matched && short.issues.count == 2 && short.issues[0].hasPrefix("A 端") && short.issues[1].hasPrefix("B 端"))
    try check(base.matched && !base.checkingCounts(total:"1",closed:"0").matched)
    for invalid in ["", "-1", "1.0", "2", "private", String(repeating:"9",count:30)] {
        let result = base.checkingCounts(total:"1",closed:invalid)
        try check(!result.matched && !result.summary.contains("一致") && !result.issues.joined().contains("private"))
    }
    try check(!empty.checkingCounts(total:"0",closed:"0").matched)
    try check(try !InboxComparison(conflicts,b).checkingCounts(total:"1",closed:"1").matched)
    let partial = try InboxComparison(a,pending).checkingCounts(total:"1",closed:"1")
    try check(partial.issues.last?.hasPrefix("B 端预期") == true && partial.issues.joined().contains("待回执"))
    print("PASS offline recovery counts · reversed inputs, missing jobs, invalid baseline and pending receipts")
    let issues = try InboxComparison(pending,conflicts).issues.joined()
    for label in ["同时待发","A 端有冲突","B 端待回执","方向相同","状态不一致","验收不一致","关闭不一致"] {
        try check(issues.contains(label))
    }

    try check(a.counts == .init(total:1,closed:1,pending:0,conflicts:0,overlap:0))
    try check(conflicts.counts.syncing == 1 && conflicts.counts.pending == 1 && conflicts.counts.conflicts == 1)
    let mixedCounts = try read(.participant,[
        id:row(sync:"conflict"), other:row(sync:"conflict"),
        digest:row("incoming","claimed",sync:"pending",accepted:false,closed:false),
        String(repeating:"0",count:64):row()
    ],waiting:true,overlap:1)
    try check(mixedCounts.counts == .init(total:4,closed:3,pending:2,conflicts:2,overlap:1))
    try check(mixedCounts.counts.syncing == 3)
    try check(try read(.participant,[:]).counts == .init(total:0,closed:0,pending:0,conflicts:0,overlap:0))
    print("PASS offline inbox counts · waiting, closed, overlapping pending/conflicts and empty")

    let original = String(decoding:try b.encoded(),as:UTF8.self)
    let variants = [
        ("\"jobs\":","\"private\":\"secret\",\"jobs\":"), ("\"closed\":true","\"closed\":true,\"closed\":true"),
        ("\"sync\":null", "\"sync\":\"unknown\""), (",\"sync\":null",""), ("\"closed\":true","\"closed\":1"),
        ("\"overlap\":0","\"overlap\":1"), ("\"overlap\":0","\"overlap\":false"), (id,id.uppercased()),
        ("completed","submitted"), ("completed","sending"), ("completed","blocked"), ("completed","unknown"),
        ("incoming","unknown"), ("\"accepted\":true","\"accepted\":false"), ("\"pair\":\"\(digest)\"","\"pair\":null"),
        ("CodexTeam.inbox.2","CodexTeam.inbox.1"), ("\"side\":\"B\"","\"side\":\"C\""), ("ready","waiting")
    ]
    for (old,new) in variants {
        let changed = original.replacingOccurrences(of:old,with:new)
        try check(changed != original)
        try Data(changed.utf8).write(to:path)
        do {
            _ = try InboxRecord.load(path)
            throw Problem("异常文件未被拦截")
        } catch let error as Problem {
            try check(error.localizedDescription != "异常文件未被拦截" && !error.localizedDescription.contains("secret"))
        }
    }
    for damaged in [Data(),Data((original + "\n").utf8),Data(original.utf8.dropLast()),Data(count:1024*1024 + 1)] {
        try damaged.write(to:path)
        try check((try? InboxRecord.load(path)) == nil)
    }
    try Data(original.utf8).write(to:path)
    let link = folder.appendingPathComponent("link.json")
    try fm.createSymbolicLink(at:link,withDestinationURL:path)
    try check((try? InboxRecord.load(link)) == nil && (try? InboxRecord.load(folder)) == nil)
    try check(try Data(contentsOf:path) == Data(original.utf8))
    print("PASS offline inbox files · roles, scope, missing, sync, flags, \(variants.count) malformed variants, size and symlink")

    func file(_ record: InboxRecord, _ round: String) throws -> URL {
        let url = folder.appendingPathComponent("private-\(UUID()).json")
        let data = try record.encoded()
        let json = String(decoding:data,as:UTF8.self)
        try Data(json.replacingOccurrences(of:"\"round\":\"\(digest)\"",with:"\"round\":\"\(round)\"").utf8).write(to:url)
        return url
    }
    // Distinct 64-digit round tags may share all 12 displayed digits.
    let files = try [file(a,id),file(a,other),file(b,other),file(b,id)]
    let batch = try InboxBatchComparison(files:files,expected:2)
    try check(batch.matched && batch.lines.count == 2)
    try check(try InboxBatchComparison(files:files.reversed(),expected:2).lines == batch.lines)
    try check(!batch.lines.joined().contains(id) && !batch.lines.joined().contains("private"))
    try check(try !InboxBatchComparison(files:files,expected:3).matched)
    let duplicate = try InboxBatchComparison(files:files.dropLast() + [files[0]],expected:2)
    try check(!duplicate.matched && duplicate.lines.joined().contains("轮次重复") && duplicate.lines.joined().contains("缺少 B 端"))
    for (record,marker) in [(waiting,"等待"),(another,"主题不同"),(pending,"待回执"),(missing,"缺单")] {
        let mixed = try InboxBatchComparison(files:files.dropLast() + [file(record,id)],expected:2)
        try check(!mixed.matched && mixed.lines.joined().contains(marker) && mixed.lines.joined().contains("两份收件箱记录一致"))
    }
    for invalid in [[],files + [link],files + [folder],Array(repeating:path,count:17)] {
        try check((try? InboxBatchComparison(files:invalid,expected:2)) == nil)
    }
    do {
        _ = try InboxBatchComparison(files:[link,files[0],folder,files[1],link],expected:2)
        try check(false)
    } catch let error as Problem {
        try check(error.localizedDescription == "第 1、3、5 份清单无法读取或格式无效，请检查原始文件")
    }
    print("PASS batch invalid positions · all unreadable files, no paths or partial comparison")
    for count in [1,5] { try check((try? InboxBatchComparison(files:files,expected:count)) == nil) }
    print("PASS batch inbox files · full rounds, ordering, missing, duplicates, mixed results and strict loading")

    // Enumerate ordered B selections (including duplicates) for every
    // 2–4 member subset. Matching uses all 64 digits, even for shared prefixes.
    let aFiles = try [files[0],files[1],file(a,digest),file(a,String(repeating:"c",count:64))]
    let bFiles = try [files[3],files[2],file(b,digest),file(b,String(repeating:"c",count:64))]
    let originals = try aFiles.enumerated().map { index,url in
        InboxReplyComparison.Original(member:index+1,file:url,data:try Data(contentsOf:url))
    }
    var passed = 0, blocked = 0
    for mask in 1..<16 where mask.nonzeroBitCount >= 2 {
        let chosen = originals.filter { mask & (1 << ($0.member-1)) != 0 }
        for code in 0..<(1 << (2*chosen.count)) {
            let order = chosen.indices.map { (code >> ($0*2)) & 3 }
            let report = try InboxReplyComparison(originals:chosen,replies:order.map { bFiles[$0] })
            try check(report.matched == (order.sorted() == chosen.map { $0.member-1 }))
            try check(report.foreign == order.filter { mask & (1 << $0) == 0 }.count)
            try check(report.foreignFiles == order.filter { mask & (1 << $0) == 0 }.map { bFiles[$0] })
            try check(!report.summary.contains("private-"))
            for source in chosen {
                let count = order.filter { $0 == source.member-1 }.count
                let entry = report.entries[source.member]
                try check(entry?.matched == (count == 1))
                let expected = count > 1 ? Array(repeating:bFiles[source.member-1],count:count) : []
                try check(entry?.filesToInspect == expected && entry?.message.contains("private-") == false)
                try check(entry?.message.contains(count == 0 ? "缺少" : count == 1 ? "一致" : "重复") == true)
            }
            if report.matched { passed += 1 } else { blocked += 1 }
        }
    }
    try check(passed == 60 && blocked == 548)
    let pair = Array(originals.prefix(2))
    for (record,marker) in [(waiting,"等待"),(another,"主题不同"),(pending,"待回执"),(missing,"缺单")] {
        let affected = try file(record,id)
        let report = try InboxReplyComparison(originals:pair,replies:[bFiles[1],affected])
        try check(report.entries[1]?.filesToInspect == [affected] && report.entries[2]?.filesToInspect == [])
        try check(!report.matched && report.entries[1]?.message.contains(marker) == true && report.entries[2]?.matched == true)
    }
    let secondCopy = try file(b,id)
    let selected = try InboxReplyComparison(originals:pair,replies:[secondCopy,bFiles[2],bFiles[0],bFiles[1]])
    try check(selected.foreignFiles == [bFiles[2]])
    try check(selected.entries[1]?.filesToInspect == [secondCopy,bFiles[0]])
    try check(selected.entries[2]?.filesToInspect == [])
    let disputed = try file(pending,other)
    let mixedReplies = try InboxReplyComparison(originals:originals.reversed(),replies:[disputed,secondCopy,bFiles[0]])
    try check(mixedReplies.summary == "待核对 · 0/4 组一致\n缺件 · 成员 3、4\n重复 · 成员 1\n差异 · 成员 2")
    try check(selected.summary.contains("另有 1 份不属于本批") && selected.summary.hasSuffix("重复 · 成员 1"))
    try check(try InboxReplyComparison(originals:pair,replies:Array(bFiles.prefix(2))).summary == "本批 2 组导出记录一致")
    print("PASS reply member diagnostics · ordered missing, duplicate, differing and foreign replies")
    print("PASS reply locations · duplicate copies, unrelated rounds, mismatches and private filenames")
    for invalid in [[],[link],[aFiles[0]],[folder],Array(repeating:bFiles[0],count:17)] {
        try check((try? InboxReplyComparison(originals:pair,replies:invalid)) == nil)
    }
    try check((try? InboxReplyComparison(originals:[pair[0],pair[0]],replies:bFiles)) == nil)
    // Replace both halves with an internally consistent pair from another batch.
    try originals[2].data.write(to:aFiles[0])
    try check(try InboxBatchComparison(files:[aFiles[0],bFiles[2],aFiles[1],bFiles[1]],expected:2).matched)
    try check((try? InboxReplyComparison(originals:pair,replies:[bFiles[2],bFiles[1]])) == nil)
    try fm.removeItem(at:aFiles[0])
    try check((try? InboxReplyComparison(originals:pair,replies:bFiles)) == nil)
    print("PASS batch reply files · \(passed) matched, \(blocked) blocked, original replacement and missing, wrong side and mixed results")
}
