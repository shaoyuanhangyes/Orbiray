import SwiftUI
import VFSKit

public struct NetworkSourceEditorSheet: View {
    public let editingSource: NetworkMediaSourceConfig?
    public let hasExistingSecret: Bool
    public let onSave: (NetworkMediaSourceConfig, NetworkSourceSecret?, Bool) -> Void
    public let onCancel: () -> Void

    @State private var name: String
    @State private var protocolKind: VFSProtocolKind
    @State private var host: String
    @State private var portText: String
    @State private var useHTTPS: Bool
    @State private var shareName: String
    @State private var rootPath: String
    @State private var username: String
    @State private var domain: String
    @State private var remoteUserId: String
    @State private var password: String = ""
    @State private var apiToken: String = ""
    @State private var customHeadersText: String = ""
    @State private var clearExistingSecret: Bool = false

    private static let supportedProtocols: [VFSProtocolKind] = [
        .smb, .webdav, .http, .emby, .jellyfin, .plex
    ]

    public init(
        editingSource: NetworkMediaSourceConfig? = nil,
        hasExistingSecret: Bool = false,
        onSave: @escaping (NetworkMediaSourceConfig, NetworkSourceSecret?, Bool) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.editingSource = editingSource
        self.hasExistingSecret = hasExistingSecret
        self.onSave = onSave
        self.onCancel = onCancel

        _name = State(initialValue: editingSource?.name ?? "")
        _protocolKind = State(initialValue: editingSource?.protocolKind ?? .smb)
        _host = State(initialValue: editingSource?.host ?? "")
        _portText = State(initialValue: editingSource?.port.map(String.init) ?? "")
        _useHTTPS = State(initialValue: editingSource?.useHTTPS ?? false)
        _shareName = State(initialValue: editingSource?.shareName ?? "")
        _rootPath = State(initialValue: editingSource?.rootPath ?? "")
        _username = State(initialValue: editingSource?.username ?? "")
        _domain = State(initialValue: editingSource?.domain ?? "")
        _remoteUserId = State(initialValue: editingSource?.remoteUserId ?? "")
    }

    private var defaultPortPlaceholder: String {
        NetworkMediaSourceConfig.defaultPort(for: protocolKind, useHTTPS: useHTTPS).map(String.init) ?? ""
    }

