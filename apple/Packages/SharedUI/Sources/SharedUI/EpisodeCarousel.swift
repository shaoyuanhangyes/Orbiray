import CorePlayer
import SwiftUI
import VFSKit

struct EpisodePaging {
    static let card: CGFloat = 184
    static let gap: CGFloat = 14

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
    @ViewBuilder let card: (VFSEntry) -> Card

    var body: some View {
        PagedShelf(ids: episodes.map(\.relativePath), cardWidth: EpisodePaging.card,
                   spacing: EpisodePaging.gap, inset: 24, selected: selected, label: uiText("分集")) {
            Text(uiText("第 \(season) 季", "Season \(season)")).font(.system(size: 15, weight: .semibold))
            Text(uiText("共 \(episodes.count) 集", "\(episodes.count) episodes")).font(.caption).foregroundStyle(.secondary)
        } content: {
            ForEach(episodes) { item in card(item).id(item.relativePath) }
        }
    }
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
    @State private var offset: CGFloat = 0
    @Namespace private var viewport
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(macOS)
    @State private var anchor = EpisodeScrollAnchor()
    @GestureState private var dragging = false
    @State private var startX: CGFloat?
    #endif

    var body: some View {
        let paging = EpisodePaging(count: ids.count, width: width, offset: offset, cardWidth: cardWidth, spacing: spacing)
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    header()
                    Spacer()
                    if width > 0 && paging.limit > 1 {
                        #if !os(tvOS)
                        arrow(false, enabled: paging.canGoBack, paging: paging, proxy: proxy)
                        arrow(true, enabled: paging.canGoForward, paging: paging, proxy: proxy)
                        #endif
                    }
                }
                .padding(.horizontal, inset)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: spacing) { content() }
                    .scrollTargetLayout()
                    .contentShape(Rectangle())
                    .onGeometryChange(for: CGFloat.self) { -$0.frame(in: .named(viewport)).minX } action: {
                        offset = $0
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
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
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
    private func arrow(_ forward: Bool, enabled: Bool, paging: EpisodePaging, proxy: ScrollViewProxy) -> some View {
        Button {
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
