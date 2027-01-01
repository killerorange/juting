import AVFoundation
import Foundation
import Speech
import NaturalLanguage

/// Task-local hints never leak from one book to another, including queued jobs.
enum TranscriptRecognitionContext {
    @TaskLocal static var phrases: [String] = []

    static func phrases(for album: Album, chapter: Chapter) -> [String] {
        let description = String((album.intro ?? "").prefix(12_000))
            .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        var candidates = [album.title, album.author, album.teller, chapter.title].compactMap { $0 }
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = description
        tagger.enumerateTags(in: description.startIndex..<description.endIndex, unit: .word,
            scheme: .nameType, options: [.omitWhitespace, .omitPunctuation, .joinNames]) { tag, range in
            if tag == .personalName || tag == .placeName || tag == .organizationName {
                candidates.append(String(description[range]))
            }
            return true
        }
        // Quoted names and book titles also cover fictional proper nouns that
        // the system's named-entity model may not know.
        if let pattern = try? NSRegularExpression(pattern: "[《「『“]([^》」』”]{2,20})[》」』”]") {
            let text = description as NSString
            for match in pattern.matches(in: description, range: NSRange(location: 0, length: text.length)) {
                candidates.append(text.substring(with: match.range(at: 1)))
            }
        }
        var seen = Set<String>()
        return Array(candidates.flatMap { raw in
            raw.components(separatedBy: CharacterSet(charactersIn: "|｜/·，,：:【】[]（）()《》"))
        }.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { (2...24).contains($0.count) && seen.insert($0).inserted }.prefix(64))
    }
}

/// Bound partial-result work before dispatching to the UI. Recognition results
/// can arrive faster than a long chapter can be regrouped into sentences.
final class TranscriptProgressGate: @unchecked Sendable {
    typealias Publish = @Sendable (Int, Double?, String, [TimedTranscriptText]?) -> Void
    private struct Snapshot {
        let revision: Int
        let progress: Double?
        let message: String
        let pieces: [TimedTranscriptText]?
    }
    private let lock = NSLock()
    private let interval: TimeInterval
    private let publish: Publish
    private var lastTime: TimeInterval = 0
    private var lastMessage = ""
    private var sequence = 0
    private var pending: Snapshot?
    private var scheduled: DispatchWorkItem?
    private var closed = false

    init(interval: TimeInterval = 0.25, publish: @escaping Publish) {
        self.interval = interval
        self.publish = publish
    }

    func submit(progress: Double?, message: String, pieces: [TimedTranscriptText]?) {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        sequence += 1
        // A status-only update must not erase the latest unshown text.
        let snapshot = Snapshot(revision: sequence, progress: progress,
            message: message, pieces: pieces ?? pending?.pieces)
        pending = snapshot
        let now = ProcessInfo.processInfo.systemUptime
        if message != lastMessage || now - lastTime >= interval || (progress ?? 0) >= 0.99 {
            scheduled?.cancel(); scheduled = nil; pending = nil
            lastTime = now; lastMessage = message
            lock.unlock()
            publish(snapshot.revision, snapshot.progress, snapshot.message, snapshot.pieces)
        } else {
            if scheduled == nil {
                let work = DispatchWorkItem { [weak self] in self?.flush() }
                scheduled = work
                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + max(0, interval - (now - lastTime)), execute: work)
            }
            lock.unlock()
        }
    }

    private func flush() {
        lock.lock()
        guard !closed, let snapshot = pending else { lock.unlock(); return }
        pending = nil; scheduled = nil
        lastTime = ProcessInfo.processInfo.systemUptime; lastMessage = snapshot.message
        lock.unlock()
        publish(snapshot.revision, snapshot.progress, snapshot.message, snapshot.pieces)
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        closed = true; pending = nil
        scheduled?.cancel(); scheduled = nil
    }
}

/// 连续文稿：打开文稿页自动生成当前章；当前章完成后下载并预生成紧邻下一章。
/// 下载使用既有低优先级文稿通道，一次一个；旧 N 章批量自动下载已停用。
/// 转写仍串行，当前章优先；已识别句子持续发布，词时间保留进缓存。
/// SpeechTranscriber 优先；不可用时带专名提示降级 DictationTranscriber / SFSpeech。
/// 缓存：Application Support/Transcripts；可选字符时间兼容旧句级 JSON。
struct TranscriptSentence: Codable, Equatable, Identifiable, Sendable {
    let id: Int
    let startMs: Int64
    let endMs: Int64
    let text: String
    /// Preserve the recognizer's existing word timing through sentence grouping.
    /// Optional for compatibility with build 26 sentence-only JSON caches.
    var characterTimings: [TranscriptCharacterTiming]? = nil
}

struct TranscriptDocument: Codable, Equatable, Sendable {
    var version: Int = 1
    // Optional so old JSON remains readable during automatic replacement.
    // Only a successful, fully finished recognition pass gets this revision.
    var pipelineRevision: Int? = nil
    static let currentPipelineRevision = 2
    var isCurrentPipeline: Bool { pipelineRevision == Self.currentPipelineRevision }
    let source: String
    let albumId: Int64
    let chapterIndex: Int
    let chapterId: Int64
    let chapterTitle: String
    /// 生成引擎标识：analyzer / sfspeech（展示与排障用）。
    let engine: String
    let createdAt: Int64
    let durationMs: Int64
    let sentences: [TranscriptSentence]

    var key: String {
        ChapterDownloadManager.key(src: source, albumId: albumId,
                                   chapterIdx: chapterIndex)
    }
}

/// 带时间戳的文本片段（引擎输出的统一形态，逐词/逐字/逐段均可）。
struct TimedTranscriptText: Equatable, Sendable {
    let text: String
    let startMs: Int64
    let endMs: Int64
}

struct TranscriptCharacterTiming: Codable, Equatable, Sendable {
    let startMs: Int64
    let endMs: Int64
}

struct TranscriptTextRun: Sendable {
    let text: String
    var startMs: Int64? = nil
    var endMs: Int64? = nil
}

struct TranscriptTextAnchor: Sendable {
    let range: NSRange
    let startMs: Int64
    let endMs: Int64
}

