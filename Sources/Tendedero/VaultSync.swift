import AppKit
import CryptoKit
import SwiftUI
import WebKit

enum CaptureSyncState: Hashable {
    case local, queued, syncing, retry, synced, missing

    var label: String {
        switch self {
        case .local: "待同步"
        case .queued: "排队中"
        case .syncing: "正在同步"
        case .retry: "同步待重试"
        case .synced: "已同步到知行档案"
        case .missing: "原图缺失"
        }
    }
}

extension CaptureRecord {
    var originalAvailable:Bool {
        FileManager.default.fileExists(atPath:file) && !ShotStorage.standard.owns(URL(fileURLWithPath:file))
    }
    func verifiedImage() throws -> Data {
        guard originalAvailable else { throw CaptureFailure(message:"原图缺失，请在采集记录里找回文件") }
        let bytes = try ShotRaster.load(URL(fileURLWithPath:file))
        guard ShotRaster.digest(bytes) == id else { throw CaptureFailure(message:"原图已被改动，已停止上传") }
        return bytes
    }
    var requiresSync:Bool { vaultSyncedAt == nil || vaultError != nil }
    var readyForSync:Bool { requiresSync && originalAvailable }
}

/// In-memory delay for automatic retries. Manual retry remains immediate.
struct ImageRetrySchedule {
    struct Attempt { let count:Int; let date:Date }
    private var entries:[String:Attempt] = [:]
    mutating func failed(_ id:String,now:Date = Date()) {
        let n = min((entries[id]?.count ?? 0)+1,6)
        entries[id] = Attempt(count:n,date:now.addingTimeInterval(min(300,12*pow(2.0,Double(n-1)))))
    }
    mutating func clear(_ id:String) { entries[id] = nil }
    func ready(_ id:String,now:Date = Date()) -> Bool { (entries[id]?.date ?? .distantPast) <= now }
}

/// Device credential is local-only; cloud credentials never enter the app.
@MainActor
final class VaultSync: ObservableObject {
    static let shared = VaultSync()
    static let tokenURL = WebsiteCapture.directory.appendingPathComponent(".vault-device-token")
    // The screenshot listing is public. This endpoint requires the same authorization as capture uploads.
    private static let connectionCheckURL = URL(string: "https://qiuyiwu.com/api/zhuazhua/metrics?days=7")!
    @Published var libraryStatus = "等待资料库同步"
    @Published var message = "原图保留在本地，同步后可在知行档案查看"
    @Published private(set) var busy = false
    private let preferences:UserDefaults
    private let sessionOverride:URLSession?
    private let cookieSource:() async -> [HTTPCookie]
    private let deviceURL:URL
    init(preferences:UserDefaults = .standard, session:URLSession? = nil,
         deviceURL:URL? = nil,
         cookies:@escaping () async -> [HTTPCookie] = { await WKWebsiteDataStore.default().httpCookieStore.allCookies() }) {
        self.preferences = preferences
        self.automatic = preferences.bool(forKey:"vaultAutomatic")
        self.sessionOverride = session
        self.cookieSource = cookies
        self.deviceURL = deviceURL ?? Self.tokenURL
    }
    @Published var automatic:Bool {
        didSet {
            preferences.set(automatic, forKey:"vaultAutomatic")
            if automatic && self === Self.shared { Task { await LibrarySync.shared.run() } }
        }
    }
    @Published var sessionConnected = false
    var hasDeviceCredential: Bool { FileManager.default.fileExists(atPath:deviceURL.path) }
    var connected: Bool { sessionConnected || hasDeviceCredential }

