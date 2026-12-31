import Foundation
import Darwin

/// A portable copy of the ordinary library. Never enumerate the source directory:
/// it can also hold device credentials, private screenshots and unredacted layers.
enum LibraryBackup {
    struct Snapshot {
        let directory:URL
        let images:[CaptureRecord]
        let notes:[TextNote]
        let quotes:[Highlight]
        let topics:ResearchTopics.State
        @MainActor init(images:WebsiteCapture,notes:Notes,quotes:HighlightLibrary,topics:ResearchTopics) throws {
            guard images.syncReadable, notes.syncReadable, quotes.error.isEmpty, topics.syncReadable,
                  images.pictureDrafts.isEmpty else {
                throw CaptureFailure(message:"有未保存的编辑或本机记录读取异常，请先在资料库中处理。")
            }
            directory = images.storage
            self.images = images.records
            self.notes = notes.records
            self.quotes = quotes.items
            self.topics = topics.state
        }
    }
    struct Summary:Codable,Equatable {
        let images:Int
        let notes:Int
        let quotes:Int
        let topics:Int
        let attachments:Int
        let missingImages:[String]
        let missingAttachments:[String]
        var incomplete:Bool { !missingImages.isEmpty || !missingAttachments.isEmpty }
        var text:String {
            var parts = ["\(images - missingImages.count) / \(images) 张原图","\(notes) 篇笔记",
                         "\(attachments - missingAttachments.count) / \(attachments) 份附件",
                         "\(quotes) 条划线","\(topics) 个主题"]
            if !missingImages.isEmpty { parts.append("缺少 \(missingImages.count) 张原图，记录已保留") }
            if !missingAttachments.isEmpty { parts.append("缺少 \(missingAttachments.count) 份附件") }
            return parts.joined(separator:" · ")
        }
    }
    struct Manifest:Codable,Equatable {
        let format:Int
        let created:Date
        let summary:Summary
        let checksums:[String:String]
    }
    struct Unavailable:Identifiable {
        let digest:String
        let title:String
        let kind:String
        var id:String { kind + digest }
    }
    struct Copy {
        let folder:URL
        let manifest:Manifest
        let unavailable:[Unavailable]
        var hasRecords:Bool {
            let s = manifest.summary
            return s.images + s.notes + s.quotes + s.topics > 0
        }
        var dataFolder:URL { folder.appendingPathComponent(LibraryBackup.dataName,isDirectory:true) }
    }
    static let dataName = "QiuyiwuCapture"
    static let indexName = "爪爪备份清单.json"
    private static let metadataLimit = 256 * 1024 * 1024
    private static var invalid:CaptureFailure {
        CaptureFailure(message:"备份清单、记录或文件不一致，请保留现有资料并检查备份。")
    }
    private static func validUUID(_ id:String) -> Bool {
        UUID(uuidString:id)?.uuidString.lowercased() == id
    }
    private static func folder(_ url:URL) throws {
        var info = stat()
        guard url.isFileURL, lstat(url.path,&info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw invalid }
    }
    private static func createFolder(_ url:URL) throws {
        guard mkdir(url.path,0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }
    }

