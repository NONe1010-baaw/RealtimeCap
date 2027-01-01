import XCTest
import RTModel
import RTASR
import RTCore
import RTVerify
import RTTranslation
import RTPipeline
import RTStyle

/// HV-33《新老句分块与分句不准-根因分析与根治方案》B-5 契约测试：
/// 统一词法向量、sentenceKey/revision 句子事件、同句原位更新不覆盖、新句按 key 换行、
/// 验证层不拆句/不延后/不折叠/不截尾、超长多句不丢句。
@MainActor
final class SentenceSegmenterTests: XCTestCase {

    private func makeCoordinator() -> (PipelineCoordinator, UserDefaults, String) {
        TestSupport.bootstrapLog()
        let (defaults, suite) = TestSupport.makeDefaults()
        let settings = SettingsStore(defaults: defaults)
        settings.runMode = .transformer
        let coordinator = PipelineCoordinator(settings: settings,
                                              engine: TranslationEngine(),
                                              styleStore: TestSupport.makeStyleStore(),
                                              overlay: FakeOverlay(),
                                              speechOutput: SpeechOutput())
        coordinator.gate.processVerification.enabled = false
        return (coordinator, defaults, suite)
    }

    private func meta(seq: Int, revision: Int = 0, state: SentenceState,
                      start: Int, end: Int, epoch: Int = 0) -> UtteranceMeta {
        UtteranceMeta(streamEpoch: epoch, seq: seq, audioStartMs: start, audioEndMs: end,
                      isReplayCandidate: false, revision: revision, sentenceState: state,
                      boundaryReason: state == .stableFinal ? "punctuation_stable" : "")
    }

    private func send(_ c: PipelineCoordinator, _ text: String, _ m: UtteranceMeta) {
        let settled = m.sentenceState == .stableFinal
        let t = ASRResult(text: text, rangeStart: Double(m.audioStartMs) / 1000.0,
                          rangeEnd: Double(m.audioEndMs) / 1000.0,
                          finalizationTime: Double(m.audioEndMs) / 1000.0,
                          asrLatency: 0, isSettled: settled, utterance: m)
        c.handle(.result(t))
    }

    private func settleQueue(_ c: PipelineCoordinator) {
        // 终稿译文路径：原文占位只是草稿历史行，不注册 HistoryMark。
        var n = 0
        while !c.queue.pending.isEmpty && n < 12 {
            let p = c.queue.pending[0]
            c.queue.completePending(id: p.id, target: "译文", revision: p.sourceRevision, state: .translated)
            n += 1
        }
        c.queue.queueTick?.cancel()
    }

    // MARK: - 统一词法向量（与 Python 桥同表）

    func testLexiconVectorsMatchBridge() {
        XCTAssertEqual(ProcessVerifier.splitSentences("Mr. Smith will see you at 3:30.").count, 1)
        XCTAssertEqual(ProcessVerifier.splitSentences("The U.S. government said no. Next sentence.").count, 2)
        XCTAssertEqual(ProcessVerifier.splitSentences("3.14 is pi.").count, 1)
        XCTAssertEqual(ProcessVerifier.splitSentences("Hello... world.").count, 1)
        XCTAssertEqual(ProcessVerifier.splitSentences("He said, wait; I left.").count, 1)
        XCTAssertTrue(EndpointSplitter.endsSentence("Hello."))
        XCTAssertFalse(EndpointSplitter.endsSentence("Wait…"))
        XCTAssertFalse(EndpointSplitter.endsSentence("Mr."))
        XCTAssertFalse(EndpointSplitter.endsSentence("The U.S."))
        XCTAssertTrue(EndpointSplitter.endsSentence("Mr. Smith."))
    }

    // MARK: - B-1 身份契约

