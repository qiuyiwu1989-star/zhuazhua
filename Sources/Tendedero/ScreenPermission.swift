import SwiftUI
import ScreenCaptureKit

/// Preflight is a hint about this process, not a reading of the switch in Settings.
/// On an explicit test or capture, use ScreenCaptureKit's actual result.
enum ScreenCheck: Equatable {
    case checking, allowed, unconfirmed, verified, denied, unavailable(String)

    static func preflight(_ value: Bool) -> ScreenCheck { value ? .allowed : .unconfirmed }
    static func service(displayCount: Int) -> ScreenCheck {
        displayCount > 0 ? .verified : .unavailable("系统没有返回可用的屏幕，请检查显示器后重试。")
    }
    static func failure(_ error: Error) -> ScreenCheck {
        let code = error as NSError
        if code.domain == SCStreamErrorDomain && code.code == SCStreamError.Code.userDeclined.rawValue {
            return .denied
        }
        return .unavailable(error.localizedDescription)
    }
    var title: String {
        switch self {
        case .checking: "正在检查截屏权限…"
        case .allowed: "系统已允许截屏"
        case .verified: "已验证，可访问屏幕"
        case .unconfirmed: "当前尚未确认截屏权限"
        case .denied: "系统未允许当前的爪爪截屏"
        case .unavailable: "截图服务暂不可用"
        }
    }
    var ready: Bool { self == .verified || self == .allowed }
}

@MainActor
final class ScreenPermission: ObservableObject {
    static let shared = ScreenPermission()
    @Published private(set) var state: ScreenCheck = .checking
    @Published private(set) var testing = false
    @Published private(set) var lastTested: Date?
    private var generation = 0

    func refresh() {
        refresh(preflight:CGPreflightScreenCaptureAccess())
    }
    func refresh(preflight:Bool) {
        guard !testing else { return }
        // Returning from a system dialog may deliver a stale preflight value.
        // Keep the last measured result with its time, and flag any discrepancy.
        if lastTested != nil {
            if case .unavailable = state { return }
            if state == .verified || state == .denied {
                preflightDiffers = preflight != state.ready
                return
            }
        }
        state = .preflight(preflight)
    }
    @Published private(set) var preflightDiffers = false
    func record(_ outcome:ScreenCheck) {
        generation += 1
        state = outcome
        preflightDiffers = false
        lastTested = Date()
        testing = false
    }
    func test() {
        guard !testing else { return }
        testing = true
        preflightDiffers = false
        state = .checking
        lastTested = nil
        generation += 1
        let current = generation
        Task {
            do {
                // Query available displays only. No screenshot, disk write or microphone.
                let info = try await SCShareableContent.excludingDesktopWindows(true,onScreenWindowsOnly:true)
                if current == generation { record(.service(displayCount:info.displays.count)) }
            } catch {
                if current == generation { record(.failure(error)) }
            }
        }
        Task {
            try? await Task.sleep(for:.seconds(25))
            guard current == generation, testing else { return }
            record(.unavailable("检测超时。若系统正在询问权限，处理后再检测一次。"))
        }
    }

    static var appURL:URL? {
        let url = Bundle.main.bundleURL
        guard url.pathExtension == "app", Bundle.main.bundleIdentifier == "com.qiuyiwu.capture" else { return nil }
        return url
    }

    /// Called only on a user-requested restart after all quit guards accepted.
    /// Pass the path as data; never interpolate a path into a shell program.
    static func scheduleReopen() throws {
        guard let appURL else { throw CocoaError(.fileNoSuchFile) }
        let child = Process()
        child.executableURL = URL(fileURLWithPath:"/bin/sh")
        child.arguments = ["-c", """
            i=0
            while [ "$i" -lt 150 ]; do
                i=$((i+1))
                if ! kill -0 "$1" 2>/dev/null; then
                    exec /usr/bin/open "$2" --args --show-screenshot-settings
                fi
                /bin/sleep 0.2
            done
            """, "reopen", String(ProcessInfo.processInfo.processIdentifier),appURL.path]
        try child.run()
    }
}

struct ScreenPermissionRow: View {
    @ObservedObject private var access = ScreenPermission.shared

    var body: some View {
        let state = access.state
        VStack(alignment:.leading,spacing:10) {
            HStack {
                if access.testing { ProgressView().controlSize(.small) }
                Label(access.preflightDiffers ? "系统预检与上次检测结果不同，请重新检测" : state.title,
                      systemImage:access.preflightDiffers ? "arrow.clockwise" : state.ready ? "checkmark.circle.fill" : "lock")
                    .foregroundStyle(access.preflightDiffers ? Color.orange : state.ready ? Color.green : state == .checking ? Color.secondary : Color.orange)
                Spacer()
                Button("检测截屏权限") { access.test() }.disabled(access.testing)
                Button("系统设置…",action:ShotStudio.openPermissionSettings)
            }
            if let date = access.lastTested {
                Text("上次检测 " + date.formatted(date:.omitted,time:.standard) + (access.preflightDiffers ? " · " + state.title : ""))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if case .unavailable(let reason) = state {
                Text(reason).font(.callout).textSelection(.enabled)
            }
            if (!state.ready || access.preflightDiffers) && !access.testing {
                Text("检测只查询可用屏幕，不截取画面。首次使用时请按系统提示允许。开关已打开时，请完全退出并重新打开爪爪，再点检测。")
                    .font(.callout).fixedSize(horizontal:false,vertical:true)
                if let url = ScreenPermission.appURL {
                    HStack {
                        Button("定位当前应用") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        Button("退出并重新打开") { (NSApp.delegate as? AppDelegate)?.restartForScreenAccess() }
                    }
                    Text(url.path).textSelection(.enabled).font(.caption).foregroundStyle(.secondary)
                    Text("更新后仍无法使用时，检查「隐私与安全性 → 屏幕与系统录音」，移除失效的旧条目，再添加上面的应用。")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                }
            }
        }
        .onAppear { access.refresh() }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in
            access.refresh()
        }
    }
}
