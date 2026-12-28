import SwiftUI

private struct ProgressEditor: View {
    let topic: ResearchTopic
    let items: [LibraryItem]
    let store: ResearchTopics
    @State var judgment: String
    @State var question: String
    @State var rationale: String
    @State var evidenceID: String?
    @State private var archive = true
    @State private var warning = ""
    @FocusState private var writing: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Text(topic.name).font(.system(size:18,weight:.semibold)).lineLimit(2)
            VStack(alignment:.leading,spacing:7) {
                Text("我的判断").fontWeight(.medium)
                TextField("根据这些资料，你目前怎么看？",text:$judgment,axis:.vertical)
                    .lineLimit(2...4).focused($writing).accessibilityLabel("我的判断")
            }
            VStack(alignment:.leading,spacing:7) {
                Text("判断依据").fontWeight(.medium)
                TextField("什么证据让你这样想，或改变了主意？",text:$rationale,axis:.vertical)
                    .lineLimit(2...3).accessibilityLabel("判断依据")
                if !items.isEmpty || evidenceID != nil {
                    Picker("关联资料",selection:$evidenceID) {
                        Text("不关联").tag(String?.none)
                        ForEach(items) { row in
                            Text(row.evidenceLabel).tag(Optional(row.id))
                        }
                    }.labelsHidden().accessibilityLabel("关联资料").frame(maxWidth:.infinity,alignment:.leading)
                }
            }
            VStack(alignment:.leading,spacing:7) {
                Text("下一步想弄清的问题").fontWeight(.medium)
                TextField("下次打开时，想从哪个问题接着想？",text:$question,axis:.vertical)
                    .lineLimit(1...3).accessibilityLabel("下一步想弄清的问题")
            }
            if topic.progress != nil {
                Toggle("保留上一版，方便回看观点演变",isOn:$archive).toggleStyle(.checkbox)
            }
            if !warning.isEmpty { Text(warning).foregroundStyle(.red) }
            HStack {
                Label("只保存在这台 Mac",systemImage:"lock").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存进展") {
                    if store.updateProgress(topic.id,judgment:judgment,question:question,
                                            rationale:rationale,evidenceID:evidenceID,archive:archive) {
                        dismiss()
                    } else { warning = store.error }
                }.keyboardShortcut(.return,modifiers:.command).help("保存进展 ⌘↩")
                    .buttonStyle(.borderedProminent)
                    .disabled(judgment == (topic.progress?.judgment ?? "") && question == (topic.progress?.next ?? "")
                              && rationale == (topic.progress?.rationale ?? "") && evidenceID == topic.progress?.evidenceID)
            }
        }.textFieldStyle(.roundedBorder).padding(24).frame(width:470)
        .onAppear { writing = true }
    }
}

private struct ReviewExcerpt: View {
    let line: BriefLine
    let number: Int
    let source: LibraryItem
    let open: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action:open) {
            HStack(alignment:.top,spacing:10) {
                Text("[\(number)]").monospacedDigit().font(.system(size:12))
                    .foregroundStyle(DeskStyle.ink).frame(minWidth:18, alignment:.leading).padding(.top,2)
                VStack(alignment:.leading,spacing:6) {
                    Text(line.text).font(.system(size:15)).lineSpacing(4).multilineTextAlignment(.leading)
                        .fixedSize(horizontal:false,vertical:true)
                    HStack(spacing:6) {
                        Image(systemName:source.symbol).foregroundStyle(source.tint)
                        Text(line.source).fixedSize()
                        Text("·")
                        Text(source.title).lineLimit(1)
                    }.font(.system(size:12)).foregroundStyle(.secondary)
                }
                Spacer(minLength:0)
                Image(systemName:"chevron.right").font(.system(size:11,weight:.medium))
                    .foregroundStyle(hovered ? DeskStyle.ink : Color.secondary).padding(.top,4)
            }.padding(.vertical,9).padding(.horizontal,8)
            .background(hovered ? DeskStyle.muted : Color.clear, in:RoundedRectangle(cornerRadius:7))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hovered = $0 }.help("查看原资料 · " + source.title)
        .accessibilityLabel("查看原资料 \(number)，\(line.source)，\(line.text)")
    }
}

struct ReviewReader: View {
    let input: ReviewInput
    let resume: LibraryItem?
    let read: (String) -> Void
    let pick: () -> Void
    let cite: (CitationDraft) -> Void
    let store: ResearchTopics
    @State private var review: ResearchReview?
    @State private var editing = false
    @State private var showingHistory = false

    private var topic: ResearchTopic { input.topic }
    private var current: ResearchReview? { review?.input == input ? review : nil }

