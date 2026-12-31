import AppKit
import ImageIO
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers

struct TextNote: Codable, Identifiable, Equatable {
    var id = UUID().uuidString.lowercased()
    var title = ""
    var deletedAt: Date? = nil
    var automaticTitle: Bool? = nil
    var markdown = ""
    var tags = ""
    var sourceURL = ""
    var collectedAt = Date()
    var modifiedAt = Date()
    var attachments: [String] = []
    var version = 0
    var wantsSync = false
    var syncedAt: Date?
    var error: String?
    var remoteConflict: RemoteLibrary.Memo?
    var needsUpload: Bool { deletedAt == nil && syncedAt == nil && !markdown.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty }
}

@MainActor
final class Notes: ObservableObject {
    static let shared = Notes()
    var markRemoval: ((String) -> Void)?
    @Published var records: [TextNote] = []
    @Published var selected: String?
    @Published var message = "开启自动同步后，非空笔记会同步至知行档案"
    @Published var busy = false
    @Published var search = ""
    @Published var showingTrash = false
    private var readable = true
    private var window: NSWindow?
    private let ledger: LocalLedger
    @Published private(set) var unsavedChanges = false
    var syncReadable: Bool { readable && !unsavedChanges }
    var attachmentSource: ((String) -> CaptureRecord?)?
    func attachmentURL(_ digest:String) -> URL { attachmentDirectory.appendingPathComponent(digest + ".png") }
    private var attachmentDirectory: URL { ledger.url.deletingLastPathComponent().appendingPathComponent("note-attachments", isDirectory: true) }
    static func localAttachment(_ digest: String) -> URL { WebsiteCapture.directory.appendingPathComponent("note-attachments", isDirectory: true).appendingPathComponent(digest + ".png") }
    private let credentialURL: URL?
    private let connection: VaultSync?
    private var automaticQueue:[String:Int] = [:]
    private var retrySchedule = ImageRetrySchedule()
    private let telemetryEnabled: Bool
    private var pending = Set<String>()
    private var session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 90
        c.httpCookieStorage = nil
        return URLSession(configuration: c, delegate: CaptureRedirects(), delegateQueue: nil)
    }()
    init(directory: URL = WebsiteCapture.directory, credentialURL: URL? = nil, session: URLSession? = nil, telemetryEnabled: Bool = true, vault:VaultSync? = nil) {
        self.telemetryEnabled = telemetryEnabled
        self.credentialURL = credentialURL
        self.connection = vault ?? (directory == WebsiteCapture.directory && credentialURL == nil ? VaultSync.shared : nil)
        if let session { self.session = session }
        ledger = LocalLedger(directory.appendingPathComponent("notes.json"))
        do {
            let saved = try ledger.load([TextNote].self) ?? []
            guard Set(saved.map(\.id)).count == saved.count else { throw CocoaError(.fileReadCorruptFile) }
            records = saved
        } catch { readable = false; message = "笔记记录读取失败，已停止写入以保护原文件" }
        var changed = false
        for i in records.indices where records[i].title.isEmpty && !records[i].markdown.isEmpty {
            records[i].title = Self.suggestTitle(records[i].markdown)
            records[i].automaticTitle = true
            records[i].syncedAt = nil
            records[i].wantsSync = false
            changed = true
        }
        if changed { _ = persist() }
    }
    func loadRestoredRecords() throws {
        guard records.isEmpty, syncReadable, let saved = try ledger.load([TextNote].self),
              Set(saved.map(\.id)).count == saved.count else { throw CocoaError(.fileReadCorruptFile) }
        records = saved
        selected = saved.first(where:{ $0.deletedAt == nil })?.id
    }
    static func suggestTitle(_ markdown: String) -> String {
        let blocks = NoteBlock.parse(markdown)
        let heading = blocks.first { if case .heading = $0.kind { return true }; return false }
        let first = heading ?? blocks.first { $0.kind == .paragraph || $0.kind == .quote }
        guard let text = first?.text else { return "" }
        let plain = String(MarkdownNotePreview.inline(text).characters).trimmingCharacters(in: .whitespacesAndNewlines)
        return String(plain.prefix(36)) + (plain.count > 36 ? "…" : "")
    }
    @discardableResult func persist() -> Bool {
        guard readable else { return false }
        do {
            try ledger.save(records)
            if unsavedChanges { unsavedChanges = false }
            return true
        } catch {
            unsavedChanges = true
            message = "本地保存失败，当前编辑仅在窗口内。" + error.localizedDescription
            return false
        }
    }
    /// A failed external write must leave an escape route without replacing the live library.
    func exportDrafts(to url:URL) throws {
        guard !FileManager.default.fileExists(atPath:url.path) else {
            throw CaptureFailure(message:"请选择新的文件名，已有文件不会被替换")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]
        try ShotStorage.create(encoder.encode(records),at:url)
    }
    @discardableResult
    func rescueDrafts() -> Bool {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "爪爪笔记副本-" + String(UUID().uuidString.prefix(6)) + ".json"
        panel.allowedContentTypes = [.json]
        panel.message = "保留当前全部笔记、标签和附件引用。图片文件仍在原资料库中。"
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        do {
            try exportDrafts(to:url)
            message = "笔记副本已导出。原资料库未更新，请重新打开后核对。"
            return true
        } catch { message = "副本未保存。" + error.localizedDescription; return false }
    }
    func mayQuit() -> Bool {
        guard unsavedChanges, !persist() else { return true }
        let alert = NSAlert()
        alert.messageText = "本机笔记仍未保存"
        alert.informativeText = message + " 可先导出当前笔记副本。"
        alert.addButton(withTitle:"继续编辑")
        alert.addButton(withTitle:"导出副本并退出…")
        let discard = alert.addButton(withTitle:"放弃未保存的更改")
        discard.hasDestructiveAction = true
        NSApp.activate(ignoringOtherApps:true)
        switch alert.runModal() {
        case .alertSecondButtonReturn: return rescueDrafts()
        case .alertThirdButtonReturn: return true
        default: show(); return false
        }
    }
    @discardableResult func create(_ text: String = "", title: String = "", source:String = "") -> Bool {
        guard readable else { show(); return false }
        guard text.utf8.count <= 1024 * 1024 else { message = "文字不能超过 1 MB"; show(); return false }
        var n = TextNote(); n.markdown = text; n.title = title.isEmpty ? Self.suggestTitle(text) : title; n.automaticTitle = title.isEmpty
        n.sourceURL = source
        n.attachments = Self.attachmentDigests(text)
        if let error = Self.validationError(n) { message = error; show(); return false }
        showingTrash = false; search = ""
        records.insert(n, at: 0); selected = n.id
        let saved = persist()
        if saved { message = "草稿已保存到本机" }
        show(); recordEvent("note_editor_opened")
        return saved
    }
    @discardableResult
    func setTrashed(_ id: String, trashed: Bool, fromCloud: Bool = false) -> Bool {
        guard readable, !busy, let i = records.firstIndex(where: { $0.id == id }) else { return false }
        let before = records[i]
        records[i].deletedAt = trashed ? Date() : nil
        records[i].wantsSync = false
        guard persist() else { records[i] = before; return false }
        pending.remove(id)
        if !trashed && !fromCloud { markRemoval?("trash:"+id) }
        if selected == id { selected = nil }
        if !fromCloud { message = trashed ? "已移入回收站，可恢复" : "笔记已恢复" }
        return true
    }
    static func clipboardSource(_ board: NSPasteboard) -> String {
        // Only trust explicit clipboard metadata, never the current foreground tab.
        let html = board.string(forType: .html) ?? ""
        let candidates = [board.string(forType: NSPasteboard.PasteboardType("org.chromium.source-url")),
                          html.components(separatedBy: "\n").first(where: { $0.hasPrefix("SourceURL:") }).map { String($0.dropFirst(10)).trimmingCharacters(in: .whitespacesAndNewlines) }]
        return candidates.compactMap { $0 }.first { value in
            guard let url = URL(string: value), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return false }
            return true
        } ?? ""
    }
    func duplicate(_ original: TextNote) {
        guard readable else { return }
        var note = original
        note.id = UUID().uuidString.lowercased(); note.collectedAt = Date(); note.modifiedAt = Date()
        note.version = 0; note.syncedAt = nil; note.wantsSync = false; note.error = nil
        note.deletedAt = nil; note.remoteConflict = nil
        showingTrash = false; search = ""
        records.insert(note, at: 0); selected = note.id; _ = persist()
    }
    func show(id:String? = nil) {
        guard ledger.url.deletingLastPathComponent().standardizedFileURL.path == WebsiteCapture.directory.standardizedFileURL.path else { return }
        if let id, let note = records.first(where:{ $0.id == id }) {
            search = ""
            showingTrash = note.deletedAt != nil
            selected = id
        }
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 700), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            w.title = "爪爪 · 图文笔记"; w.minSize = NSSize(width: 800, height: 500)
            w.contentView = NSHostingView(rootView: NotesView(model: self)); w.isReleasedWhenClosed = false
            w.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]; w.center(); window = w
        }
        NSApp.activate(ignoringOtherApps: true); window?.makeKeyAndOrderFront(nil)
    }
    func edit(_ value: TextNote) {
        guard let i = records.firstIndex(where: { $0.id == value.id }), records[i].deletedAt == nil else { return }
        var n = value; n.version = records[i].version; n.modifiedAt = Date(); n.syncedAt = nil; n.error = nil; n.wantsSync = false
        if value.title != records[i].title { n.automaticTitle = value.title.isEmpty }
        if n.automaticTitle == true || n.title.isEmpty {
            n.title = Self.suggestTitle(n.markdown); n.automaticTitle = true
        }
        n.attachments = Self.attachmentDigests(n.markdown)
        records[i] = n
        retrySchedule.clear(value.id)
        if persist() { message = "草稿已保存到本机" }
    }
    @discardableResult func importFile(_ url: URL) -> Bool {
        let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard url.isFileURL, let info = try? url.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize, size <= 1024 * 1024,
              let text = try? String(contentsOf:url,encoding:.utf8) else {
            message = "请选择 1 MB 以内的 UTF-8 文字文件"; show(); return false
        }
        guard create(text,title:String(url.deletingPathExtension().lastPathComponent.prefix(512))) else { return false }
        recordEvent("note_imported")
        if text.contains("![") { message = "文字已导入。文件中的相对路径或远程图片不会自动复制，请通过插入图片重新添加附件。" }
        return true
    }
    func choose() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.plainText, UTType(filenameExtension: "md") ?? .plainText]; panel.allowsMultipleSelection = true
        panel.begin { result in if result == .OK { for url in panel.urls { self.importFile(url) } } }
    }
    func pasteText(_ board:NSPasteboard = .general) {
        let count = board.changeCount
        guard let text = ShotClipboard.plainText(board) else {
            message = "请先复制普通文字。文件、临时和私密内容不会自动加入笔记。"; show(); return
        }
        let source = Self.clipboardSource(board)
        guard count == board.changeCount else { message = "剪贴板已变化，请重新粘贴"; return }
        if create(text,source:source), source.isEmpty {
            message = "文字已保存。剪贴板未附带来源，可手动添加来源链接。"
        }
    }
    func addImage(id: String,board:NSPasteboard = .general) {
        let count = board.changeCount
        guard !ShotClipboard.isRestricted(board), board.pasteboardItems?.count == 1 else {
            message = "请复制单张图片。临时和私密内容不会加入同步笔记。"; return
        }
        let file = (board.readObjects(forClasses:[NSURL.self],options:[.urlReadingFileURLsOnly:true]) as? [URL])?.first
        if let file, !OriginalRecovery.safeFile(file) {
            message = "原图未下载、不可读取或属于本机私密文件"; return
        }
        let bytes = file.flatMap { try? ShotRaster.load($0) } ?? ShotRaster.clipboardBytes(board)
        guard let data = bytes, board.changeCount == count else { message = "请先复制一张可读取的图片"; return }
        attachImageData(data, id:id)
    }
    func attachImageData(_ data: Data, id: String) {
        guard let image = try? ShotRaster.image(data) else { message = "请选择 64 MB 以内的图片"; return }
        do {
            guard var note = records.first(where: { $0.id == id && $0.deletedAt == nil }) else { return }
            // Preserve server-supported formats byte-for-byte. The legacy local
            // attachment filename is a digest key, independent of content type.
            let preserves = CaptureImport.supportedExtension(CGImageSourceCreateWithData(data as CFData,nil)) != nil
            let bytes = try preserves ? data : ShotRaster.png(image)
            let digest = ShotRaster.digest(bytes)
            note.markdown += "\n\n![图片](/api/zhuazhua/image/\(digest))\n"
            if let error = Self.validationError(note) { message = error; return }
            try OriginalAudit.ensureAttachment(attachmentURL(digest),digest:digest,directory:ledger.url.deletingLastPathComponent()) { bytes }
            edit(note)
        } catch { message = "图片保存失败，文字草稿保留" }
    }

    func dropImages(_ providers: [NSItemProvider], id: String) -> Bool {
        var accepted = false
        for provider in providers {
            let types = provider.registeredTypeIdentifiers.map { NSPasteboard.PasteboardType($0) }
            guard QuotePasteboard.privateTypes.isDisjoint(with:types) else {
                message = "临时或私密内容不会加入笔记"; continue
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                accepted = true
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) { item, _ in
                    let url = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                    Task { @MainActor in
                        guard let url, url.isFileURL else { self.message = "无法读取拖入的图片"; return }
                        guard !ShotStorage.standard.owns(url) else { self.message = "私密截图不可直接加入同步笔记"; return }
                        let scope = url.startAccessingSecurityScopedResource(); defer { if scope { url.stopAccessingSecurityScopedResource() } }
                        guard OriginalRecovery.safeFile(url), let data = try? ShotRaster.load(url) else {
                            self.message = "请先下载原图，并确认图片小于 64 MB"; return
                        }
                        self.attachImageData(data, id: id)
                    }
                }
            } else if ShotClipboard.representsFile(types) {
                message = "未收到原图，请先存到访达再拖入"
            } else if let type = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .image) == true }) {
                accepted = true
                provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                    Task { @MainActor in
                        guard let data else { self.message = "无法读取拖入的图片"; return }
                        self.attachImageData(data, id: id)
                    }
                }
            }
        }
        return accepted
    }
    func enqueueAutomatic(force:Bool = false, now:Date = Date()) {
        guard let connection, connection.automatic, connection.libraryVerified, !busy, syncReadable else { return }
        let dirty = records.filter {
            $0.needsUpload && $0.remoteConflict == nil && (force || (now.timeIntervalSince($0.modifiedAt) > 3 && retrySchedule.ready($0.id,now:now)))
        }
        enqueue(dirty.map(\.id), automaticRequest:true)
    }
    func enqueue(_ ids:[String], automaticRequest:Bool = false) {
        guard !ids.isEmpty, !automaticRequest || connection?.automatic == true else { return }
        let requested = Set(ids)
        let eligible = Set(records.filter {
            requested.contains($0.id) && $0.remoteConflict == nil && $0.needsUpload
        }.map(\.id))
        guard !eligible.isEmpty else {
            if !automaticRequest { message = "没有需要提交的非空笔记，请先处理版本差异" }
            return
        }
        let previous = records
        for i in records.indices where eligible.contains(records[i].id) { records[i].wantsSync = true }
        guard persist() else { records = previous; return }
        for id in eligible {
            if automaticRequest {
                if !pending.contains(id) { automaticQueue[id] = connection?.automaticRevision }
            } else { automaticQueue[id] = nil }
            pending.insert(id)
        }
        guard !busy else { return }
        busy = true
        Task {
            while let id = pending.first {
                pending.remove(id)
                let revision = automaticQueue.removeValue(forKey:id)
                await sync(id,automaticRevision:revision)
            }
            busy = false
        }
    }
    static func validationError(_ note: TextNote) -> String? {
        if note.title.unicodeScalars.count > 512 { return "标题最多 512 个字符" }
        if note.tags.unicodeScalars.count > 4000 { return "标签最多 4000 个字符" }
        if note.sourceURL.unicodeScalars.count > 2048 { return "来源链接最多 2048 个字符" }
        if note.markdown.unicodeScalars.count > 500000 || note.markdown.utf8.count > 1024 * 1024 { return "正文最多 500000 个字符、1 MB" }
        return nil
    }
    static func attachmentDigests(_ markdown: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"!\[[^\]]*\]\(/api/zhuazhua/image/([a-f0-9]{64})\)"#) else { return [] }
        let ns = markdown as NSString
        var result: [String] = []
        for match in regex.matches(in: markdown, range: NSRange(location: 0, length: ns.length)) {
            let digest = ns.substring(with: match.range(at: 1))
            if !result.contains(digest) { result.append(digest) }
        }
        return result
    }
    private func recordEvent(_ name: String, outcome: String = "success", durationMs: Int = 0, errorCode: String = "none") {
        if telemetryEnabled { NoteEvents.shared.record(name, outcome: outcome, durationMs: durationMs, errorCode: errorCode) }
    }
    func sync(_ id: String, automaticRevision:Int? = nil) async {
        func allowed() -> Bool {
            guard let revision = automaticRevision else { return true }
            guard let connection else { return false }
            return connection.allowsAutomatic(revision) && connection.libraryVerified && connection.sessionConnected
        }
        func authorized(_ endpoint:URL) async throws -> URLRequest {
            if let connection {
                return try await connection.authorizedRequest(endpoint,websiteOnly:automaticRevision != nil)
            }
            guard let credentialURL else { throw CaptureFailure(message:"笔记同步尚未连接") }
            let token = try String(contentsOf:credentialURL,encoding:.utf8).trimmingCharacters(in:.whitespacesAndNewlines)
            return try CaptureAuthorization.request(endpoint,token:token,cookies:[])
        }
        guard allowed(), let note = records.first(where:{ $0.id == id }), note.needsUpload,
              note.remoteConflict == nil, persist() else { return }
        let started = Date(); var errorCode = "unknown"
        do {
            if let validation = Self.validationError(note) { errorCode = "validation"; throw CaptureFailure(message: validation) }
            for digest in note.attachments {
                guard allowed(), records.first(where:{ $0.id == id })?.modifiedAt == note.modifiedAt else { return }
                let record = attachmentSource?(digest)
                if record?.vaultSyncedAt != nil { continue }
                let file = attachmentURL(digest)
                let directory = ledger.url.deletingLastPathComponent()
                do {
                    _ = try await Task.detached(priority:.utility) {
                        try OriginalAudit.ensureAttachment(file,digest:digest,directory:directory) {
                            guard let record, record.id == digest, record.belongs(to:directory) else { throw CocoaError(.fileNoSuchFile) }
                            return try record.verifiedImage()
                        }
                    }.value
                } catch { throw CaptureFailure(message:"本地附件缺失或无法校验，请重新插入原图") }
                guard allowed(), records.first(where:{ $0.id == id })?.modifiedAt == note.modifiedAt else { return }
                let request = try await authorized(URL(string:"https://qiuyiwu.com/api/zhuazhua/captures")!)
                try await VaultSync.syncAttachment(digest,file:file,request:request,transport:session,connection:connection) {
                    allowed() && self.records.first(where:{ $0.id == id })?.modifiedAt == note.modifiedAt
                }
            }
            let f = ISO8601DateFormatter()
            let payload: [String: Any] = ["id":note.id,"title":note.title,"markdown":note.markdown,"tags":note.tags,"sourceURL":note.sourceURL,"collectedAt":f.string(from:note.collectedAt),"modifiedAt":f.string(from:note.modifiedAt),"attachments":note.attachments,"version":note.version]
            let endpoint = URL(string:"https://qiuyiwu.com/api/zhuazhua/notes")!
            var req = try await authorized(endpoint)
            guard allowed(), records.first(where:{ $0.id == id })?.modifiedAt == note.modifiedAt else { return }
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField:"Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)
            message = "正在同步笔记…"
            let (data, response) = try await session.data(for:req)
            try connection?.checkAuthorization(response,request:req)
            let json = (try? JSONSerialization.jsonObject(with:data)) as? [String:Any]
            if (response as? HTTPURLResponse)?.statusCode == 409 { errorCode = "conflict"; throw CaptureFailure(message:"网站已有其他版本；本地草稿保留。请在网站核对，或复制为新笔记后同步") }
            guard (response as? HTTPURLResponse)?.statusCode == 200, json?["ok"] as? Bool == true,
                  let result = json?["note"] as? [String:Any], result["id"] as? String == note.id, let version = result["version"] as? Int, version > note.version,
                  result["markdown"] as? String == note.markdown,
                  result["title"] as? String == note.title,
                  result["tags"] as? String == note.tags,
                  result["sourceURL"] as? String == note.sourceURL,
                  result["attachments"] as? [String] == note.attachments else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                errorCode = status == 401 ? "unauthorized" : status == 400 ? "validation" : "unknown"
                throw CaptureFailure(message: json?["error"] as? String ?? "同步未完成，请检查连接后重试")
            }
            if let i = records.firstIndex(where: {$0.id == id}) {
                guard records[i].version == note.version, records[i].remoteConflict == nil else { return }
                records[i].version = version; records[i].syncedAt = records[i].modifiedAt == note.modifiedAt ? Date() : nil; records[i].error = nil
                retrySchedule.clear(id)
                if records[i].syncedAt != nil { records[i].wantsSync = false }
                guard persist() else {
                    records[i].syncedAt = nil; records[i].wantsSync = true
                    records[i].error = "云端已接收，但本地同步状态写入失败，请重试"
                    message = records[i].error!; return
                }
                message = records[i].syncedAt == nil ? "已有新修改留在本机，请再次保存并同步" : "已同步到知行档案收件箱"
            }
            recordEvent("note_sync_completed", durationMs: Int(Date().timeIntervalSince(started) * 1000))
        } catch is CancellationError {
            message = "同步已暂停，草稿仍保留在本机"
        } catch {
            if let i = records.firstIndex(where: {$0.id == id}), records[i].modifiedAt == note.modifiedAt {
                records[i].error = error.localizedDescription
                retrySchedule.failed(id)
                guard persist() else { return }
            }
            message = "同步失败，草稿保留：" + error.localizedDescription; recordEvent("note_sync_failed", outcome: "failure", durationMs: Int(Date().timeIntervalSince(started) * 1000), errorCode: (error as NSError).domain == NSURLErrorDomain ? "network" : errorCode)
        }
    }
}

