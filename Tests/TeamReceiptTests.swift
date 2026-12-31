import Foundation

private func testTeamSessions() throws {
    let nonce = Data(repeating:9,count:32)
    let tags = (0...5).map { Data(repeating:UInt8($0),count:32).base64EncodedString() }
    for n in 2...4 {
        let last = n == 2 ? 1 : 3
        let peers = Dictionary(uniqueKeysWithValues:(1...n).map { ($0,tags[$0]) })
        let host = try TeamSession(count:n,slot:0,lan:true,nonce:nonce,local:tags[0],remotes:peers)
        require(host.distinctBoots == n+1,"initial roster")
        for (phase,slot) in [(TeamSession.Phase.progress,1),(.acceptance,last)] {
            let before = host.verified
            let wrong: TeamSession.Phase = phase == .acceptance ? .progress : .acceptance
            require((try? host.confirm(wrong,peer:slot,local:tags[0],remote:tags[slot])) == nil,"wrong stage")
            require((try? host.confirm(phase,peer:2,local:tags[0],remote:tags[2])) == nil,"wrong slot")
            require((try? host.confirm(phase,peer:slot,local:tags[5],remote:tags[slot])) == nil,"host changed")
            for value in [nil, "private", tags[2], tags[5]] {
                require((try? host.confirm(phase,peer:slot,local:tags[0],remote:value)) == nil,"member changed")
            }
            require(host.verified == before,"failed check recorded")
            try host.confirm(phase,peer:slot,local:tags[0],remote:tags[slot])
            require((try? host.confirm(phase,peer:slot,local:tags[0],remote:tags[slot])) == nil,"duplicate stage")
        }
        require(host.verified == [.progress,.acceptance],"both interruptions")
        for slot in 1...n {
            let member = try TeamSession(count:n,slot:slot,lan:true,nonce:nonce,local:tags[slot],remotes:[0:tags[0]])
            for phase in TeamSession.Phase.allCases {
                require((try? member.confirm(phase,peer:0,local:tags[slot],remote:tags[5])) == nil,"coordinator changed")
                let involved = slot == (phase == .progress ? 1 : last)
                let accepted = (try? member.confirm(phase,peer:0,local:tags[slot],remote:tags[0])) != nil
                require(accepted == involved,"member phase")
            }
        }
    }
    for invalid in [[0:tags[1]],[0:"private"],[2:tags[2]],[:]] {
        require((try? TeamSession(count:2,slot:1,lan:true,nonce:nonce,local:tags[1],remotes:invalid)) == nil,"initial host")
    }
    print("PASS team sessions · 2–4 members, both stages, changed host, slot, boot, missing and repeated checks")
}

