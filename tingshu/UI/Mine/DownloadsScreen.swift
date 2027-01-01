import SwiftUI

/// 确认框里书名截断一行，避免长书名撑爆弹窗。
func jutingTruncatedBookTitle(_ title: String, limit: Int = 18) -> String {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.count > limit else { return trimmed }
    return String(trimmed.prefix(limit)) + "…"
}

/// 橘听「下载」：第一层按书分类列表，一行一本书（封面 + 书名 +
/// 已下载章数/大小，不直接显示下载章节），点进该书看已下载章节列表
/// （进度 / 失败重试 / 左滑删除 / 选择批量删除），
/// 点已下载章节离线播放（队列 = 本书已下载章节）。
struct DownloadsScreen: View {
    @State private var bookToDelete: BookGroup?
    @Environment(\.dynamicTypeSize) private var typeSize

    private var manager: ChapterDownloadManager { .shared }

    /// 一本书的下载汇总（第一层列表一行）。
    struct BookGroup: Identifiable {
        let id: String            // source|albumId
        let album: Album
        let records: [ChapterDownloadManager.Record]

        var doneCount: Int { records.filter { $0.state == .done }.count }
        var activeCount: Int {
            records.filter { $0.state == .downloading || $0.state == .pending }.count
        }
        var failedCount: Int { records.filter { $0.state == .failed }.count }
        var totalSize: Int64 {
            records.filter { $0.state == .done }.reduce(0) { $0 + $1.fileSize }
        }
    }

    private var groups: [BookGroup] {
        var order: [String] = []
        var byKey: [String: [ChapterDownloadManager.Record]] = [:]
        for r in manager.records {
            let key = "\(r.album.source)|\(r.album.albumId)"
            if byKey[key] == nil { order.append(key) }
            byKey[key, default: []].append(r)
        }
        return order.compactMap { key in
            guard let records = byKey[key], let album = records.first?.album else { return nil }
            return BookGroup(id: key, album: album,
                             records: records.sorted { $0.position < $1.position })
        }
    }

