import XCTest
import RTCore
import RTModel
import RTPipeline
import RTASR
import RTTranslation
import RTStyle
import RTVerify

@MainActor
final class HistoryMarkTests: XCTestCase {

    private func tempDir(_ name: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rtcap-history-\(name)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // C：指纹归一化（大小写/全半角/标点/空白）一致；纯标点非空；空串空指纹
    func testFingerprintNormalization() {
        XCTAssertEqual(HistoryMark.fingerprint("Hello, World!"), HistoryMark.fingerprint("hello world"))
        XCTAssertEqual(HistoryMark.fingerprint("Ｈｅｌｌｏ　Ｗｏｒｌｄ！"), HistoryMark.fingerprint("Hello World"))
        XCTAssertEqual(HistoryMark.fingerprint("  Okay.  "), HistoryMark.fingerprint("okay"))
        XCTAssertNotEqual(HistoryMark.fingerprint("Okay."), HistoryMark.fingerprint("Okay, okay."))
        XCTAssertFalse(HistoryMark.fingerprint("...").isEmpty)
        XCTAssertEqual(HistoryMark.fingerprint(" ... "), HistoryMark.fingerprint("..."))
        XCTAssertTrue(HistoryMark.fingerprint("   ").isEmpty)
        // Cue 默认 nil，赋值后 Equatable 含 mark
        let fixedID = UUID()
        let a = Cue(id: fixedID, source: "Hello.", target: "你好")
        let b = Cue(id: fixedID, source: "Hello.", target: "你好")
        XCTAssertNil(a.historyMark)
        XCTAssertEqual(a, b)
        let mark = HistoryMark(id: 1, fingerprint: HistoryMark.fingerprint("Hello."), source: "Hello.")
        let c = Cue(id: fixedID, source: "Hello.", target: "你好", historyMark: mark)
        XCTAssertNotEqual(a, c)
    }

    // C / HV-32：每条新实例分配新 mark；同 key 复用；文本同文不再否决；显式带标/回放才拒
    func testStoreRegisterStrictShortAndMixedBlock() {
        let store = HistoryMarkStore()
        let m1 = store.register(text: "Old one.", origin: .system, row: nil)
        let m2 = store.register(text: "Old two.", origin: .system, row: nil)
        let m3 = store.register(text: "Old three.", origin: .system, row: nil)
        XCTAssertNotNil(m1); XCTAssertNotNil(m2); XCTAssertNotNil(m3)
        XCTAssertLessThan(m1!.id, m2!.id); XCTAssertLessThan(m2!.id, m3!.id)
        XCTAssertTrue(store.isMarked(text: "old one"))
        XCTAssertTrue(store.isMarked(text: "OLD TWO!"))
        XCTAssertEqual(store.markID(for: "Old one"), m1!.id)
        // 无 key 的新登记 = 新实例：同文分配新 mark，不复用旧 mark
        let dup = store.register(text: "OLD ONE", origin: .mic, row: nil)
        XCTAssertNotEqual(dup?.id, m1!.id)
        XCTAssertEqual(store.stats.markedCount, 4)
        // 同 UtteranceKey 复用同 mark
        let k = UtteranceKey(sessionID: "s", origin: .system, streamEpoch: 0,
                             audioStartMs: 100, audioEndMs: 800, seq: 7)
        let k1 = store.register(text: "With key.", utteranceKey: k)
        let k2 = store.register(text: "With key.", utteranceKey: k)
        XCTAssertEqual(k1?.id, k2?.id)

        // 文本指纹不再上屏否决：同文新实例放行；显式带标对象/回放候选才拒
        XCTAssertNotNil(store.register(text: "Okay."))
        XCTAssertNotNil(store.register(text: "Oh!"))
        XCTAssertEqual(store.admit(text: "Okay."), .accept)
        XCTAssertEqual(store.admit(text: "oh"), .accept)
        XCTAssertEqual(store.admit(text: "  ＯＫＡＹ！ "), .accept)
        XCTAssertEqual(store.admit(text: "Okay.", mark: m1), .rejectMarked)
        XCTAssertEqual(store.admit(text: "Okay.", isReplayCandidate: true), .rejectReplay)
        XCTAssertNotNil(store.register(text: "..."))
        XCTAssertEqual(store.admit(text: "..."), .accept)

        // 混合块在新语义下都是新实例 → accept；回放候选整段拒绝
        let mixed = "Old one. Old two. Old three. New one. New two."
        XCTAssertEqual(store.admit(text: mixed), .accept)
        XCTAssertEqual(store.admit(text: mixed, isReplayCandidate: true), .rejectReplay)
        let pieces = store.admitPieces(["Old one.", "New one.", "Old two. New two."])
        XCTAssertEqual(pieces.kept.count, 3)
        XCTAssertEqual(pieces.rejected.count, 0)
        let replayPieces = store.admitPieces(["Old one.", "New one."], isReplayCandidate: true)
        XCTAssertTrue(replayPieces.kept.isEmpty)
        XCTAssertEqual(replayPieces.rejected.count, 2)
    }

    // C11 / HV-32：CueRecorder 写历史每条新实例带独立 mark；同文重复仍可写入并拿新 mark
    func testCueRecorderMarksHistoryAndBlocksDuplicate() throws {
        TestSupport.bootstrapLog()
        let dir = tempDir("recorder")
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = SubtitleLog.testing(url: dir.appendingPathComponent("subtitle-history.txt"))
        log.beginSession()
        let rec = CueRecorder()
        rec.subLog = log

        rec.recordCue(source: "Hello, World!", target: "你好，世界", origin: .system)
        XCTAssertEqual(rec.cues.count, 1)
        let mark = rec.cues[0].historyMark
        XCTAssertNotNil(mark)
        XCTAssertEqual(mark?.fingerprint, HistoryMark.fingerprint("Hello, World!"))
        XCTAssertEqual(mark?.origin, .system)
        XCTAssertNotNil(mark?.row)
        XCTAssertTrue(rec.historyMarks.isMarked(text: "hello world"))
        let rows = log.snapshot()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].markID, mark?.id)
        XCTAssertTrue(Self.waitUntil { log.lineCountOnDisk() == 1 })
        let disk = try String(contentsOf: log.url, encoding: .utf8)
        XCTAssertTrue(disk.contains("#mark=\(mark!.id)"))
        XCTAssertTrue(disk.contains("[电脑]"))
        let parsed = SubtitleLog.parseLine(disk.trimmingCharacters(in: .newlines))
        XCTAssertEqual(parsed?.markID, mark?.id)
        XCTAssertEqual(parsed?.origin, .system)

