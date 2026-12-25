import CorePlayer
import NetworkClient
import SwiftUI
import VFSKit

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
    public let sources: [MediaSourceRowViewModel]
    public let networkSources: [NetworkMediaSourceConfig]
    public let networkScanSummaries: [String: String]
    public let scanningNetworkSourceIDs: Set<String>
    public let isBusy: Bool
    public let statusMessage: String?
    public let errorMessage: String?
    public let activeNetworkSource: NetworkMediaSourceConfig?
    public let remoteBreadcrumbs: [(title: String, path: String)]
    public let remoteEntries: [VFSEntry]
    public let isRemoteLoading: Bool
    public let remoteErrorMessage: String?
    public let hasSavedSecret: (String) -> Bool
    public let onAddLocalFolder: () -> Void
    public let onScanSource: (String) -> Void
    public let onRebindSource: (String) -> Void
    public let onDeleteSource: (String) -> Void
    public let onSaveNetworkSource: (NetworkMediaSourceConfig, NetworkSourceSecret?, Bool) -> Void
    public let onDeleteNetworkSource: (String) -> Void
    public let onConnectNetworkSource: (NetworkMediaSourceConfig) -> Void
    public let onScanNetworkSource: (String) -> Void
    public let onOpenRemoteDirectory: (VFSEntry) -> Void
    public let onPlayRemoteEntry: (VFSEntry) -> Void
    public let onNavigateRemoteUp: () -> Void
    public let onSelectRemoteBreadcrumb: (Int) -> Void
    public let onRefreshRemoteDirectory: () -> Void
    public let onCloseRemoteBrowser: () -> Void
    public let onLoadRemoteEntryMetadata: ((VFSEntry, [VFSEntry]) async -> VideoEntryDetailMetadata?)?
    public let onLoadSiblingPoster: ((VFSEntry) async -> Data?)?
    public let onLoadCardInfo: ((VFSEntry) async -> FolderPosterCardInfo)?
    public let onLoadEpisodeStill: ((VFSEntry, Int, Int, String?, String?) async -> Data?)?
    public let onSearchMetadataCandidates: ((String, String) async -> MetadataSearchReport)?
    public let onApplyMetadataCandidate: ((MetadataSearchCandidate, VFSEntry) async -> VideoEntryDetailMetadata?)?
    public let onInvalidateMetadata: ((VFSEntry) async -> Void)?
    public let isRemoteEntryWatched: ((VFSEntry) -> Bool)?
    public let onToggleRemoteWatched: ((VFSEntry, Bool) -> Void)?
    public let isRemoteEntryBookmarked: ((VFSEntry) -> Bool)?
    public let onToggleRemoteBookmarked: ((VFSEntry, Bool) -> Void)?
    public let isRemoteEntryFavorited: ((VFSEntry) -> Bool)?
    public let onToggleRemoteFavorited: ((VFSEntry, Bool) -> Void)?
    public let remoteOfflineStatus: ((VFSEntry) -> OfflineBadgeState?)?
    public let onToggleRemoteOfflineDownload: ((VFSEntry) -> Void)?

    @State private var isPresentingEditor = false
    @State private var editingNetworkSource: NetworkMediaSourceConfig?

    public init(
        sources: [MediaSourceRowViewModel],
        networkSources: [NetworkMediaSourceConfig] = [],
        networkScanSummaries: [String: String] = [:],
        scanningNetworkSourceIDs: Set<String> = [],
        isBusy: Bool = false,
        statusMessage: String? = nil,
        errorMessage: String? = nil,
        activeNetworkSource: NetworkMediaSourceConfig? = nil,
        remoteBreadcrumbs: [(title: String, path: String)] = [],
        remoteEntries: [VFSEntry] = [],
        isRemoteLoading: Bool = false,
        remoteErrorMessage: String? = nil,
        hasSavedSecret: @escaping (String) -> Bool = { _ in false },
        onOpenLocalFolder: @escaping (String) -> Void,
        onAddLocalFolder: @escaping () -> Void,
        onScanSource: @escaping (String) -> Void,
        onRebindSource: @escaping (String) -> Void,
        onDeleteSource: @escaping (String) -> Void,
        onSaveNetworkSource: @escaping (NetworkMediaSourceConfig, NetworkSourceSecret?, Bool) -> Void = { _, _, _ in },
        onDeleteNetworkSource: @escaping (String) -> Void = { _ in },
        onConnectNetworkSource: @escaping (NetworkMediaSourceConfig) -> Void = { _ in },
        onScanNetworkSource: @escaping (String) -> Void = { _ in },
        onOpenRemoteDirectory: @escaping (VFSEntry) -> Void = { _ in },
        onPlayRemoteEntry: @escaping (VFSEntry) -> Void = { _ in },
        onNavigateRemoteUp: @escaping () -> Void = {},
        onSelectRemoteBreadcrumb: @escaping (Int) -> Void = { _ in },
        onRefreshRemoteDirectory: @escaping () -> Void = {},
        onCloseRemoteBrowser: @escaping () -> Void = {},
        onLoadRemoteEntryMetadata: ((VFSEntry, [VFSEntry]) async -> VideoEntryDetailMetadata?)? = nil,
        onLoadSiblingPoster: ((VFSEntry) async -> Data?)? = nil,
        onLoadCardInfo: ((VFSEntry) async -> FolderPosterCardInfo)? = nil,
        onLoadEpisodeStill: ((VFSEntry, Int, Int, String?, String?) async -> Data?)? = nil,
        onSearchMetadataCandidates: ((String, String) async -> MetadataSearchReport)? = nil,
        onApplyMetadataCandidate: ((MetadataSearchCandidate, VFSEntry) async -> VideoEntryDetailMetadata?)? = nil,
        onInvalidateMetadata: ((VFSEntry) async -> Void)? = nil,
        isRemoteEntryWatched: ((VFSEntry) -> Bool)? = nil,
        onToggleRemoteWatched: ((VFSEntry, Bool) -> Void)? = nil,
        isRemoteEntryBookmarked: ((VFSEntry) -> Bool)? = nil,
        onToggleRemoteBookmarked: ((VFSEntry, Bool) -> Void)? = nil,
        isRemoteEntryFavorited: ((VFSEntry) -> Bool)? = nil,
        onToggleRemoteFavorited: ((VFSEntry, Bool) -> Void)? = nil,
        remoteOfflineStatus: ((VFSEntry) -> OfflineBadgeState?)? = nil,
        onToggleRemoteOfflineDownload: ((VFSEntry) -> Void)? = nil
    ) {
        self.sources = sources
        self.networkSources = networkSources
        self.networkScanSummaries = networkScanSummaries
        self.scanningNetworkSourceIDs = scanningNetworkSourceIDs
        self.isBusy = isBusy
        self.statusMessage = statusMessage
        self.errorMessage = errorMessage
        self.activeNetworkSource = activeNetworkSource
        self.remoteBreadcrumbs = remoteBreadcrumbs
        self.remoteEntries = remoteEntries
        self.isRemoteLoading = isRemoteLoading
        self.remoteErrorMessage = remoteErrorMessage
        self.hasSavedSecret = hasSavedSecret
        self.onOpenLocalFolder = onOpenLocalFolder
        self.onAddLocalFolder = onAddLocalFolder
        self.onScanSource = onScanSource
        self.onRebindSource = onRebindSource
        self.onDeleteSource = onDeleteSource
        self.onSaveNetworkSource = onSaveNetworkSource
        self.onDeleteNetworkSource = onDeleteNetworkSource
        self.onConnectNetworkSource = onConnectNetworkSource
        self.onScanNetworkSource = onScanNetworkSource
        self.onOpenRemoteDirectory = onOpenRemoteDirectory
        self.onPlayRemoteEntry = onPlayRemoteEntry
        self.onNavigateRemoteUp = onNavigateRemoteUp
        self.onSelectRemoteBreadcrumb = onSelectRemoteBreadcrumb
        self.onRefreshRemoteDirectory = onRefreshRemoteDirectory
        self.onCloseRemoteBrowser = onCloseRemoteBrowser
        self.onLoadRemoteEntryMetadata = onLoadRemoteEntryMetadata
        self.onLoadSiblingPoster = onLoadSiblingPoster
        self.onLoadCardInfo = onLoadCardInfo
        self.onLoadEpisodeStill = onLoadEpisodeStill
        self.onSearchMetadataCandidates = onSearchMetadataCandidates
        self.onApplyMetadataCandidate = onApplyMetadataCandidate
        self.onInvalidateMetadata = onInvalidateMetadata
        self.isRemoteEntryWatched = isRemoteEntryWatched
        self.onToggleRemoteWatched = onToggleRemoteWatched
        self.isRemoteEntryBookmarked = isRemoteEntryBookmarked
        self.onToggleRemoteBookmarked = onToggleRemoteBookmarked
        self.isRemoteEntryFavorited = isRemoteEntryFavorited
        self.onToggleRemoteFavorited = onToggleRemoteFavorited
        self.remoteOfflineStatus = remoteOfflineStatus
        self.onToggleRemoteOfflineDownload = onToggleRemoteOfflineDownload
    }

    private func connect(_ source: NetworkMediaSourceConfig) {
        if source.protocolKind == .webdav, !source.username.isEmpty, !hasSavedSecret(source.id) {
            editingNetworkSource = source
            isPresentingEditor = true
        } else {
            onConnectNetworkSource(source)
        }
    }

    public var body: some View {
        Group {
            if let activeNetworkSource {
                RemoteSourceBrowserView(
                    source: activeNetworkSource,
                    breadcrumbs: remoteBreadcrumbs,
                    entries: remoteEntries,
                    isLoading: isRemoteLoading,
                    errorMessage: remoteErrorMessage,
                    onOpenDirectory: onOpenRemoteDirectory,
                    onPlayEntry: onPlayRemoteEntry,
                    onNavigateUp: onNavigateRemoteUp,
                    onSelectBreadcrumb: onSelectRemoteBreadcrumb,
                    onRefresh: onRefreshRemoteDirectory,
                    onClose: onCloseRemoteBrowser,
                    onEditCredentials: {
                        editingNetworkSource = activeNetworkSource
                        isPresentingEditor = true
                    },
                    onLoadEntryMetadata: onLoadRemoteEntryMetadata,
                    onLoadSiblingPoster: onLoadSiblingPoster,
                    onLoadCardInfo: onLoadCardInfo,
                    onLoadEpisodeStill: onLoadEpisodeStill,
                    onSearchMetadataCandidates: onSearchMetadataCandidates,
                    onApplyMetadataCandidate: onApplyMetadataCandidate,
                    onInvalidateMetadata: onInvalidateMetadata,
                    isEntryWatched: isRemoteEntryWatched,
                    onToggleWatched: onToggleRemoteWatched,
                    isEntryBookmarked: isRemoteEntryBookmarked,
                    onToggleBookmarked: onToggleRemoteBookmarked,
                    isEntryFavorited: isRemoteEntryFavorited,
                    onToggleFavorited: onToggleRemoteFavorited,
                    offlineStatus: remoteOfflineStatus,
                    onToggleOfflineDownload: onToggleRemoteOfflineDownload
                )
            } else {
                sourceManagementList
            }
        }
        .sheet(isPresented: $isPresentingEditor) {
            NetworkSourceEditorSheet(
                editingSource: editingNetworkSource,
                hasExistingSecret: editingNetworkSource.map { hasSavedSecret($0.id) } ?? false,
                onSave: { config, secret, keepExisting in
                    onSaveNetworkSource(config, secret, keepExisting)
                    isPresentingEditor = false
                    editingNetworkSource = nil
                },
                onCancel: {
                    isPresentingEditor = false
                    editingNetworkSource = nil
                }
            )
        }
    }

    private struct Source: Identifiable {
        let id: String
        let name: String
        let network: NetworkMediaSourceConfig?
    }

    @AppStorage("files.listMode") private var listMode = false
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @StateObject private var discovery = ShareDiscovery()
    @State private var showAdd = false
    @State private var pendingFolder = false
    @State private var scanReport: String?
    @State private var removal: Source?
    private let onOpenLocalFolder: (String) -> Void

    private var locations: [Source] {
        sources.map { Source(id: $0.id, name: $0.name, network: nil) }
        + networkSources.map { Source(id: $0.id, name: $0.name, network: $0) }
    }

    private func open(_ source: Source) {
        if let network = source.network { connect(network) }
        else { onOpenLocalFolder(source.id) }
    }

    private func scan(_ source: Source) {
        if source.network != nil { onScanNetworkSource(source.id) }
        else { onScanSource(source.id) }
    }

    @ViewBuilder private func actions(_ source: Source) -> some View {
        if let summary = networkScanSummaries[source.id], summary.contains("\n") {
            Button(uiText("查看未读取的目录")) { scanReport = summary }
        }
        Button(uiText("重新扫描"), systemImage: "arrow.clockwise") { scan(source) }
            .disabled(scanningNetworkSourceIDs.contains(source.id))
        if let network = source.network {
            Button(uiText("编辑共享"), systemImage: "pencil") {
                editingNetworkSource = network
                isPresentingEditor = true
            }
        } else {
            Button(uiText("重新选择文件夹"), systemImage: "folder") { onRebindSource(source.id) }
        }
        Button(uiText("移除来源"), systemImage: "trash", role: .destructive) { removal = source }
    }

    private func tile(_ source: Source) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { open(source) } label: {
                HStack {
                    FileStyle.cover(source.network == nil ? "folder" : "star", compact: listMode)
                    if listMode {
                        VStack(alignment: .leading) {
                            Text(source.name).lineLimit(1)
                            Text(networkScanSummaries[source.id] ?? source.network?.displayAddress ?? uiText("本地文件夹"))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                    }
                }.contentShape(Rectangle())
            }
            #if os(tvOS)
            .buttonStyle(.card)
            #else
            .buttonStyle(.plain)
            #endif
            .accessibilityLabel(uiText("打开") + source.name)
            .contextMenu { actions(source) }
            HStack {
                if !listMode { Text(source.name).font(.subheadline).lineLimit(1) }
                Spacer(minLength: 0)
                Menu { actions(source) } label: {
                    Image(systemName: "ellipsis").frame(minWidth: 32, minHeight: 28)
                }.fixedSize().accessibilityLabel(uiText("管理") + source.name)
            }
            if scanningNetworkSourceIDs.contains(source.id) {
                Text(uiText("后台更新媒体库中")).font(.caption).foregroundStyle(Color.orbirayAccent)
            } else if let summary = networkScanSummaries[source.id], summary.contains("\n") {
                Button(uiText("部分目录未读取 · 查看")) { scanReport = summary }
                    .font(.caption).foregroundStyle(Color.orbirayAccent)
            }
        }
    }

    private var addSheet: some View {
        NavigationStack {
            List {
                Section(uiText("可用的共享")) {
                    ForEach(discovery.available) { server in
                        NavigationLink {
                            DiscoveredLogin(server: server) { config, secret in
                                onSaveNetworkSource(config, secret, false)
                                showAdd = false
                            }
                        } label: {
                            HStack {
                                Image(systemName: Self.iconName(for: server.kind))
                                    .foregroundStyle(server.kind == .smb ? Color.indigo : .purple)
                                Text(server.name)
                                Spacer()
                                Text(server.transportLabel).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if discovery.available.isEmpty {
                        Text(discovery.denied ? uiText("请在系统设置中允许访问本地网络") : uiText("正在查找局域网共享，也可以在下方手动添加"))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Button(uiText("重新查找"), systemImage: "arrow.clockwise") { discovery.start() }
                }
                Section(uiText("位置")) {
                    #if !os(tvOS)
                    Button {
                        pendingFolder = true
                        showAdd = false
                    } label: { Label(uiText("文件夹"), systemImage: "folder.fill") }
                    #endif
                    ForEach([VFSProtocolKind.smb, .webdav, .http, .emby, .jellyfin, .plex], id: \.self) { kind in
                        NavigationLink {
                            NetworkSourceEditorSheet(initialKind: kind, onSave: { source, secret, keep in
                                onSaveNetworkSource(source, secret, keep)
                                showAdd = false
                            }, onCancel: { showAdd = false })
                        } label: {
                            Label(kind == .http ? uiText("通过 URL 链接") : NetworkSourceEditorSheet.protocolLabel(kind),
                                  systemImage: Self.iconName(for: kind))
                        }
                    }
                }
                if !networkSources.isEmpty {
                    Section(uiText("已储存的共享")) {
                        ForEach(networkSources) { src in
                            NavigationLink {
                                NetworkSourceEditorSheet(editingSource: src, hasExistingSecret: hasSavedSecret(src.id),
                                    onSave: { source, secret, keep in
                                        onSaveNetworkSource(source, secret, keep)
                                        showAdd = false
                                    }, onCancel: { showAdd = false })
                            } label: { Label(src.name, systemImage: Self.iconName(for: src.protocolKind)) }
                        }
                    }
                }
            }
            .navigationTitle(uiText("新增文件来源"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(uiText("关闭", "Close"), systemImage: "xmark") { showAdd = false }.labelStyle(.iconOnly)
                }
            }
        }
        .onAppear { discovery.start() }
        .onDisappear { discovery.stop() }
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 550)
        #endif
    }

    private var sourceManagementList: some View {
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                #if os(tvOS)
                HStack {
                    Button(uiText("新增文件来源"), systemImage: "plus") { showAdd = true }
                    Button(uiText("重新扫描全部"), systemImage: "arrow.clockwise") { locations.forEach(scan) }.disabled(locations.isEmpty)
                    Button(listMode ? uiText("网格") : uiText("列表")) { listMode.toggle() }
                }.padding(.bottom, 22)
                #endif
                if let errorMessage { Text(errorMessage).foregroundStyle(.orange) }
                if locations.isEmpty {
                    ContentUnavailableView {
                        Label(uiText("还没有文件来源"), systemImage: "folder")
                    } description: {
                        Text(uiText("添加后会自动扫描影片并更新主屏幕。"))
                    } actions: {
                        #if !os(tvOS)
                        Button(uiText("新增文件来源")) { showAdd = true }.buttonStyle(.borderedProminent)
                        #endif
                    }.padding(.top, 60)
                } else {
                    let isExpanded: Bool = {
                        #if os(iOS)
                        return horizontalSizeClass == .regular
                        #else
                        return false
                        #endif
                    }()
                    LazyVGrid(columns: [listMode ? GridItem(.flexible()) : FileStyle.column(isExpanded: isExpanded)], spacing: isExpanded ? 24 : 20) {
                        ForEach(locations) { tile($0) }
                    }
                }
            }.padding({
                #if os(iOS)
                horizontalSizeClass == .regular ? 24 : 16
                #else
                16
                #endif
            }())
        }
        .background(Color.black.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .navigationTitle(uiText("文件"))
        .sheet(isPresented: Binding(get: { scanReport != nil }, set: { if !$0 { scanReport = nil } })) {
            VStack {
                ScrollView { Text(scanReport ?? "").frame(maxWidth: .infinity, alignment: .leading) }
                Button(uiText("关闭", "Close")) { scanReport = nil }
            }.padding()
            #if os(macOS)
            .frame(minWidth: 420, minHeight: 320)
            #endif
        }
        #if !os(tvOS)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { listMode.toggle() } label: {
                    Label(uiText("切换布局"), systemImage: listMode ? "list.bullet" : "square.grid.2x2")
                }
                Menu {
                    Button(uiText("重新扫描全部"), systemImage: "arrow.clockwise") { locations.forEach(scan) }
                        .disabled(locations.isEmpty)
                } label: { Label(uiText("更多"), systemImage: "ellipsis") }
                Button { showAdd = true } label: { Label(uiText("新增文件来源"), systemImage: "plus") }
                    .tint(Color.orbirayAccent).buttonStyle(.borderedProminent)
            }
        }
        #endif
        .sheet(isPresented: $showAdd, onDismiss: {
            if pendingFolder { pendingFolder = false; onAddLocalFolder() }
        }) { addSheet }
        .confirmationDialog(uiText("从本机媒体库移除来源？原文件将保留。"), isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }), titleVisibility: .visible, presenting: removal) { source in
                Button(uiText("移除来源"), role: .destructive) {
                    if source.network == nil { onDeleteSource(source.id) } else { onDeleteNetworkSource(source.id) }
                }
        }
    }

    private static func iconName(for kind: VFSProtocolKind) -> String {
        switch kind {
        case .smb: return "externaldrive.connected.to.line.below.fill"
        case .webdav: return "cloud.fill"
        case .http: return "globe"
        case .emby, .jellyfin: return "play.tv.fill"
        case .plex: return "film.stack.fill"
        case .local: return "folder.fill"
        }
    }
}

