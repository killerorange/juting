import AVFoundation
import Foundation
import MediaToolbox
import Speech

/// 边听边看字幕引擎。
///
/// 取流路线：`MTAudioProcessingTap` 挂当前 `AVPlayerItem.audioMix`，直接拿
/// 播放器正在播的 PCM——零额外网络请求，不与在线流并发下载抢带宽
/// （v1.0.8 在线章禁预缓存的修复不回退；分段下载转写路线因此否决）。
/// 识别用 `SFSpeechRecognizer` zh-CN：设备支持端侧识别时强制端侧，
/// 不支持时走苹果服务器识别。关闭/暂停即停任务、关闸门，不耗电。
///
/// 线程模型：
/// - tap process 回调在实时音频线程：只做 mono 混音 + memcpy 进预分配
///   环形槽（短临界区），不分配大内存、不调识别 API。
/// - 消费定时器在串行队列把槽拼成 `AVAudioPCMBuffer` 喂识别请求。
/// - UI 状态（lines/partial/statusText）只在主队列写，节流 0.25 秒。
@Observable
final class LiveSubtitleEngine: @unchecked Sendable {

    // MARK: - UI 状态（主队列写）

    private(set) var isEnabled: Bool
    private(set) var lines: [String] = []
    private(set) var partial: String = ""
    /// 友好提示（未授权/不支持/识别中断）；nil 表示正常识别中。
    private(set) var statusText: String?

    // MARK: - 内部状态

    private let sink = SubtitleTapSink()
    private let queue = DispatchQueue(label: "juting.live-subtitles")
    private let stateLock = NSLock()
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var drainTimer: DispatchSourceTimer?
    private var rotateWork: DispatchWorkItem?
    private var generation = 0
    private var consecutiveFailures = 0
    private var committedPrefix = 0
    private var lastUIUpdate = Date.distantPast
    private var playing = false
    private var authorized = false
    private weak var attachedItem: AVPlayerItem?
    private var tapInstalledItem: AVPlayerItem?

    private static let enabledKey = "live_subtitles_enabled"

    init() {
        isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
    }

    // MARK: - 开关

    func setEnabled(_ enabled: Bool) {
        stateLock.lock()
        let changed = isEnabled != enabled
        stateLock.unlock()
        guard changed else { return }
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
        // 同步置位（调用方为播放页主线程）：后续 startRecognition 立即读它，
        // 异步置位会让首次开启因读到旧值而不启动。
        isEnabled = enabled
        if enabled {
            requestAuthorizationAndStart()
            if let item = attachedItem { installTap(on: item) }
        } else {
            // 只关闸门停任务，不摘 audioMix：中途摘除会让播放器重准备轨道
            // 出现卡顿；tap 留着但 process 直接 return，零处理开销。
            // 下一章装载时若仍关闭则根本不挂 tap。
            stopRecognition(clearText: true)
        }
    }

    // MARK: - 播放器钩子（PlaybackManager 调用）

    /// 每章装载（含重试/镜像重建的新条目）都告知当前条目；
    /// 字幕开着才挂 tap，关着只记引用以便中途开启时挂载。
    func attach(item: AVPlayerItem) {
        stateLock.lock()
        let isNewItem = attachedItem !== item
        attachedItem = item
        stateLock.unlock()
        guard isNewItem else { return }
        clearTranscript()
        if isEnabled {
            installTap(on: item)
            restartRecognition()
        }
    }

    func detach() {
        stateLock.lock()
        attachedItem = nil
        tapInstalledItem = nil
        stateLock.unlock()
        stopRecognition(clearText: true)
    }

    func resume() {
        stateLock.lock(); playing = true; stateLock.unlock()
        updateGate()
        if isEnabled { requestAuthorizationAndStart() }
    }

    func suspend() {
        stateLock.lock(); playing = false; stateLock.unlock()
        updateGate()
        stopRecognition(clearText: false)
    }

    /// seek 后音频不连续：旧识别上下文作废，清空重开，避免字幕串话。
    func discontinuity() {
        guard isEnabled else { return }
        clearTranscript()
        restartRecognition()
    }

    // MARK: - 权限与识别任务

