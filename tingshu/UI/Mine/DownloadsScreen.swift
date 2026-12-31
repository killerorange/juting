import SwiftUI

/// 橘听「我的下载」：按书分组，进度 / 失败重试 / 左滑删除，
/// 点已下载章节离线播放（队列 = 本书已下载章节）。
struct DownloadsScreen: View {
    @Environment(\.appContainer) private var container
    @Environment(\.openPlayer) private var openPlayer
    @State private var isSelecting = false
    @State private var selectedIds: Set<String> = []
    @State private var showDeleteConfirm = false

    private var manager: ChapterDownloadManager { .shared }

    private var groups: [(id: String, album: Album, records: [ChapterDownloadManager.Record])] {
        var order: [String] = []
        var byKey: [String: [ChapterDownloadManager.Record]] = [:]
        for r in manager.records {
            let key = "\(r.album.source)|\(r.album.albumId)"
            if byKey[key] == nil { order.append(key) }
            byKey[key, default: []].append(r)
        }
        return order.compactMap { key in
            guard let records = byKey[key], let album = records.first?.album else { return nil }
            return (key, album, records.sorted { $0.position < $1.position })
        }
    }

    var body: some View {
        List {
            if manager.records.isEmpty {
                ContentUnavailableView(
                    "暂无下载",
                    systemImage: "arrow.down.circle",
                    description: Text("在书籍详情页点章节右侧的下载图标，下载后可离线收听，也能在「文件」App 里查看。"))
            }
            if !manager.records.isEmpty {
                Section {
                    Text("已下载的文件在「文件」App → 浏览 → 我的 iPhone → 橘听 → 书名文件夹里。下载中和排队中的章节完成前不会出现，下载时请保持橘听在前台。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(groups, id: \.id) { group in
                Section(group.album.title) {
                    ForEach(group.records) { record in
                        row(record)
                            .swipeActions {
                                if !isSelecting {
                                    Button("删除", role: .destructive) {
                                        manager.delete(id: record.id)
                                    }
                                }
                            }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("我的下载")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !manager.records.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(isSelecting ? "取消" : "选择") {
                        withAnimation {
                            isSelecting.toggle()
                            if !isSelecting { selectedIds.removeAll() }
                        }
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if isSelecting { selectionBar }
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
        HStack {
            Button(selectedIds.count == manager.records.count ? "取消全选" : "全选") {
                if selectedIds.count == manager.records.count {
                    selectedIds.removeAll()
                } else {
                    selectedIds = Set(manager.records.map(\.id))
                }
            }
            Spacer()
            Text("已选 \(selectedIds.count) 章")
                .font(.subheadline).foregroundStyle(.secondary)
            Spacer()
            Button("删除", role: .destructive) { showDeleteConfirm = true }
                .disabled(selectedIds.isEmpty)
                .fontWeight(.semibold)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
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
        case .downloading: return "下载中"
        case .pending: return "等待下载"
        case .failed: return record.errorMessage ?? "下载失败"
        }
    }

    private func playOffline(_ record: ChapterDownloadManager.Record) {
        let downloaded = manager.records
            .filter { $0.album.source == record.album.source
                && $0.album.albumId == record.album.albumId && $0.state == .done }
            .sorted { $0.position < $1.position }
        let chapters = downloaded.map(\.chapter)
        guard let pos = downloaded.firstIndex(where: { $0.id == record.id }) else { return }
        container?.playbackManager.playQueue(
            album: record.album, chapters: chapters, startArrayPosition: pos)
        openPlayer()
    }
}
