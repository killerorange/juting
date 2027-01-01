import SwiftUI

struct BookGrid<Content: View>: View {
    @Environment(\.horizontalSizeClass) private var width
    /// Coda CardGrid compact two-column/adaptive layout (Cards.swift).
    @ViewBuilder let content: () -> Content

    var body: some View {
        let columns: [GridItem] = width == .compact
            ? [GridItem(.flexible(), spacing: 16, alignment: .top),
               GridItem(.flexible(), spacing: 16, alignment: .top)]
            : [GridItem(.adaptive(minimum: 178, maximum: 178), spacing: 16, alignment: .top)]
        LazyVGrid(columns: columns, alignment: .leading, spacing: 24) {
            content()
        }.buttonStyle(.plain)
    }
}

struct BookTile: View, Equatable {
    let book: Album
    var showSource = false
    var rank: Int? = nil
    var body: some View {
        // Coda CoverCardBody: cover radius22, card gap8, body medium title.
        VStack(alignment: .leading, spacing: 8) {
            Color.clear.aspectRatio(1, contentMode: .fit)
                .overlay { CoverImage(url: book.coverUrl, source: book.source, cornerRadius: 22) }
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                }
                .drawingGroup()
            .overlay(alignment: .topLeading) {
                if let rank {
                    Text("\(rank)").font(.caption.bold()).foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Color.black.opacity(rank <= 3 ? 0.85 : 0.55), in: Capsule())
                        .padding(4)
                }
            }
            Text(book.title).font(.body.weight(.medium)).lineLimit(2, reservesSpace: true)
                .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
            HStack(spacing: 3) {
                Text(book.teller ?? book.author ?? SourceRegistry.displayName(src: book.source))
                    .lineLimit(1)
                if let count = book.chapterCount {
                    Text("· \(count)集").lineLimit(1).layoutPriority(1)
                }
            }.font(.footnote).foregroundStyle(.secondary)
            if showSource || book.status == 0 || (book.source == SourceRegistry.YTYSXS && (book.playCount ?? 0) > 0) {
                HStack(spacing: 4) {
                    if showSource, !SourceRegistry.displayName(src: book.source).isEmpty {
                        Text(SourceRegistry.displayName(src: book.source))
                            .foregroundStyle(Color.accentColor).layoutPriority(1)
                    }
                    if book.status == 0 { Text("完结") }
                    if book.source == SourceRegistry.YTYSXS, let plays = book.playCount, plays > 0 {
                        Text("\(plays)次")
                    }
                }.font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
        }.contentShape(Rectangle())
    }
}
