import RTCore
import XCTest
import RTASR
import RTModel
import RTStyle
import RTTranslation
@testable import RTPipeline

@MainActor
final class ProgressiveCaptionTests: XCTestCase {
    private func pipeline(_ run: (PipelineCoordinator, FakeClock) -> Void) {
        TestSupport.bootstrapLog()
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        let c = PipelineCoordinator(settings: settings, engine: TranslationEngine(),
                                    styleStore: TestSupport.makeStyleStore(),
                                    overlay: FakeOverlay(), speechOutput: SpeechOutput())
        c.dispatcher.animProbeActive = true
        c.gate.processVerification.enabled = false
        let clock = FakeClock(100)
        c.stage.clock = clock
        c.stage.styleStore.style.transition.mode = .fade
        c.stage.styleStore.style.hold.keepPrevious = true
        c.stage.styleStore.style.showSource = true
        c.stage.styleStore.style.showTarget = true
        defer {
            c.queue.queueTick?.cancel()
            c.stage.clearOnScreen()
        }
        run(c, clock)
    }

    private func key(_ seq: Int, epoch: Int = 1) -> UtteranceKey {
        UtteranceKey(sessionID: "session", streamEpoch: epoch, audioStartMs: 0, audioEndMs: 900, seq: seq)
    }

    private func meta(_ seq: Int, _ rev: Int = 1, final: Bool = false,
                      boundary: String = "", epoch: Int = 1) -> UtteranceMeta {
        UtteranceMeta(streamEpoch: epoch, seq: seq, audioStartMs: 0, audioEndMs: rev * 800,
                      revision: rev, sentenceState: final ? .stableFinal : .provisional,
                      boundaryReason: boundary)
    }

    func testReadingTimeStartsWithTranslationAndProtectsPrevious() {
        pipeline { c, clock in
            let r = c.stage.reader!
            r.receive("Welcome.", key: key(1), meta: meta(1, final: true))
            clock.value += 0.8
            r.receive("How are you?", key: key(2), meta: meta(2, final: true))
            XCTAssertEqual(c.stage.liveCaption.previousSource, "Welcome.")
            clock.value += 0.4
            r.complete(key(1), source: "Welcome.", target: "欢迎。")
            r.complete(key(1), source: "Welcome.", target: "欢迎大家。")
            r.complete(key(2), source: "Welcome.", target: "错位。")
            XCTAssertTrue(c.stage.liveCaption.target.isEmpty)
            clock.value += 1.1
            r.receive("All good.", key: key(3), meta: meta(3, final: true))
            XCTAssertEqual(c.stage.liveCaption.previousTarget, "欢迎。")
            XCTAssertEqual(c.stage.liveCaption.source, "How are you?")
            clock.value += 0.11
            r.refresh()
            XCTAssertEqual(c.stage.liveCaption.source, "All good.")
            XCTAssertEqual(c.stage.liveCaption.previousSource, "How are you?")
            r.complete(key(1), source: "Welcome.", target: "过时。")
            XCTAssertTrue(c.stage.liveCaption.previousTarget.isEmpty)
        }
    }

    func testSameAcousticSegmentAdvancesWithoutRepeatingFrozenPrefix() {
        pipeline { c, _ in
            let r = c.stage.reader!
            r.receive("The report is ready.", key: key(1), meta: meta(1))
            let id = c.stage.liveCaption.readingID
            r.receive("The report is ready. Check page two.", key: key(1), meta: meta(1, 2))
            XCTAssertEqual(c.stage.liveCaption.previousReadingID, id)
            XCTAssertNotEqual(c.stage.liveCaption.readingID, id)
            XCTAssertEqual(c.stage.liveCaption.source, "Check page two.")
            XCTAssertEqual(c.stage.liveCaption.previousSource, "The report is ready.")
            r.receive("Late draft", key: key(1), meta: meta(1, 1))
            XCTAssertEqual(c.stage.liveCaption.source, "Check page two.")
            XCTAssertTrue(c.recorder.cues.isEmpty)
        }
    }

    func testExpiredCaptionIsNotResurrectedByDelayedFinal() {
        pipeline { c, clock in
            let r = c.stage.reader!
            r.receive("Take your time.", key: key(1), meta: meta(1))
            clock.value += 15
            r.refresh()
            XCTAssertTrue(c.stage.liveCaption.source.isEmpty)
            r.receive("Take your time.", key: key(1), meta: meta(1, 2, final: true))
            r.complete(key(1), source: "Take your time.", target: "慢慢来。")
            XCTAssertTrue(c.stage.liveCaption.source.isEmpty)
        }
    }

