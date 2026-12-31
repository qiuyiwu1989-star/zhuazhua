import AppKit
import SwiftUI

enum ShotPreferences {
    static let destinationKey = "shot.destination"
    static let reviewKey = "shot.review"
    static let copyKey = "shot.copy"
    static let systemCopyKey = "shot.systemCopy"
    static let appKey = "shot.trackApp"
    static var destination:ShotDestination {
        guard let raw = UserDefaults.standard.string(forKey:destinationKey) else { return .library }
        return ShotDestination(rawValue:raw) ?? .personal
    }
    static var review:Bool { UserDefaults.standard.bool(forKey:reviewKey) }
    static var copy:Bool { UserDefaults.standard.object(forKey:copyKey) as? Bool ?? true }
    static var copySystem:Bool { UserDefaults.standard.bool(forKey:systemCopyKey) }
    static var trackApp:Bool { UserDefaults.standard.object(forKey:appKey) as? Bool ?? true }
}

@MainActor
final class ShotStudio {
    static let shared = ShotStudio()
    var prepare:(() -> Void)?
    var onArchived:((URL) -> Void)?
    private(set) var capturing = false
    private var editors:[UUID:ShotEditor] = [:]
    func mayQuit() -> Bool {
        if editors.values.contains(where:{ $0.exporting }) {
            HighlightUI.shared.notice("截图仍在保存，请稍后再退出")
            return false
        }
        let pending = editors.values.filter { !$0.existing || $0.changed }
        guard !pending.isEmpty else { return true }
        let alert = NSAlert()
        alert.messageText = "仍有 \(pending.count) 个截图或标注窗口未保存"
        alert.informativeText = "退出后，尚未保存的截图和修改会丢失。"
        alert.addButton(withTitle:"继续编辑")
        alert.addButton(withTitle:"放弃并退出")
        NSApp.activate(ignoringOtherApps:true)
        if alert.runModal() == .alertSecondButtonReturn { return true }
        pending.first?.window?.makeKeyAndOrderFront(nil)
        return false
    }
    private var delivery:ShotDelivery {
        ShotDelivery(storage:.standard,board:.general) { data,origin in
            let saved = try WebsiteCapture.shared.store(data,source:nil,name:origin.filename,origin:origin,allowAutomatic:true)
            return URL(fileURLWithPath:saved.file)
        }
    }

    /// A cancelled grab must leave the current library search and settings intact.
    /// Keep window identity and stacking order. Never reopen unrelated hidden windows.
    static func hideForSelection(_ hide:() -> Void) -> () -> Void {
        let before = NSApp.orderedWindows.filter { $0.isVisible && !$0.isMiniaturized && !($0 is NSPanel) }
        let key = NSApp.keyWindow
        hide()
        let hidden = before.filter { !$0.isVisible }
        return {
            for window in hidden.reversed() where !window.isVisible && !window.isMiniaturized {
                window.orderFront(nil)
            }
            if let key, hidden.contains(key), key.isVisible && NSApp.isActive { key.makeKey() }
        }
    }

    func start(_ kind:ShotKind = .area, destination:ShotDestination? = nil, review:Bool? = nil) {
        guard !capturing, NSApp.modalWindow == nil else { NSSound.beep(); return }
        let target = destination ?? ShotPreferences.destination
        let annotate = review ?? ShotPreferences.review
        let autoCopy = ShotPreferences.copy
        let app = NSWorkspace.shared.frontmostApplication
        let front = app?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : app?.localizedName
        capturing = true
        HighlightUI.shared.hideToast()
        let excluding = Set((editors.values.compactMap(\.window) + ShotPins.shared.windows).compactMap { CGWindowID(exactly:$0.windowNumber) })
        let pasteCount = NSPasteboard.general.changeCount
        Task { @MainActor in
            defer { capturing = false }
            do {
                let restore = Self.hideForSelection { prepare?() }
                var selected = false
                defer { if !selected { restore() } }
                // Let the menu and collection bar leave the compositor first.
                try await Task.sleep(for:.milliseconds(125))
                let captured = Date()
                let capturedFrame = try await ShotCamera.freeze(kind,destination:target,review:annotate,excluding:excluding)
                ScreenPermission.shared.record(.verified)
                guard let frame = capturedFrame else { return }
                selected = true
                let source = frame.kind == .display ? front : frame.app
                let origin = ShotOrigin(kind:frame.kind,app:ShotPreferences.trackApp ? source : nil,
                                        captured:frame.kind == .window ? Date() : captured)
                if annotate {
                    open(frame.image,marks:[],origin:origin,destination:target,existing:false,autoCopy:autoCopy)
                } else {
                    do {
                        let png = try await Task.detached(priority:.userInitiated) { try ShotRaster.png(frame.image) }.value
                        let result = try delivery.deliver(png,origin:origin,to:target,copy:autoCopy,ifUnchanged:pasteCount)
                        feedback(result,expectedCopy:autoCopy)
                    } catch {
                        // A clipboard race or disk failure must not lose an otherwise good capture.
                        open(frame.image,marks:[],origin:origin,destination:target,existing:false,autoCopy:autoCopy,
                             message:"没有完成保存，可重试。\(error.localizedDescription)")
                    }
                }
            } catch {
                let outcome = ScreenCheck.failure(error)
                ScreenPermission.shared.record(outcome)
                if outcome == .denied { Self.permissionHelp() }
                else { HighlightUI.shared.notice("截图未完成 · \(error.localizedDescription)") }
            }
        }
    }

