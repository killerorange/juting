import UIKit
import ImageIO
import CryptoKit

/// Coda ImageCache: local hit before HTTP, shared original bytes and size-aware decode.
final class CoverImageCache: @unchecked Sendable {
    static let shared = CoverImageCache()
    static let defaultUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X)"
    static let pixelTiers = [160, 320, 512, 576, 640, 1024, 1536]
    let session: URLSession
    private let responses: URLCache
    private let memory = NSCache<NSString, UIImage>()
    private let failures = NSCache<NSString, NSDate>()
    private let coordinator = CoverLoadCoordinator()
    private let workQueue = CoverImageWorkQueue()
    private let stateLock = NSLock()
    private var generation: UInt64 = 0
    private var memoryWarningToken: NSObjectProtocol?
    private let permitsPrefetch: @Sendable () -> Bool

    /// Tests use an isolated cache and URLProtocol; production retains existing budgets.
    init(configuration: URLSessionConfiguration = .default, responseCache: URLCache? = nil,
         permitsPrefetch: @escaping @Sendable () -> Bool = { CoverImagePrefetchPolicy.shared.allowsNetwork }) {
        responses = responseCache ?? URLCache(memoryCapacity: 2 * 1024 * 1024,
            diskCapacity: 100 * 1024 * 1024, diskPath: "CoverImages")
        self.permitsPrefetch = permitsPrefetch
        configuration.urlCache = responses
        configuration.requestCachePolicy = .returnCacheDataElseLoad
        configuration.timeoutIntervalForRequest = 15
        configuration.httpAdditionalHeaders = ["User-Agent": Self.defaultUserAgent]
        session = URLSession(configuration: configuration, delegate: CoverImageSessionDelegate(), delegateQueue: nil)
        memory.countLimit = 300
        memory.totalCostLimit = 64 * 1024 * 1024
        failures.countLimit = 128
        memoryWarningToken = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.memory.removeAllObjects() }
    }
    deinit {
        if let memoryWarningToken { NotificationCenter.default.removeObserver(memoryWarningToken) }
        session.invalidateAndCancel()
    }
    static func pixelLimit(for pixels: Double) -> Int {
        guard pixels.isFinite, pixels > 0 else { return 640 }
        return pixelTiers.first(where: { Double($0) >= pixels }) ?? 1536
    }
    static func makeRequest(for url: URL, source: String? = nil) -> URLRequest {
        var req = URLRequest(url: url)
        req.cachePolicy = .returnCacheDataElseLoad
        if url.scheme == "https", url.host?.lowercased() == "cdn.lizhi.fm" {
            req.setValue("TingYou/\(UpdateInfo.currentVersion)", forHTTPHeaderField: "User-Agent")
        }
        if let host = url.host, let referer = SourceRegistry.imageRefererFor(host: host, source: source) {
            req.setValue(referer, forHTTPHeaderField: "Referer")
        }
        return req
    }
    /// Effective request headers, rather than source labels, define sharing boundaries.
    static func requestIdentity(_ request: URLRequest) -> String {
        [request.url?.absoluteString ?? "", request.value(forHTTPHeaderField: "Referer") ?? "",
         request.value(forHTTPHeaderField: "User-Agent") ?? defaultUserAgent]
            .map { "\($0.utf8.count):\($0)" }.joined()
    }
    /// Private URLCache key only: NEVER sent. Preserve the complete original signed URL.
    static func localRequest(for request: URLRequest) -> URLRequest {
        let digest = SHA256.hash(data: Data(requestIdentity(request).utf8)).map { String(format: "%02x", $0) }.joined()
        var local = request
        local.url = URL(string: "https://cover-cache.invalid/" + digest)
        return local
    }
    private func memoryKey(_ identity: String, pixels: Int) -> NSString {
        (identity + "#pixels=\(pixels)") as NSString
    }
    /// Memory-only. Body lookups never inflate logical-demand statistics.
    func cached(for url: URL, source: String? = nil, pixelSize: Int = 640) -> UIImage? {
        cached(identity: Self.requestIdentity(Self.makeRequest(for: url, source: source)),
               pixels: Self.pixelLimit(for: Double(pixelSize)))
    }
    private func cached(identity: String, pixels: Int) -> UIImage? {
        for tier in Self.pixelTiers where tier >= pixels {
            if let hit = memory.object(forKey: memoryKey(identity, pixels: tier)) { return hit }
        }
        return nil
    }
    func cachedPreview(for url: URL, source: String? = nil, pixelSize: Int) -> UIImage? {
        if let hit = cached(for: url, source: source, pixelSize: pixelSize) { return hit }
        let identity = Self.requestIdentity(Self.makeRequest(for: url, source: source))
        for tier in Self.pixelTiers.reversed() where tier < pixelSize {
            if let hit = memory.object(forKey: memoryKey(identity, pixels: tier)) { return hit }
        }
        return nil
    }
    /// One logical demand, one retry budget; every size shares the compressed response.
    func image(for url: URL, source: String? = nil, pixelSize: Int = 640,
               priority: CoverLoadPriority = .visible, allowsNetwork: Bool = true) async -> UIImage? {
        let started = ProcessInfo.processInfo.systemUptime
        guard !Task.isCancelled, url.scheme?.lowercased() == "https",
              let host = url.host, PinnedDomainAllowlist.isAllowed(host) else { return nil }
        let request = Self.makeRequest(for: url, source: source)
        let identity = Self.requestIdentity(request)
        let pixels = Self.pixelLimit(for: Double(pixelSize))
        let hit = cached(identity: identity, pixels: pixels)
        if priority != .prefetch { CoverImageDiagnostics.shared.demand(memoryHit: hit != nil) }
        defer {
            if priority != .prefetch {
                CoverImageDiagnostics.shared.timing(.load, seconds: ProcessInfo.processInfo.systemUptime - started)
            }
        }
        if let hit { return hit }
        let epoch = currentGeneration()
        let key = identity + "#generation=\(epoch)"
        let payload: Data?
        if allowsNetwork {
            payload = await coordinator.data(key: key, priority: priority) { [self] ticket in
                await rawData(for: request, identity: identity, epoch: epoch, ticket: ticket)
            }
        } else {
            // Startup warmup must never join a job which can perform HTTP.
            payload = await localData(for: request, epoch: epoch, priority: .prefetch)
        }
        guard let payload, !Task.isCancelled, currentGeneration() == epoch else { return nil }
        if let hit = cached(identity: identity, pixels: pixels) { return hit }
        return await coordinator.decoded(key: key + "#pixels=\(pixels)") { [self] in
            if let hit = cached(identity: identity, pixels: pixels) { return hit }
            let result = try? await workQueue.run(priority: priority) { Self.downsample(payload, pixels: pixels) }
            guard !Task.isCancelled else { return nil }
            if let result {
                stateLock.withLock {
                    guard generation == epoch else { return }
                    memory.setObject(result, forKey: memoryKey(identity, pixels: pixels),
                        cost: (result.cgImage?.bytesPerRow ?? 0) * (result.cgImage?.height ?? 0))
                }
            } else {
                stateLock.withLock {
                    guard generation == epoch else { return }
                    responses.removeCachedResponse(for: Self.localRequest(for: request))
                    responses.removeCachedResponse(for: request)
                }
                rememberFailure(identity, seconds: 60, epoch: epoch)
            }
            return currentGeneration() == epoch ? result : nil
        }
    }
    private func currentGeneration() -> UInt64 { stateLock.withLock { generation } }
    private func localData(for request: URLRequest, epoch: UInt64, priority: CoverLoadPriority) async -> Data? {
        let started = ProcessInfo.processInfo.systemUptime
        defer { CoverImageDiagnostics.shared.timing(.localRead, seconds: ProcessInfo.processInfo.systemUptime - started) }
        return try? await workQueue.run(priority: priority) { [self] () -> Data? in
            guard currentGeneration() == epoch else { return nil }
            let local = Self.localRequest(for: request)
            var response = responses.cachedResponse(for: local)
            // Legacy URL-only entries are safe only without source-specific headers.
            if response == nil, request.value(forHTTPHeaderField: "Referer") == nil,
               request.value(forHTTPHeaderField: "User-Agent") == nil {
                response = responses.cachedResponse(for: request)
            }
            guard let response, (response.response as? HTTPURLResponse)
                .map({ (200..<300).contains($0.statusCode) }) ?? true else { return nil }
            guard CGImageSourceCreateWithData(response.data as CFData, nil) != nil else {
                stateLock.withLock {
                    guard generation == epoch else { return }
                    responses.removeCachedResponse(for: local)
                    responses.removeCachedResponse(for: request)
                }
                return nil
            }
            CoverImageDiagnostics.shared.localHit()
            return response.data
        }
    }
    private func rawData(for request: URLRequest, identity: String, epoch: UInt64,
                         ticket: CoverRequestTicket) async -> Data? {
        if let data = await localData(for: request, epoch: epoch, priority: ticket.priority) { return data }
        guard !Task.isCancelled, currentGeneration() == epoch else { return nil }
        if let until = failures.object(forKey: identity as NSString), until.timeIntervalSinceNow > 0 { return nil }
        for delay in [0.0, 0.6, 2.0] {
            if delay > 0 {
                do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return nil }
            }
            guard !Task.isCancelled, ticket.hasDemand, currentGeneration() == epoch,
                  ticket.priority != .prefetch || permitsPrefetch() else { return nil }
            let queued = ProcessInfo.processInfo.systemUptime
            do { try await coordinator.gate.acquire(ticket) } catch { return nil }
            CoverImageDiagnostics.shared.timing(.queue, seconds: ProcessInfo.processInfo.systemUptime - queued)
            guard !Task.isCancelled, ticket.hasDemand, currentGeneration() == epoch,
                  ticket.priority != .prefetch || permitsPrefetch() else {
                await coordinator.gate.release(ticket)
                return nil
            }
            var outgoing = request
            // Local cache was already checked off-thread. Do not let URLSession
            // resurrect an old URL-only entry with a different Referer context.
            outgoing.cachePolicy = .reloadIgnoringLocalCacheData
            if ticket.priority == .prefetch {
                outgoing.allowsConstrainedNetworkAccess = false
                outgoing.allowsExpensiveNetworkAccess = false
            }
            CoverImageDiagnostics.shared.networkAttempt()
            let result: Result<(Data, URLResponse), Error>
            do { result = .success(try await session.data(for: outgoing)) } catch { result = .failure(error) }
            await coordinator.gate.release(ticket)
            guard currentGeneration() == epoch else { return nil }
            switch result {
            case .success(let (data, response)):
                let status = (response as? HTTPURLResponse)?.statusCode ?? 200
                if (200..<300).contains(status) {
                    let valid = (try? await workQueue.run(priority: ticket.priority) {
                        CGImageSourceCreateWithData(data as CFData, nil) != nil
                    }) ?? false
                    if valid {
                        stateLock.withLock {
                            guard generation == epoch else { return }
                            // Automatic session stores are disabled; fence the sole writer.
                            responses.storeCachedResponse(CachedURLResponse(response: response, data: data),
                                for: Self.localRequest(for: request))
                            failures.removeObject(forKey: identity as NSString)
                        }
                        return data
                    }
                }
                guard status == 408 || status == 429 || status >= 500 else {
                    rememberFailure(identity, seconds: 60, epoch: epoch)
                    return nil
                }
            case .failure(let error):
                guard !Task.isCancelled else { return nil }
                guard RetryConfig.isConnectionError(error) else {
                    // A constrained/expensive-path refusal of speculative work
                    // must not suppress a subsequent explicit visible request.
                    if ticket.priority != .prefetch { rememberFailure(identity, seconds: 30, epoch: epoch) }
                    return nil
                }
                CoverImagePrefetchPolicy.shared.backOff()
            }
            ticket.markStopped()
            guard ticket.hasDemand else { return nil }
        }
        rememberFailure(identity, seconds: 10, epoch: epoch)
        CoverImagePrefetchPolicy.shared.backOff()
        return nil
    }
    private func rememberFailure(_ identity: String, seconds: Double, epoch: UInt64) {
        stateLock.withLock {
            guard generation == epoch else { return }
            failures.setObject(NSDate(timeIntervalSinceNow: seconds), forKey: identity as NSString)
        }
        CoverImageDiagnostics.shared.failure()
    }
    private static func downsample(_ data: Data, pixels: Int) -> UIImage? {
        let start = ProcessInfo.processInfo.systemUptime
        defer { CoverImageDiagnostics.shared.timing(.decode, seconds: ProcessInfo.processInfo.systemUptime - start) }
        guard let src = CGImageSourceCreateWithData(data as CFData,
            [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
    var diskUsage: Int { responses.currentDiskUsage }
    func clearAll() {
        stateLock.withLock {
            generation &+= 1
            memory.removeAllObjects()
            failures.removeAllObjects()
            responses.removeAllCachedResponses()
        }
        // Existing loads may finish but cannot refill either tier after the generation changes.
    }
}

/// Only covers use this wrapper. Forward existing certificate and allowlist checks unchanged.
final class CoverImageSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let pinning = PinningURLSessionDelegate()
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        pinning.urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    willCacheResponse proposedResponse: CachedURLResponse,
                    completionHandler: @escaping (CachedURLResponse?) -> Void) {
        completionHandler(nil)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        CoverImageDiagnostics.shared.collect(metrics)
    }
}
