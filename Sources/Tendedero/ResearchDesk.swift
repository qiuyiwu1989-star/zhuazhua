import AppKit
import SwiftUI

// Keep drags inside the library. No pasteboard access or export of the selection.
struct LibraryDrag {
    static let space = "ResearchDesk"
    let location: CGPoint
    let keys: [String]

    init(at location: CGPoint, row: String, selection: [String]) {
        self.location = location
        keys = selection.contains(row) ? selection : [row]
    }

    func target(in frames: [String:CGRect]) -> String? {
        guard frames["viewport"]?.contains(location) == true else { return nil }
        return frames.first { id, rect in id != "viewport" && rect.contains(location) }?.key
    }
}

private struct TopicFrames: PreferenceKey {
    static let defaultValue: [String:CGRect] = [:]
    static func reduce(value: inout [String:CGRect], nextValue: () -> [String:CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

private extension View {
    func markDropFrame(_ id: String) -> some View {
        background(GeometryReader { proxy in
            Color.clear.preference(key: TopicFrames.self, value: [id:proxy.frame(in:.named(LibraryDrag.space))])
        })
    }
}

// A single snapshot of the three stores keeps counts, row order and selection consistent.
// Querying all collections never changes a saved topic or the user's multi-selection.
struct DeskResults {
    let catalog: [LibraryItem]
    let visible: [LibraryItem]
    let counts: [String:Int]
    let active: LibraryItem?
    let picked: [LibraryItem]

    init(items: [LibraryItem], topics: [ResearchTopic], membership: [String:Set<String>],
         favorites: Set<String>, scope: String, filter: CaptureScope, search: String,
         selection: String?, pickedIDs: [String]) {
        let all = items.filter { if case .note(let value) = $0 { return value.deletedAt == nil }; return true }
        catalog = all
        var totals = ["all": all.count, "starred": 0, "inbox": 0]
        for item in all {
            if favorites.contains(item.id) { totals["starred", default: 0] += 1 }
            if let tags = membership[item.id], !tags.isEmpty {
                for tag in tags { totals[tag, default: 0] += 1 }
            } else { totals["inbox", default: 0] += 1 }
        }
        counts = totals
        let words = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let names = Dictionary(uniqueKeysWithValues: topics.map { ($0.id, $0.name) })
        let labels: [String:[String]] = words.isEmpty ? [:] : membership.mapValues { group in group.compactMap { names[$0] } }
        let subset = all.filter { row in
            (filter == .all || filter == row.contentKind) &&
            (!words.isEmpty || row.belongs(scope, starred: favorites, topics: membership))
        }
        let results = LibraryItem.results(subset, query: words, topics: labels)
        visible = results
        active = results.first(where: { $0.id == selection }) ?? results.first
        if pickedIDs.isEmpty { picked = [] }
        else {
            let map = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first,_ in first })
            picked = pickedIDs.compactMap { map[$0] }
        }
    }
}

struct TopicTask: Identifiable {
    let id = UUID()
    var topic: ResearchTopic?
    var keys: [String] = []
    var seed = ""
}

struct TopicEditor: View {
    let task: TopicTask
    let saved: (String) -> Void
    @ObservedObject var topics: ResearchTopics
    let catalog: [LibraryItem]
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @FocusState private var focused: Bool
    @State private var warning = ""
    @State private var matches: [LibraryItem] = []
    @State private var requested = Set<String>()
    private var suggest: Bool { task.topic == nil && task.keys.isEmpty && !catalog.isEmpty }
    private var term: String { name.trimmingCharacters(in:.whitespacesAndNewlines) }
    private var keys: [String] { suggest ? catalog.map(\.id).filter(requested.contains) : task.keys }
    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            Label(task.topic == nil ? "新建研究主题" : "重命名主题", systemImage: "folder")
                .font(.system(size:18,weight:.semibold))
            TextField("例如，个人记忆",text:$name).focused($focused).textFieldStyle(.roundedBorder)
                .accessibilityLabel("主题名称").onSubmit(commit)
            if suggest { matchingMaterial }
            if !warning.isEmpty { Text(warning).foregroundStyle(.red).font(.callout) }
            if !task.keys.isEmpty { Text("同时加入选中的 \(task.keys.count) 条资料").foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(task.topic != nil ? "保存" : keys.isEmpty ? "创建" : "创建并加入 \(keys.count) 条",action:commit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            }
        }.padding(24).frame(width:suggest ? 480 : 390)
        .onAppear { name = task.topic?.name ?? task.seed; focused = true }
    }
    private var matchingMaterial: some View {
        let visible = Set(matches.map(\.id))
        let pinned = catalog.filter { requested.contains($0.id) && !visible.contains($0.id) }
        let rows = pinned + matches
        return VStack(alignment:.leading,spacing:9) {
            HStack {
                Text("一起加入已有资料").fontWeight(.medium)
                Spacer()
                if !matches.isEmpty && matches.contains(where:{ !requested.contains($0.id) }) {
                    Button("全选匹配的 \(matches.count) 条") { requested.formUnion(matches.map(\.id)) }.buttonStyle(.link)
                }
                if !requested.isEmpty { Button("清空选择") { requested.removeAll() }.buttonStyle(.link) }
            }
            Divider()
            if rows.isEmpty {
                Text(term.isEmpty ? "输入主题名，就能在这里勾选匹配的划线、图片和笔记。" :
                     "没搜到同名资料。可以先创建主题，再从资料库挑选。")
                    .foregroundStyle(.secondary).lineSpacing(4).frame(maxWidth:.infinity,maxHeight:.infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:9) {
                        ForEach(rows) { row in
                            Toggle(isOn:Binding(get:{ requested.contains(row.id) },set:{ enabled in
                                if enabled { requested.insert(row.id) } else { requested.remove(row.id) }
                            })) {
                                VStack(alignment:.leading,spacing:4) {
                                    Label(row.title,systemImage:row.symbol).lineLimit(1)
                                    Text(row.snippet(term)).font(.callout).lineLimit(1).foregroundStyle(.secondary)
                                }.frame(maxWidth:.infinity,alignment:.leading)
                            }.toggleStyle(.checkbox)
                        }
                    }.padding(.horizontal,3).padding(.vertical,3)
                }
            }
        }.frame(height:205,alignment:.top)
        .task(id:term) {
            matches = []
            let query = term, snapshot = catalog
            guard !query.isEmpty else { return }
            do { try await Task.sleep(for:.milliseconds(135)) } catch { return }
            let found = await Task.detached(priority:.userInitiated) {
                LibraryItem.results(snapshot,query:query)
            }.value
            if !Task.isCancelled { matches = found }
        }
    }
    private func commit() {
        guard name.count <= 50 else { warning = "主题名称最多 50 个字"; return }
        if let row = task.topic {
            guard topics.rename(row.id, to: name) else { warning = topics.error; return }
            dismiss()
        } else {
            guard let id = topics.create(name,including:keys) else { warning = topics.error; return }
            saved(id)
            dismiss()
        }
    }
}

