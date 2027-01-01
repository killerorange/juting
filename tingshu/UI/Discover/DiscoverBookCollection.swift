import SwiftUI

/// Coda CardGrid / TrackRow share one navigation and paging binding.
struct DiscoverBookCollection: View {
    let albums: [Album]
    let grid: Bool
    var showsRanks = false
    var onNearEnd: () -> Void = {}
    @StateObject private var coverPrefetch = CoverPrefetchWindow()
    @State private var measuredWidth: CGFloat = 0
    @Environment(\.coverPrefetchEnabled) private var coverPrefetchEnabled
    @Environment(\.displayScale) private var displayScale
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ScaledMetric(relativeTo: .body) private var rowArtworkSize: CGFloat = 48

    private var prefetchConfiguration: CoverPrefetchWindow.Configuration {
        let side = grid ? (sizeClass == .compact ? max(1, (measuredWidth - 56) / 2) : 178)
            : min(rowArtworkSize, 72)
        return CoverPrefetchWindow.Configuration(items: albums.map(CoverPrefetchItem.init),
            pixels: measuredWidth > 0 || !grid ? CoverImageCache.pixelLimit(for: Double(side * displayScale)) : 640,
            enabled: coverPrefetchEnabled && (!grid || measuredWidth > 0))
    }

    var body: some View {
        Group {
            if grid {
                BookGrid { cells }
            } else {
                LazyVStack(spacing: 0) { cells }
            }
        }
        .padding(.horizontal, grid ? 20 : 8)
        .onGeometryChange(for: Int.self) { Int($0.size.width.rounded()) } action: { measuredWidth = CGFloat($0) }
        .task(id: prefetchConfiguration) { coverPrefetch.configure(prefetchConfiguration) }
        .onDisappear { coverPrefetch.suspend() }
    }

    private var cells: some View {
        ForEach(Array(albums.enumerated()), id: \.element.listeningKey) { index, album in
            NavigationLink { AlbumScreen(album: album) } label: {
                if grid {
                    BookTile(book: album, rank: showsRanks ? index + 1 : nil).equatable()
                } else {
                    CodaBookRow(title: album.title, subtitle: album.rowSubtitle,
                        coverURL: album.coverUrl, source: album.source,
                        trailingText: showsRanks ? "\(index + 1)" : album.chapterCount.map { "\($0)集" })
                        .equatable()
                }
            }
            .buttonStyle(.plain)
            .onScrollVisibilityChange(threshold: 0.1) { visible in
                coverPrefetch.visibility(id: album.listeningKey, isVisible: visible)
            }
            .onDisappear { coverPrefetch.visibility(id: album.listeningKey, isVisible: false) }
            .accessibilityIdentifier("discover_album_row_\(index)")
            .onAppear {
                if index >= albums.count - 6 { onNearEnd() }
            }
        }
    }
}

extension Album {
    var rowSubtitle: String {
        [teller ?? author, SourceRegistry.displayName(src: source)]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
