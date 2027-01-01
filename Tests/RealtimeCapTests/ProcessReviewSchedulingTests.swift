import XCTest
import Foundation
import RTModel
@testable import RTPipeline
import RTTranslation
import RTVerify
import RTStyle

@MainActor
final class ProcessReviewSchedulingTests: XCTestCase {

    func testReviewLevelsCoverDifferentRisksAndKeepTheSameCorrectionChecks() {
        func risks(_ level: ProcessReviewLevel, _ src: String, _ tgt: String,
                   lowConfidence: Bool = false) -> [ProcessReviewer.RiskKind] {
            ProcessReviewer.riskReasons(source: src, translation: tgt, ruleFlagged: false,
                                         lowConfidence: lowConfidence, level: level)
        }
        let long = "we went down to the river and then we walked along the path"
        let translation = "我们一路走到河边又沿着小路走。"
        XCTAssertEqual(risks(.high, long, translation), [.longSentence])
        XCTAssertTrue(risks(.high, "we met Alice near the river.", "我们在河边遇到爱丽丝。").contains(.properNoun))
        XCTAssertTrue(risks(.medium, long, translation).isEmpty)
        XCTAssertTrue(risks(.medium, long, translation, lowConfidence: true).contains(.lowConfidence))
        XCTAssertEqual(risks(.medium, "Good morning.", "早上好。"), [.shortUtterance])
        XCTAssertTrue(risks(.low, "Good morning.", "早上好。", lowConfidence: true).isEmpty)
        for level in ProcessReviewLevel.allCases {
            XCTAssertTrue(risks(level, "Meet me at 3:30.", "来找我。").contains(.numberMissing))
            XCTAssertTrue(risks(level, "", "").isEmpty)
            XCTAssertTrue(risks(level, long, long).isEmpty)
            let request = ProcessReviewer.Request(source: long, translation: translation,
                                                  sentenceID: 1, revision: 1, ruleFlagged: false, index: 1, level: level)
            XCTAssertEqual(request.stamped(now: 1, ttl: 8).withDeadline(12).level, level)
        }
    }

