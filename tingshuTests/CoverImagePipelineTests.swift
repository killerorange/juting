import XCTest
import UIKit
@testable import tingshu

/// Synthetic URLProtocol responses only: never contact a cover host in these tests.
@MainActor
final class CoverImagePipelineTests: XCTestCase {
    private func cache(_ responses: URLCache? = nil, permitsPrefetch: Bool = true) -> CoverImageCache {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CoverStubProtocol.self]
        return CoverImageCache(configuration: configuration,
            responseCache: responses ?? URLCache(memoryCapacity: 8 * 1024 * 1024, diskCapacity: 0, diskPath: nil),
            permitsPrefetch: { permitsPrefetch })
    }
    private func png() -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 1200), format: format).pngData { context in
            context.cgContext.setFillColor(UIColor.orange.cgColor)
            context.cgContext.fill(CGRect(x: 0, y: 0, width: 1200, height: 1200))
        }
    }
    private func stub(_ handler: @escaping @Sendable (CoverStubProtocol) -> Void) -> URL {
        let url = URL(string: "https://file.tingyou8.vip/fix10-tests/\(UUID().uuidString).png")!
        CoverStubProtocol.register(url, handler: handler)
        addTeardownBlock { CoverStubProtocol.remove(url) }
        return url
    }

    func testPixelTiersUsePhysicalPixelsAndDoNotUndersizeIPhoneGrid() {
        XCTAssertEqual(CoverImageCache.pixelLimit(for: 48 * 3), 160)
        XCTAssertEqual(CoverImageCache.pixelLimit(for: 72 * 3), 320)
        XCTAssertEqual(CoverImageCache.pixelLimit(for: 171 * 3), 576)
        XCTAssertEqual(CoverImageCache.pixelLimit(for: 167 * 3), 512)
        XCTAssertEqual(CoverImageCache.pixelLimit(for: 340 * 3), 1024)
        XCTAssertEqual(CoverImageCache.pixelLimit(for: .infinity), 640)
    }

    func testIdentityKeepsSignedURLAndSeparatesEffectiveReferer() throws {
        let url = try XCTUnwrap(URL(string: "https://file.tingyou8.vip/a.jpg?sign=a%2Bb&expires=123"))
        let original = CoverImageCache.makeRequest(for: url, source: SourceRegistry.TINGYOU)
        var alternate = original
        alternate.setValue("https://another.example/", forHTTPHeaderField: "Referer")
        XCTAssertEqual(original.url, url)
        XCTAssertNotEqual(CoverImageCache.requestIdentity(original), CoverImageCache.requestIdentity(alternate))
        XCTAssertNotEqual(CoverImageCache.localRequest(for: original).url, CoverImageCache.localRequest(for: alternate).url)
        XCTAssertEqual(CoverImageCache.localRequest(for: original).url?.host, "cover-cache.invalid")
        XCTAssertTrue(PinnedDomainAllowlist.isAllowed("file.tingyou8.vip"))
        XCTAssertFalse(PinnedDomainAllowlist.isAllowed("file.tingyou8.vip.evil.example"))
    }

    func testConcurrentSizesShareTransferAndUpgradeFromLocalBytes() async throws {
        let imageData = png(), starts = CoverTestBox(0), active = CoverTestBox<CoverStubProtocol?>(nil)
        let started = expectation(description: "one transfer started")
        let url = stub { protocolObject in
            starts.modify { $0 += 1 }
            active.modify { $0 = protocolObject }
            started.fulfill()
        }
        let store = cache()
        let small = Task { await store.image(for: url, pixelSize: 160) }
        let large = Task { await store.image(for: url, pixelSize: 1024) }
        await fulfillment(of: [started], timeout: 3)
        try XCTUnwrap(active.value).finish(imageData)
        let first = await small.value, second = await large.value
        XCTAssertNotNil(first)
        XCTAssertEqual(second?.cgImage?.width, 1024)
        XCTAssertEqual(starts.value, 1)
        let medium = await store.image(for: url, pixelSize: 320)
        XCTAssertNotNil(medium)
        XCTAssertEqual(starts.value, 1)
    }

    func testLocalHitCompletesWhileAllSixHTTPPermitsAreOccupied() async throws {
        let imageData = png(), active = CoverTestBox<[CoverStubProtocol]>([])
        let started = expectation(description: "six active transfers")
        started.expectedFulfillmentCount = 6
        let storeResponses = URLCache(memoryCapacity: 8 * 1024 * 1024, diskCapacity: 0, diskPath: nil)
        let store = cache(storeResponses)
        var tasks: [Task<UIImage?, Never>] = []
        for _ in 0..<6 {
            let url = stub { protocolObject in active.modify { $0.append(protocolObject) }; started.fulfill() }
            tasks.append(Task { await store.image(for: url, pixelSize: 160) })
        }
        defer {
            for protocolObject in active.value { protocolObject.finish(imageData) }
            for task in tasks { task.cancel() }
        }
        await fulfillment(of: [started], timeout: 3)
        let networkStarts = CoverTestBox(0)
        let cachedURL = stub { protocolObject in
            networkStarts.modify { $0 += 1 }
            protocolObject.finish(imageData)
        }
        let request = CoverImageCache.makeRequest(for: cachedURL)
        let response = try XCTUnwrap(HTTPURLResponse(url: cachedURL, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "image/png"]))
        storeResponses.storeCachedResponse(CachedURLResponse(response: response, data: imageData),
            for: CoverImageCache.localRequest(for: request))
        let done = expectation(description: "local image does not wait for the network gate")
        let local = Task {
            let image = await store.image(for: cachedURL, pixelSize: 160)
            done.fulfill()
            return image
        }
        await fulfillment(of: [done], timeout: 3)
        // Release blocked transfers even when a regression makes the assertion time out.
        for protocolObject in active.value { protocolObject.finish(imageData) }
        let image = await local.value
        XCTAssertNotNil(image)
        XCTAssertEqual(networkStarts.value, 0)
        for task in tasks { _ = await task.value }
    }

    func testCancelledLastWaiterDoesNotRemoveLiveTransfer() async throws {
        let imageData = png(), active = CoverTestBox<CoverStubProtocol?>(nil), starts = CoverTestBox(0)
        let started = expectation(description: "transfer started")
        let url = stub { protocolObject in
            active.modify { $0 = protocolObject }; starts.modify { $0 += 1 }; started.fulfill()
        }
        let store = cache()
        let first = Task { await store.image(for: url, pixelSize: 160) }
        await fulfillment(of: [started], timeout: 3)
        first.cancel()
        let second = Task { await store.image(for: url, pixelSize: 160) }
        try XCTUnwrap(active.value).finish(imageData)
        let image = await second.value
        _ = await first.value
        XCTAssertNotNil(image)
        XCTAssertEqual(starts.value, 1)
    }

    func testClearDuringTransferCannotRefillEitherTier() async throws {
        let imageData = png(), active = CoverTestBox<CoverStubProtocol?>(nil)
        let started = expectation(description: "old generation started")
        let url = stub { protocolObject in active.modify { $0 = protocolObject }; started.fulfill() }
        let responses = URLCache(memoryCapacity: 8 * 1024 * 1024, diskCapacity: 0, diskPath: nil)
        let store = cache(responses)
        let old = Task { await store.image(for: url, pixelSize: 160) }
        await fulfillment(of: [started], timeout: 3)
        store.clearAll()
        try XCTUnwrap(active.value).finish(imageData)
        let oldImage = await old.value
        XCTAssertNil(oldImage)
        XCTAssertNil(store.cached(for: url, pixelSize: 160))
        XCTAssertNil(responses.cachedResponse(for: CoverImageCache.localRequest(for: CoverImageCache.makeRequest(for: url))))
        CoverStubProtocol.register(url) { $0.finish(imageData) }
        let fresh = await store.image(for: url, pixelSize: 160)
        XCTAssertNotNil(fresh)
        XCTAssertNotNil(store.cached(for: url, pixelSize: 160))
    }

    func testLocalOnlyWarmupAndDeniedPrefetchNeverStartHTTP() async {
        let imageData = png(), starts = CoverTestBox(0)
        let url = stub { protocolObject in starts.modify { $0 += 1 }; protocolObject.finish(imageData) }
        let store = cache(permitsPrefetch: false)
        let warm = await store.image(for: url, pixelSize: 160, priority: .prefetch, allowsNetwork: false)
        let denied = await store.image(for: url, pixelSize: 160, priority: .prefetch)
        XCTAssertNil(warm)
        XCTAssertNil(denied)
        XCTAssertEqual(starts.value, 0)
        let visible = await store.image(for: url, pixelSize: 160)
        XCTAssertNotNil(visible)
        XCTAssertEqual(starts.value, 1)
    }

    func test404HasCooldownInsteadOfNineViewRetries() async {
        let starts = CoverTestBox(0)
        let url = stub { protocolObject in starts.modify { $0 += 1 }; protocolObject.finish(Data(), status: 404) }
        let store = cache()
        let first = await store.image(for: url)
        let second = await store.image(for: url)
        XCTAssertNil(first)
        XCTAssertNil(second)
        XCTAssertEqual(starts.value, 1)
    }

    func testTransientHTTPFailureUsesOneSharedThreeAttemptBudget() async {
        let starts = CoverTestBox(0), imageData = png()
        let url = stub { protocolObject in
            let count = starts.modify { value -> Int in value += 1; return value }
            protocolObject.finish(count < 3 ? Data() : imageData, status: count < 3 ? 503 : 200)
        }
        let image = await cache().image(for: url, pixelSize: 160)
        XCTAssertNotNil(image)
        XCTAssertEqual(starts.value, 3)
    }

    func testPrefetchWindowBoundsDirectionAndExcludesVisibleItems() {
        XCTAssertEqual(CoverPrefetchPlan.indices(count: 100, first: 20, last: 27, forward: true),
            Array(28...35) + Array((16...19).reversed()))
        XCTAssertEqual(CoverPrefetchPlan.indices(count: 100, first: 20, last: 27, forward: false),
            Array((12...19).reversed()) + Array(28...31))
        XCTAssertTrue(CoverPrefetchPlan.indices(count: 0, first: 0, last: 0, forward: true).isEmpty)
        XCTAssertTrue(CoverPrefetchPlan.indices(count: 10, first: 8, last: 9, forward: true).allSatisfy { $0 >= 0 && $0 < 8 })
        XCTAssertLessThanOrEqual(CoverPrefetchPlan.indices(count: 1000, first: 50, last: 100, forward: true).count, 24)
    }

    func testGateReservesForegroundCapacityAndPromotesWaitingPrefetch() async throws {
        let gate = CoverRequestGate(limit: 2, prefetchLimit: 1)
        let first = CoverRequestTicket(priority: .prefetch), second = CoverRequestTicket(priority: .prefetch)
        try await gate.acquire(first)
        let acquired = expectation(description: "promoted job can use the second total permit")
        let waiting = Task {
            try await gate.acquire(second)
            acquired.fulfill()
        }
        for _ in 0..<200 {
            if await gate.counts.waiting == 1 { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        let before = await gate.counts
        XCTAssertEqual(before.running, 1)
        XCTAssertEqual(before.prefetch, 1)
        XCTAssertEqual(before.waiting, 1)
        second.promote(.visible)
        await gate.promoted(second)
        await fulfillment(of: [acquired], timeout: 3)
        let after = await gate.counts
        XCTAssertEqual(after.running, 2)
        XCTAssertEqual(after.prefetch, 1)
        await gate.release(first)
        await gate.release(second)
        try await waiting.value
    }

    func testQueuedDecodeCancellationDoesNotRunItsWork() async throws {
        let queue = CoverImageWorkQueue(), release = DispatchSemaphore(value: 0), ran = CoverTestBox(false)
        let started = expectation(description: "both workers occupied")
        started.expectedFulfillmentCount = 2
        let blocks = (0..<2).map { _ in Task.detached {
            try await queue.run(priority: .visible) {
                started.fulfill()
                _ = release.wait(timeout: .now() + 5)
                return 1
            }
        } }
        defer { release.signal(); release.signal() }
        await fulfillment(of: [started], timeout: 3)
        let queued = Task.detached {
            try await queue.run(priority: .prefetch) { ran.modify { $0 = true }; return 2 }
        }
        queued.cancel()
        do { _ = try await queued.value; XCTFail("cancelled work should throw") }
        catch { XCTAssertTrue(error is CancellationError) }
        release.signal(); release.signal()
        for block in blocks { _ = try await block.value }
        XCTAssertFalse(ran.value)
    }
}

private final class CoverTestBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value
    init(_ value: Value) { storage = value }
    var value: Value { lock.withLock { storage } }
    @discardableResult func modify<T>(_ action: (inout Value) -> T) -> T { lock.withLock { action(&storage) } }
}

private final class CoverStubProtocol: URLProtocol, @unchecked Sendable {
    private static let handlers = CoverTestBox<[URL: @Sendable (CoverStubProtocol) -> Void]>([:])
    private let finished = CoverTestBox(false)
    static func register(_ url: URL, handler: @escaping @Sendable (CoverStubProtocol) -> Void) {
        handlers.modify { $0[url] = handler }
    }
    static func remove(_ url: URL) { handlers.modify { $0[url] = nil } }
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.path.hasPrefix("/fix10-tests/") == true
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, let handler = Self.handlers.value[url] else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        handler(self)
    }
    override func stopLoading() { finished.modify { $0 = true } }
    func finish(_ data: Data, status: Int = 200) {
        let first = finished.modify { value -> Bool in
            guard !value else { return false }; value = true; return true
        }
        guard first, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "image/png", "Cache-Control": "public, max-age=86400"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .allowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
