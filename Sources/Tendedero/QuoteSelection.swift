import AppKit
import ApplicationServices
import Carbon

/// Selection access is strictly on demand. The optional bubble only inspects a
/// drag in a known chat app. Only an explicit action starts a selection read.
@MainActor
final class QuoteSelection {
    static let shared = QuoteSelection()
    static var trusted: Bool { AXIsProcessTrusted() }
    var onPick: ((String, String, Bool) -> Void)?
    var onDiscussion: ((String, String) -> Void)?
    var onNotice: ((String) -> Void)?
    /// Valid only during the current synchronous onPick/onDiscussion callback.
    private(set) var anchor: QuoteAnchor?

    private var busy = false
    private var events: Any?
    private var manualMenu = false
    private var waitingForMenu = false
    private var pendingCopy: Task<Void,Never>?
    private var cancelMouse: Any?
    private var activation: NSObjectProtocol?
    private var drag: (pid: pid_t, point: NSPoint)?
    private var bubble: QuotePanel?
    private var bubbleTask: Task<Void, Never>?
    private static let manualTip = "可先复制，再用「收藏剪贴板文字」（默认 ⌃⌥V）。"
    private static let blockedTip = "受保护的内容，未采集。"
    private static let busyTip = "正在读取上一段，这次没有收藏。请稍后再试。"

    private init() {}

    func requestPermission() {
        guard !Self.trusted else { onNotice?("已允许爪爪使用辅助功能"); return }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func capture(annotate: Bool) { grab(annotate ? .annotate : .mark) }

    func captureDiscussion() { grab(.discussion) }

    /// This is the only action allowed to use a pre-existing clipboard entry.
    /// A previously copied passage need not belong to the foreground app.
    func captureClipboard(annotate: Bool) {
        hideBubble()
        guard !busy else { onNotice?(Self.busyTip); return }
        guard !IsSecureEventInputEnabled(),
              !QuoteAccess.isProtectedApp(NSWorkspace.shared.frontmostApplication?.bundleIdentifier) else {
            onNotice?(Self.blockedTip); return
        }
        guard let text = QuotePasteboard.text(in: .general) else {
            onNotice?("剪贴板没有可用的普通文字，请重新复制。"); return
        }
        onPick?(text, "剪贴板", annotate)
    }

    fileprivate enum Action { case mark, annotate, discussion }

    private func grab(_ action: Action, selection:QuoteAnchor? = nil) {
        hideBubble()
        guard !busy else { onNotice?(Self.busyTip); return }
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            onNotice?("请在原应用中选中文字，按划线快捷键。"); return
        }
        guard !QuoteAccess.isProtectedApp(app.bundleIdentifier), !IsSecureEventInputEnabled() else {
            onNotice?(Self.blockedTip); return
        }
        let pid = app.processIdentifier
        let chat = QuoteAccess.isChat(app.bundleIdentifier)
        let point = NSEvent.mouseLocation
        guard Self.trusted else {
            if chat { waitForCopy(action, app:app, at:QuoteAnchor(end:point)) }
            else { onNotice?("请在系统设置中允许爪爪使用辅助功能。" + Self.manualTip) }
            return
        }
        busy = true
        Task {
            defer { busy = false }
            let result = await QuoteAccess.read(pid: pid, chat: chat, locate: action == .annotate)
            guard isFront(pid) else { return }
            let text: String?
            var location = selection ?? QuoteAnchor(end: point)
            switch result {
            case let .selected(value, bounds):
                text = value
                if let bounds, let top = NSScreen.screens.first?.frame.maxY {
                    location = QuoteAnchor(start: NSPoint(x: bounds.minX, y: top - bounds.minY),
                                           end: NSPoint(x: bounds.midX, y: top - bounds.maxY))
                }
            case .protected: onNotice?(Self.blockedTip); return
            case .empty: text = nil
            case .needsCopy: text = await copySelection(pid: pid, bundleID: app.bundleIdentifier)
            }
            guard isFront(pid) else { return }
            guard let text else {
                onNotice?("没有读到选中文字。" + Self.manualTip); return
            }
            deliver(action, text: text, app: app, at: location)
        }
    }

    private func deliver(_ action: Action, text: String, app: NSRunningApplication, at location: QuoteAnchor, manual:Bool = false) {
        anchor = location
        defer { anchor = nil }
        let source = manual ? "剪贴板" : app.bundleIdentifier == "com.openai.codex" ? "Codex" : (app.localizedName ?? "Mac")
        switch action {
        case .discussion: onDiscussion?(text, source)
        case .mark, .annotate: onPick?(text, source, action == .annotate)
        }
    }