struct NotesView: View {
    @ObservedObject var model: Notes
    @State private var comparing: TextNote?
    var body: some View {
        VStack(spacing:0) {
            if model.unsavedChanges {
                HStack {
                    Label("有笔记未写入磁盘",systemImage:"exclamationmark.triangle").foregroundStyle(.orange)
                    Text(model.message).font(.caption).lineLimit(3).textSelection(.enabled)
                    Spacer()
                    Button("重试保存") { if model.persist() { model.message = "笔记已保存到本机" } }
                    Button("导出副本…") { model.rescueDrafts() }
                }.padding(12)
                Divider()
            }
        HStack(spacing: 0) {
            VStack {
                HStack { Button("新建") { model.create() }; Button("导入") { model.choose() } }
                TextField("搜索本地笔记", text: $model.search)
                    .task(id: model.search) {
                        let start = Date()
                        try? await Task.sleep(for: .milliseconds(450))
                        guard !Task.isCancelled, !model.search.isEmpty else { return }
                        let count = model.records.filter { ($0.title + $0.markdown + $0.tags).localizedCaseInsensitiveContains(model.search) }.count
                        NoteEvents.shared.record("search_completed", durationMs: Int(Date().timeIntervalSince(start) * 1000), count: count)
                    }
                List(selection: $model.selected) {
                    ForEach(model.records.filter { ($0.deletedAt != nil) == model.showingTrash && (model.search.isEmpty || ($0.title + $0.markdown + $0.tags).localizedCaseInsensitiveContains(model.search)) }) { n in
                        VStack(alignment: .leading) { Text(n.title.isEmpty ? "未命名笔记" : n.title).lineLimit(1); Text(n.remoteConflict != nil ? "需要核对版本" : (n.error != nil ? "同步待重试" : (n.syncedAt == nil ? "本地草稿" : "已入档"))).font(.caption).foregroundStyle(.secondary) }.tag(n.id)
                            .contextMenu { Button(model.showingTrash ? "恢复笔记" : "移入回收站") { model.setTrashed(n.id, trashed: !model.showingTrash) }.disabled(model.busy) }
                    }
                }
                Toggle("回收站", isOn: $model.showingTrash).onChange(of: model.showingTrash) { _, show in
                    if let id = model.selected, let n = model.records.first(where:{ $0.id == id }),
                       (n.deletedAt != nil) != show { model.selected = nil }
                }
                Text("开启个人库同步后，移入和恢复也会同步。").font(.caption).foregroundStyle(.secondary)
                let pendingIDs = model.records.filter { $0.wantsSync && $0.needsUpload && $0.remoteConflict == nil }.map(\.id)
                Button("重试待提交笔记") { model.enqueue(pendingIDs) }.disabled(model.busy || pendingIDs.isEmpty)
            }.padding(12).frame(width: 180)
            Divider()
            if let id = model.selected, let n = model.records.first(where: {$0.id == id}) {
                VStack(alignment: .leading, spacing: 10) {
                    TextField("笔记标题（可选）", text: field(n, \.title)).font(.title2).disabled(n.deletedAt != nil)
                    HStack { TextField("标签", text: field(n, \.tags)); TextField("来源链接（可选）", text: field(n, \.sourceURL)) }.disabled(n.deletedAt != nil)
                    HStack {
                        Button("插入剪贴板图片") { model.addImage(id:id) }.disabled(n.deletedAt != nil)
                        Button("复制为新笔记") { model.duplicate(n) }
                        Button(n.deletedAt == nil ? "移入回收站" : "恢复笔记") { model.setTrashed(id, trashed: n.deletedAt == nil) }.disabled(model.busy)
                        Spacer()
                        Button(model.busy ? "同步中…" : "保存并同步") { model.enqueue([id]) }.disabled(model.busy || !n.needsUpload || n.remoteConflict != nil).keyboardShortcut("s", modifiers:.command)
                    }
                    if n.remoteConflict != nil {
                        HStack {
                            Label("云端也有修改，已暂停提交这篇笔记",systemImage:"arrow.triangle.branch")
                            Spacer()
                            Button("核对版本…") { comparing = n }
                        }.foregroundStyle(.orange)
                    }
                    HSplitView {
                        VStack(alignment:.leading) { Text("Markdown 原文").font(.caption); TextEditor(text:field(n, \.markdown)).font(.system(.body,design:.monospaced)) }.frame(minWidth:230)
                        VStack(alignment:.leading) { Text("预览 · 可拖入图片").font(.caption); MarkdownNotePreview(markdown:n.markdown).onDrop(of: [UTType.image, UTType.fileURL], isTargeted: nil) { providers in model.dropImages(providers, id: id) } }.frame(minWidth:230)
                    }
                    .disabled(n.deletedAt != nil)
                    Text(model.message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }.padding(18)
            } else { VStack { Text("把文字也收进爪爪").font(.title2); Button("新建图文笔记") { model.create() }; Button("粘贴剪贴板文字") { model.pasteText() } }.frame(maxWidth:.infinity,maxHeight:.infinity) }
        }
        }.sheet(item:$comparing) { row in
            if let remote = row.remoteConflict {
                CompareVersions(title:"笔记有两份修改",local:[row.title,row.tags,row.sourceURL,row.markdown],
                                cloud:[remote.title,remote.tags,remote.sourceURL,remote.markdown],
                                labels:["标题","标签","来源","正文"],
                                explanation:"云端版本保留原来的笔记编号，本机修改另存为新笔记。开启同步后，新笔记也会上传。") {
                    Button("保留两份笔记") { if model.separateVersions(row) { comparing = nil } }
                        .disabled(model.busy || !model.records.contains(row))
                }
            }
        }
    }
    private func field(_ note: TextNote, _ key: WritableKeyPath<TextNote,String>) -> Binding<String> {
        Binding(get: { model.records.first(where: {$0.id == note.id})?[keyPath:key] ?? "" }, set: { value in
            guard var current = model.records.first(where: {$0.id == note.id}) else { return }
            current[keyPath:key] = value
            if let error = Notes.validationError(current) { model.message = error; return }
            model.edit(current)
        })
    }
}

/// A deliberately small native Markdown renderer: never executes HTML or fetches remote images.
struct NoteBlock: Identifiable, Equatable {
    enum Kind: Equatable { case paragraph, heading(Int), code, quote, list(String), image(String), rule, table([[String]]) }
    var id: Int
    var kind: Kind
    var text: String
    static func parse(_ source: String) -> [NoteBlock] {
        var blocks: [NoteBlock] = []; var code: [String] = []; var fence: String?
        func add(_ kind: Kind, _ text: String) { blocks.append(NoteBlock(id: blocks.count, kind: kind, text: text)) }
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var index = 0
        while index < lines.count {
            let line = lines[index]; index += 1
            if fence == nil, index < lines.count, line.contains("|"), Self.isTableDivider(lines[index]) {
                let header = Self.cells(line)
                if header.count == Self.cells(lines[index]).count {
                    var rows = [header]; index += 1
                    while index < lines.count, lines[index].contains("|"), !lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                        let cells = Self.cells(lines[index]); rows.append(Array((cells + Array(repeating: "", count: header.count)).prefix(header.count))); index += 1
                    }
                    add(.table(rows), ""); continue
                }
            }
            if let marker = fence {
                if line.hasPrefix(marker) { add(.code, code.joined(separator: "\n")); code = []; fence = nil }
                else { code.append(line) }
                continue
            }
            if line.hasPrefix("```") || line.hasPrefix("~~~") { fence = String(line.prefix(3)); continue }
            if let digest = MarkdownNotePreview.imageDigest(line), line.trimmingCharacters(in: .whitespaces).hasPrefix("![") { add(.image(digest), line); continue }
            if ["---", "***", "___"].contains(line.trimmingCharacters(in: .whitespaces)) { add(.rule, ""); continue }
            let hashes = line.prefix(while: { $0 == "#" }).count
            if (1...6).contains(hashes), line.dropFirst(hashes).hasPrefix(" ") { add(.heading(hashes), String(line.dropFirst(hashes + 1))); continue }
            if line.hasPrefix("> ") { add(.quote, String(line.dropFirst(2))); continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") { add(.list("•"), String(trimmed.dropFirst(2))); continue }
            let numbers = trimmed.prefix(while: { $0.isNumber })
            if !numbers.isEmpty, trimmed.dropFirst(numbers.count).hasPrefix(". ") { add(.list(String(numbers) + "."), String(trimmed.dropFirst(numbers.count + 2))); continue }
            if !line.isEmpty { add(.paragraph, line) }
        }
        if fence != nil { add(.code, code.joined(separator: "\n")) }
        return blocks
    }
    static func cells(_ line: String) -> [String] {
        var text = line.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("|") { text.removeFirst() }; if text.hasSuffix("|") { text.removeLast() }
        var result: [String] = [], cell = "", escaped = false, inCode = false
        for ch in text {
            if escaped { cell.append(ch); escaped = false; continue }
            if ch == "\\" { escaped = true; continue }
            if ch == "`" { inCode.toggle() }
            if ch == "|" && !inCode { result.append(cell.trimmingCharacters(in: .whitespaces)); cell = "" } else { cell.append(ch) }
        }
        if escaped { cell.append("\\") }
        result.append(cell.trimmingCharacters(in: .whitespaces)); return result
    }
    static func isTableDivider(_ line: String) -> Bool {
        let parts = cells(line)
        return line.contains("|") && parts.allSatisfy { $0.range(of: "^:?-{3,}:?$", options: .regularExpression) != nil }
    }
}
private struct NoteImagePreview:View {
    let digest:String
    @ObservedObject private var images = WebsiteCapture.shared
    var body:some View {
        let attachment = Notes.localAttachment(digest)
        let row = images.records.first { $0.id == digest }
        if Merge.valid(digest), let row, row.originalAvailable {
            DeskImage(path:row.file,pixels:1500,digest:digest)
        } else if Merge.valid(digest), OriginalLocation.regularFile(attachment) {
            DeskImage(path:attachment.path,pixels:1500,digest:digest)
        } else {
            Label("本机暂无这张附件图片",systemImage:"photo").foregroundStyle(.secondary)
        }
    }
}

struct MarkdownNotePreview: View {
    let markdown: String
    var body: some View {
        ScrollView {
            LazyVStack(alignment:.leading,spacing:18) {
                ForEach(NoteBlock.parse(markdown)) { block in
                    switch block.kind {
                    case .heading(let depth):
                        Text(Self.inline(block.text)).font(.system(size: depth == 1 ? 28 : depth == 2 ? 23 : 19, weight: .semibold)).padding(.top, 12).textSelection(.enabled)
                    case .code:
                        Text(block.text).font(.system(.body,design:.monospaced)).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading).padding(10).background(.quaternary,in:RoundedRectangle(cornerRadius:6))
                    case .quote:
                        HStack(alignment:.top) { Rectangle().fill(.secondary).frame(width:3); Text(Self.inline(block.text)).italic().textSelection(.enabled) }.fixedSize(horizontal:false,vertical:true)
                    case .list(let marker):
                        HStack(alignment:.top) { Text(marker).frame(minWidth:18,alignment:.trailing); Text(Self.inline(block.text)).textSelection(.enabled) }
                    case .image(let digest):
                        NoteImagePreview(digest:digest)
                    case .table(let rows):
                        ScrollView(.horizontal) {
                            Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
                                ForEach(rows.indices, id: \.self) { row in
                                    GridRow {
                                        ForEach(rows[row].indices, id: \.self) { column in
                                            Text(Self.inline(rows[row][column]))
                                                .font(.system(size: 14, weight: row == 0 ? .semibold : .regular))
                                                .lineSpacing(5).textSelection(.enabled)
                                                .fixedSize(horizontal: false, vertical: true)
                                                .frame(width: rows[row].count <= 2 ? 230 : 180, alignment: .topLeading)
                                                .padding(12)
                                                .frame(maxHeight: .infinity, alignment: .topLeading)
                                                .background(row == 0 ? Color.accentColor.opacity(0.09) : row.isMultiple(of: 2) ? Color.primary.opacity(0.025) : Color.clear)
                                                .overlay(Rectangle().stroke(Color.primary.opacity(0.09), lineWidth: 0.5))
                                        }
                                    }
                                }
                            }.clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    case .rule: Divider().padding(.vertical, 6)
                    case .paragraph: Text(Self.inline(block.text)).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)
                    }
                }
            }.font(.system(size: 16)).lineSpacing(7).padding(28).frame(maxWidth: 860, alignment: .leading).frame(maxWidth:.infinity,alignment:.center)
        }.background(Color(nsColor:.textBackgroundColor))
    }
    static func imageDigest(_ text:String) -> String? {
        guard let range = text.range(of:"/api/zhuazhua/image/"), let end = text[range.upperBound...].firstIndex(of:")") else { return nil }
        let value = String(text[range.upperBound..<end]); return value.count == 64 && value.allSatisfy({$0.isHexDigit}) ? value : nil
    }
    static func inline(_ text:String) -> AttributedString {
        // Accept pasted strong spans with whitespace next to their delimiters.
        // Tokenize code and escaped characters first so their asterisks stay literal.
        let pattern = #"(`+)[\s\S]*?\1|\\.|(?<!\*)\*\*(?!\*)([^\n]*?\S[ \t]*)\*\*(?!\*)"#
        let regex = try! NSRegularExpression(pattern: pattern)
        let source = text as NSString
        var result = AttributedString()
        var cursor = 0
        func parsed(_ value: String) -> AttributedString {
            (try? AttributedString(markdown: value, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(value)
        }
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            result.append(parsed(source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))))
            if match.range(at: 2).location != NSNotFound {
                var strong = parsed(source.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces))
                for run in strong.runs {
                    var intent = run.inlinePresentationIntent ?? []
                    intent.insert(.stronglyEmphasized)
                    strong[run.range].inlinePresentationIntent = intent
                }
                result.append(strong)
            } else {
                result.append(parsed(source.substring(with: match.range)))
            }
            cursor = NSMaxRange(match.range)
        }
        result.append(parsed(source.substring(from: cursor)))
        for run in result.runs { if run.link != nil { result[run.range].link = nil } }
        return result
    }
}