enum TranscriptLogic {
    /// Recognition text order is authoritative. Missing timing is interpolated
    /// between neighboring anchors, never repaired by sorting or dropping text.
    static func resolveTimings(_ runs: [TranscriptTextRun], startMs: Int64,
                               endMs: Int64) -> [TimedTranscriptText] {
        let runs = runs.filter { !$0.text.isEmpty }
        var pieces: [TimedTranscriptText] = []
        var cursor = max(0, startMs)
        var index = 0
        func isTimed(_ run: TranscriptTextRun) -> Bool {
            guard let start = run.startMs, let end = run.endMs else { return false }
            return start >= 0 && end >= start
        }
        while index < runs.count {
            let run = runs[index]
            if isTimed(run), let start = run.startMs, let end = run.endMs {
                let begin = max(cursor, start)
                let finish = max(begin + Int64(run.text.count), end)
                pieces.append(TimedTranscriptText(text: run.text, startMs: begin, endMs: finish))
                cursor = finish; index += 1
            } else {
                var next = index + 1
                while next < runs.count && !isTimed(runs[next]) { next += 1 }
                let count = runs[index..<next].reduce(0) { $0 + $1.text.count }
                let finish = max(cursor + Int64(count), next < runs.count ? (runs[next].startMs ?? endMs) : endMs)
                let begin = cursor
                var consumed = 0
                for untimed in runs[index..<next] {
                    let start = begin + (finish - begin) * Int64(consumed) / Int64(count)
                    consumed += untimed.text.count
                    let end = begin + (finish - begin) * Int64(consumed) / Int64(count)
                    pieces.append(TimedTranscriptText(text: untimed.text, startMs: start, endMs: end))
                }
                cursor = finish; index = next
            }
        }
        return pieces
    }

    /// SFSpeech segment substrings are timing anchors, not the transcript. The
    /// formatted string also contains punctuation/characters between anchors.
    static func timedPieces(text: String, anchors: [TranscriptTextAnchor],
                            startMs: Int64, endMs: Int64) -> [TimedTranscriptText] {
        let string = text as NSString
        var cursor = 0
        var runs: [TranscriptTextRun] = []
        for anchor in anchors.sorted(by: { $0.range.location < $1.range.location }) {
            let range = anchor.range
            guard range.location >= cursor, range.location <= string.length,
                  range.length > 0, range.length <= string.length - range.location,
                  Range(range, in: text) != nil else { continue }
            if range.location > cursor {
                runs.append(TranscriptTextRun(text: string.substring(with:
                    NSRange(location: cursor, length: range.location - cursor))))
            }
            runs.append(TranscriptTextRun(text: string.substring(with: range),
                startMs: anchor.startMs, endMs: anchor.endMs))
            cursor = NSMaxRange(range)
        }
        if cursor < string.length { runs.append(TranscriptTextRun(text: string.substring(from: cursor))) }
        return resolveTimings(runs, startMs: startMs, endMs: endMs)
    }

    static func usesWholeFile(range: (startMs: Int64, endMs: Int64), durationMs: Int64) -> Bool {
        range.startMs == 0 && range.endMs == durationMs && durationMs <= 50_000
    }

    /// 无词级时间时按字数+标点停顿插值（fix4 连续文稿逐字填充用）。
    static func interpolatedTimings(text: String, startMs: Int64,
                                    endMs: Int64) -> [TranscriptCharacterTiming] {
        let chars = Array(text)
        guard !chars.isEmpty else { return [] }
        let weights = chars.map { ch -> Double in
            if "。！？!?；;…".contains(ch) { return 2.8 }
            if "，,、：:".contains(ch) { return 1.8 }
            return ch.isWhitespace ? 0.4 : 1
        }
        let total = weights.reduce(0, +)
        let span = Double(max(0, endMs - startMs))
        var elapsed = 0.0
        return weights.map { weight in
            let start = startMs + Int64(span * elapsed / total)
            elapsed += weight
            let end = startMs + Int64(span * elapsed / total)
            return TranscriptCharacterTiming(startMs: start, endMs: max(start + 1, end))
        }
    }

    static func timings(for sentence: TranscriptSentence) -> [TranscriptCharacterTiming] {
        if let timings = sentence.characterTimings, timings.count == sentence.text.count { return timings }
        return interpolatedTimings(text: sentence.text,
                            startMs: sentence.startMs, endMs: sentence.endMs)
    }

    /// 已读纯白、未读 0.35，当前字平滑经过半亮。
    static func characterOpacity(atMs position: Double,
                                 timing: TranscriptCharacterTiming) -> Double {
        let fraction = min(1, max(0, (position - Double(timing.startMs))
            / Double(max(1, timing.endMs - timing.startMs))))
        let eased = fraction * fraction * (3 - 2 * fraction)
        return 0.35 + 0.65 * eased
    }

    /// 当前句索引：最后一句 start <= 播放位置者（句间停顿保持上一句
    /// 高亮）；位置在首句之前返回 nil；超过末句返回末句。二分查找。
    static func sentenceIndex(atMs positionMs: Int64,
                              sentences: [TranscriptSentence]) -> Int? {
        guard let first = sentences.first, positionMs >= first.startMs else {
            return nil
        }
        var lo = 0
        var hi = sentences.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if sentences[mid].startMs <= positionMs {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        return lo
    }

    /// SFSpeech 降级分段范围：每段不超过 segmentMs（默认 50 秒，
    /// 给单任务约 1 分钟上限留余量），末段截断到章时长。
    static func segmentRanges(durationMs: Int64,
                              segmentMs: Int64 = 50_000) -> [(startMs: Int64, endMs: Int64)] {
        guard durationMs > 0, segmentMs > 0 else { return [] }
        var ranges: [(Int64, Int64)] = []
        var start: Int64 = 0
        while start < durationMs {
            let end = min(start + segmentMs, durationMs)
            ranges.append((start, end))
            start = end
        }
        return ranges
    }

    /// 把逐词/逐字时间戳拼成句：按句读标点切分，无标点长段按
    /// 最大字数/最大时长兜底切（优先在逗号处切），避免整段挤成一句
    /// 高亮不动。句子时间取首末字时间，单调不回退。
    static func buildSentences(from pieces: [TimedTranscriptText],
                               maxChars: Int = 70,
                               maxDurationMs: Int64 = 25_000) -> [TranscriptSentence] {
        // 展开到逐字时间（片段内按字数线性插值）。
        var chars: [(ch: Character, start: Int64, end: Int64)] = []
        for piece in pieces {
            let text = Array(piece.text)
            guard !text.isEmpty else { continue }
            let begin = max(chars.last?.end ?? 0, piece.startMs)
            let span = max(piece.endMs - begin, Int64(text.count))
            for (i, ch) in text.enumerated() {
                let start = begin + span * Int64(i) / Int64(text.count)
                let end = begin + span * Int64(i + 1) / Int64(text.count)
                chars.append((ch, start, max(end, start + 1)))
            }
        }
        guard !chars.isEmpty else { return [] }

        // Local punctuation inference only at sufficiently long acoustic pauses.
        // Never rewrite a recognized word or move its timestamp.
        var punctuated: [(ch: Character, start: Int64, end: Int64)] = []
        for item in chars {
            if let previous = punctuated.last, item.start - previous.end >= 700,
               !previous.ch.isPunctuation, !item.ch.isPunctuation,
               !previous.ch.isWhitespace, !item.ch.isWhitespace {
                let punctuation: Character = item.start - previous.end >= 1_200 ? "。" : "，"
                punctuated.append((punctuation, previous.end, min(item.start, previous.end + 80)))
            }
            punctuated.append(item)
        }
        chars = punctuated
        let enders: Set<Character> = ["。", "！", "？", "!", "?", "；", ";", "…", "\n"]
        let softBreaks: Set<Character> = ["，", ",", "、", "：", ":"]
        var sentences: [TranscriptSentence] = []
        var start = 0

        func emit(upTo endExclusive: Int) {
            var lo = start
            var hi = endExclusive
            while lo < hi, chars[lo].ch.isWhitespace { lo += 1 }
            while hi > lo, chars[hi - 1].ch.isWhitespace { hi -= 1 }
            guard lo < hi else { return }
            let text = String(chars[lo..<hi].map(\.ch))
            guard !text.isEmpty else { return }
            let startMs = max(chars[lo].start, sentences.last?.startMs ?? 0)
            let endMs = max(chars[hi - 1].end, startMs + 100)
            sentences.append(TranscriptSentence(
                id: sentences.count, startMs: startMs, endMs: endMs, text: text,
                characterTimings: chars[lo..<hi].map { TranscriptCharacterTiming(startMs: $0.start, endMs: $0.end) }))
        }

        var i = 0
        while i < chars.count {
            let length = i - start + 1
            let duration = chars[i].end - chars[start].start
            if enders.contains(chars[i].ch), length >= 4 {
                emit(upTo: i + 1)
                start = i + 1
            } else if length >= maxChars || duration >= maxDurationMs {
                // 兜底切分：窗口内最后一个逗号后切，找不到硬切。
                var cut = i + 1
                var j = i
                while j > start + maxChars / 3 {
                    if softBreaks.contains(chars[j].ch) {
                        cut = j + 1
                        break
                    }
                    j -= 1
                }
                emit(upTo: cut)
                start = cut
                i = cut
                continue
            }
            i += 1
        }
        if start < chars.count { emit(upTo: chars.count) }
        return sentences
    }
}

/// 文稿落盘存储。目录可注入（自动测试用临时目录隔离）。
struct TranscriptStore: Sendable {
    let directory: URL

