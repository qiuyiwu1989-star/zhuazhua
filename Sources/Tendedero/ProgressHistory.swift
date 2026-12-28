import SwiftUI

extension LibraryItem {
    var evidenceLabel: String {
        let value = ["原文划线","讨论摘句","讨论提炼","未命名笔记"].contains(title) && !excerpt.isEmpty ? excerpt : title
        return kindName + " · " + value.prefix(32) + (value.count > 32 ? "…" : "")
    }
}

struct ProgressHistory: View {
    let input: ReviewInput
    let store: ResearchTopics
    let read: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var restoring: ResearchProgress?
    @State private var clearing = false
    @State private var warning = ""
    private var topic: ResearchTopic { input.topic }

    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            HStack(alignment:.firstTextBaseline) {
                Text("观点演变").font(.system(size:19,weight:.semibold))
                Text(topic.name).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Text("仅本机").font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            ScrollView {
                LazyVStack(alignment:.leading,spacing:16) {
                    if let current = topic.progress {
                        entry(current,label:"当前",current:true)
                    }
                    if topic.prior.isEmpty {
                        Divider()
                        Text("下次编辑时勾选「保留上一版」，就能在这里对照前后的判断。")
                            .lineSpacing(4).foregroundStyle(.secondary)
                    }
                    ForEach(topic.prior.indices,id:\.self) { index in
                        let prior = topic.prior[index]
                        if index > 0 || topic.progress != nil { Divider() }
                        entry(prior,label:"第 \(topic.prior.count - index) 版",current:false)
                    }
                }.padding(.trailing,10).padding(.vertical,3)
            }
            Divider()
            if !warning.isEmpty { Text(warning).foregroundStyle(.red) }
            HStack {
                if !topic.prior.isEmpty {
                    Button("清空历史…") { clearing = true }.buttonStyle(.plain).foregroundStyle(.secondary)
                }
                Spacer()
                Button("返回摘要") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(22).frame(width:535,height:430)
        .alert("将这一版设为当前进展？",isPresented:Binding(get:{ restoring != nil },set:{ if !$0 { restoring = nil } }),
               presenting:restoring) { version in
            Button("设为当前") {
                if store.restoreProgress(topic.id,revision:version) { dismiss() } else { warning = store.error }
            }
            Button("取消",role:.cancel) {}
        } message: { _ in Text("当前进展将存入历史。已移出主题的资料不会重新加入。") }
        .alert("清空这个主题的历史记录？",isPresented:$clearing) {
            Button("清空历史",role:.destructive) {
                if store.clearHistory(topic.id) { dismiss() } else { warning = store.error }
            }
            Button("取消",role:.cancel) {}
        } message: { Text("当前进展和原资料都会保留。清除的历史版本无法恢复。") }
    }

    private func entry(_ p: ResearchProgress,label: String,current: Bool) -> some View {
        VStack(alignment:.leading,spacing:8) {
            HStack(spacing:10) {
                Text(label).fontWeight(.semibold).foregroundStyle(current ? DeskStyle.ink : Color.primary)
                Text(p.updated.formatted(date:.abbreviated,time:.shortened)).foregroundStyle(.secondary)
                Spacer()
                if !current && topic.progress?.matches(p) != true {
                    Button("设为当前…") { restoring = p }.buttonStyle(.link)
                }
            }.font(.callout)
            if !p.judgment.isEmpty {
                Text(p.judgment).font(.system(size:15,weight:.medium)).lineSpacing(4).textSelection(.enabled)
            }
            if let why = p.rationale {
                Text("依据  " + why).foregroundStyle(.secondary).lineSpacing(3).textSelection(.enabled)
            }
            if let id = p.evidenceID {
                if let row = input.items.first(where:{ $0.id == id }) {
                    Button {
                        dismiss()
                        DispatchQueue.main.async { read(id) }
                    } label: {
                        Label(row.evidenceLabel,systemImage:"link").lineLimit(1)
                    }.buttonStyle(.plain).foregroundStyle(DeskStyle.ink).help("查看原资料")
                } else {
                    Text("关联资料已移出主题或不可用").font(.caption).foregroundStyle(.secondary)
                }
            }
            if !p.next.isEmpty {
                Text("下一步  " + p.next).lineSpacing(3).textSelection(.enabled)
            }
        }.frame(maxWidth:.infinity,alignment:.leading).fixedSize(horizontal:false,vertical:true)
    }
}