    /// No relative paths supplied by the manifest are opened. Only call with a
    /// filename constructed locally or a validated content identifier.
    private static func read(_ url:URL, limit:Int = metadataLimit) throws -> Data {
        try folder(url.deletingLastPathComponent())
        let fd = open(url.path,O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw invalid }
        let file = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd,&info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= limit else { throw invalid }
        var data = Data()
        while data.count < info.st_size {
            try Task.checkCancellation()
            let count = min(Int(info.st_size) - data.count,1024 * 1024)
            guard let chunk = try file.read(upToCount:count), !chunk.isEmpty else { throw invalid }
            data.append(chunk)
        }
        guard try file.read(upToCount:1)?.isEmpty != false else { throw invalid }
        return data
    }
    private static func original(_ url:URL, id:String) -> Data? {
        autoreleasepool {
            guard let data = try? read(url,limit:ShotRaster.limit),
                  ShotRaster.digest(data) == id, (try? ShotRaster.image(data)) != nil else { return nil }
            return data
        }
    }
    private static func attachmentIDs(_ notes:[TextNote]) -> Set<String> {
        Set(notes.flatMap { $0.attachments + ($0.remoteConflict?.attachments ?? []) })
    }
    private static func safeRecord(_ image:CaptureRecord) -> CaptureRecord {
        var result = image
        let name = URL(fileURLWithPath:image.file).lastPathComponent
        result.file = name
        result.source = name
        result.folder = ""
        result.folderName = ""
        result.state = "已收集"
        result.digest = nil
        result.noteDigest = nil
        result.error = nil
        result.ocrError = nil
        result.shotOrigin?.app = nil
        if result.vaultError != nil { result.vaultSyncedAt = nil }
        result.vaultError = nil
        return result
    }
    private static func checkIDs(_ images:[CaptureRecord],_ notes:[TextNote],_ quotes:[Highlight]) throws {
        guard Set(images.map(\.id)).count == images.count, images.allSatisfy({Merge.valid($0.id)}),
              Set(notes.map(\.id)).count == notes.count, notes.allSatisfy({validUUID($0.id)}),
              Set(quotes.map(\.id)).count == quotes.count, quotes.allSatisfy({validUUID($0.id) && !$0.text.isEmpty}),
              attachmentIDs(notes).allSatisfy(Merge.valid) else { throw invalid }
    }