struct ResearchDesk: View {
    @ObservedObject var pictures = WebsiteCapture.shared
    @ObservedObject var quotes = HighlightLibrary.shared
    @ObservedObject var notes = Notes.shared
    @ObservedObject var topics = ResearchTopics.shared
    @GestureState private var drag: LibraryDrag?
    @State private var frames: [String:CGRect] = [:]
    @State private var section = "all"
    @State private var filter: CaptureScope = .all
    @State private var selected: String?
    @State private var wantsOverview = true
    @State private var search = ""
    @State private var query = ""
    @State private var multiple = false
    @State private var picked: [String] = []
    @State private var collecting: ResearchTopic?
    @State private var topicTask: TopicTask?
    @State private var pendingRemoval: ResearchTopic?
    @State private var picture: CaptureRecord?
    @State private var packet: CitationDraft?
    @State private var hydrated = false
    @FocusState private var searching: Bool
    private var named: ResearchTopic? { topics.topics.first { $0.id == section } }
    private var overviewVisible: Bool {
        wantsOverview && named != nil && query.isEmpty && filter == .all && !multiple
    }
    private var results: DeskResults {
        let items = quotes.items.map(LibraryItem.quote) + pictures.records.map(LibraryItem.picture) + notes.records.map(LibraryItem.note)
        return DeskResults(items:items, topics:topics.topics, membership:topics.memberships, favorites:topics.favorites,
                           scope:section, filter:filter, search:query, selection:selected, pickedIDs:picked)
    }
    private var label: String {
        if !query.isEmpty { return "搜索结果" }
        if let named { return named.name }
        return section == "inbox" ? "待整理" : section == "starred" ? "已星标" : "全部资料"
    }
    var body: some View {
        let state = results
        GeometryReader { area in
            let rail = min(216, max(155, area.size.width * 0.175))
            let middle = min(380, max(240, area.size.width * 0.303))
            VStack(spacing:0) {
                header(rail:rail, state:state)
                Divider()
                HStack(spacing:0) {
                    sidebar(state).frame(width:rail)
                    Divider()
                    list(state).frame(width:middle)
                    Divider()
                    reader(state).frame(maxWidth:.infinity,maxHeight:.infinity)
                }.frame(maxHeight:.infinity)
                if !topics.error.isEmpty || !quotes.error.isEmpty {
                    HStack {
                        Image(systemName:"exclamationmark.triangle")
                        Text(!topics.error.isEmpty ? topics.error : quotes.error)
                        Spacer()
                        Button("知道了") { topics.error = ""; quotes.error = "" }
                    }.padding(8).background(Color.orange.opacity(0.12))
                }
            }
        }
        .coordinateSpace(name: LibraryDrag.space)
        .onPreferenceChange(TopicFrames.self) { frames = $0 }
        .overlay(alignment:.topLeading) {
            if let drag {
                let hovering = drag.target(in: frames) != nil
                Label("\(drag.keys.count) 条资料", systemImage:hovering ? "plus.circle.fill" : "doc.on.doc")
                    .font(.callout.weight(.semibold)).padding(.vertical,6).padding(.horizontal,10)
                    .background(.regularMaterial, in:Capsule()).shadow(radius:4,y:1)
                    .offset(x:drag.location.x+12,y:drag.location.y+10)
                    .allowsHitTesting(false)
            }
        }
        .background(DeskStyle.paper)
        .onAppear {
            if !hydrated { section = topics.lastScope; selected = topics.lastSelection; hydrated = true }
        }
        .task(id:search) {
            let term = search.trimmingCharacters(in:.whitespacesAndNewlines)
            if !term.isEmpty { try? await Task.sleep(for:.milliseconds(115)) }
            if !Task.isCancelled { query = term }
        }
        .onReceive(NotificationCenter.default.publisher(for:.researchSearchFocus)) { event in
            if event.userInfo?["highlights"] as? Bool == true {
                endPicking()
                section = "all"; filter = .highlights; selected = nil; search = ""; query = ""
            } else if !multiple {
                filter = .all
                if query.isEmpty { section = topics.lastScope; selected = topics.lastSelection; wantsOverview = true }
            }
            searching = true
        }
        .sheet(item:$topicTask) { task in
            TopicEditor(task:task, saved:{ id in
                endPicking()
                navigate(id)
            }, topics:topics,catalog:state.catalog)
        }
        .sheet(item:$packet) { draft in CitationSheet(draft:draft) }
        .sheet(item:$picture) { row in
            CaptureDetail(recordID:row.id, ids:state.visible.compactMap { if case .picture(let r) = $0 { return r.id }; return nil }) { picture = nil }
        }
        .alert("移除「\(pendingRemoval?.name ?? "")」？", isPresented:Binding(get:{pendingRemoval != nil},set:{if !$0 { pendingRemoval = nil }}),presenting:pendingRemoval) { topic in
            Button("移除主题", role:.destructive) {
                if topics.delete(topic.id) {
                    if collecting?.id == topic.id { endPicking() }
                    if section == topic.id { navigate("all") }
                }
            }
            Button("取消", role:.cancel) {}
        } message: { topic in
            Text(topic.progress == nil && topic.prior.isEmpty ? "只移除主题，所有原图、笔记、划线和其他主题都保留。" :
                    "此主题的进展和观点历史也会移除。原图、笔记、划线和其他主题都保留。")
        }
        .onExitCommand { escape() }
    }