    func testMaxDurationMovesAnAlreadyReadSuffixWithoutReplay() {
        pipeline { c, clock in
            let r = c.stage.reader!
            let first = "First sentence ends."
            let middle = "Second sentence ends."
            let tail = "The next part"
            r.receive(first, key: key(1), meta: meta(1))
            r.receive(first + " " + middle, key: key(1), meta: meta(1, 2))
            clock.value += 1.6
            r.receive([first, middle, tail].joined(separator: " "), key: key(1), meta: meta(1, 3))
            let lastID = c.stage.liveCaption.readingID
            r.receive(first, key: key(1), meta: meta(1, 4, final: true, boundary: "max_duration"))
            r.receive(middle + " " + tail + " continues.", key: key(2), meta: meta(2))
            XCTAssertEqual(c.stage.liveCaption.source, tail + " continues.")
            XCTAssertEqual(c.stage.liveCaption.readingID, lastID)
            XCTAssertEqual(c.stage.liveCaption.previousSource, middle)
        }
    }

    func testLateRevisionAndOldEpochCannotReplaceNewAudio() {
        pipeline { c, _ in
            let r = c.stage.reader!
            r.receive("New session.", key: key(1, epoch: 2), meta: meta(1, 2, final: true, epoch: 2))
            r.receive("Previous one.", key: key(10), meta: meta(10))
            r.receive("Stale.", key: key(1, epoch: 2), meta: meta(1, 1, epoch: 2))
            XCTAssertEqual(c.stage.liveCaption.source, "New session.")
            c.beginNewListeningSession()
            r.complete(key(1, epoch: 2), source: "New session.", target: "旧译文。")
            XCTAssertTrue(c.stage.liveCaption.target.isEmpty)
        }
    }

    func testConcurrentOriginsMustHaveIndependentHealthStreaks() {
        let policy = FallbackPolicy(thresholdMs: 1500, failStreak: 2, recoverStreak: 2, trialIntervalSec: 1)
        let routing = AutoFallbackSwitch(side: "识别", policy: policy)
        let t = Date()
        XCTAssertEqual(routing.note(1600, now: t, origin: .mic), .none)
        XCTAssertEqual(routing.note(1700, now: t, origin: .system), .none)
        XCTAssertEqual(routing.note(300, now: t, origin: .mic), .none)
        _ = routing.note(1800, now: t, origin: .system)
        XCTAssertEqual(routing.phase, .fallback)
        XCTAssertTrue(routing.beginProbe(now: t.addingTimeInterval(2)))
        XCTAssertEqual(routing.note(100, origin: .mic), .none)
        XCTAssertEqual(routing.note(100, origin: .system), .none)
        XCTAssertEqual(routing.phase, .probing)
        _ = routing.note(200, origin: .system)
        XCTAssertEqual(routing.phase, .transformer)
    }

    func testStructuredRequestsCountFinalTimeoutsOnlyAndProbeForRecovery() async throws {
        let defaults = UserDefaults.standard
        let old = defaults.object(forKey: LocalLLMTranslator.simKey)
        defer { defaults.set(old, forKey: LocalLLMTranslator.simKey) }
        let e = TranslationEngine()
        let policy = FallbackPolicy(thresholdMs: 100, failStreak: 2, recoverStreak: 2, trialIntervalSec: 0.2)
        e.configure(runMode: .autoFallback, model: .qwen3_0_8b, policy: policy)
        e.setTransformerWarmedUpForProbe(true)
        LocalLLMTranslator.simulatedLatencyMs = 300
        let src = "Today we discuss the news."
        _ = try? await e.translate(TranslationRequest(text: src, priority: .preview))
        _ = try? await e.translate(TranslationRequest(text: src, priority: .final))
        XCTAssertEqual(e.mtPhase, .transformer)
        _ = try? await e.translate(TranslationRequest(text: src, priority: .final))
        XCTAssertEqual(e.mtPhase, .fallback)
        LocalLLMTranslator.simulatedLatencyMs = 8
        try await Task.sleep(nanoseconds: 260_000_000)
        let r = try await e.translateRouted(TranslationRequest(text: src, priority: .final))
        XCTAssertEqual(r.route, .transformer)
        XCTAssertEqual(e.mtPhase, .probing)
        _ = try await e.translate(TranslationRequest(text: src, priority: .final))
        XCTAssertEqual(e.mtPhase, .transformer)
    }
}
