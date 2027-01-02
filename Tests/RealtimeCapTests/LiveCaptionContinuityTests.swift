import Foundation
import XCTest
import RTCore
import RTModel
import RTStyle
import RTTranslation
@testable import RTPipeline

@MainActor
private final class LiveTranslationStub: TranslationPerforming {
    var calls = [String]()
    var translationIdentity: String { "live-test|zh-Hans" }
    func translate(_ text: String) async throws -> (String, Double) {
        calls.append(text)
        return (text.hasPrefix("We") ? "我们要走了。" : "他们来了。", 0.01)
    }
    func translate(_ request: TranslationRequest) async throws -> (String, Double) {
        try await translate(request.text)
    }
    func translateOffline(_ text: String) async throws -> (String, Double) { try await translate(text) }
    func noteBackend(_ s: String) {}
}

@MainActor
final class LiveCaptionContinuityTests: XCTestCase {
    private func key(_ seq: Int, _ origin: CaptureSourceTag? = nil) -> UtteranceKey {
        UtteranceKey(sessionID: "live", origin: origin, streamEpoch: 1,
                     audioStartMs: (seq - 1) * 1000, audioEndMs: seq * 1000, seq: seq)
    }

    private func event(_ seq: Int, revision: Int = 1, final: Bool = false, turn: String? = nil) -> UtteranceMeta {
        UtteranceMeta(streamEpoch: 1, seq: seq, audioStartMs: (seq - 1) * 1000, audioEndMs: seq * 1000,
                      revision: revision, sentenceState: final ? .stableFinal : .provisional,
                      boundaryReason: final ? "max_duration" : "", turnPrefix: turn)
    }

    private func withReader(_ run: (SubtitleStage, CaptionReader, FakeOverlay, FakeClock, LiveTranslationStub) async -> Void) async {
        TestSupport.bootstrapLog()
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.sourceLocale = "en-US"
        settings.targetLocale = "zh-Hans"
        let overlay = FakeOverlay()
        let stage = SubtitleStage(settings: settings, styleStore: TestSupport.makeStyleStore(), overlay: overlay)
        stage.styleStore.style.showSource = true
        stage.styleStore.style.showTarget = true
        stage.styleStore.style.hold.keepPrevious = true
        stage.styleStore.style.transition.mode = .fade
        let clock = FakeClock(100)
        stage.clock = clock
        let engine = LiveTranslationStub()
        let dispatcher = TranslationDispatcher(engine: engine)
        dispatcher.settings = settings
        dispatcher.stage = stage
        let reader = CaptionReader(stage: stage, dispatcher: dispatcher)
        stage.reader = reader
        defer {
            reader.reset()
            withExtendedLifetime(dispatcher) {}
        }
        await run(stage, reader, overlay, clock, engine)
    }

