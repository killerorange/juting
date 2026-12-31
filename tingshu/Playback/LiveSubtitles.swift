import AVFoundation
import Foundation
import MediaToolbox
import Speech

/// 一行已提交字幕。id 单调递增、永不复用：UI 以 id 为稳定身份，
/// 保留行数收敛后旧行移除不会让剩余行整体重绘/串位。
struct LiveSubtitleLine: Identifiable, Equatable {
    let id: Int
    let text: String
}

/// 边听边看字幕引擎。
///
/// 取流路线：`MTAudioProcessingTap` 挂当前 `AVPlayerItem.audioMix`，直接拿
/// 播放器正在播的 PCM——零额外网络请求，不与在线流并发下载抢带宽
/// （v1.0.8 在线章禁预缓存的修复不回退；分段下载转写路线因此否决）。
///
/// 识别双引擎（v1.1.0 实机慢整改）：
/// - 首选 iOS 26 `SpeechAnalyzer`/`SpeechTranscriber`（端侧、volatile
///   流式、长音频模型）：`AssetInventory` 下载 zh-CN 系统资产（零包体积）。
///   资产未装时先用优化版 SFSpeech 兜底出字、后台单飞下载，装好后无缝
///   切换；容器资产配额未知，下载/启动/运行任一失败都锁存降级 SFSpeech，
///   本次开启周期内不再反复重试（关开字幕可重试）。
/// - 降级 `SFSpeechRecognizer` 优化版：taskHint unspecified（dictation
///   偏慢）、保留标点但切行有长度兜底、端侧 75 秒轮换（原 240 秒越听
///   越慢）、partial 尾随节流 0.09 秒（原 0.25 秒丢弃式节流丢尾巴）。
///
/// 音频不丢原则：tap 闸门只看「开启+播放中+tap 就绪」，与识别任务是否
/// 存在解耦——轮换间隙/引擎切换/模型准备期间 PCM 留在环形槽排队，
/// 消费端就绪后按序喂入；seek/切章/暂停则 flush 环缓冲防串话。
/// 启动等 tap 就绪：tap 未挂上不建识别任务（原先任务先于 tap，
/// 开头音频直接丢、任务空转）。
///
/// 线程模型：
/// - tap process 回调在实时音频线程：只做 mono 混音 + memcpy 进预分配
///   环形槽（短临界区），不分配大内存、不调识别 API、不做格式转换。
/// - 消费定时器在串行队列把槽合并成单个 `AVAudioPCMBuffer`，转换
///   （Analyzer 格式）与喂入都在该队列，会话级复用 converter。
/// - UI 状态（lines/partial/statusText）只在主队列写。
/// - 引擎状态机由 stateLock 保护，generation 代号丢弃旧引擎/旧章结果。
@Observable
final class LiveSubtitleEngine: @unchecked Sendable {

    // MARK: - UI 状态（主队列写）

    private(set) var isEnabled: Bool
    private(set) var lines: [LiveSubtitleLine] = []
    private(set) var partial: String = ""
    /// 友好提示（未授权/不支持/识别中断/模型下载中）；nil 表示正常识别中。
    private(set) var statusText: String?

    // MARK: - 内部状态（stateLock 保护，注明者除外）

    private enum ActiveEngine { case none, analyzer, sfSpeech }
    private enum EngineError: Error { case unavailable }

    private let sink = SubtitleTapSink()
    private let queue = DispatchQueue(label: "juting.live-subtitles")
    private let stateLock = NSLock()

    private var activeEngine: ActiveEngine = .none
    private var generation = 0
    private var playing = false
    private var authorized = false
    private weak var attachedItem: AVPlayerItem?
    private var tapInstalledItem: AVPlayerItem?
    private weak var installingItem: AVPlayerItem?

    // SFSpeech 降级引擎
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var rotateWork: DispatchWorkItem?
    private var consecutiveFailures = 0
    private var committedPrefix = 0

    // SpeechAnalyzer 引擎。AnalyzerInput/Continuation 是 iOS 26 类型，
    // 部署目标 iOS 18 不能作存储属性，类型擦除为闭包（在 @available
    // 函数内构造）；analyzer 本体由 cancel 闭包强引用保活。
    private var analyzerYield: ((AVAudioPCMBuffer) -> Void)?
    private var analyzerCancel: (() -> Void)?
    private var analyzerFormat: AVAudioFormat?
    private var analyzerResultsTask: Task<Void, Never>?
    private var analyzerStarting = false
    private var analyzerDownloadInFlight = false
    private var analyzerAssetInstalled = false
    /// 本次开启周期内 Analyzer 已失败：锁存降级，关开字幕才重试。
    private var analyzerUnavailable = false
    private var analyzerLocale: Locale?

    // 消费队列独占（只在 queue 上访问，无需加锁）
    private var converter: AVAudioConverter?
    private var converterInputRate: Double = 0
    private var converterOutputFormat: AVAudioFormat?

    private var drainTimer: DispatchSourceTimer?