    func testUtteranceKeyIdentityIgnoresAudioRangeAndOverlapUsesIt() {
        let a = UtteranceKey(sessionID: "s", origin: nil, streamEpoch: 0,
                             audioStartMs: 1000, audioEndMs: 1400, seq: 7)
        let b = UtteranceKey(sessionID: "s", origin: nil, streamEpoch: 0,
                             audioStartMs: 1000, audioEndMs: 1900, seq: 7)
        let c = UtteranceKey(sessionID: "s", origin: nil, streamEpoch: 0,
                             audioStartMs: 2000, audioEndMs: 2400, seq: 8)
        XCTAssertEqual(a, b, "同一句 partial→final 音频变化仍是同一个句子实例")
        XCTAssertEqual(a.hashValue, b.hashValue)
        XCTAssertNotEqual(a, c)
        XCTAssertTrue(a.overlapsAudio(b))
        XCTAssertFalse(a.overlapsAudio(c))

        let meta = UtteranceMeta(streamEpoch: 2, seq: 9, audioStartMs: 100, audioEndMs: 400,
                                 revision: 3, sentenceState: .stableFinal,
                                 boundaryReason: "silence")
        let ev = meta.sentenceEvent(sessionID: "s", origin: .system, text: "Hi.")
        XCTAssertEqual(ev.key.streamEpoch, 2)
        XCTAssertEqual(ev.key.seq, 9)
        XCTAssertEqual(ev.revision, 3)
        XCTAssertEqual(ev.state, .stableFinal)
        XCTAssertEqual(ev.boundaryReason, "silence")
        XCTAssertEqual(ev.utteranceKey(sessionID: "s", origin: .system),
                       UtteranceKey(sessionID: "s", origin: .system, streamEpoch: 2,
                                    audioStartMs: 100, audioEndMs: 400, seq: 9))
    }

    // MARK: - 原始复现 1：0.5s 块 Let's. → Let the first day. 不得先定稿覆盖

    func testOriginalReproLetsNotFinalizedBeforeRewrite() {
        let (c, _, suite) = makeCoordinator()
        defer { c.queue.queueTick?.cancel(); TestSupport.cleanDefaults(suite) }

        send(c, "Let's.", meta(seq: 1, revision: 0, state: .provisional, start: 0, end: 200))
        XCTAssertTrue(c.stage.currentSource.isEmpty, "质量优先：provisional 不上屏占位")
        XCTAssertTrue(c.recorder.cues.isEmpty, "provisional 不得提前入历史")
        // 0.5s 块重复同文（still provisional / same key rev0）
        send(c, "Let's.", meta(seq: 1, revision: 0, state: .provisional, start: 0, end: 400))
        XCTAssertTrue(c.recorder.cues.isEmpty)

        send(c, "Let the first day.", meta(seq: 1, revision: 1, state: .provisional, start: 0, end: 600))
        XCTAssertTrue(c.stage.currentSource.isEmpty)
        XCTAssertTrue(c.recorder.cues.isEmpty)

        send(c, "Let the first day.", meta(seq: 1, revision: 1, state: .stableFinal, start: 0, end: 800))
        XCTAssertTrue(c.stage.currentSource.isEmpty, "声学 final 在译文就绪前不得先上屏")
        settleQueue(c)
        XCTAssertEqual(c.stage.currentSource, "Let the first day.")
        XCTAssertEqual(c.recorder.cues.count, 1)
        XCTAssertEqual(c.recorder.cues.first?.source, "Let the first day.")
        XCTAssertFalse(c.recorder.cues.contains(where: { $0.source == "Let's." }))
        XCTAssertEqual(c.recorder.cues.first?.historyMark?.source, "Let the first day.")
    }

    // MARK: - 原始复现 2：Our song is. → Our song is a win. 同句 revision 原位更新同一行/同一 mark

    func testOriginalReproSameSentenceRevisionUpdatesSameHistoryRow() {
        let (c, _, suite) = makeCoordinator()
        defer { c.queue.queueTick?.cancel(); TestSupport.cleanDefaults(suite) }

        send(c, "Our song is.", meta(seq: 1, revision: 0, state: .provisional, start: 0, end: 200))
        send(c, "Our song is.", meta(seq: 1, revision: 0, state: .stableFinal, start: 0, end: 300))
        settleQueue(c)
        XCTAssertEqual(c.recorder.cues.count, 1)
        let firstMark = c.recorder.cues.first?.historyMark?.id
        let firstRow = c.recorder.cues.first?.logRow
        XCTAssertNotNil(firstMark)

        // 同一 sentenceKey revision 1 改写为完整句；provisional 不上屏，stable_final 原位更新同一行/同一 mark
        send(c, "Our song is a win.", meta(seq: 1, revision: 1, state: .provisional, start: 0, end: 400))
        XCTAssertEqual(c.stage.currentSource, "Our song is.", "provisional 不得改写屏上已定稿原文")
        send(c, "Our song is a win.", meta(seq: 1, revision: 1, state: .stableFinal, start: 0, end: 600))
        XCTAssertEqual(c.stage.currentSource, "Our song is.", "修订译文就绪前保持旧终稿")
        if let p = c.queue.pending.first {
            c.queue.completePending(id: p.id, target: "我们的歌是一次胜利。", revision: p.sourceRevision, state: .translated)
        }
        settleQueue(c)

        XCTAssertEqual(c.recorder.cues.count, 1, "同句 revision 不得新开历史行")
        XCTAssertEqual(c.recorder.cues.first?.source, "Our song is a win.")
        XCTAssertEqual(c.stage.currentSource, "Our song is a win.")
        XCTAssertEqual(c.stage.currentTarget, "我们的歌是一次胜利。")
        XCTAssertEqual(c.recorder.cues.first?.historyMark?.id, firstMark)
        XCTAssertEqual(c.recorder.cues.first?.logRow, firstRow)
        XCTAssertEqual(c.admission.historyStore.mark(id: firstMark!)?.source, "Our song is a win.")
    }