        // 同文再次写入 = 新实例新历史行、新 mark（旧版本“同指纹一律拒收”已删除）
        rec.recordCue(source: "HELLO WORLD", target: "重复", origin: .system)
        XCTAssertEqual(rec.cues.count, 2)
        XCTAssertNotEqual(rec.cues[1].historyMark?.id, mark?.id)
        XCTAssertEqual(rec.historyMarks.markIDs(for: "Hello, World!").count, 2)

        // 回填译文保留原 mark
        rec.updateCueTarget(0, "你好，世界！")
        XCTAssertEqual(rec.cues[0].historyMark?.id, mark?.id)
        XCTAssertEqual(log.snapshot()[0].markID, mark?.id)
        rec.backfillHistory(text: "Hello, World!", target: "你好，全世界", sentenceID: nil)
        XCTAssertEqual(rec.cues[0].historyMark?.id, mark?.id)

        // 短句重复同样各拿新 mark
        rec.recordCue(source: "Okay.", target: "好的")
        rec.recordCue(source: "okay", target: "好的")
        XCTAssertEqual(rec.cues.filter { $0.source.lowercased().hasPrefix("okay") }.count, 2)
        XCTAssertEqual(rec.cues.count, 4)

        // 纯标点也会打标（不会出现 historyMark=nil 的历史行）
        rec.recordCue(source: "...", target: "...")
        XCTAssertNotNil(rec.cues.last?.historyMark)
        log.endSession()
    }

    func testNormalExitEndSessionDeletesHistoryFile() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rtcap-end-session-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("subtitle-history.txt")
        let log = SubtitleLog.testing(url: url)
        log.beginSession()
        log.append(source: "Hello.", target: "你好。")
        XCTAssertEqual(log.lineCountOnDisk(), 1)
        log.endSession()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(log.lineCount, 0)
        // 下一次会话从空文件重新开始（异常退出残留也能被 beginSession 清掉）
        log.beginSession()
        XCTAssertEqual(log.lineCountOnDisk(), 0)
        log.endSession()
    }

    // B-2 / HV-32：SubtitleStage 纯投影；显示态不按文本指纹否决
    func testSubtitleStagePureProjectionAndAdmissionAllowsOwnMark() {
        TestSupport.bootstrapLog()
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        let style = TestSupport.makeStyleStore(holdSeconds: 0.1)
        let overlay = FakeOverlay()
        let stage = SubtitleStage(settings: settings, styleStore: style, overlay: overlay)
        let admission = SubtitleAdmissionService()
        let oldMark = admission.registerHistory(text: "Old line.", origin: .system)

        // 纯投影：同文新实例和无标旧文本都允许显示；带标旧对象进入才由准入层拒绝
        XCTAssertTrue(admission.allowsDisplay(text: "Old line.", ownedMark: nil, gate: "test-stage"))
        XCTAssertTrue(admission.allowsDisplay(text: "New line.", ownedMark: nil, gate: "test-stage"))
        stage.currentSource = "New line."
        stage.currentTarget = "新句"
        let newMark = admission.registerHistory(text: "New line.", origin: .system)
        stage.currentHistoryMark = newMark
        stage.currentTarget = "新译文"
        XCTAssertEqual(stage.currentTarget, "新译文")
        stage.previousHistoryMark = newMark
        stage.previousSource = "New line."
        XCTAssertEqual(stage.previousSource, "New line.")
        XCTAssertTrue(admission.allowsDisplay(text: "New line.", ownedMark: newMark, gate: "test-stage-own"))
        let other = admission.registerHistory(text: "Other old.", origin: .system)
        XCTAssertTrue(admission.allowsDisplay(text: "Old line.", ownedMark: other, gate: "test-stage-other"))
        // 显式带标旧对象（旧 HistoryMark）从入口再次进入 → 拒绝 markedInstance
        let freshKey = UtteranceKey(sessionID: "s", origin: .system, streamEpoch: 1,
                                    audioStartMs: 0, audioEndMs: 500, seq: 9)
        guard case .reject(let reason) = admission.admit(text: "Old line.", gate: "test-stage-marked",
                                                         utteranceKey: freshKey, mark: oldMark) else {
            return XCTFail("显式带标旧对象应拒绝")
        }
        XCTAssertEqual(reason, .markedInstance)
        stage.updateLane(origin: .system, source: "New line.", target: "新句译文",
                         provisional: false, historyMark: newMark)
        XCTAssertEqual(stage.laneCaptions[.system]?.source, "New line.")
        stage.clearOnScreen()
        stage.holdTask?.cancel()
    }

    // C / HV-32：ProcessGateAdapter 断句闸门优先按实例/回放；文本同文不丢
    func testProcessSegGateHistoryFilter() {
        TestSupport.bootstrapLog()
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        let gate = ProcessGateAdapter(engine: TranslationEngine())
        gate.settings = settings
        let store = HistoryMarkStore()
        gate.historyMarks = store
        store.register(text: "Old one.")
        store.register(text: "Old two.")
        // 回放候选整段 drop
        if case .drop = gate.processSegGate("Old one. Old two.", isReplayCandidate: true) {
        } else { XCTFail("回放候选整段应 drop") }
        // 同文新实例不因历史文本被丢（非 drop）
        if case .drop = gate.processSegGate("Old one. Old two.") {
            XCTFail("同文新实例不应按历史文本丢弃")
        }
        if case .drop = gate.processSegGate("Old one. New one.", isReplayCandidate: true) {
        } else { XCTFail("回放候选混合块应 drop") }
    }

    // C：会议记录行带 #mark=，改译文保留 mark
    func testMeetingRecordWriterMarkColumn() throws {
        let dir = tempDir("meeting")
        defer { try? FileManager.default.removeItem(at: dir) }
        let t0 = Date(timeIntervalSince1970: 1_767_000_000)
        let w = MeetingRecordWriter(folderURL: dir)
        w.markStart(at: t0, collection: "电脑内部", recognition: "合并成一路")
        w.appendCue(logRow: 0, at: t0, source: "Hello.", target: "你好", origin: nil, markID: 7)
        let lines = w.textSnapshot().split(separator: "\n").map(String.init).filter { !$0.hasPrefix("#") }
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines[0].hasSuffix("\t#mark=7"))
        XCTAssertTrue(w.updateTarget(logRow: 0, target: "你好！"))
        XCTAssertTrue(w.textSnapshot().contains("#mark=7"))
    }

    // C：朗读闸门：带标不朗读（speak/append）
    func testSpeechOutputRejectsMarkedText() {
        TestSupport.bootstrapLog()
        let output = SpeechOutput()
        output.enabled = true
        output.markedTextFilter = { $0.hasPrefix("Old") }
        output.speak("Old line.", targetLocale: "zh-Hans", force: true)
        output.append("Old line.", targetLocale: "zh-Hans")
        output.speak("Old line.", targetLocale: "zh-Hans", historyMarked: true)
        XCTAssertEqual(output.historyRejectedCount, 3)
        XCTAssertEqual(output.spokenCount, 0)
    }

    // C：启动/恢复已有历史行批量回填标记
    func testRegisterExistingRowsBackfillsMarks() {
        let store = HistoryMarkStore()
        let old = SubtitleLog.parseLine("12:00:00.000\tOld legacy line\t旧句")!
        let marked = SubtitleLog.parseLine("[现场]\t12:00:01.000\tMarked line\t旧句\t#mark=42")!
        XCTAssertNil(old.markID)
        XCTAssertEqual(marked.markID, 42)
        store.registerExisting(rows: [old, marked])
        XCTAssertTrue(store.isMarked(text: "Old legacy line"))
        XCTAssertTrue(store.isMarked(text: "Marked line"))
        XCTAssertEqual(store.markID(for: "Marked line"), 42)
        XCTAssertGreaterThanOrEqual(store.stats.markedCount, 2)
        store.clear()
        XCTAssertFalse(store.isMarked(text: "Old legacy line"))
    }

    // C12 / HV-32：主入口按实例准入；回放候选拒绝；同文新实例（非回放）正常上屏
    func testHandleMainGateAndMixedBlock() {
        TestSupport.bootstrapLog()
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        let overlay = FakeOverlay()
        let coordinator = PipelineCoordinator(settings: settings, engine: TranslationEngine(),
                                              styleStore: TestSupport.makeStyleStore(),
                                              overlay: overlay, speechOutput: SpeechOutput())
        coordinator.historyMarks.register(text: "Okay.", origin: .system)
        // 桥标记回放候选：入口拒绝，不设 currentSource、不入队
        let replayMeta = UtteranceMeta(streamEpoch: 2, seq: 1, audioStartMs: 0, audioEndMs: 500,
                                       isReplayCandidate: true)
        coordinator.handle(.result(ASRResult(text: "Okay.", rangeStart: 0, rangeEnd: 0.5,
                                             finalizationTime: 0.5, asrLatency: 0, isSettled: true,
                                             utterance: replayMeta)))
        XCTAssertEqual(coordinator.stage.currentSource, "")
        XCTAssertTrue(coordinator.queue.pending.isEmpty)
        XCTAssertGreaterThanOrEqual(coordinator.admission.stats.rejectedReplaySameInterval, 1)
        // 同文新实例（非回放，新 key/新区间）正常放行
        let freshMeta = UtteranceMeta(streamEpoch: 3, seq: 1, audioStartMs: 0, audioEndMs: 500,
                                      isReplayCandidate: false)
        coordinator.handle(.result(ASRResult(text: "Okay.", rangeStart: 0, rangeEnd: 0.5,
                                             finalizationTime: 0.5, asrLatency: 0, isSettled: true,
                                             utterance: freshMeta)))
        XCTAssertEqual(coordinator.stage.currentSource, "Okay.")
        coordinator.queue.queueTick?.cancel()
    }

    // C12 / HV-32：同文新实例可入队；带 mark 旧对象仍拒绝
    func testSentenceQueueGateAndMixedBlockWithoutProcessVerification() {
        let queue = SentenceQueue(engine: TranslationEngine())
        let rec = CueRecorder()
        queue.recorder = rec
        queue.admission = rec.admission
        queue.settings = SettingsStore(defaults: TestSupport.makeDefaults().defaults)
        queue.stage = SubtitleStage(settings: queue.settings, styleStore: TestSupport.makeStyleStore(),
                                    overlay: FakeOverlay())
        rec.admission.registerHistory(text: "Blocked line.")
        rec.admission.registerHistory(text: "Blocked two.")
        queue.enqueueSettled("blocked line", translate: false, verify: false)
        XCTAssertEqual(queue.pending.count, 1, "同文新实例应可入队")
        queue.enqueueSettled("Blocked line. Fresh line. Blocked two. Fresh two.",
                             translate: false, verify: false)
        XCTAssertEqual(queue.pending.count, 2)
        // 带 mark 的片段即便文本未注册也拒绝入队
        let orphan = HistoryMark(id: 999, fingerprint: HistoryMark.fingerprint("Orphan line."), source: "Orphan line.")
        queue.enqueueSettled("Orphan line.", translate: false, verify: false, historyMark: orphan)
        XCTAssertEqual(queue.pending.count, 2)
        queue.queueTick?.cancel()
    }

    // C12 / HV-32：双车道回放候选拦截；同文新实例（不同 key）正常成句、各自新 mark
    func testRecognitionLaneGate() {
        TestSupport.bootstrapLog()
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        let coordinator = PipelineCoordinator(settings: settings, engine: TranslationEngine(),
                                              styleStore: TestSupport.makeStyleStore(),
                                              overlay: FakeOverlay(), speechOutput: SpeechOutput())
        let lane = RecognitionLane(origin: .system, coordinator: coordinator)
        coordinator.lanes[.system] = lane
        coordinator.historyMarks.register(text: "Lane old.", origin: .system)
        let replay = UtteranceMeta(streamEpoch: 1, seq: 1, audioStartMs: 0, audioEndMs: 700,
                                   isReplayCandidate: true)
        coordinator.handleLaneResult(origin: .system, text: "Lane old.", rangeEnd: 1,
                                     isSettled: true, rangeStart: 0, utteranceMeta: replay)
        XCTAssertEqual(lane.currentSource, "")
        XCTAssertEqual(coordinator.stage.currentSource, "")
        XCTAssertGreaterThanOrEqual(coordinator.historyMarks.stats.rejectedCount, 1)
        // 同文新实例（新 epoch/seq/区间，非回放）：两条都正常成句并各自写新历史 mark
        let first = UtteranceMeta(streamEpoch: 2, seq: 1, audioStartMs: 0, audioEndMs: 700)
        coordinator.handleLaneResult(origin: .system, text: "Lane new.", rangeEnd: 1,
                                     isSettled: true, rangeStart: 0, utteranceMeta: first)
        // HV-33：stable_final 到达即按 sentenceKey 定稿入历史（车道清空、屏上保留）
        XCTAssertEqual(lane.currentSource, "")
        XCTAssertEqual(coordinator.stage.currentSource, "Lane new.")
        let second = UtteranceMeta(streamEpoch: 2, seq: 2, audioStartMs: 1000, audioEndMs: 1700)
        coordinator.handleLaneResult(origin: .system, text: "Lane new.", rangeEnd: 2,
                                     isSettled: true, rangeStart: 1, utteranceMeta: second)
        // 两句 stable_final 均各自入历史（同文新 key 两行两 mark）
        XCTAssertGreaterThanOrEqual(coordinator.historyMarks.markIDs(for: "Lane new.").count, 2)
        coordinator.finishSeparateLanes()
    }

    private static func waitUntil(timeout: TimeInterval = 2, _ cond: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return cond()
    }
}