    // partial 尾随节流
    private var latestPartialText = ""
    private var pendingPartial: String?
    private var pendingPartialGeneration = 0
    private var partialWork: DispatchWorkItem?
    private var lastUIUpdate = Date.distantPast
    /// 文本代号：清空/提交时递增，作废已排队的尾随 partial，防旧尾巴复活。
    private var textGeneration = 0
    /// 只在主队列访问（appendLine/clearTranscript 均主队列执行）。
    private var nextLineID = 0

    private static let enabledKey = "live_subtitles_enabled"
    private static let maxRetainedLines = 12
    private static let maxLineLength = 90
    private static let partialThrottle: TimeInterval = 0.09

    init() {
        isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
    }

    // MARK: - 开关

    func setEnabled(_ enabled: Bool) {
        stateLock.lock()
        let changed = isEnabled != enabled
        if changed, enabled {
            // 重新开启给 Analyzer 一次重试机会（配额/网络可能已恢复）。
            analyzerUnavailable = false
            consecutiveFailures = 0
        }
        stateLock.unlock()
        guard changed else { return }
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
        // 同步置位（调用方为播放页主线程）：后续 ensureEngine 立即读它，
        // 异步置位会让首次开启因读到旧值而不启动。
        isEnabled = enabled
        if enabled {
            if let item = attachedItem { installTap(on: item) }
            requestAuthorizationAndStart()
        } else {
            // 只关闸门停任务，不摘 audioMix：中途摘除会让播放器重准备轨道
            // 出现卡顿；tap 留着但 process 直接 return，零处理开销。
            // 下一章装载时若仍关闭则根本不挂 tap。
            stopRecognition(clearText: true, commitPartial: false)
        }
    }

    // MARK: - 播放器钩子（PlaybackManager 调用）

    /// 每章装载（含重试/镜像重建的新条目）都告知当前条目；
    /// 字幕开着才挂 tap，关着只记引用以便中途开启时挂载。
    /// 切章即停旧引擎 + flush 环缓冲，新章 tap 就绪后才启动识别。
    func attach(item: AVPlayerItem) {
        stateLock.lock()
        let isNewItem = attachedItem !== item
        attachedItem = item
        stateLock.unlock()
        guard isNewItem else { return }
        stopRecognition(clearText: true, commitPartial: false)
        if isEnabled { installTap(on: item) }
    }

    func detach() {
        stateLock.lock()
        attachedItem = nil
        tapInstalledItem = nil
        installingItem = nil
        stateLock.unlock()
        stopRecognition(clearText: true, commitPartial: false)
    }

    func resume() {
        stateLock.lock(); playing = true; stateLock.unlock()
        updateGate()
        guard isEnabled else { return }
        if let item = attachedItem { installTap(on: item) }
        requestAuthorizationAndStart()
    }

    func suspend() {
        stateLock.lock(); playing = false; stateLock.unlock()
        updateGate()
        // 暂停：提交当前尾巴为一行保留，停引擎并 flush 环缓冲，
        // 恢复播放从新音频重新识别，不串暂停前的内容。
        stopRecognition(clearText: false, commitPartial: true)
    }

    /// seek 后音频不连续：旧识别上下文作废，清空 + flush 后重开，
    /// 避免字幕串话。暂停态 seek 只清不启动，播放时再启动。
    func discontinuity() {
        guard isEnabled else { return }
        stopRecognition(clearText: true, commitPartial: false)
        requestAuthorizationAndStart()
    }

    // MARK: - 权限与引擎选择

