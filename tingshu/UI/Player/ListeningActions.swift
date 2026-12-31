import SwiftUI

struct SleepReadout: View {
    let pm: PlaybackManager
    var body: some View {
        if pm.sleepConfig.mode == .endOfChapter {
            Text("剩 \(pm.sleepConfig.chapters) 章")
        } else if pm.sleepConfig.mode != .off, let date = pm.sleepDeadline {
            Text(date, style: .timer).monospacedDigit().frame(maxWidth: 78)
        } else { Text("定时") }
    }
}
