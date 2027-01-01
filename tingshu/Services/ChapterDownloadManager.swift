import Foundation
import Observation

/// 自动下载后续章设置（设置页开关 + 数量，默认关、默认 5 章）。
enum AutoDownloadSettings {
    static let enabledKey = "auto_download_next"
    static let countKey = "auto_download_count"
    static let allowedCounts = [5, 10, 20]

    // fix5: legacy batch auto-download is retired. Keep keys for backup decoding.
    static var isEnabled: Bool { false }
    static var count: Int {
        let stored = UserDefaults.standard.integer(forKey: countKey)
        return allowedCounts.contains(stored) ? stored : 5
    }

    /// 自动下载队列范围：当前章之后 count 章（书尾截断），付费章不入队
    /// 且不向后补位。纯函数供自动测试与 PlaybackManager 共用，口径不变。
    static func queueItems(chapters: [Chapter], currentIndex: Int, count: Int)
        -> [(chapter: Chapter, position: Int)] {
        let start = currentIndex + 1
        let end = min(start + count, chapters.count)
        guard start < end else { return [] }
        return (start..<end)
            .filter { !chapters[$0].isPaid }
            .map { (chapter: chapters[$0], position: $0) }
    }
}

/// 橘听章节下载：文件存 App Documents/<书名>/第001集 标题.<ext>，
/// 开启文件共享后在「文件」App 里可见可播。顺序队列逐章下载，
/// 直链走 PlaybackRepository 同一链路，TLS 仍走域名白名单 delegate。
@Observable
@MainActor
final class ChapterDownloadManager {
    static let shared = ChapterDownloadManager()

    enum State: String, Codable {
        case pending, downloading, done, failed
    }

    struct Record: Codable, Identifiable, Equatable {
        let id: String            // src|albumId|chapterIdx
        let album: Album
        let chapterId: Int64
        let chapterIndex: Int     // 源原生章号（播放口径）
        let chapterTitle: String
        let position: Int         // 数组位置（0 基，文件命名集数）
        var relativePath: String? // Documents 下相对路径，完成后写入
        var state: State
        var progress: Double      // 0...1
        var fileSize: Int64
        var errorMessage: String?

        var chapter: Chapter {
            Chapter(chapterId: chapterId, index: chapterIndex,
                    title: chapterTitle, durationSec: nil)
        }
    }

    private(set) var records: [Record] = []
    /// 记录持久化/删文件等非单章错误，DownloadsScreen 顶部可见（不再 try? 静默吞）。
    private(set) var operationError: String?
    private var repository: PlaybackRepository?
    private var activeTask: URLSessionDownloadTask?
    private var activeId: String?
    private var activeToken: UUID?
    /// 在线播放闸门：当前章走网络流时暂停整章下载队列，避免与 AVPlayer
    /// 并发抢连接导致 -999；本地章/暂停/播完后由 PlaybackManager 打开。
    private var playbackGateClosed = false
    @ObservationIgnored private var networkRetries: [String: Int] = [:]
    private var networkRetryTasks: [String: Task<Void, Never>] = [:]
    var isWaitingForPlayback: Bool { playbackGateClosed }