    static func openPermissionSettings() {
        if let url = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
    private static func permissionHelp() {
        let alert = NSAlert()
        alert.messageText = "允许爪爪截取屏幕"
        alert.informativeText = "请在系统设置的「隐私与安全性 → 屏幕与系统录音」里允许爪爪。按系统提示重新打开后再截图。也可以继续使用 Mac 的系统截图快捷键。"
        alert.addButton(withTitle:"打开系统设置")
        alert.addButton(withTitle:"开关已打开，检查当前应用")
        alert.addButton(withTitle:"暂不")
        NSApp.activate(ignoringOtherApps:true)
        switch alert.runModal() {
        case .alertFirstButtonReturn: openPermissionSettings()
        case .alertSecondButtonReturn: ShotMenu.settings()
        default: break
        }
    }

    func edit(_ url:URL) {
        do {
            let target:ShotDestination = ShotStorage.standard.owns(url) ? .personal : .library
            let flat = try ShotRaster.load(url)
            let row = WebsiteCapture.shared.records.first { $0.file == url.path || $0.source == url.path }
            let source = row?.shotOrigin
            let original = ShotStorage.standard.reopen(flat,destination:target)
            let image = try ShotRaster.image(original?.0 ?? flat)
            open(image,marks:original?.1 ?? [],origin:ShotOrigin(kind:source?.kind,app:source?.app,captured:Date(),edited:true),
                 destination:target,existing:true,autoCopy:ShotPreferences.copy)
        } catch { HighlightUI.shared.notice("无法打开标注 · \(error.localizedDescription)") }
    }

    func open(_ image:CGImage, marks:[ShotMark],origin:ShotOrigin,destination:ShotDestination,
              existing:Bool, autoCopy:Bool,message:String? = nil) {
        let id = UUID()
        let session = ShotEditor(image:image,marks:marks,origin:origin,destination:destination,
                                 existing:existing,autoCopy:autoCopy)
        session.message = message
        session.onClose = { [weak self] in self?.editors[id] = nil }
        session.onDone = { [weak self] png, base, marks, origin, destination, copy in
            guard let self else { throw CancellationError() }
            let result = try self.delivery.deliver(png,origin:origin,to:destination,copy:copy)
            var warning:String?
            if destination != .temporary, !marks.isEmpty {
                do {
                    try ShotStorage.standard.saveLayers(original:ShotRaster.png(base),result:png,marks:marks,to:destination)
                } catch { warning = "成图已保存，图层未保存 · \(error.localizedDescription)" }
            }
            self.feedback(result,expectedCopy:copy,warning:warning)
        }
        editors[id] = session
        session.present()
    }

    private func feedback(_ result:ShotResult, expectedCopy:Bool, warning:String? = nil) {
        switch result.destination {
        case .temporary: HighlightUI.shared.notice("临时截图已复制 · 未归档")
        case .personal: HighlightUI.shared.notice(warning ?? "已存到本机「私密截图」")
        case .library:
            if let file = result.url { onArchived?(file) }
            let message = result.copied ? "已复制 · 已保存到资料库" :
                (expectedCopy ? "已保存 · 未覆盖新的剪贴板内容" : "已保存到资料库")
            CaptureImport.shared.report(warning ?? message,dismissAfter:warning == nil ? 4 : 10)
            if let warning { HighlightUI.shared.notice(warning) }
        }
    }

    func showPersonal() {
        do {
            let store = ShotStorage.standard
            try store.prepare(store.privateFolder)
            NSWorkspace.shared.open(store.privateFolder)
        } catch { HighlightUI.shared.notice("无法打开私密截图文件夹") }
    }
    func editPersonal() {
        do { try ShotStorage.standard.prepare(ShotStorage.standard.privateFolder) }
        catch { HighlightUI.shared.notice("无法打开私密截图文件夹"); return }
        let panel = NSOpenPanel()
        panel.directoryURL = ShotStorage.standard.privateFolder
        panel.allowedContentTypes = [.png]
        panel.prompt = "在本机标注"
        panel.message = "选择私密截图文件夹里的 PNG，编辑后仍只保存在本机。"
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            let folder = ShotStorage.standard.privateFolder.standardizedFileURL.resolvingSymlinksInPath()
            guard url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path == folder.path,
                  (try? url.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink) == false else {
                HighlightUI.shared.notice("请选择私密截图文件夹内的图片"); return
            }
            self?.edit(url)
        }
    }

    func pinLast() {
        guard let shot = WebsiteCapture.shared.records.first(where: { $0.shotOrigin != nil && FileManager.default.fileExists(atPath:$0.file) }) else {
            HighlightUI.shared.notice("还没有归档的截图"); return
        }
        ShotPins.shared.pin(URL(fileURLWithPath:shot.file))
    }
}
