import XCTest
import RTModel
import RTASR
import RTCore
import RTVerify
import RTTranslation
import RTPipeline
import RTStyle

@MainActor
final class HistoryReplayTests: XCTestCase {

    private func cue(_ source: String, at: Date = Date()) -> Cue {
        Cue(source: source, target: source, isFinal: true, spokenAt: at)
    }

    private func oldSentence(_ i: Int) -> String { "This is old sentence number \(i)." }
    private func newSentence(_ i: Int) -> String { "Brand new sentence number \(i)." }

    private func key(_ seq: Int, start: Int = 0, end: Int = 1000, epoch: Int = 0,
                     origin: CaptureSourceTag? = nil) -> UtteranceKey {
        UtteranceKey(sessionID: "test-session", origin: origin, streamEpoch: epoch,
                     audioStartMs: start, audioEndMs: end, seq: seq)
    }

    // HV-32 B-3/B-4：历史旧文本本身不再按指纹否决；同源同 epoch 重叠区间 + 回放候选才拒绝。
    func testAdmissionRejectsReplayCandidateAndOverlappingInterval() {
        let adm = SubtitleAdmissionService()
        for i in 1...30 { adm.registerHistory(text: oldSentence(i), utteranceKey: key(i, start: i * 1000, end: i * 1000 + 900)) }
        let replay = (10...30).map { oldSentence($0) }.joined(separator: " ")
        guard case .reject(let reason) = adm.admit(text: replay, gate: "test-replay", isReplayCandidate: true) else {
            return XCTFail("桥标记回放候选必须被准入层拒绝")
        }
        XCTAssertEqual(reason, .replaySameInterval)
        XCTAssertGreaterThanOrEqual(adm.stats.rejectedReplaySameInterval, 1)
        XCTAssertEqual(adm.stats.blockedNewUtteranceSameText, 0)
        XCTAssertEqual(adm.stats.rejectedDuplicateOccurrence, 0)

        // 同源、同 epoch、音频区间重叠且文本高度相似：不同 seq 也算同区间回放
        let firstKey = key(101, start: 10000, end: 11200)
        XCTAssertEqual(adm.admit(text: "Replay guarded line.", gate: "test", utteranceKey: firstKey), .accept)
        let overlapping = key(102, start: 10800, end: 12000)
        guard case .reject(let r2) = adm.admit(text: "Replay guarded line.", gate: "test", utteranceKey: overlapping) else {
            return XCTFail("重叠音频区间同文应判回放")
        }
        XCTAssertEqual(r2, .replaySameInterval)
    }

    // 新话语实例同文（副歌/重复说）放行；新实例分别分配新 HistoryMark。
    func testAdmissionAcceptsFreshAndSameTextNewOccurrences() {
        let adm = SubtitleAdmissionService()
        for i in 1...10 { adm.registerHistory(text: oldSentence(i), utteranceKey: key(i, start: i * 1000, end: i * 1000 + 500)) }
        let fresh = (1...4).map { newSentence($0) }.joined(separator: " ")
        XCTAssertEqual(adm.admit(text: fresh, gate: "test-fresh", utteranceKey: key(50, start: 60000, end: 64000)), .accept)
        // 历史里出现过的句子，新 key 新音频区间仍是新实例，允许准入
        let mixed = oldSentence(3) + " " + newSentence(1) + " " + oldSentence(4)
        XCTAssertEqual(adm.admit(text: mixed, gate: "test-new-instance", utteranceKey: key(51, start: 70000, end: 73000)), .accept)
        XCTAssertEqual(adm.admit(text: oldSentence(3), gate: "test-repeat-new", utteranceKey: key(52, start: 80000, end: 81000)), .accept)
        let m1 = adm.registerHistory(text: oldSentence(3), utteranceKey: key(50, start: 60000, end: 64000))
        let m2 = adm.registerHistory(text: oldSentence(3), utteranceKey: key(52, start: 80000, end: 81000))
        let m3 = adm.registerHistory(text: oldSentence(3), utteranceKey: key(53, start: 90000, end: 91000))
        XCTAssertNotNil(m1); XCTAssertNotNil(m2); XCTAssertNotNil(m3)
        XCTAssertNotEqual(m1?.id, m2?.id)
        XCTAssertNotEqual(m2?.id, m3?.id)
        XCTAssertEqual(adm.historyStore.markIDs(for: oldSentence(3)).count, 4, "历史 10 条里 1 条 + 新 3 条 = 同文 4 个不同 mark")
    }