    private func requestAuthorizationAndStart() {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            stateLock.lock(); authorized = true; stateLock.unlock()
            ensureEngine()
        case .notDetermined:
            setStatus("正在请求语音识别权限…")
            SFSpeechRecognizer.requestAuthorization { [weak self] status in
                guard let self else { return }
                if status == .authorized {
                    self.stateLock.lock(); self.authorized = true; self.stateLock.unlock()
                    self.ensureEngine()
                } else {
                    self.setStatus("未获得语音识别权限，可在系统设置中开启后重试")
                }
            }
        default:
            setStatus("未获得语音识别权限，可在系统设置中开启后重试")
        }
    }

    /// tap 是否已挂在当前条目上（stateLock 内调用）。
    private func tapReadyLocked() -> Bool {
        guard let attachedItem else { return false }
        return tapInstalledItem === attachedItem
    }

    /// 引擎启动总入口：条件不齐只给状态提示并等待对应事件再调
    /// （tap 装好/开始播放/授权完成都会再调到这里）。
    private func ensureEngine() {
        stateLock.lock()
        let canRun = isEnabled && playing && authorized
        let waitingForPlay = isEnabled && !playing && authorized
        let tapReady = tapReadyLocked()
        let busy = activeEngine != .none || analyzerStarting
        let analyzerBlocked = analyzerUnavailable
        let downloading = analyzerDownloadInFlight
        stateLock.unlock()

        if waitingForPlay { setStatus("播放后开始识别") }
        guard canRun, !busy else { return }
        guard tapReady else {
            // 启动等 tap 就绪：音频还没开始取流，建任务只会空转丢开头。
            setStatus("正在准备字幕取流…")
            return
        }
        if #available(iOS 26.0, *), !analyzerBlocked {
            if downloading {
                // 模型后台下载中：先 SFSpeech 出字，装好后自动切换。
                startSFSpeech()
                setStatus("正在下载字幕模型，先用基础识别…")
            } else {
                beginAnalyzerAttempt()
            }
        } else {
            startSFSpeech()
        }
    }

    // MARK: - SpeechAnalyzer 引擎（iOS 26+ 首选）

    @available(iOS 26.0, *)
    private func beginAnalyzerAttempt() {
        stateLock.lock()
        guard activeEngine == .none, !analyzerStarting, !analyzerUnavailable else {
            stateLock.unlock()
            return
        }
        analyzerStarting = true
        generation += 1
        let gen = generation
        stateLock.unlock()
        Task { [weak self] in
            await self?.runAnalyzerAttempt(generation: gen)
        }
    }

    @available(iOS 26.0, *)
    private func runAnalyzerAttempt(generation gen: Int) async {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(
                  equivalentTo: Locale(identifier: "zh-CN")) else {
            analyzerFailed(generation: gen)
            return
        }
        stateLock.lock()
        analyzerLocale = locale
        let knownInstalled = analyzerAssetInstalled
        stateLock.unlock()

        let installed: Bool
        if knownInstalled {
            installed = true
        } else {
            let locales = await SpeechTranscriber.installedLocales
            installed = locales.contains {
                $0.identifier(.bcp47) == locale.identifier(.bcp47)
            }
            if installed {
                stateLock.lock(); analyzerAssetInstalled = true; stateLock.unlock()
            }
        }

        if installed {
            await startAnalyzerSession(locale: locale, generation: gen)
            return
        }

        // 资产未装：先 SFSpeech 兜底出字（不让用户等下载），
        // 后台单飞下载；容器配额未知，失败锁存降级、不反复重试。
        stateLock.lock()
        let stillCurrent = generation == gen && isEnabled && playing && tapReadyLocked()
        if stillCurrent {
            analyzerStarting = false
            analyzerDownloadInFlight = true
        }
        stateLock.unlock()
        guard stillCurrent else {
            stateLock.lock()
            if generation == gen { analyzerStarting = false }
            stateLock.unlock()
            return
        }
        startSFSpeech()
        setStatus("正在下载字幕模型，先用基础识别…")
        do {
            let probe = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
            if let installRequest = try await AssetInventory.assetInstallationRequest(
                supporting: [probe]) {
                try await installRequest.downloadAndInstall()
            }
            stateLock.lock()
            analyzerDownloadInFlight = false
            analyzerAssetInstalled = true
            let shouldSwitch = isEnabled && playing && tapReadyLocked()
                && activeEngine == .sfSpeech && !analyzerUnavailable
            stateLock.unlock()
            guard shouldSwitch else { return }
            // 切换：提交 SFSpeech 尾巴、flush 环缓冲（旧引擎已消费的
            // 音频不重喂），Analyzer 从当前音频接续，已显示行保留。
            commitPartialAsLine()
            teardownSFSpeech()
            sink.flush()
            stateLock.lock()
            analyzerStarting = true
            generation += 1
            let switchGen = generation
            stateLock.unlock()
            await startAnalyzerSession(locale: locale, generation: switchGen)
        } catch {
            stateLock.lock()
            analyzerDownloadInFlight = false
            analyzerUnavailable = true
            let sfRunning = activeEngine == .sfSpeech
            stateLock.unlock()
            if sfRunning {
                setStatus("字幕模型下载失败，已用基础识别")
            }
        }
    }

    @available(iOS 26.0, *)
    private func startAnalyzerSession(locale: Locale, generation gen: Int) async {
        do {
            // progressiveTranscription = volatileResults + fastResults，
            // 为实时字幕的低延迟预设。
            let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(
                compatibleWith: [transcriber]) else {
                throw EngineError.unavailable
            }
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            // 预热模型，避免首批音频等模型加载。
            try await analyzer.prepareToAnalyze(in: format)
            let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
            let registered = registerAnalyzer(
                generation: gen,
                format: format,
                yield: { buffer in continuation.yield(AnalyzerInput(buffer: buffer)) },
                cancel: {
                    continuation.finish()
                    Task { await analyzer.cancelAndFinishNow() }
                })
            guard registered else {
                // 准备期间已被暂停/seek/切章抢占：取消本次会话，
                // 新状态会由对应事件重新 ensureEngine。
                continuation.finish()
                await analyzer.cancelAndFinishNow()
                return
            }
            let resultsTask = Task { [weak self] in
                do {
                    for try await result in transcriber.results {
                        self?.handleAnalyzerResult(
                            text: String(result.text.characters),
                            isFinal: result.isFinal,
                            generation: gen)
                    }
                    self?.analyzerStreamEnded(generation: gen)
                } catch {
                    self?.analyzerStreamEnded(generation: gen)
                }
            }
            stateLock.lock()
            if generation == gen, activeEngine == .analyzer {
                analyzerResultsTask = resultsTask
            } else {
                resultsTask.cancel()
            }
            stateLock.unlock()
            // 注册后再 start：期间 drain 喂入的 buffer 由 AsyncStream
            // 排队，start 后按序消费，不丢开头。
            try await analyzer.start(inputSequence: stream)
            setStatus(nil)
            updateGate()
            startDrainTimer()
        } catch {
            analyzerFailed(generation: gen)
        }
    }

    private func registerAnalyzer(
        generation gen: Int,
        format: AVAudioFormat,
        yield: @escaping (AVAudioPCMBuffer) -> Void,
        cancel: @escaping () -> Void
    ) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard generation == gen, isEnabled, playing, tapReadyLocked(),
              activeEngine == .none else {
            if generation == gen { analyzerStarting = false }
            return false
        }
        activeEngine = .analyzer
        analyzerStarting = false
        analyzerYield = yield
        analyzerCancel = cancel
        analyzerFormat = format
        committedPrefix = 0
        consecutiveFailures = 0
        return true
    }

    private func handleAnalyzerResult(text: String, isFinal: Bool, generation gen: Int) {
        stateLock.lock()
        let isCurrent = generation == gen && activeEngine == .analyzer
        if isCurrent { consecutiveFailures = 0 }
        stateLock.unlock()
        guard isCurrent else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isFinal {
            // final 段落提交为行（过长按标点/长度切分），清 volatile 尾巴。
            clearPartial()
            if !trimmed.isEmpty { appendLines(splitForDisplay(trimmed)) }
        } else {
            // volatile 是当前未定稿段落的整体替换；过长只显示尾部，
            // 不提前提交（volatile 还会改写前文）。
            schedulePartial(displayTail(trimmed))
        }
    }

    /// 结果流自行结束/出错且仍是当前会话 = Analyzer 运行失败，降级。
    /// 主动 teardown 时 generation 已递增，这里自动忽略。
    private func analyzerStreamEnded(generation gen: Int) {
        stateLock.lock()
        let isCurrent = generation == gen && activeEngine == .analyzer
        stateLock.unlock()
        guard isCurrent else { return }
        analyzerFailed(generation: gen)
    }

    /// Analyzer 不可用/下载失败/启动失败/运行失败的统一降级：
    /// 锁存（本次开启周期不再重试）+ 立即切优化版 SFSpeech。
    private func analyzerFailed(generation gen: Int) {
        stateLock.lock()
        let isCurrent = generation == gen
        if isCurrent {
            analyzerUnavailable = true
            analyzerStarting = false
        }
        let canFallback = isCurrent && isEnabled && playing && tapReadyLocked()
        stateLock.unlock()
        guard isCurrent else { return }
        teardownAnalyzer()
        guard canFallback else { return }
        startSFSpeech()
        setStatus("已切换基础识别")
    }

    private func teardownAnalyzer() {
        stateLock.lock()
        let cancel = analyzerCancel
        let resultsTask = analyzerResultsTask
        analyzerYield = nil
        analyzerCancel = nil
        analyzerFormat = nil
        analyzerResultsTask = nil
        if activeEngine == .analyzer { activeEngine = .none }
        generation += 1
        stateLock.unlock()
        resultsTask?.cancel()
        cancel?()
        queue.async { [weak self] in self?.converter?.reset() }
    }

    // MARK: - SFSpeech 降级引擎（优化版）

    private func startSFSpeech() {
        stateLock.lock()
        let canRun = isEnabled && playing && authorized && tapReadyLocked()
            && activeEngine == .none && !analyzerStarting
        stateLock.unlock()
        guard canRun else { return }

        if recognizer == nil {
            recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
        }
        guard let recognizer, recognizer.isAvailable else {
            setStatus("当前设备暂不支持中文语音识别")
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        // 端侧优先：支持就强制端侧（不上传音频）；不支持才走服务器。
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        // unspecified 而非 dictation：听书是长音频连续语音，
        // dictation 模式在实机上明显更慢。
        request.taskHint = .unspecified
        request.addsPunctuation = true

        stateLock.lock()
        // 复检：建 request 期间可能已被暂停/seek 抢占。
        guard isEnabled, playing, tapReadyLocked(), activeEngine == .none else {
            stateLock.unlock()
            return
        }
        generation += 1
        let gen = generation
        activeEngine = .sfSpeech
        self.request = request
        committedPrefix = 0
        stateLock.unlock()

        let task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            self.handleSFResult(result: result, error: error, generation: gen)
        }
        stateLock.lock()
        // 期间可能已被 stop/rotate 抢占：只登记仍是当前代的任务。
        if generation == gen, activeEngine == .sfSpeech {
            self.task = task
        } else {
            task.cancel()
        }
        stateLock.unlock()

        setStatus(nil)
        updateGate()
        startDrainTimer()
        scheduleRotation(onDevice: recognizer.supportsOnDeviceRecognition, generation: gen)
    }

    private func handleSFResult(result: SFSpeechRecognitionResult?, error: Error?, generation gen: Int) {
        stateLock.lock()
        let isCurrent = generation == gen && activeEngine == .sfSpeech
        stateLock.unlock()
        guard isCurrent else { return }

        if let result {
            stateLock.lock(); consecutiveFailures = 0; stateLock.unlock()
            let text = result.bestTranscription.formattedString
            if result.isFinal {
                commitSFFinal(text)
                rotateSF(generation: gen)
            } else {
                updateSFPartial(text)
            }
            return
        }
        if error != nil {
            // 识别任务出错（超时/无语音/网络）：有限次自动重开，
            // 连续失败则停下给友好提示，不崩、不影响播放。
            // 重开间隙音频留在环形槽排队，不丢。
            stateLock.lock()
            consecutiveFailures += 1
            let failures = consecutiveFailures
            stateLock.unlock()
            if failures >= 3 {
                stopRecognition(clearText: false, commitPartial: true)
                setStatus("字幕识别暂时不可用，播放不受影响")
            } else {
                rotateSF(generation: gen, delay: 1.0)
            }
        }
    }

    /// 轮换识别任务：端侧 75 秒（原 240 秒任务越长 partial 越慢）、
    /// 服务器 50 秒（单任务约 1 分钟上限）。轮换时提交当前 partial
    /// 为一行；间隙音频在环形槽排队，新任务起来后按序喂入。
    private func scheduleRotation(onDevice: Bool, generation gen: Int) {
        rotateWork?.cancel()
        let interval: TimeInterval = onDevice ? 75 : 50
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.commitPartialAsLine()
            self.rotateSF(generation: gen)
        }
        rotateWork = work
        queue.asyncAfter(deadline: .now() + interval, execute: work)
    }

    private func rotateSF(generation gen: Int, delay: TimeInterval = 0) {
        stateLock.lock()
        guard generation == gen, activeEngine == .sfSpeech else {
            stateLock.unlock()
            return
        }
        stateLock.unlock()
        teardownSFSpeech()
        if delay > 0 {
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.startSFSpeech()
            }
        } else {
            startSFSpeech()
        }
    }

    private func teardownSFSpeech() {
        rotateWork?.cancel()
        rotateWork = nil
        stateLock.lock()
        let oldTask = task
        let oldRequest = request
        task = nil
        request = nil
        if activeEngine == .sfSpeech { activeEngine = .none }
        committedPrefix = 0
        generation += 1
        stateLock.unlock()
        oldRequest?.endAudio()
        oldTask?.cancel()
    }

    // MARK: - 停止（暂停/seek/切章/关闭共用）

    private func stopRecognition(clearText: Bool, commitPartial: Bool) {
        if commitPartial { commitPartialAsLine() }
        drainTimer?.cancel()
        drainTimer = nil
        stateLock.lock()
        analyzerStarting = false
        generation += 1
        stateLock.unlock()
        teardownSFSpeech()
        teardownAnalyzer()
        // flush 环缓冲：旧位置/旧章音频绝不喂给新会话。
        sink.flush()
        clearPartial()
        updateGate()
        if clearText { clearTranscript() }
    }

    private func updateGate() {
        stateLock.lock()
        // 闸门与识别任务解耦：引擎准备/轮换间隙照常取流排队。
        let gate = isEnabled && playing && tapReadyLocked()
        stateLock.unlock()
        sink.setEnabled(gate)
    }

    // MARK: - 文本拼装

    /// SFSpeech partial 是本任务累计文本：已提交前缀不再显示；
    /// 尾巴过长时按标点切行提交，无标点按长度兜底切，避免整段挤满。
    private func updateSFPartial(_ fullText: String) {
        stateLock.lock()
        var prefix = committedPrefix
        stateLock.unlock()
        var tail = String(fullText.dropFirst(min(prefix, fullText.count)))
        while tail.count > Self.maxLineLength {
            let cutLength = Self.cutLength(in: tail)
            let line = String(tail.prefix(cutLength))
            prefix += cutLength
            tail = String(tail.dropFirst(cutLength))
            appendLines([line])
        }
        stateLock.lock(); committedPrefix = prefix; stateLock.unlock()
        schedulePartial(tail)
    }

    private func commitSFFinal(_ fullText: String) {
        stateLock.lock()
        let prefix = committedPrefix
        stateLock.unlock()
        let tail = String(fullText.dropFirst(min(prefix, fullText.count)))
        clearPartial()
        if !tail.isEmpty { appendLines(splitForDisplay(tail)) }
    }

    /// 在前 maxLineLength 字内找最后一个句读标点切分；
    /// 找不到（或太靠前）按长度硬切兜底。
    private static func cutLength(in text: String) -> Int {
        let window = text.prefix(maxLineLength)
        if let cut = window.lastIndex(where: { "。！？；，、".contains($0) }) {
            let length = window.distance(from: window.startIndex, to: cut) + 1
            if length >= 30 { return length }
        }
        return maxLineLength
    }

    private func splitForDisplay(_ text: String) -> [String] {
        var rest = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var pieces: [String] = []
        while rest.count > Self.maxLineLength {
            let cutLength = Self.cutLength(in: rest)
            pieces.append(String(rest.prefix(cutLength)))
            rest = String(rest.dropFirst(cutLength))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if !rest.isEmpty { pieces.append(rest) }
        return pieces
    }

    /// volatile 过长只显示尾部：取末尾 maxLineLength 字，
    /// 前半有标点则从标点后开始，避免半句开头。
    private func displayTail(_ text: String) -> String {
        guard text.count > Self.maxLineLength else { return text }
        var tail = String(text.suffix(Self.maxLineLength))
        let head = tail.prefix(Self.maxLineLength / 2)
        if let cut = head.lastIndex(where: { "。！？；".contains($0) }) {
            tail = String(tail[tail.index(after: cut)...])
        }
        return tail
    }

    /// partial 尾随节流：距上次刷新不足 0.09 秒时不丢弃，
    /// 排一个尾随刷新把最新尾巴补上（原丢弃式节流会丢句尾）。
    private func schedulePartial(_ text: String) {
        stateLock.lock()
        latestPartialText = text
        pendingPartial = text
        pendingPartialGeneration = textGeneration
        let elapsed = Date().timeIntervalSince(lastUIUpdate)
        if elapsed >= Self.partialThrottle {
            lastUIUpdate = Date()
            pendingPartial = nil
            partialWork?.cancel()
            partialWork = nil
            stateLock.unlock()
            DispatchQueue.main.async { self.partial = text }
            return
        }
        if partialWork == nil {
            let work = DispatchWorkItem { [weak self] in self?.flushPendingPartial() }
            partialWork = work
            queue.asyncAfter(deadline: .now() + (Self.partialThrottle - elapsed), execute: work)
        }
        stateLock.unlock()
    }

    private func flushPendingPartial() {
        stateLock.lock()
        partialWork = nil
        guard let text = pendingPartial,
              pendingPartialGeneration == textGeneration else {
            pendingPartial = nil
            stateLock.unlock()
            return
        }
        pendingPartial = nil
        lastUIUpdate = Date()
        stateLock.unlock()
        DispatchQueue.main.async { self.partial = text }
    }

    private func clearPartial() {
        stateLock.lock()
        textGeneration += 1
        latestPartialText = ""
        pendingPartial = nil
        partialWork?.cancel()
        partialWork = nil
        stateLock.unlock()
        DispatchQueue.main.async { self.partial = "" }
    }

    private func commitPartialAsLine() {
        stateLock.lock()
        let text = latestPartialText
        stateLock.unlock()
        guard !text.isEmpty else { return }
        clearPartial()
        appendLines(splitForDisplay(text))
    }

    private func appendLines(_ texts: [String]) {
        let cleaned = texts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return }
        DispatchQueue.main.async {
            for text in cleaned {
                self.nextLineID += 1
                self.lines.append(LiveSubtitleLine(id: self.nextLineID, text: text))
            }
            if self.lines.count > Self.maxRetainedLines {
                self.lines.removeFirst(self.lines.count - Self.maxRetainedLines)
            }
        }
    }

    private func clearTranscript() {
        DispatchQueue.main.async { self.lines = [] }
    }

    private func setStatus(_ text: String?) {
        DispatchQueue.main.async { self.statusText = text }
    }

    // MARK: - PCM 消费（串行队列）

    private func startDrainTimer() {
        guard drainTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
        timer.setEventHandler { [weak self] in self?.drainSink() }
        timer.resume()
        drainTimer = timer
    }

    private func drainSink() {
        stateLock.lock()
        let engine = activeEngine
        let sfRequest = request
        let yield = analyzerYield
        let format = analyzerFormat
        stateLock.unlock()
        // 无消费端（轮换间隙/引擎切换）：不 drain，音频留在环形槽
        // 排队，新引擎起来后按序喂入，不丢。
        let hasConsumer = (engine == .sfSpeech && sfRequest != nil)
            || (engine == .analyzer && yield != nil && format != nil)
        guard hasConsumer else { return }

        let chunks = sink.drain()
        guard !chunks.isEmpty else { return }
        // 同采样率的槽合并成单个 buffer 再 append/yield，
        // 避免小粒度 append 的调度开销；采样率变化处分段。
        var group: [Float] = []
        var groupRate: Double = 0
        func flushGroup() {
            guard !group.isEmpty, groupRate > 0,
                  let buffer = Self.makeMonoBuffer(samples: group, sampleRate: groupRate)
            else { return }
            if engine == .sfSpeech {
                sfRequest?.append(buffer)
            } else if let yield, let format,
                      let converted = convertForAnalyzer(buffer, to: format) {
                yield(converted)
            }
            group = []
        }
        for chunk in chunks {
            if chunk.sampleRate != groupRate {
                flushGroup()
                groupRate = chunk.sampleRate
            }
            group.append(contentsOf: chunk.samples)
        }
        flushGroup()
    }

    private static func makeMonoBuffer(samples: [Float], sampleRate: Double) -> AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: sampleRate,
                                         channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(
                  pcmFormat: format,
                  frameCapacity: AVAudioFrameCount(samples.count))
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        if let channel = buffer.floatChannelData?[0] {
            samples.withUnsafeBufferPointer { src in
                if let base = src.baseAddress {
                    channel.update(from: base, count: samples.count)
                }
            }
        }
        return buffer
    }

    /// tap PCM（mono Float32，采样率随音源）转 Analyzer 要求格式。
    /// 只在消费队列调用；converter 会话级复用，输入采样率或目标
    /// 格式变化才重建。每块新建输出 buffer（Analyzer 异步消费，
    /// 复用会被覆盖）。转换失败丢弃该块并重置 converter，
    /// 下一块自愈，不拖垮会话。
    private func convertForAnalyzer(_ input: AVAudioPCMBuffer, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        if input.format.sampleRate == format.sampleRate,
           input.format.channelCount == format.channelCount,
           input.format.commonFormat == format.commonFormat,
           input.format.isInterleaved == format.isInterleaved {
            return input
        }
        if converter == nil || converterInputRate != input.format.sampleRate
            || converterOutputFormat !== format {
            converter = AVAudioConverter(from: input.format, to: format)
            converterInputRate = input.format.sampleRate
            converterOutputFormat = format
        }
        guard let converter else { return nil }
        let ratio = format.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount(Double(input.frameLength) * ratio) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity)
        else { return nil }
        var fed = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, outStatus in
            if fed {
                outStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            outStatus.pointee = .haveData
            return input
        }
        guard status != .error, output.frameLength > 0 else {
            converter.reset()
            return nil
        }
        return output
    }

    // MARK: - Tap 安装

    private func installTap(on item: AVPlayerItem) {
        stateLock.lock()
        let already = tapInstalledItem === item || installingItem === item
        if !already { installingItem = item }
        stateLock.unlock()
        guard !already else { return }
        // 轨道异步加载：拿到音频轨 trackID 才能建 audioMix 输入参数。
        Task { [weak self] in
            guard let self else { return }
            let tracks = try? await item.asset.loadTracks(withMediaType: .audio)
            await MainActor.run {
                self.stateLock.lock()
                if self.installingItem === item { self.installingItem = nil }
                let stillCurrent = self.attachedItem === item && self.isEnabled
                self.stateLock.unlock()
                guard stillCurrent else { return }
                guard let track = tracks?.first else {
                    self.setStatus("字幕取流失败，播放不受影响")
                    return
                }
                var callbacks = MTAudioProcessingTapCallbacks(
                    version: kMTAudioProcessingTapCallbacksVersion_0,
                    clientInfo: Unmanaged.passRetained(self.sink).toOpaque(),
                    init: subtitleTapInit,
                    finalize: subtitleTapFinalize,
                    prepare: subtitleTapPrepare,
                    unprepare: subtitleTapUnprepare,
                    process: subtitleTapProcess)
                var tap: MTAudioProcessingTap?
                // PreEffects：拿音量/淡出处理前的原始电平，睡眠淡出、
                // 音量均衡增益不影响识别音量。
                let status = MTAudioProcessingTapCreate(
                    kCFAllocatorDefault, &callbacks,
                    kMTAudioProcessingTapCreationFlag_PreEffects, &tap)
                guard status == noErr, let tap else {
                    // tap 建不出来只影响字幕，播放照常。
                    self.setStatus("字幕取流失败，播放不受影响")
                    return
                }
                let params = AVMutableAudioMixInputParameters()
                params.trackID = track.trackID
                params.audioTapProcessor = tap
                let mix = AVMutableAudioMix()
                mix.inputParameters = [params]
                item.audioMix = mix
                self.stateLock.lock()
                self.tapInstalledItem = item
                self.stateLock.unlock()
                // tap 就绪才开闸取流并启动识别（启动等 tap 就绪）。
                self.updateGate()
                self.requestAuthorizationAndStart()
            }
        }
    }
}