    private func header(rail: CGFloat,state:DeskResults) -> some View {
        HStack(spacing:0) {
            HStack(spacing:10) {
                Button("返回收藏",systemImage:"chevron.left") { ResearchWindow.shared.show() }
                    .buttonStyle(.plain).font(.system(size:14,weight:.medium))
                Spacer()
            }.padding(.leading,19).frame(width:rail)
            HStack(spacing:8) {
                Image(systemName:"magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索全部资料、批注和图片文字",text:$search)
                    .textFieldStyle(.plain).focused($searching)
                    .onSubmit { if let first = state.visible.first { choose(first.id) } }
                    .onKeyPress(.downArrow) { move(in:state,step:1); return .handled }
                    .onKeyPress(.upArrow) { move(in:state,step:-1); return .handled }
                if !search.isEmpty {
                    Button { search = "";query = "" } label:{Image(systemName:"xmark.circle.fill")}.buttonStyle(.plain).help("清空搜索")
                }
                Button("⌘F") { searching = true }.keyboardShortcut("f").buttonStyle(.plain).foregroundStyle(.secondary).help("搜索资料")
            }.padding(.horizontal,11).frame(height:33).frame(minWidth:180,maxWidth:448)
            .background(DeskStyle.muted,in:RoundedRectangle(cornerRadius:9))
            .overlay(RoundedRectangle(cornerRadius:9).stroke(searching ? DeskStyle.amber.opacity(0.7) : Color.secondary.opacity(0.18),lineWidth:1))
            .padding(.leading,12)
            Spacer(minLength:14)
            HStack(spacing:17) {
                Button { CaptureWaterfall.shared.show() } label:{ Label("图片墙",systemImage:"square.grid.2x2") }
                    .help("看大图、批量整理或同步")
                Button {
                    if multiple { endPicking() }
                    else {
                        picked = overviewVisible ? [] : state.active.map { [$0.id] } ?? []
                        multiple = true
                    }
                } label:{
                    Label(multiple ? "完成多选" : "多选", systemImage: multiple ? "checkmark.circle.fill" : "checkmark.circle")
                }.foregroundStyle(multiple ? DeskStyle.ink : Color.primary)
                Menu {
                    Button("新建研究主题") { topicTask = TopicTask(seed:query) }
                    Button("新建图文笔记") { notes.create() }
                    Button("收藏剪贴板文字") { QuoteSelection.shared.captureClipboard(annotate:false) }
                    Button("导入图片…") { CaptureImport.shared.choose() }
                    Button("导入 Markdown 或 TXT…") { notes.choose() }
                } label:{Image(systemName:"plus")}.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("添加资料或主题")
            }.buttonStyle(.plain).padding(.trailing,21).fixedSize()
        }.frame(height:58).background(DeskStyle.rail.opacity(0.58))
    }

