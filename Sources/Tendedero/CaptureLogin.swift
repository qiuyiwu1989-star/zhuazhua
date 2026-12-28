import AppKit
import SwiftUI
import WebKit

/// Login stays in a persistent WebKit session; native controls remain usable
/// even when the remote page stalls or its web-content process terminates.
@MainActor
final class CaptureLoginModel: NSObject, ObservableObject, WKNavigationDelegate, NSWindowDelegate {
    let web = WKWebView(frame: .zero)
    @Published var loading = false
    @Published var connected = false
    @Published var message = "在下方网站页面登录；爪爪不会保存密码。"
    private var deadline: Task<Void, Never>?
    private static let loginURL = URL(string: "https://qiuyiwu.com/admin/login.html?next=/api/inside/whoami")!

    override init() {
        super.init()
        web.navigationDelegate = self
    }
    func load() {
        stop()
        connected = false
        web.load(URLRequest(url: Self.loginURL, timeoutInterval: 20))
    }
    func stop() {
        deadline?.cancel(); deadline = nil
        loading = false
        web.stopLoading()
    }
    func windowWillClose(_ notification: Notification) { stop() }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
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
        message = "页面已加载，正在验证同步连接…"
        Task { await connect() }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }
    private func failed(_ error: Error) {
        if (error as NSError).code == NSURLErrorCancelled { return }
        deadline?.cancel(); deadline = nil; loading = false
        message = "网站加载失败：\(error.localizedDescription)。可点击重试。"
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        stop(); message = "登录页面已停止响应，请点击重试。"
    }
    func connect() async {
        connected = await VaultSync.shared.connectWebsite()
        message = VaultSync.shared.connectionMessage
    }
    func openBrowser() { NSWorkspace.shared.open(Self.loginURL) }
}

private struct LoginWebView: NSViewRepresentable {
    let web: WKWebView
    func makeNSView(context: Context) -> WKWebView { web }
    func updateNSView(_ view: WKWebView, context: Context) {}
}

struct CaptureLoginView: View {
    @ObservedObject var model: CaptureLoginModel
    @ObservedObject private var capture = WebsiteCapture.shared
    @ObservedObject private var vault = VaultSync.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                if model.loading { ProgressView().controlSize(.small) }
                Text("登录并连接同步").font(.headline)
                Spacer()
                if model.loading { Button("停止加载") { model.stop(); model.message = "已停止加载，可点击重试。" } }
                Button("重新加载") { model.load() }
                Button("浏览器打开") { model.openBrowser() }
            }
            Text(model.message).font(.callout).foregroundStyle(.secondary)
            Text("请在此窗口登录，完成后会自动验证同步权限；无需导入连接文件。").font(.caption).foregroundStyle(.secondary)
            Divider()
            if model.connected && vault.sessionConnected {
                VStack(spacing: 16) {
                    Image(systemName: "checkmark.icloud.fill").font(.system(size: 48)).foregroundStyle(.green)
                    Text("已登录，同步连接正常").font(.title2)
                    Text("待同步 \(capture.records.filter { $0.vaultSyncedAt == nil || $0.vaultError != nil }.count) 张 · 已同步 \(capture.records.filter { $0.vaultSyncedAt != nil && $0.vaultError == nil }.count) 张")
                    Toggle("自动同步新采集和后续整理", isOn: $vault.automatic).fixedSize()
                    Text(vault.message).font(.callout)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                LoginWebView(web: model.web).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack {
                Text(capture.message).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                if model.connected && vault.sessionConnected {
                    Button(vault.busy ? "正在同步…" : "同步所有待同步图片") {
                        vault.enqueue(capture.records.filter { $0.vaultSyncedAt == nil || $0.vaultError != nil }.map(\.id), model: capture)
                    }.disabled(vault.busy)
                } else {
                    Button(vault.connecting ? "正在验证…" : "登录完成，连接同步") {
                        Task { await model.connect() }
                    }.disabled(vault.connecting || model.loading)
                }
            }
        }.padding(14).frame(minWidth: 550, minHeight: 500)
    }
}
