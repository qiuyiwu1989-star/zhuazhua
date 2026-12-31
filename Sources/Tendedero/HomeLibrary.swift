import AppKit
import SwiftUI

/// Global search starts with all matches. Narrowing it never changes the
/// browsing section or the saved topic. Counts follow the same catalog as the list.
struct HomeResults {
    static let sections = ["all","images","notes","quotes","starred"]
    static let labels = ["全部","图片","笔记","划线","星标"]
    let catalog:[LibraryItem]
    let rows:[LibraryItem]
    let counts:[String:Int]
    let selected:String

    init(items:[LibraryItem],topics:[ResearchTopic],membership:[String:Set<String>],
         favorites:Set<String>,section:String,search:String,searchScope:String) {
        let searching = !search.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
        let list = DeskResults(items:items,topics:topics,membership:membership,favorites:favorites,
                               scope:"all",filter:.all,search:search,selection:nil,pickedIDs:[])
        catalog = list.catalog
        selected = searching ? (Self.sections.contains(searchScope) ? searchScope : "all") : section
        var totals = ["all":list.visible.count]
        var matching:[LibraryItem] = []
        for row in list.visible {
            let kind:String
            switch row {
            case .picture: kind = "images"
            case .quote: kind = "quotes"
            case .note: kind = "notes"
            }
            totals[kind,default:0] += 1
            let starred = favorites.contains(row.id)
            if starred { totals["starred",default:0] += 1 }
            if selected == "all" || selected == kind || (selected == "starred" && starred) ||
               (!Self.sections.contains(selected) && membership[row.id]?.contains(selected) == true) {
                matching.append(row)
            }
        }
        counts = totals
        rows = matching
    }

    var emptyTitle:String {
        switch selected {
        case "images": "还没有图片"
        case "notes": "还没有笔记"
        case "quotes": "还没有划线"
        case "starred": "还没有星标"
        case "all": "本机还没有收藏"
        default: "这个主题里还没有收藏"
        }
    }
}

struct HomeSections:View {
    let results:HomeResults
    let choose:(String)->Void

