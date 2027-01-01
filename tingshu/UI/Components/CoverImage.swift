import SwiftUI
import UIKit

/// 封面图（增强 5.2）：改为经 CoverImageCache（内存 + 100MB 磁盘 URLCache）加载，
/// 替代 AsyncImage 默认无磁盘缓存的行为。
/// 网格封面：透明方框先定 1:1 尺寸，封面填充裁切，
/// 源图方竖不一也不会把格子撑高（aspectRatio 直接加封面压不住源图比例）。
struct SquareCover: View {
    let url: String?
    var source: String? = nil
    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay { CoverImage(url: url, source: source) }
            .background(Color(.systemGray5))
            .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

struct CoverImage: View {
    let url: String?
    /// nil = 填满容器（网格格子用 aspectRatio 定形，避免每格 GeometryReader）。
    let size: CGFloat?
    /// build 20 必修 1：封面所属专辑的音源（防盗链 Referer 按源取值；nil 走旧全局查找）。
    var source: String? = nil

    private let tint: Binding<Color>?
    private let cornerRadius: CGFloat
    private let showsPlaceholderBackground: Bool
    @State private var image: UIImage?
    @State private var loadedURL: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(url: String?, size: CGFloat? = nil, source: String? = nil, tint: Binding<Color>? = nil, cornerRadius: CGFloat = 8, showsPlaceholderBackground: Bool = true) {
        self.tint = tint
        self.url = url
        self.size = size
        self.source = source
        self.cornerRadius = cornerRadius
        self.showsPlaceholderBackground = showsPlaceholderBackground
    }

    private var memoryHit: UIImage? {
        guard let url, let u = URL(string: url) else { return nil }
        return CoverImageCache.shared.cached(for: u)
    }

    var body: some View {
        Group {
            // 内存命中优先（首帧即显示）；否则沿用上一张，列表刷新时不闪回占位图。
            if let shown = memoryHit ?? (loadedURL == url ? image : nil) {
                Image(uiImage: shown)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .transition(.opacity)
            } else {
                Image(systemName: "book.closed")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .padding((size ?? 100) * 0.2)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: url) {
            tint?.wrappedValue = .accentColor
            guard let url, let u = URL(string: url) else {
                image = nil
                loadedURL = nil
                return
            }
            // Coda CachedImageState ties pixels to their URL: recycled rows
            // must never display the previous book while the next one loads.
            if let hit = CoverImageCache.shared.cached(for: u) {
                loadedURL = url
                image = hit
            }
            if loadedURL != url { image = nil; loadedURL = url }
            // 失败后只要还在屏幕上，4 秒和 12 秒后各再试一轮。
            var loaded: UIImage?
            for delay: UInt64 in [0, 4, 12] {
                if delay > 0 {
                    do { try await Task.sleep(nanoseconds: delay * 1_000_000_000) }
                    catch { return }
                }
                loaded = await CoverImageCache.shared.image(for: u, source: source)
                guard !Task.isCancelled else { return }
                if let loaded {
                    withAnimation(reduceMotion ? nil : CodaPageMotion.artwork) {
                        loadedURL = url
                        image = loaded
                    }
                }
                if loaded != nil { break }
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
        .frame(width: size, height: size)
        .background(showsPlaceholderBackground ? Color(.systemGray5) : .clear)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}
