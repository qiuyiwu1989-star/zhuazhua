import AppKit
import SwiftUI
import WebKit
import ServiceManagement

@MainActor
final class CaptureSettings {
    static let shared = CaptureSettings()
    var onOpen: (() -> Void)?
    var onApply: (() -> Void)?
    var onFolder: (() -> Void)?
    private var window: NSWindow?
    private var loginWindow: NSWindow?
    private lazy var loginModel = CaptureLoginModel()
    func show(collection: Bool = false, recordID: String? = nil) {
        onOpen?()
        if collection { WebsiteCapture.shared.showRecords(.all,first:recordID) }
        else { WebsiteCapture.shared.page = 2 }
        if window == nil {
            let view = CaptureSettingsView(model:.shared)
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 720),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            w.title = "爪爪 · 设置"
            w.contentView = NSHostingView(rootView: view)
            w.minSize = NSSize(width: 900, height: 600)
            w.isReleasedWhenClosed = false
            w.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
            w.center(); window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
    func showSync() {
        show()
        WebsiteCapture.shared.page = 1
    }
    func hideForCapture() { window?.orderOut(nil); loginWindow?.orderOut(nil) }
    func closeLogin() { loginWindow?.close() }
    func login() {
        if loginWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 740),
                             styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            w.title = "登录 qiuyiwu.com"
            w.contentView = NSHostingView(rootView: CaptureLoginView(model: loginModel))
            w.isReleasedWhenClosed = false
            w.delegate = loginModel
            w.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
            w.center(); loginWindow = w
        }
        loginModel.load()
        NSApp.activate(ignoringOtherApps: true); loginWindow?.makeKeyAndOrderFront(nil)
    }
}

