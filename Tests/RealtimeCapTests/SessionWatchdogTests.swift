import AVFoundation
import XCTest
import RTCore
import RTModel
import RTASR
import RTTranslation
import RTPipeline
import RTStyle

/// 2026-12-28《内外部音频仍会中断识别-根治方案》P0-3 / P1 单测。
@MainActor
final class SessionWatchdogTests: XCTestCase {

    private func makeCoordinator() -> (PipelineCoordinator, SettingsStore, String) {
        TestSupport.bootstrapLog()
        let (defaults, suite) = TestSupport.makeDefaults()
        let settings = SettingsStore(defaults: defaults)
        let coordinator = PipelineCoordinator(settings: settings, engine: TranslationEngine(),
                                              styleStore: TestSupport.makeStyleStore(),
                                              overlay: FakeOverlay(), speechOutput: SpeechOutput())
        return (coordinator, settings, suite)
    }

    private final class DummyASRBackend: ASRBackend {
        func prepare() async throws {}
        func ingest(_ buffer: AVAudioPCMBuffer) {}
        func finish() {}
    }

    // B2：4s 无原始 ASR 输出 → 告警并执行有界恢复（固定 transformer 重启本地桥），仍无输出每 8s 重试；恢复输出即结束告警态
    func testWatchdogAlertsAt4sAndPerformsBoundedRecovery() {
        let (coordinator, settings, suite) = makeCoordinator()
        defer {
            coordinator.queue.queueTick?.cancel()
            TestSupport.cleanDefaults(suite)
        }
        let session = coordinator.session
        var now = 100.0
        var buffers = 0
        var recoveries: [String] = []
        settings.runMode = .transformer
        session.isRunning = true
        session.asrActivePlan = .transformer(.qwen3_1_7b)
        session.watchdogClock = { now }
        session.watchdogActivityProvider = {
            buffers += 1
            return (buffers, now)
        }
        session.bridgeAutoRestartAction = { _, reason in recoveries.append(reason) }
        session.resetASRWatchdog()
        defer { session.isRunning = false }

        // 4 秒内不告警、不恢复
        for step in 0..<16 {
            now = 100.0 + Double(step) * 0.25
            session.tickASRWatchdog()
        }
        XCTAssertEqual(session.asrWatchdogAlerts, 0)
        XCTAssertEqual(session.asrWatchdogStage, 0)
        XCTAssertEqual(recoveries.count, 0)

        // 第 4 秒：先告警，不立即重启桥（4–8s 自然句间停顿不能误伤）
        now = 104.0
        session.tickASRWatchdog()
        XCTAssertEqual(session.asrWatchdogAlerts, 1)
        XCTAssertEqual(session.asrWatchdogStage, 1)
        XCTAssertEqual(session.asrWatchdogRecoveries, 0)
        XCTAssertEqual(session.asrWatchdogLastAction, "alert")
        XCTAssertEqual(recoveries.count, 0)

        // 8s 仍无输出：继续观察；满 12s 才执行一次有界恢复（固定 transformer 模式重启本地桥）
        now = 110.0
        session.tickASRWatchdog()
        XCTAssertEqual(session.asrWatchdogAlerts, 1)
        XCTAssertEqual(recoveries.count, 0)
        now = 112.0
        session.tickASRWatchdog()
        XCTAssertEqual(session.asrWatchdogAlerts, 1)
        XCTAssertEqual(session.asrWatchdogRecoveries, 1)
        XCTAssertEqual(session.asrWatchdogLastAction, "restart")
        XCTAssertEqual(recoveries.count, 1)

        // 恢复后仍无输出：每 8s 冷却重试一次，不刷屏也不放弃
        now = 119.0
        session.tickASRWatchdog()
        XCTAssertEqual(recoveries.count, 1)
        now = 120.5
        session.tickASRWatchdog()
        XCTAssertEqual(recoveries.count, 2, "仍无输出时每 8s 有界重试，不刷屏也不放弃")

        // 恢复任意原始输出（含 history-gate 拒收前）→ 结束告警态
        now = 121.0
        session.noteASROutput()
        XCTAssertEqual(session.asrWatchdogStage, 0)
        XCTAssertEqual(session.asrWatchdogLastAction, "recovered")
    }