    // MARK: - 新 sentenceKey 才换句（即使同文/短前缀也不按文本吞并）

    func testNewSentenceKeyStartsNewRowAndSameTextRepeatsAllowed() {
        let (c, _, suite) = makeCoordinator()
        defer { c.queue.queueTick?.cancel(); TestSupport.cleanDefaults(suite) }

        send(c, "Hello.", meta(seq: 1, state: .stableFinal, start: 0, end: 500))
        settleQueue(c)
        send(c, "Hello.", meta(seq: 2, state: .stableFinal, start: 1000, end: 1500))
        settleQueue(c)
        XCTAssertEqual(c.recorder.cues.filter { $0.source == "Hello." }.count, 2)
        let ids = c.recorder.cues.compactMap { $0.historyMark?.id }
        XCTAssertEqual(Set(ids).count, 2, "同文新句各自新 mark")
    }

    func testShortIncomingDifferentKeyIsNewSentenceNotMerged() {
        let (c, _, suite) = makeCoordinator()
        defer { c.queue.queueTick?.cancel(); TestSupport.cleanDefaults(suite) }

        send(c, "Hello everyone.", meta(seq: 1, state: .stableFinal, start: 0, end: 800))
        settleQueue(c)
        // 新句子 key，即使文本更短、与上句共享前缀，也必须换句（不能被文本相似度吞）
        send(c, "Hel", meta(seq: 2, state: .provisional, start: 1000, end: 1100))
        XCTAssertEqual(c.stage.currentSource, "Hello everyone.", "provisional 不得抢占/覆盖上一句终稿")
        XCTAssertTrue(c.stage.previousSource.isEmpty)
        send(c, "Hel", meta(seq: 2, state: .stableFinal, start: 1000, end: 1300))
        settleQueue(c)
        XCTAssertEqual(c.stage.currentSource, "Hel")
        XCTAssertEqual(c.stage.previousSource, "Hello everyone.")
        XCTAssertEqual(c.stage.currentUtteranceKey?.seq, 2)
    }

    // MARK: - B-4 验证层不篡改边界、不截尾

    func testGateProcessSegGateDoesNotSplitDeferOrFold() {
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        let gate = ProcessGateAdapter(engine: TranslationEngine())
        gate.settings = settings
        gate.stage = SubtitleStage(settings: settings, styleStore: TestSupport.makeStyleStore(), overlay: FakeOverlay())
        gate.queue = SentenceQueue(engine: gate.engine)
        gate.recorder = CueRecorder()
        gate.processVerification.enabled = true

        if case .pass = gate.processSegGate("Hello. Thank you.") {} else { XCTFail("正常多句不得被验证层拆句") }
        if case .pass = gate.processSegGate("go") {} else { XCTFail("短碎句不得被验证层延后") }
        if case .pass = gate.processSegGate("好的好的好的。") {} else { XCTFail("真实重复不得被验证层折叠") }
    }

    func testOversizedMultiSentenceFinalKeepsAllSentences() {
        let (c, _, suite) = makeCoordinator()
        defer { c.queue.queueTick?.cancel(); TestSupport.cleanDefaults(suite) }
        let text = (1...7).map { "第\($0)句。" }.joined()
        XCTAssertTrue(ProcessGateAdapter.isOversizedFinal(text))
        send(c, text, meta(seq: 1, state: .stableFinal, start: 0, end: 7000))
        settleQueue(c)
        XCTAssertEqual(c.recorder.cues.count, 7, "超长多句 final 不得截尾丢句")
        XCTAssertEqual(c.recorder.cues.first?.source, "第1句")
        XCTAssertEqual(c.recorder.cues.last?.source, "第7句")
        XCTAssertEqual(Set(c.recorder.cues.compactMap { $0.utteranceKey?.seq }.filter { $0 > 0 }).count, 7)
    }

    func testNormalLongSingleSentenceIsNotOversized() {
        let long = String(repeating: "这是一句正常的长单句", count: 25) + "。"
        XCTAssertGreaterThan(long.count, 200)
        XCTAssertFalse(ProcessGateAdapter.isOversizedFinal(long), "正常单句（有句末标点）不触发超长拆句")
    }
}
