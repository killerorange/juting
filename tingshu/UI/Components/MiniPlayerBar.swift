import SwiftUI

/// 迷你播放栏（v1.3.0，参照 Coda PlayerBar 胶囊条改造，AGPL-3.0）：
/// 悬浮圆角玻璃条，左小封面、中间书名+章节、右上一章/暂停播放/下一章，
/// 底部一条细进度线（Coda AppleMusicCapsuleScrubber 同思路）；
/// 点条身展开播放页。搜索页/选择模式隐藏规则在 ContentView 保留。
struct MiniPlayerBar: View {
    @Environment(\.appContainer) private var container
    @Environment(\.colorScheme) private var colorScheme
    let onTap: () -> Void

    private var pm: PlaybackManager? { container?.playbackManager }
    private var hasMedia: Bool {
        guard let pm else { return false }
        return !pm.currentAlbumTitle.isEmpty
    }

    private var chapterLine: String {
        guard let pm else { return "" }
        if !pm.currentChapterTitle.isEmpty { return pm.currentChapterTitle }
        let idx = pm.currentChapterIdx
        if pm.currentChapters.indices.contains(idx) {
            return pm.currentChapters[idx].title
        }
        return ""
    }

    var body: some View {
        Group {
            if hasMedia {
                ZStack(alignment: .bottom) {
                    HStack(spacing: 12) {
                        Button(action: onTap) {
                            CoverImage(url: pm?.coverUrl, size: 48,
                                       source: pm?.currentAlbum?.source)
                                .clipShape(RoundedRectangle(
                                    cornerRadius: 10, style: .continuous))
                                .shadow(color: .black.opacity(0.14),
                                        radius: 3, y: 1)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("打开播放页")

                        Button(action: onTap) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(pm?.currentAlbumTitle.isEmpty == false
                                     ? pm!.currentAlbumTitle : "正在播放")
                                    .font(.system(size: 16, weight: .semibold))
                                    .lineLimit(1)
                                Text(chapterLine)
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        transportButton("backward.fill", label: "上一章",
                                        identifier: "mini_previous_chapter") {
                            pm?.previousChapter()
                        }
                        Button {
                            if pm?.playbackError != nil {
                                pm?.retryCurrentChapter()
                            } else {
                                pm?.togglePlayPause()
                            }
                        } label: {
                            Image(systemName: pm?.playbackError != nil
                                  ? "arrow.clockwise"
                                  : (pm?.isPlaying ?? false)
                                      ? "pause.fill" : "play.fill")
                                .font(.system(size: 24))
                                .frame(width: 44, height: 48)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel((pm?.isPlaying ?? false) ? "暂停" : "播放")
                        .accessibilityIdentifier("mini_play_pause")
                        transportButton("forward.fill", label: "下一章",
                                        identifier: "mini_next_chapter") {
                            pm?.nextChapter()
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 9)
                    .padding(.bottom, 11)

                    if let pm {
                        MiniProgressLine(pm: pm)
                            .padding(.horizontal, 14)
                            .padding(.bottom, 3)
                    }
                }
                .simultaneousGesture(
                    DragGesture().onEnded {
                        if $0.translation.height < -24 { onTap() }
                    })
                .contextMenu {
                    if let album = pm?.currentAlbum,
                       let repo = container?.albumRepository {
                        Button("加入书架", systemImage: "star") {
                            Task {
                                if !(await repo.isFavorite(
                                    src: album.source, albumId: album.albumId)) {
                                    await repo.addFavorite(album: album)
                                }
                            }
                        }
                    }
                    Button("听完本章") {
                        pm?.applySleepTimer(
                            config: SleepTimerConfig(mode: .endOfChapter))
                    }
                    Button("30 分钟") {
                        pm?.applySleepTimer(
                            config: SleepTimerConfig(mode: .countdown, minutes: 30))
                    }
                    ForEach(PlaybackManager.speedPresets, id: \.self) { s in
                        Button(ListeningLibrary.rate(s)) { pm?.speed = s }
                    }
                }
                .background(colorScheme == .dark
                            ? Color(white: 0.16) : .white,
                            in: Capsule())
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.14),
                        radius: 14, y: 4)
                .padding(.horizontal, 16) // Coda playerBarHorizontalMargin
            }
        }
    }

    private func transportButton(_ symbol: String, label: String,
                                 identifier: String,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 19))
                .frame(width: 42, height: 48)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}

/// 底部细进度线（隔离 1Hz 刷新，不牵连整条玻璃重绘）。
private struct MiniProgressLine: View {
    let pm: PlaybackManager
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.14))
                Capsule()
                    .fill(Color.primary.opacity(0.75))
                    .frame(width: geo.size.width * fraction)
            }
        }
        .frame(height: 2.5)
        .accessibilityHidden(true)
    }

    private var fraction: CGFloat {
        guard pm.durationMs > 0 else { return 0 }
        return CGFloat(max(0, min(1,
            Double(pm.currentPositionMs) / Double(pm.durationMs))))
    }
}
