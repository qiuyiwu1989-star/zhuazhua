import SwiftUI

/// Only dirty fields live outside the model. New cloud text is visible immediately
/// in a clean editor. Rebase edited fields explicitly when its baseline changed.
struct PictureDraft: Equatable {
    var note: String
    var tags: String
    private let oldNote: String
    private let oldTags: String

    init(_ record: CaptureRecord) {
        note = record.note
        tags = record.tags
        oldNote = record.note
        oldTags = record.tags
    }
    var dirty: Bool { note != oldNote || tags != oldTags }

    func stale(_ record: CaptureRecord) -> Bool {
        (note != oldNote && record.note != oldNote && record.note != note) ||
        (tags != oldTags && record.tags != oldTags && record.tags != tags)
    }
    func rebased(_ record: CaptureRecord) -> PictureDraft {
        var latest = PictureDraft(record)
        if note != oldNote { latest.note = note }
        if tags != oldTags { latest.tags = tags }
        return latest
    }
}

extension WebsiteCapture {
    func mayQuit() -> Bool {
        if backup.running {
            let warning = NSAlert()
            warning.messageText = "本机备份还在进行"
            warning.informativeText = "请等操作结束后再退出，或在「同步与存储 → 资料备份」中取消。"
            warning.addButton(withTitle:"返回爪爪")
            NSApp.activate(ignoringOtherApps:true)
            warning.runModal()
            return false
        }
        guard let first = pictureDrafts.keys.first else { return true }
        let alert = NSAlert()
        alert.messageText = "还有 \(pictureDrafts.count) 张图片的备注未保存"
        alert.informativeText = "退出会丢失这些修改。可以先返回采集记录，查看带铅笔标记的图片。"
        alert.addButton(withTitle:"继续编辑")
        alert.addButton(withTitle:"放弃修改并退出").hasDestructiveAction = true
        NSApp.activate(ignoringOtherApps:true)
        if alert.runModal() == .alertSecondButtonReturn { return true }
        CaptureSettings.shared.show(collection:true,recordID:first)
        return false
    }
}

struct CaptureHistory: View {
    @ObservedObject var model: WebsiteCapture
    @ObservedObject var vault: VaultSync
    @Binding var drafts: [String: PictureDraft]
    @FocusState private var editing: Bool

    private var filtered: [CaptureRecord] {
        model.records.filter { r in
            guard r.matchesSearch(model.recordSearch) else { return false }
            if model.recordFilter == .all { return true }
            if model.recordFilter == .workspace { return r.canRetryWorkspace }
            return model.recordFilter.includes(vault.syncState(for:r),workspaceRetry:false)
        }
    }