func testTeamReceipts() throws {
    try testTeamSessions()
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
    try files.createDirectory(at:root,withIntermediateDirectories:false)
    defer { try? files.removeItem(at:root) }
    let id = UUID()
    let jobs = [
        TeamReceipt.Job(member:1,prefix:"AB012345",state:.cancelled,accepted:false,closed:true),
        TeamReceipt.Job(member:2,prefix:"BB012345",state:.completed,accepted:true,closed:true),
        TeamReceipt.Job(member:2,prefix:"CB012345",state:.rejected,accepted:false,closed:true),
        TeamReceipt.Job(member:1,prefix:"DB012345",state:.completed,accepted:true,closed:true)
    ]
    let summary = TeamReceipt.Summary(distinctBoots:1,handoff:["AB012345","CB012345","DB012345"],
                                     beforeACK:1,afterACK:2,archived:true,departed:2,retained:[1])
    let host = TeamReceipt(run:id,mode:"local",count:2,slot:0,reconnects:[.progress,.acceptance],ackResponders:[2],jobs:jobs,pending:0,
                           exitCheck:.replacementIsolated,summary:summary)
    try host.save(in:root)
    for slot in 1...2 {
        try TeamReceipt(run:id,mode:"local",count:2,slot:slot,reconnects:slot == 1 ? [.progress,.acceptance] : [],
                        ackResponders:slot == 1 ? [] : [2],
                        jobs:jobs.filter { $0.member == slot },
                        pending:0,exitCheck:slot == 2 ? .trustRemoved : .bindingRetained,summary:nil).save(in:root)
    }
    require((try? host.save(in:root)) == nil,"receipt overwrite")
    let report = try TeamReceipt.verify(in:root)
    require(report.contains("本机回环") && report.contains("多机待验"),"receipt mode")
    let all = try files.contentsOfDirectory(at:root,includingPropertiesForKeys:nil).sorted { $0.path < $1.path }
    let original = try all.map { try Data(contentsOf:$0) }
    let empty = try TeamReceipt.fieldChecklist(in:nil)
    require(empty.contains("未载入多人记录") && !empty.contains("角色记录一致"),"blank checklist")
    let local = try TeamReceipt.fieldChecklist(in:root)
    require(local.contains("本机回环 · 3 份角色记录一致 · 启动会话 1 · 仍需跨机演练")
            && local.contains("1/2 → 2/2") && local.contains("成员 2 退出后保留 1 条连接"),"local checklist")
    require(!empty.contains("演练核对码") && !local.contains("演练核对码"),"non-LAN checklist code")
    // Synthetic modes test the presentation only, not physical devices.
    for mode in ["bonjour","lan"] {
        for (index,bytes) in original.enumerated() {
            var fixture = String(decoding:bytes,as:UTF8.self).replacingOccurrences(of:"local",with:mode)
            if mode == "lan" {
                fixture = fixture.replacingOccurrences(of:"\"distinctBoots\":1",with:"\"distinctBoots\":3")
            }
            try Data(fixture.utf8).write(to:all[index])
        }
        let sheet = try TeamReceipt.fieldChecklist(in:root)
        require(sheet.contains(mode == "lan" ? "多机局域网 · 3 份角色记录一致 · 启动会话 3 · 请当面核实"
                                           : "同机 Bonjour · 3 份角色记录一致 · 启动会话 1 · 仍需跨机演练"),"field mode")
        if mode == "lan" {
            let marker = "演练核对码 lan1-\(AppVersion.build)-3-"
            let lines = sheet.split(separator:"\n").filter { $0.hasPrefix(marker) }
            require(lines.count == 1 && lines[0].count == marker.count + 32,"LAN comparison code")
            let baseline = try all.map { try Data(contentsOf:$0) }
            for (old,new) in [(id.uuidString,UUID().uuidString),("BB012345","BB012346")] {
                for (index,bytes) in baseline.enumerated() {
                    let changed = String(decoding:bytes,as:UTF8.self).replacingOccurrences(of:old,with:new)
                    try Data(changed.utf8).write(to:all[index])
                }
                let other = try TeamReceipt.fieldChecklist(in:root)
                require(other.contains(marker) && !other.contains(lines[0]),"same roster, different exercise content")
            }
            for index in all.indices { try baseline[index].write(to:all[all.count-1-index]) }
            let reordered = try TeamReceipt.fieldChecklist(in:root)
            require(reordered == sheet,"LAN comparison depends on filenames")
            print("PASS team field code · round and assignment changes, stable across renames")
        } else {
            require(!sheet.contains("演练核对码"),"Bonjour checklist code")
        }
        for page in [empty,local,sheet] {
            require(page.contains(AppVersion.version) && page.contains("构建 \(AppVersion.build)")
                    && !page.contains(id.uuidString) && !page.contains(root.path)
                    && !jobs.contains { page.contains($0.prefix) },"checklist privacy")
            let rows = page.split(separator:"\n").filter { $0.hasPrefix("| ") }.dropFirst(2)
            require(rows.count == 11 && rows.allSatisfy { $0.hasSuffix("| 待验 | |") },"field items still pending")
        }
    }
    for index in all.indices { try original[index].write(to:all[index]) }
    print("PASS team field checklist · blank, local, synthetic Bonjour and LAN, no identifiers, 11 pending")
    let copy = root.appendingPathComponent("副本")
    let saved = try TeamReceipt.verify(in:root,savingTo:copy.path)
    let verified = try TeamReceipt.verify(in:copy)
    let copies = try all.map { try Data(contentsOf:copy.appendingPathComponent($0.lastPathComponent)) }
    require(saved == report && verified == report && copies == original,"save full local team")
    try files.removeItem(at:copy)
    let memberFixture = TeamReceipt(run:id,mode:"lan",count:2,slot:1,reconnects:[.progress,.acceptance],ackResponders:[],
                                    jobs:jobs.filter { $0.member == 1 },
                                    pending:0,exitCheck:.bindingRetained,summary:nil)
    let source = root.appendingPathComponent("source")
    try files.createDirectory(at:source,withIntermediateDirectories:false)
    try host.save(in:source)
    try memberFixture.saveLive(in:source,destination:copy.path)
    let names = try files.contentsOfDirectory(atPath:copy.path)
    require(names == [memberFixture.filename],"LAN fixture excludes unrelated records")
    let header = "单份记录 · 整轮待验 · 构建 \(AppVersion.build) · 轮次 \(id.uuidString) · "
    let lanReport = try TeamReceipt.inspect(path:copy.appendingPathComponent(memberFixture.filename).path)
    require(lanReport == header + "成员 1 · 2 名成员 · 局域网","inspect single LAN fixture")
    require((try? TeamReceipt.verify(in:copy)) == nil,"one member cannot confirm a team")
    for (index,file) in all.enumerated() {
        let role = index == 0 ? "协调者" : "成员 \(index)"
        let result = try TeamReceipt.inspect(path:file.path)
        require(result == header + role + " · 2 名成员 · 本机回环","inspect team role")
    }
    require((try? PairReceipt.inspect(path:all[0].path)) == nil,"team summary used as a pair")
    let malformed = copy.appendingPathComponent("private.json")
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    for wrong in [[jobs[0]], [jobs[3],jobs[0]], [jobs[0],jobs[1]], [jobs[0],jobs[3],jobs[2]]] {
        let item = TeamReceipt(run:id,mode:"local",count:2,slot:1,reconnects:[.progress,.acceptance],ackResponders:[],jobs:wrong,pending:0,
                               exitCheck:.bindingRetained,summary:nil)
        try encoder.encode(item).write(to:malformed)
        require((try? TeamReceipt.inspect(path:malformed.path)) == nil,"invalid member sequence")
    }
    print("PASS team inspect · coordinator and member roles, missing, reordered and foreign jobs")
    try files.removeItem(at:copy)
    print("PASS team save · verified local set and single LAN member fixture")
    func reject(_ label: String, missing: String? = nil, repeated: String? = nil, conflict: String? = nil) {
        require((try? TeamReceipt.fieldChecklist(in:root)) == nil,label + " yielded a checklist")
        do {
            _ = try TeamReceipt.verify(in:root,savingTo:copy.path)
            require(false,label)
        } catch {
            require(!files.fileExists(atPath:copy.path),label + " published")
            let message = error.localizedDescription
            require(message.contains("待验") && !message.contains("private") && !message.contains(root.path)
                    && !message.contains(id.uuidString) && !jobs.contains { message.contains($0.prefix) },label)
            require(missing.map { message.contains("请补交「\($0)」的记录") }
                    ?? !message.contains("请补交"),label + " missing")
            require(repeated.map { message.contains("「\($0)」的记录重复") }
                    ?? !message.contains("的记录重复"),label + " repeated")
            require(conflict.map { message.contains("「\($0)」的记录内容不同") }
                    ?? !message.contains("的记录内容不同"),label + " conflict")
        }
    }
    func change(_ index: Int, _ from: String, _ to: String) throws {
        let data = String(decoding:original[index],as:UTF8.self)
        require(data.contains(from),"missing receipt fixture field " + from)
        try Data(data.replacingOccurrences(of:from,with:to).utf8).write(to:all[index])
        reject(from)
        try original[index].write(to:all[index])
    }
    try change(1,id.uuidString,UUID().uuidString)
    try change(2,"local","bonjour")
    try change(1,AppVersion.version,"private")
    try change(2,"\"build\":\"\(AppVersion.build)\"","\"build\":\"0\"")
    try change(0,"\"count\":2","\"count\":9223372036854775807")
    try change(0,"\"distinctBoots\":1","\"distinctBoots\":3")
    for index in 0...1 {
        for wrong in ["[]","[\"progress\"]","[\"acceptance\",\"progress\"]","[\"progress\",\"progress\"]"] {
            try change(index,"[\"progress\",\"acceptance\"]",wrong)
        }
    }
    try change(2,"\"reconnects\":[]","\"reconnects\":[\"progress\"]")
    for index in all.indices {
        try Data(String(decoding:original[index],as:UTF8.self).replacingOccurrences(of:"local",with:"lan").utf8).write(to:all[index])
    }
    reject("relabelled loopback run")
    for index in all.indices { try original[index].write(to:all[index]) }
    try change(1,"AB012345","EF012345")
    let changedOne = String(decoding:original[1],as:UTF8.self)
        .replacingOccurrences(of:"AB012345",with:"EF012345")
        .replacingOccurrences(of:"DB012345",with:"EF012346")
    let changedTwo = String(decoding:original[2],as:UTF8.self)
        .replacingOccurrences(of:"CB012345",with:"EF012347")
    try Data(changedTwo.utf8).write(to:all[2])
    try Data(changedOne.utf8).write(to:all[1])
    reject("multiple disagreement stages")
    do {
        _ = try TeamReceipt.verify(in:root)
        require(false,"mixed handoff mismatch accepted")
    } catch {
        require(error.localizedDescription == "待验 · 成员 1 与协调者记录不一致（初次分派、第 2 次交接） · 成员 2 与协调者记录不一致（第 1 次交接）",
                "wrong member, phase or private data in diagnostics")
    }
    for index in 1...2 { try original[index].write(to:all[index]) }
    print("PASS team receipt diagnostics · multiple members, initial assignment and both handoffs")
    require(report.contains("成员 2 的响应记录与协调者一致"),"online responder")
    let checklist = try TeamReceipt.fieldChecklist(in:root)
    require(checklist.contains("成员 2 的响应记录与协调者一致"),"checklist responder")
    for index in [0,2] {
        for invalid in ["[]","[1]","[2,2]","[1,2]","[3]"] {
            try change(index,"\"ackResponders\":[2]","\"ackResponders\":" + invalid)
        }
    }
    try change(1,"\"ackResponders\":[]","\"ackResponders\":[1]")
    try change(2,"\"ackResponders\":[2],","")
    print("PASS team responders · missing, wrong member, repeated, interrupted, extra")
    try change(0,"CB012345","AB012345")
    try change(0,"\"beforeACK\":1","\"beforeACK\":2")
    try change(0,"\"afterACK\":2","\"afterACK\":1")
    try change(0,"\"archived\":true","\"archived\":false")
    try change(0,"\"retained\":[1]","\"retained\":[2]")
    try change(2,"trustRemoved","bindingRetained")
    try change(1,"\"pending\":0","\"pending\":1")
    try change(1,"\"closed\":true","\"closed\":false")
    try change(1,"\"accepted\":true","\"accepted\":false")
    try change(1,"\"slot\":1","\"slot\":1,\"slot\":1")
    try change(2,"\"slot\":2","\"slot\":2,\"text\":\"private\"")
    try files.removeItem(at:all[0])
    reject("missing coordinator",missing:"协调者")
    try files.removeItem(at:all[1])
    reject("only second member",missing:"协调者、成员 1")
    try original[0].write(to:all[0])
    try original[1].write(to:all[1])
    for (index,data) in original.enumerated() {
        try data.write(to:root.appendingPathComponent("private-\(index).json"))
    }
    reject("duplicate set",repeated:"协调者、成员 1、成员 2")
    for index in original.indices {
        try files.removeItem(at:root.appendingPathComponent("private-\(index).json"))
    }
    try original[1].write(to:all[2])
    reject("duplicate member",missing:"成员 2",repeated:"成员 1")
    let member = String(decoding:original[1],as:UTF8.self)
    try Data(member.replacingOccurrences(of:"AB012345",with:"EF012345").utf8).write(to:all[2])
    reject("conflict and missing member",missing:"成员 2",conflict:"成员 1")
    for invalid in [member.replacingOccurrences(of:id.uuidString,with:UUID().uuidString),
                    member.replacingOccurrences(of:"local",with:"bonjour"),
                    member.replacingOccurrences(of:"\"count\":2",with:"\"count\":4"),
                    member.replacingOccurrences(of:AppVersion.version,with:"private")] {
        try Data(invalid.utf8).write(to:all[2])
        reject("unrelated or invalid duplicate")
    }
    try Data(repeating:65,count:4097).write(to:all[2])
    reject("oversized file")
    try files.removeItem(at:all[2])
    reject("missing member",missing:"成员 2")
    require((try? PairReceipt.verify(in:root)) == nil,"two team receipts used as a pair")
    let link = root.appendingPathComponent("private.json")
    let target = root.appendingPathComponent("member.data")
    try original[2].write(to:target)
    try files.createSymbolicLink(at:link,withDestinationURL:target)
    reject("symbolic link")
    print("PASS team role diagnostics · missing, duplicate, mixed runs, sizes, builds and modes")
    print("PASS team receipts · same-run agreement, roles, handoff, ACKs, exit and redaction")
}
