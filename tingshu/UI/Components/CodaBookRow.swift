import SwiftUI

/// Coda TrackList.TrackRow's compact artwork/title/subtitle/trailing-text layout.
/// Theme values are inlined; only the music model is replaced by book values.
/// Actions live in the parent so progress updates do not invalidate every row.
struct CodaBookRow: View, Equatable {
    let title: String
    let subtitle: String
    let coverURL: String?
    let source: String
    var trailingText: String? = nil
    @ScaledMetric(relativeTo: .body) private var artworkSize: CGFloat = 48
    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 64

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.title == rhs.title && lhs.subtitle == rhs.subtitle
            && lhs.coverURL == rhs.coverURL && lhs.source == rhs.source
            && lhs.trailingText == rhs.trailingText
    }

    var body: some View {
        HStack(spacing: 12) {
            CoverImage(url: coverURL, size: artworkSize, source: source, cornerRadius: 6)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.body.weight(.medium)).foregroundStyle(.primary)
                    .lineLimit(1).truncationMode(.tail)
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let trailingText {
                Text(trailingText).font(.footnote.monospacedDigit()).foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(height: rowHeight)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