    var body: some View {
        let rows = filtered
        HStack(alignment:.top, spacing:16) {
            VStack(spacing:10) {
                Picker("状态",selection:$model.recordFilter) {
                    ForEach(CaptureFilter.allCases,id:\.self) { Text($0.rawValue) }
                }.labelsHidden().accessibilityLabel("按同步状态筛选")
                TextField("搜索图片、标签或文字",text:$model.recordSearch)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Text("\(rows.count) 张").foregroundStyle(.secondary)
                    Spacer()
                    if !drafts.isEmpty { Text("\(drafts.count) 条未保存").foregroundStyle(.orange) }
                    if model.recordFilter != .all || !model.recordSearch.isEmpty {
                        Button("重置") { model.showRecords(.all,first:model.selection) }
                            .buttonStyle(.link)
                    }
                }.font(.caption)
                List(selection:$model.selection) {
                    ForEach(rows) { row in
                        let state = vault.syncState(for:row)
                        HStack {
                            if row.originalAvailable {
                                DeskImage(path:row.file,pixels:96,digest:row.id).frame(width:40,height:40)
                            } else {
                                Image(systemName:state.symbol).frame(width:40,height:40)
                            }
                            VStack(alignment:.leading,spacing:4) {
                                Text(row.name).lineLimit(1).help(row.name)
                                if model.recordFilter == .workspace {
                                    Text("工作区 · " + row.workspaceStatus).font(.caption)
                                } else {
                                    Label(vault.description(for:row),systemImage:state.symbol)
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                            if drafts[row.id] != nil {
                                Image(systemName:"pencil").accessibilityLabel("未保存")
                            }
                        }.padding(.vertical,3).tag(row.id)
                    }
                }
            }.frame(minWidth:224,idealWidth:240,maxWidth:278)
            if let row = rows.first(where:{ $0.id == model.selection }) {
                ScrollView {
                    VStack(alignment:.leading,spacing:12) {
                        Text(row.name).font(.headline).lineLimit(2).textSelection(.enabled)
                        if row.originalAvailable {
                            DeskImage(path:row.file,pixels:850,digest:row.id).frame(maxWidth:.infinity).frame(height:150)
                                .onTapGesture(count:2) { open(row) }
                        }
                        PictureActions(record:row,model:model,vault:vault,dirty:drafts[row.id] != nil)
                        Divider()
                        PictureEditor(record:row,model:model,draft:$drafts[row.id],focused:$editing)
                        Divider()
                        PictureText(record:row,model:model)
                        Divider()
                        workspace(row)
                    }.padding(.trailing,6).padding(.bottom)
                }.id(row.id).frame(maxWidth:.infinity)
            } else {
                ContentUnavailableView(rows.isEmpty ? "没有符合条件的图片" : "选择图片查看详情",
                                       systemImage:"photo.on.rectangle",
                                       description:Text(model.records.isEmpty ? "截图或拖入图片后，记录会出现在这里。" : "可以更换筛选条件，或在左侧选择图片。"))
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
            }
        }
        .onChange(of:rows.map(\.id),initial:true) { _, ids in
            if !ids.contains(model.selection ?? "") { model.selection = ids.first }
        }
    }

    private func open(_ row:CaptureRecord) { NSWorkspace.shared.open(URL(fileURLWithPath:row.file)) }

    private func workspace(_ row:CaptureRecord) -> some View {
        let folder = model.workspaceName(for:row)
        return VStack(alignment:.leading,spacing:8) {
            Text("网站工作区 · " + row.workspaceStatus + (folder.isEmpty ? "" : " · " + folder))
                .font(.headline)
            if let error = row.error, row.originalAvailable {
                Text("上次保存失败 · " + error).foregroundStyle(.orange).font(.caption)
            }
            Text(row.state == "已保存" ? "后续修改只同步到个人库，原有工作区附件保持不变。" : "请先保存备注，工作区会将备注和标签另存为 Markdown 附件。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("查看本地原件") { open(row) }.disabled(!row.originalAvailable)
                if row.state == "已保存" { Button("打开网站原件") { model.openRemote(row) } }
                else {
                    Button(row.canRetryWorkspace ? "重试保存到工作区" : "保存到工作区") {
                        Task { await model.save(row.id) }
                    }.disabled(row.state == "正在上传" || !row.originalAvailable || drafts[row.id] != nil)
                }
            }
        }
    }
}

struct PictureActions: View {
    let record: CaptureRecord
    @ObservedObject var model: WebsiteCapture
    @ObservedObject var vault: VaultSync
    let dirty: Bool
    @State private var comparing: CaptureRecord?
    @State private var restore: CaptureRecord?