    // B2 前瞻健康信号：autoFallback 下连续 decode 超块预算 → 不等结果返回即切兜底；transformer 固定模式不偷换模型
    func testPredictiveDecodeSlowTriggersAutoFallbackOnlyInAutoMode() {
        let (coordinator, settings, suite) = makeCoordinator()
        defer {
            coordinator.queue.queueTick?.cancel()
            TestSupport.cleanDefaults(suite)
        }
        let session = coordinator.session
        var now = 200.0
        session.isRunning = true
        session.watchdogClock = { now }
        session.asrActivePlan = .transformer(.qwen3_1_7b)
        session.asrSwitch.reset(phase: .transformer)
        var downgradedPlans: [ASRPlan] = []
        session.asrCapacityDowngradeAction = { plan, _ in downgradedPlans.append(plan) }
        defer { session.isRunning = false }

        settings.runMode = .transformer
        now = 205.0
        session.noteASRHealth(ASRHealthEvent(kind: .decodeSlow, decodeMs: 1250, budgetMs: 1000, consecutive: 2))
        XCTAssertEqual(session.asrHealthEventCount, 1)
        XCTAssertEqual(session.asrSwitch.phase, .transformer, "固定 transformer 模式不得静默切到机翻兜底")
        XCTAssertFalse(session.asrCapacityDowngraded, "一次瞬时过载只计数，不立刻降级")
        XCTAssertTrue(downgradedPlans.isEmpty)
        now = 210.0
        session.noteASRHealth(ASRHealthEvent(kind: .decodeSlow, decodeMs: 1300, budgetMs: 1000, consecutive: 3))
        XCTAssertTrue(session.asrCapacityDowngraded, "60s 内两次前瞻过载 → 同一 Transformer 家族降为 0.6B")
        XCTAssertEqual(downgradedPlans, [.transformer(.qwen3_0_6b)])
        XCTAssertTrue(session.modelNote.contains("0.6B"), "降级必须有明确界面/日志说明，不能静默")
        XCTAssertEqual(session.asrWatchdogRecoveries, 0)

        settings.runMode = .autoFallback
        session.noteASRHealth(ASRHealthEvent(kind: .decodeSlow, decodeMs: 1300, budgetMs: 1000, consecutive: 4))
        XCTAssertEqual(session.asrHealthEventCount, 3)
        XCTAssertEqual(session.asrHealthSlowStreak, 4)
        XCTAssertEqual(session.asrSwitch.phase, .fallback,
                       "前瞻过载信号必须直接落兜底，不等 ASR 结果返回后的 lag")
        XCTAssertNil(session.asrProbeAt)
    }

    // B2：autoFallback 看门狗 4s 无输出时直接切兜底（不是等结果返回才喂 lag）
    func testWatchdogRecoverySwitchesFallbackInAutoMode() {
        let (coordinator, settings, suite) = makeCoordinator()
        defer {
            coordinator.queue.queueTick?.cancel()
            TestSupport.cleanDefaults(suite)
        }
        let session = coordinator.session
        settings.runMode = .autoFallback
        session.isRunning = true
        session.asrActivePlan = .transformer(.qwen3_1_7b)
        session.asrSwitch.reset(phase: .transformer)
        defer { session.isRunning = false }
        session.performASRWatchdogRecovery(reason: "test")
        XCTAssertEqual(session.asrSwitch.phase, .fallback)
        XCTAssertEqual(session.asrWatchdogRecoveries, 1)
        XCTAssertEqual(session.asrWatchdogLastAction, "fallback")
    }

