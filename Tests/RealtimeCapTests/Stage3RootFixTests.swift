import XCTest
import Foundation
@testable import RTModel
@testable import RTVerify

@MainActor
final class Stage3RootFixTests: XCTestCase {

    func testChineseTranslationAllowsProperNounsBrandsAndAcronymsButRejectsResidue() {
        let allowed: [(String, String)] = [
            ("Meet Ross at Central Perk.", "在 Central Perk 见 Ross。"),
            ("I bought an iPhone.", "我买了 iPhone。"),
            ("OK, see you at 3:30.", "OK，3:30 见。"),
            ("She works in AI.", "她从事 AI 工作。"),
            ("The Wi-Fi is down.", "Wi-Fi 断了。"),
            ("Take vitamin C.", "服用维生素 C。"),
            ("Seat A is available.", "A 座可用。"),
        ]
        for (src, tgt) in allowed {
            XCTAssertNil(TranslationText.languageViolation(source: src, target: tgt, targetLocale: "zh-Hans"),
                         "\(src) → \(tgt) 不应被误判为夹杂原文语言")
            XCTAssertTrue(TranslationText.isUsableTranslation(source: src, target: tgt, targetLocale: "zh-Hans"))
        }
        let rejected: [(String, String)] = [
            ("I really like this movie.", "我真的很喜欢 this movie。"),
            ("Maybe I can go.", "Maybe 我可以去。"),
            ("The plan is good.", "The plan 很好。"),
            ("Hello, how are you?", "Hello，你好吗？"),
            ("I am a student.", "我是 a 学生。"),
            ("I.", "I 是。"),
            ("She bought a new laptop.", "她买了新 laptop。"),
            ("Good morning.", "Good 早上好。"),
            ("Laughter.", "こんにちは，你好。"),
        ]
        for (src, tgt) in rejected {
            let why = TranslationText.languageViolation(source: src, target: tgt, targetLocale: "zh-Hans")
            XCTAssertNotNil(why, "\(src) → \(tgt) 应判为夹杂原文语言")
            XCTAssertFalse(TranslationText.isUsableTranslation(source: src, target: tgt, targetLocale: "zh-Hans"))
        }
    }

    private func runOneReview(source: String, original: String, reply: String,
                              small: Bool) async -> (passed: Int, adopted: Int, fixed: String?) {
        let r = ProcessReviewer()
        let passed = ReviewProbeCounter()
        let adopted = ReviewProbeCounter()
        var fixedOut: String?
        var now = 100.0
        r.canRun = { true }
        r.isTranslatorBusy = { false }
        r.isASRBusy = { false }
        r.isPressureHigh = { false }
        r.isStillRelevant = { _ in true }
        r.modelIsSmall = { small }
        r.now = { now }
        r.onPass = { _, _ in passed.inc() }
        r.onAdopt = { _, fixed, _ in adopted.inc(); fixedOut = fixed }
        r.invoke = { _, _, _ in (reply, 1) }
        r.consider(.init(source: source, translation: original, sentenceID: 1, revision: 1,
                         ruleFlagged: false, index: 1, forceReview: true))
        for _ in 0..<80 where passed.n + adopted.n == 0 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        now = 101
        return (passed.n, adopted.n, fixedOut)
    }

    func testSmallReviewerOnlyAdoptsHardContractFixesNotStyleRewrites() async {
        let trainSrc = "The train leaves in five minutes so please hurry up."
        let trainOrig = "火车将在五分钟后发车，请抓紧。"
        XCTAssertEqual(ProcessVerifier.verifyFinalTranslation(source: trainSrc, translation: trainOrig,
                                                              targetLocale: "zh-Hans"), .ok)
        let styleOnly = await runOneReview(source: trainSrc, original: trainOrig,
                                           reply: "FIX: 火车将于五分钟后出发，请速发。", small: true)
        XCTAssertEqual(styleOnly.adopted, 0, "0.8B 自查在原译文已过硬契约时不得做风格改写")
        XCTAssertEqual(styleOnly.passed, 1)

        let meetingSrc = "The meeting starts at 3:30 tomorrow afternoon."
        let meetingOrig = "会议明天下午开始。"
        XCTAssertNotEqual(ProcessVerifier.verifyFinalTranslation(source: meetingSrc, translation: meetingOrig,
                                                                 targetLocale: "zh-Hans"), .ok)
        let hardFix = await runOneReview(source: meetingSrc, original: meetingOrig,
                                         reply: "FIX: 会议明天下午 3:30 开始。", small: true)
        XCTAssertEqual(hardFix.adopted, 1, "原译文缺失数字时 0.8B 自查修正应被采纳")
        XCTAssertEqual(hardFix.fixed, "会议明天下午 3:30 开始。")
    }

    func testInterruptForTranslationRequeuesActiveInsteadOfDroppingQueue() async {
        let r = ProcessReviewer()
        let passed = ReviewProbeCounter()
        let calls = ReviewProbeCounter()
        r.canRun = { true }
        r.isTranslatorBusy = { false }
        r.isASRBusy = { false }
        r.isPressureHigh = { false }
        r.isStillRelevant = { _ in true }
        r.modelIsSmall = { false }
        r.now = { 100 }
        r.onPass = { _, _ in passed.inc() }
        r.invoke = { _, _, _ in
            calls.inc()
            try? await Task.sleep(nanoseconds: 60_000_000)
            return ("OK", 60)
        }
        for i in 1...3 {
            r.consider(.init(source: "Meeting starts at 3:30.", translation: "会议 3:30 开始。",
                             sentenceID: i, revision: 1, ruleFlagged: false, index: i,
                             forceReview: true))
        }
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(calls.n, 1)
        r.interruptActiveForTranslation(reason: "定稿翻译开始")
        for _ in 0..<120 where passed.n < 3 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(passed.n, 3, "被打断的当前复核必须重排，队列里的 3 条都要完成")
        XCTAssertGreaterThanOrEqual(calls.n, 4, "被打断那一条应被重新调用，而不是丢失")
    }
}
