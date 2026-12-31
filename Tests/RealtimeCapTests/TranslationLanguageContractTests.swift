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
private final class LanguageLeakEngine: TranslationPerforming {
    var reply: (String) -> String
    var calls = 0
    init(reply: @escaping (String) -> String) { self.reply = reply }
    func translate(_ text: String) async throws -> (String, Double) {
        calls += 1
        return (reply(text), 0.02)
    }
    func translate(_ request: TranslationRequest) async throws -> (String, Double) {
        calls += 1
        return (reply(request.text), 0.02)
    }
    func translateOffline(_ text: String) async throws -> (String, Double) {
        (reply(text), 0.01)
    }
    func noteBackend(_ s: String) {}
}

/// 根因回归：译文不得出现原文语言（中英混杂、半句未译、跨脚本残留）。
/// 契约收敛在 TranslationText，所有草稿/定稿/历史/复核/调度路径共用。
@MainActor
final class TranslationLanguageContractTests: XCTestCase {

    func testTranslatorIntroductionMustBeSupportedByTheSource() async {
        let source = "What are you?"
        for answer in ["你好。我是实时字幕翻译器。", "你好，我是翻译器！", "您好！我是一个实时字幕翻译器，请提供原文。",
                       "我是即時字幕翻譯器。", "你是谁？我是实时字幕翻译器。"] {
            let engine = LanguageLeakEngine { _ in answer }
            let dispatcher = TranslationDispatcher(engine: engine)
            let preview = await dispatcher.translatePreview(source: source, sentenceID: 353, revision: 1)
            let final = await dispatcher.translateFinal(source: source, sentenceID: 353, revision: 1)
            XCTAssertFalse(preview.isDisplayable, answer)
            XCTAssertFalse(final.isDisplayable, answer)
            XCTAssertNil(dispatcher.jobs.values.first?.rawResult)
            XCTAssertFalse(TargetStateValidator.make(source: source, candidate: answer,
                                                       targetLocale: "zh-Hans", provisional: false).isDisplayable)
            XCTAssertFalse(ProcessVerifier.verifyFinalTranslation(source: source, translation: answer, targetLocale: "zh-Hans").isOK)
            XCTAssertNotNil(ProcessReviewer.validateCorrection(source: source, original: "你是什么人呢？",
                                                               candidate: answer, targetLocale: "zh-Hans"))
        }
        for (original, translated, locale) in [
            ("Hello! I'm a real-time subtitle translator.", "你好。我是实时字幕翻译器。", "zh-Hans"),
            ("I am a translator.", "你好，我是翻译器。", "zh-Hans"),
            ("你好，我是翻译器。", "Hello, I'm a translator.", "en-US"),
            ("Where is my translator?", "我的翻译器在哪？", "zh-Hans"),
            ("Hi, I'm here.", "你好，我是来帮忙的。", "zh-Hans")
        ] {
            XCTAssertTrue(TranslationText.isUsableTranslation(source: original, target: translated, targetLocale: locale))
        }
        XCTAssertFalse(TranslationText.isUsableTranslation(source: "你是谁？",
                                                           target: "Hello, I'm a real-time subtitle translator.", targetLocale: "en-US"))
        XCTAssertFalse(TranslationText.isUsableTranslation(source: "Are you a translator?",
                                                           target: "你好，我是翻译器。", targetLocale: "zh-Hans"))
        XCTAssertFalse(TranslationText.isUsableTranslation(source: "你是翻译器吗？",
                                                           target: "Hello, I'm a translator.", targetLocale: "en-US"))
    }

    func testAssistantRepliesDoNotReachTheSubtitleOrItsCache() async {
        let source = "The."
        for answer in ["这句话是英文的开头，没有完整的句子。根据您提供的规则，翻译结果如下：（疑似识别错）",
                       "这句话是英文，没有完整的中文翻译。", "这句话在原文中是断开的，无法直接翻译。",
                       "我是提示词助手，我可以帮你翻译。", "作为AI，我无法判断。",
                       "请提供更多上下文。", "As an AI, I need more context.", "（疑似识别错）"] {
            XCTAssertEqual(LocalLLMTranslator.clean(answer), "", answer)
            let engine = LanguageLeakEngine { _ in answer }
            let d = TranslationDispatcher(engine: engine)
            let preview = await d.translatePreview(source: source, sentenceID: 3, revision: 1)
            XCTAssertFalse(preview.isDisplayable)
            XCTAssertNil(d.jobs.values.first?.rawResult)
            XCTAssertNil(d.cachedTranslation(for: source))
            engine.reply = { _ in "那个……" }
            let final = await d.translateFinal(source: source, sentenceID: 3, revision: 1)
            XCTAssertEqual(final.text, "那个……")
            XCTAssertTrue(final.isDisplayable)
        }
    }

