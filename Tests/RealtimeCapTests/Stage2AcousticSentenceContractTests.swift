import XCTest
import Foundation
import RTCore
@testable import RTModel
@testable import RTTranslation
@testable import RTASR
@testable import RTVerify
@testable import RTUI
@testable import RTPipeline
@testable import RTStyle

@MainActor
final class Stage2AcousticSentenceContractTests: XCTestCase {

    private func makeCoordinator() -> (PipelineCoordinator, URL, String) {
        TestSupport.bootstrapLog()
        let (defaults, suite) = TestSupport.makeDefaults()
        let settings = SettingsStore(defaults: defaults)
        settings.sourceLocale = "en-US"
        settings.targetLocale = "zh-Hans"
        let c = PipelineCoordinator(settings: settings, engine: TranslationEngine(),
                                    styleStore: TestSupport.makeStyleStore(),
                                    overlay: FakeOverlay(), speechOutput: SpeechOutput())
        c.gate.processVerification.enabled = false
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("rtcap-stage2-\(UUID().uuidString).txt")
        let log = SubtitleLog.testing(url: url)
        log.beginSession()
        c.recorder.subLog = log
        return (c, url, suite)
    }

    private func cleanup(_ c: PipelineCoordinator, _ url: URL, _ suite: String) {
        c.queue.queueTick?.cancel()
        c.stage.holdTask?.cancel()
        try? FileManager.default.removeItem(at: url)
        TestSupport.cleanDefaults(suite)
    }

    // MARK: - 根因：App 不得按标点二次拆条（桥端声学整句是唯一权威）

    func testAcousticSilenceFinalWithFiveSentencesIsNotResplitByPunctuation() {
        let text = "Maybe. Wait a minute! You're not a real date tonight. He finally asked you out. Yes."
        XCTAssertTrue(ProcessGateAdapter.isOversizedFinal(text), "旧规则会把这 5 句按标点拆开")
        XCTAssertFalse(ProcessGateAdapter.shouldSplitOversizedFinal(
            text, sentenceState: .stableFinal, boundaryReason: "silence"),
            "桥端 silence 定稿的声学整句必须原样保留，不得在 App 层重新碎句")

        let (c, url, suite) = makeCoordinator()
        defer { cleanup(c, url, suite) }
        let meta = UtteranceMeta(streamEpoch: 1, seq: 1, audioStartMs: 0, audioEndMs: 7200,
                                 isReplayCandidate: false, revision: 2, sentenceState: .stableFinal,
                                 boundaryReason: "silence", decodeId: 9, stableText: text,
                                 voicedMs: 6500, speechProbability: 0.92, tailComplete: true)
        let result = ASRResult(text: text, rangeStart: 0, rangeEnd: 7.2,
                               finalizationTime: 7.2, asrLatency: 0, isSettled: true, utterance: meta)
        c.handle(.result(result))
        XCTAssertEqual(c.queue.pending.count, 1, "整段只能入队一条，不能按标点拆成 5 条")
        XCTAssertEqual(c.queue.pending.first?.source, text)
    }

    func testAcousticMaxDurationEofAndAudioGapAreNotResplit() {
        let long = "First sentence here. Second sentence here. Third sentence here. Fourth sentence here. Fifth sentence here."
        for reason in ["max_duration", "eof", "audio_gap"] {
            XCTAssertFalse(ProcessGateAdapter.shouldSplitOversizedFinal(
                long, sentenceState: .stableFinal, boundaryReason: reason),
                "声学定稿原因 \(reason) 不得被 App 二次拆句")
        }
    }

    func testLegacyBackendFinalAndMissingMetaStillUseOversizedProtection() {
        let long = "First sentence here. Second sentence here. Third sentence here. Fourth sentence here. Fifth sentence here."
        XCTAssertTrue(ProcessGateAdapter.shouldSplitOversizedFinal(
            long, sentenceState: .stableFinal, boundaryReason: "backend_final"),
            "旧后端一次吐多句仍须超长保护（回归）")
        XCTAssertTrue(ProcessGateAdapter.shouldSplitOversizedFinal(
            long, sentenceState: nil, boundaryReason: nil),
            "无句子元数据的事件仍须超长保护（回归）")
        // 正常单句/两句短句在任何路径都不应触发超长拆
        XCTAssertFalse(ProcessGateAdapter.shouldSplitOversizedFinal(
            "I teach chemistry.", sentenceState: nil, boundaryReason: nil))
        XCTAssertFalse(ProcessGateAdapter.shouldSplitOversizedFinal(
            "Good morning everyone. Let's review the budget.", sentenceState: nil, boundaryReason: nil))
    }

