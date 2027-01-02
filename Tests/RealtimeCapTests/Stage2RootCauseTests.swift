import XCTest
import Foundation
@testable import RTModel
@testable import RTTranslation
@testable import RTVerify
import RTCore
import RTASR
@testable import RTPipeline
import RTStyle
@testable import RTUI

@MainActor
final class Stage2RootCauseTests: XCTestCase {

    // MARK: - Helpers

    private final class Stage2DelayedEngine: TranslationPerforming {
        var calls: [String] = []
        let delayNs: UInt64
        /// 确定性测试闸门：为 true 时第一稿挂起，等测试把全部 partial 都灌进来再放行，
        /// 避免慢机器上 10×20ms 睡眠超过引擎延迟而多发一轮（不改变产品/断言语义）。
        let gateFirst: Bool
        private var firstReleased = false
        private var index = 0
        init(delayNs: UInt64 = 40_000_000, gateFirst: Bool = false) {
            self.delayNs = delayNs
            self.gateFirst = gateFirst
        }
        func releaseFirst() { firstReleased = true }
        func translate(_ text: String) async throws -> (String, Double) {
            calls.append(text)
            index += 1
            let n = index
            if gateFirst && n == 1 && !firstReleased {
                while !firstReleased {
                    try? await Task.sleep(nanoseconds: 5_000_000)
                }
            }
            try? await Task.sleep(nanoseconds: delayNs)
            try Task.checkCancellation()
            return ("译文第\(n)版。", 0.05)
        }
        func translate(_ request: TranslationRequest) async throws -> (String, Double) {
            try await translate(request.text)
        }
        func translateOffline(_ text: String) async throws -> (String, Double) { ("离线译文。", 0.01) }
        func noteBackend(_ s: String) {}
    }

    private final class Box<T> {
        var value: T
        init(_ value: T) { self.value = value }
    }

    private func poll(timeout: Double = 2.0, until predicate: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        return predicate()
    }

    private func makeGateFixture() -> (gate: ProcessGateAdapter, settings: SettingsStore, stage: SubtitleStage,
                                       recorder: CueRecorder, queue: SentenceQueue, suite: String, defaults: UserDefaults) {
        let engine = TranslationEngine()
        let gate = ProcessGateAdapter(engine: engine)
        let (defaults, suite) = TestSupport.makeDefaults()
        let settings = SettingsStore(defaults: defaults)
        settings.targetLocale = "zh-Hans"
        let stage = SubtitleStage(settings: settings, styleStore: TestSupport.makeStyleStore(), overlay: FakeOverlay())
        let recorder = CueRecorder()
        let queue = SentenceQueue(engine: engine)
        gate.settings = settings; gate.stage = stage; gate.queue = queue; gate.recorder = recorder
        queue.settings = settings; queue.stage = stage; queue.recorder = recorder; queue.gate = gate
        return (gate, settings, stage, recorder, queue, suite, defaults)
    }

    // MARK: - P1-4：复核回改只允许 2.5s 内改屏；超时/上一句只更新历史

    func testCanRewriteScreenBoundaryAndZeroTimestamp() {
        XCTAssertTrue(ProcessGateAdapter.canRewriteScreen(fullShownAt: 100, now: 102.5))
        XCTAssertFalse(ProcessGateAdapter.canRewriteScreen(fullShownAt: 100, now: 102.5001))
        XCTAssertFalse(ProcessGateAdapter.canRewriteScreen(fullShownAt: 0, now: 100.5))
        XCTAssertFalse(ProcessGateAdapter.canRewriteScreen(fullShownAt: 105, now: 102))
        XCTAssertEqual(ProcessGateAdapter.reviewScreenRewriteWindow, 2.5)
    }

