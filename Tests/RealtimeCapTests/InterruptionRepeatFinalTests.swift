import XCTest
import RTModel
import RTASR
import RTCore
import RTTranslation
import RTPipeline
import RTStyle

/// 稳定性缺陷回归：音频被打断（切桌面/暂停/音频流断）后，识别框架可能把最后一句反复
/// 吐成 final。同一句在没有独立新增语音证据时只能落一条历史；真实停顿后重说同一句、
/// 以及真正的新一句仍须放行。
@MainActor
final class InterruptionRepeatFinalTests: XCTestCase {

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

    private func settleQueue(_ coordinator: PipelineCoordinator) {
        var guardCount = 0
        while !coordinator.queue.pending.isEmpty && guardCount < 4 {
            coordinator.queue.pending[0].settledAt = RuntimeClock.now() - 10
            if let p = coordinator.queue.pending.first {
                coordinator.queue.completePending(id: p.id, target: "译文", revision: p.sourceRevision,
                                                  state: .translated)
            }
            coordinator.queue.advanceQueue()
            guardCount += 1
        }
        coordinator.queue.queueTick?.cancel()
    }

    private func submit(_ text: String, epoch: Int, seq: Int, startMs: Int, endMs: Int,
                        voicedMs: Int = -1, coordinator: PipelineCoordinator) {
        let meta = UtteranceMeta(streamEpoch: epoch, seq: seq,
                                 audioStartMs: startMs, audioEndMs: endMs,
                                 voicedMs: voicedMs,
                                 speechProbability: voicedMs >= 0 ? 0.9 : -1.0)
        coordinator.handle(.result(ASRResult(
            text: text, rangeStart: Double(startMs) / 1000.0, rangeEnd: Double(endMs) / 1000.0,
            finalizationTime: Double(endMs) / 1000.0, asrLatency: 0, isSettled: true,
            utterance: meta)))
        settleQueue(coordinator)
    }

    private func submitSystem(_ text: String, start: Double, end: Double,
                              coordinator: PipelineCoordinator) {
        coordinator.handle(.result(ASRResult(
            text: text, rangeStart: start, rangeEnd: end,
            finalizationTime: end, asrLatency: 0, isSettled: true, utterance: nil)))
        settleQueue(coordinator)
    }

    // 真实复现：epoch0 已定稿最后一句；音频中断后新 epoch 只有静音（voiced=0），
    // 识别器却把旧句以 1.2s 窗口再度 final。旧逻辑因 epoch 变化绕过区间重叠判重。
    func testNewEpochSilentRepeatedFinalIsDropped() {
        let (c, _, suite) = makeCoordinator()
        defer { c.queue.queueTick?.cancel(); TestSupport.cleanDefaults(suite) }
        let sentence = "We thought this was all over."
        submit(sentence, epoch: 0, seq: 1, startMs: 0, endMs: 1500,
               voicedMs: 900, coordinator: c)
        submit(sentence, epoch: 1, seq: 1, startMs: 0, endMs: 1200,
               voicedMs: 0, coordinator: c)
        submit(sentence, epoch: 1, seq: 2, startMs: 1200, endMs: 2400,
               voicedMs: 0, coordinator: c)
        XCTAssertEqual(c.recorder.cues.filter { $0.source == sentence }.count, 1,
                       "静音中断后的旧句重复 final 不得新增历史")
        XCTAssertEqual(c.historyMarks.markIDs(for: sentence).count, 1)
        XCTAssertGreaterThanOrEqual(c.repeatedFinalGuard.droppedCount, 2)
    }

    // 同 epoch 但区间不重叠的短重复 final（framework 重新起一段 100ms 窗口）也不得落第二条。
    func testSameEpochTinyDisjointRepeatedFinalIsDropped() {
        let (c, _, suite) = makeCoordinator()
        defer { c.queue.queueTick?.cancel(); TestSupport.cleanDefaults(suite) }
        let sentence = "Push her down the stairs."
        submit(sentence, epoch: 0, seq: 1, startMs: 0, endMs: 1800,
               voicedMs: 1200, coordinator: c)
        submit(sentence, epoch: 0, seq: 2, startMs: 1800, endMs: 1900,
               voicedMs: 1200, coordinator: c)
        XCTAssertEqual(c.recorder.cues.filter { $0.source == sentence }.count, 1)
        XCTAssertGreaterThanOrEqual(c.repeatedFinalGuard.droppedCount, 1)
    }

    // 系统识别（无桥 meta）：中断后重复 final 换了新的 seq/不重叠短区间，同样不得刷第二条。
    func testSystemNoMetaDisjointTinyRepeatIsDropped() {
        let (c, _, suite) = makeCoordinator()
        defer { c.queue.queueTick?.cancel(); TestSupport.cleanDefaults(suite) }
        let sentence = "I'll be there in a minute."
        submitSystem(sentence, start: 0, end: 1.5, coordinator: c)
        // 同区间重发
        submitSystem(sentence, start: 0, end: 1.5, coordinator: c)
        // 紧贴上一句结束后的 50ms 新窗口重发
        submitSystem(sentence, start: 1.5, end: 1.55, coordinator: c)
        XCTAssertEqual(c.recorder.cues.filter { $0.source == sentence }.count, 1,
                       "系统识别中断重复 final 只能保留一条历史")
    }

