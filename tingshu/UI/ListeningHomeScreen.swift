import SwiftUI

/// 听书页（v1.3.0）：底栏「听书 / 设置」+ 右侧搜索圆圈，听书页大标题
/// 「听书」，下分段胶囊「书架 | 发现」切换（胶囊浅蓝底蓝字，橘家白蓝基调），
/// 书架网格/发现内容原样搬入分段、两段保活不丢状态。
/// 右上「…」菜单收下载/听书历史/书架管理（设置页不再重复这些入口）。
struct ListeningHomeScreen: View {
    let onOpenPlayer: () -> Void
    @State private var segment = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                segmentCapsule
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 8)
                ZStack {
                    ShelfScreen(embedded: true)
                        .opacity(segment == 0 ? 1 : 0)
                        .allowsHitTesting(segment == 0)
                        .accessibilityHidden(segment != 0)
                    DiscoverScreen(
                        mode: .discover, embedded: true,
                        onOpenAlbum: { _ in },
                        onOpenPlayer: onOpenPlayer)
                        .opacity(segment == 1 ? 1 : 0)
                        .allowsHitTesting(segment == 1)
                        .accessibilityHidden(segment != 1)
                }
                .animation(.easeInOut(duration: 0.22), value: segment)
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

    /// 分段胶囊：选中浅蓝底蓝字，未选透明灰字（照概念图、贴橘家白蓝）。
    private var segmentCapsule: some View {
        HStack(spacing: 4) {
            segmentButton("书架", index: 0, identifier: "segment_shelf")
            segmentButton("发现", index: 1, identifier: "segment_discover")
        }
        .padding(4)
        .background(Color.primary.opacity(0.06), in: Capsule())
        .glassCapsule()
    }

    private func segmentButton(_ title: String, index: Int,
                               identifier: String) -> some View {
        Button {
            segment = index
        } label: {
            Text(title)
                .font(.subheadline.weight(segment == index ? .semibold : .regular))
                .foregroundStyle(segment == index
                                 ? Color.accentColor : Color.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .background(
                    segment == index
                        ? Color.accentColor.opacity(0.16) : Color.clear,
                    in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
        .accessibilityAddTraits(segment == index ? .isSelected : [])
    }
}
