import Foundation
import WebKit

/// Credentials are attached only to the private, first-party capture API.
enum CaptureAuthorization {
    static let websiteCookieName = "qy_session"

    static func matchingCookies(_ cookies:[HTTPCookie], for url:URL) -> [HTTPCookie] {
        guard url.scheme == "https", url.host == "qiuyiwu.com", url.port == nil,
              url.user == nil, url.password == nil else { return [] }
        return cookies.filter {
            ($0.domain == "qiuyiwu.com" || $0.domain == ".qiuyiwu.com") &&
            $0.name == websiteCookieName && !$0.value.isEmpty && $0.path.hasPrefix("/") &&
            ($0.expiresDate == nil || $0.expiresDate! > Date()) &&
            (url.path == $0.path || url.path.hasPrefix($0.path.hasSuffix("/") ? $0.path : $0.path + "/"))
        }
    }

    static func request(_ url: URL, token: String?, cookies: [HTTPCookie]) throws -> URLRequest {
        let path = url.path(percentEncoded:true)
        guard url.scheme == "https", url.host == "qiuyiwu.com", url.port == nil,
              url.user == nil, url.password == nil,
              path.hasPrefix("/api/zhuazhua/"), !path.contains("//"),
              path.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                  (48...57).contains($0) || $0 == 45 || $0 == 47 || $0 == 95 }) else {
            throw CaptureFailure(message: "同步地址无效，已停止发送")
        }
        var request = URLRequest(url: url)
        request.setValue("https://qiuyiwu.com", forHTTPHeaderField: "Origin")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token, !token.isEmpty {
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        } else {
            let matching = matchingCookies(cookies,for:url)
            guard !matching.isEmpty else { throw CaptureFailure(message: "请登录并连接同步；图片已保留在本机") }
            for (key, value) in HTTPCookie.requestHeaderFields(with: matching) {
                request.setValue(value, forHTTPHeaderField: key)
            }
        }
        return request
    }

    @MainActor static func request(_ url: URL, credentialURL: URL) async throws -> URLRequest {
        let token = (try? String(contentsOf: credentialURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return try request(url, token: token, cookies: await WKWebsiteDataStore.default().httpCookieStore.allCookies())
    }
}
