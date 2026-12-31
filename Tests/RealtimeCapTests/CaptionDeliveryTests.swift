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

    func testDisabledProgressiveTranslationIgnoresCachedDraft() {
        withPipeline { c, overlay in
            c.dispatcher.syncRouteIfNeeded()
            let cacheKey = c.dispatcher.currentRouteSignature() + "\u{1F}" + first
            c.dispatcher.previewCache[cacheKey] = draft
            XCTAssertEqual(c.dispatcher.cachedTranslation(for: first), draft)
            send(c, first, seq: 1, final: false)
            XCTAssertEqual(c.stage.currentSource, first)
            XCTAssertTrue(c.stage.currentTarget.isEmpty)
            XCTAssertTrue(c.dispatcher.jobs.isEmpty)
            XCTAssertFalse(overlay.contents.contains { $0.target == draft })
        }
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

    func testReissuedUnconfirmedPreviewDoesNotMoveItsOwnDraftUp() {
        withPipeline { c, overlay in
            let original = "I would have said the right name at my wedding."
            send(c, original, seq: 241, final: false)
            c.stage.currentTarget = "我大概会想我的婚礼名字是合适的吧。"
            c.stage.targetIsProvisional = true
            send(c, original, seq: 242, final: false)
            send(c, original, seq: 242, final: true)
            let id = c.queue.currentSentenceID!
            c.queue.completePending(id: id, target: "我本来会建议婚礼上那个对的称呼。", revision: c.queue.currentSourceRevision)
            XCTAssertTrue(overlay.replaceBlocks.isEmpty)
            XCTAssertTrue(c.stage.previousSource.isEmpty)
            XCTAssertFalse(overlay.contents.contains { $0.source == original && $0.previousSource == original })
            XCTAssertEqual(c.stage.currentUtteranceKey?.seq, 242)
            XCTAssertEqual(c.recorder.cues.map(\.source), [original])
            XCTAssertEqual(c.stage.currentTarget, "我本来会建议婚礼上那个对的称呼。")
        }
    }

    func testRevisingCommittedLineInvalidatesTheOldHoldImmediately() {
        withPipeline { c, _ in
            send(c, "We will meet at the station.", seq: 1, final: true)
            c.queue.completePending(id: 1, target: "我们在车站见。", revision: 1)
            let oldGeneration = c.stage.holdGeneration
            send(c, "We will meet at the airport.", seq: 1, final: false)
            XCTAssertGreaterThan(c.stage.holdGeneration, oldGeneration)
            XCTAssertNil(c.stage.holdTask)
            XCTAssertFalse(c.stage.currentCommitted)
        }
    }

    func testVerifiedCorrectionsMayReturnToOriginalWordingInOneBlock() {
        withPipeline { c, overlay in
            c.gate.processVerification.enabled = true
            let station = ("We will meet at the station.", "我们在车站见。")
            let airport = ("We will meet at the airport.", "我们在机场见。")
            for (index, line) in [station, airport, station].enumerated() {
                send(c, line.0, seq: 1, final: true)
                XCTAssertEqual(c.queue.pending.map(\.source), [line.0])
                c.queue.completePending(id: 1, target: line.1, revision: index + 1)
                XCTAssertEqual(c.recorder.cues.map(\.source), [line.0])
                XCTAssertEqual(c.stage.liveCaption.target, line.1)
                XCTAssertTrue(c.stage.currentCommitted)
            }
            XCTAssertTrue(overlay.replaceBlocks.isEmpty)
        }
    }

    func testDirectSwitchPacesOnlyNewSentencesAndThenMovesOneCorrectedBlockUp() {
        for (source, target) in [(true, false), (false, true), (true, true)] {
            withPipeline { c, overlay in
                let stage = c.stage
                let clock = FakeClock(100)
                stage.clock = clock
                c.styleStore.style.showSource = source
                c.styleStore.style.showTarget = target
                c.styleStore.style.transition.mode = .cut
                stage.refreshDisplayStyle()
                let style = c.styleStore.style
                @MainActor func assertVisible(_ src: String, _ tgt: String, line: UInt = #line) {
                    let snap = stage.liveCaption
                    let lines = style.lines(target: snap.target, source: snap.source)
                    XCTAssertEqual(lines.source, source ? src : "", line: line)
                    XCTAssertEqual(lines.target, target ? tgt : "", line: line)
                    XCTAssertFalse(lines.isEmpty, line: line)
                    XCTAssertEqual(overlay.contents.last, snap, line: line)
                }
                send(c, first, seq: 1, final: true)
                c.queue.completePending(id: 1, target: draft, revision: 1)
                let duration = style.minimumCutSeconds(target: draft, source: first)
                XCTAssertGreaterThan(duration, style.minimumCutSeconds(target: "好。", source: "OK."))
                XCTAssertLessThanOrEqual(duration, 2.4)
                assertVisible(first, draft)
                clock.value += 0.1
                send(c, next, seq: 2, final: true)
                c.queue.completePending(id: 2, target: "有人能赚到吗？", revision: 1)
                assertVisible(first, draft)
                clock.value = 100 + duration - 0.01
                stage.pushOverlayContent()
                assertVisible(first, draft)
                clock.value += 0.02
                stage.pushOverlayContent()
                assertVisible(next, "有人能赚到吗？")
                XCTAssertTrue(overlay.replaceBlocks.isEmpty)
                let revised = "Can any of you earn that?"
                send(c, revised, seq: 2, final: true)
                XCTAssertTrue(stage.currentTarget.isEmpty)
                assertVisible(target ? next : revised, "有人能赚到吗？")
                c.queue.completePending(id: 2, target: "你们谁能赚这么多？", revision: 2)
                assertVisible(revised, "你们谁能赚这么多？")
                c.styleStore.style.transition.mode = .fade
                stage.refreshDisplayStyle()
                send(c, "We can try.", seq: 3, final: true)
                c.queue.completePending(id: 3, target: "我们可以试试。", revision: 1)
                assertVisible("We can try.", "我们可以试试。")
                XCTAssertEqual(overlay.replaceBlocks.count, 1)
                XCTAssertEqual(stage.liveCaption.previousSource, revised)
                XCTAssertEqual(stage.liveCaption.previousTarget, "你们谁能赚这么多？")
                XCTAssertNotEqual(stage.liveCaption.utteranceKey, stage.liveCaption.previousUtteranceKey)
                XCTAssertEqual(c.recorder.cues.map(\.source), [first, revised, "We can try."])
            }
        }
    }

    func testBurstKeepsEachSettledSentenceInOrderAndCoalescesItsRevisions() {
        for (src, tgt) in [(true, false), (false, true), (true, true)] {
            withPipeline { c, _ in
                let clock = FakeClock(20)
                c.stage.clock = clock
                c.styleStore.style.showSource = src
                c.styleStore.style.showTarget = tgt
                c.styleStore.style.transition.mode = .cut
                c.stage.refreshDisplayStyle()
                send(c, "One.", seq: 1, final: true)
                c.queue.completePending(id: 1, target: "第一句。", revision: 1)
                send(c, "Two.", seq: 2, final: true)
                c.queue.completePending(id: 2, target: "第二句。", revision: 1)
                send(c, "Second.", seq: 2, final: true)
                c.queue.completePending(id: 2, target: "第二条。", revision: 2)
                send(c, "Three.", seq: 3, final: true)
                c.queue.completePending(id: 3, target: "第三句。", revision: 1)
                XCTAssertEqual(c.stage.liveCaption.source, "One.")
                clock.value += 1.2
                c.stage.pushOverlayContent()
                XCTAssertEqual(c.stage.liveCaption.source, "Second.")
                XCTAssertEqual(c.stage.liveCaption.target, "第二条。")
                clock.value += 1.2
                c.stage.pushOverlayContent()
                XCTAssertEqual(c.stage.liveCaption.source, "Three.")
                XCTAssertEqual(c.stage.liveCaption.target, "第三句。")
                XCTAssertEqual(c.recorder.cues.count, 3)
            }
        }
    }

    func testTargetOnlyCutCanDeliverTheFirstLateTranslationWhileTheNextIsPending() {
        withPipeline { c, _ in
            let clock = FakeClock(30)
            c.stage.clock = clock
            c.styleStore.style.showSource = false
            c.styleStore.style.showTarget = true
            c.styleStore.style.transition.mode = .cut
            c.stage.refreshDisplayStyle()
            send(c, first, seq: 1, final: true)
            send(c, next, seq: 2, final: true)
            c.queue.completePending(id: 1, target: draft, revision: 1)
            XCTAssertEqual(c.stage.liveCaption.target, draft)
            XCTAssertEqual(c.stage.currentSource, next)
            c.queue.completePending(id: 2, target: "有人能赚到吗？", revision: 1)
            XCTAssertEqual(c.stage.liveCaption.target, draft)
            clock.value += 3
            c.stage.pushOverlayContent()
            XCTAssertEqual(c.stage.liveCaption.target, "有人能赚到吗？")
            XCTAssertTrue(c.stage.previousSource.isEmpty)
        }
    }

    func testSwitchingToMoveUpWhileWaitingHandsOffExactlyOneReadableCaption() {
        withPipeline { c, overlay in
            let clock = FakeClock(40)
            c.stage.clock = clock
            c.styleStore.style.showSource = false
            c.styleStore.style.showTarget = true
            c.styleStore.style.transition.mode = .cut
            c.stage.refreshDisplayStyle()
            send(c, first, seq: 1, final: true)
            c.queue.completePending(id: 1, target: draft, revision: 1)
            c.stage.currentTarget = "你好。我是实时字幕翻译器。"
            XCTAssertEqual(c.stage.currentTarget, draft)
            send(c, next, seq: 2, final: true)
            clock.value += 0.2
            c.styleStore.style.transition.mode = .fade
            c.stage.refreshDisplayStyle()
            XCTAssertEqual(overlay.replaceBlocks.count, 1)
            XCTAssertEqual(c.stage.liveCaption.previousTarget, draft)
            XCTAssertEqual(c.stage.liveCaption.source, next)
            XCTAssertTrue(c.stage.liveCaption.target.isEmpty)
            c.queue.completePending(id: 2, target: "有人能赚到吗？", revision: 1)
            clock.value += 3
            c.stage.pushOverlayContent()
            XCTAssertEqual(overlay.replaceBlocks.count, 1)
            XCTAssertEqual(c.stage.liveCaption.previousTarget, draft)
            XCTAssertEqual(c.stage.liveCaption.target, "有人能赚到吗？")
        }
    }

    func testTargetOnlyWaitsForARealTranslationAndClearDiscardsAnyScheduledSwitch() {
        withPipeline { c, overlay in
            let clock = FakeClock(50)
            c.stage.clock = clock
            c.styleStore.style.transition.mode = .cut
            c.styleStore.style.showSource = false
            send(c, first, seq: 1, final: true)
            c.queue.completePending(id: 1, target: draft, revision: 1)
            let count = overlay.contents.count
            clock.value = 56
            send(c, next, seq: 2, final: true)
            XCTAssertEqual(c.stage.liveCaption.target, draft)
            XCTAssertFalse(overlay.contents.dropFirst(count).contains { $0.target.isEmpty })
            c.queue.completePending(id: 2, target: "有人能赚到吗？", revision: 1)
            XCTAssertEqual(c.stage.liveCaption.target, "有人能赚到吗？")
            send(c, "One more.", seq: 3, final: true)
            c.queue.completePending(id: 3, target: "再来一遍。", revision: 1)
            XCTAssertEqual(c.stage.liveCaption.target, "有人能赚到吗？")
            c.stage.clearOnScreen()
            clock.value += 5
            c.stage.pushOverlayContent()
            XCTAssertEqual(c.stage.liveCaption, OverlayContent())
        }
    }
}