    typealias Progress = @Sendable (String,Int,Int) -> Void
    static func write(_ source:Snapshot, in parent:URL, progress:Progress = { _,_,_ in }) throws -> Copy {
        try Task.checkCancellation()
        try folder(source.directory)
        try folder(parent)
        let from = source.directory.resolvingSymlinksInPath().standardizedFileURL.path
        let to = parent.resolvingSymlinksInPath().standardizedFileURL.path
        guard from != to, !to.hasPrefix(from + "/"), !OriginalRecovery.excluded(parent),
              !ShotStorage.isManaged(parent), !to.components(separatedBy:"/").contains(where:{ $0.hasPrefix("爪爪资料备份-") && $0.hasSuffix(".noindex") }) else {
            throw CaptureFailure(message:"请选择资料库之外的备份位置。")
        }
        try checkIDs(source.images,source.notes,source.quotes)
        guard source.topics.valid else { throw invalid }
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier:"en_US_POSIX")
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        let now = Date()
        let uuid = UUID().uuidString
        let target = parent.appendingPathComponent("爪爪资料备份-" + stamp.string(from:now) + "-" + uuid.prefix(6) + ".noindex",isDirectory:true)
        let staging = parent.appendingPathComponent(".zhuazhua-staging-" + uuid,isDirectory:true)
        try createFolder(staging)
        var published = false
        defer { if !published { try? FileManager.default.removeItem(at:staging) } }
        let root = staging.appendingPathComponent(dataName,isDirectory:true)
        try createFolder(root)
        try createFolder(root.appendingPathComponent("Highlights"))
        try createFolder(root.appendingPathComponent("note-attachments"))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
        var checks = [String:String]()
        func save(_ path:String,_ data:Data) throws {
            try Task.checkCancellation()
            guard data.count <= metadataLimit, checks[path] == nil else { throw invalid }
            try ShotStorage.create(data,at:root.appendingPathComponent(path))
            checks[path] = ShotRaster.digest(data)
        }
        var missing = [String](), absent = [String]()
        let attachments = attachmentIDs(source.notes)
        let total = source.images.count + source.quotes.count + attachments.count
        var done = 0
        func step() { done += 1; progress("复制",done,total) }
        var paths = [String:URL]()
        for image in source.images {
            try Task.checkCancellation()
            guard image.belongs(to:source.directory) else { throw invalid }
            let url = URL(fileURLWithPath:image.file)
            if let bytes = original(url,id:image.id) {
                try save(url.lastPathComponent,bytes)
                paths[image.id] = root.appendingPathComponent(url.lastPathComponent)
            } else { missing.append(image.id) }
            step()
        }
        for id in attachments.sorted() {
            try Task.checkCancellation()
            let name = "note-attachments/" + id + ".png"
            let url = paths[id] ?? source.directory.appendingPathComponent(name)
            if let data = original(url,id:id) { try save(name,data) }
            else { absent.append(id) }
            step()
        }
        for var quote in source.quotes {
            quote.context = nil
            quote.threadID = nil
            quote.matchState = nil
            try save("Highlights/" + quote.id + ".json",encoder.encode(quote))
            step()
        }
        try save("captures.json",encoder.encode(source.images.map(safeRecord)))
        var notes = source.notes
        for i in notes.indices { notes[i].error = nil }
        try save("notes.json",encoder.encode(notes))
        try save("research-topics.json",encoder.encode(source.topics))
        let counts = Summary(images:source.images.count,notes:notes.count,quotes:source.quotes.count,
                             topics:source.topics.topics.count,attachments:attachments.count,
                             missingImages:missing.sorted(),missingAttachments:absent)
        let manifest = Manifest(format:1,created:now,summary:counts,checksums:checks)
        try ShotStorage.create(encoder.encode(manifest),at:staging.appendingPathComponent(indexName))
        let confirmed = try verify(staging,progress:progress)
        try Task.checkCancellation()
        guard confirmed.manifest == manifest else { throw invalid }
        try FileManager.default.moveItem(at:staging,to:target)
        published = true
        return Copy(folder:target,manifest:manifest,unavailable:confirmed.unavailable)
    }

    static func verify(_ backup:URL,progress:Progress = { _,_,_ in }) throws -> Copy {
        try Task.checkCancellation()
        try folder(backup)
        let decoder = JSONDecoder()
        let manifest = try decoder.decode(Manifest.self,from:read(backup.appendingPathComponent(indexName)))
        guard manifest.format == 1 else { throw invalid }
        let root = backup.appendingPathComponent(dataName,isDirectory:true)
        try folder(root)
        let checks = manifest.checksums
        var seen = Set<String>()
        func load(_ name:String,_ id:String? = nil) throws -> Data {
            try Task.checkCancellation()
            guard let hash = checks[name], Merge.valid(hash), id == nil || id == hash, seen.insert(name).inserted else { throw invalid }
            let data = try read(root.appendingPathComponent(name),limit:id == nil ? metadataLimit : ShotRaster.limit)
            guard ShotRaster.digest(data) == hash else { throw invalid }
            if id != nil { _ = try ShotRaster.image(data) }
            progress("校验",seen.count,checks.count)
            return data
        }
        let images = try decoder.decode([CaptureRecord].self,from:load("captures.json"))
        let notes = try decoder.decode([TextNote].self,from:load("notes.json"))
        guard notes.allSatisfy({ $0.error == nil && ($0.remoteConflict == nil || $0.remoteConflict?.id == $0.id) }) else { throw invalid }
        let topics = try decoder.decode(ResearchTopics.State.self,from:load("research-topics.json"))
        let directory = root.appendingPathComponent("Highlights")
        try folder(directory)
        try folder(root.appendingPathComponent("note-attachments"))
        let names = try FileManager.default.contentsOfDirectory(atPath:directory.path).sorted()
        var quotes = [Highlight]()
        for name in names where !name.hasPrefix(".") {
            let id = String(name.dropLast(5))
            guard name.hasSuffix(".json"), validUUID(id) else { throw invalid }
            let quote = try decoder.decode(Highlight.self,from:load("Highlights/" + name))
            guard quote.id == id, quote.context == nil, quote.threadID == nil, quote.matchState == nil else { throw invalid }
            quotes.append(quote)
        }
        try checkIDs(images,notes,quotes)
        let missing = Set(manifest.summary.missingImages)
        let absent = Set(manifest.summary.missingAttachments)
        let attachments = attachmentIDs(notes)
        guard topics.valid, missing.isSubset(of:Set(images.map(\.id))), absent.isSubset(of:attachments) else { throw invalid }
        for image in images {
            guard image.file == image.source, !image.file.contains("/"), !image.file.utf8.contains(0),
                  image == safeRecord(image),
                  OriginalLocation.validName(URL(fileURLWithPath:image.file),digest:image.id) else { throw invalid }
            if !missing.contains(image.id) { _ = try autoreleasepool { try load(image.file,image.id) } }
        }
        for id in attachments.sorted() where !absent.contains(id) {
            _ = try autoreleasepool { try load("note-attachments/" + id + ".png",id) }
        }
        let expected = Summary(images:images.count,notes:notes.count,quotes:quotes.count,
                               topics:topics.topics.count,attachments:attachments.count,
                               missingImages:missing.sorted(),missingAttachments:absent.sorted())
        guard expected == manifest.summary, seen == Set(checks.keys) else { throw invalid }
        // Reject extra payloads, including hidden credentials and symlinks. Finder
        // metadata may appear on an external disk after a folder has been opened.
        func contents(_ directory:URL) throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath:directory.path)
                .filter { $0 != ".DS_Store" && !$0.hasPrefix("._") })
        }
        let files = Set(checks.keys.filter { !$0.contains("/") })
        let attachmentFiles = Set(attachments.subtracting(absent).map { $0 + ".png" })
        guard try contents(backup) == [dataName,indexName],
              try contents(root) == files.union(["Highlights","note-attachments"]),
              try contents(directory) == Set(quotes.map { $0.id + ".json" }),
              try contents(root.appendingPathComponent("note-attachments")) == attachmentFiles else { throw invalid }
        var unavailable = images.filter { missing.contains($0.id) }.map { image in
            Unavailable(digest:image.id,title:image.name.isEmpty ? "未命名图片" : image.name,kind:"原图")
        }
        var namesByID = [String:String]()
        for note in notes {
            for id in note.attachments + (note.remoteConflict?.attachments ?? []) where absent.contains(id) {
                namesByID[id] = note.title.isEmpty ? "未命名笔记" : note.title
            }
        }
        unavailable += absent.sorted().map { Unavailable(digest:$0,title:namesByID[$0] ?? "未命名笔记",kind:"附件") }
        return Copy(folder:backup,manifest:manifest,unavailable:unavailable)
    }
}