    func statusText(for record: Record) -> String {
        switch record.state {
        case .done: return "已下载，可离线收听"
        case .failed: return record.errorMessage ?? "下载失败，点按重试"
        case .pending:
            if networkRetryTasks[record.id] != nil {
                return "网络不稳定，等待自动重试（\(networkRetries[record.id] ?? 1)/3）"
            }
            if playbackGateClosed && !gateBypassIds.contains(record.id) {
                return "等待在线播放结束，避免抢占播放网络"
            }
            let pending = records.filter { $0.state == .pending }
            let place = (pending.firstIndex { $0.id == record.id } ?? 0) + 1
            return "等待下载 · 队列第 \(place) 章"
        case .downloading:
            if playbackGateClosed && activeId == record.id && !gateBypassIds.contains(record.id) {
                return "下载已暂停，在线播放结束后继续"
            }
            return "正在下载 · \(Int(min(1, max(0, record.progress)) * 100))%"
        }
    }
    /// 手动文稿下载例外槽：用户点「生成文稿」的本章下载可低优先级与
    /// 在线流并发（单独一个槽，不占正常队列）；预缓存/自动下载/普通
    /// 下载仍受闸门约束，v1.0.8 防 -999 口径不变。
    private var gateBypassIds: Set<String> = []
    private var bypassTask: URLSessionDownloadTask?
    private var bypassId: String?
    private var bypassToken: UUID?
    private var delegate: DownloadDelegate?
    @ObservationIgnored private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 6 * 3600
        let d = DownloadDelegate(manager: self)
        delegate = d
        return URLSession(configuration: config, delegate: d, delegateQueue: nil)
    }()

    /// 已完成文件的线程安全索引，供 PlaybackManager（非主线程也可能调用）查离线文件。
    /// 静态 + nonisolated(unsafe) + 锁保护，整条查询链路不碰 MainActor。
    nonisolated(unsafe) private static let indexLock = NSLock()
    nonisolated(unsafe) private static var doneIndex: [String: String] = [:]

    private init() {
        loadRecords()
        rebuildIndex()
    }

    func setPlaybackGate(closed: Bool) {
        guard playbackGateClosed != closed else {
            if !closed { processNext() }
            return
        }
        playbackGateClosed = closed
        if closed {
            if let activeTask, let activeId, !gateBypassIds.contains(activeId) {
                activeTask.suspend()
            } else if activeTask == nil, let activeId,
                      !gateBypassIds.contains(activeId),
                      let i = records.firstIndex(where: { $0.id == activeId }),
                      records[i].state == .downloading {
                // 尚在解析直链、下载任务未创建：退回排队，旧解析结果回来后
                // 会因 activeId/token 已清而被丢弃，不会偷偷开下。
                records[i].state = .pending
                records[i].progress = 0
                self.activeId = nil
                activeToken = nil
                saveRecords()
            }
        } else {
            activeTask?.resume()
            processNext()
        }
    }

    /// The transcript coordinator owns only current/next exceptions. Revoking one
    /// never deletes the user's download record or a completed audio file.
    func retainTranscriptBypasses(keys: Set<String>) {
        for key in gateBypassIds.subtracting(keys) { revokeTranscriptBypass(key: key) }
    }

    func revokeTranscriptBypass(key: String) {
        guard gateBypassIds.remove(key) != nil else { return }
        if activeId == key, playbackGateClosed { activeTask?.suspend() }
        if bypassId == key {
            bypassTask?.cancel()
            bypassTask = nil
            bypassId = nil
            bypassToken = nil
            delegate?.invalidate(id: key)
            if let index = records.firstIndex(where: { $0.id == key }), records[index].state == .downloading {
                records[index].state = .pending
                records[index].progress = 0
            }
            saveRecords()
        }
        processNext()
    }

    func configure(repository: PlaybackRepository) {
        self.repository = repository
        processNext() // 重启后恢复上次未完成的队列
    }

    nonisolated static func key(src: String, albumId: Int64, chapterIdx: Int) -> String {
        "\(src)|\(albumId)|\(chapterIdx)"
    }

    func record(src: String, albumId: Int64, chapterIdx: Int) -> Record? {
        records.first { $0.id == Self.key(src: src, albumId: albumId, chapterIdx: chapterIdx) }
    }

    /// 离线文件（已下载完成且文件存在）——播放优先走它。静态入口，非主线程可调。
    nonisolated static func localFileURL(src: String, albumId: Int64, chapterIdx: Int) -> URL? {
        indexLock.lock()
        let rel = doneIndex[key(src: src, albumId: albumId, chapterIdx: chapterIdx)]
        indexLock.unlock()
        guard let rel, let url = validatedFileURL(relativePath: rel) else { return nil }
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// priority：插队到待下载最前（手动文稿生成）。gateBypass：手动文稿
    /// 下载低优先级并发例外（见 gateBypassIds 说明），其余调用不传。
    func enqueue(album: Album, chapter: Chapter, position: Int,
                 priority: Bool = false, gateBypass: Bool = false) {
        let id = Self.key(src: album.source, albumId: album.albumId, chapterIdx: chapter.index)
        if gateBypass { gateBypassIds.insert(id) }
        if gateBypass, activeId == id {
            // It may already occupy the ordinary lane, suspended by online playback.
            // Promote that same task; do not create a duplicate download or wait forever.
            activeTask?.priority = URLSessionTask.lowPriority
            activeTask?.resume()
        }
        if let i = records.firstIndex(where: { $0.id == id }) {
            guard records[i].state == .failed else {
                if priority { moveToPendingFront(id: id) }
                saveRecords()
                processNext()
                return
            }
            networkRetries[id] = nil
            records[i].state = .pending
            records[i].progress = 0
            records[i].errorMessage = nil
        } else {
            records.append(Record(
                id: id, album: album, chapterId: chapter.chapterId,
                chapterIndex: chapter.index, chapterTitle: chapter.title,
                position: position, relativePath: nil, state: .pending,
                progress: 0, fileSize: 0, errorMessage: nil))
        }
        // 入队即建书名文件夹：文件 App 里立刻能找到橘听/书名位置，
        // 不必等首章下载完成文件夹才出现（用户反馈找不到）。
        do {
            try FileManager.default.createDirectory(
                at: Self.bookFolder(album: album), withIntermediateDirectories: true)
        } catch {
            if let i = records.firstIndex(where: { $0.id == id }) {
                records[i].state = .failed
                records[i].errorMessage = "创建下载文件夹失败，请重试"
            }
        }
        if priority { moveToPendingFront(id: id) }
        saveRecords()
        processNext()
    }

    /// 把待下载记录移到待下载队列最前（已在下载/已完成不动）。
    private func moveToPendingFront(id: String) {
        guard let i = records.firstIndex(where: { $0.id == id }),
              records[i].state == .pending,
              let firstPending = records.firstIndex(
                where: { $0.state == .pending }),
              i > firstPending else { return }
        let record = records.remove(at: i)
        records.insert(record, at: firstPending)
    }

    func enqueueBatch(album: Album, chapters: [(chapter: Chapter, position: Int)]) {
        for item in chapters {
            enqueue(album: album, chapter: item.chapter, position: item.position)
        }
    }

    func retry(id: String) {
        guard let i = records.firstIndex(where: { $0.id == id }),
              records[i].state == .failed else { return }
        networkRetryTasks.removeValue(forKey: id)?.cancel()
        networkRetries[id] = nil
        records[i].state = .pending
        records[i].progress = 0
        records[i].errorMessage = nil
        saveRecords()
        processNext()
    }

    func delete(id: String) {
        networkRetryTasks.removeValue(forKey: id)?.cancel()
        networkRetries[id] = nil
        if activeId == id {
            activeTask?.cancel()
            activeTask = nil
            activeId = nil
            activeToken = nil
        }
        if bypassId == id {
            bypassTask?.cancel()
            bypassTask = nil
            bypassId = nil
            bypassToken = nil
        }
        gateBypassIds.remove(id)
        delegate?.invalidate(id: id) // 旧回调迟到也不得再落盘/误伤重下记录
        guard let i = records.firstIndex(where: { $0.id == id }) else { return }
        if let rel = records[i].relativePath,
           let url = Self.validatedFileURL(relativePath: rel),
           FileManager.default.fileExists(atPath: url.path) {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                operationError = "删除下载文件失败，请重试"
                processNext() // 刚取消的活跃任务不堵队列
                return // 文件没删掉就保留记录，不假装已删
            }
            Self.removeFolderIfEmpty(url.deletingLastPathComponent())
        }
        if operationError == "删除下载文件失败，请重试" { operationError = nil }
        records.remove(at: i)
        rebuildIndex()
        saveRecords()
        // 删下载连带删文稿并取消生成（文稿与本地音频绑定）。
        ChapterTranscriptManager.shared.deleteTranscript(key: id)
        processNext()
    }

    /// 空目录清理 best-effort：失败不影响主流程，文件 App 里至多留个空壳。
    nonisolated private static func removeFolderIfEmpty(_ folder: URL) {
        // 只清 Documents 的直接子目录，绝不误删 Documents 本身或外部路径
        guard folder.deletingLastPathComponent().standardizedFileURL.path
                == documentsDirectory.standardizedFileURL.path else { return }
        if let contents = try? FileManager.default.contentsOfDirectory(atPath: folder.path),
           contents.isEmpty {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// 批量删除：正在下载的先取消任务，文件与记录一并删，
    /// 涉及的书名文件夹删空后清理，最后只推进一次队列。
    func delete(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        if let activeId, ids.contains(activeId) {
            activeTask?.cancel()
            activeTask = nil
            self.activeId = nil
            activeToken = nil
        }
        if let bypassId, ids.contains(bypassId) {
            bypassTask?.cancel()
            bypassTask = nil
            self.bypassId = nil
            bypassToken = nil
        }
        gateBypassIds.subtract(ids)
        for id in ids {
            delegate?.invalidate(id: id)
            networkRetryTasks.removeValue(forKey: id)?.cancel()
            networkRetries[id] = nil
        }
        var folders: Set<URL> = []
        var failedIds: Set<String> = []
        for record in records where ids.contains(record.id) {
            if let rel = record.relativePath,
               let url = Self.validatedFileURL(relativePath: rel) {
                if FileManager.default.fileExists(atPath: url.path) {
                    do {
                        try FileManager.default.removeItem(at: url)
                    } catch {
                        failedIds.insert(record.id) // 删不掉的保留记录
                        continue
                    }
                }
                folders.insert(url.deletingLastPathComponent())
            } else {
                folders.insert(Self.bookFolder(album: record.album))
            }
        }
        operationError = failedIds.isEmpty
            ? nil : "有 \(failedIds.count) 章文件删除失败，请重试"
        records.removeAll { ids.contains($0.id) && !failedIds.contains($0.id) }
        for id in ids where !failedIds.contains(id) {
            ChapterTranscriptManager.shared.deleteTranscript(key: id)
        }
        for folder in folders { Self.removeFolderIfEmpty(folder) }
        rebuildIndex()
        saveRecords()
        processNext()
    }

    // MARK: - 队列

    private func processNext() {
        guard repository != nil else { return }
        // 正常槽：闸门开时按队列顺序逐章下载（口径不变）。
        if !playbackGateClosed, activeTask == nil, activeId == nil,
           let i = records.firstIndex(where: { $0.state == .pending && networkRetryTasks[$0.id] == nil }) {
            startDownload(at: i, isBypass: false)
        }
        // 例外槽：手动文稿下载低优先级并发，闸门关/正常槽被占也能跑，
        // 一次只跑一章，不与预缓存/自动下载叠加。
        if bypassTask == nil, bypassId == nil,
           let i = records.firstIndex(where: {
               $0.state == .pending && networkRetryTasks[$0.id] == nil && gateBypassIds.contains($0.id)
           }) {
            startDownload(at: i, isBypass: true)
        }
    }

    private func startDownload(at i: Int, isBypass: Bool) {
        records[i].state = .downloading
        records[i].progress = 0
        saveRecords()
        let record = records[i]
        let token = UUID()
        if isBypass {
            bypassId = record.id
            bypassToken = token
        } else {
            activeId = record.id
            activeToken = token
        }
        Task { @MainActor in
            do {
                guard let repository else { throw URLError(.unknown) }
                let urlString = try await repository.getPlayUrl(
                    src: record.album.source, albumId: record.album.albumId,
                    chapterIdx: record.chapterIndex, detailPath: record.album.detailPath)
                guard let url = URL(string: urlString) else { throw URLError(.badURL) }
                let slotMatches = isBypass
                    ? (bypassId == record.id && bypassToken == token)
                    : (activeId == record.id && activeToken == token)
                guard slotMatches,
                      isBypass || !playbackGateClosed || gateBypassIds.contains(record.id) else {
                    // 已被删除/重下/在线播放闸门关闭：退回排队等闸门开。
                    if slotMatches, !isBypass,
                       let j = records.firstIndex(where: { $0.id == record.id }),
                       records[j].state == .downloading {
                        records[j].state = .pending
                        records[j].progress = 0
                        activeId = nil
                        activeToken = nil
                        saveRecords()
                    }
                    return
                }
                let task = session.downloadTask(with: url)
                if isBypass || gateBypassIds.contains(record.id) {
                    task.priority = URLSessionTask.lowPriority
                }
                if isBypass {
                    // 低优先级：播放流优先占带宽，文稿下载慢慢下不抢流。
                    task.priority = URLSessionTask.lowPriority
                    bypassTask = task
                } else {
                    activeTask = task
                }
                // 注册时传记录快照：完成回调在 URLSession 线程同步算目标路径并落盘，
                // 不再 semaphore 等 MainActor（主线程忙时可能长时间阻塞回调线程）。
                delegate?.register(taskIdentifier: task.taskIdentifier, id: record.id,
                                   token: token, album: record.album,
                                   position: record.position,
                                   chapterTitle: record.chapterTitle)
                task.resume()
            } catch {
                finish(id: record.id, token: token,
                       errorMessage: UserFacingNetworkError.message(for: error),
                       retryable: RetryConfig.isConnectionError(error) || error is ConnectionRetryExhaustedError)
            }
        }
    }

    fileprivate func updateProgress(id: String, token: UUID, fraction: Double) {
        guard fraction.isFinite else { return }
        guard (activeId == id && activeToken == token)
                || (bypassId == id && bypassToken == token),
              let i = records.firstIndex(where: { $0.id == id }) else { return }
        // 节流：didWriteData 回调很密，records 每次变更都会牵连详情页章节表与
        // 下载整页重绘；进度变化不足 2% 不写（完成态由 finish 置 1）。
        guard fraction >= 1 || abs(fraction - records[i].progress) >= 0.02 else { return }
        records[i].progress = min(1, max(0, fraction))
    }

    fileprivate func finish(id: String, token: UUID, fileURL: URL? = nil,
                            errorMessage: String? = nil, retryable: Bool = false) {
        // 旧 attempt 的迟到回调（删后立刻重下同章）不得误伤新记录
        guard activeToken == token || bypassToken == token else {
            // 回调线程已落盘但记录已被删/重下：清掉孤儿文件，
            // 除非新记录已完成且正用同一路径。
            if let fileURL, let rel = Self.relativePath(of: fileURL),
               !records.contains(where: { $0.state == .done && $0.relativePath == rel }) {
                try? FileManager.default.removeItem(at: fileURL)
                Self.removeFolderIfEmpty(fileURL.deletingLastPathComponent())
            }
            return
        }
        if activeId == id, activeToken == token {
            activeTask = nil
            activeId = nil
            activeToken = nil
        }
        if bypassId == id, bypassToken == token {
            bypassTask = nil
            bypassId = nil
            bypassToken = nil
        }
        let attempts = networkRetries[id] ?? 0
        let willRetry = fileURL == nil && retryable && attempts < 3
        if !willRetry { gateBypassIds.remove(id) }
        guard let i = records.firstIndex(where: { $0.id == id }) else {
            processNext()
            return
        }
        if let fileURL, let rel = Self.relativePath(of: fileURL) {
            records[i].state = .done
            records[i].progress = 1
            records[i].relativePath = rel
            records[i].fileSize = (try? FileManager.default
                .attributesOfItem(atPath: fileURL.path)[.size] as? Int64) ?? 0
            records[i].errorMessage = nil
            networkRetries[id] = nil
        } else {
            // 用户主动删除触发的取消不算失败（记录已不在上面就返回了）
            records[i].state = willRetry ? .pending : .failed
            records[i].errorMessage = (errorMessage ?? "保存下载文件失败，请重试")
                + (retryable && !willRetry ? "（已自动重试 3 次）" : "")
            if willRetry {
                // Coda DownloadManager.fail: bounded 1/2/4 second network backoff.
                networkRetries[id] = attempts + 1
                let delays = [1, 2, 4]
                networkRetryTasks[id] = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(delays[attempts])) } catch { return }
                    guard !Task.isCancelled, let self else { return }
                    self.networkRetryTasks[id] = nil
                    guard self.records.contains(where: { $0.id == id && $0.state == .pending }) else { return }
                    self.processNext()
                }
            }
        }
        rebuildIndex()
        saveRecords()
        processNext()
        if records[i].state == .done {
            // 已下载章自动生成文稿（串行队列，未授权不弹窗）。
            let record = records[i]
            ChapterTranscriptManager.shared.downloadDidFinish(
                album: record.album, chapter: record.chapter,
                position: record.position)
        }
    }

    /// 目标路径纯函数：只依赖注册时快照，任意线程可算，不碰 MainActor 状态。
    nonisolated static func destinationURL(album: Album, position: Int,
                                           chapterTitle: String,
                                           suggestedExtension ext: String) -> URL {
        let name = String(format: "第%03d集 %@", position + 1, sanitized(chapterTitle))
        return bookFolder(album: album)
            .appendingPathComponent(name).appendingPathExtension(ext)
    }

    // MARK: - 持久化

    /// 书名文件夹（带 albumId 防同名专辑路径碰撞覆盖）。
    nonisolated static func bookFolder(album: Album) -> URL {
        documentsDirectory.appendingPathComponent(
            sanitized(album.title) + " (\(album.albumId))", isDirectory: true)
    }

    nonisolated private static var documentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    private static func recordsFileURL() throws -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("juting-downloads.json")
    }

    private func loadRecords() {
        let url: URL
        do {
            url = try Self.recordsFileURL()
        } catch {
            operationError = "下载记录目录创建失败"
            return
        }
        guard FileManager.default.fileExists(atPath: url.path) else { return } // 首次启动无记录
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([Record].self, from: data) else {
            operationError = "下载记录读取失败，已下载文件不受影响"
            return
        }
        // 上次退出时未完成的回到待下载/失败态，不假装在下
        records = decoded.map { r in
            var r = r
            if r.state == .downloading { r.state = .pending; r.progress = 0 }
            if let rel = r.relativePath {
                if let valid = Self.validatedRelativePath(rel) {
                    r.relativePath = valid
                } else {
                    // 路径越界/损坏的记录不信任：清路径，已完成态降为失败待重下
                    r.relativePath = nil
                    if r.state == .done {
                        r.state = .failed
                        r.errorMessage = "下载记录路径异常，请重新下载"
                    }
                }
            }
            if r.state == .done {
                let exists = r.relativePath
                    .flatMap { Self.validatedFileURL(relativePath: $0) }
                    .map { FileManager.default.fileExists(atPath: $0.path) } ?? false
                if !exists {
                    r.state = .failed
                    r.errorMessage = "文件已不存在，请重新下载"
                }
            }
            return r
        }
    }

    private func saveRecords() {
        do {
            let data = try JSONEncoder().encode(records)
            try data.write(to: Self.recordsFileURL(), options: .atomic)
            if operationError == "下载记录保存失败，重启后可能丢失" {
                operationError = nil
            }
        } catch {
            operationError = "下载记录保存失败，重启后可能丢失"
        }
    }

    private func rebuildIndex() {
        var index: [String: String] = [:]
        for r in records where r.state == .done {
            if let rel = r.relativePath,
               let valid = Self.validatedRelativePath(rel) { index[r.id] = valid }
        }
        Self.indexLock.lock()
        Self.doneIndex = index
        Self.indexLock.unlock()
    }

    /// Documents 内文件的相对路径；不在 Documents 内返回 nil（不兜底猜文件名）。
    nonisolated private static func relativePath(of url: URL) -> String? {
        let base = documentsDirectory.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(base + "/") else { return nil }
        return validatedRelativePath(String(path.dropFirst(base.count + 1)))
    }

    /// relativePath 边界校验：拒绝空、绝对路径、.. 越界；标准化后必须仍在
    /// Documents 内。记录文件被篡改/损坏时不让播放、删除触碰沙盒外路径。
    nonisolated static func validatedRelativePath(_ rel: String) -> String? {
        let trimmed = rel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/") else { return nil }
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        guard !components.isEmpty,
              !components.contains(".."),
              !components.contains(where: { $0.contains("\\") }) else { return nil }
        let normalized = components.filter { $0 != "." }.joined(separator: "/")
        guard !normalized.isEmpty else { return nil }
        let url = documentsDirectory.appendingPathComponent(normalized).standardizedFileURL
        let base = documentsDirectory.standardizedFileURL.path
        guard url.path.hasPrefix(base + "/") else { return nil }
        return normalized
    }

    nonisolated static func validatedFileURL(relativePath rel: String) -> URL? {
        validatedRelativePath(rel).map {
            documentsDirectory.appendingPathComponent($0)
        }
    }

    nonisolated static func sanitized(_ name: String) -> String {
        let cleaned = name
            .replacingOccurrences(of: "[/\\\\:*?\"<>|]", with: " ",
                                  options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "未命名" : String(cleaned.prefix(80))
    }
}

