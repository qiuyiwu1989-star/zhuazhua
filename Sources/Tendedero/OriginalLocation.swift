import Foundation
import ImageIO
import UniformTypeIdentifiers

enum OriginalLocation {
    static let extensions = ["png", "jpg", "jpeg", "heic", "heif", "tif", "tiff", "webp", "gif", "avif", "bmp"]
    static func safeExtension(_ ext: String?, bytes: Data) -> String {
        let supplied = ext?.lowercased() ?? ""
        if let source = CGImageSourceCreateWithData(bytes as CFData, nil),
           let type = CGImageSourceGetType(source) as String?, let format = UTType(type) {
            if extensions.contains(supplied), UTType(filenameExtension: supplied) == format { return supplied }
            if let actual = format.preferredFilenameExtension, extensions.contains(actual) { return actual }
        }
        return extensions.contains(supplied) ? supplied : "png"
    }
    static func validName(_ url:URL, digest:String) -> Bool {
        guard Merge.valid(digest), extensions.contains(url.pathExtension.lowercased()) else { return false }
        let stem = url.deletingPathExtension().lastPathComponent
        if stem == digest || stem == digest + ".recovered" { return true }
        let prefix = digest + ".recovered-"
        return stem.hasPrefix(prefix) && UUID(uuidString:String(stem.dropFirst(prefix.count))) != nil
    }
    static func regularFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys:[.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              let count = values.fileSize, count > 0, count <= ShotRaster.limit else { return false }
        return !ShotStorage.standard.owns(url)
    }
    static func matches(_ url: URL, digest: String) -> Bool {
        guard regularFile(url), let data = try? ShotRaster.load(url) else { return false }
        return ShotRaster.digest(data) == digest && (try? ShotRaster.image(data)) != nil
    }
}

extension CaptureRecord {
    func belongs(to directory:URL) -> Bool {
        let url = URL(fileURLWithPath:file)
        return OriginalLocation.validName(url, digest:id) &&
            directory.standardizedFileURL.path == url.deletingLastPathComponent().standardizedFileURL.path &&
            !ShotStorage.standard.owns(url)
    }

    /// A restored ledger still contains absolute paths from the previous Mac.
    /// Only look for matching digests inside the current library. Never open
    /// the original path or overwrite a different image occupying its name.
    func relocated(to directory: URL) -> CaptureRecord {
        guard Merge.valid(id), !belongs(to:directory) else { return self }
        var row = self
        let old = URL(fileURLWithPath:file)
        let ext = OriginalLocation.extensions.contains(old.pathExtension.lowercased()) ? old.pathExtension.lowercased() : "png"
        let preferred = directory.appendingPathComponent(id + "." + ext)
        var local = preferred
        let names = [old.lastPathComponent] + ([ext] + OriginalLocation.extensions).flatMap { [id + "." + $0, id + ".recovered." + $0] }
        if let match = names.lazy.map({ directory.appendingPathComponent($0) }).first(where: {
            OriginalLocation.validName($0,digest:id) && OriginalLocation.matches($0,digest:id)
        }) {
            local = match
        } else if FileManager.default.fileExists(atPath:preferred.path) {
            local = directory.appendingPathComponent(id + ".recovered." + ext)
            if FileManager.default.fileExists(atPath:local.path) {
                local = directory.appendingPathComponent(id + ".recovered-" + UUID().uuidString + "." + ext)
            }
        }
        row.file = local.path
        if source == file { row.source = row.file }
        return row
    }
}
