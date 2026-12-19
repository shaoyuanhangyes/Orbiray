import CorePlayer
import SwiftUI

private struct PosterTile: View {
    let item: GalleryTitle
    let open: (GalleryTitle) -> Void

    var body: some View {
        Button { open(item) } label: {
            VStack(alignment: .leading, spacing: 5) {
                Color.clear.aspectRatio(2/3, contentMode: .fit)
                    .overlay { LocalPosterImage(fileURL: item.poster) }
                    .clipShape(RoundedRectangle(cornerRadius: 15))
                    .overlay(RoundedRectangle(cornerRadius: 15).stroke(.white.opacity(0.13)))
                MediaTitleLabel(title: item.title)
                Text(item.year ?? (item.isSeries ? uiText("电视剧") : uiText("电影"))).font(.caption).foregroundStyle(.secondary)
            }
            .foregroundStyle(.white)
        }
        #if !os(tvOS)
        .buttonStyle(.plain)
        #endif
    }
}

public struct LibraryResults: View {
    public let items: [GalleryTitle]
    public let open: (GalleryTitle) -> Void
    public init(items: [GalleryTitle], open: @escaping (GalleryTitle) -> Void) {
        self.items = items
        self.open = open
    }
    public var body: some View {
        #if os(tvOS)
        let width: CGFloat = 240
        #else
        let width: CGFloat = 105
        #endif
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: width), spacing: 14)], spacing: 22) {
                ForEach(items) { PosterTile(item: $0, open: open) }
            }.padding()
            if items.isEmpty { Text(uiText("没有匹配的影片")).foregroundStyle(.secondary).padding() }
        }.background(.black).environment(\.colorScheme, .dark)
    }
}

#if os(iOS)
public struct PhoneHome: View {
    let items: [GalleryTitle]
    let watching: [String: Double]
    let scanning: Bool
    let error: String?
    let open: (GalleryTitle) -> Void
    let play: (GalleryTitle) -> Void
    let files: () -> Void
    let refresh: () -> Void
    @AppStorage("home.sort") private var sort = 0

    public init(items: [GalleryTitle], watching: [String: Double], scanning: Bool, error: String?,
                open: @escaping (GalleryTitle) -> Void, play: @escaping (GalleryTitle) -> Void,
                files: @escaping () -> Void, refresh: @escaping () -> Void) {
        self.items = items
        self.watching = watching
        self.scanning = scanning
        self.error = error
        self.open = open
        self.play = play
        self.files = files
        self.refresh = refresh
    }

    private var ordered: [GalleryTitle] {
        switch sort {
        case 1: return items.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case 2: return items.sorted { ($0.year ?? "") > ($1.year ?? "") }
        default: return items
        }
    }

    private func section(_ title: String, _ list: [GalleryTitle]) -> some View {
        HStack {
            Text(title).font(.title3.bold())
            Spacer()
            NavigationLink(uiText("查看全部")) {
                LibraryResults(items: list, open: open).navigationTitle(title)
            }.font(.subheadline).foregroundStyle(.orange)
        }.padding(.horizontal, 20)
    }

