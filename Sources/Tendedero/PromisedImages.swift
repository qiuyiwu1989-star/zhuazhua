import AppKit
import Darwin
import UniformTypeIdentifiers

/// Drag-only. A file promise may include the Finder icon as TIFF data. Only
/// the file delivered through AppKit's reader is eligible for the library.
@MainActor
protocol PromisedImageSource:AnyObject {
    var fileTypes:[String] { get }
    var fileNames:[String] { get }
    func receive(in folder:URL,queue:OperationQueue,reader:@escaping @Sendable (URL,Error?) -> Void)
}
extension NSFilePromiseReceiver:PromisedImageSource {
    func receive(in folder:URL,queue:OperationQueue,reader:@escaping @Sendable (URL,Error?) -> Void) {
        receivePromisedFiles(atDestination:folder,options:[:],operationQueue:queue,reader:reader)
    }
}

/// A private, non-watched staging folder per drag. The provider never chooses
/// an archive location. Read the promised bytes while the file is coordinated.
struct PromisedImageFolder {
    let url:URL
    private let node:UInt64
    private let device:Int32

    init(in directory:URL) throws {
        let target = directory.appendingPathComponent(".incoming-"+UUID().uuidString,isDirectory:true)
        guard mkdir(target.path,0o700) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        var info = stat()
        guard lstat(target.path,&info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw CocoaError(.fileWriteNoPermission)
        }
        url = target
        node = info.st_ino
        device = info.st_dev
    }
    private func matches(_ info:stat) -> Bool {
        info.st_mode & S_IFMT == S_IFDIR && info.st_ino == node && info.st_dev == device
    }
    func read(_ file:URL) throws -> Data {
        guard file.isFileURL, !file.lastPathComponent.hasPrefix("."),
              !file.lastPathComponent.utf8.contains(0), !file.lastPathComponent.contains("/"),
              file.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path ==
                url.standardizedFileURL.resolvingSymlinksInPath().path else { throw CocoaError(.fileReadNoPermission) }
        let dir = open(url.path,O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { close(dir) }
        var info = stat()
        guard fstat(dir,&info) == 0, matches(info) else { throw CocoaError(.fileReadNoPermission) }
        let fd = openat(dir,file.lastPathComponent,O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let handle = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer { try? handle.close() }
        guard fstat(fd,&info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_size > 0, info.st_size <= ShotRaster.limit,
              let data = try handle.read(upToCount:Int(info.st_size)), data.count == info.st_size,
              try handle.read(upToCount:1)?.isEmpty != false else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return data
    }
    func remove() {
        var info = stat()
        guard lstat(url.path,&info) == 0, matches(info) else { return }
        try? FileManager.default.removeItem(at:url)
    }
}

@MainActor
final class PromisedImages {
    private let sources:[PromisedImageSource]
    private let staging:PromisedImageFolder
    private let operations = OperationQueue()
    private var deadline:Task<Void,Never>?
    private var finished = false
    private var received = 0
    private var succeeded = 0
    private let timeout:Duration
    private let onImage:(Data,String)->Bool
    private let onEnd:(Int,Int)->Void

    init(sources:[PromisedImageSource],directory:URL,timeout:Duration = .seconds(60),
         onImage:@escaping (Data,String)->Bool,onEnd:@escaping (Int,Int)->Void) throws {
        let types = sources.flatMap(\.fileTypes)
        guard !sources.isEmpty, sources.count <= 32, types.count <= 32,
              sources.allSatisfy({ !$0.fileTypes.isEmpty }),
              types.allSatisfy({ UTType($0)?.conforms(to:.image) == true ||
                    UTType(filenameExtension:$0)?.conforms(to:.image) == true }) else {
            throw CaptureFailure(message:"请每次拖入最多 32 张图片，或先存到访达再导入")
        }
        self.sources = sources
        self.staging = try PromisedImageFolder(in:directory)
        self.timeout = timeout
        self.onImage = onImage
        self.onEnd = onEnd
        operations.maxConcurrentOperationCount = 1
        operations.qualityOfService = .userInitiated
    }
    private var expected:Int {
        sources.reduce(0) { $0 + max(1,$1.fileNames.isEmpty ? $1.fileTypes.count : $1.fileNames.count) }
    }
    func start() {
        guard deadline == nil, !finished else { return }
        deadline = Task { [weak self,timeout] in
            do { try await Task.sleep(for:timeout) } catch { return }
            self?.finish()
        }
        for source in sources {
            source.receive(in:staging.url,queue:operations) { [weak self,staging] file,error in
                let bytes = error == nil ? try? staging.read(file) : nil
                let title = file.deletingPathExtension().lastPathComponent
                Task { @MainActor in self?.arrived(bytes,title:title) }
            }
        }
    }
    private func arrived(_ data:Data?,title:String) {
        guard !finished else { return }
        received += 1
        if let data, onImage(data,title) { succeeded += 1 }
        if received >= expected || received >= 32 { finish() }
    }
    private func finish() {
        guard !finished else { return }
        finished = true
        deadline?.cancel()
        deadline = nil
        let failed = max(received,expected) - succeeded
        staging.remove()
        onEnd(succeeded,failed)
    }
    deinit { deadline?.cancel(); staging.remove() }
}
