import SwiftUI

/// Coda CardGrid / TrackRow share one navigation and paging binding.
struct DiscoverBookCollection: View {
    let albums: [Album]
    let grid: Bool
    var showsRanks = false
    var onNearEnd: () -> Void = {}

    var body: some View {
        Group {
            if grid {
                BookGrid { cells }
            } else {
                LazyVStack(spacing: 0) { cells }
            }
        }
        .padding(.horizontal, grid ? 20 : 8)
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
