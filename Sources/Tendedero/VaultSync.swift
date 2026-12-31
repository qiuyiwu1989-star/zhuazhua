import AppKit
import CryptoKit
import SwiftUI
import WebKit

enum CaptureSyncState: Hashable {
    case local, queued, syncing, retry, synced, missing, conflict

    var label: String {
        switch self {
        case .local: "待同步"
        case .queued: "排队中"
        case .syncing: "正在同步"
        case .retry: "同步待重试"
        case .synced: "已同步到知行档案"
        case .missing: "原图缺失"
        case .conflict: "两台设备的备注有不同版本"
        }
    }
}

extension CaptureRecord {
    var originalAvailable:Bool {
        if let checked = OriginalAudit.cached(self) { return checked == .verified }
        return OriginalLocation.regularFile(URL(fileURLWithPath:file))
    }
    func verifiedImage() throws -> Data {
        guard originalAvailable else { throw CaptureFailure(message:"原图缺失，请在采集记录里找回文件") }
        let bytes = try ShotRaster.load(URL(fileURLWithPath:file))
        guard ShotRaster.digest(bytes) == id else { throw CaptureFailure(message:"原图已被改动，已停止上传") }
        return bytes
    }
    var requiresSync:Bool { vaultSyncedAt == nil || vaultError != nil }
    var readyForSync:Bool { requiresSync && remoteConflict == nil && originalAvailable }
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
    @Published var checkingLibrary = false
    @Published var lastChecked: Date?
    @Published var libraryIssue: String?
    @Published var differences:[LibraryDifference] = []
    var changeConflicts:Int { differences.count }
    @Published var reviewNotice:String?
    @Published var reviewBackup:URL?
    @Published var downloadFailures = 0
    @Published var remainingChanges = 0
    @Published private(set) var deviceVerified = false
    @Published private(set) var needsLogin = false
    @Published private(set) var libraryVerified = false
    @Published private(set) var accountName:String?
    @Published private(set) var verifyingAccess = false
    @Published private(set) var accessIssue:String?
    @Published private(set) var accessCheckedAt:Date?
    var validating:Bool { connecting || verifyingAccess }
    private func clearSessionDetails() {
        accountName = nil
        libraryVerified = false
        accessCheckedAt = nil
        accessIssue = nil
    }
    func refreshAccount(_ images:WebsiteCapture) async {
        guard let verified = websiteSession, sessionConnected else { return }
        let revision = authRevision
        let name = await images.signedInAccount()
        let current = try? Self.identity(await cookieSource())
        guard revision == authRevision, sessionConnected, verified == websiteSession else { return }
        guard current == verified else {
            invalidateWebsite("登录会话已变更，请重新验证个人库连接")
            return
        }
        accountName = name
    }
    func startVerification() -> Bool {
        guard !verifyingAccess else { return false }
        verifyingAccess = true
        accessIssue = nil
        return true
    }
    func finishVerification() { verifyingAccess = false }
    func libraryUnavailable(_ reason:String) {
        libraryVerified = false
        accessCheckedAt = nil
        accessIssue = reason
    }
    func didSignOut() {
        automatic = false
        invalidateWebsite("已退出爪爪内的网站登录，资料仍在本机")
        libraryStatus = "已暂停跨设备同步"
        libraryIssue = nil
        lastChecked = nil
        differences = []
        reviewNotice = nil
        reviewBackup = nil
        downloadFailures = 0
        remainingChanges = 0
    }
    private var sessionRetry = ImageRetrySchedule()
    // A website session can change in the WebKit window while queues are active.
    // Bind the successful check to that session in memory, never to a saved password.
    private var websiteSession:Data?
    private static func identity(_ cookies:[HTTPCookie]) throws -> Data {
        let request = try CaptureAuthorization.request(connectionCheckURL,token:nil,cookies:cookies)
        guard let field = request.value(forHTTPHeaderField:"Cookie") else { throw URLError(.userAuthenticationRequired) }
        let parts = field.components(separatedBy:";").map { $0.trimmingCharacters(in:.whitespaces) }.sorted()
        return Data(SHA256.hash(data:Data(parts.joined(separator:";").utf8)))
    }
    private var authRevision = 0
    private(set) var automaticRevision = 0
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
            guard oldValue != automatic else { return }
            automaticRevision += 1
            preferences.set(automatic, forKey:"vaultAutomatic")
            if automatic && self === Self.shared { Task { await LibrarySync.shared.run(manual:true) } }
        }
    }
    @Published private(set) var sessionConnected = false
    var hasDeviceCredential: Bool { FileManager.default.fileExists(atPath:deviceURL.path) }
    var connected: Bool { sessionConnected || (deviceVerified && hasDeviceCredential) }
    var connectionTitle: String {
        if validating { return "正在验证连接…" }
        if sessionConnected {
            if accessIssue != nil { return "已登录，个人库验证未完成" }
            if libraryIssue != nil && automatic { return "已登录，资料库核对未完成" }
            return libraryVerified ? "个人库已连接" : "已登录网站，收件箱已验证"
        }
        if deviceVerified && hasDeviceCredential { return "仅旧收件箱已验证" }
        if needsLogin { return "需要登录网站" }
        return hasDeviceCredential ? "旧连接文件待验证" : "尚未验证个人库连接"
    }
    func didVerifyLibrary() {
        guard sessionConnected else { return }
        libraryVerified = true
        accessCheckedAt = Date()
        accessIssue = nil
        needsLogin = false
    }
    func invalidateWebsite(_ reason:String) {
        authRevision += 1
        automaticRevision += 1
        websiteSession = nil
        sessionConnected = false
        clearSessionDetails()
        needsLogin = true
        connectionMessage = reason
        sessionRetry.failed("session")
    }
    func allowsAutomatic(_ revision:Int) -> Bool { automatic && revision == automaticRevision }
    func description(for record: CaptureRecord) -> String {
        let state = syncState(for:record)
        switch state {
        case .local, .retry:
            if needsLogin { return "原图在本机 · 登录后继续同步" }
            if state == .retry { return automatic ? "同步未完成 · 稍后自动重试" : "上次同步失败 · 自动同步已暂停" }
            if !automatic { return "仅在本机 · 自动同步已关闭" }
            if !connected { return "已存本机 · 等待连接" }
            return "已存本机 · 等待同步"
        case .missing:
            if OriginalAudit.cached(record) == .changed { return "文件内容不同 · 原件未被覆盖" }
            if OriginalAudit.cached(record) == .unreadable { return "文件无法读取 · 记录仍保留" }
            return "本机原图缺失 · 记录仍保留"
        case .conflict: return "两端修改不同 · 点击查看版本"
        default: return state.label
        }
    }

    private var validation:Task<Bool,Never>?
    @discardableResult func connectWebsite(background: Bool = false) async -> Bool {
        if let validation { return await validation.value }
        guard !background || sessionRetry.ready("session") else { return false }
        guard !connecting else { return sessionConnected }
        connecting = true
        let task = Task { @MainActor in await self.validateWebsite() }
        validation = task
        defer { validation = nil; connecting = false }
        return await task.value
    }
    private func validateWebsite() async -> Bool {
        let revision = authRevision
        var sent = false
        do {
            let cookies = await cookieSource()
            var request = try CaptureAuthorization.request(Self.connectionCheckURL, token: nil, cookies: cookies)
            request.timeoutInterval = 15
            sent = true
            let (data, response) = try await session.data(for: request)
            guard revision == authRevision else { return sessionConnected }
            if Self.authorizationRejected(response) {
                invalidateWebsite(Self.rejectionMessage(response))
                return false
            }
            try validateConnection(data, response)
            let identity = try Self.identity(cookies)
            if let previous = websiteSession, previous != identity {
                automaticRevision += 1
                authRevision += 1
                clearSessionDetails()
            }
            websiteSession = identity
            sessionConnected = true
            needsLogin = false
            sessionRetry.clear("session")
            connectionMessage = "网站登录有效，已验证收件箱访问权限"
            return true
        } catch {
            guard revision == authRevision else { return sessionConnected }
            if !sent { invalidateWebsite("请在爪爪内登录，已保留本机内容") }
            else {
                sessionRetry.failed("session")
                websiteSession = nil
                automaticRevision += 1
                sessionConnected = false
                clearSessionDetails()
                needsLogin = false
                connectionMessage = "暂时无法验证连接 · " + error.localizedDescription
            }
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

    func authorizedRequest(_ url: URL, websiteOnly: Bool = false) async throws -> URLRequest {
        if !websiteOnly, !sessionConnected, deviceVerified, hasDeviceCredential {
            let token = try String(contentsOf: deviceURL, encoding:.utf8).trimmingCharacters(in:.whitespacesAndNewlines)
            guard !token.isEmpty else { throw CaptureFailure(message:"旧连接文件为空，请重新验证") }
            return try CaptureAuthorization.request(url,token:token,cookies:[])
        }
        let revision = authRevision
        let cookies = await cookieSource()
        guard revision == authRevision else { throw CancellationError() }
        do {
            if let websiteSession, try Self.identity(cookies) != websiteSession {
                throw CaptureFailure(message:"登录会话已变更，请重新验证个人库连接")
            }
            return try CaptureAuthorization.request(url,token:nil,cookies:cookies)
        } catch {
            if url.host == "qiuyiwu.com" { invalidateWebsite(error.localizedDescription) }
            throw error
        }
    }

    static func authorizationRejected(_ response:URLResponse) -> Bool {
        [301,302,303,307,308,401,403].contains((response as? HTTPURLResponse)?.statusCode ?? 0)
    }
    private static func rejectionMessage(_ response:URLResponse) -> String {
        if (response as? HTTPURLResponse)?.statusCode == 403 {
            return "当前账号没有访问权限，请使用获授权的账号登录"
        }
        return "网站登录已过期，请在爪爪内重新登录"
    }
    func checkAuthorization(_ response: URLResponse, request:URLRequest) throws {
        guard Self.authorizationRejected(response) else { return }
        if request.value(forHTTPHeaderField:"Authorization") != nil {
            deviceVerified = false
            connectionMessage = "旧连接已失效，请重新验证或登录网站"
        } else { invalidateWebsite(Self.rejectionMessage(response)) }
        throw CaptureFailure(message:connectionMessage)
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
                deviceVerified = true
                connectionMessage = "旧收件箱验证成功。登录网站后可同步整个个人库。"
            } catch { connectionMessage = "连接未完成：" + error.localizedDescription }
        }
    }
    func checkConnection() {
        guard !connecting else { return }
        if !hasDeviceCredential {
            Task { await connectWebsite() }
            return
        }
        connecting = true
        Task {
            defer { connecting = false }
            do {
                try await verify(String(contentsOf:deviceURL,encoding:.utf8).trimmingCharacters(in:.whitespacesAndNewlines))
                deviceVerified = true
                connectionMessage = "旧收件箱已验证。跨设备同步仍需网站登录。"
            } catch {
                deviceVerified = false
                connectionMessage = "旧连接验证失败 · " + error.localizedDescription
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
        if record.remoteConflict != nil { return .conflict }
        if record.vaultError != nil { return .retry }
        return record.vaultSyncedAt == nil ? .local : .synced
    }

    func enqueue(_ ids:[String], model:WebsiteCapture, automaticRequest:Bool = false, forceRetry:Bool = false, completion:((Bool) -> Void)? = nil) {
        guard !ids.isEmpty, !automaticRequest || automatic else { return }
        if automaticRequest && (needsLogin || !sessionConnected || !libraryVerified) { return }
        let requested = Set(ids)
        let eligible = Set(model.records.compactMap { record -> String? in
            guard requested.contains(record.id), record.remoteConflict == nil, record.originalAvailable else { return nil }
            if automaticRequest && (!record.requiresSync || (!forceRetry && !retrySchedule.ready(record.id))) { return nil }
            return record.id
        })
        if !automaticRequest && eligible.count != requested.count {
            message = "部分图片需要先找回原图或核对两端版本"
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
                guard requestedManually || (automatic && libraryVerified && sessionConnected && !needsLogin) else {
                    let callbacks = completions.removeValue(forKey:id) ?? []
                    for callback in callbacks { callback(false) }
                    continue
                }
                let record = model.records.first { $0.id == id }
                uploading = record
                var success = false
                if let record {
                    success = await sync(record, model: model, automaticRequest:!requestedManually)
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
                    if success {
                        // A receipt acknowledges only the version sent. The user may
                        // have edited the row again while automatic syncing was off.
                        success = model.records.first(where:{ $0.id == id }).map {
                            !$0.requiresSync && $0.remoteConflict == nil && $0.originalAvailable
                        } ?? false
                    }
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
    static func syncAttachment(_ digest:String,file:URL,request originalRequest:URLRequest,
                               transport:URLSession,connection:VaultSync?,allowed:()->Bool) async throws {
        guard allowed() else { throw CancellationError() }
        guard OriginalLocation.regularFile(file) else { throw CaptureFailure(message:"本地附件不可读取") }
        let bytes = try await Task.detached(priority:.utility) { try ShotRaster.load(file) }.value
        guard bytes.count <= 64 * 1024 * 1024,
              SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == digest else {
            throw CaptureFailure(message: "附件校验失败或超过 64 MB，已停止上传")
        }
        let now = ISO8601DateFormatter().string(from: Date())
        let payload: [String: Any] = ["digest": digest, "image": bytes.base64EncodedString(), "name": "图片附件.png",
            "note": "", "tags": "", "ocr": "", "collectedAt": now, "modifiedAt": now, "attachmentOnly": true]
        var request = originalRequest
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        guard allowed() else { throw CancellationError() }
        let (data, response) = try await transport.data(for: request)
        try connection?.checkAuthorization(response,request:request)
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

    private func sync(_ record: CaptureRecord, model: WebsiteCapture, automaticRequest:Bool = false) async -> Bool {
        let id = record.id
        guard record.remoteConflict == nil else { return false }
        let revision = automaticRevision
        do {
            let bytes = try await Task.detached { try record.verifiedImage() }.value
            let digest = record.id
            let body = try await Task.detached { try Self.payload(record,image:bytes) }.value
            var request = try await authorizedRequest(URL(string: "https://qiuyiwu.com/api/zhuazhua/captures")!,websiteOnly:automaticRequest)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
            if automaticRequest && (!allowsAutomatic(revision) || !libraryVerified || !sessionConnected || needsLogin) { return false }
            guard let current = model.records.first(where:{ $0.id == id }), current.remoteConflict == nil,
                  current.remoteStamp == record.remoteStamp else { return false }
            message = "正在同步 · " + record.name
            let (data, response) = try await session.data(for: request)
            try checkAuthorization(response,request:request)
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  json?["ok"] as? Bool == true, json?["digest"] as? String == digest,
                  json?["storage"] as? String == "cos" else {
                throw CaptureFailure(message: json?["error"] as? String ?? "同步未完成，请检查连接后重试")
            }
            let stamp = json?["modifiedAt"] as? String
            if let stamp, let fresh = try? PictureTransfer.date(stamp) {
                if let prior = record.remoteStamp, let old = try? PictureTransfer.date(prior), fresh < old {
                    throw CaptureFailure(message:"回执版本过旧，等待核对云端内容")
                }
            } else if record.remoteStamp != nil || request.value(forHTTPHeaderField:"Authorization") == nil {
                throw CaptureFailure(message:"缺少有效的云端版本，等待核对")
            }
            if let i = model.records.firstIndex(where: { $0.id == id }) {
                let previous = model.records[i]
                let unchanged = sameMetadata(previous, record)
                model.records[i].remoteStamp = stamp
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