    private func waitFor(_ check: () -> Bool) async {
        for _ in 0..<100 where !check() { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(check())
    }

    func testReplacementIsAtomicInBilingualAndTargetOnly() async {
        for source in [true, false] {
            await withReader { stage, reader, overlay, _, _ in
                stage.styleStore.style.showSource = source
                reader.receive("We are leaving.", key: key(1), meta: event(1))
                await waitFor { stage.liveCaption.target == "我们要走了。" }
                let id = stage.liveCaption.readingID
                let count = overlay.contents.count
                reader.receive("They arrived.", key: key(1), meta: event(1, revision: 2))
                XCTAssertEqual(stage.liveCaption.source, "We are leaving.")
                XCTAssertEqual(stage.liveCaption.target, "我们要走了。")
                await waitFor { stage.liveCaption.target == "他们来了。" }
                XCTAssertEqual(stage.liveCaption.readingID, id)
                for frame in overlay.contents.dropFirst(count) {
                    XCTAssertFalse(frame.target.isEmpty)
                    XCTAssertEqual(frame.target, frame.source == "They arrived." ? "他们来了。" : "我们要走了。")
                }
                reader.receive("We are leaving.", key: key(1), meta: event(1))
                XCTAssertEqual(stage.liveCaption.source, "They arrived.")
            }
        }
    }

    func testOnlyLatestSourceEntersTheModelWhenDecodesArriveTogether() async {
        await withReader { stage, reader, _, _, engine in
            reader.receive("We", key: key(1), meta: event(1))
            reader.receive("We are", key: key(1), meta: event(1, revision: 2))
            reader.receive("We are leaving.", key: key(1), meta: event(1, revision: 3))
            XCTAssertEqual(stage.liveCaption.source, "We are leaving.")
            await waitFor { stage.liveCaption.target == "我们要走了。" }
            XCTAssertEqual(engine.calls, ["We are leaving."])
        }
    }

    func testFirstDecodeShowsBothBlocksAndQueuesThirdWithoutChargingReadingTime() async {
        await withReader { stage, reader, overlay, clock, engine in
            stage.styleStore.style.showTarget = false
            reader.receive("Ready? Yes. Let's go.", key: key(1), meta: event(1))
            XCTAssertEqual(overlay.replaceBlocks.count, 1)
            XCTAssertEqual(stage.liveCaption.previousSource, "Ready?")
            XCTAssertEqual(stage.liveCaption.source, "Yes.")
            let pending = stage.liveCaption.pendingSources
            XCTAssertEqual(pending.map(\.source), ["Let's go."])
            clock.value += 1.19
            reader.refresh()
            XCTAssertEqual(stage.liveCaption.previousSource, "Ready?")
            clock.value += 0.5
            reader.refresh()
            XCTAssertEqual(stage.liveCaption.readingID, pending.first?.id)
            XCTAssertTrue(stage.liveCaption.pendingSources.isEmpty)
            XCTAssertEqual(reader.skipped, 0)
            await Task.yield()
            XCTAssertTrue(engine.calls.isEmpty)
            stage.styleStore.style.showTarget = true
            reader.refresh()
            await waitFor { !engine.calls.isEmpty }
        }
    }

    func testForcedCutInsideOpenRowKeepsBothHalvesAndOneIdentity() async {
        await withReader { stage, reader, _, _, _ in
            stage.styleStore.style.showTarget = false
            reader.receive("We should send the report", key: key(1), meta: event(1))
            let id = stage.liveCaption.readingID
            reader.receive("We should send", key: key(1), meta: event(1, revision: 2, final: true))
            reader.receive("the report today", key: key(2), meta: event(2))
            XCTAssertEqual(stage.liveCaption.source, "We should send the report today")
            XCTAssertEqual(stage.liveCaption.readingID, id)
            reader.receive("the report today.", key: key(2), meta: event(2, revision: 2, final: true))
            XCTAssertEqual(stage.liveCaption.source, "We should send the report today.")
            XCTAssertEqual(stage.liveCaption.readingID, id)
            XCTAssertTrue(stage.liveCaption.previousSource.isEmpty)
        }
    }

    func testSpeakerTurnWithoutPunctuationAndIndependentCaptureLanes() async {
        await withReader { stage, reader, _, _, _ in
            stage.styleStore.style.showTarget = false
            reader.receive("are you ready let's go", key: key(1, .system), meta: event(1, turn: "are you ready"))
            reader.receive("one moment", key: key(1, .mic), meta: event(1))
            XCTAssertEqual(stage.liveCaption.source, "one moment")
            XCTAssertEqual(stage.liveCaption.previousSource, "are you ready")
            XCTAssertEqual(stage.liveCaption.pendingSources.first?.source, "let's go")
            XCTAssertEqual(stage.liveCaption.pendingSources.first?.origin, .system)
            XCTAssertEqual(stage.liveCaption.origin, .mic)
        }
    }

    func testCorrectionsBeforeFrozenBoundaryDoNotReplayTheParagraph() async {
        await withReader { stage, reader, _, _, _ in
            stage.styleStore.style.showTarget = false
            reader.receive("The first report. Reach, wait. I can", key: key(1), meta: event(1))
            let id = stage.liveCaption.pendingSources.first?.id
            reader.receive("The first report. Rich, wait. I can help.", key: key(1), meta: event(1, revision: 2))
            XCTAssertEqual(stage.liveCaption.pendingSources.map(\.source), ["I can help."])
            XCTAssertEqual(stage.liveCaption.pendingSources.first?.id, id)
            XCTAssertEqual(stage.liveCaption.source, "Reach, wait.")
            XCTAssertFalse(CueText.canExtendPreview(from: "he", to: "hello"))
        }
    }
}
