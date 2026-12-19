import Foundation
import Darwin

private typealias Ptr = UnsafeMutableRawPointer
private typealias Open = @convention(c) (Ptr, UnsafePointer<CChar>) -> Ptr?
private typealias Blocks = @convention(c) (Ptr, Ptr, Int32, Int32) -> Int32

// libbluray makes synchronous callbacks. Only wait on the dedicated disc queue.
private final class BridgeResult<T>: @unchecked Sendable { var value: T? }
private func waitFor<T>(_ body: @escaping @Sendable () async throws -> T) -> T? {
    let result = BridgeResult<T>()
    let done = DispatchSemaphore(value: 0)
    let task = Task.detached {
        defer { done.signal() }
        result.value = try? await body()
    }
    guard done.wait(timeout: .now() + 30) == .success else { task.cancel(); return nil }
    return result.value
}

private final class DiscReader {
    let file: any VFSFileHandle
    var pos: Int64 = 0
    var start: Int64 = 0
    var data = Data()
    init(_ file: any VFSFileHandle) { self.file = file }

    func copy(_ buffer: Ptr, _ size: Int64) -> Int64 {
        guard size >= 0, pos >= 0 else { return -1 }
        var n: Int64 = 0
        while n < size && UInt64(pos) < file.length {
            if pos < start || pos - start >= data.count {
                let offset = UInt64(pos)
                let count = Int(min(file.length - offset, 512 * 1024))
                guard let chunk = waitFor({ [file] in try await file.read(at: offset, length: count) }),
                      !chunk.isEmpty, chunk.count <= count else { return -1 }
                data = chunk
                start = pos
            }
            let count = min(size - n, Int64(data.count) - (pos - start))
            data.withUnsafeBytes { buffer.advanced(by: Int(n)).copyMemory(from: $0.baseAddress!.advanced(by: Int(pos-start)), byteCount: Int(count)) }
            pos += count
            n += count
        }
        return n
    }
}

private func reader(_ ptr: Ptr) -> DiscReader {
    Unmanaged<DiscReader>.fromOpaque(ptr.load(as: Ptr.self)).takeUnretainedValue()
}

// ABI mirrors of BD_FILE_H and BD_DIR_H in libbluray 1.4 filesystem.h.
private struct DiscFile {
    let context: Ptr
    let close: @convention(c) (Ptr) -> Void = { ptr in
        let r = Unmanaged<DiscReader>.fromOpaque(ptr.load(as: Ptr.self)).takeRetainedValue()
        _ = waitFor { await r.file.close() }
        ptr.deallocate()
    }
    let seek: @convention(c) (Ptr, Int64, Int32) -> Int64 = { ptr, delta, origin in
        let r = reader(ptr)
        guard (0...2).contains(origin), let end = Int64(exactly: r.file.length) else { return -1 }
        let (next, overflow) = [0, r.pos, end][Int(origin)].addingReportingOverflow(delta)
        guard !overflow, next >= 0 else { return -1 }
        r.pos = next
        return next
    }
    let tell: @convention(c) (Ptr) -> Int64 = { reader($0).pos }
    let eof: @convention(c) (Ptr) -> Int32 = { UInt64(reader($0).pos) >= reader($0).file.length ? 1 : 0 }
    let read: @convention(c) (Ptr, Ptr, Int64) -> Int64 = { reader($0).copy($1, $2) }
    let write: @convention(c) (Ptr, Ptr, Int64) -> Int64 = { _,_,_ in -1 }
}

private final class DiscNames {
    var entries: [String]
    init(_ entries: [VFSEntry]) { self.entries = entries.map(\.name).filter { $0.utf8.count < 256 }.reversed() }
}
private struct DiscDirectory {
    let context: Ptr
    let close: @convention(c) (Ptr) -> Void = { ptr in
        Unmanaged<DiscNames>.fromOpaque(ptr.load(as: Ptr.self)).release()
        ptr.deallocate()
    }
    let read: @convention(c) (Ptr, Ptr) -> Int32 = { ptr, out in
        let names = Unmanaged<DiscNames>.fromOpaque(ptr.load(as: Ptr.self)).takeUnretainedValue()
        guard let name = names.entries.popLast() else { return 1 }
        name.withCString { out.copyMemory(from: $0, byteCount: name.utf8.count + 1) }
        return 0
    }
}

