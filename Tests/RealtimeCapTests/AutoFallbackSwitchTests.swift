import XCTest
import RTModel

final class AutoFallbackSwitchTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_000)

    private func makeSwitch(_ policy: FallbackPolicy = .default, side: String = "识别") -> AutoFallbackSwitch {
        AutoFallbackSwitch(side: side, policy: policy)
    }

    func testDefaultPolicyValues() {
        let p = FallbackPolicy.default
        XCTAssertEqual(p.thresholdMs, 1800)
        XCTAssertEqual(p.failStreak, 3)
        XCTAssertEqual(p.recoverStreak, 3)
        XCTAssertEqual(p.trialIntervalSec, 15)
    }

    func testThresholdBoundaryAndStreakReset() {
        let sw = makeSwitch()
        XCTAssertEqual(sw.phase, .transformer)

        // 恰好等于阈值不算超阈值，并清零连续计数
        XCTAssertEqual(sw.note(1800, now: t0), .none)
        XCTAssertEqual(sw.failCount, 0)
        XCTAssertEqual(sw.note(1801, now: t0), .none)
        XCTAssertEqual(sw.failCount, 1)
        XCTAssertEqual(sw.note(1800, now: t0), .none)
        XCTAssertEqual(sw.failCount, 0)
        XCTAssertEqual(sw.phase, .transformer)

        // 连续 failStreak=3 次超阈值 → 切兜底
        XCTAssertEqual(sw.note(1900, now: t0), .none)
        XCTAssertEqual(sw.note(2000, now: t0.addingTimeInterval(0.5)), .none)
        let transition = sw.note(2000, now: t0.addingTimeInterval(1))
        guard case .toFallback(let reason) = transition else {
            return XCTFail("第三次连续超阈值应切换到兜底")
        }
        XCTAssertTrue(reason.contains("识别"))
        XCTAssertTrue(reason.contains("2000ms"))
        XCTAssertTrue(reason.contains("连续 3 次"))
        XCTAssertEqual(sw.phase, .fallback)
        XCTAssertEqual(sw.failCount, 0)
        XCTAssertEqual(sw.okCount, 0)
        XCTAssertEqual(sw.lastFallbackAt, t0.addingTimeInterval(1))

        // 兜底阶段继续喂延迟不影响状态
        XCTAssertEqual(sw.note(100, now: t0.addingTimeInterval(2)), .none)
        XCTAssertEqual(sw.phase, .fallback)
    }

    func testFallbackProbeIntervalAndRecovery() {
        let sw = makeSwitch()
        _ = sw.note(2000, now: t0)
        _ = sw.note(2000, now: t0)
        _ = sw.note(2000, now: t0)
        XCTAssertEqual(sw.phase, .fallback)

        // 试切间隔：满 trialIntervalSec 才允许
        XCTAssertFalse(sw.shouldProbe(now: t0.addingTimeInterval(14.9)))
        XCTAssertFalse(sw.beginProbe(now: t0.addingTimeInterval(14.9)))
        XCTAssertEqual(sw.phase, .fallback)
        XCTAssertTrue(sw.shouldProbe(now: t0.addingTimeInterval(15)))
        XCTAssertTrue(sw.beginProbe(now: t0.addingTimeInterval(15)))
        XCTAssertEqual(sw.phase, .probing)
        XCTAssertFalse(sw.beginProbe(now: t0.addingTimeInterval(30)))

        // probing：≤ 阈值累计 okCount，满 recoverStreak=3 切回
        XCTAssertEqual(sw.note(1800, now: t0.addingTimeInterval(15)), .none)
        XCTAssertEqual(sw.okCount, 1)
        XCTAssertEqual(sw.note(1700, now: t0.addingTimeInterval(16)), .none)
        XCTAssertEqual(sw.okCount, 2)
        let back = sw.note(1000, now: t0.addingTimeInterval(17))
        guard case .toTransformer(let reason) = back else {
            return XCTFail("连续 3 次正常应切回 Transformer")
        }
        XCTAssertTrue(reason.contains("识别"))
        XCTAssertEqual(sw.phase, .transformer)
        XCTAssertEqual(sw.failCount, 0)
        XCTAssertEqual(sw.okCount, 0)
        XCTAssertNil(sw.lastFallbackAt)
    }

    func testProbeFailureReturnsToFallbackAndRestartsInterval() {
        let sw = makeSwitch(FallbackPolicy(thresholdMs: 500, failStreak: 1,
                                           recoverStreak: 1, trialIntervalSec: 5))
        _ = sw.note(600, now: t0)
        XCTAssertEqual(sw.phase, .fallback)
        XCTAssertTrue(sw.beginProbe(now: t0.addingTimeInterval(5)))
        let retryAt = t0.addingTimeInterval(6)
        let failed = sw.note(501, now: retryAt)
        guard case .toFallback(let reason) = failed else {
            return XCTFail("试切仍超阈值应继续兜底")
        }
        XCTAssertTrue(reason.contains("试切仍超阈值"))
        XCTAssertEqual(sw.phase, .fallback)
        XCTAssertEqual(sw.lastFallbackAt, retryAt)
        XCTAssertEqual(sw.okCount, 0)
        XCTAssertFalse(sw.shouldProbe(now: retryAt.addingTimeInterval(4.9)))
        XCTAssertTrue(sw.shouldProbe(now: retryAt.addingTimeInterval(5)))
    }

    func testForceFallbackAndForceTransformerTransitions() {
        let sw = makeSwitch()
        XCTAssertFalse(sw.forceTransformer()) // 已在 transformer
        XCTAssertTrue(sw.forceFallback(now: t0))
        XCTAssertEqual(sw.phase, .fallback)
        XCTAssertEqual(sw.lastFallbackAt, t0)
        XCTAssertFalse(sw.forceFallback(now: t0.addingTimeInterval(1)))
        XCTAssertTrue(sw.beginProbe(now: t0.addingTimeInterval(15)))
        XCTAssertTrue(sw.forceFallback(now: t0.addingTimeInterval(16)))
        XCTAssertEqual(sw.lastFallbackAt, t0.addingTimeInterval(16))
        XCTAssertTrue(sw.forceTransformer())
        XCTAssertEqual(sw.phase, .transformer)
        XCTAssertNil(sw.lastFallbackAt)
        XCTAssertFalse(sw.forceTransformer())
    }

    func testPredictiveOverloadFallsBackFromTransformerAndProbing() {
        let sw = makeSwitch()
        let tr = sw.notePredictiveOverload(reason: "decode 1300ms > 1000ms", now: t0)
        guard case .toFallback(let reason) = tr else { return XCTFail("前瞻过载应直接落兜底") }
        XCTAssertTrue(reason.contains("前瞻健康信号"))
        XCTAssertTrue(reason.contains("decode 1300ms"))
        XCTAssertEqual(sw.phase, .fallback)
        XCTAssertEqual(sw.lastFallbackAt, t0)
        // 兜底阶段重复信号不产生重复切换
        XCTAssertEqual(sw.notePredictiveOverload(reason: "again", now: t0.addingTimeInterval(1)), .none)
        // probing 阶段也能落回兜底并重新计时
        let sw2 = makeSwitch()
        _ = sw2.note(2000, now: t0); _ = sw2.note(2000, now: t0); _ = sw2.note(2000, now: t0)
        XCTAssertTrue(sw2.beginProbe(now: t0.addingTimeInterval(15)))
        let tr2 = sw2.notePredictiveOverload(reason: "queue drop", now: t0.addingTimeInterval(16))
        guard case .toFallback = tr2 else { return XCTFail("probing 阶段前瞻过载也应回兜底") }
        XCTAssertEqual(sw2.lastFallbackAt, t0.addingTimeInterval(16))
    }

    func testResetPhases() {
        let sw = makeSwitch()
        _ = sw.note(2000, now: t0)
        _ = sw.note(2000, now: t0)
        sw.reset(phase: .fallback)
        XCTAssertEqual(sw.phase, .fallback)
        XCTAssertNotNil(sw.lastFallbackAt)
        XCTAssertEqual(sw.failCount, 0)
        XCTAssertEqual(sw.okCount, 0)

        sw.reset(phase: .probing)
        XCTAssertEqual(sw.phase, .probing)
        XCTAssertNil(sw.lastFallbackAt)

        sw.reset(phase: .transformer)
        XCTAssertEqual(sw.phase, .transformer)
        XCTAssertNil(sw.lastFallbackAt)
    }

    // MARK: - ModelRoutingConfig

    func testModelRoutingConfigDefaultsAndInvalidValuesIgnored() {
        TestSupport.bootstrapLog()
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }

        let fresh = ModelRoutingConfig.load(defaults)
        XCTAssertEqual(fresh, ModelRoutingConfig())

        defaults.set("not-a-mode", forKey: ModelRoutingConfig.Keys.runMode)
        defaults.set(50.0, forKey: ModelRoutingConfig.Keys.thresholdMs)      // < 100 忽略
        defaults.set(0, forKey: ModelRoutingConfig.Keys.failStreak)          // < 1 忽略
        defaults.set(0, forKey: ModelRoutingConfig.Keys.recoverStreak)       // < 1 忽略
        defaults.set(-1.0, forKey: ModelRoutingConfig.Keys.trialIntervalSec) // < 0 忽略
        let loaded = ModelRoutingConfig.load(defaults)
        XCTAssertEqual(loaded, ModelRoutingConfig())
    }

    func testModelRoutingConfigSaveLoadRoundTrip() {
        TestSupport.bootstrapLog()
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }

        var c = ModelRoutingConfig()
        c.runMode = .transformer
        c.asrTransformer = .qwen3_1_7b
        c.asrFallback = .zipformer
        c.mtTransformer = .qwen3_4b
        c.policy = FallbackPolicy(thresholdMs: 1200, failStreak: 4,
                                  recoverStreak: 5, trialIntervalSec: 20)
        c.save(defaults)

        XCTAssertEqual(defaults.string(forKey: ModelRoutingConfig.Keys.runMode), "transformer")
        XCTAssertEqual(defaults.string(forKey: ModelRoutingConfig.Keys.asrTransformer), "qwen3-asr-1.7b")
        XCTAssertEqual(defaults.string(forKey: ModelRoutingConfig.Keys.asrFallback), "zipformer")
        XCTAssertEqual(defaults.string(forKey: ModelRoutingConfig.Keys.mtTransformer), "qwen3.5-4b")
        XCTAssertEqual(defaults.double(forKey: ModelRoutingConfig.Keys.thresholdMs), 1200)
        XCTAssertEqual(defaults.integer(forKey: ModelRoutingConfig.Keys.failStreak), 4)
        XCTAssertEqual(defaults.integer(forKey: ModelRoutingConfig.Keys.recoverStreak), 5)
        XCTAssertEqual(defaults.double(forKey: ModelRoutingConfig.Keys.trialIntervalSec), 20)

        XCTAssertEqual(ModelRoutingConfig.load(defaults), c)
        XCTAssertTrue(c.summary.contains("runMode=transformer"))
        XCTAssertTrue(c.summary.contains("thresholdMs=1200"))
        XCTAssertTrue(c.summary.contains("failStreak=4"))
    }

    func testModelRoutingConfigLowerBoundsAccepted() {
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }

        defaults.set(100.0, forKey: ModelRoutingConfig.Keys.thresholdMs)
        defaults.set(1, forKey: ModelRoutingConfig.Keys.failStreak)
        defaults.set(1, forKey: ModelRoutingConfig.Keys.recoverStreak)
        defaults.set(0.0, forKey: ModelRoutingConfig.Keys.trialIntervalSec)
        let c = ModelRoutingConfig.load(defaults)
        XCTAssertEqual(c.policy.thresholdMs, 100)
        XCTAssertEqual(c.policy.failStreak, 1)
        XCTAssertEqual(c.policy.recoverStreak, 1)
        XCTAssertEqual(c.policy.trialIntervalSec, 0)
    }
}