    // 同一 UtteranceKey 重复到达/已入历史后再次进入 → 按实例拒绝，不按文本。
    func testSameOccurrenceRejectedAndMarkedOldObjectRejected() {
        let adm = SubtitleAdmissionService()
        let k = key(201, start: 1000, end: 1800)
        XCTAssertEqual(adm.admit(text: "好的。", origin: .system, gate: "test-occ", utteranceKey: k, isFinal: false), .accept)
        // 同实例 partial→final（未入历史）是同实例更新
        XCTAssertEqual(adm.admit(text: "好的。好的。", origin: .system, gate: "test-occ", utteranceKey: k, isFinal: true), .accept)
        // 同实例再次 final 重复到达 → duplicateOccurrence
        guard case .reject(let r1) = adm.admit(text: "好的。好的。", gate: "test-occ", utteranceKey: k, isFinal: true) else {
            return XCTFail("同 UtteranceKey final 重复应拒绝")
        }
        XCTAssertEqual(r1, .duplicateOccurrence)
        // 入历史后同实例任何入口再次进入 → markedInstance
        let mark = adm.registerHistory(text: "好的。好的。", origin: .system, utteranceKey: k)
        XCTAssertNotNil(mark)
        guard case .reject(let r2) = adm.admit(text: "好的。好的。", gate: "test-occ", utteranceKey: k, isFinal: true) else {
            return XCTFail("同 mark/同 key 已入历史应拒绝")
        }
        XCTAssertEqual(r2, .markedInstance)

        // 显式带标旧对象（mark 非 nil）从任何入口再进入 → markedInstance，即使 key 是新的
        let newKey = key(202, start: 5000, end: 5600)
        guard case .reject(let r3) = adm.admit(text: "好的。好的。", gate: "test-marked", utteranceKey: newKey, mark: mark) else {
            return XCTFail("显式带标旧对象应一律拒绝")
        }
        XCTAssertEqual(r3, .markedInstance)
        XCTAssertTrue(adm.blockIfMarked(mark, text: "好的。好的。", gate: "test-marked"))
        // 新 key 同文无带标 → 接受
        XCTAssertEqual(adm.admit(text: "好的。好的。", gate: "test-new", utteranceKey: newKey, isFinal: true), .accept)
    }

    // 短句同文新实例不再被拦（旧严格规则已删除，新规则按 key）。
    func testStrictShortRepeatedUtteranceAcceptedAsNewInstance() {
        let adm = SubtitleAdmissionService()
        for (i, text) in ["Okay.", "oh", "好的。"].enumerated() {
            let k = key(300 + i, start: i * 2000, end: i * 2000 + 800)
            XCTAssertEqual(adm.admit(text: text, gate: "short", utteranceKey: k, isFinal: true), .accept)
            XCTAssertNotNil(adm.registerHistory(text: text, utteranceKey: k))
            // 同文新 key（下一遍）
            let k2 = key(400 + i, start: i * 2000 + 3000, end: i * 2000 + 3800)
            XCTAssertEqual(adm.admit(text: text, gate: "short", utteranceKey: k2, isFinal: true), .accept)
            XCTAssertNotNil(adm.registerHistory(text: text, utteranceKey: k2))
        }
        XCTAssertEqual(adm.stats.blockedNewUtteranceSameText, 0)
        XCTAssertEqual(adm.stats.rejectedReplaySameInterval, 0)
        XCTAssertEqual(adm.historyStore.markIDs(for: "Okay.").count, 2)
    }

