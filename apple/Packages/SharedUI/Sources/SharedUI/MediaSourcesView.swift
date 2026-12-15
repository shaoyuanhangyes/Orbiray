import NetworkClient
import SwiftUI

public struct MediaSourceRowViewModel: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let protocolName: String
    public let boundLocalPath: String?
    public let isBindingMissingOnDisk: Bool
    public let lastScanSummary: String?
    public let isScanning: Bool

    public init(
        id: String,
        name: String,
        protocolName: String,
        boundLocalPath: String? = nil,
        isBindingMissingOnDisk: Bool = false,
        lastScanSummary: String? = nil,
        isScanning: Bool = false
    ) {
        self.id = id
        self.name = name
        self.protocolName = protocolName
        self.boundLocalPath = boundLocalPath
        self.isBindingMissingOnDisk = isBindingMissingOnDisk
        self.lastScanSummary = lastScanSummary
        self.isScanning = isScanning
    }
}

public struct MediaSourcesView: View {
    public let isSignedIn: Bool
    public let sources: [MediaSourceRowViewModel]
    public let isBusy: Bool
    public let statusMessage: String?
    public let errorMessage: String?
    public let onAddLocalFolder: () -> Void
    public let onScanSource: (String) -> Void
    public let onRebindSource: (String) -> Void
    public let onDeleteSource: (String) -> Void
    public let onRefreshSources: () -> Void
    public let onGoToSettings: () -> Void

    public init(
        isSignedIn: Bool,
        sources: [MediaSourceRowViewModel],
        isBusy: Bool = false,
        statusMessage: String? = nil,
        errorMessage: String? = nil,
        onAddLocalFolder: @escaping () -> Void,
        onScanSource: @escaping (String) -> Void,
        onRebindSource: @escaping (String) -> Void,
        onDeleteSource: @escaping (String) -> Void,
        onRefreshSources: @escaping () -> Void,
        onGoToSettings: @escaping () -> Void
    ) {
        self.isSignedIn = isSignedIn
        self.sources = sources
        self.isBusy = isBusy
        self.statusMessage = statusMessage
        self.errorMessage = errorMessage
        self.onAddLocalFolder = onAddLocalFolder
        self.onScanSource = onScanSource
        self.onRebindSource = onRebindSource
        self.onDeleteSource = onDeleteSource
        self.onRefreshSources = onRefreshSources
        self.onGoToSettings = onGoToSettings
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("媒体源")
                    .font(.largeTitle.weight(.bold))
                if isBusy {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                if isSignedIn {
                    Button(action: onRefreshSources) {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                    Button(action: onAddLocalFolder) {
                        Label("添加本地文件夹…", systemImage: "folder.badge.plus")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if let statusMessage {
                Label(statusMessage, systemImage: "checkmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            if !isSignedIn {
                ContentUnavailableView {
                    Label("登录后管理媒体源", systemImage: "externaldrive.badge.person.crop")
                } description: {
                    Text("媒体源配置按账号同步，但本机目录绑定仅存于当前设备。未登录时仍可在「文件直连」或 ⌘O 直接播放本地视频。")
                } actions: {
                    Button("前往登录 / 注册", action: onGoToSettings)
                        .buttonStyle(.borderedProminent)
                }
            } else if sources.isEmpty {
                ContentUnavailableView {
                    Label("尚未添加媒体源", systemImage: "folder.badge.plus")
                } description: {
                    Text("选择一个本地影片文件夹登记为媒体源，Orbiray 会离线提取文件名、本地 .nfo 与本地海报相对路径并生成海报墙。")
                } actions: {
                    Button("添加本地文件夹…", action: onAddLocalFolder)
                        .buttonStyle(.borderedProminent)
                }
            } else {
                List(sources) { source in
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Image(systemName: source.protocolName == "local" ? "folder.fill" : "externaldrive.connected.to.line.below")
                                .foregroundStyle(.blue)
                            Text(source.name)
                                .font(.headline)
                            Text(source.protocolName.uppercased())
                                .font(.caption2.monospaced().weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.regularMaterial, in: Capsule())
                            Spacer()
                            if source.isScanning {
                                ProgressView().controlSize(.small)
                            }
                        }

                        if let path = source.boundLocalPath, !source.isBindingMissingOnDisk {
                            Label("本机目录：\(path)", systemImage: "checkmark.seal")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else if let path = source.boundLocalPath, source.isBindingMissingOnDisk {
                            Label("本机目录已失效（\(path)），请重新映射", systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        } else {
                            Label("此媒体源尚未在当前设备绑定本地目录", systemImage: "folder.badge.questionmark")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }

                        if let summary = source.lastScanSummary {
                            Text(summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        HStack(spacing: 10) {
                            Button {
                                onScanSource(source.id)
                            } label: {
                                Label(source.lastScanSummary == nil ? "扫描" : "再次扫描", systemImage: "magnifyingglass")
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(source.boundLocalPath == nil || source.isBindingMissingOnDisk || source.isScanning)

                            Button {
                                onRebindSource(source.id)
                            } label: {
                                Label("重新映射目录…", systemImage: "folder.badge.gearshape")
                            }
                            .buttonStyle(.bordered)

                            Spacer()

                            Button(role: .destructive) {
                                onDeleteSource(source.id)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
        }
        .padding(24)
    }
}
