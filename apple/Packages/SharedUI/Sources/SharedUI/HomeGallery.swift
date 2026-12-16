import Foundation
import CryptoKit
import VFSKit
import SwiftUI

/// Paths stay on this device and are scoped to the saved source and its root.
public struct GalleryTitle: Identifiable, Sendable, Hashable {
    public let id: String
    public let sourceKey: String
    public let title: String
    public let year: String?
    public let genres: [String]
    public let poster: URL?
    public let backdrop: URL?
    public let added: Date
    public let seasons: [Int: [VFSEntry]]

    public var seasonNumbers: [Int] { seasons.keys.sorted() }
    public var isSeries: Bool { !seasons.keys.contains(-1) }
    public static func key(_ source: NetworkMediaSourceConfig) -> String {
        let parts = [source.id, source.protocolKind.rawValue, source.host, String(source.port ?? 0),
                     source.shareName, source.rootPath, source.username, source.domain ?? ""]
        return SHA256.hash(data: Data(parts.joined(separator: "\u{0}").utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public struct GalleryDetail: View {
    public let item: GalleryTitle
    let onBack: (() -> Void)?
    let play: (VFSEntry) async -> Bool
    let load: (VFSEntry) async -> VideoEntryDetailMetadata?
    let still: (VFSEntry, Int, Int, String?) async -> Data?
    @State private var season: Int
    @State private var connecting = false
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss

    public init(item: GalleryTitle, onBack: (() -> Void)? = nil, play: @escaping (VFSEntry) async -> Bool,
                load: @escaping (VFSEntry) async -> VideoEntryDetailMetadata?,
                still: @escaping (VFSEntry, Int, Int, String?) async -> Data?) {
        self.item = item
        self.onBack = onBack
        self.play = play
        self.load = load
        self.still = still
        _season = State(initialValue: item.seasonNumbers.first ?? 1)
    }

    public var body: some View {
        if let files = item.seasons[season], let first = files.first {
            VideoEntryDetailView(entry: first, siblingEntries: files, sourceLabel: "网络媒体源",
                folderTitle: item.title, onBack: { if let onBack { onBack() } else { dismiss() } }, onPlay: { file in
                    guard !connecting else { return }
                    connecting = true
                    Task {
                        failed = !(await play(file))
                        connecting = false
                    }
                }, onLoadMetadata: { file, _ in await load(file) }, onLoadEpisodeStill: still)
                .id(season)
                .toolbar {
                    #if !os(macOS)
                    if connecting { ProgressView().controlSize(.small) }
                    #endif
                    if item.seasons.count > 1 {
                        Menu("第 \(season) 季") {
                            ForEach(item.seasonNumbers, id: \.self) { n in
                                Button("第 \(n) 季") { season = n }
                            }
                        }.disabled(connecting)
                    }
                }
                .alert("暂时无法播放", isPresented: $failed) {
                    Button("好", role: .cancel) {}
                } message: { Text("请检查媒体源连接和文件位置后再试。") }
        }
    }
}

/// Keep the source view mounted so returning preserves its scroll position.
public struct DetailSlide<Source: View, Detail: View>: View {
    let visible: Bool
    let source: () -> Source
    let detail: () -> Detail
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(visible: Bool, @ViewBuilder source: @escaping () -> Source,
                @ViewBuilder detail: @escaping () -> Detail) {
        self.visible = visible
        self.source = source
        self.detail = detail
    }

    public var body: some View {
        source()
            .allowsHitTesting(!visible)
            .accessibilityHidden(visible)
            .overlay {
                if visible {
                    detail()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(white: 0.08))
                        .contentShape(Rectangle())
                        .transition(reduceMotion ? .opacity : .asymmetric(
                            insertion: .move(edge: .trailing), removal: .move(edge: .trailing)))
                        .zIndex(1)
                }
            }
            .clipped()
            .animation(.easeInOut(duration: reduceMotion ? 0.12 : 0.30), value: visible)
    }
}
