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

    func testProgressiveTranslationAlwaysUsesMatchingCachedDraft() {
        withPipeline { c, overlay in
            c.dispatcher.syncRouteIfNeeded()
            let cacheKey = c.dispatcher.currentRouteSignature() + "\u{1F}" + first
            c.dispatcher.previewCache[cacheKey] = draft
            XCTAssertEqual(c.dispatcher.cachedTranslation(for: first), draft)
            send(c, first, seq: 1, final: false)
            // 质量优先（Q2=A）：provisional 不写屏，也不拿缓存草稿占位/预览。
            XCTAssertEqual(c.stage.liveCaption.source, first)
        XCTAssertEqual(c.stage.liveCaption.target, draft)
        XCTAssertTrue(c.recorder.cues.isEmpty)
        XCTAssertTrue(c.queue.pending.isEmpty)
        XCTAssertTrue(overlay.contents.contains { $0.target == draft })
        }
    }

    func testRecognitionIsVisibleBeforeFinalAndHistoryIsWrittenOnce() {
        withPipeline { c, overlay in
            let prefix = "Which one of you is going"
            let old = prefix + " through Central first?"
            let fixed = prefix + " through Central Park?"
            send(c, prefix, seq: 1, final: false)
            XCTAssertEqual(c.stage.liveCaption.source, prefix)
            send(c, old, seq: 1, final: false)
            XCTAssertTrue(c.recorder.cues.isEmpty)
            send(c, fixed, seq: 1, final: true)
            XCTAssertEqual(c.stage.liveCaption.source, fixed)
            XCTAssertEqual(c.queue.pending.map(\.source), [fixed])
            XCTAssertEqual(c.queue.pending.map(\.sourceRevision), [1])
            c.queue.completePending(id: 1, target: "你们中谁要经过中央公园？", revision: 1)
            XCTAssertEqual(c.stage.liveCaption.target, "你们中谁要经过中央公园？")
            XCTAssertFalse(c.stage.liveCaption.targetIsProvisional)
            XCTAssertFalse(overlay.contents.contains { $0.target == "翻译中…" })
            XCTAssertEqual(c.recorder.cues.count, 1)
        }
    }

    func testSourceOnlyDoesNotWaitForHiddenTranslation() {
        withPipeline { c, _ in
            c.stage.styleStore.style.showTarget = false
            c.stage.styleStore.style.showSource = true
            send(c, next, seq: 1, final: false)
            XCTAssertEqual(c.stage.liveCaption.source, next)
            XCTAssertTrue(c.queue.pending.isEmpty)
            send(c, next, seq: 1, final: true)
            XCTAssertEqual(c.stage.liveCaption.source, next)
            XCTAssertEqual(c.queue.pending.count, 1)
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
            // 质量优先：旧 revision 的迟到译文被丢弃，不得把已被修订的旧原文带上屏。
            XCTAssertTrue(c.stage.currentSource.isEmpty)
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

    func testHistoryCommitWaitsForTranslationWhileLiveCaptionsContinue() {
        withPipeline { c, overlay in
            send(c, first, seq: 1, final: true)
            send(c, next, seq: 2, final: false)
            // 质量优先不变量：首句定稿译文未就绪、下一句 provisional 到达时，屏上不出现
            // 只有英文/「翻译中…」的半成品，必须等整条译文就绪后原子上屏。
            XCTAssertTrue(c.stage.currentSource.isEmpty)
            XCTAssertTrue(c.stage.currentTarget.isEmpty)
            XCTAssertEqual(c.queue.pending.count, 1)
            let final = "做这份工作，我每周能挣一千六百美元。"
            c.queue.completePending(id: 1, target: final, revision: 1, state: .verified)
            XCTAssertTrue(c.queue.pending.isEmpty)
            XCTAssertEqual(c.stage.currentSource, first)
            XCTAssertEqual(c.stage.currentTarget, final)
            XCTAssertFalse(c.stage.targetIsProvisional)
            XCTAssertTrue(c.stage.previousSource.isEmpty)
            XCTAssertEqual(c.queue.currentTranslationState, .verified)
            XCTAssertEqual(c.recorder.cues.count, 1)
            XCTAssertEqual(c.recorder.cues.first?.targetState, .final(final, verified: true))
            XCTAssertNotNil(c.stage.currentHistoryMark)
            XCTAssertEqual(c.stage.currentHistoryMark, c.recorder.cues.first?.historyMark)
            XCTAssertEqual(c.recorder.subLog.snapshot().map(\.target), [final])
            XCTAssertFalse(overlay.contents.contains { $0.source == first && $0.previousSource == first })
            send(c, next, seq: 2, final: true)
            // 新句定稿不直接写屏：由队列在译文就绪后以「原文+译文」整条原子上屏。
            XCTAssertEqual(c.stage.currentSource, first)
            XCTAssertEqual(c.queue.pending.map(\.source), [next])
            let newID = c.queue.pending.first?.id
            XCTAssertNotNil(newID)
            c.queue.completePending(id: newID ?? -1, target: "你们谁挣得了那么多？", revision: 1)
            XCTAssertEqual(c.stage.previousSource, first)
            XCTAssertEqual(c.stage.previousTarget, final)
            XCTAssertFalse(c.stage.previousTargetIsProvisional)
            XCTAssertEqual(c.stage.currentSource, next)
            XCTAssertEqual(c.stage.currentTarget, "你们谁挣得了那么多？")
            XCTAssertEqual(c.recorder.cues.count, 2)
        }
    }

    func testSettledSentenceRemainsInHistoryQueueAfterTheNextPreviewAppears() {
        withPipeline { c, _ in
            send(c, first, seq: 1, final: true)
            send(c, next, seq: 2, final: false)
            // 识别结果可以递进显示，但不得提前进入定稿队列。
            XCTAssertEqual(c.stage.liveCaption.source, next)
            XCTAssertEqual(c.stage.liveCaption.previousSource, first)
            XCTAssertTrue(c.stage.currentSource.isEmpty)
            XCTAssertTrue(c.stage.currentTarget.isEmpty)
            XCTAssertEqual(c.stage.previousSource, "")
            c.queue.completePending(id: 1, target: "我干这活每周挣一千六百美元。", revision: 1)
            XCTAssertEqual(c.stage.currentSource, first)
            XCTAssertEqual(c.stage.currentTarget, "我干这活每周挣一千六百美元。")
            XCTAssertFalse(c.stage.targetIsProvisional)
            XCTAssertEqual(c.historyMarks.entries.count, 1)
        }
    }

    func testLiveTimeoutKeepsMatchingDraftWithoutPrematurelyMarkingFinal() {
        withPipeline { c, _ in
            send(c, first, seq: 1, final: true)
            // 仅在翻译彻底失联 4s 后走逃生占位（草稿历史、不注册 mark）；译文到达即原位升终稿。
            c.queue.pending[0].settledAt = RuntimeClock.now() - 5
            c.queue.advanceQueue()
            XCTAssertEqual(c.stage.currentSource, first)
            XCTAssertTrue(c.stage.currentTarget.isEmpty)
            XCTAssertTrue(c.stage.targetIsProvisional)
            XCTAssertNil(c.recorder.cues.first?.historyMark)
            c.queue.completePending(id: 1, target: draft, revision: 1)
            XCTAssertEqual(c.stage.currentTarget, draft)
            XCTAssertFalse(c.stage.targetIsProvisional)
            XCTAssertEqual(c.recorder.cues.first?.targetState, .final(draft, verified: false))
        }
    }

    func testDeferredNextSentenceEntersHistoryOnlyAfterItsTranslationReady() {
        for keepPrevious in [true, false] {
            withPipeline { c, _ in
                c.styleStore.style.hold.keepPrevious = keepPrevious
                send(c, first, seq: 1, final: true)
                send(c, next, seq: 2, final: true)
                send(c, "A third sentence.", seq: 3, final: false)
                // 译文未到前，第一/第二句 final 仅入队；provisional 不得抢占屏显。
                XCTAssertTrue(c.stage.currentSource.isEmpty)
                XCTAssertTrue(c.stage.currentTarget.isEmpty)
                XCTAssertTrue(c.recorder.cues.isEmpty)
                XCTAssertEqual(c.queue.pending.map(\.source), [first, next])
                c.queue.completePending(id: 1, target: draft, revision: 1)
                XCTAssertEqual(c.stage.currentSource, first)
                XCTAssertEqual(c.stage.currentTarget, draft)
                XCTAssertFalse(c.stage.targetIsProvisional)
                XCTAssertTrue(c.recorder.cues[0].isFinal)
                XCTAssertEqual(c.recorder.cues.map(\.source), [first])
                XCTAssertEqual(c.queue.pending.map(\.id), [2])
                c.queue.completePending(id: 2, target: "你们谁挣得了那么多？", revision: 1)
                if keepPrevious {
                    XCTAssertEqual(c.stage.previousSource, first)
                    XCTAssertEqual(c.stage.previousTarget, draft)
                    XCTAssertFalse(c.stage.previousTargetIsProvisional)
                } else {
                    XCTAssertTrue(c.stage.previousSource.isEmpty)
                }
                XCTAssertEqual(c.stage.currentSource, next)
                XCTAssertEqual(c.stage.currentTarget, "你们谁挣得了那么多？")
                XCTAssertEqual(c.recorder.cues.map(\.source), [first, next])
                XCTAssertTrue(c.recorder.cues[0].isFinal)
                XCTAssertTrue(c.recorder.cues[1].isFinal)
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
            send(c, original, seq: 242, final: false)
            // 新序号重发同一未确认原文时原位承接，只有新序号定稿写历史。
            XCTAssertEqual(c.stage.liveCaption.source, original)
            XCTAssertTrue(c.stage.currentSource.isEmpty)
            XCTAssertTrue(c.queue.pending.isEmpty)
            send(c, original, seq: 242, final: true)
            XCTAssertEqual(c.queue.pending.map(\.source), [original])
            let id = c.queue.pending.first!.id
            c.queue.completePending(id: id, target: "我本来会建议婚礼上那个对的称呼。", revision: 1)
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
            XCTAssertTrue(c.stage.currentCommitted)
            // 已上屏终稿收到同 key 新 revision 的 final：在译文就绪前不得改屏/清空旧译文。
            send(c, "We will meet at the airport.", seq: 1, final: true)
            XCTAssertEqual(c.stage.currentSource, "We will meet at the station.")
            XCTAssertEqual(c.stage.currentTarget, "我们在车站见。")
            XCTAssertTrue(c.stage.currentCommitted)
            XCTAssertEqual(c.queue.pending.map(\.source), ["We will meet at the airport."])
            c.queue.completePending(id: 1, target: "我们在机场见。", revision: 2)
            XCTAssertEqual(c.stage.currentSource, "We will meet at the airport.")
            XCTAssertEqual(c.stage.currentTarget, "我们在机场见。")
            XCTAssertTrue(c.stage.currentCommitted)
            XCTAssertTrue(c.stage.previousSource.isEmpty, "同句修订不得把旧版顶成上一句")
        }
    }

    func testVerifiedCorrectionsUpdateHistoryWithoutRewritingTheReadBlock() {
        withPipeline { c, overlay in
            c.gate.processVerification.enabled = true
            let station = ("We will meet at the station.", "我们在车站见。")
            let airport = ("We will meet at the airport.", "我们在机场见。")
            for (index, line) in [station, airport, station].enumerated() {
                send(c, line.0, seq: 1, final: true)
                XCTAssertEqual(c.queue.pending.map(\.source), [line.0])
                c.queue.completePending(id: 1, target: line.1, revision: index + 1)
                XCTAssertEqual(c.recorder.cues.map(\.source), [line.0])
                XCTAssertEqual(c.recorder.cues.map(\.target), [line.1])
                XCTAssertEqual(c.stage.liveCaption.target, station.1)
                XCTAssertEqual(c.stage.liveCaption.source, station.0)
                XCTAssertTrue(c.stage.currentCommitted)
            }
            XCTAssertTrue(overlay.replaceBlocks.isEmpty)
        }
    }

    func testDirectSwitchProtectsReadingAndSendsSettledCorrectionsToHistory() {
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
                // 已经读到的终稿保持原样，最终修正写入同一条历史。
                XCTAssertEqual(stage.currentSource, next)
                XCTAssertEqual(stage.currentTarget, "有人能赚到吗？")
                assertVisible(next, "有人能赚到吗？")
                c.queue.completePending(id: 2, target: "你们谁能赚这么多？", revision: 2)
                assertVisible(next, "有人能赚到吗？")
                XCTAssertEqual(c.recorder.cues.last?.target, "你们谁能赚这么多？")
                c.styleStore.style.transition.mode = .fade
                stage.refreshDisplayStyle()
                send(c, "We can try.", seq: 3, final: true)
                c.queue.completePending(id: 3, target: "我们可以试试。", revision: 1)
                assertVisible("We can try.", "我们可以试试。")
                XCTAssertEqual(overlay.replaceBlocks.count, 1)
                XCTAssertEqual(stage.liveCaption.previousSource, next)
                XCTAssertEqual(stage.liveCaption.previousTarget, "有人能赚到吗？")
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

    func testTargetOnlyCutKeepsFirstTranslationVisibleUntilNextTranslationReady() {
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
            XCTAssertEqual(c.stage.currentSource, first)
            // 第二句译文未到：屏上仍完整显示第一句，绝不切成空译文行。
            XCTAssertEqual(c.queue.pending.map(\.source), [next])
            c.queue.completePending(id: 2, target: "有人能赚到吗？", revision: 1)
            XCTAssertEqual(c.stage.currentSource, next)
            XCTAssertEqual(c.stage.liveCaption.target, draft)
            clock.value += 3
            c.stage.pushOverlayContent()
            XCTAssertEqual(c.stage.liveCaption.target, "有人能赚到吗？")
            XCTAssertTrue(c.stage.previousSource.isEmpty)
        }
    }

    func testSwitchingToMoveUpWhileNextTranslationPendingNeverShowsEmptyCaption() {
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
            // 阶段1：下一句定稿译文未就绪时，不顶行、不切换为空译文行；第一句保持完整可读。
            XCTAssertEqual(overlay.replaceBlocks.count, 0)
            XCTAssertTrue(c.stage.liveCaption.previousTarget.isEmpty)
            XCTAssertEqual(c.stage.liveCaption.source, first)
            XCTAssertEqual(c.stage.liveCaption.target, draft)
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