    var body:some View {
        let state = vault.syncState(for:record)
        VStack(alignment:.leading,spacing:6) {
            HStack {
                Label(vault.description(for:record),systemImage:state.symbol)
                    .foregroundStyle(state.tint).font(.callout)
                Spacer()
                if state == .missing {
                    Button("找回原图…") { model.locate(record.id) }
                } else if state == .conflict {
                    Button("核对版本…") { comparing = record }.disabled(dirty)
                } else if state == .local || state == .retry {
                    Button(vault.connected ? "同步这张图片" : "登录并连接…") {
                        if vault.connected { vault.enqueue([record.id],model:model) }
                        else { CaptureSettings.shared.login() }
                    }.disabled(dirty || model.recognizing.contains(record.id))
                }
            }
            if let reason = record.vaultError, state == .retry {
                Text(reason).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if record.previousMetadata != nil && record.remoteConflict == nil {
                Button("查看上一版…") { restore = record }.buttonStyle(.link)
                    .disabled(dirty || vault.isSyncing(record.id) || model.recognizing.contains(record.id) || record.state == "正在上传")
            }
        }
        .sheet(item:$comparing) { value in PictureComparison(record:value,model:model,vault:vault) }
        .sheet(item:$restore) { value in
            if let old = value.previousMetadata {
                CompareVersions(title:"恢复图片文字",local:[value.name,value.tags,value.note,value.ocrText ?? ""],
                                cloud:[old.name,old.tags,old.note,old.ocr],
                                labels:["名称","标签","备注","识别文字"],
                                explanation:"恢复后，当前文字会保留为上一版，修改按同步设置处理。",
                                secondTitle:"上一版") {
                    Button("恢复上一版") {
                        model.restorePrevious(value)
                        restore = nil
                    }.disabled(!model.records.contains(value) || vault.isSyncing(value.id) || model.recognizing.contains(value.id))
                }
            }
        }
    }
}

struct PictureEditor: View {
    let record: CaptureRecord
    @ObservedObject var model: WebsiteCapture
    @Binding var draft: PictureDraft?
    @FocusState.Binding var focused: Bool
    @State private var result = ""

    init(record:CaptureRecord,model:WebsiteCapture,draft:Binding<PictureDraft?>,focused:FocusState<Bool>.Binding) {
        self.record = record; self.model = model; self._draft = draft; self._focused = focused
    }

    private func field(_ key: WritableKeyPath<PictureDraft,String>) -> Binding<String> {
        Binding(get: { (draft?.rebased(record) ?? PictureDraft(record))[keyPath:key] }, set: { value in
            var entry = draft ?? PictureDraft(record)
            entry[keyPath:key] = value
            draft = entry.dirty ? entry : nil
            result = ""
        })
    }
    var body: some View {
        let stale = draft?.stale(record) == true
        VStack(alignment:.leading,spacing:7) {
            Text("备注").font(.headline)
            TextEditor(text:field(\.note)).focused($focused).frame(height:72).border(.quaternary)
            TextField("标签，用逗号分隔",text:field(\.tags)).focused($focused)
            if stale {
                Label("编辑期间收到了新版本，请先核对",systemImage:"exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
                ScrollView {
                    Text("最新备注  " + record.note + "\n最新标签  " + record.tags)
                        .font(.callout).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)
                }.frame(maxHeight:80)
                Button("保留我改过的字段") { draft = draft?.rebased(record) }
            }
            HStack {
                Button("保存备注与标签") { save() }.disabled(draft == nil || stale)
                Button(stale ? "采用最新内容" : "取消修改") { draft = nil; result = "" }.disabled(draft == nil)
                Text(result).font(.caption).lineLimit(2).help(result)
            }
            if record.state == "正在上传" { Text("工作区正在保存，请稍后再修改。").font(.caption) }
        }.disabled(record.state == "正在上传")
    }
    private func save() {
        guard let live = model.records.first(where:{ $0.id == record.id }),
              let draft, !draft.stale(live) else { result = "内容已更新，请核对"; return }
        let revised = draft.rebased(live)
        if model.edit(record.id,note:revised.note,tags:CaptureTags.merge("",revised.tags)) {
            self.draft = nil
            result = "已存本机"
        } else { result = model.message }
    }
}

struct PictureText: View {
    let record: CaptureRecord
    @ObservedObject var model: WebsiteCapture
    @State private var copied: Bool?
    var body:some View {
        let text = record.ocrText ?? ""
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Text(model.ocrStatus(record)).font(.caption).lineLimit(2)
                Spacer()
                if !text.isEmpty {
                    Button(copied == true ? "已复制" : "复制文字") { copied = ShotClipboard.text(text,localOnly:false) }
                }
                Button("重新识别") { model.recognize(record.id) }
                    .disabled(!record.originalAvailable || model.recognizing.contains(record.id) || record.remoteConflict != nil)
            }
            if copied == false { Text("未能写入剪贴板").font(.caption).foregroundStyle(.orange) }
            if !text.isEmpty {
                ScrollView { Text(verbatim:text).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading) }
                    .frame(maxHeight:120)
            }
        }.onChange(of:text) { copied = nil }
    }
}
