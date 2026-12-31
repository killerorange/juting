import UIKit
import XCTest
@testable import tingshu

final class ProfileAvatarTests: XCTestCase {

    @MainActor
    func testAvatarPersistsAndResets() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("profile-avatar-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = ProfileAvatarStore(directoryURL: directory)
        XCTAssertFalse(store.hasCustomAvatar)

        XCTAssertTrue(store.save(imageData: try makeImageData(width: 1200, height: 800)))
        XCTAssertTrue(store.hasCustomAvatar)
        XCTAssertEqual(store.image?.size.width, 512)
        XCTAssertEqual(store.image?.size.height, 512)

        let reloaded = ProfileAvatarStore(directoryURL: directory)
        XCTAssertTrue(reloaded.hasCustomAvatar, "重启重建 store 后应读到已保存头像")
        XCTAssertEqual(reloaded.image?.size.width, 512)

        reloaded.reset()
        XCTAssertFalse(reloaded.hasCustomAvatar)
        XCTAssertFalse(ProfileAvatarStore(directoryURL: directory).hasCustomAvatar)
    }

    @MainActor
    func testInvalidImageDataDoesNotSave() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("profile-avatar-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = ProfileAvatarStore(directoryURL: directory)
        XCTAssertFalse(store.save(imageData: Data("not an image".utf8)))
        XCTAssertFalse(store.hasCustomAvatar)
    }

    private func makeImageData(width: CGFloat, height: CGFloat) throws -> Data {
        let size = CGSize(width: width, height: height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.orange.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        return try XCTUnwrap(image.pngData())
    }
}