    func testDialogueSurvivesSuffixRemovalAndNormalAdviceIsStillDialogue() async {
        let source = "Do you think my sister's teeny tiny little brain comprehends?"
        let text = "你认为我妹妹的“小脑袋”能理解吗？"
        let engine = LanguageLeakEngine { _ in text + "（疑似识别错）" }
        let d = TranslationDispatcher(engine: engine)
        let preview = await d.translatePreview(source: source, sentenceID: 4, revision: 1)
        let final = await d.translateFinal(source: source, sentenceID: 4, revision: 1)
        XCTAssertEqual(preview.text, text)
        XCTAssertEqual(final.text, text)
        XCTAssertEqual(TargetStateValidator.make(source: source, candidate: text + " (疑似识别错误)",
                                                targetLocale: "zh-Hans", provisional: false), .final(text, verified: false))
        XCTAssertEqual(LocalLLMTranslator.clean(text + "\n作为一个人工智能，我可以继续翻译。"), text)
        XCTAssertEqual(LocalLLMTranslator.clean(text + " 请提供更多上下文。"), text)
        XCTAssertEqual(LocalLLMTranslator.clean("Are you sure? [possible ASR error]"), "Are you sure?")
        for good in ["我不知道。", "这句话是英文。", "这句话不完整。", "这句话很有意思。", "我建议你等一等。", "（轻声）你听见了吗？",
                     "他们特意抽出时间飞了几千英里。", "Could you repeat that?"] {
            XCTAssertEqual(LocalLLMTranslator.clean(good), good)
        }
    }

    private struct Case {
        let source: String
        let target: String
        let locale: String
        let usable: Bool
    }

    private let cases: [Case] = [
        // 原始失败用例：英文原文的中文译文夹杂英文单词/半句
        Case(source: "I really love this movie.", target: "我真的很喜欢 this movie。", locale: "zh-Hans", usable: false),
        Case(source: "This plan is really good.", target: "这个 plan 很好。", locale: "zh-Hans", usable: false),
        Case(source: "I really love this movie.", target: "我真的很喜欢这部电影。", locale: "zh-Hans", usable: true),
        // 变体：整句照抄、标点差异、纯数字、其他脚本
        Case(source: "Hello world.", target: "Hello world!", locale: "zh-Hans", usable: false),
        Case(source: "Hello", target: "42", locale: "zh-Hans", usable: false),
        Case(source: "你好，今天天气很好。", target: "The weather is 很好 today.", locale: "en-US", usable: false),
        Case(source: "你好，今天天气很好。", target: "The weather is great today.", locale: "en-US", usable: true),
        Case(source: "Good morning everyone.", target: "おはよう everyone。", locale: "ja-JP", usable: false),
        Case(source: "Good morning everyone.", target: "おはようございます、みなさん。", locale: "ja-JP", usable: true),
        Case(source: "I really love this movie.", target: "J'aime vraiment this movie.", locale: "fr-FR", usable: false),
        Case(source: "I really love this movie.", target: "J'aime vraiment ce film.", locale: "fr-FR", usable: true),
        Case(source: "Hello everyone.", target: "안녕하세요 各位.", locale: "ko-KR", usable: false),
        Case(source: "Hello everyone.", target: "안녕하세요 여러분.", locale: "ko-KR", usable: true),
        Case(source: "Hello everyone.", target: "Привет hello.", locale: "ru-RU", usable: false),
        Case(source: "Hello everyone.", target: "Привет всем.", locale: "ru-RU", usable: true),
        // 边界：语言无关文本、单个拉丁字母（维生素C）、单字
        Case(source: "3:30", target: "3:30", locale: "zh-Hans", usable: true),
        Case(source: "3:30", target: "三点半", locale: "zh-Hans", usable: true),
        Case(source: "Vitamin C is important.", target: "维生素 C 很重要。", locale: "zh-Hans", usable: true),
        Case(source: "OK", target: "好的。", locale: "zh-Hans", usable: true),
        Case(source: "你好", target: "Hello", locale: "en-US", usable: true),
    ]