    private func sidebar(_ state:DeskResults) -> some View {
        VStack(alignment:.leading,spacing:0) {
            HStack {
                Text("正在研究").font(.system(size:12,weight:.medium)).foregroundStyle(.secondary)
                Spacer()
                Button { topicTask = TopicTask(seed:query) } label:{Image(systemName:"plus").frame(width:22,height:24)}
                    .buttonStyle(.plain).help("新建研究主题").accessibilityLabel("新建研究主题")
            }.padding(.horizontal,10).padding(.top,15).padding(.bottom,6)
            ScrollView {
                LazyVStack(alignment:.leading,spacing:3) {
                    if topics.topics.isEmpty {
                        Button { topicTask = TopicTask(seed:query) } label: {
                            Label("创建第一个主题",systemImage:"folder.badge.plus")
                                .foregroundStyle(DeskStyle.ink).padding(.vertical,8).padding(.horizontal,8)
                        }.buttonStyle(.plain)
                    }
                    ForEach(topics.topics) { t in
                        nav(t.id,t.name,"folder",state)
                            .markDropFrame(t.id)
                            .overlay(RoundedRectangle(cornerRadius:8)
                                .stroke(drag?.target(in:frames) == t.id ? DeskStyle.amber : .clear, lineWidth:1.5)
                                .allowsHitTesting(false))
                            .help("拖动资料到此处加入主题，右键可重命名")
                            .contextMenu {
                                Button("重命名…") { topicTask = TopicTask(topic:t) }
                                Button("挑选资料…") { collect(t) }
                                Divider()
                                Button("移除主题…",role:.destructive) { pendingRemoval = t }
                            }
                    }
                    Divider().padding(.vertical,14).padding(.horizontal,9)
                    Text("资料库").font(.system(size:12,weight:.medium)).foregroundStyle(.secondary)
                        .padding(.horizontal,10).padding(.bottom,5)
                    nav("all","全部资料","tray",state)
                    nav("starred","已星标","star",state)
                    nav("inbox","待整理","clock",state)
                }
            }.markDropFrame("viewport")
            Divider().padding(.horizontal,9)
            HStack(spacing:7) {
                Label("本机主题",systemImage:"lock").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { CaptureSettings.shared.show();pictures.page = 3 } label:{ Image(systemName:"gearshape") }
                    .buttonStyle(.plain).help("划线与快捷键").accessibilityLabel("划线与快捷键")
            }.padding(.horizontal,10).frame(height:50)
        }.padding(.horizontal,10).background(DeskStyle.rail)
    }