    func testReviewLevelIsPersistentAndAllFinalTranslationsEnterQueue() {
        let defaults = UserDefaults.standard
        let key = ProcessVerificationLog.reviewLevelKey
        let old = [key, ProcessVerificationLog.enabledKey, ProcessVerificationLog.reviewKey]
            .map { ($0, defaults.object(forKey: $0)) }
        defer { for (name, value) in old { defaults.set(value, forKey: name) } }
        defaults.removeObject(forKey: key)
        let engine = TranslationEngine()
        engine.configure(runMode: .transformer, model: .qwen3_0_8b, policy: .default)
        let gate = ProcessGateAdapter(engine: engine)
        let (settingsDefaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        gate.settings = SettingsStore(defaults: settingsDefaults)
        gate.settings.runMode = .transformer
        gate.settings.targetLocale = "zh-Hans"
        gate.installProcessReviewerWiring()
        gate.processReviewer.invoke = { _, _, _ in ("OK", 1) }
        gate.secondaryTranslator = nil
        defer { gate.processReviewer.resetStateForProbe() }
        let proc = gate.processVerification
        proc.enabled = true
        proc.reviewEnabled = true
        XCTAssertEqual(proc.reviewLevel, .medium)
        XCTAssertEqual(gate.reviewBudget.maxReviewsPerWindow, 1)
        let long = "we went down to the river and then we walked along the path"
        func send(_ id: Int, flagged: Bool = false) {
            gate.scheduleTranslationReview(source: long, translation: "我们一路走到河边又沿着小路走。",
                                           sentenceID: id, revision: 1, ruleFlagged: flagged)
        }
        // 阶段3：不再按风险/固定预算丢弃定稿；普通长句也进入复核队列。
        send(1)
        XCTAssertEqual(gate.reviewScheduledCount, 1, "无风险长句也必须有复核资格")
        proc.reviewLevel = .high
        XCTAssertEqual(ProcessVerificationLog().reviewLevel, .high)
        send(2); send(3); send(4)
        XCTAssertEqual(gate.reviewScheduledCount, 4)
        XCTAssertTrue(gate.reviewScheduledKeys.isSuperset(of: ["1#1", "2#1", "3#1", "4#1"]))
        proc.reviewLevel = .low
        send(5, flagged: true)
        XCTAssertEqual(gate.reviewScheduledCount, 5, "切档不得丢已排复核")
        send(6); send(7, flagged: true)
        XCTAssertEqual(gate.reviewScheduledCount, 7, "低档也不能把定稿挡在复核外")
        XCTAssertEqual(gate.reviewScheduledKeys.count, 7)
        send(2, flagged: true)
        XCTAssertEqual(gate.reviewScheduledCount, 7, "同句同 revision 只复核一次")
        defaults.set("unknown", forKey: key)
        XCTAssertEqual(ProcessVerificationLog().reviewLevel, .medium)
    }

    // 1) R2-4：短句/口语短句必须复核（不再被当普通清晰句跳过）；长且无风险信号才跳过。
    func testRiskTriggeredReviewOnly() {
        XCTAssertTrue(ProcessReviewer.shouldReview(source: "we met Alice near the river.",
                                                   translation: "我们在河边遇到爱丽丝。",
                                                   ruleFlagged: false, index: 1),
                      "短句（≤6 词）应进入复核")
        XCTAssertFalse(ProcessReviewer.shouldReview(
            source: "we went down to the river and then we walked along the path",
            translation: "我们一路走到河边又沿着小路走。", ruleFlagged: false, index: 5))
        XCTAssertTrue(ProcessReviewer.shouldReview(source: "I'm fine and it's ok.",
                                                   translation: "我没事，还行。", ruleFlagged: false, index: 10),
                      "口语短句应进入复核")
        XCTAssertTrue(ProcessReviewer.shouldReview(source: "No way.", translation: "这真是一句。",
                                                   ruleFlagged: false, index: 11))
        XCTAssertFalse(ProcessReviewer.shouldReview(
            source: "The weather today is pleasant and we plan to walk along the river after lunch.",
            translation: "今天天气不错，我们打算午饭后沿河散步。", ruleFlagged: false, index: 12))
        // 风险：规则 flagged / 低置信 / 数字时间缺失 / 语言不对 / 长度异常 / 重复句式
        XCTAssertTrue(ProcessReviewer.shouldReview(source: "Hello there.", translation: "你好。",
                                                   ruleFlagged: true, index: 1))
        XCTAssertTrue(ProcessReviewer.shouldReview(source: "Hello there.", translation: "你好。",
                                                   ruleFlagged: false, index: 1, lowConfidence: true))
        XCTAssertTrue(ProcessReviewer.shouldReview(source: "The meeting starts at 3:30 tomorrow afternoon.",
                                                   translation: "会议明天下午开始。",
                                                   ruleFlagged: false, index: 1))
        XCTAssertTrue(ProcessReviewer.shouldReview(source: "See you at five.", translation: "到时候见。",
                                                   ruleFlagged: false, index: 1))
        XCTAssertTrue(ProcessReviewer.shouldReview(source: "Hello there.", translation: "Bonjour.",
                                                   ruleFlagged: false, index: 1))
        XCTAssertTrue(ProcessReviewer.shouldReview(source: "I finally got my bag back.",
                                                   translation: "包。", ruleFlagged: false, index: 1))
        XCTAssertTrue(ProcessReviewer.shouldReview(source: "Okay.", translation: "好的好的好的好的。",
                                                   ruleFlagged: false, index: 1))
        // 短句即使是正常数字/时间表达也因 shortUtterance 送复核（复核会确认译文）；长且数字完整才跳过
        XCTAssertTrue(ProcessReviewer.shouldReview(source: "The meeting starts at 3:30.",
                                                   translation: "会议 3:30 开始。",
                                                   ruleFlagged: false, index: 1))
        XCTAssertFalse(ProcessReviewer.shouldReview(
            source: "The project review meeting starts at 3:30 tomorrow afternoon in the main hall.",
            translation: "项目评审会议明天下午 3:30 在主会场开始。",
            ruleFlagged: false, index: 1))
        XCTAssertTrue(ProcessReviewer.shouldReview(source: "Good morning.", translation: "早上好。",
                                                   ruleFlagged: false, index: 1),
                      "短问候语属于短句风险，需独立复核")
    }

    // 2) 预算控制：默认每 4 句最多 1 条复核（≤25%）；高精度模式可提高。
    func testReviewBudgetCapsAtQuarterByDefault() {
        var b = ProcessReviewer.ReviewBudget(maxRatio: 0.25, windowSize: 4)
        let decisions = (1...8).map { _ in b.record(isRisk: true) }
        XCTAssertEqual(decisions.filter { $0 }.count, 2)
        XCTAssertEqual(decisions, [true, false, false, false, true, false, false, false])
        var high = ProcessReviewer.ReviewBudget(maxRatio: 0.5, windowSize: 4)
        let hi = (1...4).map { _ in high.record(isRisk: true) }
        XCTAssertEqual(hi.filter { $0 }.count, 2)
    }

    // 3) 过期/翻页：句子已离开屏幕/历史或超过有效期，不发送、不采纳。
    func testStaleOrExpiredRequestIsNotSentNorAdopted() async {
        // 3a：已离开屏幕/历史 → consider 不发起
        let r1 = ProcessReviewer()
        let calls = ReviewProbeCounter()
        r1.canRun = { true }
        r1.isStillRelevant = { _ in false }
        r1.invoke = { _, _, _ in calls.inc(); return ("OK", 1) }
        r1.consider(.init(source: "The meeting starts at 3:30.", translation: "会议明天下午开始。",
                          sentenceID: 1, revision: 1, ruleFlagged: true, index: 1))
        XCTAssertEqual(calls.n, 0)
        XCTAssertEqual(r1.staleDroppedCount, 1)
        XCTAssertFalse(r1.isBusy)

        // 3b：发出去后句子翻页 + 超时 → 返回结果不通过/不采纳
        let r2 = ProcessReviewer()
        let adopt = ReviewProbeCounter()
        let passed = ReviewProbeCounter()
        var now: Double = 100
        var relevant = true
        r2.canRun = { true }
        r2.isTranslatorBusy = { false }
        r2.now = { now }
        r2.isStillRelevant = { _ in relevant }
        r2.invoke = { _, _, _ in
            try? await Task.sleep(nanoseconds: 150_000_000)
            return ("会议下午 3:30 开始。", 150)
        }
        r2.onAdopt = { _, _, _ in adopt.inc() }
        r2.onPass = { _, _ in passed.inc() }
        r2.consider(.init(source: "The meeting starts at 3:30.", translation: "会议下午开始。",
                          sentenceID: 2, revision: 1, ruleFlagged: true, index: 1,
                          createdAt: 100, deadline: 100.05))
        try? await Task.sleep(nanoseconds: 40_000_000)
        relevant = false
        now = 100.2
        try? await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(adopt.n, 0)
        XCTAssertEqual(passed.n, 0)
        XCTAssertEqual(r2.expiredCount, 1)

        // 3c：旧 revision 已不是屏幕/历史中的当前版本 → 不相关
        let engine = TranslationEngine()
        let gate = ProcessGateAdapter(engine: engine)
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        let stage = SubtitleStage(settings: settings, styleStore: TestSupport.makeStyleStore(), overlay: FakeOverlay())
        let recorder = CueRecorder()
        let queue = SentenceQueue(engine: engine)
        gate.settings = settings; gate.stage = stage; gate.queue = queue; gate.recorder = recorder
        queue.currentSentenceID = 7
        queue.currentSourceRevision = 2
        stage.currentSource = "Newer text."
        recorder.cues.append(Cue(source: "Newer text.", target: "更新的文本。", isFinal: true,
                                 sentenceID: 7, revision: 2))
        let staleRev = ProcessReviewer.Request(source: "Old text.", translation: "旧文本。",
                                               sentenceID: 7, revision: 1, ruleFlagged: true, index: 1)
        XCTAssertFalse(gate.isReviewRequestRelevant(staleRev))
        let current = ProcessReviewer.Request(source: "Newer text.", translation: "更新的文本。",
                                              sentenceID: 7, revision: 2, ruleFlagged: true, index: 2)
        XCTAssertTrue(gate.isReviewRequestRelevant(current))
    }

    // 4) 主链路不被阻塞：排复核同步返回，真正模型调用在后台异步进行。
    func testSchedulingDoesNotBlockMainTranslationPath() async {
        let engine = TranslationEngine()
        engine.configure(runMode: .transformer, model: .qwen3_0_8b, policy: .default)
        let gate = ProcessGateAdapter(engine: engine)
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.runMode = .transformer
        settings.targetLocale = "zh-Hans"
        let stage = SubtitleStage(settings: settings, styleStore: TestSupport.makeStyleStore(), overlay: FakeOverlay())
        let recorder = CueRecorder()
        let queue = SentenceQueue(engine: engine)
        gate.settings = settings; gate.stage = stage; gate.queue = queue; gate.recorder = recorder
        gate.installProcessReviewerWiring()
        let pv = gate.processVerification
        let oldEnabled = pv.enabled
        let oldReview = pv.reviewEnabled
        defer {
            pv.enabled = oldEnabled
            pv.reviewEnabled = oldReview
            gate.processReviewer.resetStateForProbe()
        }
        pv.enabled = true
        pv.reviewEnabled = true
        gate.secondaryTranslator = { _ in ("直译对照", 1) }
        queue.currentSentenceID = 11
        queue.currentSourceRevision = 1
        stage.currentSource = "The meeting starts at 3:30."
        gate.processReviewer.isTranslatorBusy = { false }
        gate.processReviewer.modelIsSmall = { false }
        gate.processReviewer.invoke = { _, _, _ in
            try? await Task.sleep(nanoseconds: 300_000_000)
            return ("OK", 300)
        }
        let t0 = Date()
        gate.scheduleTranslationReview(source: "The meeting starts at 3:30.",
                                       translation: "会议下午开始。",
                                       sentenceID: 11, revision: 1, ruleFlagged: true)
        let elapsed = Date().timeIntervalSince(t0)
        XCTAssertLessThan(elapsed, 0.05, "排复核不应阻塞定稿主链路")
        XCTAssertEqual(gate.reviewScheduledCount, 1)
        XCTAssertTrue(gate.processReviewer.isBusy)
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertTrue(gate.processReviewer.isBusy, "模型调用应仍异步在途")

        // 阶段3根因修复：固定 25% 预算不再丢掉后续风险句；它们进入队列，等当前复核完成后依次执行。
        for i in 0..<3 {
            let sid = 12 + i
            queue.currentSentenceID = sid
            queue.currentSourceRevision = 1
            let src = "The meeting starts at 3:3\(i)."
            stage.currentSource = src
            gate.scheduleTranslationReview(source: src, translation: "会议开始。",
                                           sentenceID: sid, revision: 1, ruleFlagged: true)
        }
        XCTAssertEqual(gate.reviewScheduledCount, 4, "后续 3 条风险句必须进入队列而不是被预算跳过")
        XCTAssertEqual(gate.reviewBudgetSkippedCount, 0)
    }

    // 阶段3回归：连发多句不能互相覆盖/被预算拒绝；当前句完成后队列里的候选都要依次复核。
    func testBurstReviewsQueueWithoutOverwriteOrBudgetDrop() async {
        let engine = TranslationEngine()
        engine.configure(runMode: .transformer, model: .qwen3_0_8b, policy: .default)
        let gate = ProcessGateAdapter(engine: engine)
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.runMode = .transformer
        settings.targetLocale = "zh-Hans"
        let stage = SubtitleStage(settings: settings, styleStore: TestSupport.makeStyleStore(), overlay: FakeOverlay())
        let recorder = CueRecorder()
        recorder.settings = settings
        gate.settings = settings; gate.stage = stage; gate.recorder = recorder
        for i in 0..<4 {
            recorder.cues.append(Cue(source: "No way.", target: "这真是一句。", isFinal: true,
                                     sentenceID: 30 + i, revision: 1))
        }
        gate.installProcessReviewerWiring()
        gate.reviewBudgetRatio = 0.5
        let pv = gate.processVerification
        let oldEnabled = pv.enabled
        let oldReview = pv.reviewEnabled
        pv.enabled = true
        pv.reviewEnabled = true
        gate.processReviewer.isTranslatorBusy = { false }
        gate.processReviewer.isASRBusy = { false }
        let calls = ReviewProbeCounter()
        gate.processReviewer.invoke = { _, _, _ in
            calls.inc()
            try? await Task.sleep(nanoseconds: 50_000_000)
            return ("OK", 50)
        }
        gate.secondaryTranslator = nil
        defer {
            pv.enabled = oldEnabled
            pv.reviewEnabled = oldReview
            gate.processReviewer.resetStateForProbe()
        }
        for i in 0..<4 {
            gate.scheduleTranslationReview(source: "No way.", translation: "这真是一句。",
                                           sentenceID: 30 + i, revision: 1, ruleFlagged: true)
        }
        XCTAssertEqual(gate.reviewScheduledCount, 4, "4 句都必须进入复核资格")
        XCTAssertEqual(gate.reviewBudgetSkippedCount, 0, "不得再按固定预算跳过")
        for _ in 0..<80 where calls.n < 4 {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(calls.n, 4, "排队候选必须全部依次执行，不能被新句覆盖")
        XCTAssertEqual(gate.processReviewer.scheduledCount, 4)
    }

}
