import Darwin
import Foundation

// MARK: - C ABI Mirror for libsmb2 6.2 (verified against include/smb2/libsmb2.h)

private let SMB2TypeDirectory: UInt32 = 0x00000001

private struct SMB2Stat64Raw {
    var smb2_type: UInt32 = 0
    var smb2_nlink: UInt32 = 0
    var smb2_ino: UInt64 = 0
    var smb2_size: UInt64 = 0
    var smb2_atime: UInt64 = 0
    var smb2_atime_nsec: UInt64 = 0
    var smb2_mtime: UInt64 = 0
    var smb2_mtime_nsec: UInt64 = 0
    var smb2_ctime: UInt64 = 0
    var smb2_ctime_nsec: UInt64 = 0
    var smb2_btime: UInt64 = 0
    var smb2_btime_nsec: UInt64 = 0
}

private struct SMB2DirentRaw {
    var name: UnsafePointer<CChar>?
    var st: SMB2Stat64Raw
}

private final class LibSMB2DynamicSymbols: @unchecked Sendable {
    typealias FnInitContext = @convention(c) () -> OpaquePointer?
    typealias FnDestroyContext = @convention(c) (OpaquePointer?) -> Void
    typealias FnSetUser = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> Void
    typealias FnSetPassword = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> Void
    typealias FnSetDomain = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> Void
    typealias FnConnectShare = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    typealias FnDisconnectShare = @convention(c) (OpaquePointer?) -> Int32
    typealias FnGetError = @convention(c) (OpaquePointer?) -> UnsafePointer<CChar>?
    typealias FnOpendir = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> OpaquePointer?
    typealias FnReaddir = @convention(c) (OpaquePointer?, OpaquePointer?) -> UnsafeRawPointer?
    typealias FnClosedir = @convention(c) (OpaquePointer?, OpaquePointer?) -> Void
    typealias FnStat = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> Int32
    typealias FnOpen = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, Int32) -> OpaquePointer?
    typealias FnPread = @convention(c) (OpaquePointer?, OpaquePointer?, UnsafeMutablePointer<UInt8>?, UInt32, UInt64) -> Int32
    typealias FnClose = @convention(c) (OpaquePointer?, OpaquePointer?) -> Int32

    let dylibPath: String
    private let handle: UnsafeMutableRawPointer

    let initContext: FnInitContext
    let destroyContext: FnDestroyContext
    let setUser: FnSetUser
    let setPassword: FnSetPassword
    let setDomain: FnSetDomain
    let connectShare: FnConnectShare
    let disconnectShare: FnDisconnectShare
    let getError: FnGetError
    let opendir: FnOpendir
    let readdir: FnReaddir
    let closedir: FnClosedir
    let stat: FnStat
    let open: FnOpen
    let pread: FnPread
    let close: FnClose

    init?(candidatePaths: [String]) {
        var opened: (String, UnsafeMutableRawPointer)?
        for path in candidatePaths {
            if let h = dlopen(path, RTLD_NOW | RTLD_LOCAL) {
                opened = (path, h)
                break
            }
        }
        guard let (resolvedPath, h) = opened else { return nil }

        func load<T>(_ sym: String) -> T? {
            guard let raw = dlsym(h, sym) else { return nil }
            return unsafeBitCast(raw, to: T.self)
        }

        guard
            let fnInit: FnInitContext = load("smb2_init_context"),
            let fnDestroy: FnDestroyContext = load("smb2_destroy_context"),
            let fnUser: FnSetUser = load("smb2_set_user"),
            let fnPass: FnSetPassword = load("smb2_set_password"),
            let fnDomain: FnSetDomain = load("smb2_set_domain"),
            let fnConnect: FnConnectShare = load("smb2_connect_share"),
            let fnDisconnect: FnDisconnectShare = load("smb2_disconnect_share"),
            let fnErr: FnGetError = load("smb2_get_error"),
            let fnOpendir: FnOpendir = load("smb2_opendir"),
            let fnReaddir: FnReaddir = load("smb2_readdir"),
            let fnClosedir: FnClosedir = load("smb2_closedir"),
            let fnStat: FnStat = load("smb2_stat"),
            let fnOpen: FnOpen = load("smb2_open"),
            let fnPread: FnPread = load("smb2_pread"),
            let fnClose: FnClose = load("smb2_close")
        else {
            dlclose(h)
            return nil
        }

        self.dylibPath = resolvedPath
        self.handle = h
        self.initContext = fnInit
        self.destroyContext = fnDestroy
        self.setUser = fnUser
        self.setPassword = fnPass
        self.setDomain = fnDomain
        self.connectShare = fnConnect
        self.disconnectShare = fnDisconnect
        self.getError = fnErr
        self.opendir = fnOpendir
        self.readdir = fnReaddir
        self.closedir = fnClosedir
        self.stat = fnStat
        self.open = fnOpen
        self.pread = fnPread
        self.close = fnClose
    }

    deinit {
        dlclose(handle)
    }

    static func defaultCandidatePaths() -> [String] {
        var paths: [String] = []
        if let env = ProcessInfo.processInfo.environment["ORBIRAY_LIBSMB2_DYLIB"], !env.isEmpty {
            paths.append(env)
        }
        if let fwDir = Bundle.main.privateFrameworksURL {
            #if os(macOS)
            paths.append(fwDir.appendingPathComponent("Libsmb2.framework/Versions/A/Libsmb2").path)
            #endif
            paths.append(fwDir.appendingPathComponent("Libsmb2.framework/Libsmb2").path)
        }
        #if os(macOS)
        let cwd = FileManager.default.currentDirectoryPath
        paths.append("\(cwd)/apple/.build/Frameworks/Libsmb2.xcframework/macos-arm64/Libsmb2.framework/Versions/A/Libsmb2")
        paths.append("\(cwd)/.build/Frameworks/Libsmb2.xcframework/macos-arm64/Libsmb2.framework/Versions/A/Libsmb2")
        if let execURL = Bundle.main.executableURL {
            var cur = execURL.deletingLastPathComponent()
            for _ in 0..<6 {
                paths.append(cur.appendingPathComponent(".build/Frameworks/Libsmb2.xcframework/macos-arm64/Libsmb2.framework/Versions/A/Libsmb2").path)
                paths.append(cur.appendingPathComponent("apple/.build/Frameworks/Libsmb2.xcframework/macos-arm64/Libsmb2.framework/Versions/A/Libsmb2").path)
                paths.append(cur.appendingPathComponent("Frameworks/Libsmb2.xcframework/macos-arm64/Libsmb2.framework/Versions/A/Libsmb2").path)
                cur = cur.deletingLastPathComponent()
            }
        }
        #endif
        paths.append("@rpath/Libsmb2.framework/Libsmb2")
        return paths
    }
}

