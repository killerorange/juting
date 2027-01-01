import SwiftUI
import SwiftData

struct ShelfScreen: View {
    var embedded = false
    @State private var isMounted = false

    var body: some View {
        Group {
            if isMounted {
                ShelfLibraryContent(embedded: embedded)
            } else {
                Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel("书架")
            }
        }
        .task {
            await Task.yield()
            guard !Task.isCancelled else { return }
            isMounted = true
        }
    }
}

private struct ShelfLibraryContent: View {
    /// v1.3.0 听书页分段内嵌：标题/导航由听书页统一提供。
    var embedded = false
    @Query(sort: \FavoriteModel.createdAt, order: .reverse) private var favorites: [FavoriteModel]
    @Query(sort: \HistoryModel.updatedAt, order: .reverse) private var histories: [HistoryModel]
    @Environment(\.appContainer) private var container
    @Environment(\.openPlayer) private var openPlayer
    @AppStorage("shelf_grid") private var grid = true
    @AppStorage("shelf_by_name") private var byName = false
    @State private var openedBook: Album?
    @State private var bookToRemove: FavoriteModel?
    @State private var removed: [RemovedFavorite] = []
    @State private var removalGeneration = UUID()
    @State private var removalDismissTask: Task<Void, Never>?
    @State private var saving = false
    @State private var saveError = false
    @State private var playFailed = false
    @State private var playRequest = UUID()
    @StateObject private var coverPrefetch = CoverPrefetchWindow()
    @Environment(\.coverPrefetchEnabled) private var coverPrefetchEnabled
    @Environment(\.displayScale) private var displayScale
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ScaledMetric(relativeTo: .body) private var rowArtworkSize: CGFloat = 48
    private let settings = UserDefaults.standard

    private var visibleBooks: [FavoriteModel] {
        guard byName else { return favorites }
        return favorites.sorted { first, second in
            let order = first.title.localizedStandardCompare(second.title)
            if order == .orderedSame { return first.createdAt > second.createdAt }
            return order == .orderedAscending
        }
    }

