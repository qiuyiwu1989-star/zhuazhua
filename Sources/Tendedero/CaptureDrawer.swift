import AppKit
import SwiftUI

@MainActor
final class CaptureDrawer {
    static let shared = CaptureDrawer()
    var onOpen: (() -> Void)?
    func show(highlights: Bool = false, quoteID:String? = nil) {
        onOpen?()
        CaptureWaterfall.shared.hide()
        HighlightLibrary.shared.reload()
        ResearchWindow.shared.show(highlights: highlights,quoteID:quoteID)
    }

    func hide() {
        ResearchWindow.shared.hide()
        CaptureWaterfall.shared.hide()
    }
}

// The existing gallery keeps batch tagging, date filters, OCR and sync.
struct CaptureDrawerView: View {
    @ObservedObject private var model = WebsiteCapture.shared
    @FocusState private var searchFocused: Bool
    @FocusState private var tagFocused: Bool
    @State private var organizing = false
    @State private var feedback = ""
    @State private var query = ""
    @State private var dateFilter = false
    @State private var day = Date()
    @State private var timeKind = "收集"
    @State private var batchTag = ""
    @State private var undoTags: [String: String] = [:]
    @State private var selected = Set<String>()
    @ObservedObject private var vault = VaultSync.shared
    @State private var preview: CaptureRecord?
    private var matches: [CaptureRecord] {
        model.records.filter { record in
            record.matchesSearch(query) && (!dateFilter || (timeKind == "收集" ? [record.created] : record.organizedAt ?? []).contains { Calendar.current.isDate($0, inSameDayAs: day) })
        }.sorted { a, b in
            (timeKind == "收集" ? a.created : a.organizedAt?.last ?? .distantPast) > (timeKind == "收集" ? b.created : b.organizedAt?.last ?? .distantPast)
        }
    }
    private var hiddenSelection: Set<String> { selected.subtracting(matches.map(\.id)) }
    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Image(systemName: "magnifyingglass")
                TextField("搜索图片文字、文件名、备注或标签", text: $query).textFieldStyle(.roundedBorder).focused($searchFocused)
                Text("共 \(matches.count) 张").foregroundStyle(.secondary)
                Button(organizing ? "完成整理" : "整理图片", systemImage: "checkmark.circle") { organizing.toggle() }
                Button("资料库", systemImage: "books.vertical") { CaptureDrawer.shared.show() }
                Button("收起", systemImage: "chevron.up") { CaptureWaterfall.shared.hide() }.keyboardShortcut(.escape, modifiers: [])
            }
            if organizing {
            HStack {
                Toggle("按日期查看", isOn: $dateFilter)
                Picker("时间", selection: $timeKind) { Text("收集时间").tag("收集"); Text("整理时间").tag("整理") }.frame(width: 175)
                DatePicker("日期", selection: $day, displayedComponents: .date).disabled(!dateFilter)
                Button("今天") { day = Date(); dateFilter = true }
                Spacer()
                Text(timeKind == "整理" ? "整理记录从此版本开始；修改备注或标签时记录" : "按首次收进爪爪的时间查看").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Text(selected.isEmpty ? "双击预览 · 勾选后批量整理" : "已选择 \(selected.count) 张")
                Spacer()
                Button("预览选中") { preview = matches.first { selected.contains($0.id) } }
                    .disabled(!matches.contains { selected.contains($0.id) })
                Button("同步到知行档案") { vault.enqueue(Array(selected), model: model) }
                    .disabled(selected.isEmpty || !hiddenSelection.isEmpty || vault.busy || !vault.connected)
                Button("收件箱 ↗") { vault.openInbox() }
                Button("全选结果") { selected = Set(matches.map(\.id)) }
                Button("取消选择") { selected.removeAll() }.disabled(selected.isEmpty)
                Button("在访达显示") {
                    NSWorkspace.shared.activateFileViewerSelecting(model.records.filter { selected.contains($0.id) }.map { URL(fileURLWithPath: $0.file) })
                }.disabled(selected.isEmpty)
            }.font(.callout)
            if !hiddenSelection.isEmpty {
                HStack {
                    Text("已选中 \(hiddenSelection.count) 张不在当前结果中；请先确定批量操作范围。")
                    Button("仅保留当前结果") { selected.subtract(hiddenSelection) }
                    Button("清除筛选查看选择") { query = ""; dateFilter = false }
                }.font(.callout).foregroundStyle(.orange)
            }
            Text(vault.message).font(.caption).foregroundStyle(.secondary)
            if !feedback.isEmpty { Text(feedback).font(.caption).foregroundStyle(.secondary) }
            if !selected.isEmpty {
                HStack {
                    TextField("为选中图片添加标签", text: $batchTag).textFieldStyle(.roundedBorder).focused($tagFocused)
                    Button("添加标签") {
                        undoTags = [:]
                        for record in model.records where selected.contains(record.id) && record.state != "正在上传" {
                            if model.edit(record.id, note: record.note, tags: CaptureTags.merge(record.tags, batchTag)) { undoTags[record.id] = record.tags }
                        }
                        feedback = "已处理 \(undoTags.count) 张，跳过 \(selected.count - undoTags.count) 张；可撤销标签。"
                        batchTag = ""
                    }.disabled(!hiddenSelection.isEmpty || batchTag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("撤销标签") {
                        for record in model.records { if let tags = undoTags[record.id] { model.edit(record.id, note: record.note, tags: tags) } }
                        undoTags = [:]
                        feedback = "已撤销标签；已上传或正在上传的记录保持不变。"
                    }.disabled(undoTags.isEmpty)
                }
                Text("标签应用于选中的本地图片；已上传或正在上传的记录不会修改。 ").font(.caption).foregroundStyle(.secondary)
            }
            }
            if matches.isEmpty {
                Spacer()
                Text(query.isEmpty ? "截图后，图片会收集到这里" : "没有匹配的图片，试试其他关键词").foregroundStyle(.secondary)
                Spacer()
            } else {
                ScrollView {
                    HStack(alignment: .top, spacing: 16) {
                        ForEach(0..<4, id: \.self) { column in
                        LazyVStack(spacing: 16) {
                        ForEach(Array(matches.enumerated()).filter { $0.offset % 4 == column }.map(\.element)) { record in
                            VStack(alignment: .leading, spacing: 6) {
                                if record.originalAvailable {
                                    DeskImage(path:record.file,pixels:680,digest:record.id).frame(maxWidth:.infinity)
                                        .contentShape(Rectangle()).onTapGesture { preview = record }
                                } else {
                                    Button { preview = record } label: {
                                        Label("原图缺失 · 查看记录",systemImage:"questionmark.folder")
                                            .frame(maxWidth:.infinity,minHeight:100)
                                    }.buttonStyle(.plain)
                                }
                                if organizing {
                                Toggle(isOn: Binding(get: { selected.contains(record.id) }, set: { on in
                                    searchFocused = false; tagFocused = false
                                    if on { selected.insert(record.id) } else { selected.remove(record.id) }
                                })) { Text(record.name).lineLimit(1).help(record.name) }
                                HStack {
                                    Text(record.state == "待保存" ? "已收集" : record.state).foregroundStyle(.secondary)
                                    Spacer()
                                    Button("预览") { preview = record }
                                }.font(.caption)
                                if !record.tags.isEmpty { Text(record.tags).font(.caption).foregroundStyle(.teal).lineLimit(2) }
                                Text("收集：" + record.created.formatted(date: .abbreviated, time: .shortened)).font(.caption2).foregroundStyle(.secondary)
                                if let last = record.organizedAt?.last { Text("整理：" + last.formatted(date: .abbreviated, time: .shortened)).font(.caption2).foregroundStyle(.secondary) }
                                Text(vault.description(for:record)).font(.caption2).foregroundStyle(.secondary)
                                Text(model.ocrStatus(record)).font(.caption2).foregroundStyle(.secondary)
                                if let excerpt = record.searchExcerpt(query) { Text(excerpt).font(.caption).lineLimit(2).help(excerpt) }
                                }
                            }
                            .padding(organizing ? 10 : 0).background(selected.contains(record.id) ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
                            .contextMenu {
                                LibraryPictureMenu(record:record)
                                if record.originalAvailable {
                                    Button("打开原图") { NSWorkspace.shared.open(URL(fileURLWithPath:record.file)) }
                                    Button("重新识别文字") { model.recognize(record.id) }
                                        .disabled(model.recognizing.contains(record.id) || record.remoteConflict != nil)
                                }
                                Button("查看与编辑备注") { preview = record }
                            }
                        }
                        }.frame(maxWidth: .infinity)
                        }
                    }.padding(4)
                }
            }
        }
        .padding(16).frame(minWidth: 640, minHeight: 320)
        .onKeyPress(.space) {
            guard organizing, !searchFocused, !tagFocused, preview == nil, let first = matches.first(where: { selected.contains($0.id) }) else { return .ignored }
            preview = first; return .handled
        }
        .onAppear { searchFocused = true }
        .sheet(item: $preview) { record in
            CaptureDetail(recordID: record.id, ids: matches.map(\.id)) { preview = nil }
        }
    }
}