extension LibraryBackup {
    struct RestoreTarget {
        let images:WebsiteCapture
        let notes:Notes
        let highlights:HighlightLibrary
        let topics:ResearchTopics
        let vault:VaultSync
        @MainActor var empty:Bool {
            images.syncReadable && images.records.isEmpty && images.pictureDrafts.isEmpty &&
            images.canDisconnect && !images.automatic && images.auditTask == nil &&
            notes.syncReadable && notes.records.isEmpty && !notes.busy &&
            topics.syncReadable && topics.topics.isEmpty && topics.memberships.isEmpty && topics.favorites.isEmpty &&
            highlights.error.isEmpty && highlights.items.isEmpty && !vault.automatic &&
            !vault.checkingLibrary && !vault.busy && !vault.validating
        }
        @MainActor func check() throws {
            guard empty, try LibraryBackup.isEmptyDirectory(images.storage) else {
                throw CaptureFailure(message:"只允许导入空资料库。请保留本机内容，已有资料时可使用个人库同步或单独找回原图。")
            }
        }
    }
    private static func isEmptyDirectory(_ url:URL) throws -> Bool {
        try folder(url)
        let names = try FileManager.default.contentsOfDirectory(atPath:url.path)
        if names.isEmpty { return true }
        guard names == ["Highlights"] else { return false }
        let quotes = url.appendingPathComponent("Highlights")
        try folder(quotes)
        return try FileManager.default.contentsOfDirectory(atPath:quotes.path).isEmpty
    }
    /// Only verified, enumerated payloads are copied to a brand new sibling.
    /// The empty destination is checked again after the asynchronous copy.
    private static func stageRestore(_ reviewed:Copy, beside destination:URL,progress:Progress) throws -> Copy {
        let source = try verify(reviewed.folder,progress:progress)
        guard source.hasRecords, source.manifest == reviewed.manifest else { throw invalid }
        let parent = destination.deletingLastPathComponent()
        try folder(parent)
        let stage = parent.appendingPathComponent(".zz-import-" + UUID().uuidString,isDirectory:true)
        try createFolder(stage)
        var ready = false
        defer { if !ready { try? FileManager.default.removeItem(at:stage) } }
        let target = stage.appendingPathComponent(dataName)
        try createFolder(target)
        try createFolder(target.appendingPathComponent("Highlights"))
        try createFolder(target.appendingPathComponent("note-attachments"))
        let files = source.manifest.checksums.keys.sorted()
        for (i,name) in files.enumerated() {
            try Task.checkCancellation()
            let bytes = try read(source.dataFolder.appendingPathComponent(name))
            guard ShotRaster.digest(bytes) == source.manifest.checksums[name] else { throw invalid }
            try ShotStorage.create(bytes,at:target.appendingPathComponent(name))
            progress("导入",i+1,files.count)
        }
        try ShotStorage.create(JSONEncoder().encode(source.manifest),at:stage.appendingPathComponent(indexName))
        let copy = try verify(stage,progress:progress)
        guard copy.manifest == reviewed.manifest else { throw invalid }
        ready = true
        return copy
    }

