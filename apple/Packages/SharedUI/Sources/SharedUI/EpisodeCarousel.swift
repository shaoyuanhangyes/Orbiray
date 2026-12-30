import CorePlayer
import SwiftUI
import VFSKit

struct EpisodePaging {
    #if os(tvOS)
    static let card: CGFloat = 320
    static let gap: CGFloat = 28
    #else
    static let card: CGFloat = 184
    static let gap: CGFloat = 14
    #endif

    let count: Int
    let width: CGFloat
    let offset: CGFloat

    var cardWidth: CGFloat = EpisodePaging.card
    var spacing: CGFloat = EpisodePaging.gap
    private var stride: CGFloat { cardWidth + spacing }

    var limit: CGFloat { max(0, CGFloat(count) * stride - spacing - width) }
    var canGoBack: Bool { offset > 1 }
    var canGoForward: Bool { offset < limit - 1 }

    func target(forward: Bool) -> Int {
        let page = max(1, Int((width + spacing) / stride))
        let position = min(limit, max(0, offset)) / stride
        let index = forward ? Int(floor(position + 0.01)) + page : Int(ceil(position - 0.01)) - page
        return min(max(0, count - 1), max(0, index))
    }
}

struct EpisodeCarousel<Card: View>: View {
    let season: Int
    let episodes: [VFSEntry]
    let selected: String
    var availableSeasons: [Int] = []
    var onSelectSeason: ((Int) -> Void)? = nil
    var onToggleSeasonWatched: ((Bool) -> Void)? = nil
    var allEpisodesWatched: Bool = false
    var inset: CGFloat = 24
    @ViewBuilder let card: (VFSEntry) -> Card
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    private func seasonTitle(_ s: Int) -> String {
        s == 0 ? uiText("特别篇", "Specials") : uiText("第 \(s) 季", "Season \(s)")
    }

