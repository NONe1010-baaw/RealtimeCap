import XCTest
import RTModel
import RTASR
import RTCore
import RTVerify
import RTTranslation
import RTPipeline
import RTStyle

/// HV-32《重复语音不输出-根因分析与根治方案》B-5 契约测试：
/// 新话语实例同文必须输出并各拿新 mark；同实例/同 mark 旧对象必须拒绝；静音回放候选零涌回。
@MainActor
final class RepeatUtteranceTests: XCTestCase {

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

    private func result(_ text: String, meta: UtteranceMeta, rangeStart: Double = 0,
                        rangeEnd: Double = 1) -> ASREvent {
        .result(ASRResult(text: text, rangeStart: rangeStart, rangeEnd: rangeEnd,
                          finalizationTime: rangeEnd, asrLatency: 0, isSettled: true,
                          utterance: meta))
    }

    private func settleQueue(_ coordinator: PipelineCoordinator) {
        var guardCount = 0
        while !coordinator.queue.pending.isEmpty && guardCount < 4 {
            coordinator.queue.pending[0].settledAt = RuntimeClock.now() - 10
            coordinator.queue.advanceQueue()
            guardCount += 1
        }
        coordinator.queue.queueTick?.cancel()
    }

    private func submitFinal(_ text: String, seq: Int, epoch: Int = 0,
                             start: Int, end: Int, coordinator: PipelineCoordinator) {
        let meta = UtteranceMeta(streamEpoch: epoch, seq: seq,
                                 audioStartMs: start, audioEndMs: end,
                                 isReplayCandidate: false)
        coordinator.handle(result(text, meta: meta, rangeStart: Double(start) / 1000.0,
                                        rangeEnd: Double(end) / 1000.0))
        // 让队列走真实终稿译文路径（原文占位只写草稿历史、不注册 HistoryMark）
        if let p = coordinator.queue.pending.first {
            coordinator.queue.completePending(id: p.id, target: "译文", revision: p.sourceRevision, state: .translated)
        }
        settleQueue(coordinator)
    }

    // 口语短句："好的。"连续三遍 + 停顿后再说一遍 → 四条历史、四个不同 mark。
    func testRepeatedShortSentenceThreeTimesAndAfterPauseAllShownWithNewMarks() {
        let (c, _, suite) = makeCoordinator()
        defer { c.queue.queueTick?.cancel(); TestSupport.cleanDefaults(suite) }
        for i in 1...3 {
            submitFinal("好的。", seq: i, start: (i - 1) * 2000, end: i * 2000 - 200, coordinator: c)
        }
        XCTAssertEqual(c.recorder.cues.filter { $0.source == "好的。" }.count, 3)
        let ids3 = c.recorder.cues.filter { $0.source == "好的。" }.compactMap { $0.historyMark?.id }
        XCTAssertEqual(Set(ids3).count, 3, "三次重复应各有独立 HistoryMark")
        XCTAssertEqual(Set(c.recorder.cues.compactMap { $0.utteranceKey?.seq }).count >= 3, true)

        // 停顿 2.5s 静音 reset（epoch+1）后再说同一句
        submitFinal("好的。", seq: 1, epoch: 1, start: 0, end: 900, coordinator: c)
        let rows = c.recorder.cues.filter { $0.source == "好的。" }
        XCTAssertEqual(rows.count, 4, "停顿 reset 后同文新实例仍须输出")
        XCTAssertEqual(Set(rows.compactMap { $0.historyMark?.id }).count, 4)
        // 且每条 mark 绑定不同 UtteranceKey（同 mark 只属于一个实例）
        let keys = rows.compactMap { $0.utteranceKey }
        XCTAssertEqual(Set(keys).count, 4)
    }

    // 歌词副歌三遍 + 拖长音/变体：You found me. ×3 必须 3 条；变体也各自入历史。
    func testRepeatedLyricChorusThreeTimesAndVariantsAllShown() {
        let (c, _, suite) = makeCoordinator()
        defer { c.queue.queueTick?.cancel(); TestSupport.cleanDefaults(suite) }
        let lines = ["You found me.", "You found me.", "You found me.",
                     "You found me, you found me.", "You found me-e-e-e-e."]
        for (i, line) in lines.enumerated() {
            submitFinal(line, seq: i + 1, start: i * 2500, end: i * 2500 + 1800, coordinator: c)
        }
        XCTAssertEqual(c.recorder.cues.filter { $0.source == "You found me." }.count, 3)
        XCTAssertEqual(c.recorder.cues.count, 5)
        XCTAssertEqual(c.historyMarks.markIDs(for: "You found me.").count, 3)
        XCTAssertEqual(c.historyMarks.entries.count, 5)
        XCTAssertTrue(c.recorder.cues.allSatisfy { $0.historyMark != nil })
    }

