import AppKit
import SwiftUI

enum CaptureScope: String, CaseIterable {
    case all = "全部", highlights = "划线", notes = "笔记", images = "图片"
}

@MainActor final class HighlightUI: NSObject, NSWindowDelegate {
    static let shared = HighlightUI()
    static let bubbleKey = "codexQuoteBubble"
    private var toast: NSPanel?
    static let hidePreviewKey = "codexQuoteHidePreview"
    private var dismiss: Task<Void, Never>?
    private var toastAnchor: QuoteAnchor?
    private var draft: QuoteDraft?
    private var editor: NSPanel?
    private var previous: NSRunningApplication?
    func start() {
        let selector = QuoteSelection.shared
        HighlightLibrary.shared.start()
        selector.onPick = { [weak self] text, app, annotate in self?.save(text, app, annotate: annotate) }
        selector.onNotice = { [weak self] message in self?.notice(message) }
        selector.onDiscussion = { [weak self] text, app in self?.save(text, app, extract: true) }
        selector.configureBubble(UserDefaults.standard.object(forKey: Self.bubbleKey) as? Bool ?? true)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(appChanged(_:)),
                                                          name: NSWorkspace.didActivateApplicationNotification, object: nil)
        NSApp.servicesProvider = self
    }
    @objc func collectQuote(_ board: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        collect(board, annotate:false, error:error)
    }
    @objc func annotateQuote(_ board: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        collect(board, annotate:true, error:error)
    }
    private func collect(_ board:NSPasteboard, annotate:Bool, error:AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard let text = QuotePasteboard.text(in:board) else {
            error.pointee = "请选择可收藏的文字"; return
        }
        save(text,"系统服务",annotate:annotate)
    }
    func save(_ text: String, _ source: String, annotate: Bool = false, extract: Bool = false) {
        do {
            let (row, created) = try HighlightLibrary.shared.add(text, source: source, extract: extract)
            if annotate { show(row.id, edit: true) }
            else {
                let status = extract ? (row.digest == nil ? "已保留选段" : "已摘出重点") : "已划线"
                notice(created ? status : "刚刚已收藏", id: row.id, undo: created)
            }
        } catch { notice("划线失败 · " + error.localizedDescription) }
    }
    @objc private func appChanged(_ event: Notification) { hideToast() }
    private func hideToast() {
        dismiss?.cancel()
        dismiss = nil
        toast?.orderOut(nil)
        toast = nil
        toastAnchor = nil
    }
    func assign(_ itemIDs: [String], to topic: ResearchTopic) {
        guard let added = ResearchTopics.shared.addMissing(itemIDs,to:topic.id) else {
            notice("未能加入主题，请在资料库重试")
            return
        }
        guard !added.isEmpty else { notice("已在「\(topic.name)」中"); return }
        notice("已加入「\(topic.name)」" + (added.count > 1 ? " · \(added.count) 条" : ""), undoLinks: {
            let ok = ResearchTopics.shared.set(added,in:topic.id,included:false)
            HighlightUI.shared.notice(ok ? "已撤销归类，原资料保留" : "未能撤销，请在资料库检查主题")
        })
    }

    func notice(_ text: String, id: String? = nil, undo: Bool = false, undoLinks: (() -> Void)? = nil) {
        hideToast()
        let row = id.flatMap { HighlightLibrary.shared.record($0) }
        let hidden = UserDefaults.standard.bool(forKey: Self.hidePreviewKey)
        let excerpt = hidden ? nil : row.flatMap { QuotePreview.excerpt($0.text) }
        let view = QuoteNotice(text:text,id:id,undo:undo,excerpt:excerpt,extract:row?.kind == "extract",undoLinks:undoLinks)
        let panel = QuoteToastPanel(contentRect: .zero, styleMask: [.borderless,.nonactivatingPanel], backing: .buffered, defer: false)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
        let host = QuoteToastHost(rootView: view)
        panel.contentView = host
        guard let rect = (LinePanel.screenUnderPointer() ?? NSScreen.main)?.visibleFrame else { return }
        let size = host.fittingSize
        panel.setFrame(NSRect(x: rect.maxX - size.width - 22, y: rect.maxY - size.height - 22,
                              width: size.width, height: size.height), display: true)
        if let anchor = QuoteSelection.shared.anchor, id != nil { anchor.position(panel) }
        panel.orderFrontRegardless()
        toast = panel
        toastAnchor = QuoteSelection.shared.anchor ?? QuoteAnchor(end: NSEvent.mouseLocation)
        dismiss = Task { [weak self, weak panel] in
            try? await Task.sleep(for: .milliseconds(id == nil ? 4800 : 5200))
            guard let panel, !Task.isCancelled else { return }
            while !Task.isCancelled && panel.frame.insetBy(dx: -3, dy: -3).contains(NSEvent.mouseLocation) {
                try? await Task.sleep(for: .milliseconds(750))
            }
            if !Task.isCancelled, self?.toast === panel { self?.hideToast() }
        }
    }
    func show(_ id: String, edit: Bool = false) {
        let location = QuoteSelection.shared.anchor ?? toastAnchor ?? QuoteAnchor(end: NSEvent.mouseLocation)
        hideToast()
        guard let row = HighlightLibrary.shared.record(id) else { notice("找不到这条划线"); return }
        let front = NSWorkspace.shared.frontmostApplication
        let sourceApp = front?.bundleIdentifier == Bundle.main.bundleIdentifier ? previous : front
        guard finish(restore: false) else { return }
        previous = sourceApp
        if edit {
            let draft = QuoteDraft(row: row)
            self.draft = draft
            let panel = QuoteNotePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                       backing: .buffered, defer: false)
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = true
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.level = .floating
            panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
            let host = NSHostingView(rootView: QuoteQuickNote(draft: draft))
            panel.contentView = host
            panel.setContentSize(host.fittingSize)
            location.position(panel)
            editor = panel
            panel.delegate = self
            // A nonactivating key panel lets the source app keep its selection.
            panel.makeKeyAndOrderFront(nil)
            return
        }
        previous = nil
        CaptureDrawer.shared.show(highlights:true,quoteID:id)
    }
    func completeNote() {
        guard let id = draft?.id, finish(restore:true) else { return }
        notice("已保存",id:id)
    }
    func close() { _ = finish(restore: true) }
    private func finish(restore: Bool) -> Bool {
        guard draft?.save() != false else {
            if restore { editor?.makeKeyAndOrderFront(nil) }
            return false
        }
        let panel = editor
        panel?.delegate = nil
        editor = nil
        draft = nil
        panel?.orderOut(nil)
        if restore, NSApp.isActive, previous?.isTerminated == false { previous?.activate() }
        previous = nil
        return true
    }
    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSPanel === editor { close() }
    }
    func windowDidResignKey(_ notification: Notification) {
        guard let panel = notification.object as? NSPanel, panel === editor, draft != nil else { return }
        // Click-away should respect the user's new destination, including a
        // different app. Waiting a turn also avoids disrupting an IME popup.
        DispatchQueue.main.async { [weak self, weak panel] in
            guard let panel, self?.editor === panel, !panel.isKeyWindow else { return }
            _ = self?.finish(restore: false)
        }
    }
}

