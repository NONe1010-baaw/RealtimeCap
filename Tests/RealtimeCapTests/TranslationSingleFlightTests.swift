import XCTest
import RTModel
import RTVerify
import RTTranslation
import RTPipeline

@MainActor
private final class FakeTranslationEngine: TranslationPerforming {
    var calls = 0
    var offlineCalls = 0
    var quickDraft: String?
    var quickCalls = 0
    var shouldFail = false
    var delayNanoseconds: UInt64 = 0
    var response: (String) -> String

    init(response: @escaping (String) -> String = { _ in "这是译文。" }) {
        self.response = response
    }

    func translate(_ text: String) async throws -> (String, Double) {
        calls += 1
        if delayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: delayNanoseconds)
        }
        if shouldFail { throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "engine_down"]) }
        return (response(text), 0.12)
    }

    func translateOffline(_ text: String) async throws -> (String, Double) {
        offlineCalls += 1
        return ("这是端上译文。", 0.2)
    }

    func quickLocalPreview(_ text: String) async -> RawTranslation? {
        quickCalls += 1
        return quickDraft.map { RawTranslation(text: $0, elapsed: 0.02) }
    }

    func noteBackend(_ s: String) {}
}

/// P0-2 单飞：同一 sentenceID#sourceRevision 的 preview/final/补翻共享 job，
/// 只调用一次 engine.translate；最终结果缓存，旧 revision 不能覆盖新版本。
@MainActor
final class TranslationSingleFlightTests: XCTestCase {

    func testFastDraftNeverSuppliesFinalAndRespectsTranslationRoute() async {
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.sourceLocale = "en-US"
        settings.targetLocale = "zh-Hans"
        settings.translationMode = .local
        settings.runMode = .autoFallback
        let engine = FakeTranslationEngine { _ in "现在可以开始了。" }
        let dispatcher = TranslationDispatcher(engine: engine)
        dispatcher.settings = settings
        let source = "We can start now."
        engine.quickDraft = "可以开始了。"
        let preview = await dispatcher.translatePreview(source: source, sentenceID: 1, revision: 1)
        XCTAssertEqual(preview.text, engine.quickDraft)
        XCTAssertEqual(engine.calls, 0)
        let final = await dispatcher.translateFinal(source: source, sentenceID: 1, revision: 1)
        XCTAssertEqual(final.text, "现在可以开始了。")
        XCTAssertEqual(engine.calls, 1)

        engine.quickDraft = source
        let fallback = await dispatcher.translatePreview(source: source, sentenceID: 2, revision: 1)
        XCTAssertEqual(fallback.text, final.text)
        XCTAssertEqual(engine.calls, 2)
        XCTAssertEqual(engine.quickCalls, 2)

        engine.quickDraft = "不应采用的预览"
        let routes: [(RunMode, TranslationMode)] = [(.transformer, .local), (.fallbackOnly, .local), (.autoFallback, .online)]
        for (index, route) in routes.enumerated() {
            settings.runMode = route.0
            settings.translationMode = route.1
            let value = await dispatcher.translatePreview(source: source, sentenceID: index + 3, revision: 1)
            XCTAssertEqual(value.text, final.text)
        }
        XCTAssertEqual(engine.quickCalls, 2)
    }

    func testPreviewThenFinalSharesSingleEngineCall() async {
        let engine = FakeTranslationEngine()
        let dispatcher = TranslationDispatcher(engine: engine)
        let preview = await dispatcher.translatePreview(source: "Hello there, how are you?", sentenceID: 1, revision: 1)
        let final = await dispatcher.translateFinal(source: "Hello there, how are you?", sentenceID: 1, revision: 1)
        XCTAssertEqual(engine.calls, 1, "预览与定稿同键必须共享一次 engine.translate")
        XCTAssertEqual(dispatcher.engineTranslateCount, 1)
        XCTAssertTrue(preview.isDisplayable)
        XCTAssertTrue(final.isDisplayable)
        XCTAssertEqual(preview.text, final.text)
        XCTAssertEqual(dispatcher.jobs.count, 1)
        let key = TranslationJobKey.make(text: "Hello there, how are you?", sentenceID: 1, revision: 1)
        XCTAssertEqual(dispatcher.jobs[key]?.rawResult, .success(RawTranslation(text: final.text, elapsed: 0.12)))
    }

    func testFinalCannotReuseTailOnlyPreviewEvenWithTheSameContext() async {
        let source = "My brother is driving all the way from the city for dinner, and he wants everyone to be there."
        let engine = FakeTranslationEngine { _ in "他希望大家都到场。" }
        let dispatcher = TranslationDispatcher(engine: engine)
        let preview = await dispatcher.translatePreview(source: source, sentenceID: 19, revision: 1)
        XCTAssertFalse(TranslationRequest(text: source, priority: .preview).coversFullSource)
        XCTAssertTrue(TranslationRequest(text: source, priority: .final).coversFullSource)
        let complete = "我哥哥专程从城里开车来吃晚饭，他希望大家都到场。"
        engine.response = { _ in complete }
        let final = await dispatcher.translateFinal(source: source, sentenceID: 19, revision: 1)
        XCTAssertEqual(engine.calls, 2)
        XCTAssertNotEqual(final.text, preview.text)
        XCTAssertEqual(final.text, complete)
    }

