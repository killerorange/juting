import SwiftUI

/// 迷你播放栏直接移植 Coda IOSMiniPlayerBar（legacyOverlay 形态，AGPL-3.0）：
/// 悬浮玻璃胶囊，trackSummary（封面 40 圆角 6 阴影 0.15/4/1 + 书名
/// subheadline semibold + 章节 caption secondary，spacing 10/1）整块
/// 点按展开；右上一章/暂停播放/下一章（按钮 36、图标 20 semibold）；
/// HStack spacing 10、padding h12 v6（条高 52）、无进度线；
/// 上滑展开阈值照 NowPlayingPresentationMetrics（28 / 预测 72）；
/// 外边距 12（FloatingChrome.horizontalMargin）。数据绑定换橘听，
/// 长按菜单为橘听保留功能。搜索页/选择模式隐藏规则在 ContentView。
struct MiniPlayerBar: View {
    /// 照 Coda IOSMiniPlayerBar.Presentation：iOS 26 系统 bottom accessory
    /// 展开态 bottomAccessory / 内嵌态 inlineAccessory，旧系统 legacyOverlay
    /// 自绘玻璃胶囊。尺寸数值三态与 Coda 原值一致。
    enum Presentation { case bottomAccessory, inlineAccessory, legacyOverlay
        var isInline: Bool { self == .inlineAccessory }
        var drawsBackground: Bool { self == .legacyOverlay }
    }
    @Environment(\.appContainer) private var container
    @ObservedObject private var artwork = PlayerArtworkStore.shared
    let onTap: () -> Void
    var presentation: Presentation = .legacyOverlay
    var transitionNamespace: Namespace.ID? = nil

    private var pm: PlaybackManager? { container?.playbackManager }
    private var hasMedia: Bool {
        guard let pm else { return false }
        return pm.currentAlbum != nil && !pm.currentChapters.isEmpty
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
        // 首帧读取启动种子及共享封面；恢复中的操作用 guard，不触发系统灰色 disabled 外观。
        ZStack(alignment: .bottom) {
                    HStack(spacing: presentation.isInline ? 8 : 10) {
                        Button {
                            if pm?.currentAlbum != nil { onTap() }
                        } label: {
                            HStack(spacing: presentation.isInline ? 8 : 10) {
                                Group {
                                    if let image = artwork.artwork {
                                        Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
                                    } else {
                                        CoverImage(url: pm?.coverUrl, size: presentation.isInline ? 30 : 40,
                                                   source: pm?.currentAlbum?.source, cornerRadius: 6,
                                                   showsPlaceholderBackground: false)
                                    }
                                }
                                    .frame(width: presentation.isInline ? 30 : 40,
                                           height: presentation.isInline ? 30 : 40)
                                    .clipShape(RoundedRectangle(
                                        cornerRadius: 6, style: .continuous))
                                    .shadow(color: .black.opacity(0.15),
                                            radius: 4, y: 1)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(pm?.currentAlbumTitle.isEmpty == false
                                         ? pm!.currentAlbumTitle : "未在播放")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    if !presentation.isInline {
                                    Text(chapterLine.isEmpty ? "橘听" : chapterLine)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    }
                                }
                                .frame(maxWidth: .infinity,
                                       alignment: .leading)
                            }
                            .contentShape(Rectangle())
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("打开播放页")
                        .accessibilityHint("打开正在播放")

                        if !presentation.isInline {
                        transportButton("backward.fill", label: "上一章",
                                        identifier: "mini_previous_chapter") {
                            if hasMedia { pm?.previousChapter() }
                        }
                        }
                        Button {
                            guard hasMedia else { return }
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
                        if !presentation.isInline {
                        transportButton("forward.fill", label: "下一章",
                                        identifier: "mini_next_chapter") {
                            if hasMedia { pm?.nextChapter() }
                        }
                        }
                    }
                    .padding(.horizontal, presentation.isInline ? 8 : 12)
                    .padding(.vertical, presentation.isInline ? 3 : 6)
                    .frame(maxWidth: .infinity)

                }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 8).onEnded { value in
                        if hasMedia && (value.translation.height < -28
                            || value.predictedEndTranslation.height < -72) {
                            onTap()
                        }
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
                .modifier(MiniBarBackground(draws: presentation.drawsBackground))
                .modifier(MiniPlayerTransitionSource(namespace: transitionNamespace))
                .padding(.horizontal, presentation.drawsBackground ? 12 : 0)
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


/// legacyOverlay 自绘玻璃胶囊 + 外边距 12（Coda FloatingChrome.horizontalMargin）；
/// 系统 accessory 态容器与边距由系统给，不再自绘（与 Coda 一致）。
private struct MiniBarBackground: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let draws: Bool
    func body(content: Content) -> some View {
        if draws {
            surface(content)
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.22 : 0.09), radius: 12, y: 4)
        } else {
            content
        }
    }
}

/// Coda FloatingGlassSurface: no additional tint or border around the mini bar.
private extension MiniBarBackground {
    @ViewBuilder
    func surface(_ content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: Capsule())
        } else {
            content.background(.ultraThinMaterial, in: Capsule()).clipShape(Capsule())
        }
    }
}

private struct MiniPlayerTransitionSource: ViewModifier {
    let namespace: Namespace.ID?
    @ViewBuilder
    func body(content: Content) -> some View {
        if let namespace {
            if #available(iOS 26.0, *) {
                content.matchedTransitionSource(id: "nowPlayingSurface", in: namespace)
            } else {
                content.matchedTransitionSource(id: "nowPlayingSurface", in: namespace) {
                    $0.clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                }
            }
        } else { content }
    }
}
