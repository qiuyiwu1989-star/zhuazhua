import AppKit
import Darwin
import SwiftUI
import WebKit
import CryptoKit

struct CaptureFolder: Codable, Identifiable {
    let id: String
    let name: String
    var depth: Int?
}
struct CaptureRecord: Codable, Identifiable, Equatable {
    var id: String
    var source: String
    var file: String
    var name: String
    var created: Date
    var note = ""
    var tags = ""
    var folder = ""
    var folderName = ""
    var state = "已收集"
    var digest: String?
    var noteDigest: String?
    var error: String?
    var organizedAt: [Date]?
    var ocrText: String?
    var ocrError: String?
    var vaultSyncedAt: Date?
    var shotOrigin: ShotOrigin?
    var remoteStamp: String?
    var vaultError: String?
    var remoteConflict: RemoteLibrary.Picture?
    var previousMetadata: PictureMetadata?

    var canRetryWorkspace: Bool { state == "待重试" && originalAvailable }
    var workspaceStatus: String {
        if state == "已保存" { return state }
        return originalAvailable ? state : "需先找回原图"
    }
}
struct CaptureFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// Requests use only cookies belonging to the fixed first-party HTTPS origin.
// A login redirect is an error, never an upload success or a credential handoff.
final class CaptureRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
final class WebsiteCapture: ObservableObject {
    static let shared = WebsiteCapture()
    static let base = URL(string: "https://qiuyiwu.com")!
    nonisolated static let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("QiuyiwuCapture", isDirectory: true)
    @Published var recognizing = Set<String>()
    private var ocrEnabled = false
    @Published var records: [CaptureRecord] = []
    @Published var folders: [CaptureFolder] = []
    @Published var message = "图片已在本地保留；可同步到知行档案收件箱"
    @Published var working = false
    @Published var page = 1
    @Published var selection: String?
    @Published var recordFilter: CaptureFilter = .all
    @Published var recordSearch = ""
    @Published var unavailableFolders = Set<URL>()
    func reportFolder(_ folder:URL,available:Bool) {
        if available { unavailableFolders.remove(folder) } else { unavailableFolders.insert(folder) }
    }
    @Published var pictureDrafts: [String: PictureDraft] = [:]
    @Published var selectedFolder: String {
        didSet { preferences.set(selectedFolder, forKey: "captureFolder") }
    }
    @Published var automatic: Bool {
        didSet { preferences.set(automatic, forKey: "captureAutomatic") }
    }
    var workspaceRetries: [CaptureRecord] { records.filter(\.canRetryWorkspace) }
    func workspaceName(for row: CaptureRecord) -> String {
        let target = row.folder.isEmpty ? selectedFolder : row.folder
        if let folder = folders.first(where:{ $0.id == target }) { return folder.name }
        if !row.folderName.isEmpty && row.folderName != row.folder { return row.folderName }
        return target.isEmpty ? "" : "已选工作区"
    }
    var onSettings: (() -> Void)?
    private var active = Set<String>()
    let storage: URL
    @Published var auditReport:OriginalAudit.Report?
    @Published var auditProgress:Int?
    let backup = BackupController()
    var auditTask:Task<Void,Never>?
    var auditID:UUID?
    private let preferences: UserDefaults
    private let suppliedSession: URLSession?
    private let cookiesProvider: () async -> [HTTPCookie]
    private var ledgerReadable = true
    private var usesProductionLibrary: Bool {
        storage.standardizedFileURL.path == Self.directory.standardizedFileURL.path
    }
    private let redirects = CaptureRedirects()
    private lazy var session: URLSession = {
        if let suppliedSession { return suppliedSession }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 180
        config.httpCookieStorage = nil
        return URLSession(configuration: config, delegate: redirects, delegateQueue: nil)
    }()
    private let ledger: LocalLedger
    var syncReadable: Bool { ledgerReadable }
    init(storage: URL = WebsiteCapture.directory, preferences: UserDefaults = .standard,
         session: URLSession? = nil,
         cookies: @escaping () async -> [HTTPCookie] = { await WKWebsiteDataStore.default().httpCookieStore.allCookies() }) {
        self.ledger = LocalLedger(storage.appendingPathComponent("captures.json"))
        self.storage = storage; self.preferences = preferences; self.suppliedSession = session; self.cookiesProvider = cookies
        selectedFolder = preferences.string(forKey: "captureFolder") ?? ""
        automatic = preferences.bool(forKey: "captureAutomatic")
        do {
            try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
            if let saved = try ledger.load([CaptureRecord].self) {
                guard Set(saved.map(\.id)).count == saved.count, saved.allSatisfy({ Merge.valid($0.id) }) else { throw CocoaError(.fileReadCorruptFile) }
                records = saved.map { $0.relocated(to:storage) }
                for i in records.indices where records[i].state == "待保存" { records[i].state = "已收集" }
                for i in records.indices where records[i].state == "正在上传" {
                    records[i].state = "待重试"
                    records[i].error = "上次上传中断，原件已保留"
                }
            }
        } catch { ledgerReadable = false; message = "读取本地采集记录失败：\(error.localizedDescription)" }
    }
    func loadRestoredRecords() throws {
        guard records.isEmpty, pictureDrafts.isEmpty, let items = try ledger.load([CaptureRecord].self),
              Set(items.map(\.id)).count == items.count else { throw CocoaError(.fileReadCorruptFile) }
        let rebound = items.map { item in
            var next = item
            next.file = storage.appendingPathComponent(item.file).path
            next.source = next.file
            return next
        }
        guard rebound.allSatisfy({ $0.belongs(to:storage) }) else { throw CocoaError(.fileReadCorruptFile) }
        records = rebound
        auditReport = nil
        if ocrEnabled {
            for image in records where image.ocrText == nil && image.originalAvailable { recognize(image.id) }
        }
    }
    func startOCR() {
        Task { await LibrarySync.shared.run() }
        ocrEnabled = true
        for record in records where record.ocrText == nil && record.originalAvailable { recognize(record.id) }
        if VaultSync.shared.connected && VaultSync.shared.automatic {
            VaultSync.shared.enqueue(records.filter { $0.ocrText != nil && $0.readyForSync }.map(\.id), model:self,automaticRequest:true)
        }
    }
    func recognize(_ id: String) {
        guard ledgerReadable, !recognizing.contains(id), let record = records.first(where: { $0.id == id }), record.originalAvailable else { return }
        recognizing.insert(id)
        Task {
            defer {
                recognizing.remove(id)
                if usesProductionLibrary && VaultSync.shared.automatic { VaultSync.shared.enqueue([id], model:self,automaticRequest:true) }
            }
            do {
                let bytes = try await Task.detached(priority:.utility) { try record.verifiedImage() }.value
                let text = try await CaptureOCR.shared.recognize(data: bytes)
                guard let i = records.firstIndex(where: { $0.id == id }) else { return }
                guard records[i].ocrText == record.ocrText else { return }
                let before = records[i]
                if (records[i].ocrText ?? "") != text { records[i].vaultSyncedAt = nil }
                records[i].ocrText = text
                records[i].ocrError = nil
                do { try persist() } catch { records[i] = before; throw error }
            } catch {
                if let i = records.firstIndex(where: { $0.id == id }) {
                    records[i].ocrError = error.localizedDescription
                    try? persist()
                }
                message = "文字识别失败，可右键图片重试：\(error.localizedDescription)"
            }
        }
    }
    func ocrStatus(_ record: CaptureRecord) -> String {
        if recognizing.contains(record.id) { return "正在识别文字…" }
        if record.ocrError != nil { return "识别失败 · 右键重试" }
        guard let text = record.ocrText else { return "等待识别" }
        return text.isEmpty ? "未识别到文字" : "文字可搜索"
    }
    func persist() throws {
        guard ledgerReadable else { throw CaptureFailure(message: "本地记录无法读取，已停止写入以保护原记录") }
        try ledger.save(records)
    }
    @discardableResult
    func stage(_ url: URL, name: String? = nil, allowAutomatic: Bool = true, origin: ShotOrigin? = nil) -> String? {
        do {
            guard !ShotStorage.standard.owns(url), !isRecording(url),
                  !ShotStorage.isLocalClipboardFile(url)
            else { throw CaptureFailure(message:"此文件仅保留在本机") }
            let bytes = try ShotRaster.load(url)
            guard (try? ShotRaster.image(bytes)) != nil else { throw ShotRaster.invalid }
            return try store(bytes,source:url,name:name ?? url.lastPathComponent,
                             origin:origin,allowAutomatic:allowAutomatic).id
        } catch { message = "本机保存失败 · " + error.localizedDescription; return nil }
    }

