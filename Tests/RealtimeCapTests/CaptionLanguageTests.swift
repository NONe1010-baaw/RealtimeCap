import XCTest
import RTCore
import RTModel
import RTTranslation
import RTVerify

@MainActor
final class CaptionLanguageTests: XCTestCase {
    func testIntroductionsAndConjunctionsAreNotPartOfAName() {
        let people = PersonalNames.inSource("Email Alex and Maria.")
        XCTAssertEqual(people.names, ["Alex", "Maria"])
        XCTAssertTrue(people.input.contains(" and "))
        XCTAssertEqual(people.restore(people.input), "Email Alex and Maria.")
        XCTAssertNil(TranslationText.languageViolation(source: "Email Alex and Maria.",
                                                       target: "给 Alex 和 Maria 发邮件。", targetLocale: "zh-Hans"))
        XCTAssertNotNil(TranslationText.languageViolation(source: "Email Alex and Maria.",
                                                          target: "给 Alex and Maria 发邮件。", targetLocale: "zh-Hans"))
        XCTAssertEqual(PersonalNames.inSource("My name is Will.").names, ["Will"])
        XCTAssertEqual(PersonalNames.inSource("Have you met Dr. Emily Chen?").names, ["Emily Chen"])
        XCTAssertEqual(PersonalNames.inSource("请让张三和李四过来。").names, ["张三", "李四"])
        XCTAssertTrue(PersonalNames.inSource("Will you wait?").names.isEmpty)
    }

    func testNameMarkersCannotOverwriteExistingIdentifiers() {
        let text = "My name is Alice. Please use code ZX0."
        let mapping = PersonalNames.inSource(text)
        XCTAssertTrue(mapping.names.contains("Alice"))
        XCTAssertTrue(mapping.input.contains("ZX0"))
        XCTAssertEqual(mapping.restore(mapping.input), text)
        XCTAssertNil(mapping.restore("请使用 ZX0。"))
    }

    func testNamesRoundTripBeforeLanguageValidation() throws {
        let samples = [
            ("Ross, are you okay?", "Ross", "Ross，你还好吗？", "zh-Hans"),
            ("Alice, please wait.", "Alice", "Alice，请稍等。", "zh-Hans"),
            ("I'll call Bob tomorrow.", "Bob", "我明天给 Bob 打电话。", "zh-Hans"),
            ("张三，等一下。", "张三", "张三, wait a minute.", "en")
        ]
        for (source, name, translation, language) in samples {
            let mapping = PersonalNames.inSource(source)
            XCTAssertEqual(mapping.names, [name], source)
            XCTAssertFalse(mapping.onlyNames)
            XCTAssertFalse(mapping.input.contains(name))
            XCTAssertEqual(mapping.restore(mapping.input), source)
            XCTAssertEqual(mapping.restore(mapping.encoded(for: language), for: language), source)
            XCTAssertNil(mapping.restore("漏掉了姓名。"))
            XCTAssertNil(mapping.restore(mapping.input + mapping.input))
            XCTAssertNil(TranslationText.languageViolation(source: source, target: translation, targetLocale: language), source)
            let changed = translation.replacingOccurrences(of: name, with: "某人")
            XCTAssertNotNil(TranslationText.languageViolation(source: source, target: changed, targetLocale: language))
        }
    }

    func testNamesCannotBypassValidationOfTheRestOfTheSentence() {
        let question = "Ross, are you okay?"
        XCTAssertNil(TranslationText.languageViolation(source: "Alice!", target: "Alice!", targetLocale: "zh-Hans"))
        for word in ["Hello!", "Wait.", "Thank you.", "Maybe.", "May I help you?"] {
            XCTAssertFalse(PersonalNames.inSource(word).onlyNames, word)
            XCTAssertNotNil(TranslationText.languageViolation(source: word, target: word, targetLocale: "zh-Hans"))
        }
        XCTAssertNotNil(TranslationText.languageViolation(source: question, target: "Ross, are you 好吗？", targetLocale: "zh-Hans"))
        XCTAssertNotNil(TranslationText.languageViolation(source: question, target: "Ross，", targetLocale: "zh-Hans"))
        XCTAssertNotNil(TranslationText.languageViolation(source: question, target: "Rosslyn，你好吗？", targetLocale: "zh-Hans"))
        XCTAssertNotNil(ProcessReviewer.validateCorrection(source: question, original: "Ross，你还好吗？",
                                                           candidate: "罗斯，你还好吗？", targetLocale: "zh-Hans"))
    }

    func testPunctuationIsNotAWordOrNumberBoundary() {
        let text = "Dr. Smith paid 3.50. “Really?” Yes."
        let cut = CaptionBoundary.cut(text, limit: 80, confirmed: text.count)
        XCTAssertEqual(cut.map { String(text[..<$0]) }, "Dr. Smith paid 3.50.")
        let reply = "“Really?” Yes."
        let end = CaptionBoundary.cut(reply, limit: 80, confirmed: reply.count)
        XCTAssertEqual(end.map { String(reply[..<$0]) }, "“Really?”")
        let phrase = "Use the final report and check the totals"
        let parts = LocalLLMTranslator.splitForFinal(phrase, maxChars: 25)
        XCTAssertEqual(parts, ["Use the final report", "and check the totals"])
        XCTAssertEqual(LocalLLMTranslator.splitForFinal("two words together", maxChars: 9), ["two words", "together"])
        XCTAssertEqual(LocalLLMTranslator.previewSource("Make the translation more accurate", maxChars: 17), "more accurate")
    }
}