    private func nav(_ id:String,_ name:String,_ icon:String,_ state:DeskResults) -> some View {
        Button { navigate(id) } label:{
            DeskNavRow(name:name,symbol:icon,count:state.counts[id,default:0],active:query.isEmpty && section == id)
        }.buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityValue("\(state.counts[id,default:0]) 条")
    }

    private func list(_ state:DeskResults) -> some View {
        VStack(spacing:0) {
            HStack(spacing:8) {
                Text(label).font(.system(size:16,weight:.semibold)).lineLimit(1).help(label)
                Text("\(state.visible.count)").foregroundStyle(.secondary).font(.caption.monospacedDigit())
                Spacer()
                Menu {
                    Picker("类型",selection:$filter) {
                        ForEach(CaptureScope.allCases,id:\.self) { value in Text(value.rawValue).tag(value) }
                    }
                    if let topic = named, query.isEmpty {
                        Divider()
                        Button("挑选资料…") { collect(topic) }
                        Button("重命名主题…") { topicTask = TopicTask(topic:topic) }
                        Button("移除主题…",role:.destructive) { pendingRemoval = topic }
                    }
                } label: {
                    if filter == .all { Image(systemName:"line.3.horizontal.decrease.circle") }
                    else { Text(filter.rawValue).foregroundStyle(DeskStyle.ink) }
                }.menuStyle(.borderlessButton).fixedSize().help("内容类型与主题设置").accessibilityLabel("内容类型与主题设置")
            }.padding(.horizontal,18).frame(height:54)
            if named != nil && query.isEmpty && !multiple {
                Button {
                    wantsOverview = true
                    filter = .all
                    searching = false
                } label: {
                    HStack(spacing:9) {
                        Image(systemName:"doc.text.magnifyingglass")
                        Text("研究摘要").fontWeight(.medium)
                        Spacer()
                        Image(systemName:"chevron.right").font(.caption)
                    }.padding(.horizontal,12).frame(height:37)
                    .foregroundStyle(overviewVisible ? DeskStyle.ink : Color.primary)
                    .background(overviewVisible ? DeskStyle.selection : DeskStyle.muted,in:RoundedRectangle(cornerRadius:8))
                    .contentShape(Rectangle())
                }.buttonStyle(.plain).padding(.horizontal,9).padding(.bottom,8)
                    .accessibilityAddTraits(overviewVisible ? .isSelected : [])
                    .help("查看主题进展和原文摘录")
            }
            if state.visible.isEmpty {
                VStack(spacing:10) {
                    Image(systemName:"tray").font(.system(size:24)).foregroundStyle(.secondary)
                    if !query.isEmpty || filter != .all {
                        Text("没有匹配的资料").foregroundStyle(.secondary)
                        Button("清除筛选") { filter = .all; search = ""; query = "" }
                    } else if let topic = named {
                        Text("主题里还没有资料").foregroundStyle(.secondary)
                        Button("从资料库挑选") { collect(topic) }
                    } else { Text(section == "inbox" ? "资料都已归类" : "暂无资料").foregroundStyle(.secondary) }
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing:3) {
                            ForEach(state.visible) { item in
                                let active = multiple ? picked.contains(item.id) : !overviewVisible && state.active?.id == item.id
                                Button { choose(item.id) } label:{
                                    DeskListRow(item:item,query:query,active:active,starred:topics.favorites.contains(item.id),picking:multiple)
                                }
                                .buttonStyle(.plain).id(item.id)
                                .accessibilityAddTraits(active ? .isSelected : [])
                                .simultaneousGesture(topicDrag(item.id, state:state))
                                .contextMenu {
                                    Button(topics.favorites.contains(item.id) ? "取消星标" : "添加星标") { topics.toggleFavorite(item.id) }
                                    topicMenu([item.id])
                                    Divider()
                                    Button("带回 Codex…") { packet = CitationDraft(items:[item]) }
                                }
                            }
                        }.padding(.horizontal,9).padding(.bottom,10)
                    }
                    .onAppear { if !overviewVisible, let id = selected { DispatchQueue.main.async { reader.scrollTo(id,anchor:.center) } } }
                    .onChange(of:overviewVisible ? nil : state.active?.id) { _, id in if let id { reader.scrollTo(id) } }
                    .onMoveCommand { direction in
                        if direction == .up || direction == .down { move(in:state,step:direction == .up ? -1 : 1) }
                    }
                }
            }
        }.background(DeskStyle.rail.opacity(0.35))
    }

    private func topicDrag(_ row: String, state: DeskResults) -> some Gesture {
        let ids = multiple ? state.picked.map(\.id) : []
        return DragGesture(minimumDistance:6, coordinateSpace:.named(LibraryDrag.space))
            .updating($drag) { value, current, _ in
                current = LibraryDrag(at:value.location,row:row,selection:ids)
            }
            .onEnded { value in
                let dropped = LibraryDrag(at:value.location,row:row,selection:ids)
                guard let id = dropped.target(in:frames),
                      let topic = topics.topics.first(where:{ $0.id == id }) else { return }
                HighlightUI.shared.assign(dropped.keys,to:topic)
            }
    }

    @ViewBuilder private func reader(_ state:DeskResults) -> some View {
        if multiple {
            DeskSelection(items:state.picked,destination:collecting,remove:{ id in picked.removeAll { $0 == id } },
                          finish:endPicking, cite:{packet = CitationDraft(items:state.picked)}, apply:applyCollection) {
                topicMenu(state.picked.map(\.id))
            }
        } else if overviewVisible, let topic = named {
            let input = ReviewInput(topic:topic,items:state.visible,membership:topics.memberships,favorites:topics.favorites)
            ReviewReader(input:input,resume:state.visible.first { $0.id == selected },read:choose,
                         pick:{ collect(topic) },cite:{ packet = $0 },store:topics).id(topic.id)
        } else if let item = state.active {
            DeskReader(item:item, topics:topics, quotes:quotes,
                       openImage:{ picture = $0 }, openNote:{ id in
                notes.search = ""; notes.showingTrash = false; notes.show()
                DispatchQueue.main.async { notes.selected = id }
            }, openTopic:navigate, cite:{packet = CitationDraft(items:[item])},catalog:state.catalog,
                       createTopic:{ topicTask = TopicTask(keys:[item.id]) }) {
                topicMenu([item.id])
            }.id(item.id)
        } else {
            VStack(spacing:14) {
                Image(systemName:"highlighter").font(.system(size:27)).foregroundStyle(DeskStyle.ink)
                Text("把想留住的那句话带回来").font(.system(size:18,weight:.semibold))
                Text("选中文字后按 \(CaptureShortcuts.shared.label(.highlight)) 划线，\n或先复制，再按 \(CaptureShortcuts.shared.label(.clipText)) 收藏。")
                    .lineSpacing(4).multilineTextAlignment(.center).foregroundStyle(.secondary)
                Button("划线与快捷键") { CaptureSettings.shared.show(); pictures.page = 3 }
            }
        }
    }

    @ViewBuilder private func topicMenu(_ keys:[String]) -> some View {
        ForEach(topics.topics) { topic in
            let included = !keys.isEmpty && keys.allSatisfy { topics.memberships[$0]?.contains(topic.id) == true }
            Button {
                if topics.set(keys, in:topic.id, included:!included) { if multiple { endPicking(); navigate(topic.id) } }
            } label: {
                Label(included ? "移出「\(topic.name)」" : "加入「\(topic.name)」",systemImage:included ? "minus.circle" : "folder.badge.plus")
            }
        }
        Divider()
        Button("新建主题并加入…") { topicTask = TopicTask(keys:keys) }
    }

    private func collect(_ topic:ResearchTopic) {
        picked = []
        collecting = topic
        multiple = true
        navigate("all")
    }
    private func applyCollection() {
        guard let target = collecting, !picked.isEmpty else { return }
        if topics.set(picked,in:target.id,included:true) { endPicking(); navigate(target.id) }
    }
    private func endPicking() {
        let target = collecting
        multiple = false; picked.removeAll(); collecting = nil
        if let target, topics.topics.contains(where:{$0.id == target.id}) { navigate(target.id) }
    }
    private func navigate(_ target:String) {
        search = ""; query = ""; filter = .all; searching = false
        wantsOverview = true
        section = target; selected = target == topics.lastScope ? topics.lastSelection : nil
        if !multiple { topics.remember(scope:section,selection:selected) }
    }
    private func choose(_ id:String) {
        searching = false
        if multiple {
            if let n = picked.firstIndex(of:id) { picked.remove(at:n) } else { picked.append(id) }
        } else {
            selected = id
            if query.isEmpty { wantsOverview = false; topics.remember(scope:section,selection:id) }
        }
    }
    private func move(in state:DeskResults,step:Int) {
        if overviewVisible {
            if step > 0, let first = state.visible.first { choose(first.id) }
            return
        }
        guard !multiple, let id = state.active?.id, let i = state.visible.firstIndex(where:{$0.id == id}) else { return }
        let next = i + step
        if next < 0, named != nil, query.isEmpty { wantsOverview = true; filter = .all; return }
        guard state.visible.indices.contains(next) else { return }
        selected = state.visible[next].id
        if query.isEmpty { wantsOverview = false; topics.remember(scope:section,selection:selected) }
    }
    private func escape() {
        if !search.isEmpty { search = ""; query = "" }
        else if multiple { endPicking() }
        else if named != nil && !overviewVisible { wantsOverview = true; filter = .all }
        else { ResearchWindow.shared.hide() }
    }
}