    static var shared: TranscriptStore {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return TranscriptStore(
            directory: base.appendingPathComponent("Transcripts", isDirectory: true))
    }

    /// key 是 src|albumId|chapterIdx；文件名只留安全字符，
    /// 源名带斜杠等特殊字符不会拼出越界路径。
    func fileURL(forKey key: String) -> URL {
        let safe = key.unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "-"
                ? Character(scalar) : "-"
        }
        return directory.appendingPathComponent(String(safe) + ".json")
    }

    func load(key: String) -> TranscriptDocument? {
        let url = fileURL(forKey: key)
        guard let data = try? Data(contentsOf: url),
              let doc = try? JSONDecoder().decode(TranscriptDocument.self, from: data),
              doc.key == key, !doc.sentences.isEmpty else { return nil }
        return doc
    }

    func save(_ document: TranscriptDocument) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(document)
        try data.write(to: fileURL(forKey: document.key), options: .atomic)
    }

    func delete(key: String) {
        try? FileManager.default.removeItem(at: fileURL(forKey: key))
    }
}

@Observable
@MainActor
final class ChapterTranscriptManager {
    static let shared = ChapterTranscriptManager()

    enum Phase: Equatable {
        case idle
        /// 生成中：progress 0...1（下载排队/模型下载时为 nil 不定进度），
        /// message 给用户看的当前步骤。
        case generating(progress: Double?, message: String)
        case needsPermission
        case failed(String)
        case ready
    }

    private struct Job {
        let id = UUID()
        let album: Album
        let chapter: Chapter
        let position: Int
        var userInitiated: Bool
        var allowsDownload = false
        var retryCount = 0
        var key: String {
            ChapterDownloadManager.key(src: album.source, albumId: album.albumId,
                                       chapterIdx: chapter.index)
        }
    }

    private let store: TranscriptStore
    typealias Transcriber = (URL, @escaping TranscriptEngine.Progress) async throws -> TranscriptEngine.Result
    private let transcriber: Transcriber
    private let audioFile: @MainActor (Album, Chapter) -> URL?
    private let authorization: ((Bool) async throws -> Void)?
    private(set) var phases: [String: Phase] = [:]
    /// 边生成边显示：已识别句子（整章完成前先给播放页渲染）。
    private(set) var partialSentences: [String: [TranscriptSentence]] = [:]
    @ObservationIgnored private var documents: [String: TranscriptDocument] = [:]
    // Cache reads during SwiftUI rendering must not publish mutations. Publish
    // only replacement/deletion so an already-visible legacy document refreshes
    // even while playback is paused and no partial-document branch is observed.
    private var documentRevision = 0
    /// 转写串行队列：一次只转一章（系统识别并发限制 + 不抢播放 CPU）。
    private var queue: [Job] = []
    private var activeJob: Job?
    private var activeTask: Task<Void, Never>?
    /// 在线点生成等下载的轮询任务（不占转写队列）。
    private var waitingTasks: [String: Task<Void, Never>] = [:]
    private var playbackKey: String?
    private var nextPlaybackJob: Job?
    private var nextRequestedKey: String?
    private var permissionTask: Task<Void, Never>?
    @ObservationIgnored private var retryTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var exhaustedRetryKeys: Set<String> = []
    @ObservationIgnored private var activeProgressRevision = 0