// MARK: - Tap 样本汇（实时线程写、消费队列读）

/// 预分配环形槽：process 回调只混音 + memcpy，不做大分配。
/// 槽满时丢最旧（字幕宁可跳字，不可堵音频线程）。
/// 容量 64×16384 采样 ≈ 48kHz 下约 22 秒，足够覆盖轮换间隙与
/// 引擎准备期排队。
final class SubtitleTapSink: @unchecked Sendable {
    struct Chunk {
        let samples: [Float]
        let sampleRate: Double
    }

    private let lock = NSLock()
    private var enabledFlag = false
    private var sampleRate: Double = 0
    private var channels: Int = 1
    private var isFloat = true
    private var isInterleaved = false
    private var bitsPerChannel: Int = 32

    private static let slotCount = 64
    private static let slotCapacity = 16_384
    private var slots: [[Float]] = Array(
        repeating: [Float](repeating: 0, count: slotCapacity), count: slotCount)
    private var slotLengths = [Int](repeating: 0, count: slotCount)
    private var writeIndex = 0
    private var readIndex = 0
    private var filled = 0

    func setEnabled(_ enabled: Bool) {
        lock.lock(); enabledFlag = enabled; lock.unlock()
    }

    /// 清空已排队音频（seek/切章/暂停/引擎切换）：旧音频不喂新会话。
    func flush() {
        lock.lock()
        filled = 0
        readIndex = writeIndex
        lock.unlock()
    }

