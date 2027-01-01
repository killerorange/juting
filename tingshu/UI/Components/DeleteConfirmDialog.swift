import SwiftUI

/// 删除确认弹窗（照橘读「删除这本书？」）：居中白色大圆角卡片，
/// 左对齐粗标题 + 灰色副文，底部左右双胶囊按钮（取消黑字 / 删除红字，
/// 均浅灰底），背景变暗，点背景或取消关闭。
struct JutingDeleteConfirmModifier: ViewModifier {
    @Binding var isPresented: Bool
    let title: String
    let message: String
    var confirmTitle: String = "删除"
    let onConfirm: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // 呈现期间锁住文案：确认动作会先清掉驱动状态（如 bookToDelete），
    // 退场动画中不能让标题/副文闪空。
    @State private var shownTitle = ""
    @State private var shownMessage = ""
    @State private var shownConfirmTitle = "删除"

    func body(content: Content) -> some View {
        content
            .overlay {
                if isPresented {
                    ZStack {
                        Color.black.opacity(0.35)
                            .ignoresSafeArea()
                            .onTapGesture { dismiss() }
                            .transition(.opacity)
                        card
                            .transition(reduceMotion
                                ? .opacity
                                : .opacity.combined(with: .scale(scale: 0.92)))
                    }
                }
            }
            .animation(reduceMotion ? nil : CodaPageMotion.spring,
                       value: isPresented)
            .onChange(of: isPresented) { _, presented in
                if presented {
                    shownTitle = title
                    shownMessage = message
                    shownConfirmTitle = confirmTitle
                }
            }
            .onAppear {
                if isPresented {
                    shownTitle = title
                    shownMessage = message
                    shownConfirmTitle = confirmTitle
                }
            }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(shownTitle.isEmpty ? title : shownTitle)
                .font(.title3.weight(.bold))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
            Text(shownMessage.isEmpty ? message : shownMessage)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                capsuleButton("取消", color: .primary) { dismiss() }
                capsuleButton(shownConfirmTitle, color: .red) {
                    onConfirm()
                    isPresented = false
                }
            }
            .padding(.top, 14)
        }
        .padding(22)
        .frame(maxWidth: 400)
        .background(Color(uiColor: .systemBackground),
                    in: RoundedRectangle(cornerRadius: 32, style: .continuous))
        .shadow(color: Color.black.opacity(0.18), radius: 24, y: 8)
        .padding(.horizontal, 28)
        .accessibilityAddTraits(.isModal)
    }

    private func capsuleButton(_ text: String, color: Color,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text)
                .font(.body.weight(.medium))
                .foregroundStyle(color)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(Color(uiColor: .systemGray5), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func dismiss() {
        isPresented = false
    }
}

extension View {
    /// 统一删除确认框：居中卡片 + 双胶囊按钮（取消 / 删除）。
    func jutingDeleteConfirm(
        isPresented: Binding<Bool>,
        title: String,
        message: String,
        confirmTitle: String = "删除",
        onConfirm: @escaping () -> Void
    ) -> some View {
        modifier(JutingDeleteConfirmModifier(
            isPresented: isPresented,
            title: title,
            message: message,
            confirmTitle: confirmTitle,
            onConfirm: onConfirm))
    }
}
