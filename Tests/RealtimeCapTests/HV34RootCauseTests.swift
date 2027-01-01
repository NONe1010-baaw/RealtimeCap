import XCTest
import RTModel
import RTASR
import RTCore
import RTVerify
import RTTranslation
import RTPipeline
import RTStyle

/// HV-34《根因分析报告-识别率低与The幻觉-20261229》验收测试：
/// 解码契约/声学证据/句子终态/App 准入（provisional 不入历史、语言短文本不再豁免、统计指标）。
@MainActor
final class HV34RootCauseTests: XCTestCase {

    private func makeCoordinator(verificationEnabled: Bool = true)
        -> (PipelineCoordinator, SpeechOutput, UserDefaults, String) {
        TestSupport.bootstrapLog()
        let (defaults, suite) = TestSupport.makeDefaults()
        let settings = SettingsStore(defaults: defaults)
        settings.runMode = .transformer
        let speech = SpeechOutput()
        let c = PipelineCoordinator(settings: settings,
                                    engine: TranslationEngine(),
                                    styleStore: TestSupport.makeStyleStore(),
                                    overlay: FakeOverlay(),
                                    speechOutput: speech)
        c.gate.processVerification.enabled = verificationEnabled
        return (c, speech, defaults, suite)
    }

    private func meta(seq: Int, revision: Int = 0, state: SentenceState,
                      start: Int, end: Int, epoch: Int = 0,
                      voiced: Int = 800, prob: Double = 1.0) -> UtteranceMeta {
        UtteranceMeta(streamEpoch: epoch, seq: seq, audioStartMs: start, audioEndMs: end,
                      isReplayCandidate: false, revision: revision, sentenceState: state,
                      boundaryReason: state == .stableFinal ? "punctuation_stable" : "",
                      decodeId: revision + 1, stableText: state == .stableFinal ? "yes" : "",
                      voicedMs: voiced, speechProbability: prob)
    }

    private func send(_ c: PipelineCoordinator, _ text: String, _ m: UtteranceMeta) {
        let t = ASRResult(text: text,
                          rangeStart: Double(m.audioStartMs) / 1000.0,
                          rangeEnd: Double(m.audioEndMs) / 1000.0,
                          finalizationTime: Double(m.audioEndMs) / 1000.0,
                          asrLatency: 0,
                          isSettled: m.sentenceState == .stableFinal,
                          utterance: m)
        c.handle(.result(t))
    }

    private func settleQueue(_ c: PipelineCoordinator) {
        var n = 0
        while !c.queue.pending.isEmpty && n < 16 {
            c.queue.pending[0].settledAt = RuntimeClock.now() - 10
            c.queue.advanceQueue()
            n += 1
        }
        c.queue.queueTick?.cancel()
    }

    // MARK: - 质量优先：provisional 不上屏、不入历史/不拿 mark/不补念
    func testProvisionalNeverEntersHistoryOrGetsMarkWhenPushedByNewKey() {
        let (c, speech, _, suite) = makeCoordinator()
        defer { c.queue.queueTick?.cancel(); TestSupport.cleanDefaults(suite) }

        send(c, "The.", meta(seq: 1, revision: 0, state: .provisional, start: 0, end: 300, voiced: 500))
        XCTAssertTrue(c.stage.currentSource.isEmpty, "provisional 不得上屏占位")
        XCTAssertTrue(c.recorder.cues.isEmpty, "provisional 不得写历史")
        XCTAssertTrue(c.historyMarks.entries.isEmpty, "provisional 不得注册 HistoryMark")
        XCTAssertEqual(speech.spokenCount, 0)

        // 新 sentenceKey 的 provisional 同样只作发声信号，不写屏/不写历史
        send(c, "This is a test.", meta(seq: 2, revision: 0, state: .provisional,
                                        start: 400, end: 700, voiced: 900))
        XCTAssertTrue(c.stage.currentSource.isEmpty)
        XCTAssertTrue(c.recorder.cues.isEmpty, "provisional 不得入历史")
        XCTAssertTrue(c.historyMarks.entries.isEmpty)
        XCTAssertEqual(speech.spokenCount, 0, "provisional 不得触发定稿补念")
        XCTAssertFalse(c.historyMarks.entries.contains(where: { $0.source.contains("The.") }))

        // 同 key 到 stable_final 才入队；译文终稿到达后才原子上屏并注册 mark
        send(c, "This is a test.", meta(seq: 2, revision: 1, state: .stableFinal,
                                        start: 400, end: 900, voiced: 1200))
        XCTAssertEqual(c.queue.pending.map(\.source), ["This is a test."], "stable_final 只入队，不直接写屏")
        XCTAssertTrue(c.stage.currentSource.isEmpty, "译文就绪前不得先上屏空译文")
        if let p = c.queue.pending.first {
            c.queue.completePending(id: p.id, target: "这是一个测试。", revision: p.sourceRevision, state: .translated)
        }
        settleQueue(c)
        XCTAssertEqual(c.stage.currentSource, "This is a test.")
        XCTAssertEqual(c.stage.currentTarget, "这是一个测试。")
        XCTAssertEqual(c.recorder.cues.count, 1)
        XCTAssertEqual(c.recorder.cues.first?.source, "This is a test.")
        XCTAssertEqual(c.historyMarks.entries.count, 1)
        XCTAssertEqual(c.historyMarks.entries.first?.source, "This is a test.")
        XCTAssertFalse(c.historyMarks.entries.contains(where: { $0.source == "The." }))
    }