    var body:some View {
        ViewThatFits(in:.horizontal) {
            row(gap:6,padding:9,counts:true)
            row(gap:3,padding:5,counts:true)
            row(gap:6,padding:8,counts:false)
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .padding(.horizontal,21).padding(.bottom,9)
    }
    private func row(gap:CGFloat,padding:CGFloat,counts:Bool) -> some View {
        HStack(spacing:gap) {
            ForEach(HomeResults.sections.indices,id:\.self) { index in
                let key = HomeResults.sections[index]
                let title = HomeResults.labels[index]
                let number = results.counts[key,default:0]
                let active = results.selected == key
                Button { choose(key) } label: {
                    HStack(spacing:4) {
                        Text(title)
                        if counts { Text(String(number)).monospacedDigit().font(.system(size:11,weight:.medium)) }
                    }
                    .font(.system(size:12,weight:active ? .semibold : .regular))
                    .padding(.horizontal,padding).frame(height:26)
                    .foregroundStyle(active ? DeskStyle.ink : Color.primary.opacity(0.78))
                    .background(active ? DeskStyle.ink.opacity(0.13) : DeskStyle.muted,in:RoundedRectangle(cornerRadius:7))
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .help("\(title) · \(number) 条")
                    .accessibilityLabel("\(title)，\(number) 条")
                    .accessibilityAddTraits(active ? .isSelected : [])
            }
        }.fixedSize()
    }
}

enum HomeSyncStatus:Equatable {
    case records, missing(Int), review(Int), login, problem, paused, checking, unverified, pending, checked(Date)
    @MainActor static func current(vault:VaultSync,photos:[CaptureRecord],notes:[TextNote],
                                   unreadable:Bool,missing:Int,sending:Bool) -> Self {
        if unreadable { return .records }
        if missing > 0 { return .missing(missing) }
        let conflicts = vault.changeConflicts + photos.filter { $0.remoteConflict != nil }.count +
            notes.filter { $0.remoteConflict != nil }.count
        if conflicts > 0 { return .review(conflicts) }
        if vault.needsLogin { return .login }
        if vault.accessIssue != nil { return .problem }
        if vault.validating { return .checking }
        if !vault.automatic { return .paused }
        if vault.libraryIssue != nil || vault.downloadFailures > 0 ||
            photos.contains(where:{ $0.vaultError != nil }) ||
            notes.contains(where:{ $0.needsUpload && $0.error != nil }) { return .problem }
        if vault.checkingLibrary || vault.busy || sending { return .checking }
        guard vault.libraryVerified else { return .unverified }
        if vault.remainingChanges > 0 || photos.contains(where:{ $0.requiresSync }) ||
            notes.contains(where:{ $0.needsUpload }) { return .pending }
        return vault.lastChecked.map(Self.checked) ?? .unverified
    }
    var label:String {
        switch self {
        case .records: "资料读写异常"
        case .missing(let n): "\(n) 张原图不可用"
        case .review(let n): "\(n) 处差异待核对"
        case .login: "同步需登录"
        case .problem: "同步未完成"
        case .paused: "自动同步已关"
        case .checking: "正在核对"
        case .unverified: "待验证连接"
        case .pending: "有内容待同步"
        case .checked(let date):
            "已核对 " + (Calendar.current.isDateInToday(date) ? date.formatted(date:.omitted,time:.shortened)
                     : date.formatted(.dateTime.month(.defaultDigits).day()))
        }
    }
    var icon:String {
        switch self {
        case .records,.problem: "exclamationmark.icloud"
        case .missing: "questionmark.folder"
        case .review: "rectangle.split.2x1"
        case .login: "person.crop.circle.badge.exclamationmark"
        case .paused: "icloud.slash"
        case .checking,.pending: "arrow.triangle.2.circlepath"
        case .checked: "checkmark.icloud"
        case .unverified: "icloud"
        }
    }
    var attention:Bool {
        switch self {
        case .records,.problem,.missing,.review,.login: true
        default: false
        }
    }
}

private struct HomeAuditKey:Equatable {
    let rows:[CaptureRecord]
    let report:OriginalAudit.Report?
    let lastCheck:Date?
    let refresh:Int
}

struct HomeSyncButton:View {
    @ObservedObject var pictures:WebsiteCapture
    @ObservedObject var notes:Notes
    @ObservedObject var vault:VaultSync
    let topicsReadable:Bool
    @State private var missing = 0
    @State private var refresh = 0

    var body:some View {
        let key = HomeAuditKey(rows:pictures.records,report:pictures.auditReport,lastCheck:vault.lastChecked,refresh:refresh)
        let status = HomeSyncStatus.current(vault:vault,photos:pictures.records,notes:notes.records,
                                            unreadable:!pictures.syncReadable || !notes.syncReadable || !topicsReadable,
                                            missing:missing,sending:notes.busy)
        Button { CaptureSettings.shared.showSync() } label: {
            HStack(spacing:5) {
                Image(systemName:status.icon)
                Text(status.label).lineLimit(1)
            }.font(.system(size:12,weight:.medium)).frame(height:30).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .foregroundStyle(status.attention ? DeskStyle.ink : Color.secondary)
            .help(status.label + " · 打开同步与存储")
            .accessibilityLabel(status.label + "，查看同步与存储")
            .onReceive(NotificationCenter.default.publisher(for:.simpleLibraryOpen)) { _ in refresh += 1 }
            .task(id:key) {
                let worker = Task.detached(priority:.utility) {
                    var count = 0
                    for row in key.rows {
                        if Task.isCancelled { break }
                        if !row.originalAvailable { count += 1 }
                    }
                    return count
                }
                let total = await withTaskCancellationHandler(operation:{ await worker.value },onCancel:{ worker.cancel() })
                if !Task.isCancelled { missing = total }
            }
    }
}