    private func hero(_ item: GalleryTitle) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Color.clear.aspectRatio(16/9, contentMode: .fit)
                .overlay {
                    Button { open(item) } label: {
                        LocalPosterImage(fileURL: item.backdrop ?? item.poster)
                    }.buttonStyle(.plain)
                }
                .overlay {
                    Button { play(item) } label: {
                        Image(systemName: "play.fill").font(.title2).padding(.leading, 3)
                            .frame(width: 52, height: 52).background(.black.opacity(0.32), in: Circle())
                            .overlay(Circle().stroke(.white, lineWidth: 3))
                    }.buttonStyle(.plain).accessibilityLabel(uiText("播放") + item.title)
                }
                .overlay(alignment: .bottom) {
                    if let value = watching[item.id] {
                        GeometryReader { g in Color.orange.frame(width: g.size.width * value) }.frame(height: 4)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 18)).contentShape(Rectangle())
            Button { open(item) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    MediaTitleLabel(title: item.title)
                    Text(item.year ?? (item.isSeries ? uiText("电视剧") : uiText("电影"))).font(.subheadline).foregroundStyle(.secondary)
                }
            }.buttonStyle(.plain)
        }.containerRelativeFrame(.horizontal) { length, _ in min(480, length * 0.75) }
    }

    private func collection(_ name: String, _ icon: String, _ colors: [Color], _ list: [GalleryTitle]) -> some View {
        NavigationLink {
            LibraryResults(items: list, open: open).navigationTitle(name)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                LinearGradient(colors: colors, startPoint: .bottomLeading, endPoint: .topTrailing)
                    .frame(width: 142, height: 76)
                    .overlay(Image(systemName: icon).font(.system(size: 36, weight: .semibold)).foregroundStyle(.white.opacity(0.9)))
                    .clipShape(RoundedRectangle(cornerRadius: 17))
                Text(name).font(.subheadline.weight(.medium))
            }
        }.buttonStyle(.plain)
    }

    private func row<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 15) { content() }.scrollTargetLayout()
        }.contentMargins(.horizontal, 20, for: .scrollContent).scrollTargetBehavior(.viewAligned)
    }

    private func genres(_ movies: [GalleryTitle]) -> some View {
        let names = Set(movies.flatMap(\.genres)).sorted()
        return Group {
            if !names.isEmpty {
                section(uiText("电影类型"), movies)
                row {
                    ForEach(Array(names.enumerated()), id: \.element) { i, name in
                        let matches = movies.filter { $0.genres.contains(name) }
                        NavigationLink {
                            LibraryResults(items: matches, open: open).navigationTitle(name)
                        } label: {
                            Color.black.frame(width: 302, height: 136)
                                .overlay { LocalPosterImage(fileURL: matches.first?.backdrop ?? matches.first?.poster) }
                                .overlay(LinearGradient(colors: i.isMultiple(of: 2) ? [.indigo,.pink,.orange] : [.blue,.teal,.purple], startPoint: .leading, endPoint: .trailing).opacity(0.66))
                                .overlay(Text(name).font(.title.bold()))
                                .clipShape(RoundedRectangle(cornerRadius: 18))
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
    }

    public var body: some View {
        let list = ordered
        let movies = list.filter { !$0.isSeries }
        let shows = list.filter(\.isSeries)
        let featured = list.filter { watching[$0.id] != nil } + list.filter { watching[$0.id] == nil }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 15) {
                if let error {
                    Button { files() } label: { Text(error).font(.caption).foregroundStyle(.orange).lineLimit(2) }.padding(.horizontal, 20)
                }
                if list.isEmpty {
                    if scanning { ProgressView(uiText("正在扫描文件来源…")).frame(maxWidth: .infinity).padding(.top, 100) }
                    else {
                        ContentUnavailableView {
                            Label(uiText("添加文件来源"), systemImage: "folder.badge.plus")
                        } description: {
                            Text(uiText("在「文件」中添加文件夹或网络共享，影片海报会自动出现在这里。"))
                        } actions: {
                            Button(uiText("前往文件"), action: files).buttonStyle(.borderedProminent)
                        }.padding(.top, 72)
                    }
                } else {
                    row { ForEach(featured.prefix(16)) { hero($0) } }
                    section(uiText("收藏夹"), list)
                    row {
                        collection(uiText("媒体库"), "play.rectangle.on.rectangle", [.red,.orange], list)
                        collection(uiText("电影"), "movieclapper", [.blue,.cyan], movies)
                        collection(uiText("电视剧"), "tv", [.pink,.purple], shows)
                    }
                    section(sort == 0 ? uiText("最近添加") : uiText("媒体库"), list)
                    row { ForEach(list.prefix(24)) { PosterTile(item: $0, open: open).frame(width: 92) } }
                    genres(movies)
                    if !shows.isEmpty {
                        section(uiText("电视剧"), shows)
                        row { ForEach(shows.prefix(16)) { PosterTile(item: $0, open: open).frame(width: 104) } }
                    }
                }
            }.padding(.bottom, 28)
        }
        .background(Color.black.ignoresSafeArea()).navigationTitle(uiText("主屏幕")).navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Picker(uiText("排序"), selection: $sort) {
                        Text(uiText("最近添加")).tag(0)
                        Text(uiText("片名")).tag(1)
                        Text(uiText("年份")).tag(2)
                    }
                } label: { Label(uiText("排序"), systemImage: "line.3.horizontal.decrease") }
                Button(action: refresh) {
                    if scanning { ProgressView() } else { Label(uiText("刷新"), systemImage: "arrow.clockwise") }
                }.disabled(scanning)
            }
        }
    }
}
#endif
