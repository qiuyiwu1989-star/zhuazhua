import SwiftUI

enum CaptureFilter: String, CaseIterable {
    case all = "全部图片", pending = "待同步", retry = "同步未完成", missing = "原图不可用"
    case conflict = "版本不同", synced = "已同步", workspace = "工作区待重试"

    func includes(_ state: CaptureSyncState, workspaceRetry: Bool) -> Bool {
        switch self {
        case .all: true
        case .pending: [.local, .queued, .syncing].contains(state)
        case .retry: state == .retry
        case .missing: state == .missing
        case .conflict: state == .conflict
        case .synced: state == .synced
        case .workspace: workspaceRetry
        }
    }
}

extension WebsiteCapture {
    func showRecords(_ filter: CaptureFilter, first: String?) {
        recordSearch = ""
        recordFilter = filter
        selection = first
        page = 0
    }
}

extension CaptureSyncState {
    var symbol: String {
        switch self {
        case .synced: "checkmark.icloud"
        case .local: "internaldrive"
        case .syncing, .queued: "arrow.triangle.2.circlepath"
        case .conflict: "rectangle.split.2x1"
        case .missing: "questionmark.folder"
        case .retry: "exclamationmark.icloud"
        }
    }
    var tint: Color {
        switch self {
        case .synced: .green
        case .syncing, .queued: .accentColor
        case .conflict, .retry, .missing: .orange
        case .local: .secondary
        }
    }
}

struct SyncOverview: View {
    @ObservedObject var model: WebsiteCapture
    @ObservedObject var vault: VaultSync
    @ObservedObject var notes: Notes
    @ObservedObject var highlights: HighlightLibrary
    @State private var showingRecovery = false
    @State private var showingBackup = false
    @State private var reviewing:LibraryDifference?