    func prepare(format: AudioStreamBasicDescription) {
        lock.lock()
        if sampleRate != 0, sampleRate != format.mSampleRate {
            // 采样率变化：旧格式排队音频作废，避免混喂。
            filled = 0
            readIndex = writeIndex
        }
        sampleRate = format.mSampleRate
        channels = max(1, Int(format.mChannelsPerFrame))
        isFloat = format.mFormatFlags & kAudioFormatFlagIsFloat != 0
        isInterleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        bitsPerChannel = Int(format.mBitsPerChannel)
        lock.unlock()
    }

    /// 实时音频线程调用：把 bufferList 混成 mono Float32 写进环形槽。
    func process(bufferList: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard enabledFlag, frames > 0 else { return }
        let list = UnsafeMutableAudioBufferListPointer(bufferList)
        guard !list.isEmpty else { return }

        var offset = 0
        while offset < frames {
            let count = min(Self.slotCapacity, frames - offset)
            // 槽满丢最旧，保证写入永不阻塞。
            if filled == Self.slotCount {
                readIndex = (readIndex + 1) % Self.slotCount
                filled -= 1
            }
            for i in 0..<count {
                slots[writeIndex][i] = monoSample(list: list, frame: offset + i)
            }
            slotLengths[writeIndex] = count
            writeIndex = (writeIndex + 1) % Self.slotCount
            filled += 1
            offset += count
        }
    }

