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
    public let onLoadEntryMetadata: ((VFSEntry, [VFSEntry]) async -> VideoEntryDetailMetadata?)?
    public let onLoadSiblingPoster: ((VFSEntry) async -> Data?)?
    public let onLoadCardInfo: ((VFSEntry) async -> FolderPosterCardInfo)?
    public let onLoadEpisodeStill: ((VFSEntry, Int, Int, String?) async -> Data?)?
    public let onSearchMetadataCandidates: ((String, String) async -> MetadataSearchReport)?
    public let onApplyMetadataCandidate: ((MetadataSearchCandidate, VFSEntry) async -> VideoEntryDetailMetadata?)?
    public let onInvalidateMetadata: ((VFSEntry) async -> Void)?

    @State private var selectedEntry: VFSEntry?
    @State private var isAutoEnteredDetail: Bool = false
    @AppStorage("files.listMode") private var listMode = false
    @Environment(\.scanningArtwork) private var scanningArtwork
    @State private var entryCardInfos: [String: FolderPosterCardInfo] = [:]
    @State private var editingMetadataEntry: VFSEntry?

    public init(
        title: String = uiText("文件直连"),
        entries: [VFSEntry],
        currentPath: String,
        isLoading: Bool = false,
        errorMessage: String? = nil,
        onOpenDirectory: @escaping (VFSEntry) -> Void,
        onNavigateUp: @escaping () -> Void,
        onPlayFile: @escaping (VFSEntry) -> Void,
        onPickLocalFolder: (() -> Void)? = nil,
        onLoadEntryMetadata: ((VFSEntry, [VFSEntry]) async -> VideoEntryDetailMetadata?)? = nil,
        onLoadSiblingPoster: ((VFSEntry) async -> Data?)? = nil,
        onLoadCardInfo: ((VFSEntry) async -> FolderPosterCardInfo)? = nil,
        onLoadEpisodeStill: ((VFSEntry, Int, Int, String?) async -> Data?)? = nil,
        onSearchMetadataCandidates: ((String, String) async -> MetadataSearchReport)? = nil,
        onApplyMetadataCandidate: ((MetadataSearchCandidate, VFSEntry) async -> VideoEntryDetailMetadata?)? = nil,
        onInvalidateMetadata: ((VFSEntry) async -> Void)? = nil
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
        self.onLoadEntryMetadata = onLoadEntryMetadata
        self.onLoadSiblingPoster = onLoadSiblingPoster
        self.onLoadCardInfo = onLoadCardInfo
        self.onLoadEpisodeStill = onLoadEpisodeStill
        self.onSearchMetadataCandidates = onSearchMetadataCandidates
        self.onApplyMetadataCandidate = onApplyMetadataCandidate
        self.onInvalidateMetadata = onInvalidateMetadata
    }

    public var body: some View {
        DetailSlide(visible: selectedEntry != nil) {
            directoryListView
        } detail: {
            if let entry = selectedEntry {
                let folderName = currentPath.split(separator: "/").last.map(String.init) ?? title
                VideoEntryDetailView(
                    entry: entry,
                    siblingEntries: entries,
                    sourceLabel: uiText("本机"),
                    folderTitle: folderName,
                    onBack: {
                        let shouldPopDir = isAutoEnteredDetail
                        selectedEntry = nil
                        isAutoEnteredDetail = false
                        if shouldPopDir && !currentPath.isEmpty {
                            onNavigateUp()
                        }
                    },
                    onPlay: { chosen in
                        onPlayFile(chosen)
                    },
                    onLoadMetadata: onLoadEntryMetadata,
                    onLoadSiblingPoster: onLoadSiblingPoster,
                    onLoadEpisodeStill: onLoadEpisodeStill,
                    onSearchMetadataCandidates: onSearchMetadataCandidates,
                    onApplyMetadataCandidate: onApplyMetadataCandidate,
                    onInvalidateMetadata: onInvalidateMetadata
                )
            }
        }
        .sheet(item: $editingMetadataEntry) { targetEntry in
            MetadataMatchEditorSheet(
                entry: targetEntry,
                onSearch: { keyword, filter in
                    await onSearchMetadataCandidates?(keyword, filter) ?? MetadataSearchReport(items: [], message: uiText("搜索不可用"))
                },
                onSelectCandidate: { candidate in
                    let updated = await onApplyMetadataCandidate?(candidate, targetEntry)
                    if let updated {
                        entryCardInfos[targetEntry.relativePath] = FolderPosterCardInfo(
                            posterData: updated.posterData ?? updated.backdropData,
                            year: updated.year,
                            displayTitle: updated.displayTitle, originalTitle: updated.originalTitle
                        )
                    }
                    guard updated != nil else { return false }
                    editingMetadataEntry = nil
                    return true
                },
                onCancel: {
                    editingMetadataEntry = nil
                }
            )
        }
        .onChange(of: currentPath) { _, _ in
            selectedEntry = nil
            isAutoEnteredDetail = false
        }
        .onChange(of: entries) { _, newEntries in
            autoEnterDetailIfSingleItemFolder(newEntries)
        }
        // The directory listing can arrive before poster indexing finishes.
        .onChange(of: isLoading) { _, loading in
            if !loading { autoEnterDetailIfSingleItemFolder(entries) }
        }
        .onAppear {
            autoEnterDetailIfSingleItemFolder(entries)
        }
    }

    private func autoEnterDetailIfSingleItemFolder(_ list: [VFSEntry]) {
        guard !isLoading, selectedEntry == nil, !currentPath.isEmpty else { return }
        if let primaryVideo = FolderPosterGridHelper.autoDetailPrimaryVideo(in: list) {
            isAutoEnteredDetail = true
            selectedEntry = primaryVideo
        }
    }

    @State private var positions = DirectoryPositions()
    private var viewportKey: DirectoryPositions.Key {
        .init(path: currentPath, list: listMode)
    }

    private func openFolder(_ entry: VFSEntry) {
        positions.leave(viewportKey, item: entry.id, entries: listMode ? entries : displayEntries)
        onOpenDirectory(entry)
    }

    private var displayEntries: [VFSEntry] {
        entries.filter { $0.isDirectory || $0.isPlayableVideo }
    }

    private var directoryListView: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
            }

            if isLoading {
                ProgressView(uiText("加载目录中…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if displayEntries.isEmpty {
                ContentUnavailableView(
                    uiText("空目录"),
                    systemImage: "folder",
                    description: Text(uiText("选择本地文件夹或配置媒体源后即可浏览海报与播放。"))
                )
            } else if !listMode {
                ScrollView {
                    LazyVGrid(
                        columns: [FileStyle.column],
                        alignment: .leading,
                        spacing: 20
                    ) {
                        ForEach(displayEntries) { entry in
                            FolderPosterCard(
                                entry: entry,
                                cardInfo: entryCardInfos[entry.relativePath]
                            )
                            .fileAction {
                                if entry.isDirectory {
                                    openFolder(entry)
                                } else if entry.isPlayableVideo {
                                    isAutoEnteredDetail = false
                                    selectedEntry = entry
                                }
                            }
                            .contextMenu {
                                let isCollection = entryCardInfos[entry.relativePath]?.isCollectionFolder == true
                                if !isCollection, onSearchMetadataCandidates != nil && onApplyMetadataCandidate != nil {
                                    Button {
                                        editingMetadataEntry = entry
                                    } label: {
                                        Label(uiText("修改元数据 / 重新匹配…"), systemImage: "magnifyingglass")
                                    }
                                }
                                if !isCollection, let onInvalidateMetadata {
                                    Button {
                                        Task {
                                            await onInvalidateMetadata(entry)
                                            entryCardInfos.removeValue(forKey: entry.relativePath)
                                            if let infoLoader = onLoadCardInfo {
                                                entryCardInfos[entry.relativePath] = await infoLoader(entry)
                                            } else if let loader = onLoadSiblingPoster,
                                                      let data = await loader(entry) {
                                                entryCardInfos[entry.relativePath] = FolderPosterCardInfo(posterData: data)
                                            }
                                        }
                                    } label: {
                                        Label(uiText("清除缓存并重新刮削"), systemImage: "arrow.clockwise")
                                    }
                                }
                            }
                            .task(id: entry.relativePath + (scanningArtwork ? "#scan" : "#ready")) {
                                guard entryCardInfos[entry.relativePath]?.posterData == nil else { return }
                                if let infoLoader = onLoadCardInfo {
                                    entryCardInfos[entry.relativePath] = await infoLoader(entry)
                                } else if let loader = onLoadSiblingPoster,
                                          let data = await loader(entry) {
                                    entryCardInfos[entry.relativePath] = FolderPosterCardInfo(posterData: data)
                                }
                            }
                        }
                    }
                    .scrollTargetLayout()
                    .padding(16)
                }
                .modifier(DirectoryViewport(positions: positions, key: viewportKey, entries: displayEntries))
            } else {
                List(entries) { entry in
                    Button {
                        if entry.isDirectory {
                            openFolder(entry)
                        } else if entry.isPlayableVideo {
                            isAutoEnteredDetail = false
                            selectedEntry = entry
                        }
                    } label: {
                        HStack(spacing: 12) {
                            FileStyle.cover(entry.isDirectory ? "folder" : (entry.isPlayableVideo ? "film" : "doc"), compact: true)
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
                            if entry.isDirectory || entry.isPlayableVideo {
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Color.black)
                }
                .listStyle(.plain)
                #if !os(tvOS)
                .scrollContentBackground(.hidden)
                #endif
                .modifier(DirectoryViewport(positions: positions, key: viewportKey, entries: entries))
            }
        }
        .modifier(DirectoryStyle(title: currentPath.split(separator: "/").last.map(String.init) ?? title,
                                 back: currentPath.isEmpty ? nil : onNavigateUp, pick: onPickLocalFolder))
    }
}

public struct SettingsView: View {
    @State private var showLanguages = false
    @AppStorage(AppLanguage.key) private var language = "zh-Hans"
    @Binding public var preferNativeDolbyMode: Bool
    public let mpvAvailable: Bool
    public let hasSavedTMDBAPIKey: Bool
    public let metadataCacheSummary: String
    public let onSaveTMDBAPIKey: (String) -> Void
    public let onClearTMDBAPIKey: () -> Void
    public let onClearMetadataCache: () -> Void

    @State private var tmdbAPIKeyInput: String = ""

    public init(
        preferNativeDolbyMode: Binding<Bool>,
        mpvAvailable: Bool,
        hasSavedTMDBAPIKey: Bool = false,
        metadataCacheSummary: String = uiText("尚未缓存影片元数据"),
        onSaveTMDBAPIKey: @escaping (String) -> Void = { _ in },
        onClearTMDBAPIKey: @escaping () -> Void = {},
        onClearMetadataCache: @escaping () -> Void = {}
    ) {
        self._preferNativeDolbyMode = preferNativeDolbyMode
        self.mpvAvailable = mpvAvailable
        self.hasSavedTMDBAPIKey = hasSavedTMDBAPIKey
        self.metadataCacheSummary = metadataCacheSummary
        self.onSaveTMDBAPIKey = onSaveTMDBAPIKey
        self.onClearTMDBAPIKey = onClearTMDBAPIKey
        self.onClearMetadataCache = onClearMetadataCache
    }

    public var body: some View {
        Form {
            Section {
                Button { showLanguages = true } label: {
                    HStack {
                        Text(uiText("语言", "Language"))
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }.contentShape(Rectangle())
                }
                .sheet(isPresented: $showLanguages) { MediaLanguageSettings() }
                Picker(uiText("界面语言", "Interface language"), selection: $language) {
                    Text("简体中文").tag("zh-Hans")
                    Text("English").tag("en")
                }
                #if !os(tvOS)
                .pickerStyle(.segmented)
                #endif
            }
            Section(uiText("TMDB 元数据刮削与本地缓存（保存在用户数据目录）")) {
                SecureField(
                    hasSavedTMDBAPIKey ? uiText("已保存在 Keychain（输入新 Key 可覆盖）") : uiText("输入 TMDB API Key 或 Read Access Token"),
                    text: $tmdbAPIKeyInput
                )
                .adaptiveTextFieldStyle()

                HStack(spacing: 12) {
                    Button(uiText("保存 TMDB Key")) {
                        let key = tmdbAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !key.isEmpty {
                            onSaveTMDBAPIKey(key)
                            tmdbAPIKeyInput = ""
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(tmdbAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if hasSavedTMDBAPIKey {
                        Button(uiText("清除 Key"), role: .destructive, action: onClearTMDBAPIKey)
                            .buttonStyle(.bordered)
                    }
                }

                HStack {
                    Text(metadataCacheSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(uiText("清空缓存"), action: onClearMetadataCache)
                        .buttonStyle(.bordered)
                }

                Text(uiText("刮削的海报、背景图、评分与演员表均持久化保存在本机用户数据目录，二次打开零网络秒加载。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(uiText("播放内核")) {
                HStack {
                    Text(uiText("LGPL 动态 libmpv"))
                    Spacer()
                    Text(mpvAvailable ? uiText("已加载（动态框架）") : uiText("未检测到动态框架（自动使用 AVFoundation）"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle(uiText("原生杜比模式（MP4/MOV 优先 AVPlayer）"), isOn: $preferNativeDolbyMode)
            }
        }
        .formStyle(.grouped)
        .navigationTitle(uiText("设置"))
    }
}

extension View {
    @ViewBuilder
    func adaptiveTextFieldStyle() -> some View {
        #if os(tvOS)
        self
        #else
        self.textFieldStyle(.roundedBorder)
        #endif
    }
}

private extension MediaLanguage {
    var label: String {
        switch self {
        case .audio: uiText("音频", "Audio")
        case .subtitles: uiText("字幕", "Subtitles")
        case .metadata: uiText("元数据", "Metadata")
        case .artwork: uiText("封面", "Artwork")
        }
    }
}

private struct MediaLanguageSettings: View {
    @Environment(\.dismiss) private var dismiss
    @State private var editing: MediaLanguage?
    @State private var draft = "auto"
    @Environment(\.locale) private var locale

    private func name(_ code: String, native: Bool = false) -> String {
        switch code {
        case "auto": return uiText("自动", "Auto")
        case "original": return uiText("原产地语言", "Original language")
        case "off": return uiText("关闭", "Off")
        default:
            let display = native ? Locale(identifier: code) : locale
            return display.localizedString(forIdentifier: code) ?? code
        }
    }

    private func icon(_ symbol: String, _ label: String, orange: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.title2).frame(width: 44, height: 44)
                .background(orange ? Color.orange : Color.white.opacity(0.14), in: Circle())
        }.accessibilityLabel(label)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                icon("chevron.left", uiText("返回", "Back")) { dismiss() }
                Spacer()
            }.overlay(Text(uiText("语言", "Language")).bold()).padding(.vertical)
            Divider()
            ForEach(MediaLanguage.allCases) { category in
                Button {
                    draft = category.selection
                    editing = category
                } label: {
                    HStack {
                        Text(category.label)
                        Spacer()
                        Text(name(category.selection)).foregroundStyle(.orange)
                    }.frame(minHeight: 50).contentShape(Rectangle())
                }
                Divider()
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .sheet(item: $editing) { category in
            VStack(spacing: 0) {
                HStack {
                    icon("xmark", uiText("取消", "Cancel")) { editing = nil }
                    Spacer()
                    icon("checkmark", uiText("完成", "Done"), orange: true) {
                        UserDefaults.standard.set(draft, forKey: category.key)
                        editing = nil
                    }
                }.overlay(Text(category.label).bold()).padding()
                Divider()
                ScrollView {
                    LazyVStack(spacing: 0) {
                        choices(category == .subtitles ? ["auto","off"] : category == .audio ? ["auto"] : ["auto","original"])
                        choices(["zh-CN","en-CN","el-CN"])
                        choices("da uk nb ru hr ca hu id tr ja ko en-US en-GB fr de es it pt pt-BR zh-TW zh-HK nl sv fi pl cs ar he hi th vi ro bg sk sl ms fa ta te bn et lv lt sr is fil ur".components(separatedBy: " "))
                    }
                }
            }
            .modifier(LanguagePanel())
        }
        .modifier(LanguagePanel())
    }

    @ViewBuilder private func choices(_ codes: [String]) -> some View {
        ForEach(codes, id: \.self) { code in
            Button { draft = code } label: {
                HStack {
                    Text(name(code, native: true))
                    Spacer()
                    if name(code) != name(code, native: true) { Text(name(code)).foregroundStyle(.secondary) }
                    if draft == code { Image(systemName: "checkmark").foregroundStyle(.orange) }
                }.frame(minHeight: 50).contentShape(Rectangle())
            }.accessibilityAddTraits(draft == code ? .isSelected : [])
            Divider()
        }.padding(.horizontal, 20)
        Divider().padding(.top, 32)
    }
}

private struct LanguagePanel: ViewModifier {
    func body(content: Content) -> some View {
        content
            #if os(macOS)
            .frame(width: 480, height: 540)
            #endif
            #if !os(tvOS)
            .buttonStyle(.plain)
            #endif
            .foregroundStyle(.white).background(Color.black.ignoresSafeArea()).preferredColorScheme(.dark)
    }
}
