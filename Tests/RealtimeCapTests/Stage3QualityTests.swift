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
private final class Stage3RecordingEngine: TranslationPerforming {
    struct Call { let text: String; let request: TranslationRequest? }
    var calls: [Call] = []
    var responses: [(String) -> String] = []
    var translationIdentity: String { "stage3-model|zh-Hans" }
    func translate(_ text: String) async throws -> (String, Double) {
        calls.append(Call(text: text, request: nil))
        let f = responses.isEmpty ? { (s: String) in "这是译文。" } : responses.removeFirst()
        return (f(text), 0.05)
    }
    func translate(_ request: TranslationRequest) async throws -> (String, Double) {
        calls.append(Call(text: request.text, request: request))
        let f = responses.isEmpty ? { (s: String) in "这是译文。" } : responses.removeFirst()
        return (f(request.text), 0.05)
    }
    func translateOffline(_ text: String) async throws -> (String, Double) { ("离线:\(text)", 0.01) }
    func noteBackend(_ s: String) {}
}

@MainActor
final class Stage3QualityTests: XCTestCase {

    // MARK: - 专名提取：覆盖实测 Maddie 样本，不误抓普通句首词

    func testProperNounGlossaryExtractsMaddieAndSkipsSentenceStartStopwords() {
        let s = "Recently, I showed this to my students. Check out this video that Maddie from my period three class sent me that evening. But what fascinated me more is that Maddie's curiosity took her to a new level."
        let names = TerminologyContext.properNouns(in: s)
        XCTAssertTrue(names.contains("Maddie"), "Maddie's 应提取为 Maddie：\(names)")
        XCTAssertFalse(names.contains("Recently"))
        XCTAssertFalse(names.contains("Check"))
        XCTAssertFalse(names.contains("Some"))
        XCTAssertEqual(names.filter { $0.lowercased() == "maddie" }.count, 1, "同一专名只能出现一次")
        let acronyms = TerminologyContext.properNouns(in: "TED talks use Qwen3 models and AI tools.")
        XCTAssertTrue(acronyms.contains("TED"))
        XCTAssertTrue(acronyms.contains("Qwen3"))
        XCTAssertTrue(acronyms.contains("AI"))
        XCTAssertFalse(acronyms.contains("OK"), "OK 这类普通缩写不能被当成专名")
    }

    func testTerminologyContextPutsGlossaryFirstAndKeepsBudget() {
        let base = "原文：Recently, I showed this to my students.\n译文：最近，我把这个展示给我的学生们。\n"
            + String(repeating: "补充上下文。", count: 80)
        let ctx = TerminologyContext.context(base: base,
                                             recentSources: ["Recently, I showed this to my students."],
                                             currentSource: "But what fascinated me more is that Maddie's curiosity took her to a new level.")
        XCTAssertTrue(ctx.hasPrefix("专有名词参考"), "专名表必须放最前，避免被 360 字截断：\(ctx.prefix(40))")
        XCTAssertTrue(ctx.contains("Maddie"))
        XCTAssertTrue(ctx.contains("人名保留原文拼写"), "专名表必须保留原名")
        XCTAssertFalse(ctx.contains("麦迪"), "专名表不得写死示例人名，防止 0.8B 把 Rach 译成示例里的麦迪")
        let rachCtx = TerminologyContext.glossaryContext(recentSources: [], currentSource: "Rach, wait.")
        XCTAssertFalse(rachCtx.contains("Maddie") || rachCtx.contains("麦迪") || rachCtx.contains("Tom") || rachCtx.contains("汤姆"),
                       "专名表不得凭空注入示例名：\(rachCtx)")
        XCTAssertTrue(ctx.contains("不音译"), "专名表不得要求音译")
        XCTAssertLessThanOrEqual(ctx.count, TerminologyContext.defaultLimit)
        // 没有专名时保持旧上下文格式
        XCTAssertEqual(TerminologyContext.context(base: "原文：Hello.\n译文：你好。", recentSources: [], currentSource: "Good morning."),
                       "原文：Hello.\n译文：你好。")
    }