    // 不能误杀：紧接重复 final 之后的真正新一句必须照常上屏入历史。
    func testNextDifferentSentenceAfterDroppedRepeatStillAccepted() {
        let (c, _, suite) = makeCoordinator()
        defer { c.queue.queueTick?.cancel(); TestSupport.cleanDefaults(suite) }
        let sentence = "We thought this was all over."
        submit(sentence, epoch: 0, seq: 1, startMs: 0, endMs: 1500, voicedMs: 900, coordinator: c)
        submit(sentence, epoch: 1, seq: 1, startMs: 0, endMs: 1200, voicedMs: 0, coordinator: c)
        submit("This is a completely different sentence.", epoch: 1, seq: 2,
               startMs: 1200, endMs: 2600, voicedMs: 1000, coordinator: c)
        XCTAssertEqual(c.recorder.cues.filter { $0.source == sentence }.count, 1)
        XCTAssertEqual(c.recorder.cues.filter {
            $0.source == "This is a completely different sentence."
        }.count, 1, "换句不得被重复 final 护栏误杀")
    }

    // 不能误杀：真实停顿后再说同一句（新 epoch、足够新语音、非回放）仍须输出新实例。
    func testRealRepeatAfterPauseStillAccepted() {
        let (c, _, suite) = makeCoordinator()
        defer { c.queue.queueTick?.cancel(); TestSupport.cleanDefaults(suite) }
        let sentence = "好的。"
        submit(sentence, epoch: 0, seq: 1, startMs: 0, endMs: 1500, voicedMs: 800, coordinator: c)
        submit(sentence, epoch: 1, seq: 1, startMs: 0, endMs: 1000, voicedMs: 650, coordinator: c)
        XCTAssertEqual(c.recorder.cues.filter { $0.source == sentence }.count, 2,
                       "真实停顿后重说同一句必须形成新句新 mark")
        XCTAssertEqual(c.historyMarks.markIDs(for: sentence).count, 2)
    }

    // 双车道分开识别同样受保护：新 epoch 静音重复 final 被拦，真正新句放行。
    func testLaneNewEpochSilentRepeatDroppedAndNextSentenceAccepted() {
        let (c, _, suite) = makeCoordinator()
        defer { c.queue.queueTick?.cancel(); c.finishSeparateLanes(); TestSupport.cleanDefaults(suite) }
        let lane = RecognitionLane(origin: .system, coordinator: c)
        c.lanes[.system] = lane
        let sentence = "Good morning, everyone."
        func laneFinal(_ text: String, epoch: Int, seq: Int, start: Int, end: Int, voiced: Int) {
            let meta = UtteranceMeta(streamEpoch: epoch, seq: seq,
                                     audioStartMs: start, audioEndMs: end,
                                     voicedMs: voiced, speechProbability: 0.9)
            c.handleLaneResult(origin: .system, text: text,
                               rangeEnd: Double(end) / 1000.0, isSettled: true,
                               rangeStart: Double(start) / 1000.0, utteranceMeta: meta)
        }
        laneFinal(sentence, epoch: 0, seq: 1, start: 0, end: 1500, voiced: 900)
        laneFinal(sentence, epoch: 1, seq: 1, start: 0, end: 1000, voiced: 0)
        laneFinal(sentence, epoch: 1, seq: 2, start: 1000, end: 2000, voiced: 0)
        laneFinal("Let's begin the meeting.", epoch: 1, seq: 3, start: 2000, end: 3400, voiced: 1000)
        let rows = c.recorder.cues.filter { $0.origin == .system }
        XCTAssertEqual(rows.filter { $0.source == sentence }.count, 1,
                       "双车道静音中断重复句不得多写")
        XCTAssertEqual(rows.filter { $0.source == "Let's begin the meeting." }.count, 1,
                       "双车道下一句必须正常入历史")
    }

    // 护栏纯逻辑：新 epoch 无有效语音拦截；有独立语音/区间放行；不同文本永不拦。
    func testGuardEvidenceRules() {
        let g = RepeatedFinalGuard()
        g.noteAccepted(text: "Same line.", epoch: 0, startMs: 0, endMs: 600, voicedMs: 500)
        XCTAssertTrue(g.shouldDrop(text: "same line", epoch: 1, startMs: 0, endMs: 1000, voicedMs: 0))
        XCTAssertTrue(g.shouldDrop(text: "Same line.", epoch: 0, startMs: 600, endMs: 700, voicedMs: 500))
        XCTAssertFalse(g.shouldDrop(text: "Same line.", epoch: 1, startMs: 0, endMs: 300, voicedMs: 300))
        XCTAssertFalse(g.shouldDrop(text: "Next line.", epoch: 1, startMs: 0, endMs: 50, voicedMs: 0))
        XCTAssertFalse(g.shouldDrop(text: "Same line.", epoch: 0, startMs: 900, endMs: 1250, voicedMs: -1))
    }
}