/// 组合域名白名单 delegate（fail-closed 不放宽），只补下载回调。
/// 回调按 taskIdentifier 查 record id——取消旧任务的迟到回调不会误伤新任务。
private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate {
    private weak var manager: ChapterDownloadManager?
    private let pinning = PinningURLSessionDelegate()
    private let lock = NSLock()
    /// 注册表含记录快照：完成回调无需回 MainActor 即可算目标路径。
    private struct Entry {
        let id: String
        let token: UUID
        let album: Album
        let position: Int
        let chapterTitle: String
    }
    private var entryByTask: [Int: Entry] = [:]

    init(manager: ChapterDownloadManager) {
        self.manager = manager
        super.init()
    }

    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        pinning.urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    func register(taskIdentifier: Int, id: String, token: UUID,
                  album: Album, position: Int, chapterTitle: String) {
        lock.lock()
        entryByTask[taskIdentifier] = Entry(id: id, token: token, album: album,
                                            position: position, chapterTitle: chapterTitle)
        lock.unlock()
    }

    /// 删除记录时注销其任务：迟到回调查不到注册直接丢弃，不落盘、不误伤重下。
    func invalidate(id: String) {
        lock.lock()
        entryByTask = entryByTask.filter { $0.value.id != id }
        lock.unlock()
    }

    private func entry(for task: URLSessionTask) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        return entryByTask[task.taskIdentifier]
    }

    private func unregister(_ task: URLSessionTask) {
        lock.lock(); entryByTask.removeValue(forKey: task.taskIdentifier); lock.unlock()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0, let entry = entry(for: downloadTask) else { return }
        let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        Task { @MainActor [weak manager] in
            manager?.updateProgress(id: entry.id, token: entry.token, fraction: fraction)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let entry = entry(for: downloadTask) else { return }
        unregister(downloadTask)
        let id = entry.id, token = entry.token
        // HTTP 错误页不能当音频落盘标已下载
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            Task { @MainActor [weak manager] in
                manager?.finish(id: id, token: token,
                                errorMessage: "下载失败（服务器 \(http.statusCode)），请重试")
            }
            return
        }
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? Int64) ?? 0
        guard fileSize > 0 else {
            Task { @MainActor [weak manager] in
                manager?.finish(id: id, token: token,
                                errorMessage: "下载文件为空，请重试")
            }
            return
        }
        // 必须在回调返回前同步挪走临时文件（返回后系统回收）。
        // 目标路径由注册快照纯函数计算，建目录+move 全在本回调线程完成，
        // 不等待 MainActor；记录状态更新再异步回主线程，token 防旧回调。
        let ext = Self.audioExtension(from: downloadTask.response?.url)
        let dest = ChapterDownloadManager.destinationURL(
            album: entry.album, position: entry.position,
            chapterTitle: entry.chapterTitle, suggestedExtension: ext)
        var moved: URL?
        var errorMessage: String?
        do {
            try FileManager.default.createDirectory(
                at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.moveItem(at: location, to: dest)
            moved = dest
        } catch {
            errorMessage = "保存下载文件失败，请重试"
        }
        Task { @MainActor [weak manager] in
            manager?.finish(id: id, token: token, fileURL: moved,
                            errorMessage: errorMessage)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        guard let error, let entry = entry(for: task) else { return }
        unregister(task)
        // 用户删除触发的取消：记录已删且注册已 invalidate，通常走不到这里；
        // 走到也由 finish 的 token 校验兜底。
        let message = UserFacingNetworkError.message(for: error)
        Task { @MainActor [weak manager] in
            manager?.finish(id: entry.id, token: entry.token, errorMessage: message,
                            retryable: RetryConfig.isConnectionError(error))
        }
    }

    private static func audioExtension(from url: URL?) -> String {
        let ext = url?.pathExtension.lowercased() ?? ""
        return ["mp3", "m4a", "aac", "mp4", "wav", "flac", "ogg"].contains(ext) ? ext : "m4a"
    }
}

