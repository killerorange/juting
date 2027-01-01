import SwiftUI
import UIKit

struct SquareCover: View {
    let url: String?
    var source: String? = nil
    var body: some View {
        Color.clear.aspectRatio(1, contentMode: .fit)
            .overlay { CoverImage(url: url, source: source) }
            .background(Color(.systemGray5))
            .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

struct CoverImage: View {
    let url: String?
    let size: CGFloat?
    var source: String? = nil
    private let tint: Binding<Color>?
    private let cornerRadius: CGFloat
    private let showsPlaceholderBackground: Bool
    @State private var image: UIImage?
    @State private var loadedURL: String?
    @State private var loadedSource: String?
    @State private var measuredPixels = 0
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(url: String?, size: CGFloat? = nil, source: String? = nil, tint: Binding<Color>? = nil,
         cornerRadius: CGFloat = 8, showsPlaceholderBackground: Bool = true) {
        self.tint = tint
        self.url = url
        self.size = size
        self.source = source
        self.cornerRadius = cornerRadius
        self.showsPlaceholderBackground = showsPlaceholderBackground
    }
    private var pixels: Int {
        size.map { CoverImageCache.pixelLimit(for: Double($0 * displayScale)) } ?? measuredPixels
    }
    private struct RequestID: Hashable {
        let url: String?
        let source: String?
        let pixels: Int
    }
    private var requestID: RequestID { RequestID(url: url, source: source, pixels: pixels) }
    private var memoryHit: UIImage? {
        guard let url, let u = URL(string: url) else { return nil }
        return CoverImageCache.shared.cachedPreview(for: u, source: source, pixelSize: max(160, pixels))
    }
    var body: some View {
        Group {
            if let shown = memoryHit ?? (loadedURL == url && loadedSource == source ? image : nil) {
                Image(uiImage: shown).resizable().aspectRatio(contentMode: .fill).transition(.opacity)
            } else {
                Image(systemName: "book.closed").resizable().aspectRatio(contentMode: .fit)
                    .padding((size ?? 100) * 0.2).foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .background(showsPlaceholderBackground ? Color(.systemGray5) : .clear)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        // Observe only the pixel TIER, not scrolling coordinates. A grid cannot
        // start an arbitrary 600px load before its actual width is measured.
        .onGeometryChange(for: Int.self) { geometry in
            let side = max(geometry.size.width, geometry.size.height)
            return side > 0 ? CoverImageCache.pixelLimit(for: Double(side * displayScale)) : 0
        } action: { value in
            if size == nil { measuredPixels = value }
        }
        .task(id: requestID) {
            guard let url, let u = URL(string: url) else {
                tint?.wrappedValue = .accentColor
                image = nil; loadedURL = nil; loadedSource = nil
                return
            }
            if loadedURL != url || loadedSource != source {
                tint?.wrappedValue = .accentColor
                image = nil
            }
            loadedURL = url
            loadedSource = source
            if let hit = memoryHit { image = hit }
            guard pixels > 0 else { return }
            // Retry/cooldown belongs to the shared cache, not each recycled view.
            let loaded = await CoverImageCache.shared.image(for: u, source: source, pixelSize: pixels)
            guard !Task.isCancelled else { return }
            if let loaded {
                withAnimation(reduceMotion ? nil : CodaPageMotion.artwork) { image = loaded }
            }
            if let tint, let cg = loaded?.cgImage {
                var rgba = [UInt8](repeating: 0, count: 4)
                rgba.withUnsafeMutableBytes { bytes in
                    let ctx = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                        bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                    ctx?.interpolationQuality = .high
                    ctx?.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                }
                if rgba[3] > 0 {
                    tint.wrappedValue = Color(red: Double(rgba[0])/255, green: Double(rgba[1])/255, blue: Double(rgba[2])/255)
                }
            }
        }
    }
}