    // B-1.2：没声音 / 缓冲停滞时不能误告警
    func testWatchdogIgnoredWhenSilentOrBuffersStalled() {
        let (coordinator, _, suite) = makeCoordinator()
        defer { TestSupport.cleanDefaults(suite) }
        let session = coordinator.session
        var now = 300.0
        var buffers = 0
        session.watchdogClock = { now }
        session.resetASRWatchdog()

        // 缓冲在涨但最近 3 秒内无人声（lastVoiceUptime 太旧）→ 不告警
        session.watchdogActivityProvider = { buffers += 1; return (buffers, now - 10.0) }
        for step in 0..<24 {
            now = 300.0 + Double(step) * 0.25
            session.tickASRWatchdog()
        }
        XCTAssertEqual(session.asrWatchdogAlerts, 0)

        // 有人声但缓冲计数停滞 >1s → 不告警
        session.watchdogActivityProvider = { (5, now) }
        now = 320.0
        session.resetASRWatchdog()
        session.tickASRWatchdog()
        for step in 1..<12 {
            now = 320.0 + Double(step) * 0.5
            session.tickASRWatchdog()
        }
        XCTAssertEqual(session.asrWatchdogAlerts, 0)
    }

    // B-1.2：history-gate 拒收前的原始 ASR 输出也算“识别活着”，会刷新 4s 存活计时
    func testRawASRResultBeforeHistoryGateCountsAsAlive() {
        let (coordinator, _, suite) = makeCoordinator()
        defer {
            coordinator.queue.queueTick?.cancel()
            TestSupport.cleanDefaults(suite)
        }
        coordinator.historyMarks.register(text: "Okay.", origin: .system)
        let session = coordinator.session
        var now = 400.0
        var buffers = 0
        session.watchdogClock = { now }
        session.watchdogActivityProvider = { buffers += 1; return (buffers, now) }
        session.resetASRWatchdog()

        now = 401.0
        // 桥标记回放候选 → 被准入层拒收；拒收前的原始结果仍计入“识别存活”
        let replay = UtteranceMeta(streamEpoch: 1, seq: 1, audioStartMs: 0, audioEndMs: 500, isReplayCandidate: true)
        coordinator.handle(.result(ASRResult(text: "Okay.", rangeStart: 0, rangeEnd: 0.5,
                                             finalizationTime: 0.5, asrLatency: 0, isSettled: true,
                                             utterance: replay)))
        XCTAssertEqual(coordinator.stage.currentSource, "")   // 回放候选拒收
        now = 404.0
        session.tickASRWatchdog()
        XCTAssertEqual(session.asrWatchdogAlerts, 0)          // 距 401 只过了 3s
        now = 405.0
        session.tickASRWatchdog()
        XCTAssertEqual(session.asrWatchdogAlerts, 1)          // 满 4s 才告警
    }

    // P0-3.2：桥进程意外退出 → 自动重启并重连（2 秒去重）；用户停止（非 running）不重启
    func testBridgeUnexpectedExitAutoRestartAndDebounce() {
        let (coordinator, _, suite) = makeCoordinator()
        defer {
            coordinator.queue.queueTick?.cancel()
            TestSupport.cleanDefaults(suite)
        }
        let session = coordinator.session
        var now = 500.0
        var restarts: [String] = []
        session.watchdogClock = { now }
        session.isRunning = true
        session.transcriber = DummyASRBackend()
        session.bridgeAutoRestartAction = { origin, reason in
            restarts.append("\(origin?.rawValue ?? "main"):\(reason)")
        }
        defer {
            session.transcriber = nil
            session.isRunning = false
        }
        XCTAssertTrue(session.scheduleBridgeAutoRestart(origin: nil, reason: "本地识别进程提前退出（code 1）"))
        XCTAssertEqual(restarts.count, 1)
        // 2 秒内重复退出事件去重
        XCTAssertFalse(session.scheduleBridgeAutoRestart(origin: nil, reason: "本地识别进程提前退出（code 1）"))
        XCTAssertEqual(restarts.count, 1)
        // 超过 2 秒后允许再次自动重启
        now = 503.0
        XCTAssertTrue(session.scheduleBridgeAutoRestart(origin: nil, reason: "本地识别进程提前退出（code 2）"))
        XCTAssertEqual(restarts.count, 2)
        // routeASREvent 收到“本地识别进程提前退出”失败事件也会触发自动重启
        now = 510.0
        session.routeASREvent(.failure("本地识别进程提前退出（code 9）：boom"), origin: nil)
        XCTAssertEqual(restarts.count, 3)
        // 用户停止（isRunning=false）时不会自动重启
        session.isRunning = false
        now = 520.0
        XCTAssertFalse(session.scheduleBridgeAutoRestart(origin: nil, reason: "本地识别进程提前退出（code 10）"))
        XCTAssertEqual(restarts.count, 3)
    }

