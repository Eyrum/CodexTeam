import Foundation

// Completed records come directly from GitHub. Only the intermediate frames
// are reconstructed locally from job times, never treated as live API reads.
struct GitHubCIReplay: Sendable {
    let sha: String
    let count: Int
    let failed, recovered: Data
    let initialFrames, retryFrames: [Data]

    private struct Job: Decodable {
        let id, run_id, run_attempt: Int
        let name, status, conclusion, head_sha: String
        let started_at, completed_at: Date
    }

    private struct Sample {
        let job: Job
        let record: [String:Any]
    }

    private static func page(_ records: [[String:Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject:["total_count":records.count,"check_runs":records])
    }

    // Equal timestamps form one update. During a staggered rerun, keep the
    // previous failure visible until its replacement starts.
    private static func running(_ samples: [Sample], previous: [Sample] = []) throws -> [Data] {
        let times = Set(samples.flatMap { [$0.job.started_at,$0.job.completed_at] })
        var frames = [Data]()
        for time in times.sorted() {
            var records = [[String:Any]]()
            var active = false
            for (index,sample) in samples.enumerated() {
                if time < sample.job.started_at {
                    if !previous.isEmpty { records.append(previous[index].record) }
                    continue
                }
                var record = sample.record
                if time < sample.job.completed_at {
                    active = true
                    record["status"] = "in_progress"
                    record["conclusion"] = NSNull()
                    record["completed_at"] = NSNull()
                }
                records.append(record)
            }
            if active { frames.append(try page(records)) }
        }
        return frames
    }

    typealias Get = (String,String) throws -> Data
    static func load(_ args: [String], get: Get? = nil) throws -> Self {
        let ids = args.dropFirst(2).compactMap { Int($0) }
        guard (4...10).contains(args.count), args.count.isMultiple(of:2),
              DevJob.validRepository(args[0]), DevJob.validSHA(args[1]),
              ids.count == args.count - 2, ids.allSatisfy({ $0 > 0 }), Set(ids).count == ids.count else {
            throw Problem("用法 ./build.sh --test-ci-recovery owner/repo headSHA 失败作业编号 成功作业编号（1 到 4 组，编号不重复）")
        }
        let repo = args[0], sha = args[1].lowercased()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let read = get ?? { try GitHubPR.get($0,fields:$1) }
        func fetch(_ id: Int, _ result: String) throws -> Sample {
            let raw = try read("repos/\(repo)/actions/jobs/\(id)",
                               "{id,run_id,run_attempt,name,status,conclusion,head_sha,started_at,completed_at}")
            let job = try decoder.decode(Job.self,from:raw)
            guard job.id == id, job.head_sha.lowercased() == sha, job.status == "completed",
                  job.run_id > 0, job.run_attempt > 0, job.conclusion == result, job.started_at <= job.completed_at else {
                throw Problem("作业未完成或提交、时间、结果不匹配")
            }
            let data = try read("repos/\(repo)/check-runs/\(id)",GitHubPR.checkFields)
            let url = "https://github.com/\(repo)/actions/runs/\(job.run_id)/job/\(id)"
            guard let record = try JSONSerialization.jsonObject(with:data) as? [String:Any],
                  record["id"] as? Int == id, record["name"] as? String == job.name,
                  (record["head_sha"] as? String)?.lowercased() == sha, record["status"] as? String == job.status,
                  record["conclusion"] as? String == result, (record["app_id"] as? Int ?? 0) > 0,
                  (record["details_url"] as? String)?.lowercased() == url.lowercased() else {
                throw Problem("GitHub 作业与检查记录不符")
            }
            return Sample(job:job,record:record)
        }
        var first = [Sample](), retry = [Sample]()
        for index in stride(from:0,to:ids.count,by:2) {
            let a = try fetch(ids[index],"failure"), b = try fetch(ids[index+1],"success")
            guard a.job.run_id == b.job.run_id, a.job.run_attempt < b.job.run_attempt,
                  a.job.name == b.job.name, a.record["app_id"] as? Int == b.record["app_id"] as? Int,
                  !first.contains(where:{ $0.job.name == a.job.name }),
                  first.allSatisfy({ $0.job.run_id == a.job.run_id && $0.job.run_attempt == a.job.run_attempt }),
                  retry.allSatisfy({ $0.job.run_attempt == b.job.run_attempt }) else {
                throw Problem("各组须来自同一工作流的相同两次尝试，按不同作业名称配对失败和成功记录")
            }
            first.append(a)
            retry.append(b)
        }
        guard let end = first.map(\.job.completed_at).max(), let start = retry.map(\.job.started_at).min(),
              end <= start else { throw Problem("前后两次尝试时间重叠，无法回放") }
        if get == nil {
            print("GitHub GET · \(repo) · \(sha.prefix(12)) · run \(first[0].job.run_id) · attempts \(first[0].job.run_attempt) → \(retry[0].job.run_attempt) · \(first.count) 组")
        }
        return try Self(sha:sha,count:first.count,failed:page(first.map(\.record)),recovered:page(retry.map(\.record)),
                        initialFrames:running(first),retryFrames:running(retry,previous:first))
    }
}
