import Darwin
import Foundation

/// Detect a second running copy or a restore from backup. Atomic rename alone
/// avoids partial JSON but would still let an old snapshot replace a new one.
@MainActor
final class LocalLedger {
    let url: URL
    private var baseline: Data?
    private var loaded = false

    init(_ url: URL) { self.url = url }

    private func read() throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try handle.readToEnd() ?? Data()
    }

    func load<T: Decodable>(_ type: T.Type) throws -> T? {
        let raw = try read()
        let value = try raw.map { try JSONDecoder().decode(type, from: $0) }
        baseline = raw
        loaded = true
        return value
    }

    func save<T: Encodable>(_ value: T) throws {
        guard loaded else { throw CaptureFailure(message: "原记录读取失败，已暂停写入") }
        let bytes = try JSONEncoder().encode(value)
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let lock = directory.appendingPathComponent("." + url.lastPathComponent + ".lock")
        let lockFD = open(lock.path, O_CREAT | O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(lockFD) }
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
            throw CaptureFailure(message: "另一个窗口正在保存，稍后重试")
        }
        defer { flock(lockFD, LOCK_UN) }
        guard try read() == baseline else {
            throw CaptureFailure(message: "本地文件已被其他程序修改。请先保留当前编辑，再重新打开爪爪")
        }
        if bytes == baseline { return }
        let temp = directory.appendingPathComponent(".save-" + UUID().uuidString)
        let fd = open(temp.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { try? fm.removeItem(at:temp) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc:true)
        try handle.write(contentsOf: bytes)
        try handle.close()
        guard rename(temp.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        baseline = bytes
    }
}
