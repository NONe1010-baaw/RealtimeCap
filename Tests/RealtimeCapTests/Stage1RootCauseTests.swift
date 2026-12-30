import XCTest
import Foundation
import RTCore
@testable import RTModel
@testable import RTTranslation
@testable import RTASR
@testable import RTVerify
@testable import RTUI
@testable import RTPipeline
@testable import RTStyle

@MainActor
final class Stage1RootCauseTests: XCTestCase {

    private func makeCoordinator(target: String = "zh-Hans") -> (PipelineCoordinator, URL, String) {
        TestSupport.bootstrapLog()
        let (defaults, suite) = TestSupport.makeDefaults()
        let settings = SettingsStore(defaults: defaults)
        settings.sourceLocale = "en-US"
        settings.targetLocale = target
        let c = PipelineCoordinator(settings: settings, engine: TranslationEngine(),
                                    styleStore: TestSupport.makeStyleStore(),
                                    overlay: FakeOverlay(), speechOutput: SpeechOutput())
        c.gate.processVerification.enabled = false
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("rtcap-stage1-\(UUID().uuidString).txt")
        let log = SubtitleLog.testing(url: url)
        log.beginSession()
        c.recorder.subLog = log
        return (c, url, suite)
    }

    private func cleanup(_ c: PipelineCoordinator, _ url: URL, _ suite: String) {
        c.queue.queueTick?.cancel()
        c.stage.holdTask?.cancel()
        try? FileManager.default.removeItem(at: url)
        TestSupport.cleanDefaults(suite)
    }

    // MARK: - P0-1：停止后再开始/重播同一视频，新会话同形 key 必须重新放行

    func testP01AdmissionBeginSessionAcceptsSameBridgeKeyShape() {
        let adm = SubtitleAdmissionService()
        let keyA = UtteranceKey(sessionID: "session-A", origin: nil, streamEpoch: 1,
                                audioStartMs: 0, audioEndMs: 500, seq: 2)
        XCTAssertEqual(adm.admit(text: "I teach chemistry.", utteranceKey: keyA, isFinal: true), .accept)
        adm.registerHistory(text: "I teach chemistry.", utteranceKey: keyA)
        // 同一会话同一实例重复到达仍必须拒绝（不变量不能被放宽）
        guard case .reject(let reason) = adm.admit(text: "I teach chemistry.", utteranceKey: keyA, isFinal: true) else {
            return XCTFail("同会话同 key 重复必须拒绝")
        }
        XCTAssertTrue(reason == .markedInstance || reason == .duplicateOccurrence)
        let rejectedBefore = adm.stats.totalRejected

        // 新监听会话：桥重新从 epoch=1/seq=2/audio=[0,500] 计数，仅 sessionID 换新
        adm.beginSession()
        let keyB = UtteranceKey(sessionID: "session-B", origin: nil, streamEpoch: 1,
                                audioStartMs: 0, audioEndMs: 500, seq: 2)
        XCTAssertEqual(adm.admit(text: "I teach chemistry.", utteranceKey: keyB, isFinal: true), .accept,
                       "新会话同形 key 必须接受，不能当成上一轮旧句")
        adm.registerHistory(text: "I teach chemistry.", utteranceKey: keyB)
        // 历史账本保留（不随新会话丢失），但同会话重复仍拒
        XCTAssertGreaterThanOrEqual(adm.historyStore.entries.count, 2)
        let afterAccept = adm.stats.totalRejected
        guard case .reject = adm.admit(text: "I teach chemistry.", utteranceKey: keyB, isFinal: true) else {
            return XCTFail("新会话内同 key 重复仍须拒绝")
        }
        XCTAssertEqual(adm.stats.totalRejected, afterAccept + 1)
        XCTAssertEqual(adm.stats.totalRejected - afterAccept, 1)
        XCTAssertGreaterThanOrEqual(adm.stats.accepted, 2)
        _ = rejectedBefore
    }