    // 队列：同文本新 utteranceKey 正常入队；带 mark 旧对象仍拒；同 key 重复才跳过。
    func testSentenceQueueUsesUtteranceKeyInsteadOfFuzzyHistoryDedup() {
        let queue = SentenceQueue(engine: TranslationEngine())
        let recorder = CueRecorder()
        queue.recorder = recorder
        queue.admission = recorder.admission
        queue.settings = SettingsStore(defaults: TestSupport.makeDefaults().defaults)
        queue.stage = SubtitleStage(settings: queue.settings, styleStore: TestSupport.makeStyleStore(),
                                    overlay: FakeOverlay())
        recorder.admission.registerHistory(text: "Already spoken sentence.")
        let k1 = key(501, start: 1000, end: 1800)
        queue.enqueueSettled("Already spoken sentence.", translate: false, verify: false, utteranceKey: k1)
        XCTAssertEqual(queue.pending.count, 1, "同文新实例应可入队")
        let orphan = HistoryMark(id: 999, fingerprint: HistoryMark.fingerprint("Old marked."), source: "Old marked.")
        queue.enqueueSettled("Old marked.", translate: false, verify: false, historyMark: orphan)
        XCTAssertEqual(queue.pending.count, 1, "带标旧对象仍应被拒")
        queue.enqueueSettled("A totally fresh sentence.", translate: false, verify: false, utteranceKey: key(502, start: 3000, end: 3900))
        XCTAssertEqual(queue.pending.count, 2)
        queue.queueTick?.cancel()
    }

    // 超长 final：新实例同文不因历史文本被丢；拆句上限 6；回放候选整段拒。
    func testOversizedFinalCapsSixAndRejectsReplayCandidate() {
        let gate = ProcessGateAdapter(engine: TranslationEngine())
        gate.admission = SubtitleAdmissionService()
        for i in 1...8 { gate.admission?.registerHistory(text: oldSentence(i)) }
        let mixed = (1...8).map { oldSentence($0) } + (1...5).map { newSentence($0) }
        let r = gate.filterOversizedFinal(mixed.joined(separator: " "))
        XCTAssertEqual(r.totalPieces, 13)
        XCTAssertEqual(r.droppedHistory, 0, "新实例同文不再按文本指纹丢弃")
        // HV-33 B-4：超长多句不截尾，逐句保留全部 13 句新实例
        XCTAssertEqual(r.pieces.count, 13)
        XCTAssertEqual(r.pieces.first, String(oldSentence(1).dropLast()))
        XCTAssertEqual(r.droppedOverLimit, 0)

        let allOld = (1...8).map { oldSentence($0) }.joined(separator: " ")
        let replay = gate.filterOversizedFinal(allOld, isReplayCandidate: true)
        XCTAssertTrue(replay.pieces.isEmpty, "桥回放候选超长块整段拒")
        XCTAssertEqual(replay.droppedHistory, 8)

        let freshGate = ProcessGateAdapter(engine: TranslationEngine())
        let eightNew = (1...8).map { newSentence($0) }.joined(separator: " ")
        let rNew = freshGate.filterOversizedFinal(eightNew)
        XCTAssertEqual(rNew.pieces.count, 8)
        XCTAssertEqual(rNew.pieces.first, String(newSentence(1).dropLast()))
        XCTAssertEqual(rNew.droppedOverLimit, 0)
    }

