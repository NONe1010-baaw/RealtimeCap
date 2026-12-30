import XCTest
import Foundation
@testable import RTModel
@testable import RTTranslation
@testable import RTVerify
import RTCore
import RTASR
@testable import RTPipeline
@testable import RTStyle

@MainActor
final class RootCausePerformanceAccuracyTests: XCTestCase {

    /// 测试用可控延迟翻译实现：只实现旧接口，顺带验证 TranslationPerforming 默认转发。
    private final class DelayedEngine: TranslationPerforming {
        var calls: [(text: String, request: TranslationRequest?)] = []
        let delayNs: UInt64
        init(delayNs: UInt64 = 120_000_000) { self.delayNs = delayNs }
        func translate(_ text: String) async throws -> (String, Double) {
            calls.append((text, nil))
            try? await Task.sleep(nanoseconds: delayNs)
            try Task.checkCancellation()
            return ("译:" + text, 0.1)
        }
        func translate(_ request: TranslationRequest) async throws -> (String, Double) {
            calls.append((request.text, request))
            try? await Task.sleep(nanoseconds: delayNs)
            try Task.checkCancellation()
            return ("译:" + request.text, 0.1)
        }
        func translateOffline(_ text: String) async throws -> (String, Double) { ("译:" + text, 0.1) }
        func noteBackend(_ s: String) {}
    }

    // MARK: - 根因 2：草稿历史行不当终稿，终稿到达必须升级同一行并登记已提交

    func testDraftHistoryRowIsNotTreatedAsFinalAndFinalizeUpgradesIt() {
        TestSupport.bootstrapLog()
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        let c = PipelineCoordinator(settings: settings, engine: TranslationEngine(),
                                    styleStore: TestSupport.makeStyleStore(),
                                    overlay: FakeOverlay(), speechOutput: SpeechOutput())
        defer { c.queue.queueTick?.cancel() }
        c.gate.processVerification.enabled = false

        // 构造“终稿还没到、屏上只有渐进草稿”的生产路径：source stable_final，target provisional 草稿
        c.stage.currentSource = "Long sentence still waiting final translation."
        c.stage.currentTarget = "长句草稿"
        c.stage.targetIsProvisional = true
        c.stage.currentSentenceState = .stableFinal
        c.queue.currentSentenceID = 7
        c.queue.currentSourceRevision = 3
        let key = UtteranceKey(sessionID: "s", origin: nil, streamEpoch: 0,
                               audioStartMs: 0, audioEndMs: 3000, seq: 7)
        c.stage.currentUtteranceKey = key

        // 生产换句：commitCurrent(final: false) 不得把它当终稿写入 recentCommits
        c.commitCurrent(final: false, performScreenTransition: false)
        XCTAssertEqual(c.recorder.cues.count, 1)
        XCTAssertFalse(c.recorder.cues[0].isFinal, "草稿历史行必须标记 isFinal=false")
        XCTAssertFalse(c.queue.isRecentCommitted("Long sentence still waiting final translation.", utteranceKey: key),
                       "草稿不能登记为已提交终稿，否则真终稿会被同实例去重跳过")

        // 真终稿到达：原位升级历史行 + 登记已提交
        let upgraded = c.recorder.finalizeHistory(sentenceID: 7, target: "长句的最终译文", revision: 3)
        XCTAssertTrue(upgraded)
        XCTAssertEqual(c.recorder.cues.count, 1)
        XCTAssertEqual(c.recorder.cues[0].target, "长句的最终译文")
        XCTAssertTrue(c.recorder.cues[0].isFinal)
        XCTAssertTrue(c.queue.isRecentCommitted("Long sentence still waiting final translation.", utteranceKey: key),
                      "终稿升级后应登记已提交，排队 pending 不再重复上屏")
    }


    func testNeutralNumericSentenceIsShownAsTranslatedNotPlaceholder() {
        let engine = TranslationEngine()
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        let stage = SubtitleStage(settings: settings, styleStore: TestSupport.makeStyleStore(), overlay: FakeOverlay())
        let recorder = CueRecorder()
        let queue = SentenceQueue(engine: engine)
        let gate = ProcessGateAdapter(engine: engine)
        queue.settings = settings; queue.stage = stage; queue.recorder = recorder; queue.gate = gate
        gate.settings = settings; gate.stage = stage; gate.queue = queue; gate.recorder = recorder
        queue.enqueueSettled("92.", translate: false, verify: false)
        queue.completePending(id: 1, target: "92.", revision: 1, state: .translated)
        XCTAssertTrue(queue.pending.isEmpty)
        XCTAssertEqual(stage.currentTarget, "92.")
        XCTAssertFalse(stage.targetIsProvisional)
    }

    // MARK: - 根因 2/4：语言无关文本（92. / 3:30）合法，语言契约拒绝纯数字冒充中文/韩文冒充英文