    func testReviewAdoptionRewritesCurrentWithinWindowButHistoryOnlyAfterWindow() {
        let f = makeGateFixture()
        defer { TestSupport.cleanDefaults(f.suite) }
        let clock = FakeClock(100)
        f.stage.clock = clock
        let src = "I teach chemistry at the university."
        let bad = "我在大学教化学。"
        let fix = "我在大学教化学课。"
        f.queue.currentSentenceID = 31
        f.queue.currentSourceRevision = 4
        f.stage.currentSource = src
        f.stage.currentTarget = bad
        f.stage.targetIsProvisional = false
        f.stage.fullShownAt = 100
        f.recorder.cues.append(Cue(source: src, target: bad, isFinal: true,
                                    sentenceID: 31, revision: 4))

        // 2.4s：窗口内 → 回改屏幕 + 历史
        clock.value = 102.4
        let inWindow = f.gate.adoptReviewedTranslation(source: src, translation: bad, fixed: fix,
                                                       sentenceID: 31, revision: 4)
        XCTAssertTrue(inWindow.screen)
        XCTAssertTrue(inWindow.history)
        XCTAssertEqual(f.stage.currentTarget, fix)
        XCTAssertEqual(f.recorder.cues.first?.target, fix)

        // 新一句展示 3.0s 后才收到复核 → 只更新历史，屏幕保持读者已看到的文字
        let src2 = "The meeting starts at 3:30 tomorrow afternoon."
        let bad2 = "会议明天下午开始。"
        let fix2 = "会议明天下午 3:30 开始。"
        f.queue.currentSentenceID = 32
        f.queue.currentSourceRevision = 2
        f.stage.currentSource = src2
        f.stage.currentTarget = bad2
        f.stage.targetIsProvisional = false
        f.stage.fullShownAt = 100
        f.recorder.cues.append(Cue(source: src2, target: bad2, isFinal: true,
                                    sentenceID: 32, revision: 2))
        clock.value = 103.0
        let late = f.gate.adoptReviewedTranslation(source: src2, translation: bad2, fixed: fix2,
                                                   sentenceID: 32, revision: 2)
        XCTAssertFalse(late.screen)
        XCTAssertTrue(late.history)
        XCTAssertEqual(f.stage.currentTarget, bad2, "超过 2.5s 不得再改屏幕")
        XCTAssertEqual(f.recorder.cues.last?.target, fix2, "历史仍必须被更正")
        XCTAssertTrue(ProcessGateAdapter.reviewAdoptionEffect(screen: late.screen, history: late.history)
            .contains("仅更新历史"))
    }

    func testReviewAdoptionNeverRewritesPushedPreviousLine() {
        let f = makeGateFixture()
        defer { TestSupport.cleanDefaults(f.suite) }
        let clock = FakeClock(200)
        f.stage.clock = clock
        let src = "This sentence has been pushed to the previous line."
        let bad = "这句话已经被顶到上一句。"
        let fix = "这句话已经被推到上一行了。"
        f.queue.previousSentenceID = 41
        f.queue.previousSourceRevision = 3
        f.stage.previousSource = src
        f.stage.previousTarget = bad
        f.stage.previousTargetIsProvisional = false
        f.stage.previousFullShownAt = 200
        f.queue.currentSentenceID = 42
        f.queue.currentSourceRevision = 1
        f.stage.currentSource = "Another line."
        f.stage.currentTarget = "另一句。"
        f.stage.fullShownAt = 200.2
        f.recorder.cues.append(Cue(source: src, target: bad, isFinal: true,
                                    sentenceID: 41, revision: 3))
        clock.value = 200.5 // 上一句即便在 2.5s 内也不回改屏幕
        let res = f.gate.adoptReviewedTranslation(source: src, translation: bad, fixed: fix,
                                                  sentenceID: 41, revision: 3)
        XCTAssertFalse(res.screen)
        XCTAssertTrue(res.history)
        XCTAssertEqual(f.stage.previousTarget, bad)
        XCTAssertEqual(f.recorder.cues.first?.target, fix)
    }

