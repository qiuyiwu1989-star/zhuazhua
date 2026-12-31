import SwiftUI

@MainActor
final class BackupController:ObservableObject {
    @Published private(set) var result:LibraryBackup.Copy?
    @Published private(set) var status = ""
    @Published private(set) var running = false
    @Published private(set) var progress:Double?
    @Published private(set) var failure = false
    private var work:Task<Void,Never>?
    private var token = UUID()
    private(set) var cancellationRequested = false

    func select(forExport:Bool,model:WebsiteCapture,notes:Notes,highlights:HighlightLibrary,topics:ResearchTopics) {
        guard !running else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = forExport
        panel.prompt = forExport ? "在此创建备份" : "校验此备份"
        panel.message = forExport ? "请选择可信的本地磁盘或移动硬盘。备份包含普通资料和回收站笔记，未加密。请勿选用共享或云同步文件夹。" :
            "选择「爪爪资料备份」文件夹。只读取并校验，不修改本机资料。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            if forExport { highlights.reload(resolve:false) }
            let snapshot = try forExport ? LibraryBackup.Snapshot(images:model,notes:notes,quotes:highlights,topics:topics) : nil
            start(url,snapshot:snapshot)
        } catch {
            failure = true
            result = nil
            status = error.localizedDescription
        }
    }
    func start(_ folder:URL,snapshot:LibraryBackup.Snapshot?,restore target:LibraryBackup.RestoreTarget? = nil) {
        guard !running else { return }
        let reviewed = result
        if target != nil && (reviewed?.folder != folder || snapshot != nil) { return }
        let current = UUID()
        token = current
        running = true
        failure = false
        result = nil
        progress = nil
        cancellationRequested = false
        status = target != nil ? "正在准备导入…" : snapshot == nil ? "开始校验备份…" : "准备备份已保存的资料…"
        let access = folder.startAccessingSecurityScopedResource()
        let notify:LibraryBackup.Progress = { [weak self] action,index,count in
            guard index == 1 || index % 10 == 0 || index == count else { return }
            Task { @MainActor [weak self] in
                guard let self, self.running, !self.cancellationRequested, self.token == current else { return }
                self.progress = Double(index)/Double(max(1,count))
                self.status = "正在\(action) \(index) / \(count)"
            }
        }
        work = Task { [weak self] in
            defer {
                if access { folder.stopAccessingSecurityScopedResource() }
                self?.running = false
                self?.progress = nil
                self?.work = nil
            }
            if let target, let reviewed {
                do {
                    try await LibraryBackup.restore(reviewed,into:target,progress:notify)
                    self?.result = reviewed
                    self?.status = reviewed.manifest.summary.incomplete ? "已导入可用资料，有缺失项" : "已导入本机，自动同步保持关闭"
                } catch is CancellationError {
                    self?.status = "已取消导入，本机资料未变动"
                } catch {
                    self?.failure = true
                    self?.status = error.localizedDescription
                }
                return
            }
            let worker = Task.detached(priority:.utility) { () throws -> LibraryBackup.Copy in
                if let snapshot { return try LibraryBackup.write(snapshot,in:folder,progress:notify) }
                return try LibraryBackup.verify(folder,progress:notify)
            }
            do {
                let finished = try await withTaskCancellationHandler(operation:{ try await worker.value },onCancel:{ worker.cancel() })
                guard let self, self.token == current else { return }
                result = finished
                let partial = finished.manifest.summary.incomplete
                status = snapshot == nil ? (partial ? "校验通过，原备份含缺失项" : "备份校验通过") :
                    (partial ? "已备份可用资料，有缺失项" : "备份完成，文件已逐项校验")
            } catch is CancellationError {
                self?.status = "已取消，原有资料和备份均保留"
            } catch {
                self?.failure = true
                self?.status = (snapshot == nil ? "校验未通过 · " : "备份未完成 · ") + error.localizedDescription
            }
        }
    }
    func cancel() {
        guard running else { return }
        cancellationRequested = true
        status = "正在取消…"
        work?.cancel()
    }
}

struct LibraryBackupView:View {
    @ObservedObject var model:WebsiteCapture
    @ObservedObject var notes:Notes
    @ObservedObject var highlights:HighlightLibrary
    @ObservedObject var topics:ResearchTopics
    @ObservedObject var vault:VaultSync
    @ObservedObject var backup:BackupController
    @Environment(\.dismiss) private var dismiss
    @State private var showingDetails = false
    @State private var help = false
    @State private var confirmImport = false
    private var target:LibraryBackup.RestoreTarget {
        .init(images:model,notes:notes,highlights:highlights,topics:topics,vault:vault)
    }