    var body: some View {
        List {
            if let operationError = manager.operationError {
                Section {
                    Label(operationError, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            if manager.records.isEmpty {
                ContentUnavailableView(
                    "暂无下载",
                    systemImage: "arrow.down.circle",
                    description: Text("在书籍详情页下载章节后，可在这里离线收听。"))
            }
            ForEach(groups) { group in
                NavigationLink {
                    BookDownloadsScreen(groupId: group.id, album: group.album)
                } label: {
                    bookRow(group)
                }
                .swipeActions {
                    Button("删除", role: .destructive) {
                        bookToDelete = group
                    }
                    .tint(.red)
                }
                .contextMenu {
                    Button("删除整本下载", role: .destructive) {
                        bookToDelete = group
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        // 底部留白避开迷你播放条。
        .contentMargins(.bottom, 96, for: .scrollContent)
        .navigationTitle("下载")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "删除全部下载？",
            isPresented: Binding(
                get: { bookToDelete != nil },
                set: { if !$0 { bookToDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                if let group = bookToDelete {
                    manager.delete(ids: Set(group.records.map(\.id)))
                }
                bookToDelete = nil
            }
            Button("取消", role: .cancel) { bookToDelete = nil }
        } message: {
            Text("《\(jutingTruncatedBookTitle(bookToDelete?.album.title ?? ""))》共 \(bookToDelete?.records.count ?? 0) 章的下载文件会一并删除，删除后无法恢复。正在下载的章节会取消下载。")
        }
    }

    private func bookRow(_ group: BookGroup) -> some View {
        HStack(spacing: 12) {
            SquareCover(url: group.album.coverUrl, source: group.album.source)
                .frame(width: 56, height: 56)
            VStack(alignment: .leading, spacing: 3) {
                Text(group.album.title)
                    .font(.subheadline)
                    .lineLimit(1)
                Text(bookStatusText(group))
                    .font(.caption)
                    .foregroundStyle(group.failedCount > 0 && group.activeCount == 0
                                     ? .red : .secondary)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
            }
        }
        .padding(.vertical, 2)
    }

    private func bookStatusText(_ group: BookGroup) -> String {
        var parts = ["已下载 \(group.doneCount) 章"]
        if group.totalSize > 0 {
            parts.append(ByteCountFormatter.string(
                fromByteCount: group.totalSize, countStyle: .file))
        }
        if group.activeCount > 0 {
            parts.append(manager.isWaitingForPlayback
                ? "\(group.activeCount) 章排队/下载，在线播放优先"
                : "\(group.activeCount) 章排队/下载")
        } else if group.failedCount > 0 {
            parts.append("\(group.failedCount) 章失败")
        }
        return parts.joined(separator: " · ")
    }
}

/// 某本书的下载章节列表：进度 / 失败重试 / 左滑删除 / 选择批量删除，
/// 点已下载章节离线播放。
private struct BookDownloadsScreen: View {
    let groupId: String
    let album: Album

    @Environment(\.appContainer) private var container
    @Environment(\.openPlayer) private var openPlayer
    @Environment(\.setMiniPlayerHidden) private var setMiniPlayerHidden
    @State private var isSelecting = false
    @State private var selectedIds: Set<String> = []
    @State private var showDeleteConfirm = false

    private var manager: ChapterDownloadManager { .shared }

    /// 实时从 manager 取本书记录（下载进度/删除后自动刷新；
    /// 整本删完时为空列表，返回上一层即消失）。
    private var records: [ChapterDownloadManager.Record] {
        manager.records
            .filter { "\($0.album.source)|\($0.album.albumId)" == groupId }
            .sorted { $0.position < $1.position }
    }

    var body: some View {
        List {
            if let operationError = manager.operationError {
                Section {
                    Label(operationError, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            if records.isEmpty {
                ContentUnavailableView(
                    "暂无下载",
                    systemImage: "arrow.down.circle",
                    description: Text("这本书的下载已全部删除。"))
            }
            ForEach(records) { record in
                row(record)
                    .swipeActions {
                        if !isSelecting {
                            Button("删除", role: .destructive) {
                                manager.delete(id: record.id)
                            }
                            .tint(.red)
                        }
                    }
            }
        }
        .listStyle(.insetGrouped)
        // 非选择模式留白避开迷你播放条；选择模式迷你条隐藏，
        // safeAreaInset 操作条自动让高，只补呼吸间距。
        .contentMargins(.bottom, isSelecting ? 12 : 96, for: .scrollContent)
        .navigationTitle(album.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !records.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(isSelecting ? "取消" : "选择") {
                        withAnimation(CodaPageMotion.standard) {
                            isSelecting.toggle()
                            if !isSelecting { selectedIds.removeAll() }
                        }
                    }
                }
            }
        }
        // 操作条 safeAreaInset 固定贴底栏上方并自动给列表让高，末行不被挡；
        // 选择模式同时隐藏迷你播放条（播放不断），避免叠层。
        .safeAreaInset(edge: .bottom) {
            if isSelecting { selectionBar }
        }
        .onChange(of: isSelecting) { _, selecting in
            setMiniPlayerHidden(selecting)
        }
        .onAppear {
            if isSelecting { setMiniPlayerHidden(true) }
        }
        .onDisappear {
            if isSelecting { setMiniPlayerHidden(false) }
        }
        .confirmationDialog(
            "删除已选的 \(selectedIds.count) 章？",
            isPresented: $showDeleteConfirm, titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                manager.delete(ids: selectedIds)
                selectedIds.removeAll()
                isSelecting = false
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("下载文件会一并删除，删除后无法恢复。正在下载的章节会取消下载。")
        }
    }

    private var selectionBar: some View {
        HStack(spacing: 16) {
            Button(selectedIds.count == records.count ? "取消全选" : "全选") {
                if selectedIds.count == records.count {
                    selectedIds.removeAll()
                } else {
                    selectedIds = Set(records.map(\.id))
                }
            }
            .foregroundStyle(Color.accentColor)
            Spacer()
            Text("已选 \(selectedIds.count) 章")
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Button {
                showDeleteConfirm = true
            } label: {
                Text("删除")
                    .fontWeight(.semibold)
                    .foregroundStyle(selectedIds.isEmpty
                                     ? Color.secondary : Color.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .background(selectedIds.isEmpty
                                ? Color.secondary.opacity(0.18)
                                : Color.red,
                                in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(selectedIds.isEmpty)
        }
        .font(.subheadline)
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        // 与章节多选操作条同款：实底厚材质胶囊，不透行文字。
        .background(.thickMaterial, in: Capsule())
        .overlay {
            Capsule().stroke(Color.primary.opacity(0.12), lineWidth: 0.75)
        }
        .shadow(color: Color.black.opacity(0.12), radius: 10, y: 3)
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private func row(_ record: ChapterDownloadManager.Record) -> some View {
        HStack(spacing: 10) {
            if isSelecting {
                Image(systemName: selectedIds.contains(record.id)
                      ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selectedIds.contains(record.id)
                                     ? Color.accentColor : .secondary)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("第\(record.position + 1)集 \(record.chapterTitle)")
                    .font(.subheadline)
                    .lineLimit(1)
                Text(statusText(record))
                    .font(.caption)
                    .foregroundStyle(record.state == .failed ? .red : .secondary)
                if record.state == .downloading {
                    ProgressView(value: record.progress).tint(Color.accentColor)
                }
            }
            Spacer()
            if !isSelecting {
            switch record.state {
            case .done:
                Button {
                    playOffline(record)
                } label: {
                    Image(systemName: "play.circle.fill")
                        .font(.title2)
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("离线播放")
            case .failed:
                Button("重试") { manager.retry(id: record.id) }
                    .buttonStyle(.borderless)
            case .pending:
                Text("排队中").font(.caption).foregroundStyle(.secondary)
            case .downloading:
                Text("\(Int(record.progress * 100))%")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if isSelecting {
                if selectedIds.contains(record.id) {
                    selectedIds.remove(record.id)
                } else {
                    selectedIds.insert(record.id)
                }
            } else if record.state == .done {
                playOffline(record)
            }
        }
    }

    private func statusText(_ record: ChapterDownloadManager.Record) -> String {
        switch record.state {
        case .done:
            return "已下载 · \(ByteCountFormatter.string(fromByteCount: record.fileSize, countStyle: .file))"
        case .downloading, .pending: return manager.statusText(for: record)
        case .failed: return record.errorMessage ?? "下载失败"
        }
    }

    private func playOffline(_ record: ChapterDownloadManager.Record) {
        let downloaded = records
            .filter { $0.state == .done }
        let chapters = downloaded.map(\.chapter)
        guard let pos = downloaded.firstIndex(where: { $0.id == record.id }) else { return }
        container?.playbackManager.playQueue(
            album: record.album, chapters: chapters, startArrayPosition: pos)
        openPlayer()
    }
}