    func testReviewAdoptionLaneCaptionUsesFullShownAtWindow() {
        let f = makeGateFixture()
        defer { TestSupport.cleanDefaults(f.suite) }
        let clock = FakeClock(300)
        f.stage.clock = clock
        let src = "The meeting starts at 3:30 tomorrow afternoon."
        let bad = "会议明天下午开始。"
        let fix = "会议明天下午 3:30 开始。"
        f.queue.currentSentenceID = 51
        f.queue.currentSourceRevision = 5
        f.stage.updateLane(origin: .system, source: src, target: bad, provisional: true,
                           degraded: true, sentenceID: 51, revision: 5)
        // provisional → final：记录首次完整上屏时刻 300
        f.stage.updateLaneCaption(origin: .system, target: bad, provisional: false, degraded: true,
                                  revision: 5, expectedSentenceID: 51, expectedSource: src)
        XCTAssertEqual(f.stage.laneCaptions[.system]?.fullShownAt ?? 0, 300, accuracy: 0.001)
        f.recorder.cues.append(Cue(source: src, target: bad, isFinal: true,
                                    sentenceID: 51, revision: 5, origin: .system, degraded: true))

        // 1.5s 后：车道可回改
        clock.value = 301.5
        let onTime = f.gate.adoptReviewedTranslation(source: src, translation: bad, fixed: fix,
                                                     sentenceID: 51, revision: 5)
        XCTAssertTrue(onTime.screen)
        XCTAssertTrue(onTime.history)
        XCTAssertEqual(f.stage.laneCaptions[.system]?.target, fix)

        // 同样场景 2.6s 后才回：只改历史，不改车道
        let src2 = "We are going to finish this project today."
        let bad2 = "我们今天会完成这个项目。"
        let fix2 = "我们今天就能完成这个项目。"
        f.queue.currentSentenceID = 52
        f.queue.currentSourceRevision = 1
        f.stage.updateLane(origin: .system, source: src2, target: bad2, provisional: true,
                           degraded: false, sentenceID: 52, revision: 1)
        f.stage.updateLaneCaption(origin: .system, target: bad2, provisional: false, degraded: false,
                                  revision: 1, expectedSentenceID: 52, expectedSource: src2)
        f.recorder.cues.append(Cue(source: src2, target: bad2, isFinal: true,
                                    sentenceID: 52, revision: 1, origin: .system))
        clock.value = 304.2
        let late = f.gate.adoptReviewedTranslation(source: src2, translation: bad2, fixed: fix2,
                                                   sentenceID: 52, revision: 1)
        XCTAssertFalse(late.screen)
        XCTAssertTrue(late.history)
        XCTAssertEqual(f.stage.laneCaptions[.system]?.target, bad2)
        XCTAssertEqual(f.recorder.cues.last?.target, fix2)
    }

    // MARK: - P1-4：短句双译一致性阈值校准（"I teach chemistry." 合法改写不误报）

    func testShortUtteranceConsistencyCalibration() {
        XCTAssertEqual(ShortUtteranceConsistency.similarityThreshold, 0.30, accuracy: 0.0001)
        // "我教化学。" vs "我是化学老师。" 相似度 0.50：旧阈值 0.55 会误报冲突，新阈值不应报
        let ok = ShortUtteranceConsistency.judge(source: "I teach chemistry.",
                                                 primary: "我教化学。", alternate: "我是化学老师。",
                                                 targetLocale: "zh-Hans")
        XCTAssertEqual(ok.similarity, 0.50, accuracy: 0.01)
        XCTAssertTrue(ok.alternateUsable)
        XCTAssertFalse(ok.conflict, "合法同义改写不应追加 4B 复核；reason=\(ok.reason)")
        // 明显错译（旧刚性测试）仍必须报冲突
        let bad = ShortUtteranceConsistency.judge(source: "No way.",
                                                  primary: "这真是一句。", alternate: "不可能。",
                                                  targetLocale: "zh-Hans")
        XCTAssertTrue(bad.conflict, "明显错译仍须报分歧")
        XCTAssertLessThan(bad.similarity, ShortUtteranceConsistency.similarityThreshold)
    }

