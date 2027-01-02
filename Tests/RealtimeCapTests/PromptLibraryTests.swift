import XCTest
@testable import RTModel
@testable import RTTranslation

final class PromptLibraryTests: XCTestCase {
    func testVersionAndParams() {
        XCTAssertEqual(PromptLibrary.version, "v5")
        let p = PromptLibrary.params
        XCTAssertEqual(p.version, "v5")
        XCTAssertEqual(p.defaultModels.translation, "qwen3.5-0.8b")
        XCTAssertEqual(p.defaultModels.review, "qwen3.5-4b-official")
        XCTAssertEqual(p.translation.temperature, 0.0, accuracy: 0.0001)
        XCTAssertEqual(p.translation.maxTokens, 96)
        XCTAssertEqual(p.translation.timeoutSeconds, 30, accuracy: 0.0001)
        XCTAssertEqual(p.strictRetry.maxTokens(forTextLength: 10), 96)
        XCTAssertEqual(p.strictRetry.maxTokens(forTextLength: 100), 256)
        XCTAssertEqual(p.review.maxTokens(forTextLength: 1), 120)
        XCTAssertEqual(p.review.maxTokens(forTextLength: 500), 320)
    }

    func testTimeScopeUsesWholeWordsAndDoesNotAffectOrdinaryRequests() {
        let base = LocalLLMTranslator.systemPrompt
        for text in ["We shouldn't leave until noon.", "She hasn’t called since Monday.",
                     "Never leave before the bell.", "It is not due till next week."] {
            let prompt = LocalLLMTranslator.translationPrompt(for: text, target: "zh-Hans", context: "")
            XCTAssertTrue(prompt.hasPrefix(base))
            XCTAssertTrue(prompt.contains("时间先后"))
        }
        for text in ["Can you send me the report?", "We waited until noon.", "It's not an afterthought."] {
            XCTAssertEqual(LocalLLMTranslator.translationPrompt(for: text, target: "zh-Hans", context: ""), base)
        }
        XCTAssertEqual(LocalLLMTranslator.translationPrompt(for: "Not before noon.", target: "fr", context: ""),
                       LocalLLMTranslator.systemPrompt(target: "fr"))
    }

    func testSpokenCurrencyIsUnambiguousForTranslationAndNumberCheck() {
        let source = "All right, I make sixteen hundred dollars a week doing what I do."
        XCTAssertEqual(TranslationInput.normalizeAmounts(source),
                       "All right, I make 1600 dollars a week doing what I do.")
        XCTAssertEqual(TranslationInput.normalizeAmounts("Twelve hundred euros and fourteen hundred dollars."),
                       "1200 euros and 1400 dollars.")
        for unchanged in ["In sixteen hundred.", "Sixteen hundred and fifty dollars.", "A few hundred people."] {
            XCTAssertEqual(TranslationInput.normalizeAmounts(unchanged), unchanged)
        }
        XCTAssertNotNil(LocalLLMTranslator.numberMismatch(source: source, translation: "我每周挣十六美元。"))
        XCTAssertNil(LocalLLMTranslator.numberMismatch(source: source, translation: "干这活儿我每周挣一千六百美元。"))
    }

    func testAllTemplatesExistAndResolvePlaceholders() {
        let vars = ["language": "英语", "numberRule": "数字原样保留", "base": "基础提示词 中文"]
        for base in ["translate-zh-other", "translate-other", "translate-strict-other", "translate-literal-other",
                     "translate-literal-zh-other", "review-other", "review-zh"] {
            let name = "\(base)-\(PromptLibrary.version).txt"
            let text = PromptLibrary.template(name, vars: vars)
            XCTAssertFalse(text.isEmpty)
            XCTAssertFalse(text.contains("{{"), "\(name) 替换后残留占位符")
        }
        XCTAssertTrue(PromptLibrary.template("review-zh-\(PromptLibrary.version).txt", vars: ["language": "简体中文"]).contains("简体中文"))
        for base in ["translate-zh", "translate-strict-zh", "translate-literal-zh"] {
            let name = "\(base)-\(PromptLibrary.version).txt"
            let text = PromptLibrary.raw(name)
            XCTAssertFalse(text.contains("{{"), "\(name) 不应含占位符")
            XCTAssertTrue(text.contains("中文"), "\(name) 应面向中文")
        }
    }

    func testTranslatorPromptsMatchResources() {
        XCTAssertEqual(LocalLLMTranslator.systemPrompt, PromptLibrary.raw("translate-zh-\(PromptLibrary.version).txt"))
        XCTAssertEqual(LocalLLMTranslator.strictPrompt, PromptLibrary.raw("translate-strict-zh-\(PromptLibrary.version).txt"))
        let en = LocalLLMTranslator.systemPrompt(target: "en")
        XCTAssertTrue(en.contains("英语"))
        XCTAssertFalse(en.contains("{{"))
        XCTAssertTrue(LocalLLMTranslator.strictPrompt(target: "en").contains("英语"))
        XCTAssertFalse(LocalLLMTranslator.strictPrompt(target: "en").contains("{{"))
        let review = LocalLLMTranslator.reviewSystemPrompt(target: "zh-Hans")
        XCTAssertFalse(review.contains("{{"))
        XCTAssertTrue(review.contains("中文"))
        XCTAssertTrue(LocalLLMTranslator.reviewSystemPrompt(target: "en").contains("英语"))
        // 语义锚点：旧硬编码提示词的关键约束必须仍在模板中
        XCTAssertTrue(LocalLLMTranslator.systemPrompt.contains("3:30"))
        XCTAssertTrue(LocalLLMTranslator.systemPrompt.contains("只输出译文"))
    }
}