private final class DiscSource {
    let vfs: any VFSFileSystem
    let root: String
    var image: DiscReader?
    private var listings: [String: [VFSEntry]] = [:]
    func entries(_ path: String) -> [VFSEntry]? {
        if let cached = listings[path] { return cached }
        let result = waitFor { [vfs] in try await vfs.listDirectory(at: path) }
        listings[path] = result
        return result
    }
    init(_ vfs: any VFSFileSystem, _ root: String) { self.vfs = vfs; self.root = root }
    func path(_ name: UnsafePointer<CChar>) -> String? {
        let parts = String(cString: name).split(separator: "/")
        guard !parts.contains(".."), !parts.contains("."), !parts.contains(where: { $0.contains("\\") }) else { return nil }
        var result = root
        for part in parts {
            // Avoid probing optional missing files and repeated network directory reads.
            guard let match = entries(result)?.first(where: { $0.name.caseInsensitiveCompare(String(part)) == .orderedSame }),
                  !match.name.contains("/"), !match.name.contains("\\") else { return nil }
            result = result.isEmpty ? match.name : result + "/" + match.name
        }
        return result
    }
    static let openFile: Open = { ptr, name in
        let source = Unmanaged<DiscSource>.fromOpaque(ptr).takeUnretainedValue()
        guard let path = source.path(name),
              let file = waitFor({ [vfs = source.vfs] in try await vfs.openFile(at: path) }) else { return nil }
        let p = UnsafeMutablePointer<DiscFile>.allocate(capacity: 1)
        p.initialize(to: DiscFile(context: Unmanaged.passRetained(DiscReader(file)).toOpaque()))
        return Ptr(p)
    }
    static let openDirectory: Open = { ptr, name in
        let source = Unmanaged<DiscSource>.fromOpaque(ptr).takeUnretainedValue()
        guard let path = source.path(name),
              let entries = source.entries(path) else { return nil }
        let p = UnsafeMutablePointer<DiscDirectory>.allocate(capacity: 1)
        p.initialize(to: DiscDirectory(context: Unmanaged.passRetained(DiscNames(entries)).toOpaque()))
        return Ptr(p)
    }
    static let blocks: Blocks = { ptr, buffer, lba, count in
        guard let r = Unmanaged<DiscSource>.fromOpaque(ptr).takeUnretainedValue().image,
              lba >= 0, count > 0 else { return -1 }
        r.pos = Int64(lba) * 2048
        let bytes = r.copy(buffer, Int64(count) * 2048)
        return bytes < 0 ? -1 : Int32(bytes / 2048)
    }
}

final class NetworkDisc: VFSFileHandle, @unchecked Sendable {
    let contentType = "video/mp2t"
    private(set) var length: UInt64 = 0
    private let queue = DispatchQueue(label: "Orbiray.bluray")
    private let source: DiscSource
    private var library: Ptr?
    private var disc: Ptr?
    private var position: Int64 = 0
    private let cancellationLock = NSLock()
    private var epoch = 0
    private var restart: (() -> Bool)?
    private typealias Read = @convention(c) (Ptr, Ptr, Int32) -> Int32
    private typealias Seek = @convention(c) (Ptr, UInt64) -> Int64
    private var readBytes: Read?
    private var seek: Seek?

    private init(source: DiscSource) { self.source = source }

    static func open(vfs: any VFSFileSystem, path: String) async throws -> NetworkDisc {
        let parts = path.split(separator: "/").map(String.init)
        guard let name = parts.last, !parts.contains("..") else { throw VFSError.invalidPath("Blu-ray") }
        let iso = name.lowercased().hasSuffix(".iso")
        let index = parts.lastIndex { $0.uppercased() == "BDMV" }
        var list: UInt32?
        if name.lowercased().hasSuffix(".mpls") {
            guard let index, index + 3 == parts.count, parts[index+1].uppercased() == "PLAYLIST",
                  name.count == 10, let id = UInt32(name.prefix(5)) else { throw VFSError.invalidPath("MPLS") }
            list = id
        } else if !iso && index == nil { throw VFSError.invalidPath("BDMV") }
        let source = DiscSource(vfs, parts.prefix(index ?? 0).joined(separator: "/"))
        if iso { source.image = DiscReader(try await vfs.openFile(at: path)) }
        let result = NetworkDisc(source: source)
        let playlist = list
        do {
            try await withCheckedThrowingContinuation { continuation in
                result.queue.async { continuation.resume(with: Result { try result.start(playlist) }) }
            }
            try Task.checkCancellation()
            return result
        } catch { await result.close(); throw error }
    }