    func testP01CoordinatorBeginListeningSessionChangesIdentityAndAcceptsReplay() {
        let (c, url, suite) = makeCoordinator()
        defer { cleanup(c, url, suite) }
        let meta = UtteranceMeta(streamEpoch: 1, seq: 2, audioStartMs: 0, audioEndMs: 500,
                                 isReplayCandidate: false)
        let result = ASRResult(text: "I teach chemistry.", rangeStart: 0, rangeEnd: 0.5,
                               finalizationTime: 0.5, asrLatency: 0, isSettled: true, utterance: meta)
        c.handle(.result(result))
        XCTAssertEqual(c.stage.currentSource, "I teach chemistry.")
        guard let keyA = c.stage.currentUtteranceKey else { return XCTFail("应生成话语 key") }
        // 模拟第一轮这句已经入历史（准入层记录到访/历史状态）
        c.admission.registerHistory(text: "I teach chemistry.", utteranceKey: keyA)
        // 同轮重复经准入层直接拒绝
        guard case .reject = c.admission.admit(text: "I teach chemistry.", utteranceKey: keyA, isFinal: true) else {
            return XCTFail("同轮同 key 重复应拒绝")
        }

        // 模拟停止 → 再开始：清屏/清 pending，开始监听换新会话身份
        c.queue.queueTick?.cancel()
        c.queue.pending.removeAll()
        c.stage.clearOnScreen()
        c.beginListeningSession()
        let keyB = c.makeUtteranceKey(origin: nil, meta: meta, rangeStart: 0, rangeEnd: 0.5, isSettled: true)
        XCTAssertNotEqual(keyA.sessionID, keyB.sessionID, "每次监听会话必须换新 sessionID")
        XCTAssertEqual(keyA.streamEpoch, keyB.streamEpoch)
        XCTAssertEqual(keyA.seq, keyB.seq)
        XCTAssertEqual(keyA.audioStartMs, keyB.audioStartMs)
        XCTAssertEqual(keyA.audioEndMs, keyB.audioEndMs)

        let rejectedBefore = c.admission.stats.totalRejected
        c.handle(.result(result))
        XCTAssertEqual(c.stage.currentSource, "I teach chemistry.", "第二轮同视频同形字幕必须重新显示，不能静默拒收")
        XCTAssertEqual(c.admission.stats.totalRejected, rejectedBefore, "第二轮同形 final 不应再触发 markedInstance/replay")
        XCTAssertEqual(c.queue.pending.count, 1, "新会话 final 必须入队")
    }

    // MARK: - P0-2：草稿行稳定身份，原位更新一条；迟到终稿只升同一行

    func testP02DraftThenLateFinalizeKeepsSingleHistoryRowAndLogLine() {
        let (c, url, suite) = makeCoordinator()
        defer { cleanup(c, url, suite) }
        let src = "Recently, I showed this to my students."
        let key = UtteranceKey(sessionID: "s", origin: nil, streamEpoch: 1,
                               audioStartMs: 0, audioEndMs: 1500, seq: 7)
        c.stage.currentSource = src
        c.stage.currentTarget = ""
        c.stage.targetIsProvisional = true
        c.stage.currentSentenceState = .stableFinal
        c.stage.currentSourceFinal = true
        c.stage.currentUtteranceKey = key
        c.queue.currentSentenceID = 7
        c.queue.currentSourceRevision = 1

        // 1.5s 超时先上屏：草稿行
        c.commitCurrent(final: false, performScreenTransition: false)
        XCTAssertEqual(c.recorder.cues.count, 1)
        XCTAssertFalse(c.recorder.cues[0].isFinal)
        XCTAssertFalse(c.recorder.cues[0].isVisibleInHistory, "空译文草稿不得在历史列表露成纯英文行")
        XCTAssertEqual(c.recorder.subLog.lineCount, 1)

        // 队列正式上屏同一句（同 key / 同句号）：不得追加第二条草稿
        c.stage.currentSource = src
        c.stage.currentTarget = ""
        c.stage.targetIsProvisional = true
        c.stage.currentSentenceState = .stableFinal
        c.stage.currentSourceFinal = true
        c.stage.currentUtteranceKey = key
        c.queue.currentSentenceID = 7
        c.commitCurrent(final: false, leaveOnScreen: true)
        XCTAssertEqual(c.recorder.cues.count, 1, "同一句重复提交草稿必须原位更新")
        XCTAssertEqual(c.recorder.subLog.lineCount, 1, "落盘流水同一句只允许一行")

        // 译文迟到：只升级同一条
        XCTAssertTrue(c.recorder.finalizeHistory(sentenceID: 7, target: "最近，我把这个给我的学生们看了。", revision: 1))
        XCTAssertEqual(c.recorder.cues.count, 1, "终稿不得新增行")
        XCTAssertTrue(c.recorder.cues[0].isFinal)
        XCTAssertTrue(c.recorder.cues[0].isVisibleInHistory)
        XCTAssertEqual(c.recorder.cues[0].target, "最近，我把这个给我的学生们看了。")
        XCTAssertNotNil(c.recorder.cues[0].historyMark)
        let rows = c.recorder.subLog.snapshot()
        XCTAssertEqual(rows.count, 1, "磁盘流水不得残留重复草稿行")
        XCTAssertEqual(rows.first?.target, "最近，我把这个给我的学生们看了。")
        XCTAssertNotNil(rows.first?.markID)
    }

