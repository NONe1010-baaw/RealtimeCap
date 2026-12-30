import XCTest
import Foundation
@testable import RTModel
@testable import RTTranslation
@testable import RTVerify
@testable import RTPipeline
@testable import RTStyle
import RTCore
import RTASR

@MainActor
private final class RecordingEngine: TranslationPerforming {
    struct Call { let text: String; let request: TranslationRequest? }
    var calls: [Call] = []
    var responses: [(String) -> String] = []
    var failuresRemaining = 0
    var delayNs: UInt64 = 0
    var identity = "test-model|zh-Hans"

    var translationIdentity: String { identity }

    func translate(_ text: String) async throws -> (String, Double) {
        calls.append(Call(text: text, request: nil))
        if delayNs > 0 { try? await Task.sleep(nanoseconds: delayNs) }
        if failuresRemaining > 0 {
            failuresRemaining -= 1
            throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "engine_down"])
        }
        let f = responses.isEmpty ? { (s: String) in "这是译文。" } : responses.removeFirst()
        return (f(text), 0.05)
    }

    func translate(_ request: TranslationRequest) async throws -> (String, Double) {
        calls.append(Call(text: request.text, request: request))
        if delayNs > 0 { try? await Task.sleep(nanoseconds: delayNs) }
        if failuresRemaining > 0 {
            failuresRemaining -= 1
            throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "engine_down"])
        }
        let f = responses.isEmpty ? { (s: String) in "这是译文。" } : responses.removeFirst()
        return (f(request.text), 0.05)
    }

    func translateOffline(_ text: String) async throws -> (String, Double) { ("离线:\(text)", 0.01) }
    func noteBackend(_ s: String) {}
}

@MainActor
private final class OrderLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
}

@MainActor
final class RootCauseFullChainTests: XCTestCase {

    private func makeCoordinator() -> (PipelineCoordinator, SettingsStore, String) {
        TestSupport.bootstrapLog()
        let (defaults, suite) = TestSupport.makeDefaults()
        let settings = SettingsStore(defaults: defaults)
        settings.runMode = .transformer
        let c = PipelineCoordinator(settings: settings, engine: TranslationEngine(),
                                    styleStore: TestSupport.makeStyleStore(),
                                    overlay: FakeOverlay(), speechOutput: SpeechOutput())
        c.gate.processVerification.enabled = false
        return (c, settings, suite)
    }

    // MARK: RC-1/RC-2

    func testProvisionalScreenNeverRequestsFinalTranslation() async {
        let engine = RecordingEngine()
        let d = TranslationDispatcher(engine: engine)
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        d.settings = settings
        let stage = SubtitleStage(settings: settings, styleStore: TestSupport.makeStyleStore(), overlay: FakeOverlay())
        let queue = SentenceQueue(engine: TranslationEngine())
        let recorder = CueRecorder()
        d.stage = stage; d.queue = queue; d.recorder = recorder
        stage.currentSource = "Hello there."
        stage.currentTarget = "Hello there."
        stage.targetIsProvisional = true
        stage.currentSentenceState = .provisional
        stage.currentSourceFinal = false
        queue.currentSentenceID = 7
        queue.currentSourceRevision = 1

        d.maybeCompleteOnScreen()
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(engine.calls.isEmpty, "provisional 屏上占位不得触发 final 翻译")
        XCTAssertTrue(d.jobs.isEmpty)
        XCTAssertNil(queue.pending.first)
        XCTAssertTrue(recorder.cues.isEmpty)
    }