    func testLanguageContractTableAndSharedInvariant() {
        for c in cases {
            let usable = TranslationText.isUsableTranslation(source: c.source, target: c.target, targetLocale: c.locale)
            XCTAssertEqual(usable, c.usable, "\(c.source) → \(c.target) [\(c.locale)] 可用性不符，violation=\(TranslationText.languageViolation(source: c.source, target: c.target, targetLocale: c.locale) ?? "nil")")
            XCTAssertEqual(TranslationText.languageViolation(source: c.source, target: c.target, targetLocale: c.locale) == nil, usable)
            // 复核风险判定必须与统一契约一致，不能各写一套
            XCTAssertEqual(ProcessReviewer.hasLanguageMismatch(source: c.source, translation: c.target, targetLocale: c.locale), !usable,
                           "复核语言风险与契约不一致：\(c.source) → \(c.target)")
            let verdict = ProcessVerifier.verifyFinalTranslation(source: c.source, translation: c.target, targetLocale: c.locale)
            if c.usable {
                if case .reject(let why) = verdict.action {
                    XCTFail("可用译文被定稿校验误杀：\(c.source) → \(c.target)：\(why)")
                }
            } else if case .reject = verdict.action {
                // 预期拒绝
            } else {
                XCTFail("不可用译文被定稿校验放行：\(c.source) → \(c.target) verdict=\(verdict)")
            }
        }
    }

    func testProgressiveGateAlsoRejectsLeakedLanguage() {
        let v = ProcessVerifier.verifyProgressive(source: "I really love this movie.",
                                                  draft: "我真的很喜欢 this movie。",
                                                  targetLocale: "zh-Hans")
        if case .reject(let why) = v.action {
            XCTAssertTrue(why.contains("原文语言") || why.contains("照抄"), "拒绝原因应说明语言残留：\(why)")
        } else {
            XCTFail("递进译文夹杂英文单词必须被拦下，不能先上屏再等定稿")
        }
        let ok = ProcessVerifier.verifyProgressive(source: "I really love this movie.",
                                                   draft: "我真的很喜欢这部电影。",
                                                   targetLocale: "zh-Hans")
        XCTAssertTrue(ok.isOK)
    }

    func testReviewerRejectsLeakedLanguageCorrection() {
        let why = ProcessReviewer.validateCorrection(
            source: "I really love this movie.",
            original: "我真的很喜欢这部电影。",
            candidate: "我真的很喜欢 this movie。",
            targetLocale: "zh-Hans")
        XCTAssertNotNil(why, "复核模型返回的修正译文若夹杂原文语言，不得采纳")
        XCTAssertNil(ProcessReviewer.validateCorrection(
            source: "I really love this movie.",
            original: "我真的很喜欢这部电影。",
            candidate: "我真的很喜欢这部影片。",
            targetLocale: "zh-Hans"))
    }

    func testGateFinalizeRejectsLeakEvenWhenVerificationToggleOff() async {
        TestSupport.bootstrapLog()
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.sourceLocale = "en-US"
        settings.targetLocale = "zh-Hans"
        let gate = ProcessGateAdapter(engine: TranslationEngine())
        gate.settings = settings
        gate.processVerification.enabled = false

        let bad = await gate.finalizeSentence(source: "I really love this movie.",
                                              translation: "我真的很喜欢 this movie。",
                                              elapsed: 0.1)
        XCTAssertFalse(bad.valid, "总开关关闭时也必须执行语言契约，不能把中英混杂译文当可用译文")
        XCTAssertEqual(bad.status, .ruleRejected)

        let good = await gate.finalizeSentence(source: "I really love this movie.",
                                               translation: "我真的很喜欢这部电影。",
                                               elapsed: 0.1)
        XCTAssertTrue(good.valid)
        XCTAssertTrue(good.isDisplayable)
    }