enum FileStyle {
    static var column: GridItem {
        column(isExpanded: false)
    }

    static func column(isExpanded: Bool) -> GridItem {
        #if os(tvOS)
        let minimum: CGFloat = 210
        let spacing: CGFloat = 20
        #elseif os(macOS)
        let minimum: CGFloat = 145
        let spacing: CGFloat = 16
        #else
        let minimum: CGFloat = isExpanded ? 138 : 102
        let spacing: CGFloat = isExpanded ? 18 : 15
        #endif
        return GridItem(.adaptive(minimum: minimum), spacing: spacing)
    }

    @MainActor static func cover(_ symbol: String, compact: Bool = false, image: Image? = nil) -> some View {
        Color(white: 0.135)
            .aspectRatio(compact ? 1 : 2/3, contentMode: .fit)
            .frame(width: compact ? 58 : nil)
            .overlay {
                if let image {
                    image.resizable().scaledToFill()
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: compact ? 25 : 40, weight: .medium)).foregroundStyle(Color.orbirayAccent)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.16)))
    }
}

struct DirectoryStyle: ViewModifier {
    let title: String
    let back: (() -> Void)?
    var root: (() -> Void)? = nil
    var refresh: (() -> Void)? = nil
    var pick: (() -> Void)? = nil
    @AppStorage("files.listMode") private var listMode = false