    /// Opening the transcript is the user action. Coda loads lyrics from its
    /// track lifecycle; this app must obtain speech permission and source audio.
    /// Current chapter first, then exactly one following chapter (not the old N-download feature).
    func preparePlaybackTranscripts(album: Album, chapters: [Chapter], currentPosition: Int) {
        guard chapters.indices.contains(currentPosition) else { return }
        let current = chapters[currentPosition]
        let key = Self.key(album: album, chapter: current)
        if playbackKey == key, permissionTask != nil { return }
        chapterChanged(currentKey: key)
        playbackKey = key
        let nextPosition = currentPosition + 1
        if chapters.indices.contains(nextPosition), !chapters[nextPosition].isPaid {
            nextPlaybackJob = Job(album: album, chapter: chapters[nextPosition],
                                  position: nextPosition, userInitiated: false)
        } else { nextPlaybackJob = nil }
        permissionTask?.cancel()
        permissionTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.playbackKey == key { self.permissionTask = nil }
            }
            do {
                try await self.ensureAuthorized(userInitiated: true)
                guard !Task.isCancelled, self.playbackKey == key else { return }
                self.request(album: album, chapter: current, position: currentPosition, userInitiated: true)
                self.prepareNextIfReady()
            } catch {
                guard !Task.isCancelled, self.playbackKey == key else { return }
                self.phases[key] = .needsPermission
            }
        }
    }

    private func prepareNextIfReady() {
        guard let playbackKey, case .ready = phases[playbackKey] ?? .idle,
              let next = nextPlaybackJob, nextRequestedKey != next.key else { return }
        nextRequestedKey = next.key
        request(album: next.album, chapter: next.chapter, position: next.position,
                userInitiated: false, allowsDownload: true)
    }

    init(store: TranscriptStore = .shared,
         transcriber: @escaping Transcriber = { file, progress in
             try await TranscriptEngine.transcribe(fileURL: file, progress: progress)
         },
         audioFile: @escaping @MainActor (Album, Chapter) -> URL? = { album, chapter in
             ChapterDownloadManager.localFileURL(src: album.source, albumId: album.albumId, chapterIdx: chapter.index)
         },
         authorization: ((Bool) async throws -> Void)? = nil) {
        self.store = store
        self.transcriber = transcriber
        self.audioFile = audioFile
        self.authorization = authorization
    }

    static func key(album: Album, chapter: Chapter) -> String {
        ChapterDownloadManager.key(src: album.source, albumId: album.albumId,
                                   chapterIdx: chapter.index)
    }

    func document(album: Album, chapter: Chapter) -> TranscriptDocument? {
        _ = documentRevision
        let key = Self.key(album: album, chapter: chapter)
        if let cached = documents[key] { return cached }
        if let loaded = store.load(key: key) {
            cacheDocument(loaded, key: key)
            return loaded
        }
        return nil
    }

    private func cacheDocument(_ document: TranscriptDocument, key: String) {
        let retained = Set([playbackKey, activeJob?.key, nextPlaybackJob?.key, key].compactMap { $0 })
        documents = documents.filter { retained.contains($0.key) }
        documents[key] = document
        // Background generation may complete hundreds of already-downloaded
        // chapters without a playback change. Bound that path too.
    }

    /// 生成中的部分文稿（无完整文稿时播放页先显示已识别句子）。
    func partialDocument(album: Album, chapter: Chapter) -> TranscriptDocument? {
        let key = Self.key(album: album, chapter: chapter)
        guard let sentences = partialSentences[key], !sentences.isEmpty else {
            return nil
        }
        return TranscriptDocument(
            source: album.source, albumId: album.albumId,
            chapterIndex: chapter.index, chapterId: chapter.chapterId,
            chapterTitle: chapter.title, engine: "partial",
            createdAt: 0, durationMs: sentences.last?.endMs ?? 0,
            sentences: sentences)
    }

    func phase(album: Album, chapter: Chapter) -> Phase {
        let key = Self.key(album: album, chapter: chapter)
        if document(album: album, chapter: chapter)?.isCurrentPipeline == true { return .ready }
        return phases[key] ?? .idle
    }

    /// 请求生成文稿。userInitiated=true 为用户打开当前章文稿
    /// （可请求权限、可触发下载）；false 为下载完成/打开播放页自动补
    /// （未授权不弹窗）；allowsDownload 仅供紧邻下一章的文稿准备。
    func request(album: Album, chapter: Chapter, position: Int,
                 userInitiated: Bool, allowsDownload: Bool = false) {
        let key = Self.key(album: album, chapter: chapter)
        // Keep the old text visible while rebuilding once on demand. Never
        // delete the user's cache before a complete replacement is saved.
        if document(album: album, chapter: chapter)?.isCurrentPipeline == true {
            phases[key] = .ready
            return
        }
        // View reappearance/foreground callbacks are not new retry budgets.
        guard !exhaustedRetryKeys.contains(key), retryTasks[key] == nil else { return }
        if case .generating = phases[key] ?? .idle {
            // 手动点已在自动生成的章：提升为手动优先（转写队列插队最前；
            // 还在等下载的同步给下载队列插队+低优先级并发例外）。
            if userInitiated {
                if let i = queue.firstIndex(where: { $0.key == key }) {
                    var promoted = queue.remove(at: i)
                    promoted.userInitiated = true
                    queue.insert(promoted, at: 0)
                }
                if waitingTasks[key] != nil {
                    ChapterDownloadManager.shared.enqueue(
                        album: album, chapter: chapter, position: position,
                        priority: true, gateBypass: true)
                }
            }
            return
        }
        let job = Job(album: album, chapter: chapter, position: position,
                      userInitiated: userInitiated, allowsDownload: allowsDownload)
        start(job)
    }

    private func start(_ job: Job) {
        let album = job.album, chapter = job.chapter, position = job.position
        let key = job.key, userInitiated = job.userInitiated
        if audioFile(album, chapter) != nil {
            enqueue(job)
        } else if userInitiated || job.allowsDownload {
            // 在线章：先下载本章。手动文稿下载插队最前 + 低优先级并发
            // 例外（预缓存/自动下载仍受闸门约束），播放流优先占带宽。
            ChapterDownloadManager.shared.enqueue(
                album: album, chapter: chapter, position: position,
                priority: userInitiated, gateBypass: true)
            phases[key] = .generating(
                progress: nil,
                message: "正在下载本章音频（低优先级，不抢播放）…")
            waitingTasks[key]?.cancel()
            waitingTasks[key] = Task { [weak self] in
                await self?.waitForDownload(job)
            }
        } else if job.retryCount > 0 {
            handleFailure(job, message: "本章音频文件不存在，请重新下载")
        } else {
            phases[key] = .idle
        }
    }

    /// 下载完成钩子（ChapterDownloadManager.finish 成功时调用）：
    /// 已下载章自动生成文稿。
    func downloadDidFinish(album: Album, chapter: Chapter, position: Int) {
        // A transcript download already has a waiter carrying its correct priority.
        guard waitingTasks[Self.key(album: album, chapter: chapter)] == nil else { return }
        request(album: album, chapter: chapter, position: position,
                userInitiated: false)
    }

    /// 切章：只取消旧章「等下载」的在线生成（避免下载队列被旧需求
    /// 占用）；已下载章的转写在后台继续，转完缓存，下次打开秒出。
    func chapterChanged(currentKey: String?) {
        // Keep at most the active/current/next transcript in RAM. Completed
        // documents remain on disk and reload on demand.
        let retained = Set([currentKey, activeJob?.key, nextPlaybackJob?.key].compactMap { $0 })
        documents = documents.filter { retained.contains($0.key) }
        partialSentences = partialSentences.filter { retained.contains($0.key) }
        let queuedKeys = Set(queue.map(\.key))
        exhaustedRetryKeys.formIntersection(retained.union(queuedKeys))
        phases = phases.filter { retained.contains($0.key) || queuedKeys.contains($0.key) }
        if playbackKey != currentKey {
            permissionTask?.cancel()
            permissionTask = nil
            playbackKey = nil
            nextPlaybackJob = nil
            nextRequestedKey = nil
        }
        let allowed = Set([currentKey, nextPlaybackJob?.key].compactMap { $0 })
        ChapterDownloadManager.shared.retainTranscriptBypasses(keys: allowed)
        for (key, task) in waitingTasks where !allowed.contains(key) {
            task.cancel()
            waitingTasks[key] = nil
            if case .generating = phases[key] ?? .idle {
                phases[key] = .idle
            }
        }
        for (key, task) in retryTasks where !allowed.contains(key) {
            task.cancel()
            retryTasks[key] = nil
            if case .generating = phases[key] ?? .idle { phases[key] = .idle }
        }
    }

    func cancel(album: Album, chapter: Chapter) {
        cancel(key: Self.key(album: album, chapter: chapter))
    }

    func cancel(key: String) {
        retryTasks[key]?.cancel()
        retryTasks[key] = nil
        ChapterDownloadManager.shared.revokeTranscriptBypass(key: key)
        if playbackKey == key {
            permissionTask?.cancel()
            playbackKey = nil
            nextPlaybackJob = nil
            nextRequestedKey = nil
        }
        waitingTasks[key]?.cancel()
        waitingTasks[key] = nil
        queue.removeAll { $0.key == key }
        if activeJob?.key == key {
            activeTask?.cancel()
        }
        partialSentences[key] = nil
        if case .generating = phases[key] ?? .idle {
            phases[key] = .idle
        }
    }

    /// 删下载连带：取消生成并删文稿缓存。
    func deleteTranscript(key: String) {
        cancel(key: key)
        exhaustedRetryKeys.remove(key)
        documents[key] = nil
        documentRevision &+= 1
        partialSentences[key] = nil
        phases[key] = nil
        store.delete(key: key)
    }

    /// 重新生成（文稿质量不佳时）：删旧文稿后按用户主动重新走。
    func regenerate(album: Album, chapter: Chapter, position: Int) {
        deleteTranscript(key: Self.key(album: album, chapter: chapter))
        request(album: album, chapter: chapter, position: position,
                userInitiated: true)
    }

    // MARK: - 队列

    private func enqueue(_ job: Job) {
        // 取消后立刻重新生成时旧任务可能还没收尾：新任务排队等它结束，
        // 不因同 key 被吞掉。正常重复请求已由 phase=.generating 挡住。
        guard !queue.contains(where: { $0.key == job.key }) else { return }
        if job.userInitiated, let activeJob, !activeJob.userInitiated, activeJob.key != job.key {
            // Finish cancellation before processQueue hands the recognizer to the current chapter.
            activeTask?.cancel()
        }
        if job.userInitiated {
            // 手动当前章插队：排在所有自动生成之前（已在转写的章不打断，
            // 打断会浪费已识别进度；手动之间保持先来后到）。
            let insertAt = queue.firstIndex(where: { !$0.userInitiated })
                ?? queue.count
            queue.insert(job, at: insertAt)
        } else {
            queue.append(job)
        }
        phases[job.key] = .generating(
            progress: nil,
            message: activeJob == nil ? "正在生成文稿…" : "文稿排队生成中…")
        processQueue()
    }

    private func processQueue() {
        guard activeJob == nil, !queue.isEmpty else { return }
        let job = queue.removeFirst()
        activeJob = job
        activeTask = Task { [weak self] in
            await self?.run(job)
        }
    }

    private func waitForDownload(_ job: Job) async {
        // 轮询下载记录：完成→入转写队列；失败→报失败可重试；
        // 记录被删→取消等待。1 秒一查，开销可忽略。
        while !Task.isCancelled {
            if audioFile(job.album, job.chapter) != nil {
                waitingTasks[job.key] = nil
                enqueue(job)
                return
            }
            let record = ChapterDownloadManager.shared.record(
                src: job.album.source, albumId: job.album.albumId,
                chapterIdx: job.chapter.index)
            guard let record else {
                waitingTasks[job.key] = nil
                phases[job.key] = .idle
                return
            }
            switch record.state {
            case .failed:
                waitingTasks[job.key] = nil
                handleFailure(job, message: record.errorMessage ?? "本章下载失败，文稿生成已停")
                return
            case .downloading:
                phases[job.key] = .generating(
                    progress: record.progress * 0.5,
                    message: "正在下载本章音频…")
            case .pending:
                phases[job.key] = .generating(
                    progress: nil,
                    message: "下载排队中…马上开始（低优先级，不抢播放）")
            case .done:
                break // 文件索引稍后可见，下一轮命中 localFileURL
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    private func run(_ job: Job) async {
        let key = job.key
        defer {
            if activeJob?.id == job.id {
                activeJob = nil
                activeTask = nil
            }
            prepareNextIfReady()
            processQueue()
        }
        do {
            try await ensureAuthorized(userInitiated: job.userInitiated)
            guard let fileURL = audioFile(job.album, job.chapter) else {
                throw TranscriptError.message("本章音频文件不存在，请重新下载后再生成文稿")
            }
            phases[key] = .generating(progress: 0, message: "正在生成文稿…")
            let hints = await Task.detached(priority: .utility) { [album = job.album, chapter = job.chapter] in
                TranscriptRecognitionContext.phrases(for: album, chapter: chapter)
            }.value
            try Task.checkCancellation()
            activeProgressRevision = 0
            let progressGate = TranscriptProgressGate { [weak self] revision, progress, message, partialPieces in
                Task.detached(priority: .utility) { [weak self] in
                    let sentences = partialPieces.map { TranscriptLogic.buildSentences(from: $0) }
                    await MainActor.run { [weak self] in
                        guard let self, self.activeJob?.id == job.id,
                              revision > self.activeProgressRevision else { return }
                        self.activeProgressRevision = revision
                        self.phases[key] = .generating(progress: progress, message: message)
                        // Same-count updates can extend or correct the last
                        // sentence. Nil is a status update, not a text reset.
                        if let sentences, self.partialSentences[key] != sentences {
                            self.partialSentences[key] = sentences
                        }
                    }
                }
            }
            defer {
                progressGate.close()
                // Work already building on a detached task cannot overwrite
                // a final document, failure or a cancelled job.
                activeProgressRevision = .max
            }
            let result = try await TranscriptRecognitionContext.$phrases.withValue(
                hints) {
                try await transcriber(fileURL) { progress, message, partialPieces in
                    progressGate.submit(progress: progress, message: message, pieces: partialPieces)
                }
            }
            try Task.checkCancellation()
            guard !result.sentences.isEmpty else {
                throw TranscriptError.message("没有识别到文字，文稿生成未完成")
            }
            let document = TranscriptDocument(
                pipelineRevision: TranscriptDocument.currentPipelineRevision,
                source: job.album.source, albumId: job.album.albumId,
                chapterIndex: job.chapter.index, chapterId: job.chapter.chapterId,
                chapterTitle: job.chapter.title, engine: result.engine,
                createdAt: Int64(Date().timeIntervalSince1970 * 1000),
                durationMs: result.durationMs, sentences: result.sentences)
            try store.save(document)
            exhaustedRetryKeys.remove(key)
            cacheDocument(document, key: key)
            documentRevision &+= 1
            let retained = Set([playbackKey, activeJob?.key, nextPlaybackJob?.key, key].compactMap { $0 })
            phases = phases.filter { entry in
                if case .ready = entry.value { return retained.contains(entry.key) }
                return true
            }
            partialSentences[key] = nil
            if !queue.contains(where: { $0.key == key }) {
                phases[key] = .ready
            }
        } catch is CancellationError {
            partialSentences[key] = nil
            if !queue.contains(where: { $0.key == key }),
               case .generating = phases[key] ?? .idle {
                phases[key] = .idle
            }
        } catch TranscriptError.needsPermission {
            partialSentences[key] = nil
            if !queue.contains(where: { $0.key == key }) {
                phases[key] = .needsPermission
            }
        } catch {
            // Some recognizers surface cancellation as NSError. Never retry it.
            guard !Task.isCancelled else {
                if !queue.contains(where: { $0.key == key }) { phases[key] = .idle }
                return
            }
            if !queue.contains(where: { $0.key == key }) {
                handleFailure(job, message: (error as? TranscriptError)?.userMessage
                    ?? "文稿生成失败，播放不受影响")
            }
        }
    }

    /// Coda's request ownership/cancellation model, adapted to speech jobs.
    /// One budget spans both downloading and recognition; no recursive retry.
    private func handleFailure(_ job: Job, message: String) {
        guard !Task.isCancelled else { return }
        let key = job.key
        guard job.retryCount == 0 else {
            exhaustedRetryKeys.insert(key)
            partialSentences[key] = nil
            phases[key] = .failed(message + "（已自动重试一次）")
            return
        }
        let retry = Job(album: job.album, chapter: job.chapter, position: job.position,
            userInitiated: job.userInitiated, allowsDownload: job.allowsDownload, retryCount: 1)
        phases[key] = .generating(progress: nil, message: "文稿生成失败，正在自动重试一次…")
        retryTasks[key] = Task { [weak self] in
            // Let run's defer release the serial recognizer before handoff.
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            self.retryTasks[key] = nil
            self.start(retry)
        }
    }

    private func ensureAuthorized(userInitiated: Bool) async throws {
        if let authorization {
            try await authorization(userInitiated)
            return
        }
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            return
        case .notDetermined where userInitiated:
            let status = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { status in
                    continuation.resume(returning: status)
                }
            }
            if status != .authorized { throw TranscriptError.needsPermission }
        default:
            // 后台预生成不弹窗；用户打开文稿页时统一申请权限。
            throw TranscriptError.needsPermission
        }
    }
}