/// 真实 LGPL-2.1 动态 `Libsmb2.framework` 客户端驱动：
/// 通过 `dlopen` 加载经 `verify_lgpl_xcframework.sh` 验证的动态共享库，仅只读访问 SMB2/SMB3 共享。
public actor DynamicLibSMB2Client: LibSMB2ClientProtocol {
    public nonisolated let isDynamicLibraryAvailable: Bool
    public nonisolated let loadedDylibPath: String?

    private let symbols: LibSMB2DynamicSymbols?
    private var context: OpaquePointer?
    private var openHandles: [SMBRemoteFileHandleID: OpaquePointer] = [:]
    private var nextHandleID: UInt64 = 1

    public init(candidatePaths: [String]? = nil) {
        let resolved = candidatePaths ?? LibSMB2DynamicSymbols.defaultCandidatePaths()
        let sym = LibSMB2DynamicSymbols(candidatePaths: resolved)
        self.symbols = sym
        self.isDynamicLibraryAvailable = (sym != nil)
        self.loadedDylibPath = sym?.dylibPath
    }

    /// 离线自检：验证真实 `libsmb2` 动态库能否成功创建并销毁 `smb2_context`。
    public func probeContextLifecycle() throws -> Bool {
        guard let sym = symbols else {
            throw VFSError.unsupported("LGPL-2.1 dynamic Libsmb2.framework not found")
        }
        guard let ctx = sym.initContext() else {
            throw VFSError.connectionFailed("smb2_init_context() returned NULL")
        }
        sym.destroyContext(ctx)
        return true
    }

    public func connect(endpoint: SMBEndpoint, credentials: SMBCredentials?) async throws {
        guard let sym = symbols else {
            throw VFSError.unsupported("LGPL-2.1 dynamic Libsmb2.framework not found; run apple/Scripts/build_libsmb2_xcframework.sh")
        }
        if context != nil {
            await disconnect()
        }
        guard let ctx = sym.initContext() else {
            throw VFSError.connectionFailed("smb2_init_context() returned NULL")
        }

        if let creds = credentials {
            if !creds.username.isEmpty {
                creds.username.withCString { sym.setUser(ctx, $0) }
            }
            if !creds.password.isEmpty {
                creds.password.withCString { sym.setPassword(ctx, $0) }
            }
            if let domain = creds.domain, !domain.isEmpty {
                domain.withCString { sym.setDomain(ctx, $0) }
            }
        }

        let serverSpec = endpoint.port == 445 ? endpoint.host : "\(endpoint.host):\(endpoint.port)"
        let rc = serverSpec.withCString { srv in
            endpoint.share.withCString { share in
                if let user = credentials?.username, !user.isEmpty {
                    return user.withCString { u in sym.connectShare(ctx, srv, share, u) }
                }
                return sym.connectShare(ctx, srv, share, nil)
            }
        }

        guard rc == 0 else {
            let errText = errorText(ctx, sym: sym)
            sym.destroyContext(ctx)
            throw VFSError.connectionFailed("smb2_connect_share failed (\(rc)): \(errText)")
        }
        self.context = ctx
    }

    public func listDirectory(smbPath: String) async throws -> [VFSEntry] {
        guard let sym = symbols, let ctx = context else {
            throw VFSError.connectionFailed("SMB2 context not connected")
        }

        let normalized = smbPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let dir = normalized.withCString({ sym.opendir(ctx, $0) }) else {
            throw VFSError.notFound("smb2_opendir(\(normalized)): \(errorText(ctx, sym: sym))")
        }
        defer { sym.closedir(ctx, dir) }

        var entries: [VFSEntry] = []
        while let rawDentPtr = sym.readdir(ctx, dir) {
            let dent = rawDentPtr.load(as: SMB2DirentRaw.self)
            guard let namePtr = dent.name else { continue }
            let name = String(cString: namePtr)
            if name == "." || name == ".." { continue }

            let isDir = (dent.st.smb2_type == SMB2TypeDirectory)
            let relPath = normalized.isEmpty ? name : "\(normalized)/\(name)"
            let modified = dent.st.smb2_mtime > 0
                ? Date(timeIntervalSince1970: TimeInterval(dent.st.smb2_mtime))
                : nil

            entries.append(
                VFSEntry(
                    name: name,
                    relativePath: relPath,
                    isDirectory: isDir,
                    size: dent.st.smb2_size,
                    modifiedAt: modified,
                    contentType: isDir ? "inode/directory" : VFSMimeType.forFilename(name)
                )
            )
        }

        return entries.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory && !rhs.isDirectory
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    public func stat(smbPath: String) async throws -> VFSEntry {
        guard let sym = symbols, let ctx = context else {
            throw VFSError.connectionFailed("SMB2 context not connected")
        }
        let normalized = smbPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var st = SMB2Stat64Raw()
        let rc: Int32 = normalized.withCString { cPath in
            withUnsafeMutableBytes(of: &st) { rawBuf in
                sym.stat(ctx, cPath, rawBuf.baseAddress)
            }
        }
        guard rc == 0 else {
            throw VFSError.notFound("smb2_stat(\(normalized)): \(errorText(ctx, sym: sym))")
        }
        let isDir = (st.smb2_type == SMB2TypeDirectory)
        let name = URL(fileURLWithPath: normalized).lastPathComponent
        let modified = st.smb2_mtime > 0 ? Date(timeIntervalSince1970: TimeInterval(st.smb2_mtime)) : nil
        return VFSEntry(
            name: name,
            relativePath: normalized,
            isDirectory: isDir,
            size: st.smb2_size,
            modifiedAt: modified,
            contentType: isDir ? "inode/directory" : VFSMimeType.forFilename(name)
        )
    }

    public func openReadOnly(smbPath: String) async throws -> (handle: SMBRemoteFileHandleID, size: UInt64) {
        guard let sym = symbols, let ctx = context else {
            throw VFSError.connectionFailed("SMB2 context not connected")
        }
        let normalized = smbPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let entry = try await stat(smbPath: normalized)
        guard !entry.isDirectory else {
            throw VFSError.invalidPath("Cannot open SMB directory as file: \(normalized)")
        }

        guard let fh = normalized.withCString({ sym.open(ctx, $0, O_RDONLY) }) else {
            throw VFSError.permissionDenied("smb2_open(\(normalized)): \(errorText(ctx, sym: sym))")
        }

        let id = SMBRemoteFileHandleID(nextHandleID)
        nextHandleID &+= 1
        openHandles[id] = fh
        return (id, entry.size)
    }

    public func pread(handle: SMBRemoteFileHandleID, offset: UInt64, length: Int) async throws -> Data {
        guard let sym = symbols, let ctx = context else {
            throw VFSError.connectionFailed("SMB2 context not connected")
        }
        guard let fh = openHandles[handle] else {
            throw VFSError.closed
        }
        if Task.isCancelled {
            throw VFSError.cancelled
        }
        guard length > 0 else { return Data() }

        let count = UInt32(min(length, 4 * 1024 * 1024))
        var buffer = Data(count: Int(count))
        let bytesRead: Int32 = buffer.withUnsafeMutableBytes { rawBuf in
            guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return -1 }
            return sym.pread(ctx, fh, ptr, count, offset)
        }
        if bytesRead < 0 {
            throw VFSError.connectionFailed("smb2_pread failed (\(bytesRead)): \(errorText(ctx, sym: sym))")
        }
        if Task.isCancelled {
            throw VFSError.cancelled
        }
        buffer.count = Int(bytesRead)
        return buffer
    }

    public func cancelInFlight(handle: SMBRemoteFileHandleID) async {
        // DynamicLibSMB2Client serializes synchronous smb2_pread calls on its actor;
        // do not persist a per-handle cancellation flag that would poison the next pread.
        // Stale in-flight reads are discarded via SMBFileHandle.cancelEpoch and Task.isCancelled.
        _ = handle
    }

    public func close(handle: SMBRemoteFileHandleID) async {
        if let sym = symbols, let ctx = context, let fh = openHandles.removeValue(forKey: handle) {
            _ = sym.close(ctx, fh)
        }
    }

    public func disconnect() async {
        guard let sym = symbols, let ctx = context else { return }
        for (_, fh) in openHandles {
            _ = sym.close(ctx, fh)
        }
        openHandles.removeAll()
        _ = sym.disconnectShare(ctx)
        sym.destroyContext(ctx)
        context = nil
    }

    private func errorText(_ ctx: OpaquePointer, sym: LibSMB2DynamicSymbols) -> String {
        guard let ptr = sym.getError(ctx) else { return "unknown libsmb2 error" }
        return String(cString: ptr)
    }
}