    func testQueueNeverAcceptsProvisionalEvenIfCalledDirectly() {
        let (c, _, _, suite) = makeCoordinator()
        defer { c.queue.queueTick?.cancel(); TestSupport.cleanDefaults(suite) }
        let key = UtteranceKey(sessionID: "s", origin: nil, streamEpoch: 0,
                               audioStartMs: 0, audioEndMs: 400, seq: 9)
        c.queue.enqueueSettled("The.", utteranceKey: key,
                               voicedMs: 500, stableDecodeEvidence: false,
                               speechProbability: 0.0, sentenceState: .provisional)
        XCTAssertTrue(c.queue.pending.isEmpty, "provisional 绝不能进入定稿队列")
        XCTAssertTrue(c.recorder.cues.isEmpty)
        XCTAssertTrue(c.historyMarks.entries.isEmpty)
    }

    /// 回归（verify-queue 失败）：已定稿上屏的句子被下一句 pushCurrentUp 顶行时，
    /// 不得再用 final:false 写一条草稿历史行/重复 cue。
    func testPushingCommittedSentenceDoesNotAppendDraftHistoryOrDuplicateCue() {
        let (c, _, _, suite) = makeCoordinator(verificationEnabled: false)
        defer { c.queue.queueTick?.cancel(); TestSupport.cleanDefaults(suite) }

        func enqueueAndComplete(_ text: String, seq: Int, target: String) {
            let key = UtteranceKey(sessionID: "s", origin: nil, streamEpoch: 0,
                                   audioStartMs: seq * 1000, audioEndMs: seq * 1000 + 800, seq: seq)
            c.queue.enqueueSettled(text, translate: false, utteranceKey: key)
            if let p = c.queue.pending.first(where: { $0.source == text }) {
                c.queue.completePending(id: p.id, target: target, revision: p.sourceRevision, state: .translated)
            }
            settleQueue(c)
        }

        enqueueAndComplete("First sentence.", seq: 1, target: "第一句。")
        XCTAssertEqual(c.recorder.cues.map(\.source), ["First sentence."])
        XCTAssertEqual(c.recorder.cues.map(\.isFinal), [true])
        XCTAssertEqual(c.historyMarks.entries.count, 1)

        enqueueAndComplete("Second sentence.", seq: 2, target: "第二句。")
        XCTAssertEqual(c.recorder.cues.map(\.source), ["First sentence.", "Second sentence."],
                       "顶行不得为上一句追加重复 cue/草稿历史行")
        XCTAssertEqual(c.recorder.cues.map(\.isFinal), [true, true])
        XCTAssertEqual(c.historyMarks.entries.count, 2)
        XCTAssertEqual(c.stage.previousSource, "First sentence.")
    }

    func testPipelineRejectsPunctuationOnlyAndRecordsMetrics() {
        let (c, _, _, suite) = makeCoordinator()
        defer { c.queue.queueTick?.cancel(); TestSupport.cleanDefaults(suite) }
        c.gate.processVerification.resetForProbe()
        // "." 是纯标点串：识别准入直接拒绝，不进屏/历史
        send(c, ".", meta(seq: 1, state: .provisional, start: 0, end: 200, voiced: 300))
        XCTAssertEqual(c.stage.currentSource, "")
        XCTAssertGreaterThanOrEqual(c.gate.processVerification.rejectedRecognitionCount, 1)
        XCTAssertEqual(c.gate.processVerification.provisionalCount, 0)

        // 正常 provisional/stable_final 统计与语音证据
        send(c, "Yes.", meta(seq: 2, revision: 0, state: .provisional,
                             start: 300, end: 500, voiced: 500))
        XCTAssertEqual(c.gate.processVerification.provisionalCount, 1)
        XCTAssertEqual(c.gate.processVerification.voicedEvidenceCount, 1)
        XCTAssertEqual(c.gate.processVerification.totalVoicedMs, 500)
        send(c, "Yes.", meta(seq: 2, revision: 1, state: .stableFinal,
                             start: 300, end: 700, voiced: 800))
        settleQueue(c)
        XCTAssertEqual(c.gate.processVerification.stableFinalCount, 1)
        XCTAssertEqual(c.gate.processVerification.voicedEvidenceCount, 2)
        XCTAssertEqual(c.gate.processVerification.totalVoicedMs, 1300)
        let line = c.gate.processVerification.metricsLine
        XCTAssertTrue(line.contains("provisional=1"))
        XCTAssertTrue(line.contains("stable_final=1"))
        XCTAssertTrue(line.contains("rejected_recognition=1"))
        XCTAssertTrue(line.contains("voiced_evidence=2"))
        XCTAssertTrue(line.contains("voiced_ms_total=1300"))
        XCTAssertTrue(line.contains("speech_probability="))
    }