enum TranscriptError: Error {
    case needsPermission
    case message(String)
    case unavailable

    var userMessage: String {
        switch self {
        case .needsPermission:
            return "未获得语音识别权限，可在系统设置中开启后重试"
        case .message(let text):
            return text
        case .unavailable:
            return "当前设备暂不支持中文语音识别"
        }
    }
}

/// 整章转写引擎（非主线程执行，不阻塞播放）。
enum TranscriptEngine {
    struct Result {
        let sentences: [TranscriptSentence]
        let engine: String
        let durationMs: Int64
    }

    /// progress, message, 已识别增量片段（边生成边显示用，可为 nil）。
    typealias Progress = @Sendable (Double?, String, [TimedTranscriptText]?) -> Void

    static func transcribe(fileURL: URL,
                           progress: @escaping Progress) async throws -> Result {
        let asset = AVURLAsset(url: fileURL)
        let duration = try await asset.load(.duration)
        let durationMs = duration.seconds.isFinite
            ? Int64(duration.seconds * 1000) : 0
        guard durationMs > 0 else {
            throw TranscriptError.message("本章音频时长读取失败，无法生成文稿")
        }

        if #available(iOS 26.0, *) {
            // Restore the pre-Fix9 long-form recognizer as the primary engine.
            // Metadata hints must not silently switch every book to dictation.
            do {
                let pieces = try await transcribeWithAnalyzer(
                    fileURL: fileURL, durationMs: durationMs, progress: progress)
                let sentences = TranscriptLogic.buildSentences(from: pieces)
                if !sentences.isEmpty {
                    return Result(sentences: sentences, engine: "analyzer",
                                  durationMs: durationMs)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Analyzer 不可用/模型失败/文件格式读不了：降级 SFSpeech，
                // 不让文稿功能在容器/旧系统上整体不可用。降级原因写进
                // 界面文案（诊断用）：基础识别逐段串行本身就慢，用户看到
                // 「基础识别」即知卡在哪，不再静默降级。
                let reason: String
                if let transcriptError = error as? TranscriptError,
                   case .unavailable = transcriptError {
                    reason = "系统未提供中文识别模型或设备不支持"
                } else {
                    reason = String(error.localizedDescription.prefix(60))
                }
                progress(nil,
                         "新识别引擎不可用（\(reason)），正在尝试备用识别…",
                         nil)
            }
            if !TranscriptRecognitionContext.phrases.isEmpty {
                do {
                    let pieces = try await transcribeWithContextualAnalyzer(
                        fileURL: fileURL, durationMs: durationMs, progress: progress)
                    let sentences = TranscriptLogic.buildSentences(from: pieces)
                    if !sentences.isEmpty {
                        return Result(sentences: sentences, engine: "dictation-contextual", durationMs: durationMs)
                    }
                } catch is CancellationError { throw CancellationError() }
                catch { progress(nil, "专名增强识别暂不可用，正在切换基础识别…", nil) }
            }
        }
        let pieces = try await transcribeWithSFSpeech(
            asset: asset, fileURL: fileURL, durationMs: durationMs,
            progress: progress)
        let sentences = TranscriptLogic.buildSentences(from: pieces)
        guard !sentences.isEmpty else {
            throw TranscriptError.message("没有识别到文字，文稿生成失败，可重试")
        }
        return Result(sentences: sentences, engine: "sfspeech",
                      durationMs: durationMs)
    }

