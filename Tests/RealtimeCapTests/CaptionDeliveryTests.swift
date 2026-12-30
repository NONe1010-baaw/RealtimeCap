import XCTest
import RTASR
import RTCore
import RTModel
import RTPipeline
import RTStyle
import RTTranslation

@MainActor
final class CaptionDeliveryTests: XCTestCase {
    private let first = "All right, I make sixteen hundred dollars a week doing what I do."
    private let draft = "好吧，我做这份工作每周挣一千六百美元。"
    private let next = "Any of you guys make that?"

    private func withPipeline(_ test: (PipelineCoordinator, FakeOverlay) -> Void) {
        TestSupport.bootstrapLog()
        let (defaults, suite) = TestSupport.makeDefaults()
        let settings = SettingsStore(defaults: defaults)
        settings.runMode = .transformer
        settings.sourceLocale = "en-US"
        settings.targetLocale = "zh-Hans"
        settings.progressiveTranslationOn = false
        let overlay = FakeOverlay()
        let c = PipelineCoordinator(settings: settings, engine: TranslationEngine(),
                                    styleStore: TestSupport.makeStyleStore(),
                                    overlay: overlay, speechOutput: SpeechOutput())
        c.gate.processVerification.enabled = false
        c.dispatcher.animProbeActive = true
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        c.recorder.subLog = SubtitleLog.testing(url: file)
        c.recorder.subLog.beginSession()
        defer {
            c.queue.queueTick?.cancel()
            c.stage.holdTask?.cancel()
            c.recorder.subLog.endSession()
            TestSupport.cleanDefaults(suite)
        }
        test(c, overlay)
    }

    private func send(_ c: PipelineCoordinator, _ text: String, seq: Int, final: Bool) {
        let meta = UtteranceMeta(streamEpoch: 1, seq: seq, audioStartMs: seq * 1000,
                                 audioEndMs: seq * 1000 + 950,
                                 sentenceState: final ? .stableFinal : .provisional)
        c.handle(.result(ASRResult(text: text, rangeStart: Double(seq),
                                   rangeEnd: Double(seq) + 0.95, finalizationTime: 0,
                                   asrLatency: 0, isSettled: final, utterance: meta)))
    }

    private func startFirst(_ c: PipelineCoordinator) {
        send(c, first, seq: 1, final: false)
        c.stage.currentTarget = draft
        c.stage.targetIsProvisional = true
        c.queue.currentTargetRevision = c.queue.currentSourceRevision
        send(c, first, seq: 1, final: true)
    }

    func testChangingAWordDiscardsTheOldTranslationWhileAppendingKeepsIt() {
        withPipeline { c, overlay in
            let prefix = "Which one of you is going"
            let old = prefix + " through Central first?"
            let fixed = prefix + " through Central Park?"
            send(c, prefix, seq: 1, final: false)
            c.stage.currentTarget = "你们中谁要去"
            c.stage.targetIsProvisional = true
            c.queue.currentTargetRevision = 1
            send(c, old, seq: 1, final: false)
            XCTAssertEqual(c.stage.currentTarget, "你们中谁要去")
            c.stage.currentTarget = "你们中谁先去？"
            c.queue.currentTargetRevision = 2
            send(c, fixed, seq: 1, final: true)
            XCTAssertEqual(c.stage.currentSource, fixed)
            XCTAssertTrue(c.stage.currentTarget.isEmpty)
            XCTAssertFalse(overlay.contents.contains { $0.source == fixed && $0.target == "你们中谁先去？" })
            c.queue.completePending(id: 1, target: "你们中谁先去？", revision: 2)
            XCTAssertTrue(c.stage.currentTarget.isEmpty)
            c.queue.completePending(id: 1, target: "你们中谁要经过中央公园？", revision: 3)
            XCTAssertEqual(c.stage.currentTarget, "你们中谁要经过中央公园？")
            XCTAssertEqual(c.recorder.cues.count, 1)
        }
    }

    func testRevisedFinalReplacesThePendingVersionBeforeEitherReplyArrives() {
        withPipeline { c, _ in
            send(c, "We will meet at the station.", seq: 1, final: true)
            let fixed = "We will meet at the airport."
            send(c, fixed, seq: 1, final: true)
            XCTAssertEqual(c.queue.pending.map(\.source), [fixed])
            XCTAssertEqual(c.queue.pending.map(\.sourceRevision), [2])
            c.queue.completePending(id: 1, target: "我们在车站见。", revision: 1)
            XCTAssertEqual(c.stage.currentSource, fixed)
            XCTAssertTrue(c.stage.currentTarget.isEmpty)
            XCTAssertTrue(c.recorder.cues.isEmpty)
            c.queue.completePending(id: 1, target: "我们在机场见。", revision: 2)
            XCTAssertEqual(c.stage.currentTarget, "我们在机场见。")
            XCTAssertEqual(c.recorder.cues.map(\.source), [fixed])
            XCTAssertTrue(c.queue.pending.isEmpty)
        }
    }

