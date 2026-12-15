import CorePlayer
import NetworkClient
import SwiftUI
import VFSKit

public struct FileBrowserView: View {
    public let title: String
    public let entries: [VFSEntry]
    public let currentPath: String
    public let isLoading: Bool
    public let errorMessage: String?
    public let onOpenDirectory: (VFSEntry) -> Void
    public let onNavigateUp: () -> Void
    public let onPlayFile: (VFSEntry) -> Void
    public let onPickLocalFolder: (() -> Void)?

    public init(
        title: String = "文件直连",
        entries: [VFSEntry],
        currentPath: String,
        isLoading: Bool = false,
        errorMessage: String? = nil,
        onOpenDirectory: @escaping (VFSEntry) -> Void,
        onNavigateUp: @escaping () -> Void,
        onPlayFile: @escaping (VFSEntry) -> Void,
        onPickLocalFolder: (() -> Void)? = nil
    ) {
        self.title = title
        self.entries = entries
        self.currentPath = currentPath
        self.isLoading = isLoading
        self.errorMessage = errorMessage
        self.onOpenDirectory = onOpenDirectory
        self.onNavigateUp = onNavigateUp
        self.onPlayFile = onPlayFile
        self.onPickLocalFolder = onPickLocalFolder
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if !currentPath.isEmpty {
                    Button(action: onNavigateUp) {
                        Label("上一级", systemImage: "chevron.left")
                    }
                }
                Text(currentPath.isEmpty ? title : "/\(currentPath)")
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                if let onPickLocalFolder {
                    Button("选择目录", action: onPickLocalFolder)
                }
            }
            .padding(.horizontal)
            .padding(.top, 12)

