#if canImport(WidgetKit) && !os(tvOS)
import Foundation
import SwiftUI
import WidgetKit

// MARK: - Shared Snapshot DTO (Matches OrbiraySharedSnapshotStore)

struct WidgetSharedMediaItem: Codable, Identifiable, Sendable {
    let id: String
    let title: String
    let subtitle: String
    let progress: Double
    let isSeries: Bool
    let season: Int?
    let deepLinkURL: String
    let posterFilePath: String?
}

struct WidgetSharedLibrarySnapshot: Codable, Sendable {
    let updatedAt: Date
    let continueWatching: [WidgetSharedMediaItem]
    let recentlyAdded: [WidgetSharedMediaItem]

    static let appGroupIdentifier = "group.com.orbiray.player.shared"

    static func load() -> WidgetSharedLibrarySnapshot {
        let fm = FileManager.default
        let url: URL
        if let groupURL = fm.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier) {
            url = groupURL.appendingPathComponent("orbiray-shared-snapshot.json")
        } else {
            return WidgetSharedLibrarySnapshot(updatedAt: Date(), continueWatching: [], recentlyAdded: [])
        }
        guard let data = try? Data(contentsOf: url) else {
            return WidgetSharedLibrarySnapshot(updatedAt: Date(), continueWatching: [], recentlyAdded: [])
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(WidgetSharedLibrarySnapshot.self, from: data))
            ?? WidgetSharedLibrarySnapshot(updatedAt: Date(), continueWatching: [], recentlyAdded: [])
    }
}

struct OrbirayWidgetEntry: TimelineEntry {
    let date: Date
    let items: [WidgetSharedMediaItem]
    let headerTitle: String
}

struct OrbirayWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> OrbirayWidgetEntry {
        OrbirayWidgetEntry(
            date: Date(),
            items: [
                WidgetSharedMediaItem(
                    id: "placeholder-1",
                    title: "Orbiray",
                    subtitle: "继续观看",
                    progress: 0.42,
                    isSeries: false,
                    season: nil,
                    deepLinkURL: "orbiray://",
                    posterFilePath: nil
                )
            ],
            headerTitle: "继续观看"
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (OrbirayWidgetEntry) -> Void) {
        completion(buildEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<OrbirayWidgetEntry>) -> Void) {
        let entry = buildEntry()
        let next = Calendar.current.date(byAdding: .minute, value: 30, to: Date()) ?? Date().addingTimeInterval(1800)
        completion(Timeline(entries: [entry], policy: .after(next)))
    }

    private func buildEntry() -> OrbirayWidgetEntry {
        let snapshot = WidgetSharedLibrarySnapshot.load()
        if !snapshot.continueWatching.isEmpty {
            return OrbirayWidgetEntry(date: snapshot.updatedAt, items: snapshot.continueWatching, headerTitle: "继续观看")
        }
        return OrbirayWidgetEntry(date: snapshot.updatedAt, items: snapshot.recentlyAdded, headerTitle: "最近添加")
    }
}

struct OrbirayContinueWatchingWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: OrbirayWidgetEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(entry.headerTitle, systemImage: "play.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                Spacer()
                Text("Orbiray")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if entry.items.isEmpty {
                Spacer()
                Text("打开 Orbiray 观看影片后会显示在这里")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                let count = family == .systemSmall ? 1 : (family == .systemMedium ? 2 : 4)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(entry.items.prefix(count)) { item in
                        Link(destination: URL(string: item.deepLinkURL) ?? URL(string: "orbiray://")!) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title)
                                    .font(.callout.weight(.semibold))
                                    .lineLimit(1)
                                    .foregroundStyle(.primary)
                                if !item.subtitle.isEmpty {
                                    Text(item.subtitle)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                if item.progress > 0.01 {
                                    ProgressView(value: min(max(item.progress, 0), 1))
                                        .tint(.orange)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }
        .padding(12)
        .containerBackground(.fill.tertiary, for: .widget)
    }
}

struct OrbirayContinueWatchingWidget: Widget {
    let kind: String = "OrbirayContinueWatchingWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: OrbirayWidgetProvider()) { entry in
            OrbirayContinueWatchingWidgetView(entry: entry)
        }
        .configurationDisplayName("Orbiray 继续观看")
        .description("在主屏幕或桌面快速继续观看上次影片，支持直接跳转播放。")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}
#endif
