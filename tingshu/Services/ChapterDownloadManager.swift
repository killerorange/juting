import Foundation
import Observation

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
    private var repository: PlaybackRepository?
    private var activeTask: URLSessionDownloadTask?
    private var activeId: String?
    private var activeToken: UUID?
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
        guard let rel else { return nil }
        let url = documentsDirectory.appendingPathComponent(rel)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func enqueue(album: Album, chapter: Chapter, position: Int) {
        let id = Self.key(src: album.source, albumId: album.albumId, chapterIdx: chapter.index)
        if let i = records.firstIndex(where: { $0.id == id }) {
            guard records[i].state == .failed else { return }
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
        try? FileManager.default.createDirectory(
            at: Self.bookFolder(album: album), withIntermediateDirectories: true)
        saveRecords()
        processNext()
    }

    func enqueueBatch(album: Album, chapters: [(chapter: Chapter, position: Int)]) {
        for item in chapters {
            enqueue(album: album, chapter: item.chapter, position: item.position)
        }
    }

    func retry(id: String) {
        guard let i = records.firstIndex(where: { $0.id == id }),
              records[i].state == .failed else { return }
        records[i].state = .pending
        records[i].progress = 0
        records[i].errorMessage = nil
        saveRecords()
        processNext()
    }

    func delete(id: String) {
        if activeId == id {
            activeTask?.cancel()
            activeTask = nil
            activeId = nil
            activeToken = nil
        }
        guard let i = records.firstIndex(where: { $0.id == id }) else { return }
        if let rel = records[i].relativePath {
            let url = Self.documentsDirectory.appendingPathComponent(rel)
            try? FileManager.default.removeItem(at: url)
            // 文件夹空了顺手删掉，文件 App 里不留空壳
            let folder = url.deletingLastPathComponent()
            if let contents = try? FileManager.default.contentsOfDirectory(atPath: folder.path),
               contents.isEmpty {
                try? FileManager.default.removeItem(at: folder)
            }
        }
        records.remove(at: i)
        rebuildIndex()
        saveRecords()
        processNext()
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
        var folders: Set<URL> = []
        for record in records where ids.contains(record.id) {
            if let rel = record.relativePath {
                let url = Self.documentsDirectory.appendingPathComponent(rel)
                try? FileManager.default.removeItem(at: url)
                folders.insert(url.deletingLastPathComponent())
            } else {
                folders.insert(Self.bookFolder(album: record.album))
            }
        }
        records.removeAll { ids.contains($0.id) }
        for folder in folders {
            if let contents = try? FileManager.default.contentsOfDirectory(atPath: folder.path),
               contents.isEmpty {
                try? FileManager.default.removeItem(at: folder)
            }
        }
        rebuildIndex()
        saveRecords()
        processNext()
    }

    // MARK: - 队列

    private func processNext() {
        guard activeTask == nil, activeId == nil, repository != nil,
              let i = records.firstIndex(where: { $0.state == .pending }) else { return }
        records[i].state = .downloading
        records[i].progress = 0
        saveRecords()
        let record = records[i]
        activeId = record.id
        let token = UUID()
        activeToken = token
        Task { @MainActor in
            do {
                guard let repository else { throw URLError(.unknown) }
                let urlString = try await repository.getPlayUrl(
                    src: record.album.source, albumId: record.album.albumId,
                    chapterIdx: record.chapterIndex, detailPath: record.album.detailPath)
                guard let url = URL(string: urlString) else { throw URLError(.badURL) }
                guard activeId == record.id, activeToken == token else { return } // 已被删除/重下
                let task = session.downloadTask(with: url)
                activeTask = task
                delegate?.register(taskIdentifier: task.taskIdentifier, id: record.id, token: token)
                task.resume()
            } catch {
                finish(id: record.id, token: token, error: error)
            }
        }
    }

    fileprivate func updateProgress(id: String, token: UUID, fraction: Double) {
        guard activeId == id, activeToken == token,
              let i = records.firstIndex(where: { $0.id == id }) else { return }
        // 节流：didWriteData 回调很密，records 每次变更都会牵连详情页章节表与
        // 我的下载整页重绘；进度变化不足 2% 不写（完成态由 finish 置 1）。
        guard fraction >= 1 || abs(fraction - records[i].progress) >= 0.02 else { return }
        records[i].progress = fraction
    }

    fileprivate func finish(id: String, token: UUID, fileURL: URL? = nil, error: Error? = nil) {
        // 旧 attempt 的迟到回调（删后立刻重下同章）不得误伤新记录
        guard activeToken == token else { return }
        if activeId == id {
            activeTask = nil
            activeId = nil
            activeToken = nil
        }
        guard let i = records.firstIndex(where: { $0.id == id }) else {
            processNext()
            return
        }
        if let fileURL {
            records[i].state = .done
            records[i].progress = 1
            records[i].relativePath = Self.relativePath(of: fileURL)
            records[i].fileSize = (try? FileManager.default
                .attributesOfItem(atPath: fileURL.path)[.size] as? Int64) ?? 0
            records[i].errorMessage = nil
        } else {
            // 用户主动删除触发的取消不算失败（记录已不在上面就返回了）
            records[i].state = .failed
            records[i].errorMessage = "下载失败，请重试"
        }
        rebuildIndex()
        saveRecords()
        processNext()
    }

    /// delegate 在临时文件被回收前同步调用：把文件挪到 Documents 目标位置。
    fileprivate func destinationURL(for id: String, token: UUID, suggestedExtension ext: String) -> URL? {
        guard activeId == id, activeToken == token,
              let record = records.first(where: { $0.id == id }) else { return nil }
        let folder = Self.bookFolder(album: record.album)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = String(format: "第%03d集 %@", record.position + 1,
                          Self.sanitized(record.chapterTitle))
        return folder.appendingPathComponent(name).appendingPathExtension(ext)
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

    private static var recordsFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("juting-downloads.json")
    }

    private func loadRecords() {
        guard let data = try? Data(contentsOf: Self.recordsFileURL),
              let decoded = try? JSONDecoder().decode([Record].self, from: data) else { return }
        // 上次退出时未完成的回到待下载/失败态，不假装在下
        records = decoded.map { r in
            var r = r
            if r.state == .downloading { r.state = .pending; r.progress = 0 }
            if r.state == .done, let rel = r.relativePath,
               !FileManager.default.fileExists(
                   atPath: Self.documentsDirectory.appendingPathComponent(rel).path) {
                r.state = .failed
                r.errorMessage = "文件已不存在，请重新下载"
            }
            return r
        }
    }

    private func saveRecords() {
        guard let data = try? JSONEncoder().encode(records) else { return }
        try? data.write(to: Self.recordsFileURL, options: .atomic)
    }

    private func rebuildIndex() {
        var index: [String: String] = [:]
        for r in records where r.state == .done {
            if let rel = r.relativePath { index[r.id] = rel }
        }
        Self.indexLock.lock()
        Self.doneIndex = index
        Self.indexLock.unlock()
    }

    private static func relativePath(of url: URL) -> String {
        let base = documentsDirectory.path
        return url.path.hasPrefix(base + "/")
            ? String(url.path.dropFirst(base.count + 1)) : url.lastPathComponent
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
    private var idByTask: [Int: (id: String, token: UUID)] = [:]

    init(manager: ChapterDownloadManager) {
        self.manager = manager
        super.init()
    }

    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        pinning.urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    func register(taskIdentifier: Int, id: String, token: UUID) {
        lock.lock(); idByTask[taskIdentifier] = (id, token); lock.unlock()
    }

    private func recordId(for task: URLSessionTask) -> (id: String, token: UUID)? {
        lock.lock(); defer { lock.unlock() }
        return idByTask[task.taskIdentifier]
    }

    private func unregister(_ task: URLSessionTask) {
        lock.lock(); idByTask.removeValue(forKey: task.taskIdentifier); lock.unlock()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0, let entry = recordId(for: downloadTask) else { return }
        let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        Task { @MainActor [weak manager] in
            manager?.updateProgress(id: entry.id, token: entry.token, fraction: fraction)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let entry = recordId(for: downloadTask) else { return }
        unregister(downloadTask)
        let id = entry.id, token = entry.token
        // HTTP 错误页不能当音频落盘标已下载
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            Task { @MainActor [weak manager] in
                manager?.finish(id: id, token: token, error: URLError(.badServerResponse))
            }
            return
        }
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? Int64) ?? 0
        guard fileSize > 0 else {
            Task { @MainActor [weak manager] in
                manager?.finish(id: id, token: token, error: URLError(.zeroByteResource))
            }
            return
        }
        // 必须在回调返回前同步挪走临时文件
        let ext = Self.audioExtension(from: downloadTask.response?.url)
        var moved: URL?
        var failure: Error?
        let semaphore = DispatchSemaphore(value: 0)
        Task { @MainActor [weak manager] in
            defer { semaphore.signal() }
            guard let manager,
                  let dest = manager.destinationURL(for: id, token: token, suggestedExtension: ext)
            else { return }
            do {
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: location, to: dest)
                moved = dest
            } catch {
                failure = error
            }
        }
        semaphore.wait()
        Task { @MainActor [weak manager] in
            manager?.finish(id: id, token: token, fileURL: moved, error: failure)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        guard let error, let entry = recordId(for: task) else { return }
        unregister(task)
        Task { @MainActor [weak manager] in
            manager?.finish(id: entry.id, token: entry.token, error: error)
        }
    }

    private static func audioExtension(from url: URL?) -> String {
        let ext = url?.pathExtension.lowercased() ?? ""
        return ["mp3", "m4a", "aac", "mp4", "wav", "flac", "ogg"].contains(ext) ? ext : "m4a"
    }
}

