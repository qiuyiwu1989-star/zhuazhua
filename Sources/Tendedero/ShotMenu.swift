import AppKit
import SwiftUI

@MainActor
enum ShotMenu {
    static func settings() {
        CaptureSettings.shared.show()
        WebsiteCapture.shared.page = 6
    }
    static func item() -> NSMenuItem {
        let menu = NSMenu(title:"截图与贴图")
        func add(_ title:String, _ icon:String, _ action:CaptureAction?, _ handler:@escaping () -> Void) {
            let item = ClosureMenuItem(title,handler:handler)
            item.image = NSImage(systemSymbolName:icon,accessibilityDescription:title)
            if let shortcut = action?.shortcut(), shortcut.key.count == 1 {
                item.keyEquivalent = shortcut.key
                item.keyEquivalentModifierMask = shortcut.modifiers
            }
            menu.addItem(item)
        }
        add("区域截图…","viewfinder",.region) { ShotStudio.shared.start() }
        add("窗口截图…","macwindow",.shotWindow) { ShotStudio.shared.start(.window) }
        add("截取当前屏幕","display",.shotDisplay) { ShotStudio.shared.start(.display) }
        add("截图并标注…","pencil.tip",.shotEdit) { ShotStudio.shared.start(review:true) }
        menu.addItem(.separator())
        add("临时截图 · 只复制","doc.on.doc",.shotTemp) { ShotStudio.shared.start(destination:.temporary) }
        add("私密截图 · 只存本机","lock",.shotPersonal) { ShotStudio.shared.start(destination:.personal) }
        add("打开私密截图文件夹","folder",nil) { ShotStudio.shared.showPersonal() }
        menu.addItem(.separator())
        add("贴出最近的归档截图","pin",.pinLast) { ShotStudio.shared.pinLast() }
        add("显示 / 隐藏全部贴图","eye",.pinToggle) { ShotPins.shared.toggle() }
        add("关闭全部贴图","xmark.circle",nil) { ShotPins.shared.closeAll() }
        menu.addItem(.separator())
        add("截图与贴图设置…","gearshape",nil) { settings() }
        let item = NSMenuItem(title:menu.title,action:nil,keyEquivalent:"")
        item.submenu = menu
        return item
    }
}

