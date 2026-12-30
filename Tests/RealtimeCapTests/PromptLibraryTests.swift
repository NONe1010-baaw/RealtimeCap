import XCTest
@testable import RTModel
@testable import RTTranslation

final class PromptLibraryTests: XCTestCase {
    func testVersionAndParams() {
        XCTAssertEqual(PromptLibrary.version, "v1")
        let p = PromptLibrary.params
        XCTAssertEqual(p.version, "v1")
        XCTAssertEqual(p.defaultModels.translation, "qwen3.5-0.8b")
        XCTAssertEqual(p.defaultModels.review, "qwen3.5-4b-official")
        XCTAssertEqual(p.translation.temperature, 0.2, accuracy: 0.0001)
        XCTAssertEqual(p.translation.maxTokens, 96)
        XCTAssertEqual(p.translation.timeoutSeconds, 30, accuracy: 0.0001)
        XCTAssertEqual(p.strictRetry.maxTokens(forTextLength: 10), 96)
        XCTAssertEqual(p.strictRetry.maxTokens(forTextLength: 100), 256)
        XCTAssertEqual(p.review.maxTokens(forTextLength: 1), 120)
        XCTAssertEqual(p.review.maxTokens(forTextLength: 500), 320)
    }

    func testAllTemplatesExistAndResolvePlaceholders() {
        for name in ["translate-zh-v1.txt", "translate-strict-zh-v1.txt", "translate-zh-other-v1.txt",
                     "translate-other-v1.txt", "translate-strict-other-v1.txt", "review-zh-v1.txt",
                     "review-other-v1.txt"] {
            let raw = PromptLibrary.raw(name)
            XCTAssertFalse(raw.isEmpty)
        }
        let vars = ["language": "英语", "numberRule": "数字原样保留", "base": "基础提示词 中文"]
        for name in ["translate-zh-other-v1.txt", "translate-other-v1.txt",
                     "translate-strict-other-v1.txt", "review-other-v1.txt", "review-zh-v1.txt"] {
            let text = PromptLibrary.template(name, vars: vars)
            XCTAssertFalse(text.contains("{{"), "\(name) 替换后残留占位符")
        }
        XCTAssertTrue(PromptLibrary.template("review-zh-v1.txt", vars: ["language": "简体中文"]).contains("简体中文"))
        for name in ["translate-zh-v1.txt", "translate-strict-zh-v1.txt"] {
            let text = PromptLibrary.raw(name)
            XCTAssertFalse(text.contains("{{"), "\(name) 不应含占位符")
            XCTAssertTrue(text.contains("中文"), "\(name) 应面向中文")
        }
    }

    func testTranslatorPromptsMatchResources() {
        XCTAssertEqual(LocalLLMTranslator.systemPrompt, PromptLibrary.raw("translate-zh-v1.txt"))
        XCTAssertEqual(LocalLLMTranslator.strictPrompt, PromptLibrary.raw("translate-strict-zh-v1.txt"))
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