    /// 2026-12-30 真实《老友记》回归：前句译文不得进入上下文；中英混杂（单字母 I/a）必须被语言契约拒绝。
    func testDispatcherContextCarriesSourceOnlyAndSingleLetterEnglishIsRejected() async {
        let engine = Stage3RecordingEngine()
        engine.responses = [{ _ in "这就像我的一生，大家都曾对我说过：“你是个鞋。”" },
                            { _ in "你穿着鞋。" }]
        let d = TranslationDispatcher(engine: engine)
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.sourceLocale = "en-US"; settings.targetLocale = "zh-Hans"
        d.settings = settings
        d.requestTranslation("It's like all of my life, everyone has always told me, \"You're a shoe.\"",
                             arrival: 0, audioEnd: 0, final: true, sentenceID: 1, revision: 1)
        for _ in 0..<80 where d.reviewContext.isEmpty {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        let final = await d.translateFinal(source: "You're a shoe.", sentenceID: 2, revision: 1)
        XCTAssertTrue(final.isDisplayable)
        let ctx = engine.calls.last?.request?.context ?? ""
        XCTAssertTrue(ctx.contains("It's like all of my life"), "上下文仍需保留上一句源文帮助消解：\(ctx)")
        XCTAssertFalse(ctx.contains("这就像我的一生"), "前句译文绝不能进入上下文，避免 0.8B 整句复读：\(ctx)")
        XCTAssertFalse(ctx.contains("译文："), "上下文不得携带前句译文：\(ctx)")

        // 单字母英文词（I / a）是原文残留；编号 A 座 / 维生素 C 仍放行。
        XCTAssertNotNil(TranslationText.languageViolation(source: "I.", target: "I 是。", targetLocale: "zh-Hans"))
        XCTAssertNotNil(TranslationText.languageViolation(source: "I am a student.", target: "我 a 学生。", targetLocale: "zh-Hans"))
        XCTAssertNil(TranslationText.languageViolation(source: "Seat A is available.", target: "A 座可用。", targetLocale: "zh-Hans"))
        XCTAssertNil(TranslationText.languageViolation(source: "Take vitamin C.", target: "服用维生素 C。", targetLocale: "zh-Hans"))
    }

    // MARK: - 翻译与复核 prompt 规则（P2-7）

    func testPromptsContainTerminologyAndASRQualityRules() {
        let translate = LocalLLMTranslator.systemPrompt
        XCTAssertTrue(translate.contains("专有名词"), "翻译提示词必须要求专名一致")
        XCTAssertTrue(translate.contains("不猜测补全"))
        XCTAssertFalse(translate.contains("疑似识别错"))
        XCTAssertFalse(translate.contains("Maddie") || translate.contains("麦迪"), "翻译提示词不得写死示例人名，避免模型把真实人名套成示例译名")
        XCTAssertTrue(translate.contains("不音译"), "翻译提示词必须禁止音译人名")
        XCTAssertTrue(LocalLLMTranslator.strictPrompt.contains("专有名词"))
        let review = LocalLLMTranslator.reviewSystemPrompt(target: "zh-Hans")
        XCTAssertTrue(review.contains("不得无故更换"), "复核提示词必须禁止无故替换人名译法")
        XCTAssertTrue(review.contains("只在有明确依据"))
        XCTAssertFalse(review.contains("疑似识别错"))
        XCTAssertTrue(review.contains("UNSURE"))
        XCTAssertTrue(review.contains("多条 FIX"), "复核提示词必须限制单句单条 FIX，防止把上下文句子当成评审对象")
        XCTAssertEqual(ProcessReviewer.parseReply("FIX: 甲。\nFIX: 乙。"), .unusable("多条修正"))
        let enReview = LocalLLMTranslator.reviewSystemPrompt(target: "en")
        XCTAssertFalse(enReview.contains("{{"))
        XCTAssertFalse(enReview.contains("疑似识别错"))
        for template in ["translate-zh-other", "translate-other", "translate-literal-other",
                         "translate-literal-zh-other", "translate-literal-zh", "translate-strict-zh", "review-other"] {
            let name = "\(template)-\(PromptLibrary.version).txt"
            let rendered = PromptLibrary.template(name, vars: ["language": "英语", "numberRule": "数字原样保留"])
            XCTAssertFalse(rendered.contains("{{"), "\(name) 替换后残留占位符")
            XCTAssertFalse(rendered.contains("疑似识别错"))
            XCTAssertTrue(rendered.contains("不添加识别诊断"), name)
        }
    }

    func testReviewCannotInsertDiagnosisIntoSpokenDialogue() {
        let src = "Do you think my sister's teeny tiny little brain comprehends?"
        let dialogue = "你觉得我妹妹那小脑袋能理解吗？"
        let annotated = dialogue + "（疑似识别错）"
        XCTAssertEqual(LocalLLMTranslator.clean(annotated), dialogue)
        XCTAssertTrue(TranslationText.isUsableTranslation(source: src, target: dialogue, targetLocale: "zh-Hans"))
        XCTAssertFalse(TranslationText.isUsableTranslation(source: src, target: annotated, targetLocale: "zh-Hans"))
        XCTAssertEqual(ProcessReviewer.parseReply("FIX: " + annotated), .unusable("像解释不像译文"))
        XCTAssertNotNil(ProcessReviewer.validateCorrection(source: src, original: "你觉得我妹妹明白吗？",
                                                           candidate: annotated, targetLocale: "zh-Hans"))
        XCTAssertEqual(ProcessReviewer.parseReply("FIX: " + dialogue), .correction(dialogue))
        XCTAssertEqual(ProcessReviewer.parseReply("UNSURE"), .unusable("复核不确定"))
    }

    // MARK: - 调度器把专名表接入定稿与复核上下文

    func testDispatcherFinalRequestCarriesGlossaryAndReviewContextSnapshot() async {
        let engine = Stage3RecordingEngine()
        engine.responses = [{ _ in "最近，我把这个展示给我的学生们。" },
                            { _ in "但更让我着迷的是，Maddie 的求知欲把她带到了一个新的高度。" },
                            { _ in "但更让我着迷的是，Maddie 的求知欲把她带到了一个新的高度。" }]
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

        // 第一句真实 finishTranslate，写入 recentFinalContext
        d.requestTranslation("Recently, I showed this to my students.", arrival: 0, audioEnd: 0,
                             final: true, sentenceID: 1, revision: 1)
        for _ in 0..<80 where engine.calls.count < 1 {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        for _ in 0..<80 where d.reviewContext.isEmpty {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(d.reviewContext.contains("Recently"))

        let src2 = "But what fascinated me more is that Maddie's curiosity took her to a new level."
        let preview = await d.translatePreview(source: src2, sentenceID: 2, revision: 1)
        XCTAssertTrue(preview.isDisplayable)
        XCTAssertEqual(engine.calls.last?.request?.context ?? "", "", "preview 维持旧契约，不注入上下文")

        let final = await d.translateFinal(source: src2, sentenceID: 2, revision: 1)
        XCTAssertTrue(final.isDisplayable)
        let ctx = engine.calls.last?.request?.context ?? ""
        XCTAssertTrue(ctx.hasPrefix("专有名词参考"), "定稿必须带专名表：\(ctx.prefix(40))")
        XCTAssertTrue(ctx.contains("Maddie"))
        XCTAssertTrue(ctx.contains("Recently"), "专名表后仍保留最近对话上下文")
        let reviewCtx = d.contextForCurrentSource("Next, Maddie tries another experiment.")
        XCTAssertTrue(reviewCtx.contains("Maddie"))
        XCTAssertLessThanOrEqual(reviewCtx.count, TerminologyContext.defaultLimit)
        // 复核上下文只带专名表、不带前句译文：防止 4B 复核把上下文里的旧译文当成当前句 FIX 输出
        let strictReviewCtx = d.reviewContextForCurrentSource("Next, Maddie tries another experiment.")
        XCTAssertTrue(strictReviewCtx.hasPrefix("专有名词参考"))
        XCTAssertTrue(strictReviewCtx.contains("Maddie"))
        XCTAssertFalse(strictReviewCtx.contains("原文："))
        XCTAssertFalse(strictReviewCtx.contains("最近，我把这个展示给我的学生们。"))
        XCTAssertEqual(TerminologyContext.glossaryContext(recentSources: [], currentSource: "Good morning."), "")
    }
    // MARK: - 第二轮字幕被 markedInstance 拒收：识别后端切换/重开的 epoch 命名空间隔离

    func testBackendGenerationEpochBasePreventsSecondRoundCollision() {
        let b1 = LocalASRBackend.allocateStreamEpochBase()
        let b2 = LocalASRBackend.allocateStreamEpochBase()
        XCTAssertNotEqual(b1, b2, "每个识别桥实例必须拿到不同 epoch base")
        let raw = UtteranceMeta(streamEpoch: 0, seq: 1, audioStartMs: 0, audioEndMs: 800,
                                isReplayCandidate: false)
        let m1 = raw.addingStreamEpochBase(b1)
        let m2 = raw.addingStreamEpochBase(b2)
        XCTAssertEqual(m1.epochBaseMs, raw.epochBaseMs, "只改身份命名空间，不改音频时钟")
        let k1 = UtteranceKey(sessionID: "s", origin: nil, streamEpoch: m1.streamEpoch,
                              audioStartMs: 0, audioEndMs: 800, seq: 1)
        let k2 = UtteranceKey(sessionID: "s", origin: nil, streamEpoch: m2.streamEpoch,
                              audioStartMs: 0, audioEndMs: 800, seq: 1)
        XCTAssertNotEqual(k1, k2, "不同识别桥进程的 epoch0#seq1 不能是同一个话语实例")
        // 直接复现事故：若不加 base，新后端 epoch0#seq1 与已入历史实例碰撞被 markedInstance 拒收。
        let same = UtteranceKey(sessionID: "s", origin: nil, streamEpoch: raw.streamEpoch,
                                audioStartMs: 0, audioEndMs: 800, seq: 1)
        let adm = SubtitleAdmissionService()
        if case .reject = adm.admit(text: "好的。", utteranceKey: same, isFinal: true) {
            XCTFail("首轮应接收")
        }
        adm.registerHistory(text: "好的。", utteranceKey: same)
        if case .accept = adm.admit(text: "好的。", utteranceKey: same, isFinal: true) {
            XCTFail("未隔离命名空间时同 key 应被拒收（复现 markedInstance）")
        }
        // 加 base 后新后端同文新实例必须接收
        if case .reject(let reason) = adm.admit(text: "好的。", utteranceKey: k1, isFinal: true) {
            XCTFail("旧 generation key 不应被新实例复用: \(reason)")
        }
        adm.registerHistory(text: "好的。", utteranceKey: k1)
        if case .reject(let reason) = adm.admit(text: "好的。", utteranceKey: k2, isFinal: true) {
            XCTFail("新识别桥 generation 的 epoch0#seq1 应作为新实例接收: \(reason)")
        }
    }

    // MARK: - 多句粘成长 final 必须逐句拆，不能整段占屏/只译首句

    func testMultiSentenceLongFinalWithPunctuationIsOversized() {
        let text = "Now, obviously, as Maddie's chemistry teacher, I love that she went home and continued to geek out about this kind of ridiculous demonstration that we did in class. But what fascinated me more is that Maddie's curiosity took her to a new level. If you look inside that beaker, you might see a candle."
        XCTAssertGreaterThan(text.count, ProcessGateAdapter.oversizedFinalMaxChars)
        XCTAssertTrue(ProcessGateAdapter.isOversizedFinal(text), "多句粘连超长 final 必须触发逐句拆")
        // 单句长句不触发（保留原有契约）
        let single = String(repeating: "这是一句正常的长单句", count: 25) + "。"
        XCTAssertFalse(ProcessGateAdapter.isOversizedFinal(single))
        // 边界：刚好 200 字的两句不触发超长
        let twoShort = "First sentence. Second sentence."
        XCTAssertFalse(ProcessGateAdapter.isOversizedFinal(twoShort))
    }

}