    private func monoSample(list: UnsafeMutableAudioBufferListPointer, frame: Int) -> Float {
        var sum: Float = 0
        var used = 0
        if isInterleaved {
            guard let data = list[0].mData else { return 0 }
            for ch in 0..<channels {
                sum += sample(data: data, index: frame * channels + ch)
                used += 1
            }
        } else {
            for buffer in list {
                guard let data = buffer.mData else { continue }
                sum += sample(data: data, index: frame)
                used += 1
            }
        }
        return used > 0 ? sum / Float(used) : 0
    }

    private func sample(data: UnsafeMutableRawPointer, index: Int) -> Float {
        if isFloat {
            return data.assumingMemoryBound(to: Float.self)[index]
        }
        if bitsPerChannel == 16 {
            return Float(data.assumingMemoryBound(to: Int16.self)[index]) / 32768.0
        }
        if bitsPerChannel == 32 {
            return Float(data.assumingMemoryBound(to: Int32.self)[index]) / 2147483648.0
        }
        return 0
    }

    func drain() -> [Chunk] {
        lock.lock()
        defer { lock.unlock() }
        guard filled > 0, sampleRate > 0 else {
            filled = 0
            readIndex = writeIndex
            return []
        }
        var chunks: [Chunk] = []
        while filled > 0 {
            let length = slotLengths[readIndex]
            chunks.append(Chunk(samples: Array(slots[readIndex][..<length]),
                                sampleRate: sampleRate))
            readIndex = (readIndex + 1) % Self.slotCount
            filled -= 1
        }
        return chunks
    }
}

