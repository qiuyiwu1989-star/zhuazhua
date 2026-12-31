import SwiftUI

/// The search is read-only. Paths are never persisted and are rechecked on restore.
enum OriginalRecovery {
    struct Report {
        var matches: [String: URL] = [:]
        var inspected = 0
        var skipped = 0
        var limited = false
    }

    static func excluded(_ url: URL) -> Bool {
        let parts = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        return parts.contains("ShotStudio.noindex") || parts.contains("私密截图") ||
            ShotStorage.standard.owns(url) || ShotStorage.isLocalClipboardFile(url)
    }

    static func safeFile(_ url:URL) -> Bool {
        guard url.isFileURL, !excluded(url), OriginalLocation.regularFile(url) else { return false }
        let flags = try? url.resourceValues(forKeys:[.isAliasFileKey,.isUbiquitousItemKey,.ubiquitousItemDownloadingStatusKey])
        guard let flags, flags.isAliasFile != true else { return false }
        return flags.isUbiquitousItem != true || flags.ubiquitousItemDownloadingStatus == .current
    }

    static func scan(_ folder:URL, wanted:Set<String>, maxEntries:Int = 50_000,
                     progress:(Int,Int)->Void = { _,_ in }) throws -> Report {
        var result = Report()
        let wanted = Set(wanted.filter(Merge.valid))
        guard !wanted.isEmpty else { return result }
        let first = try folder.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey,.isPackageKey])
        guard first.isDirectory == true, first.isPackage != true, first.isSymbolicLink != true,
              !excluded(folder) else { throw CaptureFailure(message:"请选择普通图片备份文件夹") }
        let keys: [URLResourceKey] = [.isDirectoryKey,.isSymbolicLinkKey,.isRegularFileKey,.isAliasFileKey,.fileSizeKey]
        guard let files = FileManager.default.enumerator(at:folder,includingPropertiesForKeys:keys,
                options:[.skipsHiddenFiles,.skipsPackageDescendants],errorHandler:{ _,_ in
                    result.skipped += 1
                    return true
                }) else { throw CocoaError(.fileReadNoPermission) }
        var visited = 0
        for case let url as URL in files {
            try Task.checkCancellation()
            visited += 1
            if visited > maxEntries { result.limited = true; break }
            guard let flags = try? url.resourceValues(forKeys:Set(keys)), flags.isSymbolicLink != true,
                  flags.isAliasFile != true else { result.skipped += 1; continue }
            if flags.isDirectory == true {
                if excluded(url) { files.skipDescendants() }
                continue
            }
            guard OriginalLocation.extensions.contains(url.pathExtension.lowercased()) else { continue }
            guard safeFile(url) else { result.skipped += 1; continue }
            result.inspected += 1
            let id: String? = autoreleasepool {
                guard let bytes = try? ShotRaster.load(url) else { result.skipped += 1; return nil }
                let digest = ShotRaster.digest(bytes)
                guard wanted.contains(digest), (try? ShotRaster.image(bytes)) != nil else { return nil }
                return digest
            }
            if let id { result.matches[id] = url }
            if result.matches.count == wanted.count { break }
            if result.inspected % 25 == 0 { progress(result.inspected,result.matches.count) }
        }
        try Task.checkCancellation()
        return result
    }
}

struct OriginalRecoveryView: View {
    @ObservedObject var model: WebsiteCapture
    @Environment(\.dismiss) private var dismiss
    @State private var report: OriginalRecovery.Report?
    @State private var status = ""
    @State private var scanner: Task<Void,Never>?
    @State private var operation = UUID()
    @State private var restoring = false

    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            Label("从备份找回原图",systemImage:"folder.badge.plus").font(.title2.bold())
            Text("只在所选文件夹及其子目录里查找。即使改过文件名，内容完全相同就能恢复。跳过隐藏文件、私密截图和未下载的云文件。")
                .fixedSize(horizontal:false,vertical:true).foregroundStyle(.secondary)
            HStack {
                Button("选择备份文件夹…") { choose() }.disabled(restoring || scanner != nil)
                if scanner != nil || restoring { ProgressView().controlSize(.small) }
                Text(status).font(.callout).textSelection(.enabled)
            }
            if let report {
                if report.limited { Text("已达到本次搜索上限，请选择更小的子目录继续。").foregroundStyle(.orange) }
                if report.skipped > 0 { Text("跳过 \(report.skipped) 个不可用项目").font(.caption) }
                List(model.records.filter { report.matches[$0.id] != nil }) { record in
                    VStack(alignment:.leading,spacing:4) {
                        Text(record.name).font(.headline)
                        if let url = report.matches[record.id] {
                            Text(url.path).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(url.path)
                        }
                    }
                }.frame(minHeight:120)
            } else { Spacer() }
            Text("恢复会把原图复制到本机资料库，并沿用现有同步设置。备份和原有备注保持不变。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            HStack {
                Button(scanner == nil ? "关闭" : "停止查找") {
                    if scanner != nil { cancel() } else { dismiss() }
                }.keyboardShortcut(.cancelAction).disabled(restoring)
                Spacer()
                if let found = report?.matches, !found.isEmpty {
                    Button("恢复 \(found.count) 张原图") { restore(found) }
                        .buttonStyle(.borderedProminent).disabled(restoring)
                }
            }
        }.padding(24).frame(width:540,height:390).onDisappear { cancel() }
            .interactiveDismissDisabled(restoring)
    }
    private func cancel() {
        operation = UUID()
        scanner?.cancel(); scanner = nil
        status = "已停止查找"
    }
    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.prompt = "只在这里查找"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        let wanted = Set(model.records.filter { !$0.originalAvailable }.map(\.id))
        let id = UUID()
        operation = id; status = "正在查找 \(wanted.count) 张原图…"; report = nil
        scanner = Task {
            let worker = Task.detached(priority:.utility) {
                try OriginalRecovery.scan(folder,wanted:wanted) { count,found in
                    Task { @MainActor in
                        if operation == id, scanner != nil { status = "已检查 \(count) 张，找到 \(found) 张" }
                    }
                }
            }
            do {
                let result = try await withTaskCancellationHandler(operation:{ try await worker.value },
                                                                    onCancel:{ worker.cancel() })
                guard operation == id else { return }
                report = result
                status = "已检查 \(result.inspected) 张，找到 \(result.matches.count) 张原图"
            } catch {
                guard operation == id else { return }
                status = error.localizedDescription
            }
            scanner = nil
        }
    }
    private func restore(_ found:[String:URL]) {
        restoring = true
        Task { @MainActor in
            var restored = 0
            for (id,url) in found {
                do { try model.repair(id,from:url); restored += 1 }
                catch { continue }
                status = "已恢复 \(restored) / \(found.count) 张"
                await Task.yield()
            }
            status = "已恢复 \(restored) 张" + (found.count > restored ? "，\(found.count-restored) 张文件有变化或无法读取" : "")
            model.message = status
            report = nil
            restoring = false
        }
    }
}