    func testDispatcherPreviewAndFinalNeverDeliverLeakedTranslation() async {
        TestSupport.bootstrapLog()
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.sourceLocale = "en-US"
        settings.targetLocale = "zh-Hans"

        let engine = LanguageLeakEngine { _ in "我真的很喜欢 this movie。" }
        let d = TranslationDispatcher(engine: engine)
        d.settings = settings
        let stage = SubtitleStage(settings: settings, styleStore: TestSupport.makeStyleStore(), overlay: FakeOverlay())
        let queue = SentenceQueue(engine: TranslationEngine())
        let recorder = CueRecorder()
        recorder.settings = settings
        let gate = ProcessGateAdapter(engine: TranslationEngine())
        gate.settings = settings
        gate.processVerification.enabled = false
        d.stage = stage; d.queue = queue; d.recorder = recorder; d.gate = gate

        let source = "I really love this movie."
        stage.currentSource = source
        stage.currentTarget = source
        stage.targetIsProvisional = true
        queue.currentSentenceID = 1
        queue.currentSourceRevision = 1

        let preview = await d.translatePreview(source: source, sentenceID: 1, revision: 1)
        XCTAssertFalse(preview.valid, "预览阶段就必须按目标语言契约拒绝夹杂原文的译文")
        XCTAssertNotEqual(stage.currentTarget, "我真的很喜欢 this movie。")
        XCTAssertFalse(d.previewCache.values.contains("我真的很喜欢 this movie。"),
                       "不合格译文不得进入预览缓存，否则后续会绕过模型直接上屏")

        let final = await d.translateFinal(source: source, sentenceID: 1, revision: 1)
        XCTAssertFalse(final.valid)
        XCTAssertNotEqual(stage.currentTarget, "我真的很喜欢 this movie。")
        XCTAssertTrue(d.jobs.values.allSatisfy { $0.finalOutcome == nil || !$0.finalOutcome!.isDisplayable })
    }

    func testCueRecorderRejectsLeakedBackfillAndFinalize() {
        TestSupport.bootstrapLog()
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.targetLocale = "zh-Hans"
        let rec = CueRecorder()
        rec.settings = settings
        rec.cues.append(Cue(source: "I really love this movie.", target: "I really love this movie.",
                            isFinal: false, sentenceID: 3, revision: 1))

        rec.backfillHistory(text: "I really love this movie.", target: "我真的很喜欢 this movie。",
                            sentenceID: 3, revision: 2, replaceExisting: true)
        XCTAssertEqual(rec.cues[0].target, "I really love this movie.", "夹杂原文的译文不得回填历史")

        XCTAssertFalse(rec.finalizeHistory(sentenceID: 3, target: "我真的很喜欢 this movie。", revision: 3),
                       "夹杂原文的终稿不得升级草稿历史行")
        XCTAssertFalse(rec.cues[0].isFinal)
        XCTAssertNil(rec.cues[0].historyMark)

        rec.backfillHistory(text: "I really love this movie.", target: "我真的很喜欢这部电影。",
                            sentenceID: 3, revision: 3, replaceExisting: true)
        XCTAssertTrue(rec.finalizeHistory(sentenceID: 3, target: "我真的很喜欢这部电影。", revision: 3))
        XCTAssertTrue(rec.cues[0].isFinal)
        XCTAssertEqual(rec.cues[0].target, "我真的很喜欢这部电影。")
    }

    func testPromptsExplicitlyForbidSourceLanguageLeak() {
        XCTAssertTrue(LocalLLMTranslator.systemPrompt.contains("绝不能保留原文语言"))
        XCTAssertTrue(LocalLLMTranslator.strictPrompt.contains("绝不能保留原文语言"))
        XCTAssertTrue(LocalLLMTranslator.systemPrompt(target: "en").contains("绝不能保留原文语言"))
        XCTAssertTrue(LocalLLMTranslator.reviewSystemPrompt(target: "zh-Hans").contains("也不能夹杂原文语言"))
        XCTAssertTrue(LocalLLMTranslator.reviewSystemPrompt(target: "en").contains("也不能夹杂原文语言"))
    }
}