struct CaptureSettingsView: View {
    @ObservedObject var model: WebsiteCapture
    @ObservedObject private var vault = VaultSync.shared
    @ObservedObject private var events = NoteEvents.shared
    @ObservedObject private var shortcuts = CaptureShortcuts.shared
    @State private var inbox = Inbox.isEnabled
    @State private var clipboard = ClipboardWatcher.isEnabled
    @State private var hover = AppDelegate.opensFromMenuBar
    @State private var peek = AppDelegate.peeksAtNew
    @State private var fullscreen = FullScreen.showLineOver
    @State private var sound = !UserDefaults.standard.bool(forKey: "soundOff")
    @State private var size = Layout.size.rawValue
    @State private var keep = Line.keepOnLine ?? 0
    @State private var startup = SMAppService.mainApp.status == .enabled
    @State private var settingsMessage = ""
    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 18) {
                Label("爪爪", systemImage: "pawprint.fill").font(.title2.bold()).padding(.horizontal, 12)
                List(selection: $model.page) {
                    Section("设置") {
                        Label("通用", systemImage: "gearshape").tag(2)
                        Label("截图与贴图", systemImage: "camera.viewfinder").tag(6)
                        Label("采集与显示", systemImage: "rectangle.topthird.inset.filled").tag(4)
                        Label("同步与存储", systemImage: "icloud").tag(1)
                        Label("快捷键", systemImage: "keyboard").tag(3)
                    }
                    Section("管理") {
                        Label("采集记录", systemImage: "tray.full").tag(0)
                        Label("关于", systemImage: "info.circle").tag(5)
                    }
                }.listStyle(.sidebar)
                Text("图片和笔记先保存在本机").font(.caption).foregroundStyle(.secondary).padding(12)
            }.padding(.top, 20).frame(width: 200)
                .background(Color(nsColor: .windowBackgroundColor))
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                Text(pageTitle).font(.system(size: 25, weight: .bold))
                if model.page == 0 { collection }
                else if model.page == 1 { website }
                else if model.page == 2 || model.page == 4 { preferences }
                else if model.page == 3 { ScrollView { shortcutSettings } }
                else if model.page == 6 { ShotSettings() }
                else { about }
                if model.page == 0 {
                    Divider()
                    Text(model.message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
    private var pageTitle: String {
        switch model.page {
        case 0: "采集记录"
        case 1: "同步与存储"
        case 3: "快捷键"
        case 4: "采集与显示"
        case 5: "关于爪爪"
        case 6: "截图与贴图"
        default: "通用"
        }
    }
    private var about: some View {
        Form {
            AppUpdateSettings()
            Section("爪爪 · 随手采集，慢慢整理") {
                LabeledContent("版本", value: "\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"))")
                Link("版本记录与下载", destination: URL(string: "https://github.com/qiuyiwu1989-star/zhuazhua/releases")!)
                Link("开源代码与问题反馈", destination: URL(string: "https://github.com/qiuyiwu1989-star/zhuazhua")!)
                Text("基于 Tendedero 改造 · MIT 许可").foregroundStyle(.secondary)
            }
        }.formStyle(.grouped)
    }
    private var collection: some View {
        CaptureHistory(model:model,vault:vault,drafts:$model.pictureDrafts)
    }
    private var website: some View {
        let workspaceRetries = model.workspaceRetries
        return Form {
            SyncOverview(model:model,vault:vault,notes:.shared,highlights:.shared)
            Section("原有网站工作区（兼容）") {
                Text("https://qiuyiwu.com").textSelection(.enabled)
                HStack {
                    Button("登录网站") { CaptureSettings.shared.login() }
                    Button("读取工作区") { Task { await model.refreshFolders() } }.disabled(model.working)
                    if model.working { ProgressView().controlSize(.small) }
                }
                if let first = workspaceRetries.first {
                    HStack {
                        Label("工作区另有 \(workspaceRetries.count) 张待重试",systemImage:"arrow.clockwise.circle")
                            .foregroundStyle(.orange)
                        Button("查看待重试图片…") { model.showRecords(.workspace,first:first.id) }
                    }
                }
                Text(model.message).font(.callout).textSelection(.enabled)
                Text("工作区单独保存图片，不影响上方个人库的同步状态。登录会话由 macOS WebKit 管理，爪爪不保存密码。").font(.caption).foregroundStyle(.secondary)
            }
            Section("默认保存位置") {
                Picker("工作区文件夹", selection: $model.selectedFolder) {
                    Text("请选择工作区").tag("")
                    if !model.selectedFolder.isEmpty && !model.folders.contains(where: { $0.id == model.selectedFolder }) {
                        Text("已选工作区（读取列表以验证）").tag(model.selectedFolder)
                    }
                    ForEach(model.folders) { f in Text(String(repeating: "　", count: min(f.depth ?? 0, 8)) + f.name).tag(f.id) }
                }
                Button("创建 / 使用「桌面采集」工作区") { Task { await model.createFolder() } }.disabled(model.working)
                Text("使用网站现有资料库文件夹，不会公开发布图片。").font(.caption).foregroundStyle(.secondary)
            }
            Section("保存方式") {
                Toggle("自动保存之后的新截图到选定工作区", isOn: $model.automatic)
                    .disabled(model.selectedFolder.isEmpty && !model.automatic)
                Text("默认手动保存。自动保存只作用于开启后的新条目；失败保留本地副本，可在采集记录中重试。").font(.caption).foregroundStyle(.secondary)
                Text("上传成功后仍保留本地原件。").font(.caption)
            }
        }.formStyle(.grouped).frame(maxHeight: .infinity)
    }
    private var shortcutSettings: some View {
        VStack(alignment: .leading, spacing: 18) {
            HighlightSettings()
            Divider()
            Text("全局快捷键").font(.headline)
            Text("爪爪运行时，在其他应用及全屏中也可使用。修改后立即生效。").foregroundStyle(.secondary)
            ForEach(CaptureAction.allCases) { action in
                HStack {
                    Text(action.title).frame(width: 160, alignment: .leading)
                    Text(shortcuts.label(action)).font(.system(.body, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("修改…") { shortcuts.change(action) }.help("修改" + action.title + "快捷键")
                    Button("清除") { shortcuts.apply(nil, to: action) }.help("清除" + action.title + "快捷键")
                    Button("恢复默认") { shortcuts.reset(action) }
                }
                Divider()
            }
            Text(shortcuts.message).foregroundStyle(.secondary).textSelection(.enabled)
            Text("区域截图时按空格切换窗口，按 Esc 取消。Mac 的 ⌘⇧3、⌘⇧4、⌘⇧5 继续使用系统截图。")
                .font(.callout).foregroundStyle(.secondary)
            Spacer()
        }.padding(.top, 12).disabled(shortcuts.recording)
    }

    private var preferences: some View {
        Form {
            if model.page == 2 {
            AppUpdateSettings()
            Section("系统") {
                Toggle("登录时启动", isOn: $startup)
                Text("修改后点击下方“应用设置”保存。").font(.caption).foregroundStyle(.secondary)
            }
            Section("本地数据") {
                Button("打开本地原件与笔记目录") { NSWorkspace.shared.open(WebsiteCapture.directory) }
                Text("本地采集不依赖网站登录；换电脑后登录即可验证同步连接。").font(.caption).foregroundStyle(.secondary)
            }
            Section("体验改进") {
                Toggle("发送匿名使用计数", isOn: $events.enabled)
                Text("默认关闭。仅统计笔记打开、导入和同步结果，不发送正文、图片、路径、来源或搜索词。").font(.caption).foregroundStyle(.secondary)
            }
            }
            if model.page == 4 {
            Section("采集") {
                Toggle("接管系统截图保存位置", isOn: $inbox)
                Toggle("收集剪贴板中的图片", isOn: $clipboard)
                Text("自动收集的剪贴板图片只进入本机收纳栏。手动拖入、粘贴到资料库或普通截图时，按同步设置处理。")
                    .font(.caption).foregroundStyle(.secondary)
                Button("添加监听文件夹…") { CaptureSettings.shared.onFolder?() }
                    .disabled(AppDelegate.extraFolders.count >= AppDelegate.maxExtraFolders)
                Text("所选文件夹里的新图片会加入资料库并沿用同步设置。停止监听会保留已有图片。")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(model.unavailableFolders.sorted { $0.path < $1.path },id:\.path) { folder in
                    Label("暂时无法访问「" + folder.lastPathComponent + "」，正在重连。请检查磁盘和文件夹权限。",systemImage:"externaldrive.badge.exclamationmark")
                        .foregroundStyle(.orange).font(.callout).help(folder.path)
                }
                ForEach(AppDelegate.extraFolders, id: \.path) { url in
                    HStack {
                        Text(url.lastPathComponent).help(url.path)
                        Spacer()
                        Button("停止监听") {
                            AppDelegate.extraFolders.removeAll { $0 == url }; CaptureSettings.shared.onApply?()
                            settingsMessage = "已停止监听 \(url.lastPathComponent)"
                        }
                    }
                }
            }
            Section("显示与操作") {
                Toggle("鼠标移到顶部时展开", isOn: $hover)
                Toggle("新截图出现时短暂展开", isOn: $peek)
                Toggle("在全屏应用上显示", isOn: $fullscreen)
                Toggle("交互提示音", isOn: $sound)
                Picker("卡片大小", selection: $size) {
                    Text("小").tag("small"); Text("中").tag("medium"); Text("大").tag("large")
                }
                Picker("栏内保留数量", selection: $keep) {
                    Text("适应屏幕").tag(0)
                    ForEach(Line.keepChoices, id: \.self) { Text("\($0) 张").tag($0) }
                }
            }
            }
            Button("应用设置") {
                if model.page == 2 {
                    do {
                        if startup && SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
                        if !startup && SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
                        settingsMessage = SMAppService.mainApp.status == .requiresApproval ?
                            "请在系统设置的登录项里允许爪爪" : "设置已应用"
                    } catch {
                        startup = SMAppService.mainApp.status == .enabled
                        settingsMessage = "未能修改登录启动设置 · " + error.localizedDescription
                    }
                    return
                }
                Inbox.isEnabled = inbox; ClipboardWatcher.isEnabled = clipboard
                AppDelegate.opensFromMenuBar = hover; AppDelegate.peeksAtNew = peek
                FullScreen.showLineOver = fullscreen
                UserDefaults.standard.set(!sound, forKey: "soundOff")
                Layout.size = Layout.Size(rawValue: size) ?? .medium
                Line.keepOnLine = keep == 0 ? nil : keep
                CaptureSettings.shared.onApply?()
                settingsMessage = "设置已应用"
            }.buttonStyle(.borderedProminent)
            Text(settingsMessage).font(.caption)
                .onChange(of:model.page) { settingsMessage = "" }
        }.formStyle(.grouped).frame(maxHeight: .infinity)
    }
}