    var body: some View {
        let grouped = Dictionary(grouping: model.records) { vault.syncState(for: $0) }
        let missing = grouped[.missing] ?? []
        let pending = grouped[.local] ?? []
        let retry = grouped[.retry] ?? []
        let different = grouped[.conflict] ?? []
        let changing = (grouped[.syncing] ?? []) + (grouped[.queued] ?? [])
        let waitingNotes = notes.records.filter { $0.needsUpload && $0.remoteConflict == nil }
        let differentNotes = notes.records.filter { $0.remoteConflict != nil }
        let activeNotes = notes.records.filter { $0.deletedAt == nil }.count

        Section("知行档案 · 个人资料库") {
            connection
                .sheet(isPresented:$showingRecovery) { OriginalRecoveryView(model:model) }
                .sheet(isPresented:$showingBackup) {
                    LibraryBackupView(model:model,notes:notes,highlights:highlights,topics:.shared,vault:vault,backup:model.backup)
                }
                .sheet(item:$reviewing) { item in
                    LibraryComparison(difference:item,vault:vault,notes:notes)
                }
            Toggle("跨设备自动同步", isOn: $vault.automatic)
                .disabled(!vault.automatic && (!vault.libraryVerified || vault.validating))
            Text("开启后，同步已有和新增图片、识别文字、备注、标签、非空笔记、划线、批注和主题。临时截图、私密截图、可编辑底图和来源应用留在本机。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            if vault.automatic {
                HStack {
                    if vault.checkingLibrary || vault.busy || notes.busy {
                        ProgressView().controlSize(.small)
                    }
                    Text(vault.checkingLibrary ? "正在核对两端内容…" : vault.libraryStatus)
                        .font(.callout).textSelection(.enabled)
                    Spacer()
                    Button("立即同步") { Task { await LibrarySync.shared.run(manual:true) } }
                        .disabled(vault.checkingLibrary || vault.validating || vault.busy || notes.busy)
                }
            }
            if !model.syncReadable || !notes.syncReadable {
                Label("本机记录读写异常，已停止相关写入。请先保留草稿及整个本机资料目录。",systemImage:"exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
        }

        Section("这台 Mac") {
            HStack(spacing:18) {
                Label("\(model.records.count) 张图片",systemImage:"photo")
                Label("\(activeNotes) 篇笔记",systemImage:"note.text")
                Label("\(highlights.items.count) 条划线",systemImage:"highlighter")
                Spacer()
                Button("全部图片") { model.showRecords(.all,first:model.records.first?.id) }
                BackupButton(backup:model.backup,open:{ showingBackup = true })
            }
            HStack {
                if let count = model.auditProgress {
                    ProgressView().controlSize(.small)
                    Text("正在核对本机原图 \(count) / \(model.records.count)")
                    Spacer()
                    Button("取消检查") { model.cancelAudit() }
                } else {
                    Text(model.auditReport?.summary ?? "逐张核对原图内容，只读取本机资料库。")
                        .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    Spacer()
                    Button(model.auditReport == nil ? "检查本机原图" : "重新检查") { model.checkOriginals() }
                        .disabled(model.records.isEmpty || !model.syncReadable)
                }
            }
            if let first = different.first {
                issue("有 \(different.count) 张图片的修改不同",icon:"rectangle.split.2x1",action:"核对版本") {
                    model.showRecords(.conflict,first:first.id)
                }
            }
            if let first = differentNotes.first {
                issue("有 \(differentNotes.count) 篇笔记的修改不同",icon:"doc.on.doc",action:"核对笔记") {
                    notes.show(id:first.id)
                }
            }
            if !vault.differences.isEmpty {
                HStack {
                    Label("\(vault.changeConflicts) 处资料修改不同",systemImage:"arrow.triangle.branch")
                        .foregroundStyle(.orange)
                    Spacer()
                    if vault.differences.count == 1, let item = vault.differences.first {
                        Button("核对" + item.kind) { reviewing = item }
                    } else {
                        Menu("逐项核对") {
                            ForEach(vault.differences) { item in
                                Button(item.summary) { reviewing = item }
                            }
                        }.fixedSize()
                    }
                }
            }
            if let message = vault.reviewNotice, let url = vault.reviewBackup {
                HStack {
                    Text(message).font(.callout)
                    Spacer()
                    Button("显示两份备份") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
            }
            if vault.remainingChanges > 0 {
                Text("还有 \(vault.remainingChanges) 条资料留在本机等待同步。").font(.callout)
            }
            if let first = missing.first {
                HStack {
                    Label("\(missing.count) 张原图不可用，记录仍保留",systemImage:"questionmark.folder")
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("查看记录") { model.showRecords(.missing,first:first.id) }
                    Button("从备份找回…") { showingRecovery = true }
                }
            }
            if let first = retry.first {
                issue("\(retry.count) 张图片同步未完成",icon:"exclamationmark.icloud",action:"查看原因") {
                    model.showRecords(.retry,first:first.id)
                }
            }
            if let first = waitingNotes.first {
                HStack {
                    Label("\(waitingNotes.count) 篇非空笔记待同步",systemImage:"note.text")
                    Spacer()
                    Button("查看笔记") { notes.show(id:first.id) }
                }
            }
            if let first = pending.first ?? changing.first {
                HStack {
                    Label("\(pending.count) 张待同步 · \(changing.count) 张处理中",systemImage:"icloud.and.arrow.up")
                    Spacer()
                    Button("查看队列") { model.showRecords(.pending,first:first.id) }
                }
            }
            if let synced = grouped[.synced], let first = synced.first {
                HStack {
                    Label("\(synced.count) 张图片已同步",systemImage:"checkmark.icloud")
                    Spacer()
                    Button("查看已同步") { model.showRecords(.synced,first:first.id) }
                }
            }
            if vault.connected && !vault.automatic && (!pending.isEmpty || !retry.isEmpty) {
                Button("仅同步待处理图片（\(pending.count + retry.count) 张）") {
                    vault.enqueue((pending + retry).map(\.id),model:model)
                }.disabled(vault.busy)
            }
            if vault.busy || !vault.automatic && vault.connected {
                Text(vault.message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Text("图片数量包含缺失的记录。云端数字来自上次核对，可能包含回收站中的笔记。")
                .font(.caption).foregroundStyle(.secondary)
        }
        Section("旧设备连接") {
            HStack {
                Button("导入连接文件…") { vault.importConnection() }
                if vault.hasDeviceCredential {
                    Button("验证旧连接") { vault.checkConnection() }
                    if vault.deviceVerified { Button("导出连接文件…") { vault.exportConnection() } }
                }
            }.disabled(vault.validating || vault.busy)
            Text("旧连接仅用于收件箱。跨设备同步请在爪爪里登录网站。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var connection: some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Image(systemName:vault.automatic ? "icloud" : "pause.circle")
                    .font(.title2).foregroundStyle(statusColor)
                VStack(alignment:.leading,spacing:4) {
                    Text(vault.connectionTitle).font(.headline)
                    if let account = vault.accountName {
                        Label(account,systemImage:"person.crop.circle")
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    }
                    Text(connectionHint).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal:false,vertical:true)
                }
                Spacer()
                if vault.validating { ProgressView().controlSize(.small) }
                if !vault.sessionConnected {
                    Button(vault.needsLogin ? "重新登录" : "登录网站") { CaptureSettings.shared.login() }
                        .buttonStyle(.borderedProminent).disabled(vault.validating)
                } else {
                    Button("账号…") { CaptureSettings.shared.login() }.disabled(vault.validating || vault.checkingLibrary)
                }
                Button("验证连接") { Task { await LibrarySync.shared.verifyConnection() } }
                    .disabled(vault.validating || vault.checkingLibrary)
                    .help(vault.automatic ? "验证网站账号和个人库，立即同步" : "只读取权限和个人库清单，不上传或合并资料")
                Button("打开收件箱") { vault.openInbox() }
            }
            if let issue = vault.accessIssue {
                Text(issue).font(.callout).foregroundStyle(.orange).textSelection(.enabled)
            }
            if !vault.connectionMessage.isEmpty && (!vault.sessionConnected || vault.hasDeviceCredential) {
                Text(vault.connectionMessage).font(.callout).textSelection(.enabled)
            }
        }.padding(.vertical,3).task(id:vault.sessionConnected) {
            if vault.sessionConnected && vault.accountName == nil && !vault.validating {
                await vault.refreshAccount(model)
            }
        }
    }

    private var statusColor: Color {
        if vault.accessIssue != nil { return .orange }
        if !vault.automatic { return .secondary }
        if vault.needsLogin || vault.libraryIssue != nil { return .orange }
        return vault.libraryVerified ? .green : .accentColor
    }
    private var connectionHint: String {
        if !vault.automatic {
            if let date = vault.accessCheckedAt {
                return "已暂停同步 · \(date.formatted(date:.omitted,time:.standard)) 验证通过"
            }
            return "自动同步已暂停，验证连接不会上传本机资料"
        }
        if vault.needsLogin { return "登录后自动继续，本机记录仍保留" }
        if vault.libraryIssue != nil { return "部分内容尚未核对，请查看下方详情" }
        if let date = vault.lastChecked, vault.libraryVerified {
            return "上次核对 " + date.formatted(date:.abbreviated,time:.standard)
        }
        return "核对云端内容后再同步本机修改"
    }
    private func issue(_ text:String,icon:String,action:String,perform:@escaping ()->Void) -> some View {
        HStack {
            Label(text,systemImage:icon).foregroundStyle(.orange)
            Spacer()
            Button(action,action:perform)
        }
    }
}