    private func isFront(_ pid: pid_t) -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == pid &&
            Self.trusted && !IsSecureEventInputEnabled()
    }

    /// Explicit shortcut only. Target the source process, never whichever app
    /// happens to be active later. Do not clear or seed the user's clipboard.
    private func copySelection(pid: pid_t, bundleID: String?) async -> String? {
        let board = NSPasteboard.general
        guard let saved = QuotePasteboard(snapshot: board),
              let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: false),
              isFront(pid), board.changeCount == saved.generation else { return nil }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.postToPid(pid)
        up.postToPid(pid)
        for _ in 0..<24 {
            try? await Task.sleep(for: .milliseconds(25))
            guard isFront(pid) else { return nil }
            let changed = board.changeCount
            guard changed != saved.generation else { continue }
            // A copy can clear the board briefly while the source writes it.
            if board.pasteboardItems?.isEmpty == true { continue }
            guard QuotePasteboard.canReplaceCopy(in: board, from: bundleID) else { return nil }
            let text = QuotePasteboard.text(in: board, after: saved.generation)
            guard board.changeCount == changed else { return nil }
            // An image selection may also respond to copy. Restore the old
            // contents in that case, but never treat the image as a quote.
            saved.restore(in: board, replacing: changed)
            return text
        }
        return nil
    }

    // With no AX permission, an explicit request arms one short-lived copy.
    // A new drag, click elsewhere, app change or timeout disarms it.
    private func waitForCopy(_ action: Action, app: NSRunningApplication, at location: QuoteAnchor) {
        let board = NSPasteboard.general
        let previous = board.changeCount
        let pid = app.processIdentifier
        let prompt = QuotePanel(waiting:true) { [weak self] button in
            self?.hideBubble()
            if button == .mark { self?.requestPermission() }
        }
        bubble = prompt
        prompt.show(at:location)
        if events == nil {
            cancelMouse = NSEvent.addGlobalMonitorForEvents(matching:[.leftMouseDown,.rightMouseDown,.scrollWheel]) { [weak self] _ in
                self?.hideBubble()
            }
        }
        pendingCopy = Task {
            let deadline = ContinuousClock.now.advanced(by:.seconds(6))
            while ContinuousClock.now < deadline {
                try? await Task.sleep(for:.milliseconds(70))
                guard !Task.isCancelled else { return }
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                      !IsSecureEventInputEnabled(), ContinuousClock.now < deadline else { break }
                guard board.changeCount != previous, board.pasteboardItems?.isEmpty != true else { continue }
                let text = QuotePasteboard.freshCopy(in:board, after:previous, from:app.bundleIdentifier)
                hideBubble()
                guard let text else { onNotice?("未收到可收藏的文字"); return }
                deliver(action,text:text,app:app,at:location,manual:true)
                return
            }
            hideBubble()
        }
    }

    // MARK: - Optional chat-only drag affordance

    func configureBubble(_ enabled: Bool) {
        hideBubble()
        if let events { NSEvent.removeMonitor(events); self.events = nil }
        if let activation {
            NSWorkspace.shared.notificationCenter.removeObserver(activation)
            self.activation = nil
        }
        guard enabled else { return }
        events = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown, .scrollWheel]
        ) { [weak self] event in
            self?.handleMouse(event)
        }
        activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.hideBubble() }
        }
    }

    private func handleMouse(_ event: NSEvent) {
        // A context menu can be native or drawn by the chat web view. Keep
        // the prompt through one menu click, but never save from that click.
        if waitingForMenu && event.type == .rightMouseDown {
            manualMenu = true
            bubble?.orderOut(nil)
            return
        }
        if manualMenu && event.type == .leftMouseDown { return }
        if manualMenu && event.type == .leftMouseUp { manualMenu = false; return }
        if event.type == .scrollWheel || event.type == .rightMouseDown { hideBubble(); return }
        let start = drag
        hideBubble()
        guard !busy, let app = NSWorkspace.shared.frontmostApplication,
              QuoteAccess.isChat(app.bundleIdentifier), !IsSecureEventInputEnabled() else { return }
        let point = NSEvent.mouseLocation, pid = app.processIdentifier
        if event.type == .leftMouseDown { drag = (pid, point); return }
        guard let start, start.pid == pid,
              QuoteAccess.isSelectionGesture(from:start.point,to:point,clicks:event.clickCount) else { return }
        let location = QuoteAnchor(start:start.point,end:point)
        let manual = !Self.trusted
        let generation = manual ? NSPasteboard.general.changeCount : nil
        waitingForMenu = manual
        bubbleTask = Task {
            try? await Task.sleep(for:.milliseconds(110))
            guard !Task.isCancelled, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                  !IsSecureEventInputEnabled() else { return }
            var ticket: CopyTicket?
            if let generation {
                // Only observe the generation number. Reading the text requires
                // a second, explicit tap on Save or Annotate.
                let guide = QuotePanel(guide:true) { [weak self] action in
                    self?.hideBubble()
                    if action == .annotate { self?.requestPermission() }
                }
                bubble = guide
                if !manualMenu { guide.show(at:location) }
                let limit = ContinuousClock.now.advanced(by:.seconds(20))
                while NSPasteboard.general.changeCount == generation && ContinuousClock.now < limit {
                    try? await Task.sleep(for:.milliseconds(95))
                    guard !Task.isCancelled else { return }
                    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                          !IsSecureEventInputEnabled() else { hideBubble(); return }
                }
                guide.orderOut(nil)
                guard NSPasteboard.general.changeCount != generation else { hideBubble(); return }
                try? await Task.sleep(for:.milliseconds(110))
                guard !Task.isCancelled else { return }
                waitingForMenu = false
                manualMenu = false
                ticket = CopyTicket(previous:generation, current:NSPasteboard.general.changeCount)
            }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                  !IsSecureEventInputEnabled() else { hideBubble(); return }
            let panel = QuotePanel { [weak self, ticket] action in
                guard let self else { return }
                self.hideBubble()
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                      !IsSecureEventInputEnabled() else { return }
                if let ticket {
                    guard let text = ticket.read(.general,from:app.bundleIdentifier) else {
                        self.onNotice?("复制内容已变更或不可用，请重新选中文字。")
                        return
                    }
                    self.deliver(action,text:text,app:app,at:location,manual:true)
                } else { self.grab(action,selection:location) }
            }
            bubble = panel
            panel.show(at: location)
            try? await Task.sleep(for: .seconds(8))
            while !Task.isCancelled && panel.frame.insetBy(dx: -3, dy: -3).contains(NSEvent.mouseLocation) {
                try? await Task.sleep(for: .milliseconds(700))
            }
            if !Task.isCancelled { hideBubble() }
        }
    }

    private func hideBubble() {
        manualMenu = false
        waitingForMenu = false
        pendingCopy?.cancel()
        pendingCopy = nil
        if let cancelMouse { NSEvent.removeMonitor(cancelMouse); self.cancelMouse = nil }
        drag = nil
        bubbleTask?.cancel()
        bubbleTask = nil
        bubble?.orderOut(nil)
        bubble = nil
    }
}