    var body: some View {
        PagedShelf(ids: episodes.map(\.relativePath), cardWidth: EpisodePaging.card,
                   spacing: EpisodePaging.gap, inset: inset, selected: selected, label: uiText("分集")) {
            HStack(spacing: 10) {
                if availableSeasons.count > 1, let onSelectSeason {
                    Menu {
                        ForEach(availableSeasons, id: \.self) { n in
                            Button {
                                onSelectSeason(n)
                            } label: {
                                HStack {
                                    Text(seasonTitle(n))
                                    if n == season {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(seasonTitle(season))
                                #if os(tvOS)
                                .font(.title3.weight(.semibold))
                                #else
                                .font(.system(size: 15, weight: .semibold))
                                #endif
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.75))
                        }
                        #if !os(tvOS)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.14), in: Capsule())
                        #endif
                    }
                    #if os(macOS)
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    #endif
                } else {
                    Text(seasonTitle(season))
                        #if os(tvOS)
                        .font(.title3.weight(.semibold))
                        #else
                        .font(.system(size: 15, weight: .semibold))
                        #endif
                        .lineLimit(1)
                }
                Text(uiText("共 \(episodes.count) 集", "\(episodes.count) episodes"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                let showInlineSeasonWatched: Bool = {
                    #if os(iOS)
                    return horizontalSizeClass == .regular
                    #else
                    return true
                    #endif
                }()
                if showInlineSeasonWatched, let onToggleSeasonWatched {
                    Button {
                        onToggleSeasonWatched(!allEpisodesWatched)
                    } label: {
                        Label(
                            allEpisodesWatched ? uiText("整季标未看", "Mark Season Unwatched") : uiText("整季标已看", "Mark Season Watched"),
                            systemImage: allEpisodesWatched ? "eye.slash" : "checkmark.circle"
                        )
                        .font(.caption)
                        .lineLimit(1)
                        .foregroundStyle(.white.opacity(0.78))
                    }
                    #if !os(tvOS)
                    .buttonStyle(.plain)
                    #endif
                }
            }
        } content: {
            ForEach(episodes) { item in card(item).id(item.relativePath) }
        }
    }
}

private final class ShelfScrollBox {
    var offset: CGFloat = 0
}

struct PagedShelf<Header: View, Content: View>: View {
    let ids: [String]
    let cardWidth: CGFloat
    var spacing: CGFloat = 18
    var inset: CGFloat = 0
    var selected: String? = nil
    let label: String
    @ViewBuilder let header: () -> Header
    @ViewBuilder let content: () -> Content

    @State private var width: CGFloat = 0
    @State private var scrollBox = ShelfScrollBox()
    @State private var canGoBack = false
    @State private var canGoForward = false
    @Namespace private var viewport
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(macOS)
    @State private var anchor = EpisodeScrollAnchor()
    @GestureState private var dragging = false
    @State private var startX: CGFloat?
    #endif

    private func syncArrowAvailability(width currentWidth: CGFloat, offset currentOffset: CGFloat) {
        let paging = EpisodePaging(count: ids.count, width: currentWidth, offset: currentOffset, cardWidth: cardWidth, spacing: spacing)
        let back = currentWidth > 0 && paging.limit > 1 && paging.canGoBack
        let forward = currentWidth > 0 && paging.limit > 1 && paging.canGoForward
        if canGoBack != back { canGoBack = back }
        if canGoForward != forward { canGoForward = forward }
    }

    var body: some View {
        let showArrows = width > 0 && EpisodePaging(count: ids.count, width: width, offset: 0, cardWidth: cardWidth, spacing: spacing).limit > 1
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    header()
                    Spacer()
                    if showArrows {
                        #if !os(tvOS)
                        arrow(false, enabled: canGoBack, proxy: proxy)
                        arrow(true, enabled: canGoForward, proxy: proxy)
                        #endif
                    }
                }
                .padding(.horizontal, inset)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: spacing) { content() }
                    .scrollTargetLayout()
                    .contentShape(Rectangle())
                    .onGeometryChange(for: CGFloat.self) { -$0.frame(in: .named(viewport)).minX } action: { newOffset in
                        // 仅在翻页箭头可用状态切换时更新 @State，避免横向滑动时 120Hz 反复重建整行卡片。
                        scrollBox.offset = newOffset
                        syncArrowAvailability(width: width, offset: newOffset)
                    }
                    #if os(macOS)
                    .background(EpisodeScrollProbe(anchor: anchor))
                    .highPriorityGesture(DragGesture(minimumDistance: 5, coordinateSpace: .global)
                        .updating($dragging) { _, state, _ in state = true }
                        .onChanged { drag in
                            guard abs(drag.translation.width) > abs(drag.translation.height),
                                  let scroll = anchor.view?.enclosingScrollView else { return }
                            let clip = scroll.contentView
                            if startX == nil { startX = clip.bounds.minX }
                            var bounds = clip.bounds
                            bounds.origin.x = (startX ?? 0) - drag.translation.width
                            clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
                            scroll.reflectScrolledClipView(clip)
                        })
                    .onChange(of: dragging) { _, active in if !active { startX = nil } }
                    #endif
                }
                .coordinateSpace(name: viewport)
                .scrollTargetBehavior(.viewAligned)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
                    width = newWidth
                    syncArrowAvailability(width: newWidth, offset: scrollBox.offset)
                }
                .onChange(of: ids.count) { _, _ in
                    syncArrowAvailability(width: width, offset: scrollBox.offset)
                }
                .padding(.horizontal, inset)
                .onChange(of: selected, initial: true) { previous, id in
                    guard let id else { return }
                    // 首次挂载且默认就在第 1 集时无需同步触发 scrollTo；深集定位延迟一帧以免阻塞详情页入场动画。
                    if previous == nil {
                        guard id != ids.first else { return }
                        Task { @MainActor in
                            proxy.scrollTo(id, anchor: .center)
                        }
                    } else {
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
            }
        }
    }

    #if !os(tvOS)
    private func arrow(_ forward: Bool, enabled: Bool, proxy: ScrollViewProxy) -> some View {
        Button {
            let paging = EpisodePaging(count: ids.count, width: width, offset: scrollBox.offset, cardWidth: cardWidth, spacing: spacing)
            let index = paging.target(forward: forward)
            guard ids.indices.contains(index) else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                proxy.scrollTo(ids[index], anchor: .leading)
            }
        } label: {
            Image(systemName: forward ? "chevron.right" : "chevron.left")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 30, height: 30)
                .background(.white.opacity(0.1), in: Circle())
                #if os(iOS)
                .frame(width: 44, height: 44)
                #endif
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .accessibilityLabel((forward ? uiText("下一页") : uiText("上一页")) + label)
    }
    #endif
}

#if os(macOS)
private final class EpisodeScrollAnchor {
    weak var view: NSView?
}

private struct EpisodeScrollProbe: NSViewRepresentable {
    let anchor: EpisodeScrollAnchor
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}
#endif