extension Notification.Name {
    static let researchSearchFocus = Notification.Name("researchSearchFocus")
}

enum CaptureTags {
    static func merge(_ existing: String, _ added: String) -> String {
        var seen = Set<String>()
        return (existing + "," + added).components(separatedBy: CharacterSet(charactersIn: ",，;；\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }.joined(separator: ", ")
    }
}

struct CaptureDetail: View {
    @ObservedObject private var model = WebsiteCapture.shared
    @State var recordID: String
    let ids: [String]
    let close: () -> Void
    @ObservedObject private var vault = VaultSync.shared
    @FocusState private var editing: Bool
    @FocusState private var browsing: Bool
    private var record: CaptureRecord? { model.records.first { $0.id == recordID } }
    private var dirty: Bool { model.pictureDrafts[recordID] != nil }
    private var index: Int { ids.firstIndex(of: recordID) ?? 0 }
    private func move(_ offset: Int) {
        guard !dirty, ids.indices.contains(index + offset) else { return }
        recordID = ids[index + offset]
    }
    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Button("上一张") { move(-1) }.disabled(dirty || index == 0)
                Text("\(index + 1) / \(ids.count)")
                Button("下一张") { move(1) }.disabled(dirty || index + 1 >= ids.count)
                Spacer()
                Button("关闭") { close() }.disabled(dirty)
            }
            if let record {
                HStack {
                    VStack(alignment:.leading) {
                        Text(record.name).lineLimit(1)
                        if let source = record.shotOrigin { Text(source.label).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    if record.originalAvailable {
                        Button("标注副本",systemImage:"pencil.tip") { ShotStudio.shared.edit(URL(fileURLWithPath:record.file)) }
                        Button("贴图",systemImage:"pin") { ShotPins.shared.pin(URL(fileURLWithPath:record.file)) }
                    }
                }
                if record.originalAvailable {
                    DeskImage(path:record.file,pixels:2200,digest:record.id).frame(maxHeight:.infinity)
                } else {
                    ContentUnavailableView {
                        Label("原图缺失",systemImage:"questionmark.folder")
                    } description: {
                        Text("记录和已有的文字仍保留。可从备份选择完全一致的文件恢复。")
                    }
                }
                PictureActions(record:record,model:model,vault:vault,dirty:dirty).id(recordID)
                HStack(alignment:.top, spacing:18) {
                    PictureEditor(record:record,model:model,draft:$model.pictureDrafts[recordID],focused:$editing)
                        .frame(maxWidth:.infinity)
                    PictureText(record:record,model:model).frame(maxWidth:.infinity)
                }.id(recordID)
                if dirty { Text("保存或取消修改后可继续翻图。").font(.caption) }
            }
        }
        .padding(16).frame(minWidth: 660, idealWidth: 900, minHeight: 480, idealHeight: 680)
        .focusable()
        .focused($browsing)
        .onAppear { browsing = true }
        .interactiveDismissDisabled(dirty)
        .onKeyPress(.leftArrow) { guard !editing else { return .ignored }; move(-1); return .handled }
        .onKeyPress(.rightArrow) { guard !editing else { return .ignored }; move(1); return .handled }
        .onKeyPress(.escape) { guard !dirty else { return .handled }; close(); return .handled }
    }
}