    func testNeutralTextAndLanguageContract() {
        XCTAssertTrue(TranslationText.isLanguageNeutral("92."))
        XCTAssertTrue(TranslationText.isLanguageNeutral("3:30"))
        XCTAssertFalse(TranslationText.isLanguageNeutral("Hello"))
        XCTAssertTrue(TranslationText.isUsableTranslation(source: "92.", target: "92.", targetLocale: "zh-Hans"))
        XCTAssertFalse(TranslationText.isUsableTranslation(source: "Hello.", target: "Hello.", targetLocale: "zh-Hans"))

        XCTAssertTrue(ProcessVerifier.verifyFinalTranslation(source: "92.", translation: "92.", targetLocale: "zh-Hans").isOK)
        XCTAssertTrue(ProcessVerifier.verifyFinalTranslation(source: "3:30", translation: "3:30", targetLocale: "zh-Hans").isOK)
        if case .reject = ProcessVerifier.verifyFinalTranslation(source: "Hello", translation: "42", targetLocale: "zh-Hans").action {} else {
            XCTFail("非数字原文翻译成纯数字冒充中文必须拒绝")
        }
        if case .reject = ProcessVerifier.verifyFinalTranslation(source: "Hello", translation: "안녕", targetLocale: "en-US").action {} else {
            XCTFail("英文目标返回韩文必须拒绝")
        }
        if case .reject = ProcessVerifier.verifyFinalTranslation(source: "你好", translation: "你好", targetLocale: "en").action {} else {
            XCTFail("英文目标照抄中文原文必须拒绝")
        }
        XCTAssertTrue(ProcessVerifier.verifyFinalTranslation(source: "Hello", translation: "你好", targetLocale: "zh-Hans").isOK)
    }

    // MARK: - 根因 1：新 revision 必须取消被取代的同句旧作业，终稿不被旧预览压住

    func testNewRevisionCancelsSupersededJob() async throws {
        let engine = DelayedEngine(delayNs: 180_000_000)
        let d = TranslationDispatcher(engine: engine)
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.sourceLocale = "en-US"; settings.targetLocale = "zh-Hans"
        d.settings = settings

        let previewTask = Task { await d.translatePreview(source: "Hello there old", sentenceID: 1, revision: 1) }
        try await Task.sleep(nanoseconds: 30_000_000)
        let newerTask = Task { await d.translatePreview(source: "Hello there new", sentenceID: 1, revision: 2) }
        try await Task.sleep(nanoseconds: 30_000_000)
        let oldJob = d.jobs.values.first(where: { $0.sentenceID == 1 && $0.revision == 1 })
        XCTAssertEqual(oldJob?.cancelled, true, "rev2 到来后 rev1 旧预览必须被取消")
        _ = await newerTask.value
        _ = await previewTask.value
        XCTAssertEqual(d.jobs.values.first(where: { $0.sentenceID == 1 && $0.revision == 1 })?.cancelled, true)
    }

    // MARK: - 根因 3：复核 no-op 修正等价通过，不再记成“修正未采纳”；旧 revision 不改新历史

    func testReviewNoOpCountsAsPass() async {
        let r = ProcessReviewer()
        let passed = ReviewProbeCounter()
        let adopted = ReviewProbeCounter()
        let rejected = ReviewProbeCounter()
        r.canRun = { true }
        r.isTranslatorBusy = { false }
        r.isASRBusy = { false }
        r.now = { 15 }
        r.invoke = { _, _, _ in ("你说得对。", 120) }
        r.onPass = { _, _ in passed.inc() }
        r.onAdopt = { _, _, _ in adopted.inc() }
        r.onReject = { _, _ in rejected.inc() }
        r.consider(.init(source: "You know what?", translation: "你说得对。",
                         sentenceID: 1, revision: 1, ruleFlagged: true, index: 1,
                         targetLocale: "zh-Hans", createdAt: 10, deadline: 20))
        try? await Task.sleep(nanoseconds: 220_000_000)
        XCTAssertEqual(passed.n, 1)
        XCTAssertEqual(adopted.n, 0)
        XCTAssertEqual(rejected.n, 0)
        XCTAssertFalse(r.isBusy)
    }

    func testStaleReviewCannotOverwriteNewerHistoryCue() {
        let engine = TranslationEngine()
        let gate = ProcessGateAdapter(engine: engine)
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        let stage = SubtitleStage(settings: settings, styleStore: TestSupport.makeStyleStore(), overlay: FakeOverlay())
        let recorder = CueRecorder()
        let queue = SentenceQueue(engine: engine)
        gate.settings = settings; gate.stage = stage; gate.queue = queue; gate.recorder = recorder
        queue.currentSentenceID = 7
        queue.currentSourceRevision = 2
        stage.currentSource = "Newer text."
        recorder.cues.append(Cue(source: "Newer text.", target: "新译文。", isFinal: true,
                                 sentenceID: 7, revision: 2))
        let rev = gate.adoptReviewedTranslation(source: "Newer text.", translation: "旧译文。",
                                                fixed: "旧修正。", sentenceID: 7, revision: 1)
        XCTAssertFalse(rev.history)
        XCTAssertEqual(recorder.cues[0].target, "新译文。")
        XCTAssertEqual(recorder.cues[0].revision, 2)
    }

    // MARK: - 根因 4：上下文只作参考、有界；请求契约默认值稳定

    func testContextPromptIsBoundedAndRequestContractDefaults() {
        let base = LocalLLMTranslator.systemPrompt
        let p = LocalLLMTranslator.systemPromptWithContext(base, context: String(repeating: "X", count: 2000))
        XCTAssertTrue(p.contains("不要翻译"))
        XCTAssertLessThan(p.count, base.count + 450)
        XCTAssertTrue(p.hasSuffix(String(repeating: "X", count: 360)))
        let req = TranslationRequest(text: "Hello", sourceLocale: "en-US",
                                     targetLocale: "zh-Hans", context: "ctx",
                                     priority: .final, maxTokens: 128, deadlineSeconds: 15)
        XCTAssertEqual(req.priority, .final)
        XCTAssertLessThan(TranslationPriority.review, TranslationPriority.final)
    }
}