    private func cell(_ book: FavoriteModel, history: HistoryModel?) -> some View {
        let key = book.toAlbum().listeningKey
        let count = ShelfUpdates.followReminderEnabled(key: key) ? settings.integer(forKey: "new_" + key) : 0
        return Button { openedBook = book.toAlbum() } label: {
            FavoriteItem(favorite: book, caption: progressCaption(book, history: history), grid: grid, newCount: count)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onScrollVisibilityChange(threshold: 0.1) { visible in
            coverPrefetch.visibility(id: key, isVisible: visible)
        }
        .onDisappear { coverPrefetch.visibility(id: key, isVisible: false) }
        .contextMenu {
            Button {
                continueListening(book, history: history)
            } label: {
                Label(history == nil ? "播放" : "继续收听", systemImage: "play.fill")
            }
            Button {
                openedBook = book.toAlbum()
            } label: {
                Label("查看详情", systemImage: "info.circle")
            }
            Divider()
            Button(role: .destructive) {
                bookToRemove = book
            } label: {
                Label("移出书架", systemImage: "trash")
            }
        } preview: {
            VStack(alignment: .leading, spacing: 8) {
                SquareCover(url: book.coverUrl, source: book.src)
                Text(book.title).font(.headline).lineLimit(2)
                if let history {
                    Text(history.chapterTitle).font(.subheadline)
                        .foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding()
            .frame(width: 240)
        }
        .accessibilityIdentifier("shelf_book_" + key)
    }

    var body: some View {
        if embedded {
            content
        } else {
            NavigationStack { content }
        }
    }

    private var content: some View {
            VStack(spacing: 0) {
                if !removed.isEmpty {
                    Button("已从书架删除 \(removed.count) 本，点击撤销") {
                        Task { await undoRemoval() }
                    }.padding(.bottom, 6)
                }
                favoritesContent
            }
            .disabled(saving)
            .modifier(EmbeddedTitleModifier(embedded: embedded, title: "书架"))
            .navigationDestination(item: $openedBook) { AlbumScreen(album: $0) }
            .alert("移出书架？", isPresented: Binding(
                get: { bookToRemove != nil },
                set: { if !$0 { bookToRemove = nil } }
            )) {
                Button("移出书架", role: .destructive) {
                    if let book = bookToRemove {
                        bookToRemove = nil
                        Task { await deleteFavorites([book.toAlbum().listeningKey]) }
                    }
                }
                Button("取消", role: .cancel) { bookToRemove = nil }
            } message: {
                Text("《\(jutingTruncatedBookTitle(bookToRemove?.title ?? ""))》将从书架移除，仅移除收藏，收听记录保留。")
            }
            .alert("书架保存失败，请重试", isPresented: $saveError) { Button("知道了") {} }
            .alert("暂时无法播放，请稍后重试", isPresented: $playFailed) { Button("知道了") {} }
            .onAppear {
                if let container { container.shelfUpdates.refreshIfStale(container: container) }
            }
            .onDisappear { playRequest = UUID() }
            .animation(CodaPageMotion.standard, value: removed.count)
    }

    @ViewBuilder
    private var favoritesContent: some View {
        let books = visibleBooks
        let _ = ListeningLibrary.shared.revision
        let lookup = Dictionary(histories.map { ($0.toAlbum().listeningKey, $0) }, uniquingKeysWith: { a, _ in a })
        if books.isEmpty {
            ContentUnavailableView("还没有收藏", systemImage: "books.vertical", description: Text("去「搜索」找书，在播放器点星星收藏到书架"))
        } else {
            GeometryReader { geometry in
                let side = grid ? (sizeClass == .compact ? max(1, (geometry.size.width - 48) / 2) : 178)
                    : min(rowArtworkSize, 72)
                let configuration = CoverPrefetchWindow.Configuration(
                    items: books.map { CoverPrefetchItem($0.toAlbum()) },
                    pixels: CoverImageCache.pixelLimit(for: Double(side * displayScale)),
                    enabled: coverPrefetchEnabled)
                ScrollView {
                    Group {
                        if grid {
                            BookGrid {
                                ForEach(books) { book in
                                    cell(book, history: lookup[book.toAlbum().listeningKey])
                                }
                            }
                        } else {
                            LazyVStack(spacing: 0) {
                                ForEach(books) { book in
                                    cell(book, history: lookup[book.toAlbum().listeningKey])
                                }
                            }
                        }
                    }
                    .padding(.horizontal, grid ? 16 : 8).padding(.top, 8).padding(.bottom, 108)
                    .frame(maxWidth: .infinity, minHeight: geometry.size.height, alignment: .top)
                }
                .task(id: configuration) { coverPrefetch.configure(configuration) }
                .onDisappear { coverPrefetch.suspend() }
            }
        }
    }

    /// 书架副标题：当前听到第几章 + 已听完几章。只显示已听完数时，
    /// 手动跳章后数字不动，看起来像进度没更新（用户实测听到第 4 集仍显示 1 章）。
    /// 历史在切章装载时即落库（recordHistory force），@Query 刷新后此处重算。
    private func progressCaption(_ book: FavoriteModel, history: HistoryModel?) -> String {
        guard let history else { return "未开始" }
        let key = book.toAlbum().listeningKey
        let count = ListeningLibrary.shared.completed(key).count
        guard count > 0 else { return history.chapterProgressText }
        let total = max(book.chapterCount ?? 0, UserDefaults.standard.integer(forKey: "total_" + key))
        let finished = total >= count ? "已听完 \(count)/\(total) 章" : "已听完 \(count) 章"
        return "第\(history.chapterIdx)章 · \(finished)"
    }

    /// 长按菜单「继续收听 / 播放」：有历史按历史章与位置续播（与听书历史同口径，
    /// 拉完整章节队列）；无历史从第一章起播。成功后打开播放器。
    private func continueListening(_ book: FavoriteModel, history: HistoryModel?) {
        let request = UUID()
        playRequest = request
        let album = book.toAlbum()
        let router = container?.sourceRouter
        Task { @MainActor in
            do {
                guard let router else { throw HistoryResumePlanner.FetchUnavailableError() }
                let chapters = try await router.chapters(
                    src: album.source, albumId: album.albumId, detailPath: album.detailPath)
                guard request == playRequest, !chapters.isEmpty else {
                    if request == playRequest { playFailed = true }
                    return
                }
                if let history,
                   let startIdx = ListeningLibrary.verifiedPosition(
                       in: chapters, index: history.chapterIdx, title: history.chapterTitle) {
                    container?.playbackManager.playQueue(
                        album: album, chapters: chapters,
                        startArrayPosition: startIdx,
                        startPosMs: ListeningLibrary.resume(history.positionMs, since: history.updatedAt))
                } else if history == nil {
                    container?.playbackManager.playQueue(
                        album: album, chapters: chapters, startArrayPosition: 0)
                } else {
                    playFailed = true
                    return
                }
                openPlayer()
            } catch {
                if request == playRequest { playFailed = true }
            }
        }
    }

    @MainActor private func deleteFavorites(_ keys: Set<String>) async {
        guard !keys.isEmpty, !saving, let repo = container?.albumRepository else { return }
        saving = true
        defer { saving = false }
        do {
            removed = try await repo.deleteFavorites(keys: keys)
            scheduleRemovalDismiss()
        } catch { saveError = true }
    }

    /// 撤销提示约 4 秒自动消失；重复删除重置计时（新 generation
    /// 使旧计时失效），窗口内点撤销仍可恢复。
    @MainActor private func scheduleRemovalDismiss() {
        removalDismissTask?.cancel()
        let generation = UUID()
        removalGeneration = generation
        removalDismissTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            // 撤销进行中不抢先清，等其完成（restore 成功自会清空）
            while saving, !Task.isCancelled, generation == removalGeneration {
                try? await Task.sleep(for: .milliseconds(500))
            }
            guard !Task.isCancelled, generation == removalGeneration else { return }
            withAnimation(CodaPageMotion.standard) { removed = [] }
        }
    }

    @MainActor private func undoRemoval() async {
        guard !removed.isEmpty, !saving, let repo = container?.albumRepository else { return }
        saving = true
        defer { saving = false }
        do {
            try await repo.restoreFavorites(removed)
            removalDismissTask?.cancel()
            removed = []
        } catch { saveError = true }
    }
}

/// 书架管理（原书架页右上角「管理」弹层，移至设置「常用」）：书架排列与书籍排序，
/// 与书架页共用 shelf_grid / shelf_by_name 两个 AppStorage，改动即时反映到书架。
struct ShelfManagementScreen: View {
    @AppStorage("shelf_grid") private var grid = true
    @AppStorage("shelf_by_name") private var byName = false
    @Environment(\.dynamicTypeSize) private var dynamicType

    var body: some View {
        List {
            Section {
                preference("书架排列", first: "列表", second: "宫格", selection: $grid)
                preference("书籍排序", first: "时间", second: "名字", selection: $byName)
            }
        }
        .contentMargins(.bottom, 96, for: .scrollContent) // 迷你播放条底部留白
        .navigationTitle("书架管理")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func preference(_ title: String, first: String, second: String, selection: Binding<Bool>) -> some View {
        let layout = dynamicType.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            Text(title).font(.body.weight(.semibold)).frame(maxWidth: .infinity, alignment: .leading)
            Picker(title, selection: selection) {
                Text(first).tag(false)
                Text(second).tag(true)
            }
            .labelsHidden().pickerStyle(.segmented)
            .frame(maxWidth: dynamicType.isAccessibilitySize ? .infinity : 200)
        }
        .padding(.vertical, 4)
    }
}

private struct FavoriteItem: View {
    let favorite: FavoriteModel
    /// 副标题以值传入：history 是引用类型，切章只改其字段、身份不变，
    /// 若把 history 本身当输入 SwiftUI 可能判定视图未变而跳过重绘，副标题停在旧章。
    let caption: String
    let grid: Bool
    let newCount: Int

    var body: some View {
        if grid {
            VStack(alignment: .leading, spacing: 4) {
                SquareCover(url: favorite.coverUrl, source: favorite.src)
                    .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
                .overlay(alignment: .topTrailing) {
                    if newCount > 0 {
                        Text("更新 \(newCount) 章").font(.caption2.bold())
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                            .padding(4)
                    }
                }
                Text(favorite.title).lineLimit(2).font(.subheadline.weight(.semibold))
                Text(caption).lineLimit(1).font(.caption).foregroundStyle(.secondary)
            }
        } else {
            CodaBookRow(title: favorite.title, subtitle: caption,
                        coverURL: favorite.coverUrl, source: favorite.src,
                        trailingText: newCount > 0 ? "更新 \(newCount) 章" : nil)
                .equatable()
        }
    }

}