struct ShotMenuButton:View {
    var compact = false
    @ObservedObject var pins = ShotPins.shared
    @AppStorage(ShotPreferences.destinationKey) private var destination = ShotDestination.library.rawValue
    var body:some View {
        Menu {
            Section((ShotDestination(rawValue:destination) ?? .personal).title) {
                ForEach(ShotKind.allCases) { kind in
                    Button(kind.title,systemImage:kind.symbol) { ShotStudio.shared.start(kind) }
                }
                Button("截图并标注…",systemImage:"pencil.tip") { ShotStudio.shared.start(review:true) }
            }
            Divider()
            Button("临时截图 · 只复制",systemImage:"doc.on.doc") { ShotStudio.shared.start(destination:.temporary) }
            Button("私密截图 · 只存本机",systemImage:"lock") { ShotStudio.shared.start(destination:.personal) }
            Button("打开私密截图文件夹",systemImage:"folder") { ShotStudio.shared.showPersonal() }
            Divider()
            Button("贴出最近的归档截图",systemImage:"pin") { ShotStudio.shared.pinLast() }
            if !pins.pins.isEmpty {
                Button(pins.hidden ? "显示全部贴图" : "隐藏全部贴图") { pins.toggle() }
                Button("关闭全部贴图") { pins.closeAll() }
            }
            Button("截图与贴图设置…",action:ShotMenu.settings)
        } label: {
            if compact {
                Image(systemName:"camera.viewfinder").font(.system(size:18,weight:.medium)).frame(width:26,height:30)
            } else {
                Image(systemName:"camera.viewfinder").font(.system(size:16,weight:.semibold)).foregroundStyle(.white).frame(width:24,height:26)
            }
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("截图、标注和贴图").accessibilityLabel("截图与贴图")
    }
}

struct ShotSettings:View {
    @AppStorage(ShotPreferences.destinationKey) private var destination = ShotDestination.library.rawValue
    @AppStorage(ShotPreferences.copyKey) private var autoCopy = true
    @AppStorage(ShotPreferences.reviewKey) private var review = false
    @AppStorage(ShotPreferences.systemCopyKey) private var systemCopy = false
    @AppStorage(ShotPreferences.appKey) private var source = true
    @State private var screenAccess: Bool?
    @ObservedObject private var shortcuts = CaptureShortcuts.shared
    @ObservedObject private var pins = ShotPins.shared
    var body:some View {
        Form {
            Section("从爪爪截图") {
                HStack(spacing:12) {
                    ForEach(ShotKind.allCases) { kind in
                        Button(kind.title,systemImage:kind.symbol) { ShotStudio.shared.start(kind) }
                    }
                }.controlSize(.large)
                LabeledContent("区域截图快捷键") {
                    Text(shortcuts.label(.region)).font(.system(.body,design:.monospaced))
                    Button("设置快捷键…") { WebsiteCapture.shared.page = 3 }
                }
                Text("框选时按空格切换窗口，按 Esc 或点右键取消。整屏截图取鼠标所在的屏幕。")
                    .font(.callout).foregroundStyle(.secondary)
                HStack {
                    if let screenAccess {
                        Label(screenAccess ? "已允许爪爪截取屏幕" : "爪爪尚未获得截屏权限",
                              systemImage: screenAccess ? "checkmark.circle.fill" : "lock")
                            .foregroundStyle(screenAccess ? Color.green : Color.orange)
                    } else {
                        Text("正在检查截屏权限…")
                    }
                    Spacer()
                    Button("查看系统权限…",action:ShotStudio.openPermissionSettings)
                }
                if screenAccess == false {
                    Text("点「区域截图」发起首次授权。若之前拒绝过，请在系统设置中允许爪爪录制屏幕，然后按提示重新打开。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("截图后") {
                Picker("默认保存方式",selection:$destination) {
                    ForEach(ShotDestination.allCases) { choice in
                        Text(choice.title).tag(choice.rawValue)
                    }
                }.pickerStyle(.segmented)
                Text((ShotDestination(rawValue:destination) ?? .personal).detail).foregroundStyle(.secondary)
                Toggle("先标注再保存",isOn:$review)
                Toggle("普通截图同时复制到剪贴板",isOn:$autoCopy)
                Toggle("在本机记录来源应用，方便搜索",isOn:$source)
                Text("普通截图沿用「同步与存储」的设置。先标注时只上传完成后的成图，本机保留可重编的原图和图层。敏感内容请用实色遮盖。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("私密截图") {
                HStack {
                    Button("打开本机文件夹") { ShotStudio.shared.showPersonal() }
                    Button("重新标注私密截图…") { ShotStudio.shared.editPersonal() }
                }
                Text("私密截图只在本机保存，不自动复制或上传。临时截图只复制到本机剪贴板，其他能读取剪贴板的应用仍可访问。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("贴图") {
                HStack {
                    Button("贴出最近的归档截图") { ShotStudio.shared.pinLast() }
                    Button(pins.hidden ? "显示全部" : "隐藏全部") { pins.toggle() }.disabled(pins.pins.isEmpty)
                    Button("关闭全部") { pins.closeAll() }.disabled(pins.pins.isEmpty)
                }
                Text("右键图片即可贴到桌面。拖动移动，滚轮缩放，双击关闭。鼠标移入后可以调整透明度或提取文字。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("使用 Mac 自带的截图") {
                Toggle("自动复制带系统截图标记的新图片",isOn:$systemCopy)
                Text("系统 ⌘⇧3、⌘⇧4 和 ⌘⇧5 的保存位置及归档沿用「采集与显示」。上方的私密、临时和先标注设置只适用于从爪爪发起的截图。")
                    .font(.callout).foregroundStyle(.secondary)
                Button("查看采集设置") { WebsiteCapture.shared.page = 4 }
            }
        }.formStyle(.grouped)
        .onAppear { screenAccess = CGPreflightScreenCaptureAccess() }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in
            screenAccess = CGPreflightScreenCaptureAccess()
        }
    }
}