    @ViewBuilder private var actions: some View {
        Button { listMode.toggle() } label: {
            Label(uiText("切换布局"), systemImage: listMode ? "list.bullet" : "square.grid.2x2")
        }
        if let refresh { Button(uiText("刷新目录"), systemImage: "arrow.clockwise", action: refresh) }
        if let root { Button(uiText("返回文件"), systemImage: "folder", action: root) }
        if let pick { Button(uiText("选择目录"), systemImage: "plus", action: pick) }
    }

    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            #if os(tvOS)
            HStack {
                if let back { Button(uiText("返回"), action: back) }
                Text(title).lineLimit(1)
                Spacer()
                actions
            }.padding()
            #endif
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.black.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .tint(Color.orbirayAccent)
        #if !os(tvOS)
        .navigationTitle(title)
        .toolbar {
            if let back {
                ToolbarItem(placement: .navigation) {
                    Button(uiText("返回"), systemImage: "chevron.left", action: back)
                }
            }
            ToolbarItemGroup(placement: .primaryAction) { actions }
        }
        #endif
    }
}

extension View {
    func fileAction(_ action: @escaping () -> Void) -> some View {
        Button(action: action) { self.contentShape(Rectangle()) }
            #if os(tvOS)
            .buttonStyle(.card)
            #else
            .buttonStyle(.plain)
            #endif
    }
}

