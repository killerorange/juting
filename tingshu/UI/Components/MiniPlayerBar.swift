import SwiftUI

/// 迷你播放栏（v1.3.0，参照 Coda PlayerBar 胶囊条改造，AGPL-3.0）：
/// 悬浮圆角玻璃条，左小封面、中间书名+章节、右上一章/暂停播放/下一章，
/// 尺寸照 Coda IOSMiniPlayerBar：条高 52、封面 40、按钮 36/图标 20、无进度线；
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
                    HStack(spacing: 10) {
                        Button(action: onTap) {
                            CoverImage(url: pm?.coverUrl, size: 40,
                                       source: pm?.currentAlbum?.source)
                                .clipShape(RoundedRectangle(
                                    cornerRadius: 6, style: .continuous))
                                .shadow(color: .black.opacity(0.15),
                                        radius: 4, y: 1)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("打开播放页")

                        Button(action: onTap) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(pm?.currentAlbumTitle.isEmpty == false
                                     ? pm!.currentAlbumTitle : "正在播放")
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                Text(chapterLine)
                                    .font(.caption)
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
                                .font(.system(size: 20, weight: .semibold))
                                .frame(width: 36, height: 36)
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
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .frame(height: 52)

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
                .padding(.horizontal, 12) // Coda FloatingChrome.horizontalMargin
            }
        }
    }

    private func transportButton(_ symbol: String, label: String,
                                 identifier: String,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .semibold))
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}