    @MainActor static func restore(_ reviewed:Copy,into target:RestoreTarget,
                                   progress:@escaping Progress = { _,_,_ in }) async throws {
        try target.check()
        let destination = target.images.storage
        let worker = Task.detached(priority:.utility) {
            try stageRestore(reviewed,beside:destination,progress:progress)
        }
        let stage = try await withTaskCancellationHandler(operation:{ try await worker.value },onCancel:{ worker.cancel() })
        var swapped = false
        defer {
            if !swapped { try? FileManager.default.removeItem(at:stage.folder) }
        }
        try Task.checkCancellation()
        try target.check()
        // Atomic on APFS. If a filesystem does not support directory exchange,
        // do not fall back to overwriting individual database files.
        guard renamex_np(stage.dataFolder.path,destination.path,UInt32(RENAME_SWAP)) == 0 else {
            throw CaptureFailure(message:"无法安全切换本机资料库，原目录已保留。")
        }
        swapped = true
        // Never remove a user's old directory recursively, even after a successful swap.
        // A separate process could have written to it between the last check and the swap.
        guard (try? isEmptyDirectory(stage.dataFolder)) == true else {
            let reverted = renamex_np(stage.dataFolder.path,destination.path,UInt32(RENAME_SWAP)) == 0
            if reverted { throw CaptureFailure(message:"导入时其他程序写入了资料。已恢复原目录，请重新打开爪爪。") }
            throw CaptureFailure(message:"检测到并发写入。原目录已保留，请退出并检查 " + stage.dataFolder.path)
        }
        do {
            try target.images.loadRestoredRecords()
            try target.notes.loadRestoredRecords()
            try target.topics.loadRestoredRecords()
            try target.highlights.loadRestoredRecords()
        } catch {
            throw CaptureFailure(message:"已复制资料，读取时出现异常。请保留备份并重新打开爪爪。")
        }
        _ = rmdir(stage.dataFolder.appendingPathComponent("Highlights").path)
        _ = rmdir(stage.dataFolder.path)
        _ = unlink(stage.folder.appendingPathComponent(indexName).path)
        _ = rmdir(stage.folder.path)
    }
}