    func testP02DraftWithNilSentenceIDUsesUtteranceKeyAndAdoptsSentenceIDLater() {
        let (c, url, suite) = makeCoordinator()
        defer { cleanup(c, url, suite) }
        let src = "Some people nodding yes."
        let key = UtteranceKey(sessionID: "s", origin: nil, streamEpoch: 1,
                               audioStartMs: 10000, audioEndMs: 11000, seq: 8)
        c.stage.currentSource = src
        c.stage.currentTarget = ""
        c.stage.targetIsProvisional = true
        c.stage.currentSentenceState = .stableFinal
        c.stage.currentSourceFinal = true
        c.stage.currentUtteranceKey = key
        c.queue.currentSentenceID = nil
        c.queue.shownSentenceID = nil

        // pushCurrentUp 清掉 queue.currentSentenceID 后提交的草稿：只能靠 UtteranceKey 认回同一行
        c.commitCurrent(final: false, performScreenTransition: false)
        XCTAssertEqual(c.recorder.cues.count, 1)
        XCTAssertNil(c.recorder.cues[0].sentenceID)
        c.commitCurrent(final: false, performScreenTransition: false)
        XCTAssertEqual(c.recorder.cues.count, 1, "sentenceID 为 nil 时也必须按 utteranceKey 原位更新")
        XCTAssertEqual(c.recorder.subLog.lineCount, 1)

        // 队列后来正式上屏，补上句号 9；仍是同一行
        c.queue.currentSentenceID = 9
        c.queue.shownSentenceID = 9
        c.commitCurrent(final: false, leaveOnScreen: true)
        XCTAssertEqual(c.recorder.cues.count, 1)
        XCTAssertEqual(c.recorder.cues[0].sentenceID, 9)
        XCTAssertTrue(c.recorder.finalizeHistory(sentenceID: 9, target: "有些人点头说是。", revision: 1))
        XCTAssertEqual(c.recorder.cues.count, 1)
        XCTAssertTrue(c.recorder.cues[0].isFinal)
        XCTAssertEqual(c.recorder.cues[0].target, "有些人点头说是。")
    }

    func testP02SameTextDifferentUtterancesNeverMergeAndLegacySentenceIDStillDedupes() {
        let (c, url, suite) = makeCoordinator()
        defer { cleanup(c, url, suite) }
        let src = "Some people nodding yes."
        let k1 = UtteranceKey(sessionID: "s", origin: nil, streamEpoch: 1, audioStartMs: 0, audioEndMs: 500, seq: 1)
        let k2 = UtteranceKey(sessionID: "s", origin: nil, streamEpoch: 1, audioStartMs: 5000, audioEndMs: 5500, seq: 2)
        for (key, sid) in [(k1, 1), (k2, 2)] {
            c.stage.currentSource = src
            c.stage.currentTarget = ""
            c.stage.targetIsProvisional = true
            c.stage.currentSentenceState = .stableFinal
            c.stage.currentSourceFinal = true
            c.stage.currentUtteranceKey = key
            c.queue.currentSentenceID = sid
            c.commitCurrent(final: false, performScreenTransition: false)
        }
        XCTAssertEqual(c.recorder.cues.count, 2, "同文不同话语实例必须各自成行，不能按文本合并")
        XCTAssertEqual(c.recorder.subLog.lineCount, 2)
        // 只升级第二条（句号 2），第一条草稿不受影响
        XCTAssertTrue(c.recorder.finalizeHistory(sentenceID: 2, target: "有些人点头同意。", revision: 1))
        XCTAssertEqual(c.recorder.cues.count, 2)
        XCTAssertFalse(c.recorder.cues[0].isFinal)
        XCTAssertEqual(c.recorder.cues[0].target, "")
        XCTAssertFalse(c.recorder.cues[0].isVisibleInHistory)
        XCTAssertTrue(c.recorder.cues[1].isFinal)
        XCTAssertTrue(c.recorder.cues[1].isVisibleInHistory)

        // 旧探针无 utteranceKey：退回 sentenceID 去重，仍只占一行
        c.queue.currentSentenceID = 99
        c.stage.currentUtteranceKey = nil
        c.stage.currentSource = "Legacy line."
        c.stage.currentTarget = ""
        c.stage.targetIsProvisional = true
        c.stage.currentSentenceState = .stableFinal
        c.stage.currentSourceFinal = true
        c.commitCurrent(final: false, performScreenTransition: false)
        c.commitCurrent(final: false, performScreenTransition: false)
        XCTAssertEqual(c.recorder.cues.count, 3, "旧无 key 调用按 sentenceID 仍只占一行")
        XCTAssertEqual(c.recorder.subLog.lineCount, 3)
    }

