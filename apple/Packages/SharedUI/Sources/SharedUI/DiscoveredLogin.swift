import CorePlayer
import SwiftUI
import VFSKit

extension AdvertisedShare {
    var transportLabel: String {
        if kind == .smb { return "SMB" }
        return NetworkSourceEditorSheet.protocolLabel(kind) + (secure ? " · HTTPS" : " · HTTP")
    }
}

struct DiscoveredLogin: View {
    let server: AdvertisedShare
    let save: (NetworkMediaSourceConfig, NetworkSourceSecret) -> Void
    @State private var username = ""
    @State private var password = ""
    @State private var shares: [String]?
    @State private var share = ""
    @State private var directory = ""
    @State private var folders: [VFSEntry]?
    @State private var error: String?
    @State private var job: Task<Void, Never>?

    private var secret: NetworkSourceSecret {
        server.kind == .plex ? NetworkSourceSecret(apiToken: password) : NetworkSourceSecret(password: password)
    }

    var body: some View {
        List {
            Section(server.transportLabel) {
                Text("\(server.host):\(server.port)").foregroundStyle(.secondary)
                if folders == nil && shares == nil {
                    if !server.secure && server.kind != .smb {
                        Text(uiText("HTTP 未加密，请仅在可信网络连接。")).foregroundStyle(.orange)
                    }
                    if server.kind != .plex {
                        TextField(uiText("用户名"), text: $username)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                    }
                    SecureField(server.kind == .plex ? "Plex Token" : uiText("密码"), text: $password)
                    Button(uiText("连接")) { connect() }
                } else {
                    Button(uiText("更换登录信息")) { reset() }
                }
            }
            if let folders {
                Section(([share, directory].filter { !$0.isEmpty }.joined(separator: "/")).isEmpty ? uiText("根目录") : [share, directory].filter { !$0.isEmpty }.joined(separator: "/")) {
                    Button(uiText("添加此文件夹"), systemImage: "plus.circle.fill") {
                        save(server.source(username: username, share: share, directory: directory), secret)
                    }
                    if !directory.isEmpty {
                        Button(uiText("上一级")) { browse(share, (directory as NSString).deletingLastPathComponent) }
                    } else if shares != nil {
                        Button(uiText("返回共享列表")) { self.folders = nil }
                    }
                    ForEach(folders, id: \.relativePath) { folder in
                        Button(folder.name, systemImage: "folder") { browse(share, folder.relativePath) }
                    }
                }
            } else if let shares {
                Section(uiText("选择共享文件夹")) {
                    ForEach(shares, id: \.self) { name in
                        Button(name, systemImage: "folder") { browse(name, "") }
                    }
                    if shares.isEmpty { Text(uiText("没有可见共享，请检查权限或手动添加。")) }
                }
            }
            if job != nil { ProgressView(uiText("连接中…")) }
            if let error { Text(error).foregroundStyle(.orange) }
        }
        .disabled(job != nil)
        .navigationTitle(server.name)
        .onDisappear { job?.cancel() }
    }

    private func reset() {
        shares = nil
        folders = nil
        share = ""
        directory = ""
        password = ""
        error = nil
    }

    private func connect() {
        guard server.kind == .smb else { browse("", ""); return }
        run {
            let names = try await DynamicLibSMB2Client.sharedFolders(host: server.host, port: server.port,
                credentials: SMBCredentials(username: username, password: password))
            try Task.checkCancellation()
            shares = names
        }
    }

    private func browse(_ volume: String, _ path: String) {
        run {
            let config = server.source(username: username, share: volume)
            let session = NetworkSourceSession(config: config, secret: secret)
            let entries: [VFSEntry]
            do { entries = try await session.listDirectory(at: path) }
            catch { await session.disconnect(); throw error }
            await session.disconnect()
            try Task.checkCancellation()
            if server.kind == .webdav || server.kind == .smb {
                share = volume
                directory = path
                folders = entries.filter { $0.isDirectory && $0.relativePath != path }
            } else {
                save(config, secret)
            }
        }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard job == nil else { return }
        error = nil
        job = Task { @MainActor in
            defer { job = nil }
            do { try await action() }
            catch where !Task.isCancelled {
                self.error = uiText("无法读取共享，请检查登录信息、目录权限和网络连接。") + (server.secure ? uiText("请确认设备信任服务器证书。") : "")
            } catch {}
        }
    }
}