private final class QuoteNotePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.control, .command, .option, .shift])
        if flags == .command, event.keyCode == 36 || event.keyCode == 76 || event.charactersIgnoringModifiers == "w" {
            HighlightUI.shared.completeNote()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
    override func cancelOperation(_ sender: Any?) { HighlightUI.shared.close() }
}

/// Keep a draft independent of background archive matching. A failed write
/// must not replace what the user typed or silently discard it on click-away.
@MainActor private final class QuoteDraft: ObservableObject {
    let id: String
    let excerpt: String?
    @Published private(set) var text: String
    @Published private(set) var failed = false
    private var saved: String
    init(row: Highlight) {
        id = row.id
        text = row.note
        saved = row.note
        excerpt = UserDefaults.standard.bool(forKey: HighlightUI.hidePreviewKey) ? nil
            : QuotePreview.excerpt(row.text, limit: 26)
    }
    func edit(_ value: String) {
        text = value
        _ = save()
    }
    func save() -> Bool {
        if text == saved { failed = false; return true }
        guard HighlightLibrary.shared.annotate(id, note: text) else { failed = true; return false }
        saved = text
        failed = false
        return true
    }
    func revert() { text = saved; failed = false }
}

private struct QuoteQuickNote: View {
    @ObservedObject var draft: QuoteDraft
    @FocusState private var writing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 7) {
                Image(systemName: "highlighter").foregroundStyle(.orange)
                Text(draft.excerpt ?? "已划线 · 我的批注")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1).privacySensitive()
            }
            TextField("写下想法…", text: Binding(get: { draft.text }, set: draft.edit), axis: .vertical)
                .font(.system(size: 15)).lineLimit(4, reservesSpace: true)
                .textFieldStyle(.plain).focused($writing).privacySensitive()
            HStack(spacing: 8) {
                if draft.failed {
                    Text("未保存").foregroundStyle(.orange)
                    Button("放弃未保存的更改") { draft.revert(); HighlightUI.shared.close() }.buttonStyle(.link)
                } else {
                    Label(draft.text.isEmpty ? "原话已保存" : "已自动保存", systemImage: "checkmark").foregroundStyle(.secondary)
                }
                Spacer()
                Button(draft.failed ? "重试" : "完成") { HighlightUI.shared.completeNote() }
                    .keyboardShortcut(.return, modifiers: .command).buttonStyle(.borderedProminent)
            }.font(.caption)
        }
        .padding(15).frame(width: 348)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous).strokeBorder(.quaternary))
        .onAppear { DispatchQueue.main.async { writing = true } }
        .onExitCommand { HighlightUI.shared.close() }
    }
}