    // MARK: - P1-5：部分句阈值 / 合并请求 / 长句持续递进 / 取消 ≤2

    func testPartialPreviewDecisionThresholds() {
        // 同文/空文不请求
        XCTAssertFalse(PipelineCoordinator.shouldRequestPartialPreview(text: "Short.", lastTranslated: "Short.",
                                                                       waited: 5, isFirstPreview: false))
        // 首稿立即
        XCTAssertTrue(PipelineCoordinator.shouldRequestPartialPreview(
            text: "This is a rather long opening sentence that keeps growing in real time.",
            lastTranslated: "", waited: 0, isFirstPreview: true))
        // ≤16 字短句立即（即便只多 1 字、未等待）
        let short16 = String(repeating: "a", count: 16)
        XCTAssertTrue(PipelineCoordinator.shouldRequestPartialPreview(
            text: short16, lastTranslated: String(repeating: "a", count: 15), waited: 0, isFirstPreview: false))
        // 长句小增量合并。增长 4 字或距上次请求约一个识别块就更新。
        let base17 = String(repeating: "b", count: 17)
        XCTAssertFalse(PipelineCoordinator.shouldRequestPartialPreview(
            text: base17 + "c", lastTranslated: base17, waited: 0.3, isFirstPreview: false))
        XCTAssertTrue(PipelineCoordinator.shouldRequestPartialPreview(
            text: base17 + "1234", lastTranslated: base17, waited: 0.3, isFirstPreview: false))
        XCTAssertTrue(PipelineCoordinator.shouldRequestPartialPreview(
            text: base17 + "c", lastTranslated: base17, waited: 0.45, isFirstPreview: false))
        XCTAssertFalse(PipelineCoordinator.shouldRequestPartialPreview(
            text: base17 + "c", lastTranslated: base17, waited: 0.44, isFirstPreview: false))
        // 改写已撤掉原草稿，不应再等一个块。新句同文也独立请求。
        XCTAssertTrue(PipelineCoordinator.shouldRequestPartialPreview(
            text: "Turn right at the door", lastTranslated: "Turn left at the door", waited: 0, isFirstPreview: false))
        XCTAssertTrue(PipelineCoordinator.shouldRequestPartialPreview(
            text: "Hello", lastTranslated: "Hello", waited: 0, isFirstPreview: true))
    }

    func testLaneRequestsLatestRevisionWhenTextGrowsDuringTranslation() async {
        let (c, settings, suite) = makeCoordinator()
        let oldLatency = UserDefaults.standard.object(forKey: LocalLLMTranslator.simKey)
        defer {
            UserDefaults.standard.set(oldLatency, forKey: LocalLLMTranslator.simKey)
            c.finishSeparateLanes()
            TestSupport.cleanDefaults(suite)
        }
        LocalLLMTranslator.simulatedLatencyMs = 35
        settings.runMode = .transformer
        settings.sourceLocale = "en-US"
        settings.targetLocale = "zh-Hans"
        c.engine.configure(runMode: .transformer, model: .qwen3_0_8b, policy: .default)
        c.gate.processVerification.enabled = false
        let lane = RecognitionLane(origin: .system, coordinator: c)
        c.lanes[.system] = lane
        let meta = UtteranceMeta(streamEpoch: 1, seq: 1, audioStartMs: 100,
                                 audioEndMs: 1000, sentenceState: .provisional)
        let first = "Welcome to the news"
        let latest = first + " and the weather forecast"
        // Exercise revisions *during* inference. Decodes delivered before the
        // worker starts are deliberately coalesced into one call (covered in
        // LiveCaptionContinuityTests).
        c.handleLaneResult(origin: .system, text: first, rangeEnd: 1, isSettled: false, utteranceMeta: meta)
        let started = await poll { c.dispatcher.engineTranslateCount == 1 }
        XCTAssertTrue(started)
        for text in [first + " and the weather", latest] {
            c.handleLaneResult(origin: .system, text: text, rangeEnd: 1, isSettled: false, utteranceMeta: meta)
        }
        XCTAssertEqual(c.stage.displayedLanes[.system]?.source, latest)
        let completed = await poll {
            c.dispatcher.engineTranslateCount == 2 &&
            c.stage.displayedLanes[.system]?.target == LocalLLMTranslator.simulatedOutput
        }
        XCTAssertTrue(completed)
        XCTAssertEqual(c.dispatcher.engineTranslateCount, 2)
        XCTAssertEqual(c.stage.currentSource, latest)
        XCTAssertEqual(c.stage.liveCaption.target, LocalLLMTranslator.simulatedOutput)
        XCTAssertTrue(c.stage.targetIsProvisional)
        XCTAssertTrue(c.recorder.cues.isEmpty)
    }