    func testSameKeyOneHistoryRowAndDifferentKeySameTextSeparateRowsWithEvidence() {
        let (c, _, _, suite) = makeCoordinator()
        defer { c.queue.queueTick?.cancel(); TestSupport.cleanDefaults(suite) }

        send(c, "Yes.", meta(seq: 1, revision: 0, state: .provisional,
                             start: 0, end: 300, voiced: 400))
        send(c, "Yes.", meta(seq: 1, revision: 1, state: .stableFinal,
                             start: 0, end: 500, voiced: 600))
        if let p = c.queue.pending.first {
            c.queue.completePending(id: p.id, target: "是的。", revision: p.sourceRevision, state: .translated)
        }
        settleQueue(c)
        XCTAssertEqual(c.recorder.cues.filter { $0.source == "Yes." }.count, 1)
        let id1 = c.recorder.cues.first?.historyMark?.id

        // 同 sentenceKey 重复 stable_final 不得多开一行/多拿 mark
        send(c, "Yes.", meta(seq: 1, revision: 2, state: .stableFinal,
                             start: 0, end: 600, voiced: 700))
        settleQueue(c)
        XCTAssertEqual(c.recorder.cues.filter { $0.source == "Yes." }.count, 1)
        XCTAssertEqual(c.recorder.cues.first?.historyMark?.id, id1)

        // 不同 sentenceKey 同文各自成行、各自新 mark
        send(c, "Yes.", meta(seq: 2, revision: 0, state: .stableFinal,
                             start: 700, end: 1000, voiced: 600))
        if let p = c.queue.pending.first {
            c.queue.completePending(id: p.id, target: "是的。", revision: p.sourceRevision, state: .translated)
        }
        settleQueue(c)
        let cues = c.recorder.cues.filter { $0.source == "Yes." }
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(Set(cues.compactMap { $0.historyMark?.id }).count, 2)
    }

    // MARK: - §4.4 独立识别质量准入
    func testVerifyRecognitionRejectsPunctuationLowVoiceMissingDecodeEvidence() {
        for bad in [".", "。", "...", "!!!"] {
            let v = ProcessVerifier.verifyRecognition(bad, locale: "en-US")
            if case .reject = v.action {} else { XCTFail("纯标点串 \(bad) 必须 reject") }
        }
        // 有效文字 + 200ms 语音 + 稳定解码 = 真实短句放行（不按词表/最少 4 字误杀）
        XCTAssertTrue(ProcessVerifier.verifyRecognition(
            "Yes.", locale: "en-US", voicedMs: 200,
            stableDecodeEvidence: true, speechProbability: 1.0).isOK)
        // 声学/解码证据不足必须拒绝
        if case .reject = ProcessVerifier.verifyRecognition(
            "The.", locale: "en-US", voicedMs: 0,
            stableDecodeEvidence: true, speechProbability: 0.0).action {} else {
            XCTFail("voiced_ms=0 的 The. 必须 reject")
        }
        if case .reject = ProcessVerifier.verifyRecognition(
            "The.", locale: "en-US", voicedMs: 120,
            stableDecodeEvidence: true, speechProbability: 1.0).action {} else {
            XCTFail("有效语音不足 150ms 必须 reject")
        }
        if case .reject = ProcessVerifier.verifyRecognition(
            "The.", locale: "en-US", voicedMs: 500,
            stableDecodeEvidence: false, speechProbability: 1.0).action {} else {
            XCTFail("缺少稳定解码证据必须 reject")
        }
        // provisional 仅做较低声学门槛（40ms），允许实时显示
        XCTAssertTrue(ProcessVerifier.verifyRecognition(
            "The", locale: "en-US", voicedMs: 80,
            stableDecodeEvidence: nil, speechProbability: 1.0,
            allowProvisional: true).isOK)
    }