    // MARK: - 实时阅读分段与声学历史独立

    func testProvisionalPunctuationRewriteNeverTouchesDisplayedFinal() {
        let (c, url, suite) = makeCoordinator()
        defer { cleanup(c, url, suite) }
        // 屏上先有一条已定稿双语字幕
        let prevMeta = UtteranceMeta(streamEpoch: 1, seq: 2, audioStartMs: 0, audioEndMs: 800,
                                     isReplayCandidate: false, revision: 1, sentenceState: .stableFinal,
                                     boundaryReason: "silence", decodeId: 2, stableText: "Previous.",
                                     voicedMs: 700, speechProbability: 0.9, tailComplete: true)
        c.handle(.result(ASRResult(text: "Previous.", rangeStart: 0, rangeEnd: 0.8,
                                   finalizationTime: 0.8, asrLatency: 0, isSettled: true, utterance: prevMeta)))
        let prevID = c.queue.pending.first!.id
        c.queue.completePending(id: prevID, target: "上一句。", revision: 1)
        XCTAssertEqual(c.stage.currentSource, "Previous.")
        XCTAssertEqual(c.stage.currentTarget, "上一句。")

        let meta = UtteranceMeta(streamEpoch: 1, seq: 3, audioStartMs: 1200, audioEndMs: 2400,
                                 isReplayCandidate: false, revision: 2, sentenceState: .provisional,
                                 boundaryReason: "", decodeId: 4, stableText: "We were on a break",
                                 voicedMs: 1000, speechProbability: 0.9, tailComplete: true)
        let result = ASRResult(text: "We were on a break, remember?", rangeStart: 1.2, rangeEnd: 2.4,
                               finalizationTime: 2.4, asrLatency: 0, isSettled: false, utterance: meta)
        c.handle(.result(result))
        XCTAssertEqual(c.stage.currentSource, "Previous.", "provisional 不得改写屏上已定稿原文")
        XCTAssertEqual(c.stage.currentTarget, "上一句。", "provisional 不得把译文位清空/占位")
        XCTAssertFalse(c.stage.targetIsProvisional)
        XCTAssertTrue(c.queue.pending.isEmpty, "provisional 不得进入定稿队列")
        XCTAssertEqual(c.stage.liveCaption.source, result.text)
        XCTAssertEqual(c.stage.liveCaption.previousTarget, "上一句。")
        XCTAssertEqual(c.recorder.cues.count, 1)

        // 同 key 声学定稿交给历史队列，不新增阅读条
        let finalMeta = UtteranceMeta(streamEpoch: 1, seq: 3, audioStartMs: 1200, audioEndMs: 3000,
                                      isReplayCandidate: false, revision: 3, sentenceState: .stableFinal,
                                      boundaryReason: "silence", decodeId: 5,
                                      stableText: "We were on a break, remember?",
                                      voicedMs: 1600, speechProbability: 0.92, tailComplete: true)
        c.handle(.result(ASRResult(text: "We were on a break, remember?", rangeStart: 1.2, rangeEnd: 3.0,
                                   finalizationTime: 3.0, asrLatency: 0, isSettled: true, utterance: finalMeta)))
        XCTAssertEqual(c.queue.pending.map(\.source), ["We were on a break, remember?"])
        XCTAssertEqual(c.stage.currentSource, "Previous.", "final 在译文就绪前不得先上屏")
        c.queue.completePending(id: c.queue.pending.first!.id, target: "我们休息一下，还记得吗？", revision: 1)
        XCTAssertEqual(c.stage.previousSource, "Previous.")
        XCTAssertEqual(c.stage.previousTarget, "上一句。")
        XCTAssertEqual(c.stage.currentSource, "We were on a break, remember?")
        XCTAssertEqual(c.stage.currentTarget, "我们休息一下，还记得吗？")
        XCTAssertFalse(c.stage.targetIsProvisional)
    }
}