    // 超长段落分支：历史同文新实例正常走拆句；回放候选整段 drop。
    func testProcessSegGateAcceptsNewInstanceAndDropsReplayFlood() {
        let engine = TranslationEngine()
        let gate = ProcessGateAdapter(engine: engine)
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        let style = TestSupport.makeStyleStore()
        let stage = SubtitleStage(settings: settings, styleStore: style, overlay: FakeOverlay())
        let recorder = CueRecorder()
        let queue = SentenceQueue(engine: engine)
        gate.settings = settings; gate.stage = stage; gate.queue = queue; gate.recorder = recorder
        let pv = gate.processVerification
        let oldEnabled = pv.enabled
        defer { pv.enabled = oldEnabled }
        pv.suspendedForProbe = false
        pv.enabled = true
        pv.resetForProbe()

        let adm = SubtitleAdmissionService()
        gate.admission = adm
        for i in 1...12 { adm.registerHistory(text: oldSentence(i)) }
        let flood = (1...12).map { oldSentence($0) }.joined(separator: " ")
        guard case .drop = gate.processSegGate(flood, isReplayCandidate: true) else {
            return XCTFail("回放候选超长段落应整段丢弃")
        }
        XCTAssertGreaterThan(adm.stats.totalRejected, 0)
        // 新实例同文（非回放）不被文本指纹拒绝
        if case .drop = gate.processSegGate(flood) {
            XCTFail("新实例同文不应按历史文本丢弃")
        }
    }

    // handleMain：桥标记回放候选整段拒绝；无标记的新实例同文正常进入。
    func testHandleMainDropsReplayCandidateAndAllowsSameTextNewInstance() {
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        let engine = TranslationEngine()
        let style = TestSupport.makeStyleStore()
        let overlay = FakeOverlay()
        let coordinator = PipelineCoordinator(settings: settings, engine: engine, styleStore: style,
                                              overlay: overlay, speechOutput: SpeechOutput())
        let pv = coordinator.gate.processVerification
        let oldEnabled = pv.enabled
        defer { pv.enabled = oldEnabled }
        pv.suspendedForProbe = false
        pv.enabled = true

        let oldCues = (1...20).map { cue(oldSentence($0), at: Date()) }
        coordinator.recorder.cues = oldCues
        for c in oldCues { coordinator.admission.registerHistory(text: c.source, origin: .system) }
        let replay = (5...20).map { oldSentence($0) }.joined(separator: " ")
        let replayMeta = UtteranceMeta(streamEpoch: 3, seq: 1, audioStartMs: 0, audioEndMs: 12000, isReplayCandidate: true)
        coordinator.handle(.result(ASRResult(text: replay, rangeStart: 0, rangeEnd: 12,
                                             finalizationTime: 12, asrLatency: 0, isSettled: true,
                                             utterance: replayMeta)))
        XCTAssertEqual(coordinator.stage.currentSource, "")
        XCTAssertTrue(coordinator.queue.pending.isEmpty)
        XCTAssertFalse(overlay.contents.contains { !$0.target.isEmpty || !$0.source.isEmpty })
        XCTAssertGreaterThanOrEqual(coordinator.admission.stats.rejectedReplaySameInterval, 1)

        // 新实例同文本（非回放，新 epoch/seq/区间）应放行上屏
        let freshMeta = UtteranceMeta(streamEpoch: 4, seq: 1, audioStartMs: 0, audioEndMs: 1500, isReplayCandidate: false)
        coordinator.handle(.result(ASRResult(text: oldSentence(1), rangeStart: 0, rangeEnd: 1.5,
                                             finalizationTime: 1.5, asrLatency: 0, isSettled: true,
                                             utterance: freshMeta)))
        XCTAssertEqual(coordinator.stage.currentSource, oldSentence(1))
        coordinator.queue.queueTick?.cancel()
    }

    // 会话账本是唯一身份：上一场会话未登记的旧 cue 不参与模糊回放拦截
    func testUnmarkedPreviousCuesDoNotBlockNewSession() {
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        let coordinator = PipelineCoordinator(settings: settings, engine: TranslationEngine(),
                                              styleStore: TestSupport.makeStyleStore(),
                                              overlay: FakeOverlay(), speechOutput: SpeechOutput())
        coordinator.session.sessionStartedAt = Date()
        let old = (1...10).map { oldSentence($0) }.joined(separator: " ")
        coordinator.recorder.cues = (1...10).map {
            cue(oldSentence($0), at: Date().addingTimeInterval(-120))
        }
        XCTAssertEqual(coordinator.admission.admit(text: old, gate: "test-prev-session",
                                                   utteranceKey: key(901, start: 1000, end: 2000)), .accept)
    }
}
