import XCTest
import RTModel
import RTPipeline

@MainActor
final class EndpointSplitterTests: XCTestCase {

    func testEndsSentencePunctuationSet() {
        // 现行实现的句末标点集合：。！？!?…（不含半角句点 "."）
        XCTAssertTrue(EndpointSplitter.endsSentence("Hello.")) // HV-33 统一词法：英文句点算句末
        XCTAssertTrue(EndpointSplitter.endsSentence("Hello!"))
        XCTAssertTrue(EndpointSplitter.endsSentence("Hello?"))
        XCTAssertTrue(EndpointSplitter.endsSentence("你好？"))
        XCTAssertTrue(EndpointSplitter.endsSentence("完成。"))
        XCTAssertFalse(EndpointSplitter.endsSentence("Wait…")) // HV-33：省略号不直接切句
        XCTAssertTrue(EndpointSplitter.endsSentence("  Hello!  "))
        XCTAssertFalse(EndpointSplitter.endsSentence("Hello"))
        XCTAssertFalse(EndpointSplitter.endsSentence("Hello, world"))
        XCTAssertFalse(EndpointSplitter.endsSentence(""))
        XCTAssertFalse(EndpointSplitter.endsSentence("   "))
    }

    func testSentenceSilenceByASRPlan() {
        XCTAssertEqual(EndpointSplitter.sentenceSilence(for: .none), 1.2)
        XCTAssertEqual(EndpointSplitter.sentenceSilence(for: .fallback(.system)), 1.2)
        XCTAssertEqual(EndpointSplitter.sentenceSilence(for: .fallback(.senseVoice)), 1.2)
        // 0.6B: chunkSec 0.5 + 0.6 = 1.1 → 下限 1.2
        XCTAssertEqual(EndpointSplitter.sentenceSilence(for: .transformer(.qwen3_0_6b)), 1.2)
        // 1.7B: chunkSec 1.0 + 0.6 = 1.6
        XCTAssertEqual(EndpointSplitter.sentenceSilence(for: .transformer(.qwen3_1_7b)), 1.6)
    }

    func testEvaluateQuietThresholdUsesShorterThresholdWhenEnded() {
        let ended = EndpointSplitter.evaluate(
            now: 10, lastResultAt: 7.9, cueStartedAt: 0,
            currentTarget: "Hello!", plan: .fallback(.system))
        XCTAssertTrue(ended.ended)
        XCTAssertEqual(ended.quiet, 2.1, accuracy: 1e-9)
        XCTAssertEqual(ended.threshold, 1.2, accuracy: 1e-9)
        XCTAssertTrue(ended.silent)
        XCTAssertFalse(ended.tooLong)

        // 未落在句末标点：阈值回到 2.2s；严格大于才 silent
        let notEndedAtBoundary = EndpointSplitter.evaluate(
            now: 10, lastResultAt: 7.8, cueStartedAt: 0,
            currentTarget: "Hello", plan: .fallback(.system))
        XCTAssertFalse(notEndedAtBoundary.ended)
        XCTAssertEqual(notEndedAtBoundary.quiet, 2.2, accuracy: 1e-9)
        XCTAssertEqual(notEndedAtBoundary.threshold, 2.2, accuracy: 1e-9)
        XCTAssertFalse(notEndedAtBoundary.silent)

        let notEndedPast = EndpointSplitter.evaluate(
            now: 10, lastResultAt: 7.7, cueStartedAt: 0,
            currentTarget: "Hello", plan: .fallback(.system))
        XCTAssertTrue(notEndedPast.silent)
    }

    func testEvaluateTransformerThreshold() {
        let quiet = EndpointSplitter.evaluate(
            now: 5, lastResultAt: 3.4, cueStartedAt: 0,
            currentTarget: "Done!", plan: .transformer(.qwen3_1_7b))
        XCTAssertTrue(quiet.ended)
        XCTAssertEqual(quiet.threshold, 1.6, accuracy: 1e-9)
        XCTAssertFalse(quiet.silent) // 1.6 不大于 1.6

        let silent = EndpointSplitter.evaluate(
            now: 5, lastResultAt: 3.3, cueStartedAt: 0,
            currentTarget: "Done!", plan: .transformer(.qwen3_1_7b))
        XCTAssertTrue(silent.silent)
    }

    func testEvaluateMaxCueAgeBoundary() {
        let atLimit = EndpointSplitter.evaluate(
            now: 14, lastResultAt: 13, cueStartedAt: 0,
            currentTarget: "Hello", plan: .none)
        XCTAssertFalse(atLimit.tooLong)

        let overLimit = EndpointSplitter.evaluate(
            now: 14.01, lastResultAt: 13, cueStartedAt: 0,
            currentTarget: "Hello", plan: .none)
        XCTAssertTrue(overLimit.tooLong)

        let fresh = EndpointSplitter.evaluate(
            now: 20, lastResultAt: 19, cueStartedAt: 10,
            currentTarget: "Hi", plan: .none)
        XCTAssertFalse(fresh.tooLong)
    }

    func testTimerLifecycle() {
        let splitter = EndpointSplitter()
        defer { splitter.stopTimer() }
        XCTAssertNil(splitter.endpointTimer)
        splitter.startTimer()
        XCTAssertNotNil(splitter.endpointTimer)
        XCTAssertTrue(splitter.endpointTimer?.isValid ?? false)
        splitter.startTimer() // 重复启动替换旧 timer，不泄漏多个
        XCTAssertNotNil(splitter.endpointTimer)
        splitter.stopTimer()
        XCTAssertNil(splitter.endpointTimer)
    }
}