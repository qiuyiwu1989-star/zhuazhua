import AppKit
import SwiftUI
import WebKit

/// Login stays in a persistent WebKit session; native controls remain usable
/// even when the remote page stalls or its web-content process terminates.
@MainActor
final class CaptureLoginModel: NSObject, ObservableObject, WKNavigationDelegate, NSWindowDelegate {
    let web:WKWebView
    let sync:LibrarySync
    @Published var loading = false
    @Published var waitingForValidation = false
    @Published var message = "请在下方网站登录。爪爪不会保存密码。"
    @Published var signingOut = false
    @Published private(set) var signedOut = false
    private var generation = 0
    private var verification:Task<Void,Never>?
    static func isAccountCallback(_ url:URL?) -> Bool {
        guard let url else { return false }
        return url.scheme == "https" && url.host == "qiuyiwu.com" && url.port == nil &&
            url.user == nil && url.password == nil && url.path(percentEncoded:true) == "/api/inside/whoami"
    }
    private var deadline: Task<Void, Never>?
    private static let loginURL = URL(string: "https://qiuyiwu.com/admin/login.html?next=/api/inside/whoami")!

    override convenience init() {
        self.init(sync:.shared,web:WKWebView(frame:.zero))
    }
    init(sync:LibrarySync,web:WKWebView) {
        self.sync = sync
        self.web = web
        super.init()
        web.navigationDelegate = self
    }
    func load() {
        guard !signingOut else { return }
        stop()
        signedOut = false
        waitingForValidation = false
        if sync.vault.sessionConnected {
            beginVerification()
        } else {
            web.load(URLRequest(url:Self.loginURL,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:20))
        }
    }
    func stop() {
        generation += 1
        verification?.cancel(); verification = nil
        deadline?.cancel(); deadline = nil
        loading = false
        web.stopLoading()
    }
    func windowWillClose(_ notification: Notification) { stop() }
    // The website redirects here for both a valid saved session and a new sign-in.
    // Do not render its JSON. Verify the WebKit session against both private endpoints.
    func webView(_ webView:WKWebView, decidePolicyFor action:WKNavigationAction,
                 decisionHandler:@escaping (WKNavigationActionPolicy)->Void) {
        guard let url = action.request.url, action.targetFrame?.isMainFrame == true else {
            decisionHandler(.cancel)
            return
        }
        if Self.isAccountCallback(url) {
            decisionHandler(.cancel)
            beginVerification()
        } else if url.scheme == "https", url.host == "qiuyiwu.com", url.port == nil,
                  url.user == nil, url.password == nil, url.path(percentEncoded:true) == Self.loginURL.path {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
            message = "此窗口仅用于登录。浏览网站请点「浏览器打开」。"
        }
    }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        waitingForValidation = Self.isAccountCallback(webView.url)
        deadline?.cancel()
        loading = true
        message = "正在加载网站…本地设置仍可使用。"
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            guard let self, self.loading else { return }
            self.stop()
            self.message = "网站加载超时。可重试或在浏览器检查网站；已填写的内容不会主动清空。"
        }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        deadline?.cancel(); deadline = nil; loading = false
        if Self.isAccountCallback(webView.url) { beginVerification() }
        else if !waitingForValidation { message = "请在下方输入账号和密码，登录后会自动验证个人库。" }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }
    private func failed(_ error: Error) {
        if (error as NSError).code == NSURLErrorCancelled || waitingForValidation || signingOut { return }
        deadline?.cancel(); deadline = nil; loading = false
        message = "网站加载失败：\(error.localizedDescription)。可点击重试。"
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        stop(); message = "登录页面已停止响应，请点击重试。"
    }
    func beginVerification() {
        guard verification == nil, !signingOut, !signedOut else { return }
        deadline?.cancel()
        loading = false
        waitingForValidation = true
        message = "正在检查网站登录和个人库访问权限…"
        let current = generation
        verification = Task { [weak self,sync] in
            let result = await sync.verifyConnection()
            guard let self, self.generation == current, !Task.isCancelled else { return }
            defer { self.verification = nil }
            let vault = sync.vault
            if result {
                self.message = vault.automatic ? "已验证个人库。同步进度见下方。" : "已验证个人库。自动同步仍为关闭状态。"
            } else if vault.sessionConnected {
                self.message = vault.accessIssue ?? vault.libraryIssue ?? "正在核对个人库，请稍后查看同步状态。"
            } else {
                self.message = vault.connectionMessage.isEmpty ? "请稍后重试验证。" : vault.connectionMessage
            }
        }
    }
    // Clear the single app-scoped first-party login cookie only after confirmation.
    // No browser session or unrelated website data is removed.
    static func isLoginCookie(_ cookie:HTTPCookie) -> Bool {
        cookie.name == CaptureAuthorization.websiteCookieName && (cookie.domain == "qiuyiwu.com" || cookie.domain == ".qiuyiwu.com")
            && cookie.path == "/"
    }
    func signOut() async {
        let vault = sync.vault, images = sync.images
        guard !signingOut, !vault.validating, !vault.checkingLibrary, !vault.busy,
              images.canDisconnect, !sync.notes.busy else {
            message = "正在处理同步或保存，请稍后再试。"
            return
        }
        signingOut = true
        stop()
        let current = generation
        vault.didSignOut()
        images.pauseWorkspace()
        waitingForValidation = true
        message = "正在退出登录…"
        let store = web.configuration.websiteDataStore.httpCookieStore
        for cookie in await store.allCookies() where Self.isLoginCookie(cookie) { await store.deleteCookie(cookie) }
        let hasSession = await store.allCookies().contains(where:Self.isLoginCookie)
        signingOut = false
        guard generation == current else { return }
        if hasSession {
            message = "未能清除登录会话。自动同步已暂停，请重试退出。"
        } else {
            signedOut = true
            message = "已退出登录。自动同步已暂停，本机资料保留。"
        }
    }
    func openBrowser() { NSWorkspace.shared.open(WebsiteCapture.base) }
}