/// AppKit screen coordinates. Prefer the outside edge of the drag, then
/// the opposite edge of the entire selection, including on secondary screens.
struct QuoteAnchor {
    var start: NSPoint? = nil
    let end: NSPoint

    func origin(size: NSSize, in area: NSRect) -> NSPoint {
        let first = start ?? end
        let below = min(first.y, end.y) - size.height - 16
        let above = max(first.y, end.y) + 16
        let fitsBelow = below >= area.minY
        let fitsAbove = above + size.height <= area.maxY
        let y: CGFloat
        var x = end.x - size.width / 2
        if fitsBelow && (end.y < first.y - 4 || !fitsAbove) {
            y = below
        } else if fitsAbove {
            y = above
        } else {
            // For a very tall selection, offset horizontally if possible.
            x = end.x < area.midX ? end.x + 18 : end.x - size.width - 18
            y = end.y - size.height / 2
        }
        return NSPoint(x: max(area.minX, min(x, area.maxX - size.width)),
                       y: max(area.minY, min(y, area.maxY - size.height)))
    }

    @MainActor func position(_ panel: NSPanel) {
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(end) }) ?? NSScreen.main else { return }
        panel.setFrameOrigin(origin(size: panel.frame.size, in: screen.visibleFrame.insetBy(dx: 10, dy: 10)))
    }
}

/// Only a short, single-line prefix belongs in an overlay. Skip the preview
/// altogether if the surrounding text looks like credentials or contact info.
enum QuotePreview {
    static func excerpt(_ text: String, limit: Int = 18) -> String? {
        guard limit > 0 else { return nil }
        let head = text.prefix(160)
        let clean = head.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !clean.isEmpty,
              !clean.unicodeScalars.contains(where: { $0.properties.isBidiControl || ($0.value != 0x200D && CharacterSet.controlCharacters.contains($0)) }),
              clean.range(of: #"(?i)密码|验证码|口令|密钥|令牌|手机号|身份证|secret|passw(?:or)?d|token|bearer|api[-_ ]?key|@|://|www\.|/Users/|[0-9][0-9 -]{5,}|[a-z0-9_-]{20,}"#, options: .regularExpression) == nil
        else { return nil }
        return String(clean.prefix(limit)) + (clean.count > limit || head.endIndex != text.endIndex ? "…" : "")
    }
}

enum QuoteAccess {
    enum Result: Sendable { case selected(String, CGRect?), empty, needsCopy, protected }

