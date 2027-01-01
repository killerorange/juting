import SwiftUI

/// Compatibility sheet using the same single-level countdown choices as Coda SleepTimerMenu.
struct SleepTimerSheet: View {
    @Binding var config: SleepTimerConfig
    let onApply: (SleepTimerConfig) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach([15, 30, 45, 60, 90], id: \.self) { minutes in
                    Button("\(minutes) 分钟") { apply(minutes: minutes) }
                        .checkmark(config.mode == .countdown && config.minutes == minutes)
                }
                if config.mode != .off {
                    Button("取消睡眠定时", role: .destructive) { apply(minutes: nil) }
                }
            }
            .navigationTitle("睡眠定时")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func apply(minutes: Int?) {
        var draft = config
        draft.mode = minutes == nil ? .off : .countdown
        if let minutes { draft.minutes = minutes }
        config = draft
        onApply(draft)
        dismiss()
    }
}

/// build 21 · 反馈 1：播放器设置面板（播放模式）。
/// build 25（对齐安卓 v1.3.0 item 8）：新增片头/片尾跳过两行时长选择器
/// （安卓 PlayerSettingsSheet + SkipSliderRow 等价移植：Slider 0–300 每 5 秒一档、
/// 0 显示「关闭」、底部说明文案），按书持久化（SkipSettingsStore）。
struct PlayerSettingsSheet: View {
    @Environment(\.appContainer) private var container
    @AppStorage("level_cached_audio") private var normalize = false
    @AppStorage("trim_cached_silence") private var trim = false
    @AppStorage("auto_rewind") private var rewind = true
    @AppStorage("rewind_seconds") private var back = 0
    @AppStorage("seek_step") private var step = 15
    /// 当前书片头跳过秒数（build 25）
    let introSec: Int
    /// 当前书片尾跳过秒数（build 25）
    let outroSec: Int
    /// build 25：拖动结束回调（对齐安卓 onValueChangeFinished）
    let onIntroChange: (Int) -> Void
    let onOutroChange: (Int) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                // build 27：删除播放模式分区（用户反馈精简设置面板）——
                // 播放模式枚举与 chapterFinishedAction 决策逻辑保留在 PlaybackManager，
                // 仅移除面板入口（PlayMode 相关行为回归不受影响，功能仍可用代码层调用）。
                // build 25（对齐安卓 PlayerSettingsSheet 面板形态）
                Section("收听偏好") {
                    Toggle("续听自动回退", isOn: $rewind)
                    if rewind {
                        Picker("回退时长", selection: $back) {
                            Text("自动").tag(0)
                            ForEach([3,5,10,15,20,30], id: \.self) { Text("\($0) 秒").tag($0) }
                        }
                    }
                    Picker("快进和后退", selection: $step) {
                        ForEach([5,10,15,30,60], id: \.self) { Text("\($0) 秒").tag($0) }
                    }
                }
                Section("已缓存章节 · 实验功能") {
                    Toggle("音量均衡", isOn: $normalize)
                        .onChange(of: normalize) { _, _ in container?.playbackManager.refreshAudioOptions() }
                    Toggle("跳过长静音", isOn: $trim)
                        .onChange(of: trim) { _, _ in container?.playbackManager.refreshAudioOptions() }
                    Text("只分析本地可解码的缓存音频。降低偏响章节音量，保留短停顿和语音两端。").font(.caption)
                }
                if let album = container?.playbackManager.currentAlbum {
                    Section("片头/片尾跳过 · " + album.title) {
                        SkipSliderRow(label: "片头跳过", valueSec: introSec, onValueChangeFinished: onIntroChange)
                        SkipSliderRow(label: "片尾跳过", valueSec: outroSec, onValueChangeFinished: onOutroChange)
                    }
                    Section {
                        Text("片头跳过：新章自动跳转到指定秒数；片尾跳过：播放到剩余时长时自动切下一章。\n（对本书生效，恢复播放时保留上次进度）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("开始播放后，可单独设置本书片头和片尾。").font(.caption)
                }
            }
            .navigationTitle("播放器设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

/// build 25（对齐安卓 SkipSliderRow）：时长选择行——Slider 0–300 每 5 秒一档，
/// 右侧实时显示「关闭」或「N 秒」，拖动结束才落值（不逐档写库）。
private struct SkipSliderRow: View {
    let label: String
    let valueSec: Int
    let onValueChangeFinished: (Int) -> Void
    @State private var sliderValue: Double
    /// 对齐安卓：valueRange 0f..300f、steps 59（0, 5, 10, …, 300 共 61 档）
    private static let maxSlider = 300.0

    init(label: String, valueSec: Int, onValueChangeFinished: @escaping (Int) -> Void) {
        self.label = label
        self.valueSec = valueSec
        self.onValueChangeFinished = onValueChangeFinished
        _sliderValue = State(initialValue: Double(valueSec))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label)
                Spacer()
                Text(sliderValue == 0 ? "关闭" : "\(Int(sliderValue)) 秒")
                    .monospacedDigit()
                    .foregroundStyle(Color.accentColor)
            }
            Slider(value: $sliderValue, in: 0...Self.maxSlider, step: 5) { editing in
                if !editing {
                    onValueChangeFinished(Int(sliderValue))
                }
            }
        }
        .padding(.vertical, 2)
    }
}
