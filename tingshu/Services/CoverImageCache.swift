import UIKit
import ImageIO

/// 封面图缓存与加载。
/// - 内存层 NSCache（缩小后的位图，按字节限额）+ 磁盘层 URLCache（100MB）；
/// - 会话挂与主 API 相同的 PinningURLSessionDelegate（锚点证书 + 域名白名单 fail-closed）；
/// - 同一 URL 只下载一次；同时最多 6 个请求，后请求的（正在看的）优先；
/// - 连接类失败自动重试；视图消失时只取消「还没发出去」的请求，
///   已经在下载的让它下完进缓存；
/// - 未引入任何第三方库。
final class CoverImageCache: @unchecked Sendable {
    static let shared = CoverImageCache()

    /// 内部会话（internal：单测断言其 delegate 为 PinningURLSessionDelegate）。
    let session: URLSession
    private let memory = NSCache<NSURL, UIImage>()
    private let loader = CoverLoader()
    private var memoryWarningToken: NSObjectProtocol?

    /// 解码后长边上限（像素）。网格约 350px、详情页 270px，600 足够且覆盖 iPad。
    private static let maxPixelSize = 600

    private init() {
        let config = URLSessionConfiguration.default
        // URLCache 单条超过容量 5% 不落盘：容量放大后大图也能缓存。
        config.urlCache = URLCache(
            memoryCapacity: 2 * 1024 * 1024,
            diskCapacity: 100 * 1024 * 1024,
            diskPath: "CoverImages"
        )
        // 封面基本不变：有缓存就直接用，不依赖服务器的缓存头做再验证。
        config.requestCachePolicy = .returnCacheDataElseLoad
        // 默认 60 秒太长，卡住的连接会一直占着名额。
        config.timeoutIntervalForRequest = 15
        config.httpAdditionalHeaders = ["User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X)"]
        session = URLSession(configuration: config, delegate: PinningURLSessionDelegate(), delegateQueue: nil)
        memory.countLimit = 300
        memory.totalCostLimit = 64 * 1024 * 1024
        memoryWarningToken = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.memory.removeAllObjects() }
    }

    deinit {
        if let memoryWarningToken { NotificationCenter.default.removeObserver(memoryWarningToken) }
    }

    /// 构建封面请求——防盗链图源带 Referer。
    static func makeRequest(for url: URL, source: String? = nil) -> URLRequest {
        var req = URLRequest(url: url)
        // 请求级策略会覆盖会话配置，这里需要显式指定。
        req.cachePolicy = .returnCacheDataElseLoad
        // 荔枝公开订阅封面对会话默认的浏览器标识返回 403。使用应用自身的名称和版本。
        if url.scheme == "https", url.host?.lowercased() == "cdn.lizhi.fm" {
            req.setValue("TingYou/\(UpdateInfo.currentVersion)", forHTTPHeaderField: "User-Agent")
        }
        if let host = url.host, let referer = SourceRegistry.imageRefererFor(host: host, source: source) {
            req.setValue(referer, forHTTPHeaderField: "Referer")
        }
        return req
    }

    /// 只查内存，同步返回——视图首帧直接显示，不闪占位图。
    func cached(for url: URL) -> UIImage? {
        memory.object(forKey: url as NSURL)
    }

    /// Startup-only warmup. Regular scrolling must use the memory/async path.
    func cachedIncludingDisk(for url: URL, source: String?) -> UIImage? {
        if let image = cached(for: url) { return image }
        let request = Self.makeRequest(for: url, source: source)
        guard let response = session.configuration.urlCache?.cachedResponse(for: request),
              let image = Self.downsample(response.data) else { return nil }
        memory.setObject(image, forKey: url as NSURL,
                         cost: (image.cgImage?.bytesPerRow ?? 0) * (image.cgImage?.height ?? 0))
        return image
    }

    /// 取图：内存 → URLCache（含磁盘）→ 网络。
    func image(for url: URL, source: String? = nil) async -> UIImage? {
        if let hit = cached(for: url) { return hit }
        return await loader.load(url) { [self] gate in
            await fetch(url, source: source, gate: gate)
        }
    }

    private func fetch(_ url: URL, source: String?, gate: CoverGate) async -> UIImage? {
        let request = Self.makeRequest(for: url, source: source)
        // 首次立即发；之后退避 0.6s、2s 再试。退避期间不占并发名额。
        for delay in [0.0, 0.6, 2.0] {
            if delay > 0 {
                do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
                catch { return nil }
            }
            do { try await gate.acquire() } catch { return nil }
            // 独立 Task：调用方取消不会中断已经发出的下载。
            let session = self.session
            let result = await Task { try await session.data(for: request) }.result
            await gate.release()

            switch result {
            case .success(let (data, response)):
                let status = (response as? HTTPURLResponse)?.statusCode ?? 200
                if (200..<300).contains(status), let image = Self.downsample(data) {
                    let cost = (image.cgImage?.bytesPerRow ?? 0) * (image.cgImage?.height ?? 0)
                    memory.setObject(image, forKey: url as NSURL, cost: cost)
                    return image
                }
                // 坏响应不能留在缓存里，否则以后一直读到它。
                session.configuration.urlCache?.removeCachedResponse(for: request)
                guard status == 408 || status == 429 || status >= 500 else { return nil }
            case .failure(let error):
                // 白名单 / 证书拒绝表现为 .cancelled，不属于连接类错误，不重试。
                guard RetryConfig.isConnectionError(error) else { return nil }
            }
        }
        return nil
    }

    /// 按显示尺寸解码，避免大图在主线程解码造成滚动卡顿。
    private static func downsample(_ data: Data) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    /// 清空缓存（设置页预留入口，当前版本未接 UI）。
    func clearAll() {
        memory.removeAllObjects()
        session.configuration.urlCache?.removeAllCachedResponses()
    }
}

