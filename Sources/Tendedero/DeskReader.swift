import AppKit
import SwiftUI

struct CitationDraft: Identifiable {
    let id = UUID()
    let items: [LibraryItem]
    var reviewText: String? = nil
}

struct CitationSheet: View {
    let draft: CitationDraft
    @State private var text = ""
    @State private var status = ""
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            HStack {
                Label("带回 Codex", systemImage:"text.quote").font(.system(size:19,weight:.semibold))
                Spacer()
                Text(draft.reviewText == nil ? "\(draft.items.count) 条资料" : "研究摘要 · \(draft.items.count) 条引用来源").foregroundStyle(.secondary)
            }
            Text(draft.reviewText == nil ? "可以先删改内容。图片只带识别文字和备注，不会自动发送。" : "只复制这里的文字。可以先删改，原资料和研究进展保持不变。")
                .font(.callout).foregroundStyle(.secondary)
            TextEditor(text:$text).font(.system(size:15)).lineSpacing(4).scrollContentBackground(.hidden)
                .padding(10).background(DeskStyle.paper,in:RoundedRectangle(cornerRadius:10))
            HStack {
                if !status.isEmpty { Text(status).foregroundStyle(DeskStyle.ink) }
                Spacer()
                Button("返回阅读") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("复制资料",systemImage:"doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    status = NSPasteboard.general.setString(text,forType:.string) ? "已复制，可粘贴到 Codex" : "复制失败，请重试"
                }.keyboardShortcut(.defaultAction).disabled(text.isEmpty)
            }
        }.padding(22).frame(minWidth:490,idealWidth:630,minHeight:360,idealHeight:510)
        .onAppear { text = draft.reviewText ?? LibraryItem.citation(draft.items) }
    }
}

struct DeskSelection<Actions:View>: View {
    let items: [LibraryItem]
    let destination: ResearchTopic?
    let remove: (String) -> Void
    let finish: () -> Void
    let cite: () -> Void
    let apply: () -> Void
    @ViewBuilder var actions: () -> Actions
    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            HStack {
                Text(destination.map { "加入「\($0.name)」" } ?? "已选资料").lineLimit(1).font(.system(size:19,weight:.semibold))
                Spacer()
                Text("\(items.count) 条").foregroundStyle(.secondary)
            }
            if items.isEmpty {
                ContentUnavailableView("从左边挑选资料",systemImage:"checklist",
                    description: Text("切换主题或继续搜索时，会保留已选内容。"))
            } else {
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:0) {
                        ForEach(items) { row in
                            VStack(alignment:.leading,spacing:8) {
                                HStack {
                                    Label(row.sourceLabel,systemImage:row.symbol).foregroundStyle(row.tint).lineLimit(1)
                                    Spacer()
                                    Button { remove(row.id) } label:{Image(systemName:"xmark.circle").frame(width:23,height:23)}
                                        .buttonStyle(.plain).help("从已选资料中移除").accessibilityLabel("从已选资料中移除")
                                }.font(.system(size:12))
                                Text(row.title).font(.system(size:15,weight:.medium)).lineLimit(2)
                                if !row.excerpt.isEmpty { Text(row.excerpt).lineLimit(3).lineSpacing(3).foregroundStyle(.secondary) }
                                Divider().padding(.vertical,7)
                            }
                        }
                    }
                }
            }
            HStack {
                Button("取消",action:finish).buttonStyle(.plain)
                Spacer()
                if destination == nil {
                    Menu("加入主题",systemImage:"folder.badge.plus",content:actions).fixedSize().disabled(items.isEmpty)
                    Button("带回 Codex",systemImage:"arrow.right",action:cite).buttonStyle(DeskButton(prominent:true)).disabled(items.isEmpty)
                } else {
                    Button("加入主题",systemImage:"folder.badge.plus",action:apply).buttonStyle(DeskButton(prominent:true)).disabled(items.isEmpty)
                }
            }
        }.padding(22)
    }
}

