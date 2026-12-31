import SwiftUI
import AppKit

extension Notification.Name {
    static let simpleLibraryOpen = Notification.Name("ZhuaZhuaSimpleLibraryOpen")
}

// Apply the preview limit only after sorting and searching the entire library.
struct SimplePage {
    let rows: [LibraryItem]
    let gallery: Bool
    let hasMore: Bool
    let total:Int
    init(_ results: [LibraryItem], query: String, expanded: Bool) {
        let browsing = query.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
        total = results.count
        hasMore = browsing && !expanded && results.count > 4
        rows = hasMore ? Array(results.prefix(4)) : results
        gallery = browsing && !rows.isEmpty && rows.allSatisfy { $0.contentKind == .images }
    }

    static func restored(_ saved: String, topics: [ResearchTopic]) -> String {
        topics.contains { $0.id == saved } ? saved : "all"
    }

    static func annotation(_ item:LibraryItem,query:String) -> String? {
        guard query.isEmpty, case .quote(let row) = item else { return nil }
        let text = row.note.trimmingCharacters(in:.whitespacesAndNewlines)
        return text.isEmpty ? nil : String(text.prefix(100))
    }

    static func preview(_ item: LibraryItem, query: String) -> String {
        if !query.isEmpty {
            let match = item.snippet(query)
            if !match.isEmpty { return match }
        }
        switch item {
        case .quote(let q): return String(q.text.prefix(180))
        case .picture(let p): return p.note.isEmpty ? "图片" : p.note
        case .note: return item.title
        }
    }
}

struct SimpleLibrary: View {
    @ObservedObject private var pictures = WebsiteCapture.shared
    @ObservedObject private var quotes = HighlightLibrary.shared
    @ObservedObject private var notes = Notes.shared
    @ObservedObject private var topics = ResearchTopics.shared
    @State private var direct = QuoteSelection.trusted
    @AppStorage(HighlightUI.bubbleKey) private var bubble = true
    @State private var section = "all"
    @State private var query = ""
    @State private var searchScope = "all"
    @State private var browsingAnchor:String?
    @State private var matchAnchor:String?
    @State private var expanded = false
    @State private var opened: String?
    @State private var picture: CaptureRecord?
    @State private var packet: CitationDraft?
    @State private var task: TopicTask?
    @FocusState private var searching: Bool

    private var title: String {
        if section == "quotes" { return "我的划线" }
        if section == "images" { return "全部图片" }
        if section == "notes" { return "图文笔记" }
        if section == "starred" { return "已星标" }
        if section == "all", expanded { return "全部收藏" }
        return topics.topics.first(where:{ $0.id == section })?.name ?? "最近收藏"
    }
    private var term: String { query.trimmingCharacters(in:.whitespacesAndNewlines) }
    private func reset(_ target: String) {
        section = target
        searchScope = "all"
        browsingAnchor = nil
        matchAnchor = nil
        opened = nil
        expanded = false
        searching = false
        query = ""
    }
    private func restore() {
        reset(SimplePage.restored(topics.lastScope,topics:topics.topics))
    }
    private func switchTo(_ target: String) {
        reset(target)
        if target == "images" || target == "notes" { expanded = true }
        if !["quotes","starred","images","notes"].contains(target) && topics.lastScope != target {
            topics.remember(scope:target,selection:nil)
        }
    }
    private func goBack() {
        if let opened, section == "quotes", term.isEmpty,
           !quotes.items.prefix(4).contains(where:{ LibraryItem.quote($0).id == opened }) {
            expanded = true
        }
        opened = nil
    }

    private func read(_ item: LibraryItem) {
        searching = false
        opened = item.id
    }

