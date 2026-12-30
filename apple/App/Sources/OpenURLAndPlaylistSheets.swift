import CorePlayer
import PlatformHUD
import SharedUI
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// 打开网络流 URL 弹窗：支持 HTTP / HTTPS / RTSP / RTMP / HLS 直链，以及 macOS `yt-dlp` 网页视频清晰度解析与站点字幕导入。
struct OpenNetworkStreamSheet: View {
    var onPlayResolved: (URL, String, [String: String]?, String?, Bool, Bool, [(label: String, url: URL)]) -> Void
    var onClose: () -> Void

    @State private var urlInput = ""
    @State private var isResolving = false
    @State private var resolveTask: Task<Void, Never>?
    @State private var errorMessage: String?
    @State private var resolved: ResolvedNetworkStream?
    @State private var selectedQualityID: String = ""
    @State private var openInMusicMode = false
    @State private var openInNewWindow = false
    @ObservedObject private var history = PlaybackHistoryStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(uiText("打开网络流 URL", "Open Network Stream URL"), systemImage: "link.badge.plus")
                    .font(.headline)
                Spacer()
                Button(uiText("取消", "Cancel")) {
                    resolveTask?.cancel()
                    resolveTask = nil
                    onClose()
                }
            }

            HStack(spacing: 8) {
                TextField("https://example.com/stream.m3u8", text: $urlInput)
                    .adaptiveTextFieldStyle()
                    #if !os(tvOS)
                    .onSubmit { resolveStream() }
                    #endif
                #if os(macOS)
                Button(uiText("粘贴", "Paste")) {
                    if let s = NSPasteboard.general.string(forType: .string) {
                        urlInput = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
                #elseif os(iOS)
                Button(uiText("粘贴", "Paste")) {
                    if let s = UIPasteboard.general.string {
                        urlInput = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
                #endif
                Button(uiText("解析", "Resolve")) {
                    resolveStream()
                }
                .buttonStyle(.borderedProminent)
                .disabled(urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isResolving)
            }

            #if os(macOS)
            HStack(spacing: 8) {
                if let ytdlp = NetworkStreamResolver.locateYTDLP() {
                    Label(uiText("已检测到 yt-dlp：\(ytdlp)", "yt-dlp ready: \(ytdlp)"), systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                } else {
                    Label(uiText("未检测到 yt-dlp（直链可直接播放；网页链接可安装 brew install yt-dlp）", "yt-dlp not found (direct streams work; install yt-dlp for web sites)"), systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            #endif

            if isResolving {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(uiText("正在解析流地址与可用清晰度…", "Resolving stream and formats…"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if let resolved {
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text(resolved.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                    if let note = resolved.note {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if resolved.qualities.count > 1 {
                        Picker(uiText("选择清晰度", "Quality"), selection: $selectedQualityID) {
                            ForEach(resolved.qualities) { q in
                                Text(q.label).tag(q.id)
                            }
                        }
                    }
                    if !resolved.subtitleURLs.isEmpty {
                        Text(uiText("检测到 \(resolved.subtitleURLs.count) 条站点字幕", "Detected \(resolved.subtitleURLs.count) web subtitle(s)"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 16) {
                        Toggle(uiText("以音乐模式打开", "Music Mode"), isOn: $openInMusicMode)
                            .font(.caption)
                        #if os(macOS)
                        Toggle(uiText("在新窗口播放", "New Window"), isOn: $openInNewWindow)
                            .font(.caption)
                        #endif
                    }
                    HStack {
                        Spacer()
                        Button(uiText("立即播放", "Play Now")) {
                            let chosen = resolved.qualities.first(where: { $0.id == selectedQualityID }) ?? resolved.qualities[0]
                            onPlayResolved(
                                chosen.streamURL,
                                resolved.title,
                                chosen.headers.isEmpty ? nil : chosen.headers,
                                chosen.ext,
                                openInMusicMode,
                                openInNewWindow,
                                resolved.subtitleURLs
                            )
                            onClose()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }

            let remoteHistory = history.items.filter(\.isRemoteURL).prefix(5)
            if !remoteHistory.isEmpty {
                Divider()
                Text(uiText("最近网络流", "Recent Streams"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(Array(remoteHistory)) { item in
                    Button {
                        urlInput = item.urlString
                        resolveStream()
                    } label: {
                        HStack {
                            Image(systemName: "clock")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(item.title)
                                .font(.caption)
                                .lineLimit(1)
                            Spacer()
                            Text(item.urlString)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .contentShape(Rectangle())
                    }
                    #if !os(tvOS)
                    .buttonStyle(.plain)
                    #endif
                    .disabled(isResolving)
                }
            }
        }
        .padding(20)
        #if os(macOS)
        .frame(width: 520)
        #endif
        .onDisappear {
            resolveTask?.cancel()
            resolveTask = nil
        }
    }

    private func resolveStream() {
        let trimmed = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        resolveTask?.cancel()
        isResolving = true
        errorMessage = nil
        resolved = nil
        resolveTask = Task { @MainActor in
            do {
                let res = try await NetworkStreamResolver.resolve(rawInput: trimmed)
                guard !Task.isCancelled else { return }
                resolved = res
                selectedQualityID = res.qualities.first?.id ?? ""
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
            isResolving = false
        }
    }
}

/// 多标签可编辑播放列表抽屉（对标 PotPlayer）：
/// - 「当前队列」与已保存的多标签持久化列表彻底解耦，打开单文件或浏览/新建空列表绝不覆写已保存列表，也不会中断当前播放；
/// - 支持搜索/排序、IPTV 分组/台标与 XMLTV EPG 持久绑定、拖拽重排以及 M3U8 导入导出。
struct EditablePlaylistSheet: View {
    @ObservedObject var queue: EditablePlaylistQueue
    var onSelectIndex: (Int) -> Void
    var onClose: () -> Void

    @ObservedObject private var collectionStore = PlaylistCollectionStore.shared
    /// `nil` 表示编辑当前正在播放的实时队列；非空表示查看/编辑对应的持久化列表标签。
    @State private var selectedSavedTabID: String? = nil
    @State private var addingURLText = ""
    @State private var searchQuery = ""
    @State private var selectedGroup: String = ""
    @State private var sortOrder: PlaylistSortOrder = .manual
    @State private var newPlaylistName = ""
    @State private var epgGuide: [String: [EPGProgram]] = [:]
    @State private var epgTask: Task<Void, Never>?
    @State private var statusMessage: String?

    private var activeSavedTab: SavedPlaylist? {
        guard let id = selectedSavedTabID else { return nil }
        return collectionStore.playlists.first(where: { $0.id == id })
    }

    private var currentItems: [PlaylistQueueItem] {
        if let saved = activeSavedTab {
            return saved.items
        }
        return queue.items
    }

    private var currentTabTitle: String {
        activeSavedTab?.name ?? uiText("当前队列", "Current Queue")
    }

    private var displayedItems: [(originalIndex: Int, item: PlaylistQueueItem)] {
        let snapshot = currentItems
        let filtered = collectionStore.sortedAndFilteredItems(
            in: SavedPlaylist(id: selectedSavedTabID ?? "live", name: currentTabTitle, items: snapshot),
            query: searchQuery,
            group: selectedGroup.isEmpty ? nil : selectedGroup,
            sort: sortOrder
        )
        return filtered.compactMap { item in
            guard let orig = snapshot.firstIndex(where: { $0.id == item.id }) else { return nil }
            return (orig, item)
        }
    }

    private var availableGroups: [String] {
        SavedPlaylist(id: selectedSavedTabID ?? "live", name: currentTabTitle, items: currentItems).distinctGroups
    }

    private func mutateCurrentItems(_ transform: (inout [PlaylistQueueItem]) -> Void) {
        if let id = selectedSavedTabID, let existing = collectionStore.playlists.first(where: { $0.id == id }) {
            var copy = existing.items
            transform(&copy)
            collectionStore.updateItems(copy, for: id)
        } else {
            var copy = queue.items
            let currentID = queue.currentItem?.id
            transform(&copy)
            let nextIdx = currentID.flatMap { cid in copy.firstIndex(where: { $0.id == cid }) } ?? min(queue.currentIndex, max(0, copy.count - 1))
            queue.replace(with: copy, selecting: nextIdx)
        }
    }

    private func isXMLTVURL(_ raw: String) -> URL? {
        guard let comps = URLComponents(string: raw),
              let scheme = comps.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              comps.host != nil,
              comps.path.lowercased().hasSuffix(".xml"),
              let url = comps.url else {
            return nil
        }
        return url
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("\(currentTabTitle) (\(currentItems.count))", systemImage: "list.bullet.rectangle")
                    .font(.headline)
                Spacer()
                #if os(macOS)
                Button(uiText("添加文件…", "Add Files…")) { addLocalFiles() }
                    .controlSize(.small)
                Button(uiText("导入 M3U…", "Import M3U…")) { importM3U() }
                    .controlSize(.small)
                Button(uiText("保存 M3U8…", "Save M3U8…")) { exportM3U() }
                    .controlSize(.small)
                    .disabled(currentItems.isEmpty)
                #endif
                if selectedSavedTabID == nil && !queue.items.isEmpty {
                    Button(uiText("存为新列表", "Save as Tab")) {
                        let created = collectionStore.createPlaylist(
                            name: newPlaylistName.isEmpty ? uiText("已保存队列 \(collectionStore.playlists.count + 1)", "Saved \(collectionStore.playlists.count + 1)") : newPlaylistName,
                            items: queue.items
                        )
                        newPlaylistName = ""
                        selectedSavedTabID = created.id
                        statusMessage = uiText("已保存为列表「\(created.name)」", "Saved as \"\(created.name)\"")
                    }
                    .controlSize(.small)
                }
                Button(uiText("清空", "Clear"), role: .destructive) {
                    if let id = selectedSavedTabID {
                        collectionStore.updateItems([], for: id)
                        statusMessage = uiText("已清空列表", "Cleared playlist")
                    } else {
                        queue.clear(keepingCurrent: true)
                        statusMessage = uiText("已清空其余条目", "Cleared other items")
                    }
                }
                .controlSize(.small)
                .disabled(selectedSavedTabID == nil ? queue.items.count <= 1 : currentItems.isEmpty)
                Button(uiText("完成", "Done"), action: onClose)
                    .controlSize(.small)
            }

            // 多标签切换栏：首项固定「当前队列」，右侧为各独立持久化标签页
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    Button(uiText("当前队列 (\(queue.items.count))", "Now Playing (\(queue.items.count))")) {
                        selectedSavedTabID = nil
                        selectedGroup = ""
                    }
                    .font(.caption.weight(selectedSavedTabID == nil ? .semibold : .regular))
                    .buttonStyle(.bordered)
                    .tint(selectedSavedTabID == nil ? Color.accentColor : nil)

                    ForEach(collectionStore.playlists) { pl in
                        let isSelected = pl.id == selectedSavedTabID
                        HStack(spacing: 4) {
                            Button("\(pl.name) (\(pl.items.count))") {
                                selectedSavedTabID = pl.id
                                collectionStore.activePlaylistID = pl.id
                                selectedGroup = ""
                                reloadSavedEPGIfPresent(for: pl)
                            }
                            .font(.caption.weight(isSelected ? .semibold : .regular))
                            .buttonStyle(.bordered)
                            .tint(isSelected ? Color.accentColor : nil)
                            if collectionStore.playlists.count > 1 && isSelected {
                                Button {
                                    collectionStore.deletePlaylist(id: pl.id)
                                    selectedSavedTabID = nil
                                    selectedGroup = ""
                                } label: {
                                    Image(systemName: "minus.circle")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                #if !os(tvOS)
                                .buttonStyle(.plain)
                                #endif
                            }
                        }
                    }

                    HStack(spacing: 4) {
                        TextField(uiText("新列表名", "New tab"), text: $newPlaylistName)
                            .adaptiveTextFieldStyle()
                            .frame(width: 96)
                        Button {
                            let created = collectionStore.createPlaylist(name: newPlaylistName)
                            newPlaylistName = ""
                            selectedSavedTabID = created.id
                            selectedGroup = ""
                        } label: {
                            Image(systemName: "plus.circle")
                        }
                        #if !os(tvOS)
                        .buttonStyle(.plain)
                        #endif
                    }
                }
            }

            // 搜索、排序与 IPTV 频道分组过滤栏
            HStack(spacing: 8) {
                TextField(uiText("搜索名称或分组…", "Search title or group…"), text: $searchQuery)
                    .adaptiveTextFieldStyle()
                Picker("", selection: $sortOrder) {
                    ForEach(PlaylistSortOrder.allCases) { s in
                        Text(s.displayName).tag(s)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 130)
                if !availableGroups.isEmpty {
                    Picker("", selection: $selectedGroup) {
                        Text(uiText("全部分组", "All Groups")).tag("")
                        ForEach(availableGroups, id: \.self) { g in
                            Text(g).tag(g)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 130)
                }
            }

            HStack(spacing: 8) {
                TextField(uiText("追加流 URL 或 XMLTV EPG (.xml)…", "Append stream URL or EPG (.xml)…"), text: $addingURLText)
                    .adaptiveTextFieldStyle()
                Button(uiText("加入", "Add")) {
                    let trimmed = addingURLText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let epgURL = isXMLTVURL(trimmed) {
                        if let savedID = selectedSavedTabID {
                            collectionStore.updateEPGURL(epgURL.absoluteString, for: savedID)
                        }
                        loadEPG(from: epgURL)
                        addingURLText = ""
                    } else if let url = NetworkStreamResolver.validatedURL(from: trimmed) {
                        let newItem = PlaylistQueueItem(url: url)
                        if selectedSavedTabID == nil {
                            queue.append([newItem])
                        } else {
                            mutateCurrentItems { $0.append(newItem) }
                        }
                        addingURLText = ""
                        statusMessage = uiText("已加入列表", "Added to playlist")
                    } else {
                        statusMessage = uiText("无效的流地址或 XMLTV 链接", "Invalid stream or XMLTV URL")
                    }
                }
                .disabled(addingURLText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if let statusMessage {
                Text(statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if displayedItems.isEmpty {
                ContentUnavailableView(
                    uiText(currentItems.isEmpty ? "播放列表为空" : "无匹配条目", currentItems.isEmpty ? "Playlist Empty" : "No Matches"),
                    systemImage: "music.note.list",
                    description: Text(uiText("添加本地视频/压缩包或导入含频道分组的 .m3u / .m3u8 播放列表。", "Add local files/archives or import an M3U/M3U8 playlist."))
                )
                .frame(maxWidth: .infinity, minHeight: 180)
            } else {
                List {
                    ForEach(displayedItems, id: \.item.id) { pair in
                        let idx = pair.originalIndex
                        let item = pair.item
                        let isPlayingRow = (selectedSavedTabID == nil && idx == queue.currentIndex)
                            || (selectedSavedTabID != nil && queue.currentItem?.urlString == item.urlString)
                        HStack(spacing: 10) {
                            Text("\(idx + 1)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 24, alignment: .trailing)
                            Button {
                                if let saved = activeSavedTab {
                                    queue.replace(with: saved.items, selecting: idx)
                                    selectedSavedTabID = nil
                                } else {
                                    queue.currentIndex = idx
                                }
                                onSelectIndex(idx)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(item.title)
                                            .font(.subheadline.weight(isPlayingRow ? .semibold : .regular))
                                            .foregroundStyle(isPlayingRow ? Color.accentColor : .primary)
                                            .lineLimit(1)
                                        if let grp = item.groupTitle {
                                            Text(grp)
                                                .font(.caption2)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(.secondary.opacity(0.16), in: Capsule())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    if let tvgID = item.tvgID,
                                       let epg = XMLTVEPGParser.nowAndNext(for: tvgID, in: epgGuide).now {
                                        Text(uiText("正在播出：\(epg.title)", "Now: \(epg.title)"))
                                            .font(.caption2)
                                            .foregroundStyle(Color.accentColor)
                                            .lineLimit(1)
                                    } else {
                                        Text(item.url?.isFileURL == true ? (item.url?.path ?? "") : item.urlString)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            #if !os(tvOS)
                            .buttonStyle(.plain)
                            #endif
                            if isPlayingRow {
                                Image(systemName: "play.fill")
                                    .font(.caption2)
                                    .foregroundStyle(Color.accentColor)
                            }
                            Button {
                                if selectedSavedTabID == nil {
                                    queue.remove(at: idx)
                                } else {
                                    mutateCurrentItems { list in
                                        if list.indices.contains(idx) { list.remove(at: idx) }
                                    }
                                }
                            } label: {
                                Image(systemName: "xmark.circle")
                                    .foregroundStyle(.secondary)
                            }
                            #if !os(tvOS)
                            .buttonStyle(.plain)
                            #endif
                        }
                    }
                    .onMove { source, destination in
                        guard sortOrder == .manual && searchQuery.isEmpty && selectedGroup.isEmpty else { return }
                        if selectedSavedTabID == nil {
                            queue.move(from: source, to: destination)
                        } else {
                            mutateCurrentItems { list in
                                let valid = IndexSet(source.filter { list.indices.contains($0) })
                                let moving = valid.sorted().map { list[$0] }
                                for i in valid.sorted(by: >) { list.remove(at: i) }
                                let adjusted = min(destination - valid.filter { $0 < destination }.count, list.count)
                                list.insert(contentsOf: moving, at: max(0, adjusted))
                            }
                        }
                    }
                }
                #if !os(tvOS)
                .listStyle(.inset)
                #endif
            }
        }
        .padding(18)
        #if os(macOS)
        .frame(width: 640, height: 490)
        #endif
        .onChange(of: availableGroups) { _, groups in
            if !selectedGroup.isEmpty && !groups.contains(selectedGroup) {
                selectedGroup = ""
            }
        }
        .onDisappear {
            epgTask?.cancel()
            epgTask = nil
        }
    }

    private func reloadSavedEPGIfPresent(for playlist: SavedPlaylist) {
        guard let raw = playlist.epgURLString, let url = isXMLTVURL(raw) else { return }
        loadEPG(from: url)
    }

    private func loadEPG(from url: URL) {
        epgTask?.cancel()
        statusMessage = uiText("正在加载 XMLTV 节目单…", "Loading XMLTV EPG…")
        epgTask = Task {
            do {
                var req = URLRequest(url: url)
                req.timeoutInterval = 20
                let (data, response) = try await URLSession.shared.data(for: req)
                try Task.checkCancellation()
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    throw PlayerError.loadFailed("HTTP \(http.statusCode)")
                }
                guard data.count <= 32 * 1024 * 1024 else {
                    throw PlayerError.loadFailed(uiText("EPG 文件过大（超过 32 MB）", "EPG file exceeds 32 MB limit"))
                }
                let parsed = await Task.detached(priority: .utility) {
                    XMLTVEPGParser.parse(xmlData: data)
                }.value
                try Task.checkCancellation()
                await MainActor.run {
                    epgGuide = parsed
                    statusMessage = uiText("已加载 \(parsed.count) 个频道的 EPG 节目单", "Loaded EPG for \(parsed.count) channel(s)")
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run {
                    statusMessage = uiText("EPG 加载失败：\(error.localizedDescription)", "EPG load failed: \(error.localizedDescription)")
                }
            }
        }
    }

    #if os(macOS)
    private func addLocalFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.movie, .audiovisualContent, .audio, .zip] +
            ["mkv", "m2ts", "ts", "flv", "webm", "avi", "wmv", "flac", "opus", "ogg", "rar", "7z"].compactMap { UTType(filenameExtension: $0) }
        panel.begin { response in
            guard response == .OK, !panel.urls.isEmpty else { return }
            Task { @MainActor in
                let newItems = panel.urls.map { PlaylistQueueItem(url: $0) }
                if selectedSavedTabID == nil {
                    queue.append(newItems)
                } else {
                    mutateCurrentItems { $0.append(contentsOf: newItems) }
                }
                statusMessage = uiText("已添加 \(newItems.count) 个文件", "Added \(newItems.count) file(s)")
            }
        }
    }

    private func importM3U() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = ["m3u", "m3u8"].compactMap { UTType(filenameExtension: $0) } + [.plainText]
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                guard let content = try? String(contentsOf: url, encoding: .utf8) else {
                    statusMessage = uiText("读取 M3U 文件失败", "Failed to read M3U file")
                    return
                }
                let parsed = M3UPlaylistCodec.parse(content, relativeTo: url.deletingLastPathComponent())
                if selectedSavedTabID == nil {
                    queue.append(parsed)
                } else {
                    mutateCurrentItems { $0.append(contentsOf: parsed) }
                }
                statusMessage = uiText("已导入 \(parsed.count) 条播放列表记录", "Imported \(parsed.count) item(s)")
            }
        }
    }

    private func exportM3U() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(currentTabTitle).m3u8"
        panel.allowedContentTypes = [UTType(filenameExtension: "m3u8") ?? .plainText]
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            let text = M3UPlaylistCodec.serialize(currentItems)
            Task { @MainActor in
                do {
                    try text.write(to: url, atomically: true, encoding: .utf8)
                    statusMessage = uiText("已保存到 \(url.lastPathComponent)", "Saved to \(url.lastPathComponent)")
                } catch {
                    statusMessage = error.localizedDescription
                }
            }
        }
    }
    #endif
}
