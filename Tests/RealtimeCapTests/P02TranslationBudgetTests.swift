import XCTest
import RTModel
import RTTranslation

/// P0-2 回归：长预览限长、定稿分段、退化重复检测不误杀正常口语。
final class P02TranslationBudgetTests: XCTestCase {
    func testPreviewSourceCapsAt80AndKeepsRecentClause() {
        let long = String(repeating: "This is a long partial sentence that keeps growing, ", count: 8)
            + "and this is the last clause."
        let p = LocalLLMTranslator.previewSource(long)
        XCTAssertLessThanOrEqual(p.count, 80)
        XCTAssertTrue(long.hasSuffix(p))
        // 末尾带句号时优先取最近子句
        let s = "First part is done. Second part is still being spoken and is quite long right now, but ends with a question?"
        let q = LocalLLMTranslator.previewSource(s)
        XCTAssertLessThanOrEqual(q.count, 80)
        XCTAssertFalse(q.hasPrefix("First"), "应只翻译稳定最近子句")
    }

    func testSplitForFinalCovers70_120_300CharsWithoutLoss() {
        for n in [70, 120, 300] {
            let text = String(repeating: "word ", count: n / 5)
            let parts = LocalLLMTranslator.splitForFinal(text, maxChars: 120)
            XCTAssertFalse(parts.isEmpty)
            XCTAssertTrue(parts.allSatisfy { $0.count <= 120 }, "每段不得超 120 字")
            XCTAssertEqual(parts.joined().filter { !$0.isWhitespace }, text.filter { !$0.isWhitespace })
        }
    }

    func testDegenerateRepetitionCatchesLoopsButNotNormalSpeech() {
        XCTAssertNotNil(TranslationText.degenerateRepetition(source: "Hello", target: String(repeating: "我喜欢你", count: 5)))
        XCTAssertNotNil(TranslationText.degenerateRepetition(source: "I love you", target: "I love you I love you I love you"))
        XCTAssertNotNil(TranslationText.degenerateRepetition(source: "Hi", target: String(repeating: "哈", count: 20)))
        XCTAssertNil(TranslationText.degenerateRepetition(source: "I love you", target: "我爱你"))
        XCTAssertNil(TranslationText.degenerateRepetition(source: "I love you", target: "我爱你，真的。"))
        XCTAssertNil(TranslationText.degenerateRepetition(source: "No no no!", target: "不不不！"))
        XCTAssertNil(TranslationText.degenerateRepetition(source: "Ha ha ha!", target: "哈哈哈"))
        XCTAssertNotNil(TranslationText.degenerateRepetition(source: String(repeating: "a", count: 10),
                                                            target: String(repeating: "长", count: 400)))
    }
}
