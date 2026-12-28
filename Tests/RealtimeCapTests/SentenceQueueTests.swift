import XCTest
import RTModel
import RTTranslation
import RTStyle
import RTPipeline

@MainActor
final class SentenceQueueTests: XCTestCase {

    private struct Fixture {
        let queue: SentenceQueue
        let settings: SettingsStore
        let stage: SubtitleStage
        let overlay: FakeOverlay
        let recorder: CueRecorder
        let defaultsSuite: String

        @MainActor
        init() {
            TestSupport.bootstrapLog()
            let (defaults, suite) = TestSupport.makeDefaults()
            defaultsSuite = suite
            settings = SettingsStore(defaults: defaults)
            settings.runMode = .transformer
            let styleStore = TestSupport.makeStyleStore()
            overlay = FakeOverlay()
            stage = SubtitleStage(settings: settings, styleStore: styleStore, overlay: overlay)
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

    // MARK: - CueText 纯判据

    func testCueTextNormalizedAndNearDuplicate() {
        XCTAssertEqual(CueText.normalizedForCompare("Hello, world! "), "Helloworld")
        XCTAssertEqual(CueText.normalizedForCompare("你好，世界！"), "你好世界")
        XCTAssertEqual(CueText.normalizedForCompare(" ,.!? "), "")

        XCTAssertTrue(CueText.isNearDuplicate("水缸里有鱼", "龟缸里有鱼"))
        XCTAssertTrue(CueText.isNearDuplicate("Hello world.", "Hello world!"))
        XCTAssertFalse(CueText.isNearDuplicate("A short one", "A completely different sentence here"))
        XCTAssertFalse(CueText.isNearDuplicate("", "anything"))
        XCTAssertEqual(CueText.editDistance(Array("kitten"), Array("sitting")), 3)
        XCTAssertEqual(CueText.editDistance([], Array("abc")), 3)
    }

    func testCueTextMatchesSameCue() {
        XCTAssertTrue(CueText.matchesSameCue("Hello world.", "Hello world!"))
        XCTAssertTrue(CueText.matchesSameCue("Hello everyone welcome to", "Hello everyone welcome"))
        // 短前缀撞下一句：长度不足 8 不认
        XCTAssertFalse(CueText.matchesSameCue("Hi there", "Hi"))
        // 长度比例不足 0.8 不认
        XCTAssertFalse(CueText.matchesSameCue("Hello everyone welcome", "Hello everyone"))
        XCTAssertFalse(CueText.matchesSameCue("Alpha beta gamma", "Delta epsilon zeta"))
        XCTAssertFalse(CueText.matchesSameCue("", "Hello"))
    }

    // MARK: - 判重基准 / 重复定稿判据 / 短句改写判据

    func testNoteCommittedAndRecentWindow() {
        let f = Fixture()
        defer { f.cleanup() }
        let q = f.queue

        XCTAssertFalse(q.isRecentCommitted("Hello world."))
        q.noteCommitted("Hello world.")
        XCTAssertEqual(q.lastCommittedSource, "Hello world.")
        XCTAssertTrue(q.isRecentCommitted("Hello world."))
        XCTAssertTrue(q.isRecentCommitted("Hello, world!"))

        // 最多保留最近 3 条（按去掉标点空白后的 key 去重）
        q.noteCommitted("A")
        q.noteCommitted("B")
        q.noteCommitted("C")
        q.noteCommitted("D")
        XCTAssertEqual(q.recentCommits.count, 3)
        XCTAssertEqual(q.recentCommits.map(\.key), ["B", "C", "D"])
        XCTAssertFalse(q.isRecentCommitted("A"))
        XCTAssertTrue(q.isRecentCommitted("D"))

        // 重复提交同一句：移到末尾，不增加条数
        q.noteCommitted("B")
        XCTAssertEqual(q.recentCommits.map(\.key), ["C", "D", "B"])
        XCTAssertEqual(q.recentCommits.count, 3)

        // 超过 duplicateWindow(12s) 的记录不再算最近已提交
        q.recentCommits[0] = (source: "C", key: "C", at: RuntimeClock.now() - 20)
        XCTAssertFalse(q.isRecentCommitted("C"))
        XCTAssertTrue(q.isRecentCommitted("B"))
    }

    func testIsShortPrefixRewrite() {
        let f = Fixture()
        defer { f.cleanup() }
        let q = f.queue

        XCTAssertTrue(q.isShortPrefixRewrite(previous: "Hello there",
                                             incoming: "Hello there, my friend!"))
        XCTAssertFalse(q.isShortPrefixRewrite(previous: "Hi", incoming: "Hiya")) // 增量不足 4 字
        XCTAssertFalse(q.isShortPrefixRewrite(previous: "H", incoming: "Hello everyone")) // 原文不足 2 字
        XCTAssertFalse(q.isShortPrefixRewrite(previous: "Hello there",
                                              incoming: "Something completely different"))
        let longPrevious = String(repeating: "a", count: 25)
        XCTAssertFalse(q.isShortPrefixRewrite(previous: longPrevious,
                                              incoming: longPrevious + " more words"))
    }

    func testIsRepeatedSettled() {
        let f = Fixture()
        defer { f.cleanup() }
        let q = f.queue

        XCTAssertFalse(q.isRepeatedSettled("同一句", rangeEnd: 10.0))
        q.lastSettledText = "同一句"
        q.lastSettledRangeEnd = 10.0
        XCTAssertTrue(q.isRepeatedSettled("同一句", rangeEnd: 10.04))
        XCTAssertTrue(q.isRepeatedSettled("同一句", rangeEnd: 9.97))
        XCTAssertFalse(q.isRepeatedSettled("同一句", rangeEnd: 10.06))
        XCTAssertFalse(q.isRepeatedSettled("另一句", rangeEnd: 10.0))
    }

    // MARK: - 入队去重 / ID 复用

    func testEnqueueDedupeAndIDReuse() {
        let f = Fixture()
        defer { f.cleanup() }
        let q = f.queue
        let stage = f.stage

        q.enqueueSettled("First sentence.", translate: false, verify: false)
        XCTAssertEqual(q.pending.count, 1)
        XCTAssertEqual(q.pending.first?.id, 1)
        XCTAssertEqual(q.pending.first?.sourceRevision, 1)
        XCTAssertEqual(q.nextSentenceID, 2)
        XCTAssertEqual(q.pendingCount, 1)
        XCTAssertEqual(stage.backlogAlpha, 1)

        // 队尾同句跳过
        q.enqueueSettled("First sentence.", translate: false, verify: false)
        XCTAssertEqual(q.pending.count, 1)
        XCTAssertEqual(q.nextSentenceID, 2)

        q.enqueueSettled("Second sentence.", translate: false, verify: false)
        XCTAssertEqual(q.pending.count, 2)
        XCTAssertEqual(q.pending.last?.id, 2)
        XCTAssertEqual(q.nextSentenceID, 3)

        // 屏上已定稿同句跳过
        stage.currentCommitted = true
        stage.currentSource = "On screen."
        q.enqueueSettled("On screen.", translate: false, verify: false)
        XCTAssertEqual(q.pending.count, 2)
        XCTAssertEqual(q.nextSentenceID, 3)

        // 屏上未定稿的同一句：复用句号与版本号，不消耗新 ID
        stage.currentCommitted = false
        q.currentSentenceID = 42
        q.currentSourceRevision = 3
        q.enqueueSettled("On screen!", translate: false, verify: false)
        XCTAssertEqual(q.pending.count, 3)
        XCTAssertEqual(q.pending.last?.id, 42)
        XCTAssertEqual(q.pending.last?.sourceRevision, 3)
        XCTAssertEqual(q.nextSentenceID, 3)

        // 最近已提交过的同句跳过
        let before = q.pending.count
        q.noteCommitted("Already committed.")
        q.enqueueSettled("Already committed!", translate: false, verify: false)
        XCTAssertEqual(q.pending.count, before)
    }

    func testEnqueueWithPresetTargetShowsImmediately() {
        let f = Fixture()
        defer { f.cleanup() }
        let q = f.queue
        let stage = f.stage

        q.enqueueSettled("Preset sentence.", translate: false, presetTarget: "预译", verify: false)
        XCTAssertTrue(q.pending.isEmpty)
        XCTAssertEqual(q.currentSentenceID, 1)
        XCTAssertEqual(q.shownSentenceID, 1)
        XCTAssertEqual(q.currentSourceRevision, 1)
        XCTAssertEqual(q.currentTargetRevision, 1)
        XCTAssertEqual(stage.currentSource, "Preset sentence.")
        XCTAssertEqual(stage.currentTarget, "预译")
        XCTAssertFalse(stage.targetIsProvisional)
        XCTAssertFalse(stage.currentCommitted)
        XCTAssertEqual(q.pendingCount, 0)
    }

    // MARK: - 按 id 回填 / 版本校验 / 保序上屏

    func testCompletePendingRevisionChecksAndFIFOOrder() {
        let f = Fixture()
        defer { f.cleanup() }
        let q = f.queue
        let stage = f.stage

        q.enqueueSettled("Alpha sentence.", translate: false, verify: false)
        q.enqueueSettled("Beta sentence.", translate: false, verify: false)
        q.enqueueSettled("Gamma sentence.", translate: false, verify: false)
        XCTAssertEqual(q.pending.map(\.id), [1, 2, 3])
        XCTAssertEqual(q.pendingCount, 3)
        XCTAssertEqual(stage.backlogAlpha, 1)

        // 旧 revision 译文被丢弃
        q.completePending(id: 2, target: "旧乙", revision: 0)
        XCTAssertNil(q.pending[1].target)
        XCTAssertNil(q.pending[1].targetRevision)

        q.completePending(id: 2, target: "乙", revision: 1)
        XCTAssertEqual(q.pending[1].target, "乙")
        XCTAssertEqual(q.pending[1].targetRevision, 1)
        q.completePending(id: 2, target: "乙旧", revision: 0)
        XCTAssertEqual(q.pending[1].target, "乙")

        // 队首未就绪：后句先回填也不提前上屏
        XCTAssertEqual(stage.currentSource, "")
        XCTAssertEqual(q.pending.map(\.id), [1, 2, 3])

        // 队首就绪 → 按顺序先上第 1 句
        q.completePending(id: 1, target: "甲", revision: 1)
        XCTAssertEqual(q.pending.map(\.id), [2, 3])
        XCTAssertEqual(q.pendingCount, 2)
        XCTAssertEqual(q.currentSentenceID, 1)
        XCTAssertEqual(q.shownSentenceID, 1)
        XCTAssertEqual(q.currentSourceRevision, 1)
        XCTAssertEqual(q.currentTargetRevision, 1)
        XCTAssertEqual(stage.currentSource, "Alpha sentence.")
        XCTAssertEqual(stage.currentTarget, "甲")
        XCTAssertFalse(stage.targetIsProvisional)

        // 第 2 句已就绪 → 下一次推进直接上屏，顺序不乱
        q.advanceQueue()
        XCTAssertEqual(q.pending.map(\.id), [3])
        XCTAssertEqual(q.pendingCount, 1)
        XCTAssertEqual(q.currentSentenceID, 2)
        XCTAssertEqual(q.shownSentenceID, 2)
        XCTAssertEqual(stage.currentSource, "Beta sentence.")
        XCTAssertEqual(stage.currentTarget, "乙")

        // 第 3 句译文还没回且未超时 → 继续等
        q.advanceQueue()
        XCTAssertEqual(q.pending.map(\.id), [3])
        XCTAssertEqual(q.pendingCount, 1)

        q.completePending(id: 3, target: "丙", revision: 1)
        XCTAssertTrue(q.pending.isEmpty)
        XCTAssertEqual(q.currentSentenceID, 3)
        XCTAssertEqual(stage.currentSource, "Gamma sentence.")
        XCTAssertEqual(stage.currentTarget, "丙")
    }

    func testBacklogAlphaDropsAboveThresholdAndRestores() {
        let f = Fixture()
        defer { f.cleanup() }
        let q = f.queue
        let stage = f.stage

        // 阈值 3：第 4 句入队才降不透明度
        for i in 1...3 {
            q.enqueueSettled("Sentence number \(i).", translate: false, verify: false)
        }
        XCTAssertEqual(q.pendingCount, 3)
        XCTAssertEqual(stage.backlogAlpha, 1, accuracy: 1e-9)

        q.enqueueSettled("Sentence number 4.", translate: false, verify: false)
        XCTAssertEqual(q.pendingCount, 4)
        XCTAssertEqual(stage.backlogAlpha, SentenceQueue.backlogAlphaValue, accuracy: 1e-9)

        // 队首回填上屏后积压降到 3 → 恢复不透明度
        q.completePending(id: 1, target: "第一句", revision: 1)
        XCTAssertEqual(q.pendingCount, 3)
        XCTAssertEqual(stage.backlogAlpha, 1, accuracy: 1e-9)
    }

    func testTimeoutUsesSourcePlaceholderInTransformerMode() {
        let f = Fixture()
        defer { f.cleanup() }
        let q = f.queue
        let stage = f.stage

        q.enqueueSettled("Timeout sentence.", translate: false, verify: false)
        q.pending[0].settledAt = RuntimeClock.now() - SentenceQueue.queueTranslateTimeout - 1

        q.advanceQueue()
        XCTAssertTrue(q.pending.isEmpty)
        XCTAssertEqual(q.pendingCount, 0)
        XCTAssertEqual(q.currentSentenceID, 1)
        XCTAssertEqual(q.shownSentenceID, 1)
        XCTAssertEqual(q.currentSourceRevision, 1)
        XCTAssertEqual(q.currentTargetRevision, 0)
        XCTAssertEqual(stage.currentSource, "Timeout sentence.")
        XCTAssertEqual(stage.currentTarget, "Timeout sentence.")
        XCTAssertTrue(stage.targetIsProvisional)
        XCTAssertFalse(stage.currentCommitted)
        XCTAssertEqual(stage.fullShownAt, 0)
    }

    func testAutoFallbackTimeoutWaitsForMachineFallbackThenDegrades() {
        let f = Fixture()
        defer { f.cleanup() }
        f.settings.runMode = .autoFallback
        let q = f.queue
        let stage = f.stage

        q.enqueueSettled("Fallback sentence.", translate: false, verify: false)
        q.pending[0].settledAt = RuntimeClock.now() - SentenceQueue.queueTranslateTimeout - 1

        // 兜底机翻正在跑：队首留在队列里，不急着用原文占位
        q.pending[0].machineFallback = .running
        q.advanceQueue()
        XCTAssertEqual(q.pending.count, 1)
        XCTAssertEqual(stage.currentSource, "")

        // 兜底也失败：落回原文占位
        q.pending[0].machineFallback = .failed
        q.advanceQueue()
        XCTAssertTrue(q.pending.isEmpty)
        XCTAssertEqual(stage.currentSource, "Fallback sentence.")
        XCTAssertEqual(stage.currentTarget, "Fallback sentence.")
        XCTAssertTrue(stage.targetIsProvisional)
        XCTAssertEqual(q.currentTargetRevision, 0)
    }

    func testAdvanceQueueSkipsAlreadyCommittedHead() {
        let f = Fixture()
        defer { f.cleanup() }
        let q = f.queue
        let stage = f.stage

        q.enqueueSettled("Skip me.", translate: false, verify: false)
        q.pending[0].settledAt = RuntimeClock.now() - SentenceQueue.queueTranslateTimeout - 1
        q.noteCommitted("Skip me.")

        q.advanceQueue()
        XCTAssertTrue(q.pending.isEmpty)
        XCTAssertEqual(q.pendingCount, 0)
        XCTAssertEqual(stage.currentSource, "")
    }

    func testLateTranslationBackfillsShownSentenceAndCopiesToPrevious() {
        let f = Fixture()
        defer { f.cleanup() }
        let q = f.queue
        let stage = f.stage

        // 先用超时占位方式让 #1 停在屏上
        q.enqueueSettled("Late translation.", translate: false, verify: false)
        q.pending[0].settledAt = RuntimeClock.now() - SentenceQueue.queueTranslateTimeout - 1
        q.advanceQueue()
        XCTAssertTrue(stage.targetIsProvisional)
        XCTAssertEqual(stage.currentTarget, "Late translation.")
        XCTAssertEqual(stage.fullShownAt, 0)

        // 译文迟到：原地补到当前句
        q.completePending(id: 1, target: "迟到译文", revision: 1)
        XCTAssertEqual(stage.currentTarget, "迟到译文")
        XCTAssertFalse(stage.targetIsProvisional)
        XCTAssertEqual(q.currentTargetRevision, 1)
        XCTAssertGreaterThan(stage.fullShownAt, 0)

        // 比当前 targetRevision 旧的迟到结果被丢弃
        stage.currentTarget = "保留"
        q.completePending(id: 1, target: "更旧的译文", revision: 0)
        XCTAssertEqual(stage.currentTarget, "保留")

        // 上一句的译文迟到补到上一句
        q.previousSentenceID = 9
        q.previousSourceRevision = 2
        q.previousTargetRevision = 1
        stage.previousSource = "Previous sentence."
        stage.previousTarget = "旧上句"
        stage.previousTargetIsProvisional = true
        q.completePending(id: 9, target: "补上句", revision: 2)
        XCTAssertEqual(stage.previousTarget, "补上句")
        XCTAssertFalse(stage.previousTargetIsProvisional)
        XCTAssertEqual(q.previousTargetRevision, 2)

        // 上一句旧版本同样丢弃
        q.completePending(id: 9, target: "旧上句译文", revision: 1)
        XCTAssertEqual(stage.previousTarget, "补上句")
    }

    func testResetIDsForScreenClear() {
        let f = Fixture()
        defer { f.cleanup() }
        let q = f.queue
        q.currentSentenceID = 1
        q.previousSentenceID = 2
        q.shownSentenceID = 3
        q.currentSourceRevision = 4
        q.currentTargetRevision = 5
        q.previousSourceRevision = 6
        q.previousTargetRevision = 7

        q.resetIDsForScreenClear()
        XCTAssertNil(q.currentSentenceID)
        XCTAssertNil(q.previousSentenceID)
        XCTAssertNil(q.shownSentenceID)
        XCTAssertEqual(q.currentSourceRevision, 0)
        XCTAssertEqual(q.currentTargetRevision, 0)
        XCTAssertEqual(q.previousSourceRevision, 0)
        XCTAssertEqual(q.previousTargetRevision, 0)
    }
}