    private var canSubmit: Bool {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else { return false }
        if protocolKind == .smb {
            let hasShare = !shareName.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")).isEmpty
            let hasRoot = !rootPath.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")).isEmpty
            return hasShare || hasRoot
        }
        return true
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("协议与基本信息") {
                    Picker("协议类型", selection: $protocolKind) {
                        ForEach(Self.supportedProtocols, id: \.self) { kind in
                            Text(Self.protocolLabel(kind)).tag(kind)
                        }
                    }

                    TextField("名称（可选，默认使用主机名）", text: $name)
                    TextField(hostPlaceholder, text: $host)
                        .autocorrectionDisabled()
                    HStack {
                        TextField("端口（默认 \(defaultPortPlaceholder)）", text: $portText)
                        if protocolKind != .smb {
                            Toggle("HTTPS", isOn: $useHTTPS)
                        }
                    }

                    if protocolKind == .smb {
                        TextField("共享名（Share，例如 media）", text: $shareName)
                            .autocorrectionDisabled()
                        TextField("子目录路径（可选，例如 Movies/4K）", text: $rootPath)
                            .autocorrectionDisabled()
                        TextField("域 / 工作组（可选）", text: $domain)
                            .autocorrectionDisabled()
                    } else if protocolKind == .webdav || protocolKind == .http {
                        TextField(
                            protocolKind == .http
                                ? "目录或直连流路径（可选，如 /videos 或 /live/index.m3u8）"
                                : "WebDAV 根路径（可选，如 /dav/movies）",
                            text: $rootPath
                        )
                        .autocorrectionDisabled()
                    } else if protocolKind == .emby || protocolKind == .jellyfin {
                        TextField("User ID（可选，留空自动识别）", text: $remoteUserId)
                            .autocorrectionDisabled()
                    }
                }

                Section {
                    if protocolKind != .plex {
                        TextField("用户名（可选）", text: $username)
                            .autocorrectionDisabled()
                        SecureField(
                            hasExistingSecret ? "密码（已存 Keychain，留空保持不变）" : "密码（可选）",
                            text: $password
                        )
                    }

                    if protocolKind != .smb {
                        SecureField(
                            tokenPlaceholder,
                            text: $apiToken
                        )
                    }

                    if protocolKind != .smb {
                        TextField("自定义请求头（可选，每行 Key: Value）", text: $customHeadersText, axis: .vertical)
                            .lineLimit(2...4)
                            .autocorrectionDisabled()
                    }

                    if editingSource != nil && hasExistingSecret {
                        Toggle("保存时清除已存储的 Keychain 凭据", isOn: $clearExistingSecret)
                    }
                } header: {
                    Text("认证与凭据（仅存本机 Keychain）")
                } footer: {
                    Text("密码、API Token 与自定义请求头仅保存在当前设备 Keychain，绝不上传服务端或明文展示。")
                        .font(.caption)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(editingSource == nil ? "添加网络媒体源" : "编辑网络媒体源")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        commit()
                    }
                    .disabled(!canSubmit)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 480)
        #endif
    }

    private var hostPlaceholder: String {
        switch protocolKind {
        case .smb: return "NAS 主机名或 IP（例如 192.168.1.10）"
        case .webdav: return "主机名或完整 URL（例如 https://nas.local:5006）"
        case .http: return "主机名或完整 URL（例如 http://192.168.1.10:8080）"
        case .emby: return "Emby 地址（例如 http://192.168.1.10:8096）"
        case .jellyfin: return "Jellyfin 地址（例如 http://192.168.1.10:8096）"
        case .plex: return "Plex 地址（例如 http://192.168.1.10:32400）"
        case .local: return "主机"
        }
    }

    private var tokenPlaceholder: String {
        switch protocolKind {
        case .plex:
            return hasExistingSecret ? "X-Plex-Token（已存 Keychain，留空保持不变）" : "X-Plex-Token（必填）"
        case .emby, .jellyfin:
            return hasExistingSecret ? "API Key / Token（已存 Keychain，留空保持不变）" : "API Key / Token（或使用上方用户名密码）"
        default:
            return hasExistingSecret ? "Bearer Token（已存 Keychain，留空保持不变）" : "Bearer Token（可选）"
        }
    }

    private func commit() {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmedName.isEmpty ? trimmedHost : trimmedName
        let parsedPort = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines))

        let config = NetworkMediaSourceConfig(
            id: editingSource?.id ?? UUID().uuidString,
            name: resolvedName,
            protocolKind: protocolKind,
            host: trimmedHost,
            port: parsedPort,
            useHTTPS: useHTTPS || trimmedHost.lowercased().hasPrefix("https://"),
            shareName: shareName.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")),
            rootPath: rootPath.trimmingCharacters(in: .whitespacesAndNewlines),
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            domain: domain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : domain.trimmingCharacters(in: .whitespacesAndNewlines),
            remoteUserId: remoteUserId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : remoteUserId.trimmingCharacters(in: .whitespacesAndNewlines),
            isSyncedWithBackend: editingSource?.isSyncedWithBackend ?? false,
            createdAt: editingSource?.createdAt ?? Date()
        )

        let parsedHeaders = Self.parseHeaders(customHeadersText)
        let secret = NetworkSourceSecret(
            password: password.isEmpty ? nil : password,
            apiToken: apiToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : apiToken.trimmingCharacters(in: .whitespacesAndNewlines),
            customHeaders: parsedHeaders
        )
        let keepExisting = !clearExistingSecret && secret.isEmpty
        onSave(config, secret.isEmpty ? nil : secret, keepExisting)
    }

    public static func protocolLabel(_ kind: VFSProtocolKind) -> String {
        switch kind {
        case .smb: return "SMB (SMB2/3)"
        case .webdav: return "WebDAV"
        case .http: return "HTTP / HLS"
        case .emby: return "Emby"
        case .jellyfin: return "Jellyfin"
        case .plex: return "Plex"
        case .local: return "本地"
        }
    }

    private static func parseHeaders(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty && !value.isEmpty {
                result[key] = value
            }
        }
        return result
    }
}