    static func isSelectionGesture(from start:NSPoint, to end:NSPoint, clicks:Int) -> Bool {
        clicks >= 2 || hypot(start.x-end.x,start.y-end.y) >= 5
    }

    static func isChat(_ bundleID: String?) -> Bool {
        ["com.openai.codex", "com.openai.chat"].contains(bundleID?.lowercased() ?? "")
    }

    static func isProtectedApp(_ bundleID: String?) -> Bool {
        guard let id = bundleID?.lowercased() else { return false }
        return ["password", "keychainaccess", "bitwarden", "keepass", "securityagent",
                "dashlane", "lastpass", "strongbox"].contains(where: id.contains)
    }

    static func isText(_ value: String) -> Bool {
        value.utf8.count <= 512 * 1024 && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// AX IPC can block if an editor is busy. All UI and pasteboard operations
    /// remain on the main actor, but AX queries are bounded and off the UI thread.
    static func read(pid: pid_t, chat: Bool, locate: Bool = false) async -> Result {
        await Task.detached(priority: .userInitiated) { () -> Result in
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.2)
            guard let focused = attribute(app, kAXFocusedUIElementAttribute),
                  CFGetTypeID(focused) == AXUIElementGetTypeID() else {
                return chat ? .needsCopy : .empty
            }
            let element = focused as! AXUIElement
            AXUIElementSetMessagingTimeout(element, 0.2)
            guard attribute(element, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
                  attribute(element, "AXProtectedContent") as? Bool != true else { return .protected }
            let selected = attribute(element, kAXSelectedTextAttribute) as? String
            if !locate, let text = selected, !text.isEmpty {
                return isText(text) ? .selected(text, nil) : .empty
            }
            if let raw = attribute(element, kAXSelectedTextRangeAttribute),
               CFGetTypeID(raw) == AXValueGetTypeID() {
                let rangeValue = raw as! AXValue
                var range = CFRange()
                if AXValueGetType(rangeValue) == .cfRange, AXValueGetValue(rangeValue, .cfRange, &range) {
                    let bounds = locate && range.length > 0 ? selectionBounds(element, rangeValue) : nil
                    if let text = selected, !text.isEmpty {
                        return isText(text) ? .selected(text, bounds) : .empty
                    }
                    guard range.length > 0 else { return chat ? .needsCopy : .empty }
                    var result: CFTypeRef?
                    if AXUIElementCopyParameterizedAttributeValue(
                        element, kAXStringForRangeParameterizedAttribute as CFString, rangeValue, &result
                    ) == .success, let text = result as? String, isText(text) { return .selected(text, bounds) }
                    return .needsCopy
                }
            }
            if let text = selected, !text.isEmpty { return isText(text) ? .selected(text, nil) : .empty }
            // Some editors copy an entire unselected line on ⌘C. Fall back only
            // in chat clients or when AX has reported a non-empty range.
            return chat ? .needsCopy : .empty
        }.value
    }

    private static func selectionBounds(_ element: AXUIElement, _ range: AXValue) -> CGRect? {
        var value: CFTypeRef?
        var rect = CGRect.zero
        guard AXUIElementCopyParameterizedAttributeValue(element, kAXBoundsForRangeParameterizedAttribute as CFString, range, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(value as! AXValue, .cgRect, &rect), !rect.isEmpty,
              rect.midX.isFinite, rect.midY.isFinite else { return nil }
        return rect
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }
}

/// A short-lived in-memory backup for an explicit copy. If an item is private,
/// transient or not reproducible, leave it alone and offer the manual route.
@MainActor
struct QuotePasteboard {
    let generation: Int
    private var items: [NSPasteboardItem] = []
    static let privateTypes: Set<NSPasteboard.PasteboardType> = [
        .init("org.nspasteboard.ConcealedType"), .init("org.nspasteboard.TransientType"),
        .init("org.nspasteboard.AutoGeneratedType"), .init("com.agilebits.onepassword")
    ]

    init?(snapshot board: NSPasteboard) {
        generation = board.changeCount
        guard let entries = board.pasteboardItems, entries.count <= 16,
              entries.allSatisfy({ Self.privateTypes.isDisjoint(with: $0.types) }) else { return nil }
        var remaining = 8 * 1024 * 1024
        for original in entries {
            let clone = NSPasteboardItem()
            guard !original.types.isEmpty else { return nil }
            for type in original.types {
                guard let bytes = original.data(forType: type), bytes.count <= remaining,
                      clone.setData(bytes, forType: type) else { return nil }
                remaining -= bytes.count
            }
            items.append(clone)
        }
        guard board.changeCount == generation else { return nil }
    }

    static func freshCopy(in board:NSPasteboard, after previous:Int, from bundleID:String?) -> String? {
        let current = board.changeCount
        guard current != previous, canReplaceCopy(in:board,from:bundleID),
              let value = text(in:board,after:previous), board.changeCount == current else { return nil }
        return value
    }

    static func canReplaceCopy(in board: NSPasteboard, from bundleID: String?) -> Bool {
        guard let entries = board.pasteboardItems, !entries.isEmpty else { return false }
        return entries.allSatisfy { item in
            guard privateTypes.isDisjoint(with: item.types) else { return false }
            if let source = item.string(forType: .init("org.nspasteboard.source")), !source.isEmpty {
                return source == bundleID
            }
            return true
        }
    }

    static func text(in board: NSPasteboard, after previous: Int? = nil) -> String? {
        let count = board.changeCount
        guard count != previous, let entries = board.pasteboardItems, entries.count == 1,
              let item = entries.first, privateTypes.isDisjoint(with: item.types),
              !ShotClipboard.representsFile(item.types), let text = item.string(forType: .string),
              QuoteAccess.isText(text), count == board.changeCount else { return nil }
        return text
    }

    func restore(in board: NSPasteboard, replacing generationToReplace: Int) {
        guard generationToReplace != generation, board.changeCount == generationToReplace else { return }
        let cleared = board.clearContents()
        if !items.isEmpty && board.changeCount == cleared { board.writeObjects(items) }
    }
}

struct CopyTicket {
    let previous: Int
    let current: Int
    @MainActor func read(_ board:NSPasteboard, from source:String?) -> String? {
        guard current != previous, board.changeCount == current,
              let value = QuotePasteboard.freshCopy(in:board,after:previous,from:source),
              board.changeCount == current else { return nil }
        return value
    }
}

private final class QuoteButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class QuotePanel: NSPanel {
    private let onAction: (QuoteSelection.Action) -> Void
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(waiting:Bool = false, guide:Bool = false, onAction: @escaping (QuoteSelection.Action) -> Void) {
        self.onAction = onAction
        super.init(contentRect: NSRect(x: 0, y: 0, width: waiting ? 306 : guide ? 276 : 164, height: 40),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        let surface = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
        surface.state = .active
        surface.material = .popover
        surface.wantsLayer = true
        surface.layer?.cornerRadius = 12
        surface.layer?.masksToBounds = true
        let actions = waiting ? [("开启直接划线…","hand.raised"),("或按 ⌘C 保存   ×","doc.on.doc")] :
            guide ? [("先右键复制原文","doc.on.doc"),("开启直接划线…","hand.raised")] :
            [("划线","highlighter"), ("批注","square.and.pencil")]
        let width = (frame.width - 8) / CGFloat(actions.count)
        for (i, item) in actions.enumerated() {
            let button = QuoteButton(frame:NSRect(x:4 + CGFloat(i)*width,y:4,width:width,height:32))
            if guide && i == 0 {
                let label = NSTextField(labelWithString:item.0)
                label.frame = NSRect(x:12,y:11,width:122,height:18)
                label.alignment = .center
                label.font = .systemFont(ofSize:13,weight:.medium)
                surface.addSubview(label)
                continue
            }
            button.title = item.0
            button.image = NSImage(systemSymbolName: item.1, accessibilityDescription: nil)
            button.imagePosition = .imageLeading
            button.font = .systemFont(ofSize: 13, weight: .medium)
            button.contentTintColor = i == 0 && !waiting ? .systemOrange : .labelColor
            button.bezelStyle = .accessoryBarAction
            button.showsBorderOnlyWhileMouseInside = true
            button.target = self
            button.tag = i
            button.action = #selector(selected(_:))
            surface.addSubview(button)
        }
        contentView = surface
    }

    func show(at location: QuoteAnchor) {
        location.position(self)
        orderFrontRegardless()
    }

    @objc private func selected(_ sender: NSButton) {
        onAction(sender.tag == 0 ? .mark : .annotate)
    }
}