            if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .padding(.horizontal)
            }

            if isLoading {
                ProgressView("加载目录中…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if entries.isEmpty {
                ContentUnavailableView(
                    "空目录",
                    systemImage: "folder",
                    description: Text("选择本地文件夹或配置媒体源后即可直连播放。")
                )
            } else {
                List(entries) { entry in
                    Button {
                        if entry.isDirectory {
                            onOpenDirectory(entry)
                        } else {
                            onPlayFile(entry)
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: entry.isDirectory ? "folder.fill" : (entry.isPlayableVideo ? "film" : "doc"))
                                .foregroundStyle(entry.isDirectory ? .blue : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.name)
                                    .lineLimit(1)
                                if !entry.isDirectory {
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(entry.size), countStyle: .file))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if entry.isPlayableVideo {
                                Image(systemName: "play.circle")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

public struct SettingsView: View {
    @Binding public var serverBaseURL: String
    @Binding public var preferNativeDolbyMode: Bool
    public let signedInUsername: String?
    public let isAuthBusy: Bool
    public let authErrorMessage: String?
    public let authStatusMessage: String?
    public let isRealtimeSyncConnected: Bool
    public let mpvAvailable: Bool
    public let pendingOfflineEventsCount: Int
    public let conflicts: [ProgressConflictRecord]
    public let onLogin: (String, String) -> Void
    public let onRegister: (String, String) -> Void
    public let onLogout: () -> Void
    public let onSyncNow: () -> Void
    public let onResolveConflictUseServer: (String) -> Void
    public let onResolveConflictForceLocal: (ProgressConflictRecord) -> Void
    public let onResetServerURL: () -> Void

    @State private var usernameInput: String = ""
    @State private var passwordInput: String = ""

    public init(
        serverBaseURL: Binding<String>,
        preferNativeDolbyMode: Binding<Bool>,
        signedInUsername: String? = nil,
        isAuthBusy: Bool = false,
        authErrorMessage: String? = nil,
        authStatusMessage: String? = nil,
        isRealtimeSyncConnected: Bool = false,
        mpvAvailable: Bool,
        pendingOfflineEventsCount: Int,
        conflicts: [ProgressConflictRecord] = [],
        onLogin: @escaping (String, String) -> Void = { _, _ in },
        onRegister: @escaping (String, String) -> Void = { _, _ in },
        onLogout: @escaping () -> Void = {},
        onSyncNow: @escaping () -> Void,
        onResolveConflictUseServer: @escaping (String) -> Void = { _ in },
        onResolveConflictForceLocal: @escaping (ProgressConflictRecord) -> Void = { _ in },
        onResetServerURL: @escaping () -> Void = {}
    ) {
        self._serverBaseURL = serverBaseURL
        self._preferNativeDolbyMode = preferNativeDolbyMode
        self.signedInUsername = signedInUsername
        self.isAuthBusy = isAuthBusy
        self.authErrorMessage = authErrorMessage
        self.authStatusMessage = authStatusMessage
        self.isRealtimeSyncConnected = isRealtimeSyncConnected
        self.mpvAvailable = mpvAvailable
        self.pendingOfflineEventsCount = pendingOfflineEventsCount
        self.conflicts = conflicts
        self.onLogin = onLogin
        self.onRegister = onRegister
        self.onLogout = onLogout
        self.onSyncNow = onSyncNow
        self.onResolveConflictUseServer = onResolveConflictUseServer
        self.onResolveConflictForceLocal = onResolveConflictForceLocal
        self.onResetServerURL = onResetServerURL
    }

    public var body: some View {
        Form {
            Section("账号与多端同步（未登录仍可本地直播放）") {
                if let username = signedInUsername {
                    HStack {
                        Label("已登录：\(username)", systemImage: "person.crop.circle.badge.checkmark")
                            .font(.headline)
                        Spacer()
                        Button("退出登录", role: .destructive, action: onLogout)
                            .disabled(isAuthBusy)
                    }

                    HStack {
                        Text("实时同步（WebSocket）")
                        Spacer()
                        Label(
                            isRealtimeSyncConnected ? "已连接" : "重连中 / 离线",
                            systemImage: isRealtimeSyncConnected ? "bolt.horizontal.circle.fill" : "wifi.slash"
                        )
                        .font(.caption)
                        .foregroundStyle(isRealtimeSyncConnected ? .green : .secondary)
                    }
                } else {
                    TextField("用户名", text: $usernameInput)
                        .adaptiveTextFieldStyle()
                    SecureField("密码（至少 8 位）", text: $passwordInput)
                        .adaptiveTextFieldStyle()

                    HStack(spacing: 12) {
                        Button("登录") {
                            onLogin(usernameInput.trimmingCharacters(in: .whitespacesAndNewlines), passwordInput)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isAuthBusy || usernameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || passwordInput.count < 8)

                        Button("注册新账号") {
                            onRegister(usernameInput.trimmingCharacters(in: .whitespacesAndNewlines), passwordInput)
                        }
                        .buttonStyle(.bordered)
                        .disabled(isAuthBusy || usernameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || passwordInput.count < 8)

                        if isAuthBusy {
                            ProgressView().controlSize(.small)
                        }
                    }

                    Text("首次使用默认连接本机服务（127.0.0.1:8787），刷新令牌安全保存在系统 Keychain。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let authErrorMessage {
                    Label(authErrorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                } else if let authStatusMessage {
                    Label(authStatusMessage, systemImage: "checkmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            Section("离线进度队列与冲突") {
                HStack {
                    Text("待同步进度事件")
                    Spacer()
                    Text("\(pendingOfflineEventsCount)")
                        .foregroundStyle(.secondary)
                    Button("立即同步", action: onSyncNow)
                        .disabled(signedInUsername == nil)
                }

                if !conflicts.isEmpty {
                    ForEach(conflicts, id: \.localEvent.eventId) { conflict in
                        VStack(alignment: .leading, spacing: 6) {
                            Text("进度冲突（文件 ID：\(conflict.localEvent.itemId)）")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.orange)
                            Text("本地：\(Int(conflict.localEvent.positionSec))s ｜ 云端：\(Int(conflict.serverProgress?.positionSec ?? 0))s（rev \(conflict.serverProgress?.revision ?? 0)）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            HStack(spacing: 10) {
                                Button("保留云端") {
                                    onResolveConflictUseServer(conflict.localEvent.eventId)
                                }
                                .buttonStyle(.bordered)
                                Button("以本地覆盖") {
                                    onResolveConflictForceLocal(conflict)
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }

            Section("服务端地址（高级）") {
                HStack {
                    TextField("API 基址", text: $serverBaseURL)
                        .adaptiveTextFieldStyle()
                        .disabled(signedInUsername != nil)
                    Button("恢复默认", action: onResetServerURL)
                        .disabled(signedInUsername != nil)
                }
                if signedInUsername != nil {
                    Text("已登录会话绑定当前服务端地址；如需切换服务，请先退出登录。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("播放内核") {
                HStack {
                    Text("LGPL 动态 libmpv")
                    Spacer()
                    Text(mpvAvailable ? "已加载（动态框架）" : "未检测到动态框架（自动使用 AVFoundation）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle("原生杜比模式（MP4/MOV 优先 AVPlayer）", isOn: $preferNativeDolbyMode)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("设置")
    }
}

private extension View {
    @ViewBuilder
    func adaptiveTextFieldStyle() -> some View {
        #if os(tvOS)
        self
        #else
        self.textFieldStyle(.roundedBorder)
        #endif
    }
}