private final class QuoteToastPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
private final class QuoteToastHost: NSHostingView<QuoteNotice> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct QuoteNotice: View {
    let text: String
    let id: String?
    let undo: Bool
    let excerpt: String?
    let extract: Bool
    var undoLinks: (() -> Void)?
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: id == nil ? "pawprint.fill" : extract ? "sparkles" : "highlighter")
                .font(.system(size: 15, weight: .medium)).foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(text).font(.system(size: 13, weight: .semibold)).frame(maxWidth: 310, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                if let excerpt {
                    Text(excerpt).font(.callout).foregroundStyle(.secondary).lineLimit(1).privacySensitive()
                }
            }
            if let undoLinks {
                Button("撤销归类",action:undoLinks)
            }
            if let id {
                Button("查看") { HighlightUI.shared.show(id) }.help("回看原话和批注")
                if !extract && undo {
                    Button("批注") { HighlightUI.shared.show(id,edit:true) }
                }
                if undo {
                    Button("撤销") {
                        let ok = HighlightLibrary.shared.remove(id)
                        HighlightUI.shared.notice(ok ? "已撤销 · 可从废纸篓恢复" : "撤销失败")
                    }
                }
            }
        }
        .buttonStyle(.link).padding(.horizontal, 15).padding(.vertical, 11)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .fixedSize()
    }
}

struct HighlightSettings: View {
    @AppStorage(HighlightUI.bubbleKey) private var bubble = true
    @AppStorage(HighlightUI.hidePreviewKey) private var hidePreview = false
    @State private var trusted = QuoteSelection.trusted
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("Codex 对话划线", systemImage: "highlighter").font(.headline)
                Spacer()
                if trusted { Label("辅助功能已允许", systemImage: "checkmark.circle").foregroundStyle(.secondary) }
                else { Button("允许读取选中文字…") { QuoteSelection.shared.requestPermission() } }
            }
            Text(trusted ? "拖选后点「划线」保存原话，点「批注」边读边写。" : "允许后，选中文字就能直接点「划线」或「批注」。")
                .font(.callout).foregroundStyle(.secondary)
            Toggle("在 Codex 或 ChatGPT 中拖选文字后显示划线浮条", isOn: $bubble)
                .onChange(of: bubble) { _, value in
                    QuoteSelection.shared.configureBubble(value)
                }
            Toggle("隐藏划线成功提示中的原文", isOn: $hidePreview)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            trusted = QuoteSelection.trusted
            QuoteSelection.shared.configureBubble(bubble)
        }
    }
}