    // MARK: - SpeechAnalyzer（iOS 26 首选）

    @available(iOS 26.0, *)
    private static func transcribeWithContextualAnalyzer(
        fileURL: URL, durationMs: Int64,
        progress: @escaping Progress) async throws -> [TimedTranscriptText] {
        guard let locale = await DictationTranscriber.supportedLocale(
                  equivalentTo: Locale(identifier: "zh-CN")) else {
            throw TranscriptError.unavailable
        }
        // 文件转写：不 volatile、要逐词时间戳（高亮/点句跳转靠它）。
        let transcriber = DictationTranscriber(
            locale: locale, contentHints: [], transcriptionOptions: [.punctuation], reportingOptions: [],
            attributeOptions: [.audioTimeRange])
        let installed = await DictationTranscriber.installedLocales.contains {
            $0.identifier(.bcp47) == locale.identifier(.bcp47)
        }
        if !installed {
            progress(nil, "正在下载文稿识别模型…", nil)
            if let request = try await AssetInventory.assetInstallationRequest(
                supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
        }
        try Task.checkCancellation()
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let context = AnalysisContext()
        context.contextualStrings[.general] = TranscriptRecognitionContext.phrases
        try await analyzer.setContext(context)
        let audioFile = try AVAudioFile(forReading: fileURL)
        let box = TimedTextBox()
        let reader = Task {
            for try await result in transcriber.results where result.isFinal {
                box.append(Self.pieces(text: result.text, range: result.range))
                let endMs = result.range.end.seconds.isFinite
                    ? Int64(result.range.end.seconds * 1000) : 0
                if durationMs > 0, endMs > 0 {
                    progress(min(0.99, Double(endMs) / Double(durationMs)),
                             "正在生成文稿…", box.all)
                }
            }
        }
        do {
            try await withTaskCancellationHandler {
                if let lastSample = try await analyzer.analyzeSequence(from: audioFile) {
                    try await analyzer.finalizeAndFinish(through: lastSample)
                } else {
                    await analyzer.cancelAndFinishNow()
                    throw TranscriptError.message("音频分析未完成，文稿尚未保存")
                }
                try await reader.value
            } onCancel: {
                reader.cancel()
                Task { await analyzer.cancelAndFinishNow() }
            }
        } catch {
            reader.cancel()
            await analyzer.cancelAndFinishNow()
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
        return box.all
    }

    @available(iOS 26.0, *)
    private static func transcribeWithAnalyzer(
        fileURL: URL, durationMs: Int64,
        progress: @escaping Progress) async throws -> [TimedTranscriptText] {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(
                  equivalentTo: Locale(identifier: "zh-CN")) else {
            throw TranscriptError.unavailable
        }
        // 文件转写：不 volatile、要逐词时间戳（高亮/点句跳转靠它）。
        let transcriber = SpeechTranscriber(
            locale: locale, transcriptionOptions: [], reportingOptions: [],
            attributeOptions: [.audioTimeRange])
        let installed = await SpeechTranscriber.installedLocales.contains {
            $0.identifier(.bcp47) == locale.identifier(.bcp47)
        }
        if !installed {
            progress(nil, "正在下载文稿识别模型…", nil)
            if let request = try await AssetInventory.assetInstallationRequest(
                supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
        }
        try Task.checkCancellation()
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let audioFile = try AVAudioFile(forReading: fileURL)
        let box = TimedTextBox()
        let reader = Task {
            for try await result in transcriber.results where result.isFinal {
                box.append(Self.pieces(from: result))
                let endMs = result.range.end.seconds.isFinite
                    ? Int64(result.range.end.seconds * 1000) : 0
                if durationMs > 0, endMs > 0 {
                    progress(min(0.99, Double(endMs) / Double(durationMs)),
                             "正在生成文稿…", box.all)
                }
            }
        }
        do {
            try await withTaskCancellationHandler {
                if let lastSample = try await analyzer.analyzeSequence(from: audioFile) {
                    try await analyzer.finalizeAndFinish(through: lastSample)
                } else {
                    await analyzer.cancelAndFinishNow()
                    throw TranscriptError.message("音频分析未完成，文稿尚未保存")
                }
                try await reader.value
            } onCancel: {
                reader.cancel()
                Task { await analyzer.cancelAndFinishNow() }
            }
        } catch {
            reader.cancel()
            await analyzer.cancelAndFinishNow()
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
        return box.all
    }

    @available(iOS 26.0, *)
    private static func pieces(
        from result: SpeechTranscriber.Result) -> [TimedTranscriptText] {
        pieces(text: result.text, range: result.range)
    }

    @available(iOS 26.0, *)
    private static func pieces(text: AttributedString, range: CMTimeRange) -> [TimedTranscriptText] {
        let runs = text.runs.map { run -> TranscriptTextRun in
            let fragment = String(text[run.range].characters)
            if let timing = run.audioTimeRange, timing.start.seconds.isFinite,
               timing.end.seconds.isFinite {
                return TranscriptTextRun(text: fragment,
                    startMs: Int64(timing.start.seconds * 1000),
                    endMs: Int64(timing.end.seconds * 1000))
            }
            return TranscriptTextRun(text: fragment)
        }
        let start = range.start.seconds.isFinite ? Int64(range.start.seconds * 1000) : 0
        let end = range.end.seconds.isFinite ? Int64(range.end.seconds * 1000) : start
        return TranscriptLogic.resolveTimings(runs, startMs: start, endMs: end)
    }

    // MARK: - SFSpeech 降级（50 秒分段）

    private static func transcribeWithSFSpeech(
        asset: AVURLAsset, fileURL: URL, durationMs: Int64,
        progress: @escaping Progress) async throws -> [TimedTranscriptText] {
        guard let recognizer = SFSpeechRecognizer(
            locale: Locale(identifier: "zh-CN")), recognizer.isAvailable else {
            throw TranscriptError.unavailable
        }
        return try await transcribeSegments(durationMs: durationMs, progress: progress) { range in
            try await recognizeSegment(asset: asset, fileURL: fileURL, range: range,
                                       durationMs: durationMs, recognizer: recognizer)
        }
    }

    /// Keep retry/completeness independent of the platform recognizer so a
    /// single failed segment can be tested without speech models or network.
    static func transcribeSegments(
        durationMs: Int64, progress: @escaping Progress,
        recognize: ((startMs: Int64, endMs: Int64)) async throws -> [TimedTranscriptText]
    ) async throws -> [TimedTranscriptText] {
        let ranges = TranscriptLogic.segmentRanges(durationMs: durationMs)
        var pieces: [TimedTranscriptText] = []
        for (index, range) in ranges.enumerated() {
            try Task.checkCancellation()
            progress(Double(index) / Double(max(ranges.count, 1)),
                     "正在生成文稿…（基础识别 \(index + 1)/\(ranges.count) 段）",
                     pieces.isEmpty ? nil : pieces)
            var segmentPieces: [TimedTranscriptText]?
            for _ in 0..<2 where segmentPieces == nil {
                do {
                    segmentPieces = try await recognize(range)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    segmentPieces = nil // 重试一次；仍失败则整章不得标记完成
                }
            }
            guard let segmentPieces else {
                throw TranscriptError.message("第 \(index + 1)/\(ranges.count) 段识别未完成，文稿未保存为完整结果")
            }
            // An empty FINAL result may be real silence; an error/timeout may
            // never masquerade as either silence or a successful partial.
            pieces.append(contentsOf: segmentPieces)
            progress(Double(index + 1) / Double(max(ranges.count, 1)),
                     "正在生成文稿…（基础识别 \(index + 1)/\(ranges.count) 段）", pieces)
        }
        return pieces
    }

    /// 单段识别：导出 50 秒临时音频 → SFSpeechURLRecognitionRequest。
    /// 整章不超过一段时直接识别原文件，省一次导出。
    private static func recognizeSegment(
        asset: AVURLAsset, fileURL: URL,
        range: (startMs: Int64, endMs: Int64), durationMs: Int64,
        recognizer: SFSpeechRecognizer) async throws -> [TimedTranscriptText] {
        let isWholeFile = TranscriptLogic.usesWholeFile(range: range, durationMs: durationMs)
        var segmentURL = fileURL
        var tempURL: URL?
        if !isWholeFile {
            tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("juting-transcript-\(UUID().uuidString).m4a")
            try await exportSegment(asset: asset, range: range, to: tempURL!)
            segmentURL = tempURL!
        }
        defer {
            if let tempURL { try? FileManager.default.removeItem(at: tempURL) }
        }
        let segments = try await recognizeFile(
            url: segmentURL, recognizer: recognizer)
        return segments.map {
            TimedTranscriptText(
                text: $0.text,
                startMs: range.startMs + $0.startMs,
                endMs: range.startMs + $0.endMs)
        }
    }

    private static func exportSegment(
        asset: AVURLAsset, range: (startMs: Int64, endMs: Int64),
        to outputURL: URL) async throws {
        guard let session = AVAssetExportSession(
            asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw TranscriptError.message("本章音频格式不支持分段识别")
        }
        session.outputURL = outputURL
        session.outputFileType = .m4a
        session.timeRange = CMTimeRange(
            start: CMTime(seconds: Double(range.startMs) / 1000,
                          preferredTimescale: 1000),
            duration: CMTime(seconds: Double(range.endMs - range.startMs) / 1000,
                             preferredTimescale: 1000))
        await withCheckedContinuation { continuation in
            session.exportAsynchronously {
                continuation.resume()
            }
        }
        try Task.checkCancellation()
        guard session.status == .completed else {
            throw TranscriptError.message("本章音频分段失败")
        }
    }

    /// One short file per recognition task. Partial callbacks are revisions of
    /// that file, not independent chunks. Only FINAL results can be committed.
    /// A timeout/error fails the segment so the existing retry path can run.
    private static func recognizeFile(
        url: URL, recognizer: SFSpeechRecognizer) async throws -> [TimedTranscriptText] {
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        request.contextualStrings = TranscriptRecognitionContext.phrases
        request.taskHint = .unspecified
        request.addsPunctuation = true
        let box = SegmentRecognitionBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.start(continuation: continuation)
                let task = recognizer.recognitionTask(with: request) { result, error in
                    box.handle(result: result, error: error)
                }
                box.attach(task: task)
                let timeout = DispatchWorkItem { box.timeout() }
                box.attach(timeout: timeout)
                DispatchQueue.global(qos: .utility)
                    .asyncAfter(deadline: .now() + 150, execute: timeout)
            }
        } onCancel: {
            box.cancel()
        }
    }
}

/// Analyzer 结果收集（reader 任务写、主流程读，锁保护）。
private final class TimedTextBox: @unchecked Sendable {
    private let lock = NSLock()
    private var pieces: [TimedTranscriptText] = []

    func append(_ new: [TimedTranscriptText]) {
        lock.lock()
        pieces.append(contentsOf: new)
        lock.unlock()
    }

    var all: [TimedTranscriptText] {
        lock.lock()
        defer { lock.unlock() }
        return pieces
    }
}

/// SFSpeech 单段识别状态机：continuation 只 resume 一次，
/// partial 不提交；final/错误/超时/取消只完成一次。
final class SegmentRecognitionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[TimedTranscriptText], Error>?
    private var task: SFSpeechRecognitionTask?
    private var timeoutWork: DispatchWorkItem?
    private var finished = false

    func start(continuation: CheckedContinuation<[TimedTranscriptText], Error>) {
        lock.lock()
        if finished {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func attach(task: SFSpeechRecognitionTask) {
        lock.lock()
        let alreadyFinished = finished
        if !alreadyFinished { self.task = task }
        lock.unlock()
        if alreadyFinished { task.cancel() }
    }

    func attach(timeout: DispatchWorkItem) {
        lock.lock()
        let alreadyFinished = finished
        if !alreadyFinished { timeoutWork = timeout }
        lock.unlock()
        if alreadyFinished { timeout.cancel() }
    }

    func handle(result: SFSpeechRecognitionResult?, error: Error?) {
        if let error { finish(.failure(error)); return }
        guard let result else { return }
        // Cumulative partial snapshots may revise/drop earlier hypotheses.
        // Never append snapshots together or seal them on timeout.
        guard result.isFinal else { return }
        let transcription = result.bestTranscription
        let anchors = transcription.segments.compactMap { segment -> TranscriptTextAnchor? in
            guard segment.timestamp.isFinite, segment.duration.isFinite else { return nil }
            return TranscriptTextAnchor(range: segment.substringRange,
                startMs: Int64(segment.timestamp * 1000),
                endMs: Int64((segment.timestamp + segment.duration) * 1000))
        }
        let end = anchors.map(\.endMs).max() ?? 0
        receive(pieces: TranscriptLogic.timedPieces(text: transcription.formattedString,
            anchors: anchors, startMs: 0, endMs: end), isFinal: true, error: nil)
    }

    // Shared completion seam for callback/timeout/cancellation regression tests.
    func receive(pieces: [TimedTranscriptText], isFinal: Bool, error: Error?) {
        if let error { finish(.failure(error)) }
        else if isFinal { finish(.success(pieces)) }
    }

    func timeout() {
        finish(.failure(TranscriptError.message("基础识别超时，文稿尚未完成")))
    }

    func cancel() {
        finish(.failure(CancellationError()))
    }

    private func finish(_ result: Result<[TimedTranscriptText], Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        let task = self.task
        self.task = nil
        timeoutWork?.cancel()
        timeoutWork = nil
        lock.unlock()
        task?.cancel()
        continuation?.resume(with: result)
    }
}
