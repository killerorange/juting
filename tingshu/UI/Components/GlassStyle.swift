import SwiftUI

/// 橘听液态玻璃统一材质（控件层专用）：
/// iOS 26 用原生 Liquid Glass（glassEffect），iOS 18–25 回退系统毛玻璃材质。
/// 只用于顶栏/工具栏邻近控件、胶囊、迷你播放条、播放工具条等控件层，
/// 正文区保持简约干净，不满屏玻璃。
extension View {
    /// 玻璃卡片/胶囊背景。interactive=true 时带按压形变（按钮类控件）。
    @ViewBuilder
    func glassSurface<S: Shape>(in shape: S, interactive: Bool = false, enabled: Bool = true) -> some View {
        if !enabled {
            self
        } else if #available(iOS 26.0, *) {
            // 带一点主色 tint + 边缘高光 + 投影：纯 regular 玻璃压在浅色
            // 背景上几乎看不见（播放页工具行实测平铺白底），tint 让胶囊
            // 轮廓明确、底下内容仍能透出来，边缘有玻璃高光。
            self
                .glassEffect(
                    (interactive ? Glass.regular.interactive() : Glass.regular)
                        .tint(Color.primary.opacity(0.08)),
                    in: shape)
                .overlay {
                    shape.stroke(Color.primary.opacity(0.14), lineWidth: 0.75)
                }
                .shadow(color: Color.black.opacity(0.10), radius: 8, y: 3)
        } else {
            self
                .background(.ultraThinMaterial, in: shape)
                .overlay {
                    shape.stroke(Color.primary.opacity(0.14), lineWidth: 0.75)
                }
                .shadow(color: Color.black.opacity(0.10), radius: 8, y: 3)
        }
    }

    func glassCapsule(interactive: Bool = false, enabled: Bool = true) -> some View {
        glassSurface(in: Capsule(), interactive: interactive, enabled: enabled)
    }

    func glassCard(cornerRadius: CGFloat = 20, interactive: Bool = false) -> some View {
        glassSurface(in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
                     interactive: interactive)
    }

    /// Tab 页左上角大标题（照橘读）：iOS 26 用 inlineLarge，大标题紧贴
    /// 状态栏下方、不预留一整行空白；旧系统回退 .large。
    /// large=false 时为居中小标题（搜索页）。
    @ViewBuilder
    func tabTitleDisplayMode(large: Bool = true) -> some View {
        if !large {
            self.navigationBarTitleDisplayMode(.inline)
        } else if #available(iOS 26.0, *) {
            self.toolbarTitleDisplayMode(.inlineLarge)
        } else {
            self.navigationBarTitleDisplayMode(.large)
        }
    }
}


/// 内嵌分段页标题：embedded 时不设标题（父页大标题统一），否则照旧大标题。
struct EmbeddedTitleModifier: ViewModifier {
    let embedded: Bool
    let title: String
    var large = true
    func body(content: Content) -> some View {
        if embedded {
            content
        } else {
            content
                .navigationTitle(title)
                .tabTitleDisplayMode(large: large)
        }
    }
}