// Scoped to a single browser. Only commit on navigation, so layout changes while
// a directory is being removed cannot overwrite its last visible position.
final class DirectoryPositions {
    struct Key: Hashable {
        let path: String
        let list: Bool
    }
    struct Snapshot {
        let item: String
        let index: Int
        let width: CGFloat
        let offset: CGFloat?
    }
    private var saved: [Key: Snapshot] = [:]
    private var geometry: [Key: (width: CGFloat, offset: CGFloat)] = [:]

    func track(_ key: Key, width: CGFloat, offset: CGFloat) {
        geometry[key] = (width, max(0, offset))
    }

    func leave(_ key: Key, item: String, entries: [VFSEntry]) {
        guard let index = entries.firstIndex(where: { $0.id == item }) else { return }
        let view = geometry[key]
        saved[key] = Snapshot(item: item, index: index, width: view?.width ?? 0, offset: view?.offset)
    }

    func restore(_ key: Key, entries: [VFSEntry], width: CGFloat) -> Snapshot? {
        guard let snapshot = saved[key], !entries.isEmpty else { return nil }
        if snapshot.width == width, entries.indices.contains(snapshot.index), entries[snapshot.index].id == snapshot.item {
            return snapshot
        }
        let index = entries.firstIndex { $0.id == snapshot.item } ?? min(snapshot.index, entries.count - 1)
        return Snapshot(item: entries[index].id, index: index, width: width, offset: nil)
    }
}