    var body: some View {
        let items = quotes.items.map(LibraryItem.quote) + pictures.records.map(LibraryItem.picture) + notes.records.map(LibraryItem.note)
        let state = HomeResults(items:items,topics:topics.topics,membership:topics.memberships,
                                favorites:topics.favorites,section:section,search:term,searchScope:searchScope)
        let item = opened.flatMap { key in state.catalog.first { $0.id == key } }
        ZStack {
            VStack(spacing:0) {
                header(first:state.rows.first,count:state.rows.count)
                HomeSections(results:state) { target in
                    if term.isEmpty { switchTo(target); expanded = true }
                    else { matchAnchor = nil; searchScope = target }
                }
                browse(SimplePage(state.rows,query:term,expanded:expanded),results:state)
                    .id(term.isEmpty ? "browse|" + section : "search|" + searchScope + "|" + term)
                footer
            }.opacity(item == nil ? 1 : 0).disabled(item != nil).allowsHitTesting(item == nil).accessibilityHidden(item != nil)
            if let item {
                reader(item,catalog:state.catalog).id(item.id)
            }
        }
        .background(DeskStyle.paper)
        .onAppear { restore() }
        .onChange(of:term) { previous,current in
            if previous.isEmpty || current.isEmpty { searchScope = "all" }
            matchAnchor = nil
        }
        .onChange(of:topics.topics.map(\.id)) { _,ids in
            if !HomeResults.sections.contains(section) && !ids.contains(section) {
                section = "all"
                browsingAnchor = nil
                expanded = false
            }
        }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in
            direct = QuoteSelection.trusted
        }
        .onReceive(NotificationCenter.default.publisher(for:.simpleLibraryOpen)) { event in
            direct = QuoteSelection.trusted
            if let id = event.userInfo?["quoteID"] as? String, !id.isEmpty {
                reset("quotes")
                if let row = quotes.record(id) { read(.quote(row)) }
                else { HighlightUI.shared.notice("这条划线已不在收藏里") }
            } else if event.userInfo?["highlights"] as? Bool == true { reset("quotes") }
            else { restore() }
        }
        .onChange(of:state.catalog.map(\.id)) { _, ids in
            if let opened, !ids.contains(opened) { self.opened = nil }
        }
        .onExitCommand {
            if opened != nil { goBack() }
            else if !query.isEmpty { query = "" }
            else if expanded { expanded = false }
            else { ResearchWindow.shared.hide() }
        }
        .sheet(item:$picture) { row in
            CaptureDetail(recordID:row.id,ids:state.rows.compactMap {
                if case .picture(let r) = $0 { return r.id }; return nil
            }) { picture = nil }
        }
        .sheet(item:$packet) { draft in CitationSheet(draft:draft) }
        .sheet(item:$task) { task in
            TopicEditor(task:task,saved:switchTo,topics:topics,catalog:state.catalog)
        }
    }

    private func header(first:LibraryItem?,count:Int) -> some View {
        HStack(spacing:10) {
            Menu {
                Button("最近收藏") { switchTo("all") }
                Button("全部图片",systemImage:"photo.on.rectangle") { switchTo("images") }
                Button("图文笔记",systemImage:"note.text") { switchTo("notes") }
                Button("我的划线") { switchTo("quotes") }
                Button("已星标") { switchTo("starred") }
                if !topics.topics.isEmpty {
                    Divider()
                    ForEach(topics.topics) { topic in Button(topic.name) { switchTo(topic.id) } }
                }
            } label: {
                Text(term.isEmpty ? title : "搜索结果").font(.system(size:20,weight:.semibold)).lineLimit(1)
                    .foregroundStyle(.primary)
            }.menuStyle(.borderlessButton).menuIndicator(.visible).fixedSize(horizontal:false,vertical:true)
                .accessibilityLabel(title)
            Text(String(count)).font(.system(size:12,weight:.medium)).monospacedDigit().foregroundStyle(.secondary)
                .padding(.horizontal,7).padding(.vertical,3).background(DeskStyle.muted,in:Capsule())
                .fixedSize().accessibilityLabel("共 \(count) 条")
            Spacer(minLength:0)
            HStack(spacing:7) {
                Button { searching = true } label: { Image(systemName:"magnifyingglass") }
                    .buttonStyle(.plain).keyboardShortcut("f").accessibilityLabel("搜索")
                TextField("搜索全部收藏",text:$query).textFieldStyle(.plain).focused($searching)
                    .onSubmit { if let first { read(first) } }
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName:"xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("清空搜索")
                }
            }.padding(.horizontal,10).frame(minWidth:105,idealWidth:175,maxWidth:185).frame(height:32)
                .background(DeskStyle.muted,in:RoundedRectangle(cornerRadius:9))
                .overlay(RoundedRectangle(cornerRadius:9).stroke(searching ? DeskStyle.ink : .clear))
            ShotMenuButton(compact:true)
            Menu {
                Button("新建笔记…",systemImage:"square.and.pencil") { notes.create() }
                Button("整理资料…") { ResearchWindow.shared.organize() }
                Button("新建主题…") { task = TopicTask() }
                Button("图片墙…") { CaptureWaterfall.shared.show() }
                Divider()
                Button("划词设置…") { CaptureSettings.shared.show(); pictures.page = 3 }
                Button("同步与存储…",systemImage:"icloud") { CaptureSettings.shared.showSync() }
                Button("设置…") { CaptureSettings.shared.show() }
            } label: {
                Image(systemName:"ellipsis.circle").font(.system(size:18)).frame(width:26,height:30)
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("更多")
        }.padding(.horizontal,23).padding(.top,13).padding(.bottom,9)
    }

    private func empty(_ results:HomeResults) -> some View {
        let hasMatches = results.counts["all",default:0] > 0
        let unreadable = !pictures.syncReadable || !notes.syncReadable || !topics.syncReadable
        let clue = !term.isEmpty ? (hasMatches ? "这个分类没有匹配项" : "没有找到相关收藏")
            : (unreadable ? "部分资料暂时无法读取" : results.emptyTitle)
        return VStack(spacing:12) {
            Text(clue).font(.system(size:15,weight:.medium))
            if !term.isEmpty {
                if hasMatches {
                    Button("显示全部 \(results.counts["all",default:0]) 条结果") { searchScope = "all" }.buttonStyle(DeskButton())
                } else { Button("清除搜索") { query = "" }.buttonStyle(DeskButton()) }
            } else {
                HStack(spacing:8) {
                    if section != "all", hasMatches {
                        Button("查看全部收藏") { switchTo("all"); expanded = true }.buttonStyle(DeskButton())
                    }
                    if section == "notes", notes.syncReadable {
                        Button("新建笔记") { notes.create() }.buttonStyle(DeskButton())
                    }
                    if section == "notes", notes.records.contains(where:{ $0.deletedAt != nil }) {
                        Button("查看回收站") { notes.showingTrash = true; notes.search = ""; notes.show() }
                            .buttonStyle(DeskButton())
                    }
                    if !hasMatches || section == "images" || unreadable {
                        Button("检查同步与备份") { CaptureSettings.shared.showSync() }.buttonStyle(DeskButton())
                    }
                }
            }
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
    }

    private func browse(_ page: SimplePage,results:HomeResults) -> some View {
        GeometryReader { geo in
            let available = geo.size.height - (page.hasMore || expanded && term.isEmpty && page.total > 4 ? 32 : 0)
            VStack(spacing:0) {
                if page.rows.isEmpty {
                    empty(results)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVGrid(columns:Array(repeating:GridItem(.flexible(),spacing:12),count:page.gallery ? 2 : 1),
                                      spacing:page.gallery ? 12 : 4) {
                                ForEach(page.rows) { row in
                                    Button { read(row) } label: {
                                        SimpleRow(item:row,query:term,gallery:page.gallery,
                                                  height:page.gallery ? max(88,min(240,(available-14)/2)) : max(48,min(88,(available-14)/4)))
                                    }.buttonStyle(.plain)
                                        .contextMenu {
                                            if case .picture(let photo) = row {
                                                LibraryPictureMenu(record:photo)
                                            }
                                        }
                                }
                            }.scrollTargetLayout().padding(.horizontal,22)
                        }
                        .scrollPosition(id:term.isEmpty ? $browsingAnchor : $matchAnchor,anchor:.top)
                        .onChange(of:opened) { previous,current in
                            guard current == nil, let previous, expanded || !term.isEmpty else { return }
                            DispatchQueue.main.async { proxy.scrollTo(previous,anchor:.center) }
                        }
                    }
                    if term.isEmpty && page.total > 4 && (page.hasMore || expanded) {
                        Button(expanded ? "只看最近 4 条" : "查看全部 \(page.total) 条") { browsingAnchor = nil; expanded.toggle() }
                            .buttonStyle(.plain).foregroundStyle(DeskStyle.ink).frame(height:32)
                    }
                }
            }.frame(width:geo.size.width,height:geo.size.height)
        }
    }

    private var footer: some View {
        VStack(spacing:0) {
            Divider()
            HStack(spacing:12) {
                HomeSyncButton(pictures:pictures,notes:notes,vault:.shared,topicsReadable:topics.syncReadable)
                Spacer(minLength:0)
                if !direct || !bubble {
                    Button("开启划线…") {
                        bubble = true
                        QuoteSelection.shared.configureBubble(true)
                        direct = QuoteSelection.trusted
                        if !direct { QuoteSelection.shared.requestPermission() }
                    }.buttonStyle(.plain).foregroundStyle(DeskStyle.ink)
                        .help("在系统设置的辅助功能里允许爪爪读取选中文字")
                } else {
                    Button("新建笔记") { notes.create() }.buttonStyle(.plain)
                }
                Button("收藏复制的文字") {
                    let before = quotes.items.first?.id
                    QuoteSelection.shared.captureClipboard(annotate:false)
                    if quotes.items.first?.id != before { reset("all") }
                }.buttonStyle(DeskButton(prominent:true))

            }.padding(.horizontal,23).padding(.vertical,10)
        }
    }

    private func reader(_ row: LibraryItem,catalog: [LibraryItem]) -> some View {
        DeskReader(item:row,topics:topics,quotes:quotes,openImage:{ picture = $0 },openNote:{ id in
            notes.search = ""; notes.showingTrash = false; notes.show()
            DispatchQueue.main.async { notes.selected = id }
        },openTopic:switchTo,cite:{ packet = CitationDraft(items:[row]) },catalog:catalog,
                   createTopic:{ task = TopicTask(keys:[row.id]) },back:goBack) {
            ForEach(topics.topics) { topic in
                let included = topics.memberships[row.id]?.contains(topic.id) == true
                Button(included ? "移出「\(topic.name)」" : "加入「\(topic.name)」") {
                    if !topics.set([row.id],in:topic.id,included:!included) { HighlightUI.shared.notice("未能更新主题") }
                }
            }
            Button("新建主题…") { task = TopicTask(keys:[row.id]) }
        }
    }
}

