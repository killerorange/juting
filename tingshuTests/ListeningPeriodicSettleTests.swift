import XCTest
@testable import tingshu

/// 收听时长周期结算守卫：连续播放满 15 秒落盘，统计不再等暂停才涨。
final class ListeningPeriodicSettleTests: XCTestCase {

    private func isolatedStore() -> ListeningTimeStore {
        let suite = "ListeningPeriodicSettle-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return ListeningTimeStore(defaults: defaults)
    }

    func testAddSessionBumpsRevision() {
        let store = isolatedStore()
        XCTAssertEqual(store.revision, 0)
        store.addSession(1000)
        XCTAssertEqual(store.revision, 1, "结算必须发信号，统计页靠 revision 刷新")
        store.addSession(0)
        XCTAssertEqual(store.revision, 1, "零时长不结算不发信号")
    }

    func testPeriodicSettleOnlyAfterIntervalAndAdvancesStart() {
        let store = isolatedStore()
        let pm = PlaybackManager(playbackRepository: nil, listeningTimeStore: store)
        pm.isPlaying = true
        pm.startListeningSessionForTesting(at: 1_000_000)

        pm.settleListeningPeriodically(nowMs: 1_000_000 + 14_999)
        XCTAssertEqual(store.totalMs, 0, "未满 15 秒不落盘")

        pm.settleListeningPeriodically(nowMs: 1_000_000 + 15_000)
        XCTAssertEqual(store.totalMs, 15_000, "满 15 秒周期结算落盘")

        pm.settleListeningPeriodically(nowMs: 1_000_000 + 29_999)
        XCTAssertEqual(store.totalMs, 15_000, "起点已推进，不重复记账")

        pm.settleListeningPeriodically(nowMs: 1_000_000 + 30_000)
        XCTAssertEqual(store.totalMs, 30_000, "下一周期继续累计")
    }

    func testPeriodicSettleDoesNothingWhenPaused() {
        let store = isolatedStore()
        let pm = PlaybackManager(playbackRepository: nil, listeningTimeStore: store)
        pm.isPlaying = false
        pm.startListeningSessionForTesting(at: 1_000_000)
        pm.settleListeningPeriodically(nowMs: 1_000_000 + 60_000)
        XCTAssertEqual(store.totalMs, 0, "暂停态不周期结算（暂停时已整段结算）")
    }
}