    func testQueueTimeoutPlaceholderIsDraftWithoutMarkUntilFinalTranslation() async {
        let (c, _, suite) = makeCoordinator()
        defer { c.queue.queueTick?.cancel(); TestSupport.cleanDefaults(suite) }
        let tmpURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("rtcap-subtitle-log-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: tmpURL) }
        let tmpLog = SubtitleLog.testing(url: tmpURL)
        tmpLog.beginSession()
        c.recorder.subLog = tmpLog
        c.queue.enqueueSettled("Timeout sentence.", translate: false, verify: false)
        c.queue.pending[0].settledAt = RuntimeClock.now() - SentenceQueue.queueTranslateTimeout - 1
        c.queue.advanceQueue()

        XCTAssertEqual(c.recorder.cues.count, 1)
        XCTAssertEqual(c.recorder.cues[0].target, "", "R2-2/R2-3：草稿历史也不得把原文写入译文列")
        XCTAssertFalse(c.recorder.cues[0].targetState.isDisplayable)
        XCTAssertFalse(c.recorder.cues[0].isFinal, "超时原文占位只能是草稿，不是终稿")
        XCTAssertNil(c.recorder.cues[0].historyMark, "草稿行不得注册 HistoryMark")
        XCTAssertTrue(c.historyMarks.entries.isEmpty, "未翻译原文不得进入已播清单")
        XCTAssertFalse(c.queue.isRecentCommitted("Timeout sentence.", utteranceKey: nil))

        // 终稿译文到达：同一行原子升级、注册 mark、写盘带 mark、登记已提交
        c.queue.completePending(id: 1, target: "超时句。", revision: 1, state: .translated)
        XCTAssertEqual(c.recorder.cues.count, 1)
        XCTAssertEqual(c.recorder.cues[0].target, "超时句。")
        XCTAssertTrue(c.recorder.cues[0].isFinal)
        XCTAssertNotNil(c.recorder.cues[0].historyMark)
        XCTAssertEqual(c.historyMarks.entries.count, 1)
        XCTAssertEqual(c.historyMarks.entries.first?.source, "Timeout sentence.")
        func loggedRow() -> SubtitleLog.Row? {
            c.recorder.subLog.snapshot().first(where: { $0.source == "Timeout sentence." })
        }
        for _ in 0..<40 where loggedRow()?.markID == nil {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNotNil(loggedRow()?.markID, "落盘行尾必须补写 #mark=")
    }

    func testFinalizeHistoryReplacesWithShorterCorrectTranslationNoLengthHeuristic() {
        let (c, _, suite) = makeCoordinator()
        defer { TestSupport.cleanDefaults(suite) }
        let key = UtteranceKey(sessionID: "s", origin: nil, streamEpoch: 1,
                               audioStartMs: 0, audioEndMs: 800, seq: 3)
        c.stage.currentSource = "We were on a break, remember?"
        c.stage.currentTarget = "我们"
        c.stage.targetIsProvisional = true
        c.stage.currentSentenceState = .stableFinal
        c.stage.currentSourceFinal = true
        c.stage.currentUtteranceKey = key
        c.queue.currentSentenceID = 5
        c.queue.currentSourceRevision = 1
        c.commitCurrent(final: false, leaveOnScreen: true, performScreenTransition: false)
        XCTAssertFalse(c.recorder.cues[0].isFinal)

        // 先升终稿为较长译文，再用更短但正确的译文替换：不得被长度比较挡住
        XCTAssertTrue(c.recorder.finalizeHistory(sentenceID: 5, target: "我们当时在休息期，还记得吗？", revision: 1))
        XCTAssertTrue(c.recorder.finalizeHistory(sentenceID: 5, target: "我们分手了，记得吗？", revision: 1))
        XCTAssertEqual(c.recorder.cues[0].target, "我们分手了，记得吗？")
    }

    // MARK: RC-3

    func testFinalDeadlineIsIndependentFromPreviewDeadline() async {
        let engine = RecordingEngine()
        let d = TranslationDispatcher(engine: engine)
        _ = await d.translatePreview(source: "Hello.", sentenceID: 1, revision: 1)
        let job = d.jobs.values.first(where: { $0.sentenceID == 1 && $0.revision == 1 })!
        let previewDeadline = job.previewDeadline ?? 0
        let beforeFinal = RuntimeClock.now()
        _ = await d.translateFinal(source: "Hello.", sentenceID: 1, revision: 1)
        XCTAssertGreaterThan(job.finalDeadline ?? 0, previewDeadline, "final 必须使用独立预算，不继承 preview 的 8s deadline")
        XCTAssertGreaterThanOrEqual(job.finalDeadline ?? 0, beforeFinal + 14.0)
    }

    func testFinalWithContextDoesNotReuseContextlessPreviewRaw() async {
        let engine = RecordingEngine()
        engine.responses = [{ _ in "第一句译文" }, { _ in "第二句无上下文预览" }, { _ in "第二句带上下文定稿" }]
        let d = TranslationDispatcher(engine: engine)
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.sourceLocale = "en-US"; settings.targetLocale = "zh-Hans"
        d.settings = settings
        let stage = SubtitleStage(settings: settings, styleStore: TestSupport.makeStyleStore(), overlay: FakeOverlay())
        let queue = SentenceQueue(engine: TranslationEngine())
        let recorder = CueRecorder()
        queue.settings = settings; queue.stage = stage; queue.recorder = recorder; queue.dispatcher = d
        d.stage = stage; d.queue = queue; d.recorder = recorder

        // 第一句走真实 finishTranslate，写入 recentFinalContext
        d.requestTranslation("First sentence.", arrival: 0, audioEnd: 0, final: true, sentenceID: 1, revision: 1)
        for _ in 0..<40 where engine.calls.count < 1 {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(d.reviewContext.isEmpty, "首句终稿应进入下一句上下文")

        let preview = await d.translatePreview(source: "Second sentence.", sentenceID: 2, revision: 1)
        XCTAssertTrue(preview.isDisplayable)
        XCTAssertEqual(engine.calls.last?.request?.context ?? "", "", "preview 不注入上下文")
        let final = await d.translateFinal(source: "Second sentence.", sentenceID: 2, revision: 1)
        XCTAssertTrue(d.reviewContext.contains("First sentence."))
        XCTAssertTrue(final.isDisplayable)
        XCTAssertEqual(final.text, "第二句带上下文定稿", "final 必须重新请求带上下文的 raw，而不是复用空上下文 preview")
        XCTAssertFalse(engine.calls.last?.request?.context.isEmpty ?? true)
        XCTAssertEqual(engine.calls.last?.request?.priority, .final)
    }

    func testRouteChangeInvalidatesJobsAndPreviewCache() async {
        let engine = RecordingEngine()
        let d = TranslationDispatcher(engine: engine)
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.sourceLocale = "en-US"; settings.targetLocale = "zh-Hans"
        d.settings = settings
        engine.responses = [{ _ in "早上好。" }, { _ in "おはようございます。" }]
        let stage = SubtitleStage(settings: settings, styleStore: TestSupport.makeStyleStore(), overlay: FakeOverlay())
        d.stage = stage
        let queue = SentenceQueue(engine: TranslationEngine())
        let recorder = CueRecorder()
        queue.settings = settings; queue.stage = stage; queue.recorder = recorder; queue.dispatcher = d
        d.queue = queue; d.recorder = recorder
        d.requestTranslation("Good morning.", arrival: 0, audioEnd: 0, final: false, sentenceID: 1, revision: 1)
        for _ in 0..<100 where d.cachedTranslation(for: "Good morning.") == nil {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNotNil(d.cachedTranslation(for: "Good morning."), "preview 应写入带路由 scope 的缓存")
        XCTAssertFalse(d.jobs.isEmpty)
        settings.targetLocale = "ja"
        d.syncRouteIfNeeded()
        XCTAssertTrue(d.jobs.isEmpty, "切目标语言必须清空旧作业")
        XCTAssertNil(d.cachedTranslation(for: "Good morning."), "旧语言 preview 缓存不得复用")
        let pp = await d.translatePreview(source: "Good morning.", sentenceID: 1, revision: 1)
        XCTAssertTrue(pp.isDisplayable)
        XCTAssertEqual(engine.calls.last?.request?.targetLocale, "ja")
    }

    func testMultiLineCleanDoesNotTruncateFirstLine() {
        XCTAssertEqual(LocalLLMTranslator.clean("第一行译文\n第二行译文"), "第一行译文 第二行译文")
        XCTAssertEqual(LocalLLMTranslator.clean("  \"只有一行\"  "), "只有一行")
    }

    func testLLMGatePrioritizesFinalOverPreview() async throws {
        let gate = LLMGate(maxInFlight: 1)
        let log = OrderLog()
        try await gate.acquire(priority: .preview)
        let previewTask = Task {
            try await gate.acquire(priority: .preview)
            log.append("preview")
            await gate.release()
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        let finalTask = Task {
            try await gate.acquire(priority: .final)
            log.append("final")
            await gate.release()
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        await gate.release()
        _ = try await finalTask.value
        _ = try await previewTask.value
        XCTAssertEqual(log.all.first, "final", "final 优先级必须高于 preview")
    }

    // MARK: RC-4

    func testDialogueMismatchRiskAndStructuredReviewParsing() {
        let reasons = ProcessReviewer.riskReasons(source: "Do I?", translation: "是的。", ruleFlagged: false, index: 1)
        XCTAssertTrue(reasons.contains(.dialogueMismatch), "短问句答非所问必须进入复核风险")
        XCTAssertTrue(ProcessReviewer.shouldReview(source: "Hello there.", translation: "你好。", ruleFlagged: false, index: 1),
                      "短问候语也属于短句风险")
        XCTAssertFalse(ProcessReviewer.shouldReview(
            source: "The weather is pleasant today and we will walk along the river after lunch.",
            translation: "今天天气不错，我们午饭后会沿河散步。", ruleFlagged: false, index: 1))
        XCTAssertEqual(ProcessReviewer.parseReply("OK"), .passed)
        XCTAssertEqual(ProcessReviewer.parseReply("PASS"), .passed)
        XCTAssertEqual(ProcessReviewer.parseReply("UNSURE"), .unusable("复核不确定"))
        XCTAssertEqual(ProcessReviewer.parseReply("FIX: 会议 3:30 开始。"), .correction("会议 3:30 开始。"))
    }

    func testReviewPassesContextAndDoesNotExpireColdStartWithTTL() async {
        let r = ProcessReviewer()
        var passed = 0
        var capturedContext = ""
        var now: Double = 100
        r.canRun = { true }
        r.isTranslatorBusy = { false }
        r.isASRBusy = { false }
        r.modelIsSmall = { false }
        r.now = { now }
        r.invoke = { _, _, ctx in
            capturedContext = ctx
            now += 10 // 超过 8s 队列 TTL，但仍在 35s 冷启动预算内
            return ("OK", 10)
        }
        r.onPass = { _, _ in passed += 1 }
        r.consider(.init(source: "The meeting starts at 3:30.", translation: "会议下午开始。",
                         sentenceID: 1, revision: 1, ruleFlagged: true, index: 1,
                         createdAt: 100, deadline: 108, context: "原文：Context line.\n译文：上下文。"))
        try? await Task.sleep(nanoseconds: 80_000_000)
        r.resetStateForProbe()
        // 用独立 reviewer 验证 context 参数与执行预算（上面已 sleep 等待任务完成）
        let r2 = ProcessReviewer()
        var passed2 = 0
        var ctx2 = ""
        var now2: Double = 100
        r2.canRun = { true }
        r2.isTranslatorBusy = { false }
        r2.isASRBusy = { false }
        r2.modelIsSmall = { false }
        r2.now = { now2 }
        r2.invoke = { _, _, ctx in ctx2 = ctx; now2 += 10; return ("OK", 10) }
        r2.onPass = { _, _ in passed2 += 1 }
        r2.consider(.init(source: "The meeting starts at 3:30.", translation: "会议下午开始。",
                          sentenceID: 2, revision: 1, ruleFlagged: true, index: 1,
                          createdAt: 100, deadline: 108, context: "原文：Context line.\n译文：上下文。"))
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(passed2, 1, "4B 冷启动执行超时不得被 8s TTL 掐断")
        XCTAssertTrue(ctx2.contains("Context line."), "复核请求必须带翻译上下文")
        XCTAssertEqual(r2.expiredCount, 0)
        _ = (passed, capturedContext)
    }

    func testReviewerWaitsLongerThanHalfSecondForTranslatorSlot() async {
        let r = ProcessReviewer()
        var passed = 0
        r.canRun = { true }
        r.isASRBusy = { false }
        let t0 = Date()
        r.isTranslatorBusy = { Date().timeIntervalSince(t0) < 0.65 }
        r.invoke = { _, _, _ in ("OK", 5) }
        r.onPass = { _, _ in passed += 1 }
        r.consider(.init(source: "The meeting starts at 3:30.", translation: "会议下午开始。",
                         sentenceID: 1, revision: 1, ruleFlagged: true, index: 1))
        try? await Task.sleep(nanoseconds: 900_000_000)
        XCTAssertEqual(passed, 1, "短时忙不应 0.5s 就丢弃复核")
        XCTAssertFalse(r.isBusy)
    }

    // MARK: RC-5

    func testLocalASRBridgeArgumentsIncludeContextAndMixedLanguagePolicy() {
        let kind = LocalASRBackend.Kind.transformer(.qwen3_0_6b)
        let args = LocalASRBackend.bridgeArguments(kind: kind, modelDir: "/tmp/model",
                                                   bridgePath: "/tmp/bridge.py", locale: "en-US",
                                                   vadPath: nil, context: "Alice, RealtimeCap, 广州",
                                                   debugLevels: false, autoLanguage: false)
        XCTAssertTrue(args.contains("--context"))
        XCTAssertEqual(args[args.firstIndex(of: "--context")! + 1], "Alice, RealtimeCap, 广州")
        XCTAssertTrue(args.contains("--lang"))
        let auto = LocalASRBackend.bridgeArguments(kind: kind, modelDir: "/tmp/model",
                                                   bridgePath: "/tmp/bridge.py", locale: "zh-CN",
                                                   vadPath: nil, context: "", debugLevels: false,
                                                   autoLanguage: true)
        XCTAssertFalse(auto.contains("--lang"), "混合/auto 模式不得强制单语 --lang")
    }
}