    func testFinalThenPreviewReusesCachedOutcome() async {
        let engine = FakeTranslationEngine()
        let dispatcher = TranslationDispatcher(engine: engine)
        let final = await dispatcher.translateFinal(source: "Good morning everyone.", sentenceID: 2, revision: 4)
        let preview = await dispatcher.translatePreview(source: "Good morning everyone.", sentenceID: 2, revision: 4)
        let finalAgain = await dispatcher.translateFinal(source: "Good morning everyone.", sentenceID: 2, revision: 4)
        XCTAssertEqual(engine.calls, 1)
        XCTAssertEqual(final.text, preview.text)
        XCTAssertEqual(finalAgain.text, final.text)
    }

    func testConcurrentPreviewAndFinalShareSingleInFlightRequest() async {
        let engine = FakeTranslationEngine()
        engine.delayNanoseconds = 30_000_000
        let dispatcher = TranslationDispatcher(engine: engine)
        async let p = dispatcher.translatePreview(source: "We were on a break!", sentenceID: 7, revision: 2)
        async let f = dispatcher.translateFinal(source: "We were on a break!", sentenceID: 7, revision: 2)
        let (preview, final) = await (p, f)
        XCTAssertEqual(engine.calls, 1, "并发 preview/final 只能有一发 engine.translate")
        XCTAssertTrue(preview.isDisplayable)
        XCTAssertTrue(final.isDisplayable)
    }

    func testDifferentRevisionsAreSeparateJobs() async {
        let engine = FakeTranslationEngine()
        let dispatcher = TranslationDispatcher(engine: engine)
        _ = await dispatcher.translateFinal(source: "Hello world.", sentenceID: 3, revision: 1)
        _ = await dispatcher.translateFinal(source: "Hello world again.", sentenceID: 3, revision: 2)
        XCTAssertEqual(engine.calls, 2)
        let key1 = TranslationJobKey.make(text: "Hello world.", sentenceID: 3, revision: 1)
        let key2 = TranslationJobKey.make(text: "Hello world again.", sentenceID: 3, revision: 2)
        XCTAssertEqual(dispatcher.jobs[key1]?.revision, 1)
        XCTAssertEqual(dispatcher.jobs[key2]?.revision, 2)
    }

    func testEngineFailureIsNotCachedAndCanRetry() async {
        let engine = FakeTranslationEngine()
        engine.shouldFail = true
        let dispatcher = TranslationDispatcher(engine: engine)
        let first = await dispatcher.translateFinal(source: "This will fail.", sentenceID: 5, revision: 1)
        XCTAssertEqual(first.status, .requestFailed)
        XCTAssertFalse(first.isDisplayable)
        XCTAssertFalse(first.valid)
        XCTAssertNil(dispatcher.jobs.values.first(where: { $0.sentenceID == 5 && $0.revision == 1 })?.finalOutcome,
                     "失败结果不得写成终稿缓存")
        // 根因修复（RC-3）：失败后允许同版本重试；恢复后必须成功交付
        engine.shouldFail = false
        let again = await dispatcher.translateFinal(source: "This will fail.", sentenceID: 5, revision: 1)
        XCTAssertTrue(again.isDisplayable)
        XCTAssertEqual(engine.calls, 2, "失败结果缓存必须允许重试")
    }

    func testRevisionAndStateReplacementRules() {
        // 同 revision 已有 verified/translated：重复预览/定稿都不能覆盖
        XCTAssertFalse(TranslationDispatcher.previewCanReplace(currentRevision: 2, targetRevision: 2, currentState: .verified))
        XCTAssertFalse(TranslationDispatcher.finalCanReplace(currentRevision: 2, targetRevision: 2, currentState: .verified))
        XCTAssertFalse(TranslationDispatcher.finalCanReplace(currentRevision: 2, targetRevision: 2, currentState: .translated))
        // 占位/失败态允许同 revision 定稿补上
        XCTAssertTrue(TranslationDispatcher.finalCanReplace(currentRevision: 2, targetRevision: 2, currentState: .placeholder))
        XCTAssertTrue(TranslationDispatcher.finalCanReplace(currentRevision: 2, targetRevision: 2, currentState: .failed))
        XCTAssertTrue(TranslationDispatcher.previewCanReplace(currentRevision: 2, targetRevision: 2, currentState: .pending))
        // 旧 revision 一律拒绝，新 revision 可覆盖
        XCTAssertFalse(TranslationDispatcher.finalCanReplace(currentRevision: 2, targetRevision: 1, currentState: .pending))
        XCTAssertFalse(TranslationDispatcher.previewCanReplace(currentRevision: 2, targetRevision: 1, currentState: .placeholder))
        XCTAssertTrue(TranslationDispatcher.finalCanReplace(currentRevision: 2, targetRevision: 3, currentState: .verified))
        XCTAssertTrue(TranslationDispatcher.previewCanReplace(currentRevision: 2, targetRevision: 3, currentState: .verified))
    }

    func testJobKeyStableForSentenceRevisionAndFallbackText() {
        XCTAssertEqual(TranslationJobKey.make(text: "a", sentenceID: 1, revision: 2),
                       TranslationJobKey.make(text: "different", sentenceID: 1, revision: 2))
        XCTAssertEqual(TranslationJobKey.make(text: " Hello ", sentenceID: nil, revision: nil),
                       TranslationJobKey.make(text: "Hello", sentenceID: nil, revision: nil))
        XCTAssertNotEqual(TranslationJobKey.make(text: "a", sentenceID: 1, revision: 1),
                          TranslationJobKey.make(text: "a", sentenceID: 1, revision: 2))
    }
}