    func testOnlyAnExplicitRecognizerFailureSetsTheError() {
        withPipeline { c, _ in
            let source = "Do you think my sister's teeny tiny little brain comprehends?"
            send(c, source, seq: 1, final: true)
            let good = "你觉得我妹妹那小脑袋能理解吗？"
            c.queue.completePending(id: 1, target: good, revision: 1)
            let hit = c.gate.adoptReviewedTranslation(source: source, translation: good,
                                                       fixed: "这句话是英文的开头，没有完整的句子。",
                                                       sentenceID: 1, revision: 1)
            XCTAssertFalse(hit.screen || hit.history)
            XCTAssertEqual(c.stage.currentTarget, good)
            XCTAssertEqual(c.recorder.cues.first?.target, good)
            XCTAssertNil(c.session.errorText)
            c.handle(.failure("本地识别错误：解码失败"))
            XCTAssertEqual(c.session.errorText, "本地识别错误：解码失败")
            XCTAssertEqual(c.stage.currentTarget, good)
        }
    }

    func testFinalPatchesPreviousWithoutReplayingOrDisplacingNewPartial() {
        withPipeline { c, overlay in
            startFirst(c)
            send(c, next, seq: 2, final: false)
            let newID = c.queue.currentSentenceID
            let final = "做这份工作，我每周能挣一千六百美元。"
            c.queue.completePending(id: 1, target: final, revision: 1, state: .verified)
            XCTAssertTrue(c.queue.pending.isEmpty)
            XCTAssertEqual(c.stage.previousSource, first)
            XCTAssertEqual(c.stage.previousTarget, final)
            XCTAssertFalse(c.stage.previousTargetIsProvisional)
            XCTAssertEqual(c.queue.previousTranslationState, .verified)
            XCTAssertEqual(c.stage.currentSource, next)
            XCTAssertEqual(c.queue.currentSentenceID, newID)
            XCTAssertTrue(c.stage.currentTarget.isEmpty)
            XCTAssertEqual(c.recorder.cues.count, 1)
            XCTAssertEqual(c.recorder.cues.first?.targetState, .final(final, verified: true))
            XCTAssertNotNil(c.stage.previousHistoryMark)
            XCTAssertEqual(c.stage.previousHistoryMark, c.recorder.cues.first?.historyMark)
            XCTAssertEqual(c.recorder.subLog.snapshot().map(\.target), [final])
            XCTAssertFalse(overlay.contents.contains { $0.source == first && $0.previousSource == first })
            send(c, next, seq: 2, final: true)
            XCTAssertEqual(c.queue.pending.first?.id, newID)
        }
    }

    func testTimedOutPreviousKeepsPreviewThenUpdatesInPlace() {
        withPipeline { c, _ in
            startFirst(c)
            send(c, next, seq: 2, final: false)
            c.queue.pending[0].settledAt = RuntimeClock.now() - 5
            c.queue.advanceQueue()
            XCTAssertEqual(c.stage.currentSource, next)
            XCTAssertEqual(c.stage.previousTarget, draft)
            XCTAssertTrue(c.stage.previousTargetIsProvisional)
            XCTAssertNil(c.recorder.cues.first?.historyMark)
            c.queue.completePending(id: 1, target: "我干这活每周挣一千六百美元。", revision: 1)
            XCTAssertFalse(c.stage.previousTargetIsProvisional)
            XCTAssertEqual(c.stage.currentSource, next)
            XCTAssertEqual(c.historyMarks.entries.count, 1)
        }
    }

    func testLiveTimeoutKeepsMatchingDraftWithoutPrematurelyMarkingFinal() {
        withPipeline { c, _ in
            startFirst(c)
            c.queue.pending[0].settledAt = RuntimeClock.now() - 5
            c.queue.advanceQueue()
            XCTAssertEqual(c.stage.currentTarget, draft)
            XCTAssertTrue(c.stage.targetIsProvisional)
            XCTAssertNil(c.recorder.cues.first?.historyMark)
            c.queue.completePending(id: 1, target: draft, revision: 1)
            XCTAssertFalse(c.stage.targetIsProvisional)
            XCTAssertEqual(c.recorder.cues.first?.targetState, .final(draft, verified: false))
        }
    }

    func testOffscreenResultOnlyUpgradesItsHistoryEvenIfPreviousDisabled() {
        for keepPrevious in [true, false] {
            withPipeline { c, _ in
                c.styleStore.style.hold.keepPrevious = keepPrevious
                startFirst(c)
                send(c, next, seq: 2, final: true)
                send(c, "A third sentence.", seq: 3, final: false)
                let previous = c.stage.previousSource
                c.queue.completePending(id: 1, target: draft, revision: 1)
                XCTAssertEqual(c.stage.currentSource, "A third sentence.")
                XCTAssertEqual(c.stage.previousSource, previous)
                XCTAssertEqual(c.recorder.cues.map(\.source), [first, next])
                XCTAssertTrue(c.recorder.cues[0].isFinal)
                XCTAssertFalse(c.recorder.cues[1].isFinal)
                XCTAssertEqual(c.queue.pending.map(\.id), [2])
            }
        }
    }

    func testDifferentRealUtterancesWithSameTextRemainDistinct() {
        withPipeline { c, _ in
            send(c, "Yes.", seq: 1, final: true)
            send(c, "Yes.", seq: 2, final: true)
            c.queue.completePending(id: 1, target: "是的。", revision: 1)
            c.queue.completePending(id: 2, target: "对。", revision: 1)
            XCTAssertEqual(c.stage.previousTarget, "是的。")
            XCTAssertEqual(c.stage.currentTarget, "对。")
            XCTAssertEqual(c.historyMarks.entries.count, 2)
        }
    }
}