    func store(_ bytes: Data, source: URL?, name: String, origin: ShotOrigin?, allowAutomatic: Bool) throws -> CaptureRecord {
        guard ledgerReadable else { throw CaptureFailure(message:"本地记录无法读取，已停止写入") }
        guard !bytes.isEmpty, bytes.count <= ShotRaster.limit else { throw ShotRaster.invalid }
        let id = ShotRaster.digest(bytes)
        if let old = records.first(where: { $0.id == id }) {
            let target = URL(fileURLWithPath:old.file)
            if FileManager.default.fileExists(atPath:target.path) {
                guard old.originalAvailable, try ShotRaster.load(target) == bytes else {
                    throw CaptureFailure(message:"原图校验不一致，已保留现有文件")
                }
            } else {
                guard old.belongs(to:storage) else { throw ShotRaster.invalid }
                try ShotStorage.create(bytes,at:target)
                if let i = records.firstIndex(where:{ $0.id == id }), old.vaultError != nil {
                    records[i].vaultError = nil
                    do { try persist() } catch { records[i] = old; throw error }
                }
                if ocrEnabled && old.ocrText == nil { recognize(id) }
                objectWillChange.send()
            }
            return records.first(where:{ $0.id == id }) ?? old
        }
        let ext = OriginalLocation.safeExtension(source?.pathExtension, bytes: bytes)
        let local = storage.appendingPathComponent(id).appendingPathExtension(ext)
        if FileManager.default.fileExists(atPath:local.path) {
            guard OriginalLocation.regularFile(local), try ShotRaster.load(local) == bytes else { throw CaptureFailure(message:"同名文件校验失败，已保留原件") }
        } else { try ShotStorage.create(bytes,at:local) }
        let row = CaptureRecord(id:id, source:source?.path ?? local.path, file:local.path,
                                name:name, created:origin?.captured ?? Date(), shotOrigin:origin)
        records.insert(row,at:0)
        do { try persist() } catch { records.removeFirst(); throw error }
        if ocrEnabled { recognize(id) }
        else if allowAutomatic && usesProductionLibrary && VaultSync.shared.automatic { VaultSync.shared.enqueue([id],model:self,automaticRequest:true) }
        if allowAutomatic && automatic && !selectedFolder.isEmpty { Task { await save(id) } }
        return row
    }
    @discardableResult
    func edit(_ id: String, note: String, tags: String) -> Bool {
        guard let i = records.firstIndex(where: { $0.id == id }), !active.contains(id) else { return false }
        guard records[i].note != note || records[i].tags != tags else { return true }
        let previous = records[i]
        if records[i].state != "已保存" { records[i].noteDigest = nil }
        records[i].vaultSyncedAt = nil
        records[i].note = note; records[i].tags = tags
        records[i].organizedAt = (records[i].organizedAt ?? []) + [Date()]
        do { try persist(); if usesProductionLibrary && VaultSync.shared.automatic { VaultSync.shared.enqueue([id], model:self,automaticRequest:true) }; return true } catch { records[i] = previous; message = "保存备注失败：\(error.localizedDescription)"; return false }
    }
    /// Recover only the exact original. Never bind an unrelated image to another
    /// record, and never overwrite a file that reappeared during recovery.
    func repair(_ id:String,from url:URL) throws {
        guard ledgerReadable, let row = records.first(where:{ $0.id == id }), !row.originalAvailable,
              OriginalRecovery.safeFile(url) else { throw CaptureFailure(message:"无法替换此原图") }
        let bytes = try ShotRaster.load(url)
        guard ShotRaster.digest(bytes) == id, (try? ShotRaster.image(bytes)) != nil else {
            throw CaptureFailure(message:"文件与原图不一致，记录保持不变")
        }
        guard row.belongs(to:storage) else { throw CaptureFailure(message:"原图位置异常，已停止恢复") }
        let occupied = URL(fileURLWithPath:row.file)
        var info = stat()
        if lstat(occupied.path,&info) == 0 {
            // Never overwrite or move a mismatched or unreadable file, including a symlink.
            let ext = OriginalLocation.safeExtension(occupied.pathExtension,bytes:bytes)
            let target = storage.appendingPathComponent(id+".recovered-"+UUID().uuidString+"."+ext)
            try ShotStorage.create(bytes,at:target)
            try updateRecord(id) { record in
                if record.source == record.file { record.source = target.path }
                record.file = target.path
                record.vaultError = nil
            }
            if ocrEnabled && row.ocrText == nil { recognize(id) }
        } else {
            guard errno == ENOENT else { throw CocoaError(.fileReadNoPermission) }
            _ = try store(bytes,source:url,name:row.name,origin:row.shotOrigin,allowAutomatic:false)
        }
        auditReport = nil
        if ocrEnabled && usesProductionLibrary && VaultSync.shared.automatic && !recognizing.contains(id) {
            VaultSync.shared.enqueue([id],model:self,automaticRequest:true)
        }
    }
    func locate(_ id:String) {
        let panel = NSOpenPanel()
        panel.prompt = "验证并恢复"
        panel.message = "选择与旧记录完全一致的原图。文件不匹配时不会修改记录。"
        panel.allowedContentTypes = [.image]
        panel.begin { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            do { try self.repair(id,from:url); self.message = "已找回原图" }
            catch { self.message = error.localizedDescription }
            HighlightUI.shared.notice(self.message)
        }
    }
    func status(_ url: URL) -> String? {
        guard let r = records.first(where: { $0.source == url.path || $0.file == url.path }) else { return nil }
        return VaultSync.shared.description(for:r)
    }
    func request(_ path: String, method: String = "GET", body: Data? = nil,
                 contentType: String = "application/json") async throws -> [String: Any] {
        let get = ["api/inside/whoami", "api/inside/mine/folders"]
        let post = ["api/inside/mine/folders","api/inside/mine/upload","api/inside/mine/place"]
        guard method == "GET" && get.contains(path) || method == "POST" && post.contains(path) else {
            throw CaptureFailure(message:"工作区地址无效，已停止请求")
        }
        let url = Self.base.appendingPathComponent(path)
        let firstParty = CaptureAuthorization.matchingCookies(await cookiesProvider(),for:url)
        guard !firstParty.isEmpty else { throw CaptureFailure(message:"请先在爪爪内登录网站，原件已保留") }
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if method == "GET" { req.timeoutInterval = 15 }
        req.httpMethod = method; req.httpBody = body
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        for (key, value) in HTTPCookie.requestHeaderFields(with: firstParty) { req.setValue(value, forHTTPHeaderField: key) }
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw CaptureFailure(message: "网站响应无效") }
        if [301,302,303,307,308,401,403].contains(http.statusCode) {
            throw CaptureFailure(message: "请先登录网站，或重新登录后重试")
        }
        guard (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CaptureFailure(message: "网站请求失败（HTTP \(http.statusCode)），本地原件已保留")
        }
        if json["ok"] as? Bool == false { throw CaptureFailure(message: json["error"] as? String ?? "网站未接受请求") }
        return json
    }
    func jsonRequest(_ path: String, _ value: [String: Any]) async throws -> [String: Any] {
        try await request(path, method: "POST", body: JSONSerialization.data(withJSONObject: value))
    }
    func signedInAccount() async -> String? {
        guard let result = try? await request("api/inside/whoami"),
              result["logged_in"] as? Bool == true, let user = result["user"] as? String else { return nil }
        let name = user.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 128, name.rangeOfCharacter(from:.controlCharacters) == nil else { return nil }
        return name
    }

    var canDisconnect:Bool { !working && active.isEmpty }
    func pauseWorkspace() {
        automatic = false
        folders = []
        selectedFolder = ""
        message = "已退出应用内网站登录，工作区自动保存已关闭"
    }

    func refreshFolders() async {
        working = true; defer { working = false }
        do {
            let result = try await request("api/inside/mine/folders")
            guard let rows = result["items"] as? [[String: Any]] else { throw CaptureFailure(message: "工作区列表格式不匹配") }
            folders = try JSONDecoder().decode([CaptureFolder].self, from: JSONSerialization.data(withJSONObject: rows))
            message = "已连接 · \(folders.count) 个工作区文件夹"
        } catch { message = error.localizedDescription }
    }
    func createFolder() async {
        working = true
        do {
            let result = try await jsonRequest("api/inside/mine/folders", ["name": "桌面采集", "parent": "root"])
            guard let folder = result["folder"] as? [String: Any], let id = folder["id"] as? String else {
                throw CaptureFailure(message: "创建工作区失败")
            }
            await refreshFolders(); selectedFolder = id
        } catch { message = error.localizedDescription }
        working = false
    }
    static func multipart(_ bytes: Data, filename: String, mime: String, boundary: String) -> Data {
        // ASCII filename avoids header injection; original names are kept locally.
        var data = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"owner\"\r\n\r\nunknown\r\n".utf8)
        data.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\nContent-Type: \(mime)\r\n\r\n".utf8))
        data.append(bytes); data.append(Data("\r\n--\(boundary)--\r\n".utf8)); return data
    }
    private func upload(_ bytes: Data, filename: String, mime: String) async throws -> String {
        let boundary = "Capture-" + UUID().uuidString
        let result = try await request("api/inside/mine/upload", method: "POST",
            body: Self.multipart(bytes, filename: filename, mime: mime, boundary: boundary),
            contentType: "multipart/form-data; boundary=\(boundary)")
        guard let files = result["files"] as? [[String: Any]], let first = files.first,
              first["ok"] as? Bool == true, let digest = first["digest"] as? String,
              digest.count == 64, digest.allSatisfy({ $0.isHexDigit }) else {
            throw CaptureFailure(message: "文件未保存到网站，请重试")
        }
        let expected = await Task.detached(priority:.utility) { ShotRaster.digest(bytes) }.value
        guard digest == expected else {
            throw CaptureFailure(message: "工作区返回的文件标识与原件不符，已停止保存")
        }
        return digest
    }
    func save(_ id: String) async {
        guard !active.contains(id), let start = records.first(where: { $0.id == id }), start.state != "已保存" else { return }
        guard start.originalAvailable else { message = "请先找回原图再保存到工作区"; return }
        let folderID = start.folder.isEmpty ? selectedFolder : start.folder
        guard !folderID.isEmpty else { message = "先在设置中选择保存工作区"; onSettings?(); return }
        active.insert(id); defer { active.remove(id) }
        func update(_ change: (inout CaptureRecord) -> Void) throws {
            guard let i = records.firstIndex(where: { $0.id == id }) else { return }
            let previous = records[i]
            change(&records[i])
            do { try persist() } catch { records[i] = previous; throw error }
        }
        do {
            try update { r in
                r.folder = folderID
                if let folder = folders.first(where: { $0.id == folderID }) { r.folderName = folder.name }
                else if r.folderName == folderID { r.folderName = "" }
                r.state = "正在上传"; r.error = nil
            }
            let bytes = try await Task.detached { try start.verifiedImage() }.value
            let ext = URL(fileURLWithPath: start.file).pathExtension
            let digest: String
            if let existing = start.digest, existing == id { digest = existing }
            else {
                digest = try await upload(bytes, filename: "capture-\(id.prefix(12)).\(ext)", mime: "application/octet-stream")
                try update { $0.digest = digest }
            }
            var digests = [digest]
            // Existing website API has no annotation field: preserve notes as a companion Markdown file.
            if !start.note.isEmpty || !start.tags.isEmpty {
                let noteDigest: String
                let md = "# 桌面采集备注\n\n图片标识：\(digest)\n\n采集时间：\(ISO8601DateFormatter().string(from: start.created))\n\n标签：\(start.tags)\n\n\(start.note)\n"
                let text = Data(md.utf8)
                if let existing = start.noteDigest, existing == ShotRaster.digest(text) { noteDigest = existing }
                else {
                    noteDigest = try await upload(text, filename: "capture-\(id.prefix(12))-note.md", mime: "text/markdown")
                    try update { $0.noteDigest = noteDigest }
                }
                digests.append(noteDigest)
            }
            let result = try await jsonRequest("api/inside/mine/place", ["digests": digests, "folder": folderID])
            guard result["ok"] as? Bool == true, (result["moved"] as? Int ?? 0) == digests.count else {
                throw CaptureFailure(message: "文件已上传，但归入工作区未完成，请重试")
            }
            try update { $0.state = "已保存"; $0.error = nil }
            message = "已保存到工作区，本地原件保留"
        } catch {
            try? update { $0.state = "待重试"; $0.error = error.localizedDescription }
            message = error.localizedDescription
        }
    }
    func openRemote(_ record: CaptureRecord) {
        guard let digest = record.digest else { return }
        // Reuses the protected original-file endpoint; no public share link is created.
        NSWorkspace.shared.open(Self.base.appendingPathComponent("api/inside/mine/\(digest)/raw"))
    }
}