// MARK: - Tap C 回调（clientInfo = SubtitleTapSink，finalize 释放）

private func subtitleTapInit(
    tap: MTAudioProcessingTap,
    clientInfo: UnsafeMutableRawPointer?,
    tapStorageOut: UnsafeMutablePointer<UnsafeMutableRawPointer?>
) {
    tapStorageOut.pointee = clientInfo
}

private func subtitleTapFinalize(tap: MTAudioProcessingTap) {
    let storage = MTAudioProcessingTapGetStorage(tap)
    Unmanaged<SubtitleTapSink>.fromOpaque(storage).release()
}

private func subtitleTapPrepare(
    tap: MTAudioProcessingTap,
    maxFrames: CMItemCount,
    processingFormat: UnsafePointer<AudioStreamBasicDescription>
) {
    let storage = MTAudioProcessingTapGetStorage(tap)
    Unmanaged<SubtitleTapSink>.fromOpaque(storage)
        .takeUnretainedValue()
        .prepare(format: processingFormat.pointee)
}

private func subtitleTapUnprepare(tap: MTAudioProcessingTap) {}

private func subtitleTapProcess(
    tap: MTAudioProcessingTap,
    numberFrames: CMItemCount,
    flags: MTAudioProcessingTapFlags,
    bufferListInOut: UnsafeMutablePointer<AudioBufferList>,
    numberFramesOut: UnsafeMutablePointer<CMItemCount>,
    flagsOut: UnsafeMutablePointer<MTAudioProcessingTapFlags>
) {
    // 先取源音频保证播放链路原样通过，再旁路拷贝给字幕。
    let status = MTAudioProcessingTapGetSourceAudio(
        tap, numberFrames, bufferListInOut, flagsOut, nil, numberFramesOut)
    guard status == noErr else { return }
    let storage = MTAudioProcessingTapGetStorage(tap)
    Unmanaged<SubtitleTapSink>.fromOpaque(storage)
        .takeUnretainedValue()
        .process(bufferList: bufferListInOut, frames: Int(numberFramesOut.pointee))
}
