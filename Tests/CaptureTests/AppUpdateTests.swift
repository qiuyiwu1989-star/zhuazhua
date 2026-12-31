import XCTest
@testable import Tendedero

final class AppUpdateTests: XCTestCase {
    func testSemanticOrdering() {
        XCTAssertTrue(AppRelease.newer("0.2.10", than: "0.2.9"))
        XCTAssertFalse(AppRelease.newer("0.2.3", than: "0.2.3"))
        XCTAssertFalse(AppRelease.newer("0.2.2", than: "0.2.3"))
        XCTAssertFalse(AppRelease.newer("invalid", than: "0.2.3"))
    }
    func testLocalBuildCanUpgradeButNeverDowngrade() {
        XCTAssertTrue(AppRelease.newer("0.6.0",than:"0.5.0-local"))
        XCTAssertTrue(AppRelease.newer("0.10.0",than:"0.6.0-local"))
        XCTAssertFalse(AppRelease.newer("0.2.4",than:"0.6.0-local"))
        XCTAssertFalse(AppRelease.newer("0.6.0",than:"0.6.0-local"))
        XCTAssertNil(AppRelease.installedComponents("0.6.0-local-local"))
        XCTAssertNil(AppRelease.installedComponents("0.6.+2"))
        XCTAssertNil(AppRelease.components("0.7.0-local"))
        XCTAssertFalse(AppRelease.newer("0.7.0-local",than:"0.6.0-local"))
    }
    func testDownloadMustMatchOfficialVersionAsset() {
        let name = "ZhuaZhua-0.2.3-macOS.zip"
        func release(_ url: String) -> AppRelease {
            AppRelease(tag_name: "v0.2.3", html_url: "", body: nil, draft: false, prerelease: true,
                       assets: [.init(name: name, browser_download_url: url)])
        }
        XCTAssertNotNil(release("https://github.com/qiuyiwu1989-star/zhuazhua/releases/download/v0.2.3/" + name).downloadURL)
        XCTAssertNil(release("https://example.com/" + name).downloadURL)
        XCTAssertNil(release("https://github.com/other/repo/releases/download/v0.2.3/" + name).downloadURL)
    }

    func testPrivateBuildReportsPublicVersionWithoutOfferingDowngrade() {
        let version = AppRelease(tag_name:"v0.8.0",html_url:"",body:nil,draft:false,prerelease:true,assets:[])
        XCTAssertTrue(version.status(installed:"0.11.0").contains("无需降级"))
        XCTAssertTrue(version.status(installed:"0.11.0").contains("0.8.0"))
        XCTAssertTrue(version.status(installed:"0.8.0").contains("最新预览版"))
        XCTAssertTrue(version.status(installed:"0.7.0").contains("发现"))
        XCTAssertTrue(version.status(installed:"other").contains("无法识别"))
    }

    func testOnlyExactReleaseTagAndDownloadAddressAreAccepted() {
        func release(_ tag:String,_ link:String, draft:Bool = false) -> AppRelease {
            AppRelease(tag_name:tag,html_url:"",body:nil,draft:draft,prerelease:false,
                       assets:[.init(name:"ZhuaZhua-1.2.3-macOS.zip",browser_download_url:link)])
        }
        let link = "https://github.com/qiuyiwu1989-star/zhuazhua/releases/download/v1.2.3/ZhuaZhua-1.2.3-macOS.zip"
        XCTAssertNotNil(release("v1.2.3",link).downloadURL)
        XCTAssertNil(release("v1.2.3",link,draft:true).downloadURL)
        for change in [link+"?redirect",link+"#fragment",
                       link.replacingOccurrences(of:"github.com",with:"github.com:8443"),
                       link.replacingOccurrences(of:"github.com",with:"test@github.com"),
                       link.replacingOccurrences(of:"github.com",with:"github.com.example.org"),
                       link.replacingOccurrences(of:"macOS",with:"mac%4FS")] {
            XCTAssertNil(release("v1.2.3",change).downloadURL)
        }
        XCTAssertNil(release("vv1.2.3",link.replacingOccurrences(of:"v1.",with:"vv1.")).downloadURL)
        XCTAssertNil(AppRelease.components("1.02.3"))
    }
}
