import SwiftUI

/// 听书页（v1.3.0）：底栏「听书 / 设置」+ 右侧搜索圆圈，听书页大标题
/// 「听书」，下方原生 segmented「书架 | 发现」切换（照 Coda SearchTabPicker），
/// 书架网格/发现内容原样搬入分段、两段保活不丢状态。
/// 右上「…」菜单收下载/听书历史/书架管理（设置页不再重复这些入口）。
struct ListeningHomeScreen: View {
    let onOpenPlayer: () -> Void
    @State private var segment = 0
    @State private var hasOpenedDiscover = false
    @Environment(\.coverPrefetchEnabled) private var coverPrefetchEnabled

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                segmentCapsule
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 8)
                ZStack {
                    ShelfScreen(embedded: true)
                        .environment(\.coverPrefetchEnabled, coverPrefetchEnabled && segment == 0)
                        .opacity(segment == 0 ? 1 : 0)
                        .allowsHitTesting(segment == 0)
                        .accessibilityHidden(segment != 0)
                    if segment == 1 || hasOpenedDiscover {
                    DiscoverScreen(
                        mode: .discover, embedded: true,
                        onOpenAlbum: { _ in },
                        onOpenPlayer: onOpenPlayer)
                        .environment(\.coverPrefetchEnabled, coverPrefetchEnabled && segment == 1)
                        .opacity(segment == 1 ? 1 : 0)
                        .allowsHitTesting(segment == 1)
                        .accessibilityHidden(segment != 1)
                    }
                }
                .modifier(CodaContentCrossfade(value: segment))
                .onChange(of: segment) { _, value in
                    if value == 1 { hasOpenedDiscover = true }
                }
            }
            .navigationTitle("听书")
            .tabTitleDisplayMode()
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        NavigationLink {
                            DownloadsScreen()
                        } label: {
                            Label("下载", systemImage: "arrow.down.circle")
                        }
                        NavigationLink {
                            HistoryScreen()
                        } label: {
                            Label("听书历史", systemImage: "clock.arrow.circlepath")
                        }
                        NavigationLink {
                            ShelfManagementScreen()
                        } label: {
                            Label("书架管理", systemImage: "books.vertical")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("更多")
                    .accessibilityIdentifier("listening_home_more")
                }
            }
        }
    }

    /// Coda segmented picker; section content uses its standard crossfade.
    private var segmentCapsule: some View {
        // Coda SearchTabPicker: native segmented selection, no stacked glass.
        Picker("听书内容", selection: $segment) {
            Text("书架").tag(0).accessibilityIdentifier("segment_shelf")
            Text("发现").tag(1).accessibilityIdentifier("segment_discover")
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("listening_segment")
    }
}