@MainActor
final class NoteEvents: ObservableObject {
    static let shared = NoteEvents()
    @Published var enabled = UserDefaults.standard.bool(forKey:"experienceMetrics") { didSet { UserDefaults.standard.set(enabled,forKey:"experienceMetrics") } }
    private let allowed: Set<String> = ["note_editor_opened","note_imported","note_sync_completed","note_sync_failed","search_completed"]
    private let session = URLSession(configuration: .ephemeral, delegate: CaptureRedirects(), delegateQueue: nil)
    func record(_ name:String, outcome: String = "success", durationMs: Int = 0, count: Int = 1, errorCode: String = "none") {
        guard enabled, allowed.contains(name), ["success", "failure", "cancelled"].contains(outcome) else { return }
        // Strict, content-free event schema: never include note IDs, content, paths, URLs or search text.
        Task {
            guard enabled, let token = try? String(contentsOf: VaultSync.tokenURL, encoding:.utf8).trimmingCharacters(in:.whitespacesAndNewlines), !token.isEmpty else { return }
            var request = URLRequest(url:URL(string:"https://qiuyiwu.com/api/zhuazhua/events")!)
            request.httpMethod = "POST"; request.timeoutInterval = 8
            request.setValue("Bearer " + token, forHTTPHeaderField:"Authorization")
            request.setValue("application/json", forHTTPHeaderField:"Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject:["event":name,"source":"desktop","outcome":outcome,"count":max(0,min(count,1000)),"durationMs":max(0,min(durationMs,600000)),"errorCode":["none","network","validation","conflict","unauthorized","unknown"].contains(errorCode) ? errorCode : "unknown"])
            // Best effort, no local queue, no retries: telemetry must not block saving notes.
            _ = try? await session.data(for:request)
        }
    }
}
