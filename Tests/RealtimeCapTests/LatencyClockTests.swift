import XCTest
import RTModel

final class LatencyClockTests: XCTestCase {
    func testGlobalRangeRestoresEpochBaseAcrossReset() {
        let r1 = LatencyClock.globalRangeMs(epochBaseMs: 0, audioStartMs: 1000, audioEndMs: 2600)
        XCTAssertEqual(r1.start, 1000)
        XCTAssertEqual(r1.end, 2600)
        // _reset_stream_context 推进 epoch base 后，本地区间从 0 重新计数，但全局仍连续递增
        let r2 = LatencyClock.globalRangeMs(epochBaseMs: 205_000, audioStartMs: 0, audioEndMs: 800)
        XCTAssertEqual(r2.start, 205_000)
        XCTAssertEqual(r2.end, 205_800)
        XCTAssertGreaterThan(r2.end, r1.end)
    }

    func testGlobalRangeClampsInvalidInputs() {
        let r = LatencyClock.globalRangeMs(epochBaseMs: -50, audioStartMs: -10, audioEndMs: -20)
        XCTAssertEqual(r.start, 0)
        XCTAssertEqual(r.end, 0)
        let r2 = LatencyClock.globalRangeMs(epochBaseMs: 100, audioStartMs: 300, audioEndMs: 100)
        XCTAssertEqual(r2.start, 400)
        XCTAssertEqual(r2.end, 400)
    }

    func testAsrLatencyUsesSameMonotonicClock() {
        // 进程开始 10s，采集从 2s 开始，句末音频 3s → 延迟 5s
        let ms = LatencyClock.asrLatencyMs(now: 10, audioOffset: 2, rangeEnd: 5)
        XCTAssertEqual(ms, 3000, accuracy: 0.001)
        // 跨 reset 后 rangeEnd 全局 208s，但 now/audioOffset 同步推进，不应再出现 208924ms 伪延迟
        let acrossReset = LatencyClock.asrLatencyMs(now: 211, audioOffset: 2, rangeEnd: 208)
        XCTAssertEqual(acrossReset, 1000, accuracy: 0.001)
        XCTAssertFalse(LatencyClock.isAnomalous(acrossReset))
        XCTAssertEqual(LatencyClock.asrLatencyMs(now: 1, audioOffset: 2, rangeEnd: 1), 0, accuracy: 0.001)
    }

    func testPausedDurationIsExcludedFromAudioOffset() {
        // 暂停 22s 后继续：音频采样时钟只走了 2s，wall clock 多走 22s；
        // audioOffset 顺延 22s 后，asr 延迟应回到 0.5s 而不是 22.5s。
        let offset = LatencyClock.activeAudioOffset(clockStartOffset: 0, pausedSeconds: 22)
        XCTAssertEqual(offset, 22, accuracy: 0.001)
        let latency = LatencyClock.asrLatencyMs(now: 25.5, audioOffset: offset, rangeEnd: 3)
        XCTAssertEqual(latency, 500, accuracy: 0.001)
        XCTAssertFalse(LatencyClock.isAnomalous(latency))
        // 负数暂停时长被夹为 0，不影响正常时基
        XCTAssertEqual(LatencyClock.activeAudioOffset(clockStartOffset: 3, pausedSeconds: -5), 3, accuracy: 0.001)
    }

    func testAnomalyThresholdTenSeconds() {
        XCTAssertFalse(LatencyClock.isAnomalous(10_000))
        XCTAssertTrue(LatencyClock.isAnomalous(10_001))
        XCTAssertTrue(LatencyClock.isAnomalous(208_924))
    }

    func testUtteranceMetaGlobalComputedProperties() {
        let meta = UtteranceMeta(streamEpoch: 2, seq: 7, audioStartMs: 250, audioEndMs: 1450,
                                 epochBaseMs: 118_000)
        XCTAssertEqual(meta.globalAudioStartMs, 118_250)
        XCTAssertEqual(meta.globalAudioEndMs, 119_450)
    }
}