private struct LoginWebView: NSViewRepresentable {
    let web: WKWebView
    func makeNSView(context: Context) -> WKWebView { web }
    func updateNSView(_ view: WKWebView, context: Context) {}
}

struct CaptureLoginView: View {
    @ObservedObject var model: CaptureLoginModel
    @ObservedObject private var capture:WebsiteCapture
    @ObservedObject private var vault:VaultSync
    @ObservedObject private var notes:Notes
    init(model:CaptureLoginModel) {
        self.model = model
        capture = model.sync.images
        vault = model.sync.vault
        notes = model.sync.notes
    }
    @State private var confirmingExit = false
    private var imageSummary:String {
        let states = capture.records.map { vault.syncState(for:$0) }
        let synced = states.filter { $0 == .synced }.count
        let pending = states.filter { [.local,.queued,.retry,.syncing].contains($0) }.count
        let attention = states.count - synced - pending
        if states.isEmpty { return "本机还没有采集图片" }
        return "本机 \(states.count) 张图片   ·   \(synced) 张已同步   ·   \(pending) 张待同步" +
            (attention > 0 ? "   ·   \(attention) 张待核对" : "")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                if model.loading { ProgressView().controlSize(.small) }
                Text("登录并连接同步").font(.headline)
                Spacer()
                if model.loading { Button("停止加载") { model.stop(); model.message = "已停止加载，可点击重试。" } }
                Button("重新加载") { model.load() }.disabled(vault.validating || model.signingOut)
                Button("浏览器打开") { model.openBrowser() }
            }
            if !vault.sessionConnected {
                Text(model.message).font(.callout).foregroundStyle(.secondary)
                Text("爪爪使用独立的网站会话，不保存密码。浏览器登录不会自动连接此窗口。").font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            if vault.sessionConnected {
                VStack(spacing: 16) {
                    VStack(spacing:10) {
                        if vault.validating || vault.checkingLibrary { ProgressView() }
                        else {
                            let ready = vault.libraryVerified && (!vault.automatic || vault.libraryIssue == nil)
                            Image(systemName: ready ? "person.crop.circle.badge.checkmark" : "person.crop.circle.badge.exclamationmark")
                                .font(.system(size:40)).foregroundStyle(ready ? Color.green : Color.orange)
                        }
                        if let account = vault.accountName {
                            Text(account).font(.title2.bold()).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        }
                        Text(vault.connectionTitle).foregroundStyle(.secondary)
                    }
                    VStack(alignment:.leading,spacing:10) {
                        Toggle(isOn:$vault.automatic) {
                            Label(vault.automatic ? "跨设备同步已开启" : "跨设备同步已暂停",
                                  systemImage:vault.automatic ? "icloud" : "pause.circle")
                                .font(.headline).frame(maxWidth:.infinity,alignment:.leading)
                        }.toggleStyle(.switch)
                            .disabled(!vault.automatic && (vault.validating || !vault.libraryVerified))
                        Text("开启后，同步已有和新增的普通图片、非空笔记、划线、批注和主题。临时截图和私密截图留在本机。")
                            .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                        Divider()
                        Text(imageSummary).font(.callout).monospacedDigit()
                        if let issue = vault.accessIssue { Text(issue).foregroundStyle(.orange) }
                        else if vault.automatic { Text(vault.libraryStatus).foregroundStyle(.secondary) }
                        if !vault.libraryVerified {
                            Button("重新验证个人库") { model.beginVerification() }.disabled(vault.validating || vault.checkingLibrary)
                        }
                    }.padding(18).frame(maxWidth:462)
                        .background(.quaternary.opacity(0.5),in:RoundedRectangle(cornerRadius:12))
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                LoginWebView(web:model.web).frame(maxWidth:.infinity,maxHeight:.infinity)
                    .overlay {
                        if model.waitingForValidation {
                            VStack(spacing:12) {
                                Image(systemName:model.signedOut ? "lock" : "person.crop.circle").font(.largeTitle)
                                if vault.validating || model.loading || model.signingOut { ProgressView() }
                                else if model.signedOut { Text("已退出网站登录").font(.title3) }
                                else { Text("还没有连接到个人库").font(.title3) }
                                if !vault.validating && !model.signingOut {
                                    Button("返回登录页") { model.load() }
                                }
                            }.frame(maxWidth:.infinity,maxHeight:.infinity).background(.background)
                        }
                    }
            }
            Divider()
            HStack {
                if vault.sessionConnected || model.waitingForValidation && !model.signedOut {
                    Button("退出登录…") { confirmingExit = true }
                        .disabled(vault.validating || vault.checkingLibrary || vault.busy || notes.busy || model.signingOut || !capture.canDisconnect)
                        .alert("退出爪爪内的网站登录？",isPresented:$confirmingExit) {
                            Button("取消",role:.cancel) {}
                            Button("退出登录",role:.destructive) { Task { await model.signOut() } }
                        } message: {
                            Text("将关闭个人库同步和工作区自动保存，并清除已选工作区。所有本机资料和浏览器登录都会保留。")
                        }
                } else {
                    Text("登录后自动验证个人库").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if vault.sessionConnected {
                    Button("查看同步状态") {
                        CaptureSettings.shared.closeLogin()
                        CaptureSettings.shared.showSync()
                    }
                } else if model.signedOut {
                    Button("完成") { CaptureSettings.shared.closeLogin() }
                } else {
                    Button(vault.validating ? "正在验证…" : "验证连接") {
                        model.beginVerification()
                    }.disabled(vault.validating || model.loading || model.signingOut || vault.checkingLibrary)
                }
            }
        }.padding(14).frame(minWidth: 550, minHeight: 500)
    }
}