    var body:some View {
        VStack(alignment:.leading,spacing:15) {
            HStack {
                Label("本机资料备份",systemImage:"externaldrive.badge.checkmark").font(.title2.bold())
                Spacer()
                Button("换机说明") { help.toggle() }
                    .popover(isPresented:$help) {
                        VStack(alignment:.leading,spacing:10) {
                            Text("在另一台 Mac 打开备份").font(.headline)
                            Text("1. 把整个备份文件夹带到新电脑，先关闭个人库同步和工作区自动保存。")
                            Text("2. 点「校验已有备份」，选中备份文件夹，核对数量与缺失项。")
                            Text("3. 新电脑资料库为空时，可点「导入空资料库」。导入后先检查内容，再决定是否开启同步。")
                            Text("已有本机资料时，请使用同一账号的个人库同步合并，切勿替换原目录。")
                            Text("只补回缺图时，选择「从备份找回」，无需复制整个文件夹。").foregroundStyle(.secondary)
                        }.frame(width:344).fixedSize(horizontal:false,vertical:true).padding(16)
                    }
            }
            VStack(alignment:.leading,spacing:10) {
                Label("普通图片、备注与识别文字、笔记和附件、划线、主题与星标",systemImage:"checkmark.circle")
                Label("不含私密截图、标注底图与图层、登录凭据和应用设置",systemImage:"lock")
                Label("包含回收站内的笔记。文件未加密，请保存在可信的磁盘。",systemImage:"exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }.font(.callout).frame(maxWidth:.infinity,alignment:.leading)
                .padding(14).background(.quaternary.opacity(0.4),in:RoundedRectangle(cornerRadius:10))
            HStack {
                Button("新建备份…") { choose(true) }.buttonStyle(.borderedProminent)
                Button("校验已有备份…") { choose(false) }
            }.disabled(backup.running)
            if backup.running {
                HStack {
                    ProgressView(value:backup.progress).frame(width:145)
                    Text(backup.status).monospacedDigit()
                    Spacer()
                    Button("取消") { backup.cancel() }.disabled(backup.cancellationRequested)
                }
            } else if !backup.status.isEmpty {
                let partial = backup.result?.manifest.summary.incomplete == true
                VStack(alignment:.leading,spacing:7) {
                    HStack {
                        Label(backup.status,systemImage:backup.failure || partial ? "exclamationmark.triangle" :
                                backup.result == nil ? "info.circle" : "checkmark.circle")
                            .foregroundStyle(backup.failure || partial ? Color.orange : backup.result == nil ? .secondary : .green)
                            .fixedSize(horizontal:false,vertical:true)
                        Spacer()
                        if let item = backup.result {
                            Button("在访达显示") { NSWorkspace.shared.activateFileViewerSelecting([item.folder]) }
                        }
                    }
                    if let item = backup.result {
                        Text(item.manifest.summary.text).font(.callout).fixedSize(horizontal:false,vertical:true)
                        HStack {
                            Text(item.folder.lastPathComponent).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                .textSelection(.enabled).help(item.folder.path)
                            Spacer()
                            if item.hasRecords && target.empty {
                                Button("导入空资料库…") { confirmImport = true }
                                    .alert("把这份备份导入本机空资料库？",isPresented:$confirmImport) {
                                        Button("取消",role:.cancel) {}
                                        Button("确认导入") { backup.start(item.folder,snapshot:nil,restore:target) }
                                    } message: {
                                        Text(item.manifest.summary.text + "。只导入可信来源的备份。将重新校验内容，导入后不会自动同步。")
                                    }
                            }
                            if !item.unavailable.isEmpty {
                                Button("查看缺失项…") { showingDetails = true }
                                    .sheet(isPresented:$showingDetails) { MissingBackupFiles(copy:item) }
                            }
                        }
                    }
                }
            } else {
                Text("每份备份都含校验清单。可把整个备份文件夹带到另一台 Mac，先校验，再按「换机说明」恢复资料。")
                    .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            Spacer(minLength:0)
            Divider()
            HStack {
                Text("每次新建一份。要补回缺失的图片，请在同步设置中点「从备份找回」。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                Spacer()
                Button(backup.running ? "后台继续" : "完成") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }.padding(22).frame(width:552,height:430)
    }

    private func choose(_ create:Bool) {
        backup.select(forExport:create,model:model,notes:notes,highlights:highlights,topics:topics)
    }
}

struct MissingBackupFiles:View {
    let copy:LibraryBackup.Copy
    @Environment(\.dismiss) private var dismiss

    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            Text("备份中缺少 \(copy.unavailable.count) 个文件").font(.title2.bold())
            Text("以下文件在备份时缺失、无法读取或内容不同。对应的文字和记录已保留。")
                .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            List(copy.unavailable) { row in
                VStack(alignment:.leading,spacing:4) {
                    Label(row.kind + " · " + row.title,systemImage:row.kind == "原图" ? "photo" : "paperclip")
                        .lineLimit(2).textSelection(.enabled)
                    Text(row.digest).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }.padding(.vertical,4)
            }
            HStack {
                Text("找到相同原图后，可以补回本机记录并重新备份。")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.frame(width:516,height:300).padding(22)
    }
}

struct BackupButton:View {
    @ObservedObject var backup:BackupController
    let open:()->Void

    var body:some View {
        Button(backup.running ? "备份进度…" : "资料备份…", action:open)
            .help(backup.status.isEmpty ? "新建普通资料备份或校验已有备份" : backup.status)
    }
}
