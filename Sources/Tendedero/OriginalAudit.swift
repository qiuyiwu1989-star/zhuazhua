import Darwin
import Foundation

/// Keep file checks out of SwiftUI and the network loop. Never trust a cached
/// result after a file is replaced, truncated or edited. Uploaders always hash
/// the actual bytes again regardless of this display cache.
enum OriginalAudit {
    struct Stamp:Hashable {
        let device:Int32
        let node:UInt64
        let size:Int64
        let modified:Int
        let changed:Int
        let modifiedNS:Int
        let changedNS:Int

        init?(_ path:String) {
            var info = stat()
            guard lstat(path,&info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_size > 0, info.st_size <= ShotRaster.limit else { return nil }
            device = info.st_dev
            node = info.st_ino
            size = info.st_size
            modified = info.st_mtimespec.tv_sec
            changed = info.st_ctimespec.tv_sec
            modifiedNS = info.st_mtimespec.tv_nsec
            changedNS = info.st_ctimespec.tv_nsec
        }
    }
    enum Status:String,Equatable { case verified, missing, changed, unreadable }
    struct Report:Equatable {
        var verified = 0
        var missing = 0
        var changed = 0
        var unreadable = 0
        var count:Int { verified + missing + changed + unreadable }
        var summary:String {
            var parts = ["已核对 \(count) 张","一致 \(verified) 张"]
            if missing > 0 { parts.append("缺失 \(missing) 张") }
            if changed > 0 { parts.append("内容不同 \(changed) 张") }
            if unreadable > 0 { parts.append("无法读取 \(unreadable) 张") }
            return parts.joined(separator:" · ")
        }
    }

    private struct Entry {
        let stamp:Stamp
        let status:Status
        let digest:String
    }
    private static let lock = NSLock()
    private static var entries:[String:Entry] = [:]

    static func cached(_ record:CaptureRecord) -> Status? {
        cached(path:record.file,digest:record.id)
    }

    static func cached(path:String,digest:String) -> Status? {
        guard let item = lock.withLock({ entries[path] }), item.digest == digest,
              Stamp(path) == item.stamp else { return nil }
        return item.status
    }
    static func inspect(_ row:CaptureRecord, directory:URL, force:Bool = false) -> Status {
        if !force, let status = cached(row) { return status }
        guard row.belongs(to:directory) else { return .unreadable }
        guard let stamp = Stamp(row.file) else {
            var item = stat()
            return lstat(row.file,&item) != 0 && errno == ENOENT ? .missing : .unreadable
        }
        let url = URL(fileURLWithPath:row.file)
        let status:Status = autoreleasepool {
            guard let bytes = try? ShotRaster.load(url) else { return .unreadable }
            guard ShotRaster.digest(bytes) == row.id else { return .changed }
            return (try? ShotRaster.image(bytes)) != nil ? .verified : .unreadable
        }
        guard stamp == Stamp(row.file) else { return .unreadable }
        lock.withLock { entries[row.file] = Entry(stamp:stamp,status:status,digest:row.id) }
        return status
    }

    /// Check library files in one background pass. A second cycle normally does
    /// just one lstat per unchanged original and no image decoding.
    static func unchanged(_ pictures:[RemoteLibrary.Picture], local:[CaptureRecord], directory:URL,
                          attachments:Set<String>) async -> Set<String> {
        let worker = Task.detached(priority:.utility) { () -> Set<String> in
            var unchanged = Set<String>()
            let stamps = Dictionary(pictures.map { ($0.digest,$0.modifiedAt) },uniquingKeysWith:{ first,_ in first })
            for row in local {
                if Task.isCancelled { break }
                guard let stamp = stamps[row.id], !stamp.isEmpty, stamp == row.remoteStamp,
                      row.remoteConflict == nil, !row.requiresSync,
                      inspect(row,directory:directory) == .verified else { continue }
                if attachments.contains(row.id) {
                    let url = directory.appendingPathComponent("note-attachments").appendingPathComponent(row.id + ".png")
                    guard Stamp(url.path) != nil else { continue }
                }
                unchanged.insert(row.id)
            }
            return unchanged
        }
        return await withTaskCancellationHandler(operation:{ await worker.value },onCancel:{ worker.cancel() })
    }

    static func scan(_ records:[CaptureRecord],directory:URL,
                     progress:(Report)->Void = { _ in }) throws -> Report {
        var report = Report()
        for record in records {
            try Task.checkCancellation()
            switch inspect(record,directory:directory,force:true) {
            case .verified: report.verified += 1
            case .missing: report.missing += 1
            case .changed: report.changed += 1
            case .unreadable: report.unreadable += 1
            }
            if report.count % 25 == 0 { progress(report) }
        }
        try Task.checkCancellation()
        return report
    }
}

extension WebsiteCapture {
    func checkOriginals() {
        guard auditTask == nil else { return }
        let list = records
        let directory = storage
        let token = UUID()
        auditID = token
        auditProgress = 0
        auditReport = nil
        auditTask = Task {
            let worker = Task.detached(priority:.utility) {
                try OriginalAudit.scan(list,directory:directory) { current in
                    Task { @MainActor in
                        if self.auditID == token { self.auditProgress = current.count }
                    }
                }
            }
            let report = try? await withTaskCancellationHandler(operation:{ try await worker.value },
                                                                 onCancel:{ worker.cancel() })
            guard self.auditID == token else { return }
            self.auditID = nil
            self.auditReport = report
            self.auditTask = nil
            self.auditProgress = nil
        }
    }
    func cancelAudit() {
        auditID = nil
        auditTask?.cancel()
        auditTask = nil
        auditProgress = nil
        auditReport = nil
    }
}
