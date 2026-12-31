import SwiftUI

/// 橘听「我的下载」：按书分组，进度 / 失败重试 / 左滑删除，
/// 点已下载章节离线播放（队列 = 本书已下载章节）。
struct DownloadsScreen: View {
    @Environment(\.appContainer) private var container
    @Environment(\.openPlayer) private var openPlayer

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
            ForEach(groups, id: \.id) { group in
                Section(group.album.title) {
                    ForEach(group.records) { record in
                        row(record)
                            .swipeActions {
                                Button("删除", role: .destructive) {
                                    manager.delete(id: record.id)
                                }
                            }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("我的下载")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func row(_ record: ChapterDownloadManager.Record) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("第\(record.position + 1)集 \(record.chapterTitle)")
                    .font(.subheadline)
                    .lineLimit(1)
                Text(statusText(record))
                    .font(.caption)
                    .foregroundStyle(record.state == .failed ? .red : .secondary)
                if record.state == .downloading {
                    ProgressView(value: record.progress)
                }
            }
            Spacer()
            switch record.state {
            case .done:
                Button {
                    playOffline(record)
                } label: {
                    Image(systemName: "play.circle.fill")
                        .font(.title2)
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
        .contentShape(Rectangle())
        .onTapGesture {
            if record.state == .done { playOffline(record) }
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
