import SwiftUI
import UIKit

/// 橘听资料卡签名默认值与持久化键，设置页和分享图共用，避免文案漂移。
enum ProfileSignature {
    static let storageKey = "profile_signature"
    static let defaultText = "让听书回到你喜欢的样子"
}

/// 橘听资料卡头像：自定义图片存 App 沙盒 Application Support，
/// 重启保留；未设置时显示默认橙色耳机。
@MainActor
@Observable
final class ProfileAvatarStore {
    static let shared = ProfileAvatarStore()

    private(set) var image: UIImage?

    @ObservationIgnored
    private let directoryURL: URL

    @ObservationIgnored
    private var fileURL: URL {
        directoryURL.appendingPathComponent("profile-avatar.jpg")
    }

    var hasCustomAvatar: Bool { image != nil }

    init(directoryURL: URL? = nil) {
        if let directoryURL {
            self.directoryURL = directoryURL
        } else {
            let support = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            )[0]
            self.directoryURL = support.appendingPathComponent(
                "ProfileAvatar",
                isDirectory: true
            )
        }
        if let data = try? Data(contentsOf: fileURL) {
            image = UIImage(data: data)
        }
    }

    /// 将相册原图居中裁成正方形、缩至最长边 512px 后以 JPEG 保存。
    @discardableResult
    func save(imageData: Data) -> Bool {
        guard let processedData = Self.processedJPEGData(from: imageData),
              let processedImage = UIImage(data: processedData) else {
            return false
        }

        do {
            try FileManager.default.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true
            )
            try processedData.write(to: fileURL, options: .atomic)
            image = processedImage
            return true
        } catch {
            return false
        }
    }

    /// 数据备份导出：自定义头像 JPEG 原始数据，无自定义时 nil。
    func exportData() -> Data? {
        guard hasCustomAvatar else { return nil }
        return try? Data(contentsOf: fileURL)
    }

    /// 删除自定义头像，恢复默认橙色耳机。
    func reset() {
        try? FileManager.default.removeItem(at: fileURL)
        image = nil
    }

    static func processedJPEGData(from data: Data) -> Data? {
        guard let source = UIImage(data: data),
              source.size.width > 0,
              source.size.height > 0 else {
            return nil
        }

        let shortestSide = min(source.size.width, source.size.height)
        let targetSide = max(1, min(512, floor(shortestSide)))
        let targetSize = CGSize(width: targetSide, height: targetSide)
        let scale = max(
            targetSide / source.size.width,
            targetSide / source.size.height
        )
        let drawnSize = CGSize(
            width: source.size.width * scale,
            height: source.size.height * scale
        )
        let drawnRect = CGRect(
            x: (targetSide - drawnSize.width) / 2,
            y: (targetSide - drawnSize.height) / 2,
            width: drawnSize.width,
            height: drawnSize.height
        )

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let rendered = renderer.image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: targetSize))
            source.draw(in: drawnRect)
        }
        return rendered.jpegData(compressionQuality: 0.85)
    }
}

/// 圆形资料卡头像。自定义图片优先；无自定义时为橙色耳机默认图。
struct ProfileAvatarView: View {
    let image: UIImage?
    var size: CGFloat = 84

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color.orange.opacity(0.12)
                    Image(systemName: "headphones")
                        .font(.system(size: size * 0.52, weight: .medium))
                        .foregroundStyle(Color.orange)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay {
            Circle()
                .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
        }
    }
}