public struct RemoteSourceBrowserView: View {
    public let source: NetworkMediaSourceConfig
    public let breadcrumbs: [(title: String, path: String)]
    public let entries: [VFSEntry]
    public let isLoading: Bool
    public let errorMessage: String?
    public let onOpenDirectory: (VFSEntry) -> Void
    public let onPlayEntry: (VFSEntry) -> Void
    public let onNavigateUp: () -> Void
    public let onSelectBreadcrumb: (Int) -> Void
    public let onRefresh: () -> Void
    public let onClose: () -> Void

    public init(
        source: NetworkMediaSourceConfig,
        breadcrumbs: [(title: String, path: String)],
        entries: [VFSEntry],
        isLoading: Bool,
        errorMessage: String?,
        onOpenDirectory: @escaping (VFSEntry) -> Void,
        onPlayEntry: @escaping (VFSEntry) -> Void,
        onNavigateUp: @escaping () -> Void,
        onSelectBreadcrumb: @escaping (Int) -> Void,
        onRefresh: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        self.source = source
        self.breadcrumbs = breadcrumbs
        self.entries = entries
        self.isLoading = isLoading
        self.errorMessage = errorMessage
        self.onOpenDirectory = onOpenDirectory
        self.onPlayEntry = onPlayEntry
        self.onNavigateUp = onNavigateUp
        self.onSelectBreadcrumb = onSelectBreadcrumb
        self.onRefresh = onRefresh
        self.onClose = onClose
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Button(action: onClose) {
                    Label("返回源列表", systemImage: "chevron.left")
                }
                .buttonStyle(.bordered)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(source.name)
                            .font(.title2.weight(.bold))
                        Text(source.protocolKind.rawValue.uppercased())
                            .font(.caption2.monospaced().weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.regularMaterial, in: Capsule())
                    }
                    Text(source.displayAddress)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                if breadcrumbs.count > 1 {
                    Button(action: onNavigateUp) {
                        Label("上一级", systemImage: "arrow.up")
                    }
                    .buttonStyle(.bordered)
                }

                Button(action: onRefresh) {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
            }

            if !breadcrumbs.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(breadcrumbs.enumerated()), id: \.offset) { idx, crumb in
                            if idx > 0 {
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            Button(crumb.title) {
                                onSelectBreadcrumb(idx)
                            }
                            .buttonStyle(.plain)
                            .font(.caption.weight(idx == breadcrumbs.count - 1 ? .semibold : .regular))
                            .foregroundStyle(idx == breadcrumbs.count - 1 ? .primary : .secondary)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }

            if let errorMessage {
                HStack(spacing: 10) {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("重试", action: onRefresh)
                        .buttonStyle(.bordered)
                }
                .padding(12)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            if isLoading {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在连接并读取远端目录…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if entries.isEmpty && errorMessage == nil {
                ContentUnavailableView(
                    "当前目录为空",
                    systemImage: "folder",
                    description: Text("未发现子目录或可播放媒体条目。")
                )
            } else {
                List(entries) { entry in
                    HStack(spacing: 12) {
                        Image(systemName: entry.isDirectory ? "folder.fill" : (entry.isPlayableVideo ? "play.rectangle.fill" : "doc"))
                            .foregroundStyle(entry.isDirectory ? .blue : (entry.isPlayableVideo ? .green : .secondary))
                            .frame(width: 22)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.name)
                                .font(.body)
                                .lineLimit(1)
                            if !entry.isDirectory {
                                HStack(spacing: 8) {
                                    if entry.size > 0 {
                                        Text(ByteCountFormatter.string(fromByteCount: Int64(min(entry.size, UInt64(Int64.max))), countStyle: .file))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(entry.contentType)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }

                        Spacer()

                        if entry.isDirectory {
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        } else if entry.isPlayableVideo {
                            Button {
                                onPlayEntry(entry)
                            } label: {
                                Label("播放", systemImage: "play.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if entry.isDirectory {
                            onOpenDirectory(entry)
                        } else if entry.isPlayableVideo {
                            onPlayEntry(entry)
                        }
                    }
                }
            }
        }
        .padding(24)
    }
}
