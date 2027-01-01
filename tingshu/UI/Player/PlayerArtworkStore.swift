import Combine
import CoreImage
import UIKit

/// Coda NowPlayingArtworkStore ownership/request model, adapted to Juting's
/// CoverImageCache. Publish decoded artwork and an already-rendered backdrop.
@MainActor
final class PlayerArtworkStore: ObservableObject {
    static let shared = PlayerArtworkStore()
    @Published private(set) var artwork: UIImage?
    @Published private(set) var backdrop: UIImage?
    private var request: String?
    private var loadTask: Task<Void, Never>?
    private let snapshotQueue = DispatchQueue(label: "juting.player-artwork-snapshot", qos: .utility)
    private let directory: URL

    private init() {
        directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PlayerArtwork", isDirectory: true)
    }

    /// Restore the matching player snapshot after the shelf mounts. URLCache
    /// fallback and larger artwork decoding use the asynchronous loading path.
    func restore(url: String?, source: String?) {
        guard let url else { return }
        let identity = Self.identity(url: url, source: source)
        if (try? String(contentsOf: directory.appendingPathComponent("identity.txt"), encoding: .utf8)) == identity {
            artwork = UIImage(contentsOfFile: directory.appendingPathComponent("cover.jpg").path)
            backdrop = UIImage(contentsOfFile: directory.appendingPathComponent("backdrop.jpg").path)
        }
        if artwork == nil, let parsed = URL(string: url) {
            artwork = CoverImageCache.shared.cachedPreview(for: parsed, source: source, pixelSize: 1024)
        }
        update(url: url, source: source)
    }

    func update(url: String?, source: String?) {
        let identity = url.map { Self.identity(url: $0, source: source) }
        guard request != identity else { return }
        loadTask?.cancel()
        loadTask = nil
        request = identity
        guard let url, let identity, let imageURL = URL(string: url) else {
            artwork = nil; backdrop = nil
            return
        }
        // Like Coda, retain the visible image until its replacement is ready.
        let targetSide = max(UIScreen.main.bounds.width, UIScreen.main.bounds.height)
        let directory = directory
        loadTask = Task { [weak self] in
            guard let image = await CoverImageCache.shared.image(for: imageURL, source: source,
                    pixelSize: 1024, priority: .playback),
                  !Task.isCancelled, let self, self.request == identity else { return }
            self.artwork = image
            let result = await Task.detached(priority: .utility) {
                let background = Self.renderBackdrop(image, targetSide: targetSide)
                return (background, image.jpegData(compressionQuality: 1),
                        background?.jpegData(compressionQuality: 1))
            }.value
            guard !Task.isCancelled, self.request == identity else { return }
            if let background = result.0 { self.backdrop = background }
            // Only accepted requests may persist, in publication order. Clear
            // identity first so a failed/partial write cannot label mixed images.
            if let cover = result.1, let background = result.2 {
                self.snapshotQueue.async {
                    let marker = directory.appendingPathComponent("identity.txt")
                    do {
                        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                        if FileManager.default.fileExists(atPath: marker.path) {
                            try FileManager.default.removeItem(at: marker)
                        }
                        try cover.write(to: directory.appendingPathComponent("cover.jpg"), options: .atomic)
                        try background.write(to: directory.appendingPathComponent("backdrop.jpg"), options: .atomic)
                        try identity.write(to: marker, atomically: true, encoding: .utf8)
                    } catch { /* Cache failure must never interrupt playback. */ }
                }
            }
            self.loadTask = nil
        }
    }

    nonisolated private static func identity(url: String, source: String?) -> String {
        (source ?? "") + "|" + url
    }

    /// The old player used blur 60 / saturation 1.25 / scale 1.4. Bake blur and
    /// saturation outside the UI thread; keep scale/crop in the existing layout.
    nonisolated private static func renderBackdrop(_ image: UIImage, targetSide: CGFloat) -> UIImage? {
        guard let cg = image.cgImage else { return nil }
        let input = CIImage(cgImage: cg)
        let radius = 60 * max(input.extent.width, input.extent.height) / max(targetSide, 1)
        let output = input.clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.25])
            .cropped(to: input.extent)
        let context = CIContext(options: [.cacheIntermediates: false])
        guard let rendered = context.createCGImage(output, from: input.extent) else { return nil }
        return UIImage(cgImage: rendered)
    }
}