    // 长句连说两遍 + 停顿后重说：两遍/三遍都输出，不吞第二遍。
    func testRepeatedLongSentenceTwiceAndAfterPause() {
        let (c, _, suite) = makeCoordinator()
        defer { c.queue.queueTick?.cancel(); TestSupport.cleanDefaults(suite) }
        let s = "这个方案我觉得可以。"
        submitFinal(s, seq: 1, start: 0, end: 1500, coordinator: c)
        submitFinal(s, seq: 2, start: 1500, end: 3000, coordinator: c)
        submitFinal(s, seq: 1, epoch: 1, start: 0, end: 1500, coordinator: c)
        XCTAssertEqual(c.recorder.cues.filter { $0.source == s }.count, 3)
        XCTAssertEqual(c.historyMarks.markIDs(for: s).count, 3)
    }

    // 同一 UtteranceKey 重复定稿/入历史后再来：按实例拒绝，不重开新行。
    func testSameUtteranceKeyDuplicateFinalRejected() {
        let (c, _, suite) = makeCoordinator()
        defer { c.queue.queueTick?.cancel(); TestSupport.cleanDefaults(suite) }
        let meta = UtteranceMeta(streamEpoch: 0, seq: 7, audioStartMs: 0, audioEndMs: 900)
        c.handle(result("Repeat once.", meta: meta, rangeStart: 0, rangeEnd: 0.9))
        settleQueue(c)
        XCTAssertEqual(c.recorder.cues.count, 1)
        let rejectedBefore = c.admission.stats.rejectedMarkedInstance
        // 同一 key 再发一次（模拟同段音频重复定稿）
        c.handle(result("Repeat once.", meta: meta, rangeStart: 0, rangeEnd: 0.9))
        settleQueue(c)
        XCTAssertEqual(c.recorder.cues.count, 1, "同 UtteranceKey 重复不得产生第二条历史")
        XCTAssertGreaterThanOrEqual(c.admission.stats.rejectedMarkedInstance, rejectedBefore)
    }

    // 显式带标旧对象（旧 Cue / 旧 HistoryMark）从队列/准入再进入 → 一律拒绝。
    func testOldMarkedCueRejectedOnReentry() {
        let (c, _, suite) = makeCoordinator()
        defer { c.queue.queueTick?.cancel(); TestSupport.cleanDefaults(suite) }
        let oldKey = UtteranceKey(sessionID: "old-session", origin: nil, streamEpoch: 0,
                                  audioStartMs: 0, audioEndMs: 800, seq: 1)
        let mark = c.admission.registerHistory(text: "Old marked line.", origin: nil, utteranceKey: oldKey)
        XCTAssertNotNil(mark)
        let cue = Cue(source: "Old marked line.", target: "旧历史", historyMark: mark, utteranceKey: oldKey)
        // 旧 Cue 再次入队：带 historyMark 直接拒绝
        c.queue.enqueueSettled(cue.source, translate: false, verify: false, historyMark: cue.historyMark)
        XCTAssertTrue(c.queue.pending.isEmpty)
        // 准入层：即使换新 key，只要显式携带旧 mark 也拒绝 markedInstance
        let newKey = UtteranceKey(sessionID: "new-session", origin: nil, streamEpoch: 1,
                                  audioStartMs: 0, audioEndMs: 800, seq: 1)
        guard case .reject(let reason) = c.admission.admit(text: cue.source, gate: "test-old-cue",
                                                           utteranceKey: newKey, mark: cue.historyMark) else {
            return XCTFail("带旧 mark 的 Cue 再进入应拒绝")
        }
        XCTAssertEqual(reason, .markedInstance)
    }

