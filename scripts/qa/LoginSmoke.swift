import AppKit
import SwiftUI
import WebKit
@testable import Tendedero

// The web view owns a disposable data store. All app API responses are synthetic.
private final class LoginFixture:URLProtocol {
    override class func canInit(with request:URLRequest) -> Bool { true }
    override class func canonicalRequest(for request:URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let payload:String
        guard let url = request.url, url.host == "qiuyiwu.com", request.httpMethod == "GET",
              request.value(forHTTPHeaderField:"Cookie") == "qy_session=fixture" else {
            client?.urlProtocol(self,didFailWithError:URLError(.badURL))
            return
        }
        switch url.path {
        case "/api/inside/whoami": payload = #"{"logged_in":true,"user":"演示账号"}"#
        case "/api/zhuazhua/metrics": payload = #"{"days":7,"items":[]}"#
        case "/api/zhuazhua/library": payload = #"{"rows":{},"pictures":[],"notes":[]}"#
        default: client?.urlProtocol(self,didFailWithError:URLError(.badURL)); return
        }
        let response = HTTPURLResponse(url:url,statusCode:200,httpVersion:nil,headerFields:nil)!
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension StudioSmoke {
    @MainActor
    static func checkLogin(home:String) async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let store = config.websiteDataStore.httpCookieStore
        let client = WKWebView(frame:.zero,configuration:config)
        let transport = URLSessionConfiguration.ephemeral
        transport.httpCookieStorage = nil
        transport.protocolClasses = [LoginFixture.self]
        let session = URLSession(configuration:transport)
        defer { session.invalidateAndCancel() }
        let folder = URL(fileURLWithPath:home).appendingPathComponent("account-fixture")
        let preferences = UserDefaults(suiteName:UUID().uuidString)!
        let vault = VaultSync(preferences:preferences,session:session,deviceURL:folder.appendingPathComponent("empty"),
                              cookies:{ await store.allCookies() })
        let images = WebsiteCapture(storage:folder,preferences:preferences,session:session,cookies:{ await store.allCookies() })
        let notes = Notes(directory:folder,session:session,telemetryEnabled:false,vault:vault)
        let sync = LibrarySync(vault:vault,images:images,notes:notes,topics:ResearchTopics(directory:folder),
                               quotes:HighlightLibrary(folder:folder.appendingPathComponent("quotes"),home:folder),
                               directory:folder,preferences:preferences,session:session)
        let model = CaptureLoginModel(sync:sync,web:client)
        let window = NSWindow(contentRect:NSRect(x:100,y:100,width:610,height:554),
                              styleMask:[.titled,.closable],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named:.darkAqua)
        let view = NSHostingView(rootView:CaptureLoginView(model:model))
        window.contentView = view
        window.orderFrontRegardless()
        defer { model.stop(); window.close() }
        let page = URL(string:"https://qiuyiwu.com/admin/login.html?next=/api/inside/whoami")!
        client.loadHTMLString("<html><body><p>Local sign-in fixture</p></body></html>",baseURL:page)
        for _ in 0..<140 where !model.message.contains("输入账号") { try await Task.sleep(for:.milliseconds(40)) }
        try check(!vault.needsLogin && !vault.sessionConnected && model.message.contains("输入账号"),"loading the login form does not claim failure")
        for name in ["qy_session","theme"] {
            let cookie = HTTPCookie(properties:[.domain:"qiuyiwu.com",.path:"/",.secure:"TRUE",.name:name,.value:"fixture"])!
            await store.setCookie(cookie)
        }
        _ = try await client.evaluateJavaScript("void location.replace('/api/inside/whoami')")
        for _ in 0..<160 where !vault.libraryVerified || vault.validating { try await Task.sleep(for:.milliseconds(40)) }
        try check(vault.libraryVerified && !vault.automatic && vault.accountName == "演示账号","login validates the personal library with sync paused")
        try check(!CaptureLoginModel.isAccountCallback(client.url) && model.message.contains("已验证"),"intercepted JSON callback stays out of the window")
        try await Task.sleep(for:.milliseconds(180))
        try preview(view,"login")
        let detail = NSHostingView(rootView:Form {
            SyncOverview(model:images,vault:vault,notes:notes,highlights:HighlightLibrary(folder:folder,home:folder))
        }.formStyle(.grouped))
        window.contentView = detail
        window.setContentSize(NSSize(width:654,height:540))
        try await Task.sleep(for:.milliseconds(200))
        try preview(detail,"validated")
        window.contentView = view
        window.setContentSize(NSSize(width:610,height:554))
        await model.signOut()
        let after = await store.allCookies()
        try check(after.count == 1 && after.first?.name == "theme" && model.signedOut &&
                  !vault.sessionConnected && vault.accountName == nil,"logout only removes the sign-in cookie")
        try await Task.sleep(for:.milliseconds(180))
        try preview(view,"signed-out")
        try check(images.records.isEmpty && notes.records.isEmpty,"no data imported during the connection check")
    }
}