    private var validation:Task<Bool,Never>?
    @discardableResult func connectWebsite() async -> Bool {
        if let validation { return await validation.value }
        guard !connecting else { return sessionConnected }
        connecting = true
        let task = Task { @MainActor in await self.validateWebsite() }
        validation = task
        defer { validation = nil; connecting = false }
        return await task.value
    }
    private func validateWebsite() async -> Bool {
        do {
            let cookies = await cookieSource()
            var request = try CaptureAuthorization.request(Self.connectionCheckURL, token: nil, cookies: cookies)
            request.timeoutInterval = 15
            let (data, response) = try await session.data(for: request)
            try validateConnection(data, response)
            sessionConnected = true
            connectionMessage = "登录成功，同步连接已验证"
            return true
        } catch {
            sessionConnected = false
            connectionMessage = error.localizedDescription
            return false
        }
    }

    private func validateConnection(_ data: Data, _ response: URLResponse) throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if [301,302,303,307,308,401,403].contains(status) {
            throw CaptureFailure(message: "登录已过期或无同步权限，请重新登录并连接同步")
        }
        guard status == 200, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["days"] as? Int == 7, json["items"] is [[String: Any]] else {
            throw CaptureFailure(message: "同步服务暂不可用（HTTP \(status)），本地图片已保留")
        }
    }

    func authorizedRequest(_ url: URL) async throws -> URLRequest {
        if sessionConnected {
            do { return try CaptureAuthorization.request(url, token:nil, cookies:await cookieSource()) }
            catch { sessionConnected = false; connectionMessage = error.localizedDescription; throw error }
        }
        let token = (try? String(contentsOf:deviceURL,encoding:.utf8))?.trimmingCharacters(in:.whitespacesAndNewlines)
        return try CaptureAuthorization.request(url,token:token,cookies:await cookieSource())
    }

    private func checkAuthorization(_ response: URLResponse) throws {
        if [301,302,303,307,308,401,403].contains((response as? HTTPURLResponse)?.statusCode ?? 0) {
            sessionConnected = false
            throw CaptureFailure(message: "登录已过期或连接无效，请登录并连接同步；原图已保留")
        }
    }
    @Published var connecting = false
    @Published var connectionMessage = ""

    /// Explicit file transfer for the current server's shared capture credential.
    /// Never bundle the credential with the public application.
    func importConnection() {
        let panel = NSOpenPanel()
        panel.title = "选择爪爪连接文件"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            connecting = true
            defer { connecting = false }
            do {
                let info = try url.resourceValues(forKeys: [.fileSizeKey])
                guard (info.fileSize ?? 0) <= 4096 else { throw CaptureFailure(message: "连接文件格式不正确") }
                let token = try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
                try await verify(token)
                try FileManager.default.createDirectory(at: Self.tokenURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(token.utf8).write(to: Self.tokenURL, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.tokenURL.path)
                connectionMessage = "连接验证成功。现在可开启自动同步，或手动同步待同步图片。"
            } catch { connectionMessage = "连接未完成：" + error.localizedDescription }
        }
    }
    func checkConnection() {
        Task {
            connecting = true
            defer { connecting = false }
            let usesDeviceCredential = !sessionConnected && hasDeviceCredential
            do {
                if usesDeviceCredential {
                    try await verify(String(contentsOf: Self.tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))
                } else {
                    var request = try await authorizedRequest(Self.connectionCheckURL)
                    request.timeoutInterval = 15
                    let (data, response) = try await session.data(for: request)
                    try validateConnection(data, response)
                    sessionConnected = true
                }
                connectionMessage = "连接验证成功"
            } catch {
                if !usesDeviceCredential { sessionConnected = false }
                connectionMessage = "连接验证失败：" + error.localizedDescription
            }
        }
    }
    private func verify(_ token: String) async throws {
        guard !token.isEmpty, token.count <= 4096,
              !token.contains(where: { $0.isWhitespace || $0.isNewline }) else {
            throw CaptureFailure(message: "连接文件为空或格式不正确")
        }
        var request = try CaptureAuthorization.request(Self.connectionCheckURL, token: token, cookies: [])
        request.timeoutInterval = 15
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 || status == 403 { throw CaptureFailure(message: "连接凭据无效或已失效，请从已连接电脑重新导出") }
        try validateConnection(data, response)
    }
    func exportConnection() {
        let panel = NSSavePanel()
        panel.title = "导出爪爪连接文件"
        panel.message = "连接文件允许访问你的采集库。仅通过私密方式传给自己的电脑，不要上传到公开位置。"
        panel.nameFieldStringValue = "爪爪连接.zhuazhua-connection"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: Self.tokenURL)
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            connectionMessage = "已导出连接文件。在另一台电脑的“同步与存储”中导入即可；两台电脑共用此凭据。"
        } catch { connectionMessage = "导出失败：" + error.localizedDescription }
    }
    @Published private var pending = Set<String>()
    @Published private var uploading: CaptureRecord?
    private var manual = Set<String>()
    private var retrySchedule = ImageRetrySchedule()
    private var completions: [String: [(Bool) -> Void]] = [:]
    private let redirects = CaptureRedirects()
    private lazy var session: URLSession = {
        if let sessionOverride { return sessionOverride }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = 90
        config.timeoutIntervalForResource = 240
        return URLSession(configuration: config, delegate: redirects, delegateQueue: nil)
    }()
    func openInbox() { NSWorkspace.shared.open(URL(string: "https://qiuyiwu.com/vault/inbox/")!) }

    func isSyncing(_ id: String) -> Bool {
        uploading?.id == id || pending.contains(id)
    }

    func syncState(for record: CaptureRecord) -> CaptureSyncState {
        guard record.originalAvailable else { return .missing }
        if uploading?.id == record.id { return .syncing }
        if pending.contains(record.id) { return .queued }
        if record.vaultError != nil { return .retry }
        return record.vaultSyncedAt == nil ? .local : .synced
    }

    func enqueue(_ ids:[String], model:WebsiteCapture, automaticRequest:Bool = false, completion:((Bool) -> Void)? = nil) {
        guard !ids.isEmpty, !automaticRequest || automatic else { return }
        let requested = Set(ids)
        let eligible = Set(model.records.compactMap { record -> String? in
            guard requested.contains(record.id), record.originalAvailable else { return nil }
            if automaticRequest && (!record.requiresSync || !retrySchedule.ready(record.id)) { return nil }
            return record.id
        })
        if !automaticRequest && eligible.count != requested.count {
            message = "部分原图缺失，请在采集记录中找回"
            for _ in requested.subtracting(eligible) { completion?(false) }
        }
        guard !eligible.isEmpty else { return }
        if !automaticRequest { manual.formUnion(eligible) }
        for id in eligible {
            if let completion { completions[id, default: []].append(completion) }
            if let uploading, uploading.id == id {
                // Another caller can wait for this upload. Only changed metadata needs a second request.
                if let latest = model.records.first(where: { $0.id == id }),
                   !sameMetadata(latest, uploading) {
                    pending.insert(id)
                }
            } else {
                pending.insert(id)
            }
        }
        guard !busy else { return }
        busy = true
        Task {
            var outcomes: [String: Bool] = [:]
            while let id = pending.first {
                let requestedManually = manual.remove(id) != nil
                pending.remove(id)
                guard requestedManually || automatic else { continue }
                let record = model.records.first { $0.id == id }
                uploading = record
                var success = false
                if let record {
                    success = await sync(record, model: model)
                    if success { retrySchedule.clear(id) } else { retrySchedule.failed(id) }
                    if let latest = model.records.first(where: { $0.id == id }) {
                        if sameMetadata(latest, record) {
                            // A user can undo an edit while the original upload is still in flight.
                            pending.remove(id)
                        } else if success && automatic {
                            pending.insert(id)
                        }
                    }
                }
                uploading = nil
                if !pending.contains(id) {
                    manual.remove(id)
                    outcomes[id] = success
                    let callbacks = completions.removeValue(forKey: id) ?? []
                    for callback in callbacks { callback(success) }
                }
            }
            busy = false
            guard !outcomes.isEmpty else { return }
            let successes = outcomes.values.filter { $0 }.count
            let failures = outcomes.count - successes
            message = failures == 0 ? "已同步 \(successes) 张到知行档案收件箱" : "已同步 \(successes) 张，\(failures) 张待重试；本地原图保留"
        }
    }

    private func sameMetadata(_ lhs: CaptureRecord, _ rhs: CaptureRecord) -> Bool {
        lhs.name == rhs.name && lhs.created == rhs.created
            && lhs.note == rhs.note && lhs.tags == rhs.tags
            && (lhs.ocrText ?? "") == (rhs.ocrText ?? "")
    }
    /// Notes keep attachments outside the screenshot ledger until explicitly submitted.
    /// The server preserves any existing image metadata for this idempotent upload.
    func syncAttachment(_ digest: String, file: URL, credentialURL: URL, transport: URLSession) async throws {
        let bytes = try Data(contentsOf: file)
        guard bytes.count <= 64 * 1024 * 1024,
              SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == digest else {
            throw CaptureFailure(message: "附件校验失败或超过 64 MB，已停止上传")
        }
        let now = ISO8601DateFormatter().string(from: Date())
        let payload: [String: Any] = ["digest": digest, "image": bytes.base64EncodedString(), "name": "图片附件.png",
            "note": "", "tags": "", "ocr": "", "collectedAt": now, "modifiedAt": now, "attachmentOnly": true]
        var request = try await CaptureAuthorization.request(URL(string: "https://qiuyiwu.com/api/zhuazhua/captures")!, credentialURL: credentialURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await transport.data(for: request)
        try checkAuthorization(response)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (response as? HTTPURLResponse)?.statusCode == 200, json?["ok"] as? Bool == true,
              json?["digest"] as? String == digest, json?["storage"] as? String == "cos" else {
            throw CaptureFailure(message: "图片附件同步失败；本地原件保留，请重试")
        }
    }
    func sync(_ id: String, model: WebsiteCapture) async -> Bool {
        guard let record = model.records.first(where: { $0.id == id }) else { return false }
        return await sync(record, model: model)
    }

    /// Explicit allowlist. Local file paths, source application and editing data
    /// have no representation in the 0.9 server contract.
    nonisolated static func payload(_ record:CaptureRecord,image:Data) throws -> Data {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions.insert(.withFractionalSeconds)
        let payload:[String:Any] = ["digest":record.id,"image":image.base64EncodedString(),
            "baseModified":record.remoteStamp ?? "", "name":record.name,"note":record.note,
            "tags":record.tags,"ocr":record.ocrText ?? "",
            "collectedAt":formatter.string(from:record.created),"modifiedAt":formatter.string(from:Date())]
        return try JSONSerialization.data(withJSONObject:payload)
    }

    private func sync(_ record: CaptureRecord, model: WebsiteCapture) async -> Bool {
        let id = record.id
        do {
            let bytes = try await Task.detached { try record.verifiedImage() }.value
            let digest = record.id
            let body = try await Task.detached { try Self.payload(record,image:bytes) }.value
            var request = try await authorizedRequest(URL(string: "https://qiuyiwu.com/api/zhuazhua/captures")!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
            message = "正在同步：" + record.name
            let (data, response) = try await session.data(for: request)
            try checkAuthorization(response)
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  json?["ok"] as? Bool == true, json?["digest"] as? String == digest,
                  json?["storage"] as? String == "cos" else {
                throw CaptureFailure(message: json?["error"] as? String ?? "同步未完成，请检查连接后重试")
            }
            if let i = model.records.firstIndex(where: { $0.id == id }) {
                let previous = model.records[i]
                let unchanged = sameMetadata(previous, record)
                model.records[i].remoteStamp = json?["modifiedAt"] as? String
                model.records[i].vaultSyncedAt = unchanged ? Date() : nil
                model.records[i].vaultError = nil
                do { try model.persist() } catch { model.records[i] = previous; throw error }
            }
            return true
        } catch {
            if let i = model.records.firstIndex(where: { $0.id == id }) {
                model.records[i].vaultError = error.localizedDescription
                try? model.persist()
            }
            return false
        }
    }
}