/// 合并同一 URL 的请求；最后一个等待者离开时取消尚未发出的任务。
private actor CoverLoader {
    private struct Job {
        let id: UUID
        let task: Task<UIImage?, Never>
        var waiters: Int
    }

    private var jobs: [URL: Job] = [:]
    private let gate = CoverGate(limit: 6)

    func load(_ url: URL, work: @escaping @Sendable (CoverGate) async -> UIImage?) async -> UIImage? {
        let job: Job
        if var existing = jobs[url] {
            existing.waiters += 1
            jobs[url] = existing
            job = existing
        } else {
            let gate = self.gate
            job = Job(id: UUID(), task: Task.detached(priority: .userInitiated) { await work(gate) }, waiters: 1)
            jobs[url] = job
        }
        let image = await withTaskCancellationHandler {
            await job.task.value
        } onCancel: {
            Task { await self.leave(url, id: job.id) }
        }
        if jobs[url]?.id == job.id { jobs[url] = nil }
        return image
    }

    private func leave(_ url: URL, id: UUID) {
        guard var job = jobs[url], job.id == id else { return }
        job.waiters -= 1
        if job.waiters <= 0 {
            job.task.cancel()
            jobs[url] = nil
        } else {
            jobs[url] = job
        }
    }
}

/// 并发闸门，后进先出：刚滚到屏幕上的封面排在最前面。
private actor CoverGate {
    private let limit: Int
    private var running = 0
    private var queue: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    init(limit: Int) {
        self.limit = limit
    }

    func acquire() async throws {
        try Task.checkCancellation()
        if running < limit {
            running += 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    queue.append((id, continuation))
                }
            }
        } onCancel: {
            Task { await self.drop(id) }
        }
    }

    func release() {
        if let next = queue.popLast() {
            next.continuation.resume() // 名额直接交给下一个
        } else {
            running -= 1
        }
    }

    private func drop(_ id: UUID) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}
