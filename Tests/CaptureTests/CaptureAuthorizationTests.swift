import XCTest
@testable import Tendedero

final class CaptureAuthorizationTests: XCTestCase {
    let url = URL(string: "https://qiuyiwu.com/api/zhuazhua/captures")!
    func cookie(_ domain: String = "qiuyiwu.com", path: String = "/", expires: Date? = nil) -> HTTPCookie {
        var properties: [HTTPCookiePropertyKey: Any] = [.domain: domain, .path: path, .name: "qy_session", .value: "fixture", .secure: "TRUE"]
        if let expires { properties[.expires] = expires }
        return HTTPCookie(properties: properties)!
    }
    func testWebsiteSessionWorksWithoutDeviceFile() throws {
        let req = try CaptureAuthorization.request(url, token: nil, cookies: [cookie()])
        XCTAssertEqual(req.value(forHTTPHeaderField: "Cookie"), "qy_session=fixture")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Origin"), "https://qiuyiwu.com")
        XCTAssertNil(req.value(forHTTPHeaderField: "Authorization"))
    }
    func testLegacyDeviceCredentialRemainsSupported() throws {
        let req = try CaptureAuthorization.request(url, token: "fixture-device", cookies: [cookie()])
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-device")
        XCTAssertNil(req.value(forHTTPHeaderField: "Cookie"))
    }
    func testCredentialsCannotLeaveCaptureAPI() {
        for address in ["http://qiuyiwu.com/api/zhuazhua/captures", "https://other.example/api/zhuazhua/captures", "https://qiuyiwu.com/api/inside/whoami", "https://qiuyiwu.com:8443/api/zhuazhua/captures",
                        "https://user@qiuyiwu.com/api/zhuazhua/library",
                        "https://qiuyiwu.com/api/zhuazhua/../inside/whoami",
                        "https://qiuyiwu.com/api/zhuazhua/%2e%2e/other",
                        "https://qiuyiwu.com/api/zhuazhua/path%2fwith%2fslash",
                        "https://qiuyiwu.com/api/zhuazhua//other"] {
            XCTAssertThrowsError(try CaptureAuthorization.request(URL(string: address)!, token: "fixture", cookies: [cookie()]))
        }
    }
    func testUnrelatedExpiredAndWrongPathCookiesAreRejected() {
        for item in [cookie("other.example"), cookie(path: "/admin"), cookie(path: "/api/zhua"), cookie(expires: Date(timeIntervalSinceNow: -60))] {
            XCTAssertThrowsError(try CaptureAuthorization.request(url, token: nil, cookies: [item]))
        }
    }
    func testCookiePathBoundaryAndEmptyToken() throws {
        XCTAssertNoThrow(try CaptureAuthorization.request(url, token: "", cookies: [cookie(path: "/api/zhuazhua")]))
        XCTAssertThrowsError(try CaptureAuthorization.request(url, token: nil, cookies: []))
    }
}