struct DirectoryViewport: ViewModifier {
    let positions: DirectoryPositions
    let key: DirectoryPositions.Key
    let entries: [VFSEntry]

    func body(content: Content) -> some View {
        ScrollViewReader { reader in
            if #available(iOS 18, macOS 15, tvOS 18, *), !key.list {
                content.modifier(MeasuredDirectory(positions: positions, key: key, entries: entries, reader: reader))
            } else {
                content.onAppear {
                    if let saved = positions.restore(key, entries: entries, width: 0) {
                        reader.scrollTo(saved.item, anchor: .center)
                    }
                }
            }
        }.id(key)
    }
}

@available(iOS 18, macOS 15, tvOS 18, *)
private struct MeasuredDirectory: ViewModifier {
    let positions: DirectoryPositions
    let key: DirectoryPositions.Key
    let entries: [VFSEntry]
    let reader: ScrollViewProxy
    @State private var position = ScrollPosition(idType: String.self)
    @State private var restored = false

    func body(content: Content) -> some View {
        content.scrollPosition($position)
            .onScrollGeometryChange(for: CGRect.self) { geometry in
                CGRect(x: 0, y: geometry.contentOffset.y + geometry.contentInsets.top,
                       width: geometry.containerSize.width, height: geometry.contentSize.height)
            } action: { _, frame in
                guard frame.width > 0, frame.height > 0 else { return }
                if !restored {
                    restored = true
                    if let saved = positions.restore(key, entries: entries, width: frame.width) {
                        if let offset = saved.offset {
                            position.scrollTo(y: offset)
                        } else {
                            reader.scrollTo(saved.item, anchor: .center)
                        }
                        return
                    }
                }
                positions.track(key, width: frame.width, offset: frame.minY)
            }
    }
}

private struct ArtworkRefreshKey: EnvironmentKey {
    static let defaultValue = false
}

private struct DirectoryCacheVersionKey: EnvironmentKey {
    static let defaultValue = 0
}

public extension EnvironmentValues {
    var scanningArtwork: Bool {
        get { self[ArtworkRefreshKey.self] }
        set { self[ArtworkRefreshKey.self] = newValue }
    }

    var directoryCacheVersion: Int {
        get { self[DirectoryCacheVersionKey.self] }
        set { self[DirectoryCacheVersionKey.self] = newValue }
    }
}