    func testNewSentencePreviewCanArriveWhilePreviousFinalIsBlocked() async {
        let f = makeGateFixture()
        defer { TestSupport.cleanDefaults(f.suite) }
        let engine = Stage2DelayedEngine(gateFirst: true)
        let dispatcher = TranslationDispatcher(engine: engine)
        dispatcher.settings = f.settings
        dispatcher.stage = f.stage
        dispatcher.queue = f.queue
        dispatcher.recorder = f.recorder
        let first = "it is time for dinner"
        let next = "please pass the salt"
        f.stage.currentSource = first
        f.queue.currentSentenceID = 1
        f.queue.currentSourceRevision = 1
        dispatcher.requestTranslation(first, arrival: 1, audioEnd: 1, final: false, sentenceID: 1, revision: 1)
        let started = await poll { engine.calls.count == 1 }
        XCTAssertTrue(started)
        dispatcher.finishTranslate(first, sentenceID: 1, revision: 1)
        f.stage.currentSource = next
        f.queue.currentSentenceID = 2
        dispatcher.requestTranslation(next, arrival: 2, audioEnd: 2, final: false, sentenceID: 2, revision: 1)
        let early = await poll(timeout: 1) { !f.stage.currentTarget.isEmpty }
        let preview = f.stage.currentTarget
        engine.releaseFirst()
        XCTAssertTrue(early)
        XCTAssertTrue(f.stage.targetIsProvisional)
        let finished = await poll { dispatcher.finishInflight.isEmpty && !dispatcher.busy }
        XCTAssertTrue(finished)
        XCTAssertEqual(f.stage.currentSource, next)
        XCTAssertEqual(f.stage.currentTarget, preview)
        XCTAssertEqual(engine.calls, [first, next])
    }

