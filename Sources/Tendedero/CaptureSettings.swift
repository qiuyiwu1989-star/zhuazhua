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
        WebsiteCapture.shared.page = collection ? 0 : 2
        if let recordID { WebsiteCapture.shared.selection = recordID }
        if window == nil {
            let view = CaptureSettingsView(model: .shared, initialCollection: collection)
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
    func hideForCapture() { window?.orderOut(nil); loginWindow?.orderOut(nil) }
    func restoreSession() {
        if VaultSync.shared.automatic { loginModel.load() }
    }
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
    let initialCollection: Bool
    @State private var note = ""
    @State private var tags = ""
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
                if model.page == 0 || model.page == 1 {
                    Divider()
                    Text(model.message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onAppear {
            let r = model.records.first { $0.id == model.selection }
            note = r?.note ?? ""; tags = r?.tags ?? ""
        }
        .onChange(of: model.selection) { _, id in
            let r = model.records.first { $0.id == id }
            note = r?.note ?? ""; tags = r?.tags ?? ""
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
        HStack(alignment: .top, spacing: 18) {
            List(selection: $model.selection) {
                ForEach(model.records) { r in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(r.name).lineLimit(1)
                        let folder = r.folder.isEmpty ? "" : model.workspaceName(for:r)
                        Text("网站工作区 · " + r.workspaceStatus + (folder.isEmpty ? "" : " · " + folder))
                            .font(.caption).foregroundStyle(r.state == "已保存" ? .green : .secondary)
                        Text(vault.syncState(for: r).label)
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(.vertical, 4).tag(r.id)
                }
            }.frame(minWidth: 250, maxWidth: 310)
            if let id = model.selection, let r = model.records.first(where: { $0.id == id }) {
                VStack(alignment: .leading, spacing: 10) {
                    if let img = NSImage(contentsOfFile: r.file) {
                        Image(nsImage: img).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 175)
                    }
                    let folder = model.workspaceName(for:r)
                    Text("网站工作区 · " + r.workspaceStatus + (folder.isEmpty ? "" : " · " + folder)).font(.headline)
                    if let error = r.error, r.originalAvailable {
                        Text("上次保存失败 · " + error).foregroundStyle(.orange).font(.caption)
                    }
                    if !r.originalAvailable {
                        Button("选择原图并恢复…",systemImage:"folder.badge.plus") { model.locate(r.id) }
                    } else if r.requiresSync {
                        Button("重试同步到知行档案") { vault.enqueue([r.id],model:model) }
                            .disabled(vault.isSyncing(r.id))
                    }
                    Text(vault.syncState(for: r).label).font(.callout).foregroundStyle(.secondary)
                    if vault.syncState(for: r) == .retry, let error = r.vaultError {
                        Text(error).foregroundStyle(.red).font(.caption)
                    }
                    TextField("标签，用逗号分隔", text: $tags)
                    TextEditor(text: $note).frame(minHeight: 70).border(.quaternary)
                    Text(r.state == "已保存" ? "备注和标签可继续同步到知行档案。旧工作区附件不变。" : "保存到工作区时，备注和标签会作为 Markdown 附件保存。").font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("保存备注") { model.edit(id, note: note, tags: tags) }
                        Spacer()
                        Button(r.canRetryWorkspace ? "重试保存到工作区" : "保存到工作区") {
                            guard model.edit(id, note: note, tags: tags) else { return }
                            Task { await model.save(id) }
                        }.buttonStyle(.borderedProminent).disabled(r.state == "已保存" || !r.originalAvailable)
                    }.disabled(r.state == "正在上传")
                    HStack {
                        Button("查看本地原件") { NSWorkspace.shared.open(URL(fileURLWithPath: r.file)) }.disabled(!r.originalAvailable)
                        if r.state == "已保存" { Button("打开网站原件") { model.openRemote(r) } }
                    }
                }.frame(maxWidth: .infinity)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "photo.on.rectangle.angled").font(.largeTitle)
                    Text(model.records.isEmpty ? "截个图，资料会出现在这里" : "选择一张图片，添加备注并保存")
                    Text("原件留在本地，收纳栏满了也不会删除。").font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.frame(maxHeight: .infinity)
    }
    private var website: some View {
        let groups = Dictionary(grouping: model.records) { vault.syncState(for: $0) }
        let waiting = groups[.local, default: []]
        let retrying = groups[.retry, default: []]
        let missing = groups[.missing, default: []]
        let queued = groups[.queued, default: []].count
        let syncing = groups[.syncing, default: []].count
        let synced = groups[.synced, default: []].count
        let hasWork = !waiting.isEmpty || !retrying.isEmpty
        let workspaceRetries = model.workspaceRetries
        return Form {
            Section("知行档案 · 爪爪收件箱") {
                Label(vault.connected ? "同步已连接" : "尚未连接同步，请先登录", systemImage: vault.connected ? "checkmark.circle.fill" : "circle.dashed")
                if !vault.connected {
                    Text("登录网站后会验证同步权限，连接成功即可上传本地图片。").font(.callout).foregroundStyle(.secondary)
                }
                HStack {
                    Button("登录并连接同步") { CaptureSettings.shared.login() }
                    Button("导入旧连接文件…") { vault.importConnection() }
                    if vault.connected {
                        Button("验证连接") { vault.checkConnection() }
                        if vault.hasDeviceCredential { Button("导出连接文件…") { vault.exportConnection() } }
                    }
                    if vault.connecting { ProgressView().controlSize(.small) }
                }.disabled(vault.connecting || vault.busy)
                Text("无需另一台电脑的连接文件。登录过期时重新登录即可；旧设备连接文件仍兼容。").font(.caption).foregroundStyle(.secondary)
                if !vault.connectionMessage.isEmpty {
                    Text(vault.connectionMessage).font(.callout).textSelection(.enabled)
                }
                Text(vault.automatic ? vault.libraryStatus : "跨设备同步已暂停").textSelection(.enabled)
                Button("立即同步资料库") { Task { await LibrarySync.shared.run() } }.disabled(!vault.automatic)
                Toggle("自动同步图片、非空笔记、划线、批注和主题到知行档案", isOn: $vault.automatic).disabled(!vault.connected)
                HStack {
                    Button(vault.busy ? "正在同步…" : "同步待处理图片") {
                        vault.enqueue((waiting + retrying).map(\.id), model: model)
                    }.disabled(vault.busy || !vault.connected || !hasWork)
                    Button("打开知行档案收件箱") { vault.openInbox() }
                }
                Text("待同步 \(waiting.count) 张 · 待重试 \(retrying.count) 张 · 已同步 \(synced) 张").font(.callout)
                if let first = missing.first {
                    HStack {
                        Label("原图缺失 \(missing.count) 张，已保留记录",systemImage:"questionmark.folder")
                        Button("查看并找回…") { model.selection = first.id; model.page = 0 }
                    }.font(.callout)
                }
                if vault.busy {
                    Text("排队中 \(queued) 张 · 正在同步 \(syncing) 张")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Text(vault.message).font(.caption).textSelection(.enabled)
                Text("资料库中的图片、识别文字、备注、标签和采集时间一起同步。相同图片只存一份。截图标注前的本机底图、可编辑图层和来源应用不会上传。").font(.caption).foregroundStyle(.secondary)
            }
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
                        Button("查看待重试图片…") { model.selection = first.id; model.page = 0 }
                    }
                }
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
                    .disabled(model.selectedFolder.isEmpty)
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
                ForEach(AppDelegate.extraFolders, id: \.path) { url in
                    HStack {
                        Text(url.lastPathComponent)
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
                Inbox.isEnabled = inbox; ClipboardWatcher.isEnabled = clipboard
                AppDelegate.opensFromMenuBar = hover; AppDelegate.peeksAtNew = peek
                FullScreen.showLineOver = fullscreen
                UserDefaults.standard.set(!sound, forKey: "soundOff")
                Layout.size = Layout.Size(rawValue: size) ?? .medium
                Line.keepOnLine = keep == 0 ? nil : keep
                CaptureSettings.shared.onApply?()
                do {
                    if startup && SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
                    if !startup && SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
                    settingsMessage = "设置已应用"
                } catch { settingsMessage = "其他设置已应用，开机启动失败：\(error.localizedDescription)" }
            }.buttonStyle(.borderedProminent)
            Text(settingsMessage).font(.caption)
        }.formStyle(.grouped).frame(maxHeight: .infinity)
    }
}
