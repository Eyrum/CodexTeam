import SwiftUI

struct PRReviewDraft: Identifiable {
    let id = UUID()
    let job: DevJob
    let binding: UUID
    var title: String { job.incoming ? "回应评审" : "提出评审" }
}

struct PRReviewHistory: View {
    let job: DevJob

    private func round(_ review: DevPRReview, number: Int) -> some View {
        let reply = job.prReplies?.first { $0.reviewId == review.reviewId }
        return VStack(alignment:.leading,spacing:5) {
            HStack {
                Text("第 \(number) 轮").fontWeight(.medium)
                Text(String(review.reviewedSHA.prefix(12))).font(.caption.monospaced())
                if let fix = reply?.delivery {
                    Image(systemName:"arrow.right")
                    Text(String(fix.headSHA.prefix(12))).font(.caption.monospaced())
                }
                Spacer()
                Text(reply == nil ? "待回应" : reply?.delivery == nil ? "已说明" : "已回传修复")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(verbatim:"评审　" + review.text)
            if let reply {
                Text(verbatim:"回应　" + reply.text)
                if let fix = reply.delivery { Text(verbatim:"测试　" + fix.tests) }
            }
            DisclosureGroup("核对完整编号") {
                VStack(alignment:.leading,spacing:3) {
                    Text(verbatim:"评审 ID  " + review.reviewId.uuidString)
                    Text(verbatim:"原提交   " + review.reviewedSHA)
                    if let fix = reply?.delivery { Text(verbatim:"新提交   " + fix.headSHA) }
                }.font(.caption.monospaced()).frame(maxWidth:.infinity,alignment:.leading)
            }.font(.caption)
        }.fixedSize(horizontal:false,vertical:true)
    }

    @ViewBuilder var body: some View {
        if let reviews = job.prReviews, let last = reviews.last {
            round(last,number:reviews.count)
            if reviews.count > 1 || job.originalDelivery != nil {
                DisclosureGroup("查看先前交付与评审") {
                    VStack(alignment:.leading,spacing:8) {
                        if let initial = job.originalDelivery {
                            Text("首次交付").fontWeight(.medium)
                            Text(initial.headSHA).font(.caption.monospaced())
                            Text(verbatim:initial.tests)
                        }
                        ForEach(Array(reviews.indices.dropLast()),id:\.self) { index in
                            Divider()
                            round(reviews[index],number:index + 1)
                        }
                    }.fixedSize(horizontal:false,vertical:true).frame(maxWidth:.infinity,alignment:.leading)
                }.font(.callout)
            }
        }
    }
}

struct PRReviewEditor: View {
    @ObservedObject var peer: Peer
    let topic: Topic
    let draft: PRReviewDraft
    let finish: (String) -> Void
    @State private var note = ""
    @State private var repair = true
    @State private var sha = ""
    @State private var tests = ""
    @State private var error = ""

    private var job: DevJob { draft.job }

    private func send() {
        guard let base = job.headSHA else { return }
        let action: Peer.PRAction
        if job.incoming {
            guard let review = job.pendingPRReview else { return }
            let fix = repair ? DevPRDelivery(headSHA:sha,tests:tests) : nil
            let reply = DevPRReply(reviewId:review.reviewId,text:note,delivery:fix)
            action = .respond(reply,reviewedSHA:base)
        } else {
            action = .request(DevPRReview(reviewId:draft.id,reviewedSHA:base,text:note))
        }
        do {
            try peer.reviewPR(action,job:job,binding:draft.binding)
            finish("已保存评审记录，请核对本单同步状态")
        } catch { self.error = error.localizedDescription }
    }

    private func input(_ title: String, _ value: Binding<String>) -> some View {
        let text = value.wrappedValue
        return VStack(alignment:.leading,spacing:4) {
            HStack {
                Text(title).fontWeight(.medium)
                Spacer()
                Text("单行 · \(text.utf8.count) / 600 字节").font(.caption)
                    .foregroundStyle(!text.isEmpty && !DevLifecycle.validText(text) ? Color.red : .secondary)
            }
            TextField(title,text:value,axis:.vertical).lineLimit(2...4).textFieldStyle(.roundedBorder)
        }
    }

    var body: some View {
        let stale = peer.lifecycleBinding != draft.binding || !peer.jobs.contains(job) || peer.syncConflicts.contains(job.id)
        let needsFix = job.incoming && repair
        let canSend = !stale && !peer.invites.pending && DevLifecycle.validText(note)
            && (!needsFix || (DevJob.validSHA(sha) && DevLifecycle.validText(tests)))
        return VStack(alignment:.leading,spacing:12) {
            Text(draft.title).font(.title2.bold())
            Text(verbatim:topic.projectId + " / " + topic.conversationId + " · " + job.id.uuidString).font(.caption)
            VStack(alignment:.leading,spacing:5) {
                Text(verbatim:job.prURL ?? "").fontWeight(.medium)
                Text(verbatim:"原提交  " + (job.headSHA ?? "")).font(.callout.monospaced())
                ScrollView {
                    Text(verbatim:job.pendingPRReview.map { "评审意见　" + $0.text } ?? "测试摘要　" + (job.tests ?? ""))
                        .fixedSize(horizontal:false,vertical:true).frame(maxWidth:.infinity,alignment:.leading)
                }.frame(maxHeight:90)
            }.padding(10).background(.background,in:RoundedRectangle(cornerRadius:8))
            if job.incoming {
                Picker("回应方式",selection:$repair) {
                    Text("回传修复").tag(true)
                    Text("仅回复说明").tag(false)
                }.pickerStyle(.segmented).labelsHidden()
                if repair {
                    TextField("同一 \(job.deliveryName) 已推送的新提交 SHA，40 位",text:$sha).textFieldStyle(.roundedBorder)
                    input("实际运行的测试和结果",$tests)
                }
            }
            input(job.incoming ? "回应说明" : "评审意见与复验条件",$note)
            Text(needsFix ? "仅回报经本人授权推送并核实的修复。本操作不会推送代码。" :
                 "请先核对 \(job.provider) 当前提交。内容仅在原单同步，不会向平台发评论或自动验收。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            if stale { Text("原单或连接已变化，请返回重新核对。").foregroundStyle(.orange) }
            else if !error.isEmpty { Text(verbatim:error).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("返回") { finish("") }.keyboardShortcut(.cancelAction)
                Button(needsFix ? "回传修复" : (job.incoming ? "发送说明" : "发送评审")) { send() }
                    .buttonStyle(.borderedProminent).disabled(!canSend)
            }
        }.textSelection(.enabled).padding(20).frame(width:540)
    }
}