struct DeskReader<Actions:View>: View {
    let item: LibraryItem
    @ObservedObject var topics: ResearchTopics
    @ObservedObject var quotes: HighlightLibrary
    let openImage: (CaptureRecord) -> Void
    let openNote: (String) -> Void
    let openTopic: (String) -> Void
    let cite: () -> Void
    let catalog: [LibraryItem]
    let createTopic: () -> Void
    var back: (() -> Void)? = nil
    @ViewBuilder var actions: () -> Actions
    @State private var copied = false
    @State private var confirm = false
    private var starred: Bool { topics.favorites.contains(item.id) }
    private var tags: [ResearchTopic] { topics.topics.filter { topics.memberships[item.id]?.contains($0.id) == true } }
    private var sourceCopyTitle: String {
        switch item {
        case .picture: return "复制图片"
        case .quote(let row): return row.kind == "discussion" ? "复制提炼" : "复制原文"
        case .note: return "复制笔记"
        }
    }
    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            HStack(spacing:8) {
                if let back {
                    Button("返回",systemImage:"chevron.left",action:back)
                        .buttonStyle(.plain).foregroundStyle(Color.primary).font(.body)
                    Spacer()
                } else {
                    Image(systemName:item.symbol).foregroundStyle(item.tint)
                    Text(item.sourceLabel).lineLimit(1)
                    Text("·")
                }
                Text(item.date.formatted(date:.abbreviated,time:.shortened)).lineLimit(1)
                Spacer(minLength:1)
                Button { topics.toggleFavorite(item.id) } label: {
                    Image(systemName:starred ? "star.fill" : "star")
                        .font(.system(size:16)).foregroundStyle(starred ? DeskStyle.ink : Color.secondary).frame(width:26,height:26)
                }.buttonStyle(.plain).help(starred ? "取消星标" : "添加星标").accessibilityLabel(starred ? "取消星标" : "添加星标")
                Menu {
                    if back != nil {
                        Menu("主题") { actions() }
                        Button("带回 Codex…",action:cite)
                        Divider()
                    }
                    switch item {
                    case .picture(let row):
                        Button("查看大图与备注") { openImage(row) }
                        if row.originalAvailable {
                            Button("在访达显示") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath:row.file)]) }
                        } else {
                            Button("找回原图…") { WebsiteCapture.shared.locate(row.id) }
                        }
                        if let ocr = row.ocrText, !ocr.isEmpty { Button("复制识别文字") { _ = copyText(ocr) } }
                    case .quote(let row):
                        if row.canMatch && row.context == nil { Button("重新匹配对话") { quotes.match(row.id) } }
                        Button("将划线移到废纸篓…",role:.destructive) { confirm = true }
                    case .note(let row):
                        Button("编辑图文笔记") { openNote(row.id) }
                    }
                } label: { Image(systemName:"ellipsis.circle").font(.system(size:16)) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("更多操作")
            }.font(.system(size:12)).foregroundStyle(.secondary)
            Group {
                switch item {
                case .quote(let row): DeskQuoteBody(row:row,library:quotes,simple:back != nil)
                case .picture(let row): imageBody(row)
                case .note(let row):
                    VStack(alignment:.leading,spacing:9) {
                        title
                        MarkdownNotePreview(markdown:row.markdown)
                        Button("编辑笔记",systemImage:"square.and.pencil") { openNote(row.id) }.buttonStyle(.link)
                    }
                }
            }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
            if back == nil {
                HStack(spacing:6) {
                    Menu { actions() } label:{ Label("主题",systemImage:"plus") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .padding(.horizontal,8).frame(height:27).background(DeskStyle.muted,in:RoundedRectangle(cornerRadius:6))
                        .help("加入或移出主题")
                    if topics.topics.isEmpty {
                        Button("用这条资料建主题",action:createTopic)
                            .buttonStyle(.plain).foregroundStyle(DeskStyle.ink)
                        Spacer()
                    } else if tags.isEmpty {
                        SuggestionButton(input:SuggestionInput(item:item,topics:topics.topics,membership:topics.memberships,catalog:catalog)) { topic in
                            HighlightUI.shared.assign([item.id],to:topic)
                        }
                        Spacer(minLength:0)
                    } else {
                      ScrollView(.horizontal,showsIndicators:false) {
                        HStack(spacing:5) {
                            ForEach(tags) { tag in
                                Button { openTopic(tag.id) } label: {
                                    Label(tag.name,systemImage:"folder").lineLimit(1).padding(.horizontal,9).frame(height:27)
                                        .foregroundStyle(DeskStyle.ink).background(DeskStyle.selection,in:RoundedRectangle(cornerRadius:6))
                                }.buttonStyle(.plain).help("打开「\(tag.name)」")
                            }
                        }
                      }.frame(height:29)
                    }
                }.font(.system(size:12))
            }
            Divider()
            HStack(spacing:10) {
                if back != nil {
                    if case .picture(let photo) = item {
                        Button("查看大图与备注") { openImage(photo) }.buttonStyle(.plain).foregroundStyle(DeskStyle.ink)
                    } else {
                        Text(item.kindName).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                Button(copied ? "已复制" : sourceCopyTitle,systemImage:copied ? "checkmark" : "doc.on.doc",action:copyOriginal)
                    .buttonStyle(DeskButton(prominent:back != nil))
                if back == nil {
                    Spacer()
                    Button(action:cite) { HStack {Text("带回 Codex"); Image(systemName:"arrow.right")} }
                        .buttonStyle(DeskButton(prominent:true))
                }
            }
        }.padding(.horizontal,23).padding(.vertical,19)
        .alert("将这条划线和批注移到废纸篓？",isPresented:$confirm) {
            Button("取消",role:.cancel) {}
            Button("移到废纸篓",role:.destructive) { if case .quote(let row) = item { quotes.remove(row.id) } }
        }
    }
    private var title: some View {
        Text(item.title).font(.system(size:21,weight:.semibold)).lineLimit(3).textSelection(.enabled)
    }
    private func imageBody(_ r: CaptureRecord) -> some View {
        GeometryReader { geo in
            ScrollView {
                VStack(alignment:.leading,spacing:14) {
                    let available = r.originalAvailable
                    if back == nil || !available { title }
                    if !available {
                        Label(VaultSync.shared.description(for:r),systemImage:"questionmark.folder")
                            .foregroundStyle(DeskStyle.ink)
                        Text(r.vaultSyncedAt == nil ? "本机没有这张图的同步回执。可以选择原文件，或从备份中查找相同内容。" :
                                "这张图有同步回执。请先检查个人库同步，也可以从本机或备份找回原图。")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    }
                    HStack {
                        if available {
                            Button("标注副本",systemImage:"pencil.tip") { ShotStudio.shared.edit(URL(fileURLWithPath:r.file)) }
                            Button("贴图",systemImage:"pin") { ShotPins.shared.pin(URL(fileURLWithPath:r.file)) }
                        } else {
                            Button("选择原文件…") { WebsiteCapture.shared.locate(r.id) }
                            Button("同步与备份…") { CaptureSettings.shared.showSync() }
                        }
                        Spacer()
                        if let origin = r.shotOrigin {
                            Text(origin.label).font(.caption).lineLimit(1).foregroundStyle(.secondary).help(origin.label)
                        }
                    }
                    if available {
                        Button { openImage(r) } label: {
                            DeskImage(path:r.file,pixels:1500,digest:r.id)
                                .frame(maxWidth:.infinity).frame(height:max(120,back == nil ? geo.size.height * 0.56 : geo.size.height - (r.note.isEmpty ? 48 : 84)))
                                .background(DeskStyle.muted,in:RoundedRectangle(cornerRadius:10))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).help("查看大图与备注").accessibilityLabel("查看大图与备注")
                    }
                    if back == nil && available {
                        HStack {
                            Button("查看大图与备注",systemImage:"arrow.up.left.and.arrow.down.right") { openImage(r) }.buttonStyle(.link)
                            Spacer()
                            Text(VaultSync.shared.description(for:r)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if !r.note.isEmpty { Text(r.note).font(.system(size:15)).lineSpacing(4).textSelection(.enabled) }
                    if !r.tags.isEmpty { Text(r.tags).foregroundStyle(.secondary).textSelection(.enabled) }
                    if let text = r.ocrText, !text.isEmpty {
                        if back != nil {
                            DisclosureGroup("图片识别文字") { Text(text).textSelection(.enabled).lineSpacing(5) }
                        } else {
                            Label("图片识别文字",systemImage:"text.viewfinder").font(.callout).foregroundStyle(.secondary)
                            Text(text).textSelection(.enabled).lineSpacing(5)
                        }
                    }
                }.frame(maxWidth:.infinity,alignment:.leading)
            }
        }
    }
    private func copyText(_ value:String) -> Bool {
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(value,forType:.string)
    }
    private func copyOriginal() {
        switch item {
        case .quote(let row): copied = copyText(row.text)
        case .note(let row): copied = copyText(row.markdown)
        case .picture(let row):
            if let image = try? ShotRaster.image(row.verifiedImage()),
               let data = try? ShotRaster.png(image) { copied = ShotClipboard.put(data) }
        }
        if !copied { HighlightUI.shared.notice("没有复制成功，请检查本机原件") }
        DispatchQueue.main.asyncAfter(deadline:.now()+1.6) { copied = false }
    }
}

private struct SuggestionButton: View {
    let input: SuggestionInput
    let add: (ResearchTopic) -> Void
    @State private var match: TopicSuggestion?
    @State private var dismissed = false

    var body: some View {
        HStack(spacing:6) {
            if let match, !dismissed, input.topics.contains(match.topic) {
                let reason = match.terms.prefix(3).joined(separator:"、")
                Button { add(match.topic) } label:{
                    Label("建议加入「\(match.topic.name)」",systemImage:"folder.badge.plus")
                        .lineLimit(1).truncationMode(.middle).padding(.horizontal,8).frame(height:27)
                        .foregroundStyle(DeskStyle.ink).background(DeskStyle.selection,in:RoundedRectangle(cornerRadius:6))
                }.buttonStyle(.plain).help("共同关键词 · " + reason)
                Button { dismissed = true } label:{ Image(systemName:"xmark").frame(width:22,height:24) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("忽略这次建议")
                    .help("忽略这次建议")
            }
        }.frame(height:29)
        .task(id:input) {
            match = nil
            guard !dismissed else { return }
            do { try await Task.sleep(for:.milliseconds(180)) } catch { return }
            let result = await input.best()
            if !Task.isCancelled { match = result }
        }
    }
}

private struct DeskQuoteBody: View {
    let row: Highlight
    @ObservedObject var library: HighlightLibrary
    var simple = false
    @State private var expanded = false
    @State private var full = false
    @State private var pending: String?
    private func marked(_ value:String) -> AttributedString {
        var body = AttributedString(value)
        if let range = body.range(of:row.text) { body[range].backgroundColor = Color.yellow.opacity(0.33) }
        return body
    }
    private func write(_ value:String) {
        if library.annotate(row.id,note:value) { pending = nil } else { pending = value }
    }
    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:17) {
                if !simple { Text(row.heading).font(.system(size:21,weight:.semibold)).lineSpacing(4).textSelection(.enabled) }
                if !simple, let question = row.context?.question, !question.isEmpty {
                    VStack(alignment:.leading,spacing:6) {
                        Label("当时的问题",systemImage:"bubble.left").font(.system(size:12)).foregroundStyle(.secondary)
                        Text(question).font(.system(size:15)).lineSpacing(5).textSelection(.enabled)
                    }
                }
                VStack(alignment:.leading,spacing:8) {
                    if !simple, let summary = row.digest, summary != row.text {
                        Text("本机摘句").font(.caption).foregroundStyle(.secondary)
                        Text(summary).font(.system(size:16)).lineSpacing(6).textSelection(.enabled)
                        Button(full ? "收起选段" : "查看完整选段") { full.toggle() }.buttonStyle(.link)
                    }
                    if simple || row.digest == nil || row.digest == row.text || full {
                        Text(row.text).font(.system(size:16)).lineSpacing(7).textSelection(.enabled)
                            .padding(.horizontal,13).padding(.vertical,12)
                            .frame(maxWidth:.infinity,alignment:.leading)
                            .background(Color.yellow.opacity(0.135),in:RoundedRectangle(cornerRadius:9))
                    }
                    if let context = row.context {
                        DisclosureGroup("查看对话上下文",isExpanded:$expanded) {
                            if expanded {
                                if simple, let question = context.question, !question.isEmpty {
                                    Text(question).foregroundStyle(.secondary).textSelection(.enabled)
                                }
                                Text(marked(context.message)).lineSpacing(5).textSelection(.enabled)
                                    .padding(.vertical,8).frame(maxWidth:.infinity,alignment:.leading)
                            }
                        }.tint(DeskStyle.ink)
                    } else if !simple && row.canMatch {
                        HStack {
                            if library.matching.contains(row.id) { Text("正在匹配本机对话…") }
                            else {
                                Text(row.status)
                                Button("重试") { library.match(row.id) }.buttonStyle(.link)
                            }
                        }.font(.caption).foregroundStyle(.secondary)
                    }
                }
                VStack(alignment:.leading,spacing:9) {
                    Label("我的批注",systemImage:"pencil.line").font(.system(size:12)).foregroundStyle(.secondary)
                    TextField("为什么想留下它？",text: Binding(get:{pending ?? row.note},set:write),axis:.vertical)
                        .font(.system(size:14)).textFieldStyle(.plain).lineLimit(2...8)
                    if let pending {
                        Button("保存失败，点击重试") { write(pending) }.buttonStyle(.link).foregroundStyle(.orange)
                    }
                }.padding(13).background(DeskStyle.muted,in:RoundedRectangle(cornerRadius:10))
            }.frame(maxWidth:.infinity,alignment:.leading)
        }
    }
}