    // MARK: - P1-3：空态跟随运行状态；状态栏延迟用终稿值且启停清零

    func testP13EmptyStageCopyFollowsLifecycleNotAlwaysStartGuide() {
        let live = StageEmptyCopy.make(displayState: .live, asrIssue: nil, asrDNSBroken: false,
                                       permissionHint: false, errorText: nil, captureNoneOn: false,
                                       stoppedHint: "播放视频或会议的声音后开始，当前这句的字幕和译文会显示在这里。",
                                       listeningHint: "正在聆听提示")
        XCTAssertEqual(live.title, "正在聆听…")
        XCTAssertEqual(live.description, "正在聆听提示")
        XCTAssertFalse(live.title.contains("开始播放"))
        XCTAssertFalse(live.description.contains("点按「开始」"))

        let paused = StageEmptyCopy.make(displayState: .paused, asrIssue: nil, asrDNSBroken: false,
                                         permissionHint: false, errorText: nil, captureNoneOn: false,
                                         stoppedHint: "stopped", listeningHint: "listening")
        XCTAssertEqual(paused.title, "已暂停")
        XCTAssertEqual(paused.description, "点按「继续」恢复监听")

        let stopped = StageEmptyCopy.make(displayState: .stopped, asrIssue: nil, asrDNSBroken: false,
                                          permissionHint: false, errorText: nil, captureNoneOn: false,
                                          stoppedHint: "stopped hint", listeningHint: "listening")
        XCTAssertEqual(stopped.title, "开始播放后点按「开始」")
        XCTAssertEqual(stopped.description, "stopped hint")

        // 优先分支不变：缺模型/权限提示/未选采集源仍优先于运行状态文案
        let issue = StageEmptyCopy.make(displayState: .stopped, asrIssue: "缺少识别模型", asrDNSBroken: true,
                                        permissionHint: false, errorText: nil, captureNoneOn: false,
                                        stoppedHint: "stopped", listeningHint: "listening")
        XCTAssertEqual(issue.title, "尚未就绪")
        XCTAssertTrue(issue.description.contains("缺少识别模型"))
        XCTAssertTrue(issue.description.contains("DNS"))
        let noSource = StageEmptyCopy.make(displayState: .live, asrIssue: nil, asrDNSBroken: false,
                                           permissionHint: false, errorText: nil, captureNoneOn: true,
                                           stoppedHint: "stopped", listeningHint: "listening")
        XCTAssertEqual(noSource.description, "先打开「电脑内部」或「外部」")
    }

    func testP13LatencySummaryUsesLastFinalMetricsAndResetsOnSessionChange() {
        let (c, url, suite) = makeCoordinator()
        defer { cleanup(c, url, suite) }
        c.stage.currentAsrMs = 12405
        c.stage.currentMtMs = 1312
        c.stage.lastFinalAsrMs = 420
        c.stage.lastFinalMtMs = 180
        XCTAssertEqual(c.stage.latencySummaryText, "上句 识别 420ms · 翻译 180ms")
        XCTAssertFalse(c.stage.latencySummaryText.contains("12405"), "partial 音频滞后不得进入状态栏延迟数字")

        // 流式 partial 只更新诊断 currentAsrMs，不得改写 status 的 lastFinalAsrMs
        c.handle(.result(ASRResult(text: "Hello", rangeStart: 0, rangeEnd: 0.5,
                                   finalizationTime: 0.5, asrLatency: 0, isSettled: false,
                                   utterance: UtteranceMeta(streamEpoch: 1, seq: 1,
                                                            audioStartMs: 0, audioEndMs: 500,
                                                            sentenceState: .provisional))))
        XCTAssertEqual(c.stage.lastFinalAsrMs, 420)

        // 新监听会话/停止后清零，不残留上一轮 12405ms/1312ms
        c.beginListeningSession()
        XCTAssertEqual(c.stage.currentAsrMs, 0)
        XCTAssertEqual(c.stage.currentMtMs, 0)
        XCTAssertEqual(c.stage.lastFinalAsrMs, 0)
        XCTAssertEqual(c.stage.lastFinalMtMs, 0)
        XCTAssertEqual(c.stage.latencySummaryText, "上句 识别 0ms · 翻译 0ms")
    }
}