struct QuoteDetail: View {
    let id: String
    var edit = false
    var standalone = false
    @ObservedObject private var library = HighlightLibrary.shared
    @State private var showContext = false
    @State private var showFull = false
    @State private var copied = false
    @State private var confirm = false
    @FocusState private var focus: Bool
    private func marked(_ message: String, quote: String) -> AttributedString {
        var result = AttributedString(message)
        if let range = result.range(of: quote) {
            result[range].backgroundColor = Color.yellow.opacity(0.40)
            result[range].underlineStyle = .single
        }
        return result
    }
    var body: some View {
        if let row = library.record(id) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Label(row.source, systemImage: row.kind == "discussion" ? "sparkles" : "highlighter").lineLimit(1)
                    Text(row.date.formatted(date: .abbreviated, time: .shortened))
                    Spacer()
                    if library.matching.contains(id) { Text("匹配中…") }
                    else if row.canMatch && row.context == nil {
                        Button(row.status + " · 重试") { library.match(id) }.buttonStyle(.link)
                    } else { Text(row.status) }
                }.font(.callout).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 13) {
                        if !edit {
                            Text(row.heading).font(.system(size: 21, weight: .semibold)).lineLimit(3)
                            if let q = row.context?.question, !q.isEmpty {
                                Text("当时的问题").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                                Text(q).font(.system(size: 15)).lineSpacing(5)
                            }
                        }
                        if let digest = row.digest, digest != row.text {
                            Label("本机摘句", systemImage: "text.quote").foregroundStyle(.secondary)
                            Text(digest).font(.system(size: 16)).lineSpacing(6)
                            Button(showFull ? "收起选段" : "查看完整选段") { showFull.toggle() }.buttonStyle(.link)
                        }
                        if row.digest == nil || row.digest == row.text || showFull {
                            Text(row.byline).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                            Text(row.text).font(.system(size: 16)).lineSpacing(6).lineLimit(edit ? 4 : nil)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                                .background(Color.yellow.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                        }
                        if let c = row.context, !edit {
                            DisclosureGroup("查看原对话片段", isExpanded: $showContext) {
                                if showContext {
                                    VStack(alignment: .leading, spacing: 8) {
                                        Text(c.title).bold()
                                        Text(marked(c.message, quote: row.text)).lineSpacing(6)
                                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 9)
                                }
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
                Label("我的批注 · 自动保存在本机", systemImage: "pencil.line").font(.caption).foregroundStyle(.secondary)
                TextField("写下你自己的想法…", text: Binding(get: { library.record(id)?.note ?? "" }, set: { _ = library.annotate(id, note: $0) }), axis: .vertical)
                    .lineLimit(2...5).textFieldStyle(.roundedBorder).focused($focus)
                if !library.error.isEmpty { Text(library.error).font(.caption).foregroundStyle(.orange) }
                HStack {
                    Button(copied ? "已复制" : (row.kind == "discussion" ? "复制提炼" : "复制原文"), systemImage: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        copied = NSPasteboard.general.setString(row.text, forType: .string)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                    }
                    Button("移到废纸篓", systemImage: "trash", role: .destructive) { confirm = true }
                        .confirmationDialog("要将这条划线和批注移到废纸篓吗？", isPresented: $confirm) {
                            Button("移到废纸篓", role: .destructive) { if library.remove(id) && standalone { HighlightUI.shared.close() } }
                        }
                    Spacer()
                    if standalone {
                        Button("完成") { HighlightUI.shared.close() }.keyboardShortcut(.defaultAction)
                    }
                }
            }.padding(20)
            .onAppear { if edit { focus = true } }
            .onExitCommand { if standalone { HighlightUI.shared.close() } else { CaptureDrawer.shared.hide() } }
        } else { ContentUnavailableView("请选择一条划线", systemImage: "highlighter") }
    }
}