    private func symbol<T>(_ name: String) throws -> T {
        guard let library, let p = dlsym(library, name) else { throw VFSError.unsupported("缺少蓝光组件 " + name) }
        return unsafeBitCast(p, to: T.self)
    }
    private func start(_ playlist: UInt32?) throws {
        let file = Bundle.main.privateFrameworksURL?.appendingPathComponent("LibmpvDynamic.framework/LibmpvDynamic").path
        let path = ProcessInfo.processInfo.environment["ORBIRAY_LIBMPV_DYLIB"] ?? file ?? "@rpath/LibmpvDynamic.framework/LibmpvDynamic"
        library = dlopen(path, RTLD_LOCAL | RTLD_NOW)
        let create: @convention(c) () -> Ptr? = try symbol("bd_init")
        guard let handle = create() else { throw VFSError.connectionFailed("蓝光内核初始化失败") }
        disc = handle
        let opaque = Unmanaged.passUnretained(source).toOpaque()
        let ok: Int32
        if source.image != nil {
            let open: @convention(c) (Ptr,Ptr,Blocks) -> Int32 = try symbol("bd_open_stream")
            ok = open(handle, opaque, DiscSource.blocks)
        } else {
            let open: @convention(c) (Ptr,Ptr,Open,Open) -> Int32 = try symbol("bd_open_files")
            ok = open(handle, opaque, DiscSource.openDirectory, DiscSource.openFile)
        }
        let titles: @convention(c) (Ptr,UInt8,UInt32) -> UInt32 = try symbol("bd_get_titles")
        let main: @convention(c) (Ptr) -> Int32 = try symbol("bd_get_main_title")
        let select: @convention(c) (Ptr,UInt32) -> Int32 = try symbol(playlist == nil ? "bd_select_title" : "bd_select_playlist")
        let size: @convention(c) (Ptr) -> UInt64 = try symbol("bd_get_title_size")
        guard ok == 1, titles(handle,0,0) > 0,
              let title = playlist ?? UInt32(exactly: main(handle)), select(handle,title) == 1, size(handle) > 0 else {
            throw VFSError.unsupported("无法读取蓝光原盘，请检查目录结构、加密状态及随机读取支持")
        }
        let info: @convention(c) (Ptr,UInt32,UInt32) -> Ptr? = try symbol(playlist == nil ? "bd_get_title_info" : "bd_get_playlist_info")
        let free: @convention(c) (Ptr) -> Void = try symbol("bd_free_title_info")
        restart = { select(handle,title) == 1 }
        // libbluray 1.4.0 arm64 clpi_data.h: offsetof(CLPI_CL,cpi) == 112.
        // Neither bd_seek nor bd_seek_time tolerates empty entry point maps.
        if let metadata = info(handle,title,0) {
            defer { free(metadata) }
            let count = metadata.load(fromByteOffset: 16, as: UInt32.self)
            let getClip: @convention(c) (Ptr,UInt32) -> Ptr? = try symbol("bd_get_clpi")
            let freeClip: @convention(c) (Ptr) -> Void = try symbol("bd_free_clpi")
            if (1...4096).contains(count), (0..<count).allSatisfy({ index in
                guard let clip = getClip(handle,index) else { return false }
                defer { freeClip(clip) }
                guard clip.load(fromByteOffset: 113, as: UInt8.self) > 0,
                      let map = clip.load(fromByteOffset: 120, as: Ptr?.self) else { return false }
                return map.load(fromByteOffset: 4, as: Int32.self) > 0 && map.load(fromByteOffset: 8, as: Int32.self) > 0
            }) { seek = try symbol("bd_seek") }
        }
        length = size(handle)
        readBytes = try symbol("bd_read")

    }

    func read(at offset: UInt64, length count: Int) async throws -> Data {
        try Task.checkCancellation()
        guard offset < length, count > 0 else { return Data() }
        let revision = cancellationLock.withLock { epoch }
        let result: Data = try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard cancellationLock.withLock({ epoch == revision }) else { continuation.resume(throwing: VFSError.cancelled); return }
                guard let disc, let readBytes else { continuation.resume(throwing: VFSError.closed); return }
                if position < 0 || offset < position || offset - UInt64(position) > 1024 * 1024 {
                    if let seek { position = seek(disc,offset) }
                    else if position < 0 || offset < position { position = restart?() == true ? 0 : -1 }
                }
                guard position >= 0, position <= offset else { continuation.resume(throwing: VFSError.invalidPath("Blu-ray seek")); return }
                var data = Data(count: min(count, 1024 * 1024))
                var scratch = Data(count: position < offset ? 262144 : 0)
                while position < offset {
                    guard cancellationLock.withLock({ epoch == revision }) else { continuation.resume(throwing: VFSError.cancelled); return }
                    let n = scratch.withUnsafeMutableBytes { readBytes(disc,$0.baseAddress!,Int32(min(UInt64($0.count),offset-UInt64(position)))) }
                    guard n > 0 else { continuation.resume(throwing: VFSError.connectionFailed("蓝光跳转失败")); return }
                    position += Int64(n)
                }
                let n = data.withUnsafeMutableBytes { readBytes(disc,$0.baseAddress!,Int32($0.count)) }
                guard n >= 0 else { continuation.resume(throwing: VFSError.connectionFailed("蓝光读取失败")); return }
                position += Int64(n)
                continuation.resume(returning: data.prefix(Int(n)))
            }
        }
        try Task.checkCancellation()
        return result
    }
    func cancel() async { cancellationLock.withLock { epoch &+= 1 } }
    func close() async {
        await cancel()
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                if let disc, let close: @convention(c) (Ptr) -> Void = try? symbol("bd_close") { close(disc) }
                restart = nil
                disc = nil
                if let image = source.image { _ = waitFor { await image.file.close() }; source.image = nil }
                if let library { dlclose(library) }
                library = nil
                continuation.resume()
            }
        }
    }
}