    func testLongSentenceCoalescesToOneInFlightPlusOneQueuedWithoutCancelling() async {
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.sourceLocale = "en"; settings.targetLocale = "zh-Hans"
        let engine = Stage2DelayedEngine(delayNs: 260_000_000, gateFirst: true)
        let dispatcher = TranslationDispatcher(engine: engine)
        let stage = SubtitleStage(settings: settings, styleStore: TestSupport.makeStyleStore(), overlay: FakeOverlay())
        let queue = SentenceQueue(engine: TranslationEngine())
        let recorder = CueRecorder()
        dispatcher.settings = settings; dispatcher.stage = stage; dispatcher.queue = queue; dispatcher.recorder = recorder
        dispatcher.syncRouteIfNeeded()
        stage.currentSource = "The quick brown fox"
        queue.currentSentenceID = 77
        queue.currentSourceRevision = 0

        // 模拟 10s 长句期间有 10 个 partial revision 快速变化（但引擎还没完成第一稿）
        for i in 1...10 {
            let text = String(repeating: "The quick brown fox jumps over the lazy dog ", count: 1) + "part\(i)"
            queue.currentSourceRevision = i
            stage.currentSource = text
            dispatcher.requestTranslation(text, arrival: Double(i) * 0.2, audioEnd: Double(i),
                                          final: false, sentenceID: 77, revision: i)
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        // 10 个 partial 全部到齐（第一稿仍在途）后再放行：排队槽只能保留最新 part10。
        engine.releaseFirst()
        // 等第一稿 + 排队的最后一稿各自完成
        let done = await poll(timeout: 2.0) { !dispatcher.busy && dispatcher.engineTranslateCount >= 2 }
        XCTAssertTrue(done, "排队最新稿应在第一稿完成后启动")
        // 等第二个在途也完成
        _ = await poll(timeout: 2.0) { !dispatcher.busy }
        XCTAssertEqual(dispatcher.engineTranslateCount, 2, "10 个 partial 只应翻译首稿和最新排队稿")
        XCTAssertEqual(dispatcher.supersededCancellationCount, 0, "不应在途取消旧 preview（合并替换排队不计取消）")
        XCTAssertLessThanOrEqual(dispatcher.progressiveUpdateCount(sentenceID: 77), 2)
        XCTAssertEqual(engine.calls.count, 2)
        XCTAssertTrue(engine.calls.last?.hasSuffix("part10") == true)

    }

    func testProgressivePreviewRemainsActiveBeyondThreeUpdates() async {
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.sourceLocale = "en"; settings.targetLocale = "zh-Hans"
        let engine = Stage2DelayedEngine(delayNs: 30_000_000)
        let dispatcher = TranslationDispatcher(engine: engine)
        let stage = SubtitleStage(settings: settings, styleStore: TestSupport.makeStyleStore(), overlay: FakeOverlay())
        let queue = SentenceQueue(engine: TranslationEngine())
        let recorder = CueRecorder()
        dispatcher.settings = settings; dispatcher.stage = stage; dispatcher.queue = queue; dispatcher.recorder = recorder
        dispatcher.syncRouteIfNeeded()
        queue.currentSentenceID = 88
        queue.currentSourceRevision = 0
        let base = "The university chemistry course starts "
        var targets: [String] = []
        for i in 1...5 {
            let text = base + String(repeating: "very ", count: i) + "early today."
            queue.currentSourceRevision = i
            // 模拟 coordinator 的源文变化路径：已有译文时不清空
            stage.currentSource = text
            dispatcher.requestTranslation(text, arrival: Double(i), audioEnd: Double(i),
                                          final: false, sentenceID: 88, revision: i)
            let finished = await poll(timeout: 1.5) { !dispatcher.busy }
            XCTAssertTrue(finished)
            targets.append(stage.currentTarget)
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(dispatcher.engineTranslateCount, 5)
        XCTAssertEqual(dispatcher.progressiveUpdateCount(sentenceID: 88), 5)
        XCTAssertEqual(stage.currentTarget, "译文第5版。")
        XCTAssertEqual(Set(targets).count, 5)
        XCTAssertFalse(targets.contains(""), "已有/加载中的译文不得被清成空白")
        // 缓存里仍有最新稿，供队列/重放使用
        let latest = base + String(repeating: "very ", count: 5) + "early today."
        XCTAssertNotNil(dispatcher.cachedTranslation(for: latest))
    }

    func testFinalCancelsOnlyInflightPreviewAndCancellationAtMostTwo() async {
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.sourceLocale = "en"; settings.targetLocale = "zh-Hans"
        let engine = Stage2DelayedEngine(delayNs: 260_000_000)
        let dispatcher = TranslationDispatcher(engine: engine)
        let stage = SubtitleStage(settings: settings, styleStore: TestSupport.makeStyleStore(), overlay: FakeOverlay())
        let queue = SentenceQueue(engine: TranslationEngine())
        dispatcher.settings = settings; dispatcher.stage = stage; dispatcher.queue = queue; dispatcher.recorder = CueRecorder()
        dispatcher.syncRouteIfNeeded()
        queue.currentSentenceID = 99
        queue.currentSourceRevision = 1
        let text = "The speaker is still finishing this long sentence."
        stage.currentSource = text
        dispatcher.requestTranslation(text, arrival: 1, audioEnd: 1, final: false, sentenceID: 99, revision: 1)
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(dispatcher.busy, "preview 应在途")
        // 定稿到达：最多取消这一个在途 preview（≤1）
        queue.currentSourceRevision = 2
        dispatcher.requestTranslation(text + " Final.", arrival: 2, audioEnd: 2,
                                      final: true, sentenceID: 99, revision: 2)
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertLessThanOrEqual(dispatcher.supersededCancellationCount, 2)
        XCTAssertEqual(dispatcher.supersededCancellationCount, 1, "只取消仍在途的那个 preview")
        // 再做一次 preview 不会重复取消已完成的旧 revision
        _ = await poll(timeout: 1.5) { !dispatcher.busy }
        queue.currentSourceRevision = 3
        let text3 = "The speaker is still finishing this long sentence. Final. More."
        stage.currentSource = text3
        dispatcher.requestTranslation(text3, arrival: 3, audioEnd: 3, final: false, sentenceID: 99, revision: 3)
        _ = await poll(timeout: 1.5) { !dispatcher.busy }
        XCTAssertLessThanOrEqual(dispatcher.supersededCancellationCount, 2)
    }

    // MARK: - P2-6：8s 无声音可见提示 / 恢复清除 / 授权等待态 / 输入电平

    func testInputSilenceWarningAfterEightSecondsAndClearsOnRecovery() {
        let (coordinator, _, suite) = makeCoordinator()
        defer {
            coordinator.queue.queueTick?.cancel()
            coordinator.session.isRunning = false
            coordinator.session.watchdogActivityProvider = nil
            TestSupport.cleanDefaults(suite)
        }
        let session = coordinator.session
        var now = 100.0
        var buffers = 0
        session.watchdogClock = { now }
        session.watchdogActivityProvider = { buffers += 1; return (buffers, -1) }
        session.watchdogLevelProvider = { 0.75 }
        session.isRunning = true
        session.isPaused = false
        session.resetASRWatchdog()
        session.tickASRWatchdog() // 进入跟踪，以 now=100 起算
        XCTAssertEqual(session.inputLevel, 0.75, accuracy: 0.001)
        XCTAssertNil(session.inputSilentWarning)

        for step in 1...31 { // 7.75s 不提示
            now = 100.0 + Double(step) * 0.25
            session.tickASRWatchdog()
        }
        XCTAssertNil(session.inputSilentWarning, "7.75s 不应提前提示")
        now = 108.0 // 满 8s
        session.tickASRWatchdog()
        XCTAssertNotNil(session.inputSilentWarning)
        XCTAssertTrue(session.inputSilentWarning?.contains("未检测到声音") == true)

        // 声音恢复：下一 tick 立即清除（<2s 要求）
        now = 108.25
        session.watchdogActivityProvider = { buffers += 1; return (buffers, now) }
        session.tickASRWatchdog()
        XCTAssertNil(session.inputSilentWarning, "恢复输入后应在 1 个 tick 内清除")

        // 再静默 8s → 提示；收到 ASR 输出立即清除（覆盖有声音但 ASR 尚未 partial 的路径）
        now = 120.0
        session.watchdogActivityProvider = { buffers += 1; return (buffers, -1) }
        session.resetASRWatchdog()
        session.tickASRWatchdog()
        now = 128.0
        session.tickASRWatchdog()
        XCTAssertNotNil(session.inputSilentWarning)
        session.noteASROutput()
        XCTAssertNil(session.inputSilentWarning)
    }

    func testAwaitingAuthorizationCopyAndStartState() async {
        // 纯文案：等待授权时显示明确等待态，不显示“点按开始”
        let copy = StageEmptyCopy.make(displayState: .stopped, asrIssue: nil, asrDNSBroken: false,
                                       permissionHint: false, errorText: nil, captureNoneOn: false,
                                       stoppedHint: "hint", listeningHint: "listen",
                                       awaitingAuthorization: true)
        XCTAssertEqual(copy.title, "等待系统授权…")
        XCTAssertTrue(copy.description.contains("系统弹窗"))
        let normal = StageEmptyCopy.make(displayState: .stopped, asrIssue: nil, asrDNSBroken: false,
                                         permissionHint: false, errorText: nil, captureNoneOn: false,
                                         stoppedHint: "hint", listeningHint: "listen")
        XCTAssertEqual(normal.title, "开始播放后点按「开始」")

        // SessionController：mic 未决定 → 请求中状态必须可见，失败后退出等待态
        let (coordinator, settings, suite) = makeCoordinator()
        defer { TestSupport.cleanDefaults(suite) }
        let session = coordinator.session
        settings.captureSystemOn = false
        settings.captureMicOn = true
        session.micAuthorizationStatusProvider = { .notDetermined }
        session.micAccessRequester = {
            try? await Task.sleep(nanoseconds: 120_000_000)
            return false
        }
        session.start()
        let sawWaiting = await poll(timeout: 1.0) { session.awaitingAuthorization }
        XCTAssertTrue(sawWaiting, "首次点开始等待授权时必须置 awaitingAuthorization")
        XCTAssertEqual(session.status, "等待系统授权…")
        let finished = await poll(timeout: 1.5) { !session.preparing && !session.awaitingAuthorization }
        XCTAssertTrue(finished)
        XCTAssertTrue(session.permissionHint)
        XCTAssertEqual(session.status, "采集失败")
    }

    func testCaptureStatsInputLevelNormalization() {
        let stats = CaptureStats()
        stats.noteLevel(-60, at: 10)
        XCTAssertEqual(stats.snapshot().inputLevel, 0.0, accuracy: 0.001)
        stats.noteLevel(-30, at: 10)
        XCTAssertEqual(stats.snapshot().inputLevel, 0.5, accuracy: 0.001)
        stats.noteLevel(0, at: 10)
        XCTAssertEqual(stats.snapshot().inputLevel, 1.0, accuracy: 0.001)
        stats.noteLevel(-90, at: 10)
        XCTAssertEqual(stats.snapshot().inputLevel, 0.0, accuracy: 0.001)
        stats.reset()
        XCTAssertEqual(stats.snapshot().inputLevel, 0.0, accuracy: 0.001)
    }

    func testUtteranceMetaCarriesDecodeMsForLatencyDiagnostics() {
        let meta = UtteranceMeta(decodeMs: 321.5)
        XCTAssertEqual(meta.decodeMs, 321.5, accuracy: 0.001)
        XCTAssertEqual(UtteranceMeta().decodeMs, 0, accuracy: 0.001)
    }

    // 复用 SessionWatchdogTests 的最小 coordinator 构造
    private func makeCoordinator() -> (coordinator: PipelineCoordinator, settings: SettingsStore, suite: String) {
        let (defaults, suite) = TestSupport.makeDefaults()
        let settings = SettingsStore(defaults: defaults)
        let coordinator = PipelineCoordinator(settings: settings, engine: TranslationEngine(),
                                              styleStore: TestSupport.makeStyleStore(),
                                              overlay: FakeOverlay(), speechOutput: SpeechOutput())
        coordinator.queue.queueTick?.cancel()
        coordinator.queue.queueTick = nil
        return (coordinator, settings, suite)
    }
}