private struct SimpleRow: View {
    let item: LibraryItem
    let query: String
    let gallery: Bool
    let height: CGFloat
    @State private var hovered = false

    private func galleryCard(_ photo:CaptureRecord,shape:RoundedRectangle,date:String) -> some View {
        let label = photo.originalAvailable ? "图片" : "原图不可用，查看记录与找回方式"
        let dateLabel = item.title + " · " + date
        return DeskImage(path:photo.file,pixels:640,digest:photo.id,missingTitle:item.title)
            .frame(maxWidth:.infinity).frame(height:height)
            .background(DeskStyle.muted).clipShape(shape)
            .overlay(shape.strokeBorder(hovered ? DeskStyle.ink : Color.primary.opacity(0.07)))
            .help(dateLabel).accessibilityLabel(label + "，" + dateLabel)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius:10,style:.continuous)
        let date = item.date.formatted(date:.abbreviated,time:.shortened)
        Group {
            if gallery, case .picture(let photo) = item {
                galleryCard(photo,shape:shape,date:date)
            } else {
                HStack(spacing:15) {
                    if case .picture(let photo) = item {
                        DeskImage(path:photo.file,pixels:132,digest:photo.id).frame(width:44,height:44)
                            .background(DeskStyle.muted).clipShape(RoundedRectangle(cornerRadius:6))
                    } else {
                        Image(systemName:item.symbol).font(.system(size:17)).foregroundStyle(item.tint)
                            .frame(width:44,height:44).background(item.tint.opacity(0.08),in:RoundedRectangle(cornerRadius:9))
                    }
                    VStack(alignment:.leading,spacing:4) {
                        let note = SimplePage.annotation(item,query:query)
                        Text(SimplePage.preview(item,query:query)).lineLimit(note == nil ? 2 : 1).lineSpacing(3)
                            .font(.system(size:15)).multilineTextAlignment(.leading)
                        if let note {
                            Label(note,systemImage:"pencil").font(.system(size:12)).lineLimit(1).foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth:.infinity,alignment:.leading)
                    Text(Calendar.current.isDateInToday(item.date) ? item.date.formatted(date:.omitted,time:.shortened)
                         : item.date.formatted(.dateTime.month(.defaultDigits).day()))
                        .font(.system(size:12)).foregroundStyle(.secondary).fixedSize()
                }.padding(.horizontal,9).frame(height:height)
                    .background(hovered ? DeskStyle.muted : .clear,in:shape)
            }
        }.contentShape(Rectangle()).onHover { hovered = $0 }
    }
}

struct LibraryPictureMenu:View {
    let record:CaptureRecord
    @ObservedObject private var vault = VaultSync.shared
    var body:some View {
        let url = URL(fileURLWithPath:record.file)
        let state = vault.syncState(for:record)
        if state == .missing {
            Button("找回原图…") { WebsiteCapture.shared.locate(record.id) }
        } else {
            Button("标注副本…",systemImage:"pencil.tip") { ShotStudio.shared.edit(url) }
            Button("贴到桌面",systemImage:"pin") { ShotPins.shared.pin(url) }
            Button("复制图片",systemImage:"doc.on.doc") {
                if let image = try? ShotRaster.image(record.verifiedImage()),let data = try? ShotRaster.png(image) {
                    ShotClipboard.put(data)
                }
            }
            Button("在访达中显示",systemImage:"folder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            Divider()
            Button(vault.description(for:record)) { CaptureSettings.shared.show(collection:true,recordID:record.id) }
            if state == .retry || state == .local {
                Button("同步到知行档案",systemImage:"icloud.and.arrow.up") {
                    if vault.connected { vault.enqueue([record.id],model:WebsiteCapture.shared) }
                    else { CaptureSettings.shared.login() }
                }
            }
        }
    }
}