    func testVerifySegmentationRejectsBadFragmentsButNotRealShortSentence() {
        for bad in [".", "。"] {
            if case .reject = ProcessVerifier.verifySegmentation(
                bad, hasTerminalPunct: true, voicedMs: 500,
                stableDecodeEvidence: true, speechProbability: 1.0).action {} else {
                XCTFail("\(bad) 必须被断句质量准入拒绝")
            }
        }
        if case .reject = ProcessVerifier.verifySegmentation(
            "The.", hasTerminalPunct: true, voicedMs: 80,
            stableDecodeEvidence: true, speechProbability: 1.0).action {} else {
            XCTFail("voiced_ms 不足必须拒绝")
        }
        if case .reject = ProcessVerifier.verifySegmentation(
            "The.", hasTerminalPunct: true, voicedMs: 500,
            stableDecodeEvidence: false, speechProbability: 1.0).action {} else {
            XCTFail("无稳定解码证据必须拒绝")
        }
        XCTAssertTrue(ProcessVerifier.verifySegmentation(
            "Yes.", hasTerminalPunct: true, voicedMs: 300,
            stableDecodeEvidence: true, speechProbability: 1.0).isOK)
        // 旧调用（无证据）仍保持只做观测、不延后碎句
        XCTAssertTrue(ProcessVerifier.verifySegmentation("The.", hasTerminalPunct: false).isOK)
    }

    func testLanguageMismatchForTargetHasNoShortTextExemption() {
        XCTAssertNotNil(ProcessVerifier.languageMismatchForTarget(targetLocale: "zh-CN", text: "Hi"))
        XCTAssertNotNil(ProcessVerifier.languageMismatchForTarget(targetLocale: "zh-CN", text: "The"))
        XCTAssertNotNil(ProcessVerifier.languageMismatchForTarget(targetLocale: "zh-CN", text: "."))
        XCTAssertNil(ProcessVerifier.languageMismatchForTarget(targetLocale: "zh-CN", text: "好"))
        XCTAssertNil(ProcessVerifier.languageMismatchForTarget(targetLocale: "zh-CN", text: "42"))
        XCTAssertNotNil(ProcessVerifier.languageMismatchForTarget(targetLocale: "en-US", text: "你好"))
        XCTAssertNil(ProcessVerifier.languageMismatchForTarget(targetLocale: "en-US", text: "Hi"))
        if case .reject = ProcessVerifier.verifyFinalTranslation(
            source: "Hello", translation: "Hi", targetLocale: "zh-CN").action {} else {
            XCTFail("短英文译文冒充中文目标必须 reject")
        }
    }

    func testUtteranceMetaEvidenceFieldsRoundTripAndMetricsLine() {
        let m = UtteranceMeta(streamEpoch: 1, seq: 7, audioStartMs: 1000, audioEndMs: 1700,
                              revision: 2, sentenceState: .stableFinal,
                              boundaryReason: "punctuation_stable", decodeId: 4,
                              stableText: "Yes.", voicedMs: 420, speechProbability: 0.97)
        let ev = m.sentenceEvent(sessionID: "s", origin: .system, text: "Yes.")
        XCTAssertEqual(ev.decodeId, 4)
        XCTAssertEqual(ev.stableText, "Yes.")
        XCTAssertEqual(ev.voicedMs, 420)
        XCTAssertEqual(ev.speechProbability, 0.97, accuracy: 0.0001)
        XCTAssertTrue(ev.hasAuthoritativeBoundary)

        let pv = ProcessVerificationLog()
        pv.resetForProbe()
        pv.recordProvisional()
        pv.recordStableFinal()
        pv.recordRejectedRecognition(reason: "有效语音不足（50ms）", voicedMs: 50, speechProbability: 0.0)
        pv.recordVoiceEvidence(voicedMs: 500, speechProbability: 1.0)
        XCTAssertEqual(pv.provisionalCount, 1)
        XCTAssertEqual(pv.stableFinalCount, 1)
        XCTAssertEqual(pv.rejectedRecognitionCount, 1)
        XCTAssertEqual(pv.rejectedByVoiceCount, 1)
        XCTAssertEqual(pv.voicedEvidenceCount, 1)
        XCTAssertEqual(pv.totalVoicedMs, 500)
        XCTAssertTrue(pv.metricsLine.contains("provisional=1"))
        XCTAssertTrue(pv.metricsLine.contains("stable_final=1"))
        XCTAssertTrue(pv.metricsLine.contains("rejected_voice=1"))
        pv.resetForProbe()
        XCTAssertEqual(pv.provisionalCount, 0)
        XCTAssertEqual(pv.rejectedByVoiceCount, 0)
    }
}
