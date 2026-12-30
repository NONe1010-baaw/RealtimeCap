import XCTest
import RTModel
import RTVerify
import RTTranslation
import RTPipeline
import RTStyle

/// P0-1 翻译结果契约：长度只做标记不否决；空结果/失败落 failed 且不清掉已有有效译文；
/// 状态机区分 pending / placeholder / failed / translated / verified。
@MainActor
final class TranslationContractTests: XCTestCase {

    private struct Fixture {
        let queue: SentenceQueue
        let settings: SettingsStore
        let stage: SubtitleStage
        let recorder: CueRecorder
        let defaultsSuite: String

        @MainActor
        init() {
            TestSupport.bootstrapLog()
            let (defaults, suite) = TestSupport.makeDefaults()
            defaultsSuite = suite
            settings = SettingsStore(defaults: defaults)
            settings.runMode = .transformer
            stage = SubtitleStage(settings: settings, styleStore: TestSupport.makeStyleStore(), overlay: FakeOverlay())
            recorder = CueRecorder()
            queue = SentenceQueue(engine: TranslationEngine())
            queue.settings = settings
            queue.stage = stage
            queue.recorder = recorder
        }

        @MainActor
        func cleanup() {
            queue.queueTick?.cancel()
            queue.queueTick = nil
            stage.holdTask?.cancel()
            stage.holdTask = nil
            TestSupport.cleanDefaults(defaultsSuite)
        }
    }

    func testSuspiciousShortIsFlagOnlyNotRejection() {
        let source = "Hello everyone welcome to the show tonight"
        let short = "你好"
        XCTAssertTrue(ProcessVerifier.isSuspiciouslyShort(source: source, translation: short))
        let outcome = TranslationOutcome(
            text: short, elapsed: 0.1, route: .transformer, valid: true, degraded: false,
            flagged: true, status: .translated, reason: "suspicious_short", suspiciousShort: true
        )
        // 短译文只是 flag，仍然有效、可显示，不得因此否决或触发重复翻译。
        XCTAssertTrue(outcome.valid)
        XCTAssertTrue(outcome.isDisplayable)
        XCTAssertFalse(outcome.degraded)
        XCTAssertEqual(outcome.status, .translated)
        XCTAssertTrue(outcome.suspiciousShort)
    }

    func testEmptyAndFailureOutcomeDisplayability() {
        let empty = TranslationOutcome(text: "", elapsed: 0.05, route: .transformer, valid: false,
                                       degraded: false, flagged: false, status: .empty, reason: "empty_translation")
        XCTAssertFalse(empty.isDisplayable)
        let failed = TranslationOutcome.requestFailed(reason: "timeout")
        XCTAssertEqual(failed.status, .requestFailed)
        XCTAssertFalse(failed.isDisplayable)
        XCTAssertFalse(failed.valid)
        let rejected = TranslationOutcome(text: "x", elapsed: 0.05, route: .transformer, valid: false,
                                          degraded: false, flagged: true, status: .ruleRejected, reason: "gate")
        XCTAssertFalse(rejected.isDisplayable)
        let degraded = TranslationOutcome(text: "可用译文", elapsed: 0.05, route: .transformer, valid: false,
                                          degraded: true, flagged: false, status: .degraded, reason: "fallback")
        XCTAssertTrue(degraded.isDisplayable)
    }

    func testQueueStatesPendingPlaceholderFailedTranslatedVerified() {
        let f = Fixture()
        defer { f.cleanup() }
        let q = f.queue
        let stage = f.stage

        q.enqueueSettled("First sentence.", translate: false, verify: false)
        XCTAssertEqual(q.pending.first?.translationState, .pending)
        // 超时占位：原文上屏，状态 placeholder
        q.pending[0].settledAt = RuntimeClock.now() - SentenceQueue.queueTranslateTimeout - 1
        q.advanceQueue()
        XCTAssertEqual(q.currentSentenceID, 1)
        XCTAssertEqual(q.currentTranslationState, .placeholder)
        XCTAssertEqual(stage.currentTarget, "", "译文位只显示合法译文，不允许原文占位")
        XCTAssertEqual(stage.currentTargetState, .pending)
        XCTAssertTrue(stage.targetIsProvisional)

        // 定稿失败：落 failed，不伪造 degraded 有效译文
        q.completePending(id: 1, target: "", revision: 1, degraded: true, state: .failed, reason: "request_failed")
        XCTAssertEqual(q.currentTranslationState, .failed)
        XCTAssertEqual(stage.currentTarget, "", "失败时译文位仍为空，不回退原文")

        // 迟到的有效译文（同 revision）可覆盖 failed：原地补上，状态 verified
        q.completePending(id: 1, target: "第一句。", revision: 1, state: .verified)
        XCTAssertEqual(stage.currentTarget, "第一句。")
        XCTAssertEqual(q.currentTranslationState, .verified)
        XCTAssertEqual(q.currentTargetRevision, 1)
    }

    func testEmptyResultDoesNotClearExistingUsablePendingTranslation() {
        let f = Fixture()
        defer { f.cleanup() }
        let q = f.queue

        q.enqueueSettled("Alpha sentence.", translate: false, verify: false)
        q.enqueueSettled("Beta sentence.", translate: false, verify: false)
        // 第 2 句已有有效译文，随后的空/失败结果不得清空
        q.completePending(id: 2, target: "乙句", revision: 1, state: .translated)
        XCTAssertEqual(q.pending[1].target, "乙句")
        q.completePending(id: 2, target: "", revision: 1, degraded: true, state: .failed, reason: "late_empty")
        XCTAssertEqual(q.pending[1].target, "乙句")
        XCTAssertEqual(q.pending[1].translationState, .translated)
    }

    func testSameRevisionScreenTranslationNotOverwrittenByDuplicateFinal() {
        let f = Fixture()
        defer { f.cleanup() }
        let q = f.queue
        let stage = f.stage
        q.enqueueSettled("Gamma sentence.", translate: false, verify: false)
        q.completePending(id: 1, target: "伽马", revision: 1, state: .translated)
        XCTAssertEqual(stage.currentTarget, "伽马")
        XCTAssertEqual(q.currentTranslationState, .translated)
        // 同 revision 重复定稿不得覆盖
        q.completePending(id: 1, target: "重复译文", revision: 1, state: .translated)
        XCTAssertEqual(stage.currentTarget, "伽马")
        // 旧 revision 更不得覆盖
        q.completePending(id: 1, target: "旧译", revision: 0, state: .translated)
        XCTAssertEqual(stage.currentTarget, "伽马")
    }

    func testTranslationStatesRawValues() {
        XCTAssertEqual(PendingTranslationState.pending.rawValue, "pending")
        XCTAssertEqual(PendingTranslationState.placeholder.rawValue, "placeholder")
        XCTAssertEqual(PendingTranslationState.failed.rawValue, "failed")
        XCTAssertEqual(PendingTranslationState.translated.rawValue, "translated")
        XCTAssertEqual(PendingTranslationState.verified.rawValue, "verified")
    }
}