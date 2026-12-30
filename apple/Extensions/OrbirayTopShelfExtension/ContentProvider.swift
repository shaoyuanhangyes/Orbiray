#if os(tvOS) && canImport(TVServices)
import Foundation
import TVServices

private struct TopShelfMediaItemDTO: Codable, Sendable {
    let id: String
    let title: String
    let subtitle: String
    let progress: Double
    let isSeries: Bool
    let season: Int?
    let deepLinkURL: String
    let posterFilePath: String?
}

private struct TopShelfSnapshotDTO: Codable, Sendable {
    let updatedAt: Date
    let continueWatching: [TopShelfMediaItemDTO]
    let recentlyAdded: [TopShelfMediaItemDTO]
}

/// tvOS Top Shelf 扩展实现：从 App Group 共享快照 (`group.com.orbiray.player.shared`) 读取「继续观看」与「最近添加」，
/// 并在 Apple TV 主屏幕顶部直接展示横向影片卡片与 `orbiray://title/...` 深度链接。
final class OrbirayTopShelfContentProvider: TVTopShelfContentProvider {
    private static let appGroupIdentifier = "group.com.orbiray.player.shared"

    override func loadTopShelfContent() async -> (any TVTopShelfContent)? {
        guard let snapshot = loadSnapshot() else { return nil }
        var sections: [TVTopShelfItemCollection<TVTopShelfSectionedItem>] = []

        if !snapshot.continueWatching.isEmpty {
            let items = snapshot.continueWatching.map(makeSectionedItem)
            let collection = TVTopShelfItemCollection(items: items)
            collection.title = "继续观看"
            sections.append(collection)
        }
        if !snapshot.recentlyAdded.isEmpty {
            let items = snapshot.recentlyAdded.map(makeSectionedItem)
            let collection = TVTopShelfItemCollection(items: items)
            collection.title = "最近添加"
            sections.append(collection)
        }
        guard !sections.isEmpty else { return nil }
        return TVTopShelfSectionedContent(sections: sections)
    }

    private func makeSectionedItem(_ dto: TopShelfMediaItemDTO) -> TVTopShelfSectionedItem {
        let item = TVTopShelfSectionedItem(identifier: dto.id)
        item.title = dto.title
        item.imageShape = .poster
        if dto.progress > 0.01 {
            item.playbackProgress = min(max(dto.progress, 0), 1)
        }
        if let raw = dto.posterFilePath, !raw.isEmpty {
            item.setImageURL(URL(fileURLWithPath: raw), for: .screenScale1x)
            item.setImageURL(URL(fileURLWithPath: raw), for: .screenScale2x)
        }
        if let url = URL(string: dto.deepLinkURL) {
            item.displayAction = TVTopShelfAction(url: url)
            item.playAction = TVTopShelfAction(url: url)
        }
        return item
    }

    private func loadSnapshot() -> TopShelfSnapshotDTO? {
        guard let groupURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: Self.appGroupIdentifier
        ) else {
            return nil
        }
        let url = groupURL.appendingPathComponent("orbiray-shared-snapshot.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(TopShelfSnapshotDTO.self, from: data)
    }
}
#endif
