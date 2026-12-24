import Foundation

// Read two *existing* Actions jobs. Convert only their real Check Run records
// into single-item pages for the isolated test, never a repository-wide verdict.
struct GitHubCIReplay: Sendable {
    let sha: String
    let failed: Data
    let recovered: Data

    private struct Job: Decodable {
        let id, run_id, run_attempt: Int
        let name, status, conclusion, head_sha: String
    }

    static func load(_ args: [String]) throws -> Self {
        guard args.count == 4, DevJob.validRepository(args[0]), DevJob.validSHA(args[1]),
              let first = Int(args[2]), first > 0, let second = Int(args[3]), second > 0, first != second else {
            throw Problem("用法 ./build.sh --test-ci-recovery owner/repo headSHA 失败作业编号 成功作业编号")
        }
        let repo = args[0], sha = args[1].lowercased()
        func fetch(_ id: Int) throws -> Job {
            let raw = try GitHubPR.get("repos/\(repo)/actions/jobs/\(id)",
                                       fields:"{id,run_id,run_attempt,name,status,conclusion,head_sha}")
            let job = try JSONDecoder().decode(Job.self,from:raw)
            guard job.id == id, job.head_sha.lowercased() == sha, job.status == "completed" else {
                throw Problem("作业未完成或提交不匹配")
            }
            return job
        }
        let a = try fetch(first), b = try fetch(second)
        guard a.run_id == b.run_id, a.run_attempt > 0, a.run_attempt < b.run_attempt,
              a.name == b.name, a.conclusion == "failure", b.conclusion == "success" else {
            throw Problem("需要同一工作流、同名作业按先失败后成功的顺序重跑")
        }
        func page(_ job: Job) throws -> Data {
            let result = try GitHubPR.get("repos/\(repo)/check-runs/\(job.id)",
                                          fields:"{total_count:1,check_runs:[\(GitHubPR.checkFields)]}")
            let url = "https://github.com/\(repo)/actions/runs/\(job.run_id)/job/\(job.id)"
            guard let page = try JSONSerialization.jsonObject(with:result) as? [String:Any],
                  let record = (page["check_runs"] as? [[String:Any]])?.first,
                  record["id"] as? Int == job.id, record["name"] as? String == job.name,
                  record["conclusion"] as? String == job.conclusion,
                  (record["details_url"] as? String)?.lowercased() == url.lowercased() else {
                throw Problem("GitHub 作业与检查记录不符")
            }
            return result
        }
        let failed = try page(a), recovered = try page(b)
        // The same parser used in the window will check the commit and provider.
        print("GitHub GET · \(repo) · \(sha.prefix(12)) · run \(a.run_id) · attempts \(a.run_attempt) → \(b.run_attempt)")
        return Self(sha:sha,failed:failed,recovered:recovered)
    }
}