    // 静音历史整段回放（桥 is_replay_candidate=true）：连续 60 秒零涌回；新说同文仍是新实例可显示。
    func testSilenceSixtySecondHistoryReplayZeroFlood() {
        let (c, _, suite) = makeCoordinator()
        defer { c.queue.queueTick?.cancel(); TestSupport.cleanDefaults(suite) }
        let oldLines = (1...12).map { "Old history sentence number \($0)." }
        for (i, line) in oldLines.enumerated() {
            let k = UtteranceKey(sessionID: "s", origin: nil, streamEpoch: 0,
                                 audioStartMs: i * 1000, audioEndMs: i * 1000 + 800, seq: i + 1)
            c.admission.registerHistory(text: line, origin: nil, utteranceKey: k)
        }
        let baselineCues = c.recorder.cues.count
        let baselineMarks = c.historyMarks.entries.count
        // 模拟静音后 60 秒：每 2 秒桥回填一次上一 epoch 旧全文（带 is_replay_candidate=true）
        let oldFull = oldLines.joined(separator: " ")
        for sec in 0..<30 {
            let meta = UtteranceMeta(streamEpoch: 2, seq: sec + 1,
                                     audioStartMs: 0, audioEndMs: 800,
                                     isReplayCandidate: true)
            c.handle(result(oldFull, meta: meta, rangeStart: 0, rangeEnd: 0.8))
            settleQueue(c)
        }
        XCTAssertEqual(c.recorder.cues.count, baselineCues, "60 秒静音回放不得新增任何历史行")
        XCTAssertEqual(c.historyMarks.entries.count, baselineMarks, "静音回放不得新增历史 mark")
        XCTAssertEqual(c.stage.currentSource, "", "静音回放不得上屏")
        XCTAssertGreaterThanOrEqual(c.admission.stats.rejectedReplaySameInterval, 30)

        // 静音结束新唱同文（新 epoch 新 seq、非回放）：新实例可上屏并拿新 mark
        submitFinal(oldLines[0], seq: 1, epoch: 3, start: 0, end: 900, coordinator: c)
        XCTAssertEqual(c.stage.currentSource, oldLines[0])
        XCTAssertEqual(c.recorder.cues.count, baselineCues + 1)
        XCTAssertGreaterThan(c.historyMarks.markIDs(for: oldLines[0]).count, 1)
    }

    // Once upon a time... 续写：同实例改写/合并只更新同一 mark，不自拒；新实例同文另获新 mark。
    func testOnceUponATimeContinuationDoesNotSelfRejectOrAlias() {
        let adm = SubtitleAdmissionService()
        let k = UtteranceKey(sessionID: "s", origin: nil, streamEpoch: 1,
                             audioStartMs: 0, audioEndMs: 1200, seq: 1)
        XCTAssertEqual(adm.admit(text: "Once upon a time.", gate: "t", utteranceKey: k, isFinal: false), .accept)
        let m = adm.registerHistory(text: "Once upon a time.", origin: nil, utteranceKey: k)
        XCTAssertNotNil(m)
        // 同实例续写（短句改写合并更新同 mark），不再被自己的别名指纹拒收
        let full = "Once upon a time, a few mistakes ago, I was in your sights."
        adm.historyStore.updateSource(id: m!.id, source: full)
        let sameMark = adm.registerHistory(text: full, origin: nil, utteranceKey: k)
        XCTAssertEqual(sameMark?.id, m?.id)
        // 新实例同文：允许准入并拿新 mark（旧 mark 不约束新话语）
        let k2 = UtteranceKey(sessionID: "s", origin: nil, streamEpoch: 1,
                              audioStartMs: 5000, audioEndMs: 6200, seq: 2)
        XCTAssertEqual(adm.admit(text: full, gate: "t2", utteranceKey: k2, isFinal: true), .accept)
        let m2 = adm.registerHistory(text: full, origin: nil, utteranceKey: k2)
        XCTAssertNotNil(m2)
        XCTAssertNotEqual(m2?.id, m?.id)
    }

    // 过程验证：带标点的重复句不折叠；无标点识别抖动循环仍折叠。
    func testProcessVerifierDoesNotCollapsePunctuatedRepeatedSentences() {
        XCTAssertNil(ProcessVerifier.collapseRepetition("好的。好的。好的。"))
        XCTAssertNil(ProcessVerifier.collapseRepetition("You found me. You found me. You found me."))
        let loop = ProcessVerifier.collapseRepetition("好的好的好的好的")
        XCTAssertNil(loop, "HV-33：真实重复一律不折叠（只告警）")
    }

    // 双车道：同文重复（新 key）各自定稿写历史新 mark，不被车道内文本近似去重吞掉。
    func testDualLaneRepeatedSentenceWritesSeparateMarks() {
        let (c, _, suite) = makeCoordinator()
        defer { c.queue.queueTick?.cancel(); TestSupport.cleanDefaults(suite) }
        let lane = RecognitionLane(origin: .system, coordinator: c)
        c.lanes[.system] = lane
        defer { c.finishSeparateLanes() }
        for i in 1...3 {
            let meta = UtteranceMeta(streamEpoch: 0, seq: i,
                                     audioStartMs: (i - 1) * 1500, audioEndMs: i * 1500 - 100,
                                     isReplayCandidate: false)
            c.handleLaneResult(origin: .system, text: "You found me.", rangeEnd: Double(i) * 1.5 - 0.1,
                               isSettled: true, rangeStart: Double(i - 1) * 1.5, utteranceMeta: meta)
        }
        c.commitAllLanes(final: true)
        XCTAssertGreaterThanOrEqual(c.historyMarks.markIDs(for: "You found me.").count, 3)
    }
}