    private func requestAuthorizationAndStart() {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            stateLock.lock(); authorized = true; stateLock.unlock()
            startRecognition()
        case .notDetermined:
            setStatus("正在请求语音识别权限…")
            SFSpeechRecognizer.requestAuthorization { [weak self] status in
                guard let self else { return }
                if status == .authorized {
                    self.stateLock.lock(); self.authorized = true; self.stateLock.unlock()
                    self.startRecognition()
                } else {
                    self.setStatus("未获得语音识别权限，可在系统设置中开启后重试")
                }
            }
        default:
            setStatus("未获得语音识别权限，可在系统设置中开启后重试")
        }
    }

    private func startRecognition() {
        stateLock.lock()
        let shouldRun = isEnabled && playing && authorized && task == nil
        let waitingForPlay = isEnabled && !playing && authorized
        stateLock.unlock()
        if waitingForPlay { setStatus("播放后开始识别") }
        guard shouldRun else { return }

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
        request.taskHint = .dictation
        if #available(iOS 16.0, *) { request.addsPunctuation = true }

        stateLock.lock()
        generation += 1
        let gen = generation
        self.request = request
        committedPrefix = 0
        stateLock.unlock()

        let task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            self.handleResult(result: result, error: error, generation: gen)
        }
        stateLock.lock()
        // 期间可能已被 stop/restart 抢占：只登记仍是当前代的任务。
        if generation == gen { self.task = task } else { task.cancel() }
        stateLock.unlock()

        setStatus(nil)
        updateGate()
        startDrainTimer()
        scheduleRotation(onDevice: recognizer.supportsOnDeviceRecognition, generation: gen)
    }

    private func handleResult(result: SFSpeechRecognitionResult?, error: Error?, generation gen: Int) {
        stateLock.lock()
        let isCurrent = generation == gen
        stateLock.unlock()
        guard isCurrent else { return }

        if let result {
            stateLock.lock(); consecutiveFailures = 0; stateLock.unlock()
            let text = result.bestTranscription.formattedString
            if result.isFinal {
                commitFinal(text)
                rotate(generation: gen)
            } else {
                updatePartial(text)
            }
            return
        }
        if error != nil {
            // 识别任务出错（超时/无语音/网络）：有限次自动重开，
            // 连续失败则停下给友好提示，不崩、不影响播放。
            stateLock.lock()
            consecutiveFailures += 1
            let failures = consecutiveFailures
            stateLock.unlock()
            if failures >= 3 {
                stopRecognition(clearText: false)
                setStatus("字幕识别暂时不可用，播放不受影响")
            } else {
                rotate(generation: gen, delay: 1.0)
            }
        }
    }

    /// 轮换识别任务：服务器识别单任务约 1 分钟上限，端侧放宽；
    /// 轮换时提交当前 partial 为一行，切分点至多少量丢字。
    private func scheduleRotation(onDevice: Bool, generation gen: Int) {
        rotateWork?.cancel()
        let interval: TimeInterval = onDevice ? 240 : 50
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.commitPartialAsLine()
            self.rotate(generation: gen)
        }
        rotateWork = work
        queue.asyncAfter(deadline: .now() + interval, execute: work)
    }

    private func rotate(generation gen: Int, delay: TimeInterval = 0) {
        stateLock.lock()
        guard generation == gen else { stateLock.unlock(); return }
        let oldTask = task
        let oldRequest = request
        task = nil
        request = nil
        generation += 1
        stateLock.unlock()
        oldRequest?.endAudio()
        oldTask?.cancel()
        if delay > 0 {
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.startRecognition()
            }
        } else {
            startRecognition()
        }
    }

    private func restartRecognition() {
        stateLock.lock()
        let gen = generation
        let hasTask = task != nil
        stateLock.unlock()
        if hasTask {
            rotate(generation: gen)
        } else if isEnabled {
            requestAuthorizationAndStart()
        }
    }

    private func stopRecognition(clearText: Bool) {
        rotateWork?.cancel()
        rotateWork = nil
        drainTimer?.cancel()
        drainTimer = nil
        stateLock.lock()
        generation += 1
        let oldTask = task
        let oldRequest = request
        task = nil
        request = nil
        committedPrefix = 0
        stateLock.unlock()
        oldRequest?.endAudio()
        oldTask?.cancel()
        updateGate()
        if clearText { clearTranscript() }
    }

    private func updateGate() {
        stateLock.lock()
        let gate = isEnabled && playing && task != nil
        stateLock.unlock()
        sink.setEnabled(gate)
    }

    // MARK: - 文本拼装（主队列）

    private func updatePartial(_ fullText: String) {
        // partial 是本任务累计文本：已提交前缀不再显示；
        // 尾巴过长时按最后一个标点切一行提交，避免一整段挤满字幕区。
        stateLock.lock()
        var prefix = committedPrefix
        stateLock.unlock()
        var tail = String(fullText.dropFirst(min(prefix, fullText.count)))
        if tail.count > 90, let cut = tail.lastIndex(where: { "。！？；".contains($0) }) {
            let line = String(tail[...cut])
            prefix += line.count
            tail = String(tail[tail.index(after: cut)...])
            stateLock.lock(); committedPrefix = prefix; stateLock.unlock()
            appendLine(line)
        }
        let now = Date()
        guard now.timeIntervalSince(lastUIUpdate) >= 0.25 else { return }
        lastUIUpdate = now
        DispatchQueue.main.async { self.partial = tail }
    }

    private func commitFinal(_ fullText: String) {
        stateLock.lock()
        let prefix = committedPrefix
        stateLock.unlock()
        let tail = String(fullText.dropFirst(min(prefix, fullText.count)))
        if !tail.isEmpty { appendLine(tail) }
        DispatchQueue.main.async { self.partial = "" }
    }

    private func commitPartialAsLine() {
        DispatchQueue.main.async {
            if !self.partial.isEmpty {
                self.lines.append(self.partial)
                if self.lines.count > 40 { self.lines.removeFirst(self.lines.count - 40) }
                self.partial = ""
            }
        }
    }

    private func appendLine(_ line: String) {
        DispatchQueue.main.async {
            self.lines.append(line)
            if self.lines.count > 40 { self.lines.removeFirst(self.lines.count - 40) }
        }
    }

    private func clearTranscript() {
        DispatchQueue.main.async {
            self.lines = []
            self.partial = ""
        }
    }

    private func setStatus(_ text: String?) {
        DispatchQueue.main.async { self.statusText = text }
    }

    // MARK: - PCM 消费

    private func startDrainTimer() {
        guard drainTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
        timer.setEventHandler { [weak self] in self?.drainSink() }
        timer.resume()
        drainTimer = timer
    }

    private func drainSink() {
        let chunks = sink.drain()
        guard !chunks.isEmpty else { return }
        stateLock.lock()
        let request = self.request
        stateLock.unlock()
        guard let request else { return }
        for chunk in chunks {
            guard chunk.sampleRate > 0,
                  let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                             sampleRate: chunk.sampleRate,
                                             channels: 1, interleaved: false),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                                frameCapacity: AVAudioFrameCount(chunk.samples.count))
            else { continue }
            buffer.frameLength = AVAudioFrameCount(chunk.samples.count)
            if let channel = buffer.floatChannelData?[0] {
                chunk.samples.withUnsafeBufferPointer { src in
                    if let base = src.baseAddress {
                        channel.update(from: base, count: chunk.samples.count)
                    }
                }
            }
            request.append(buffer)
        }
    }

    // MARK: - Tap 安装

    private func installTap(on item: AVPlayerItem) {
        stateLock.lock()
        let already = tapInstalledItem === item
        stateLock.unlock()
        guard !already else { return }
        // 轨道异步加载：拿到音频轨 trackID 才能建 audioMix 输入参数。
        Task { [weak self] in
            guard let self,
                  let tracks = try? await item.asset.loadTracks(withMediaType: .audio),
                  let track = tracks.first else { return }
            await MainActor.run {
                self.stateLock.lock()
                let stillCurrent = self.attachedItem === item && self.isEnabled
                self.stateLock.unlock()
                guard stillCurrent else { return }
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
                let params = AVMutableAudioMixInputParameters(trackID: track.trackID)
                params.audioTapProcessor = tap
                let mix = AVMutableAudioMix()
                mix.inputParameters = [params]
                item.audioMix = mix
                self.stateLock.lock()
                self.tapInstalledItem = item
                self.stateLock.unlock()
            }
        }
    }
}

// MARK: - Tap 样本汇（实时线程写、消费队列读）

/// 预分配环形槽：process 回调只混音 + memcpy，不做大分配。
/// 槽满时丢最旧（字幕宁可跳字，不可堵音频线程）。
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

    func prepare(format: AudioStreamBasicDescription) {
        lock.lock()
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
    if let storage = MTAudioProcessingTapGetStorage(tap) {
        Unmanaged<SubtitleTapSink>.fromOpaque(storage).release()
    }
}

private func subtitleTapPrepare(
    tap: MTAudioProcessingTap,
    maxFrames: CMItemCount,
    processingFormat: UnsafePointer<AudioStreamBasicDescription>
) {
    guard let storage = MTAudioProcessingTapGetStorage(tap) else { return }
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
    guard status == noErr,
          let storage = MTAudioProcessingTapGetStorage(tap) else { return }
    Unmanaged<SubtitleTapSink>.fromOpaque(storage)
        .takeUnretainedValue()
        .process(bufferList: bufferListInOut, frames: Int(numberFramesOut.pointee))
}