    var body: some View {
        VStack(spacing:0) {
            ScrollView {
                VStack(alignment:.leading,spacing:0) {
                    top
                    Divider().padding(.vertical,17)
                    progress
                    if let current {
                        if current.sections.isEmpty {
                            empty
                        } else {
                            ForEach(current.sections) { section in
                                Text(section.title).font(.system(size:16,weight:.semibold))
                                    .padding(.top,22).padding(.bottom,3)
                                ForEach(section.lines) { line in
                                    let number = current.number(line)
                                    ReviewExcerpt(line:line,number:number,source:current.sources[number-1]) {
                                        read(line.itemID)
                                    }.padding(.horizontal,-8)
                                }
                            }
                        }
                    } else if !input.items.isEmpty {
                        Text("正在从本机资料中摘录…").font(.callout).foregroundStyle(.secondary).padding(.top,24)
                    }
                }
                .padding(.horizontal,25).padding(.top,22).padding(.bottom,18)
                .frame(maxWidth:.infinity,alignment:.leading)
            }
            Divider()
            HStack(spacing:10) {
                Button("挑选资料",systemImage:"plus",action:pick).buttonStyle(DeskButton())
                Spacer()
                Button {
                    guard let current else { return }
                    cite(CitationDraft(items:current.sources,reviewText:current.markdown))
                } label: {
                    HStack { Text("带回 Codex"); Image(systemName:"arrow.right") }
                }.buttonStyle(DeskButton(prominent:true))
                .disabled(current?.hasContent != true)
                .help("预览摘要与出处，确认后再复制")
            }.padding(.horizontal,22).padding(.vertical,16)
        }
        .sheet(isPresented:$editing) {
            ProgressEditor(topic:topic,items:input.items,store:store,judgment:topic.progress?.judgment ?? "",
                           question:topic.progress?.next ?? "",rationale:topic.progress?.rationale ?? "",
                           evidenceID:input.items.first(where:{ $0.id == topic.progress?.evidenceID })?.id)
        }
        .sheet(isPresented:$showingHistory) {
            ProgressHistory(input:input,store:store,read:read)
        }
        .task(id:input) {
            let snapshot = input
            let job = Task.detached(priority:.userInitiated) { ResearchReview(snapshot) }
            let value = await withTaskCancellationHandler(operation:{ await job.value }, onCancel:{ job.cancel() })
            if !Task.isCancelled { review = value }
        }
    }

    private var top: some View {
        VStack(alignment:.leading,spacing:9) {
            HStack(alignment:.firstTextBaseline,spacing:10) {
                Text(topic.name).font(.system(size:23,weight:.semibold)).lineSpacing(4)
                    .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                Spacer(minLength:0)
                if let resume {
                    Button { read(resume.id) } label: {
                        Label("继续阅读",systemImage:"book").font(.callout)
                    }.buttonStyle(.plain).foregroundStyle(DeskStyle.ink).fixedSize()
                        .help("上次读到「\(resume.title)」")
                }
            }
            Text(input.breakdown).font(.system(size:12)).foregroundStyle(.secondary)
        }
    }

    private var progress: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Text("我的进展").font(.system(size:16,weight:.semibold))
                if topic.progress != nil || !topic.prior.isEmpty {
                    Button { showingHistory = true } label: {
                        Label("观点演变",systemImage:"clock.arrow.circlepath").font(.callout)
                    }.buttonStyle(.plain).foregroundStyle(DeskStyle.ink)
                        .help("查看 \(topic.prior.count) 条历史进展")
                }
                Spacer()
                Button { editing = true } label: {
                    Label(topic.progress == nil ? "写进展" : "编辑进展",systemImage:"square.and.pencil")
                }.buttonStyle(.plain).foregroundStyle(DeskStyle.ink)
            }
            if let progress = topic.progress {
                if !progress.judgment.isEmpty {
                    Text(progress.judgment).font(.system(size:16,weight:.medium)).lineSpacing(5)
                        .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                }
                if let reason = progress.rationale {
                    Text("依据  " + reason).foregroundStyle(.secondary).lineSpacing(4)
                        .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                }
                if let id = progress.evidenceID, let item = input.items.first(where:{ $0.id == id }) {
                    Button { read(id) } label:{
                        Label(item.evidenceLabel,systemImage:"link").lineLimit(1)
                    }.buttonStyle(.plain).foregroundStyle(DeskStyle.ink).help("查看判断依据")
                }
                if !progress.next.isEmpty {
                    HStack(alignment:.firstTextBaseline,spacing:9) {
                        Text("下一步").font(.system(size:13,weight:.semibold)).foregroundStyle(DeskStyle.ink).fixedSize()
                        Text(progress.next).font(.system(size:15)).lineSpacing(4).textSelection(.enabled)
                            .fixedSize(horizontal:false,vertical:true)
                    }.padding(.vertical,10).padding(.horizontal,12).frame(maxWidth:.infinity,alignment:.leading)
                    .background(DeskStyle.selection,in:RoundedRectangle(cornerRadius:7))
                }
            } else {
                Button { editing = true } label:{
                    Text("记下目前的判断，或者留一个下次想追问的问题。")
                        .multilineTextAlignment(.leading).lineSpacing(4).foregroundStyle(.secondary)
                        .frame(maxWidth:.infinity, alignment:.leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
    }

    private var empty: some View {
        VStack(alignment:.leading,spacing:8) {
            Text("关键摘录").font(.system(size:16,weight:.semibold))
            Text(input.items.isEmpty ? "加入划线、图片或笔记后，这里会列出值得回看的原句和出处。" :
                    "暂时没有合适的原句。可以给图片补一段备注，或加入一条划线。")
                .foregroundStyle(.secondary).lineSpacing(4)
        }.padding(.top,24)
    }
}