    // B-2：显示态纯投影；上一块/当前句的历史准入由 SubtitleAdmissionService 调用前统一判定
    func testPreviousAdmissionRejectsBeforeDisplayAndStageIsPureProjection() {
        TestSupport.bootstrapLog()
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        let overlay = FakeOverlay()
        let stage = SubtitleStage(settings: settings, styleStore: TestSupport.makeStyleStore(),
                                  overlay: overlay)
        let admission = SubtitleAdmissionService()
        let oldMark = admission.registerHistory(text: "Old line.", origin: .system)

        XCTAssertTrue(admission.allowsDisplay(text: "Fresh line.", ownedMark: nil,
                                              gate: "test-previous"))
        stage.setPrevious(source: "Fresh line.", target: "新句", origin: .system,
                          historyMark: nil, provisional: false, degraded: false)
        XCTAssertEqual(stage.previousSource, "Fresh line.")
        XCTAssertEqual(stage.previousTarget, "新句")

        // HV-32：显示态纯投影，同文新实例不按文本否决
        XCTAssertTrue(admission.allowsDisplay(text: "Old line.", ownedMark: nil,
                                              gate: "test-previous"))
        // 显式带标旧对象进入仍被准入层拒绝并计 markedInstance
        let replayKey = UtteranceKey(sessionID: "s", origin: .system, streamEpoch: 1,
                                     audioStartMs: 0, audioEndMs: 500, seq: 1)
        guard case .reject(let reason) = admission.admit(text: "Old line.", gate: "test-previous-marked",
                                                         utteranceKey: replayKey, mark: oldMark) else {
            return XCTFail("显式带标旧对象应被拒绝")
        }
        XCTAssertEqual(reason, .markedInstance)
        XCTAssertGreaterThanOrEqual(admission.historyStore.stats.rejectedCount, 1)
        XCTAssertTrue(admission.allowsDisplay(text: "Old line.", ownedMark: oldMark,
                                              gate: "test-previous-own"))
    }

    func testHistoryGateLogThrottledPerFingerprint() {
        TestSupport.bootstrapLog()
        let store = HistoryMarkStore()
        let text = "Throttle line \(UUID().uuidString.prefix(8))."
        store.register(text: text, origin: .system)
        let gate = "TestThrottle-\(UUID().uuidString.prefix(8))"
        let url = Log.fileURL
        let before = (try? Data(contentsOf: url))?.count ?? 0
        _ = store.reject(text: text, gate: gate)
        _ = store.reject(text: text, gate: gate)
        _ = store.reject(text: text, gate: gate)
        let afterData = (try? Data(contentsOf: url)) ?? Data()
        let appended = afterData.count > before ? afterData.subdata(in: before..<afterData.count) : Data()
        let appendedText = String(data: appended, encoding: .utf8) ?? ""
        let hits = appendedText.components(separatedBy: "[\(gate)]").count - 1
        XCTAssertEqual(store.stats.rejectedCount, 3)
        XCTAssertEqual(hits, 1)
    }
}
