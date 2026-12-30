import SwiftUI

/// 橘听开屏：简约橙色耳机 + 名称，中性底，不堆元素。
/// 预热就绪即可提前进入，最迟 3 秒。
struct SplashView: View {
    let onDone: () -> Void
    @Binding var isReady: Bool

    private static let minTicks = 16
    private static let totalTicks = 60

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "headphones")
                    .font(.system(size: 64, weight: .medium))
                    .foregroundStyle(.orange)
                Text("橘听")
                    .font(.largeTitle.bold())
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("橘听")
            .accessibilityIdentifier("splash_logo")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("splash_step")
        .task {
            let clock = ContinuousClock()
            let start = clock.now
            for tick in 1...Self.totalTicks {
                do {
                    try await clock.sleep(until: start.advanced(by: .nanoseconds(tick * 50_000_000)))
                } catch {
                    return
                }
                if Task.isCancelled { return }
                if tick >= Self.minTicks, isReady { break }
            }
            await MainActor.run { onDone() }
        }
    }
}
