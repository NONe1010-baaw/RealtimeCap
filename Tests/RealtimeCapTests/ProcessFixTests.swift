import XCTest
import RTModel
import RTVerify
import RTTranslation
import RTPipeline
import RTStyle

@MainActor
final class ProcessFixTests: XCTestCase {

    // F3：只有真正改文本才计修正；失败 / 忽略 / 丢弃 / 暂缓 / 提示分开计
    func testRecordKindsAreCountedSeparately() {
        let pv = ProcessVerificationLog()
        pv.resetForProbe()
        pv.record(stage: "识别", text: "fixed", kind: .fixed)
        pv.record(stage: "定稿翻译", text: "failed", kind: .failed)
        pv.record(stage: "复核", text: "ignored", kind: .ignored)
        pv.record(stage: "递进翻译", text: "discarded", kind: .discarded)
        pv.record(stage: "断句", text: "deferred", kind: .deferred)
        pv.record(stage: "端点", text: "info", kind: .info)
        pv.record(stage: "端点", text: "legacy-not-fixed", fixed: false)
        XCTAssertEqual(pv.fixedCount, 1)
        XCTAssertEqual(pv.failedCount, 1)
        XCTAssertEqual(pv.ignoredCount, 1)
        XCTAssertEqual(pv.discardedCount, 1)
        XCTAssertEqual(pv.deferredCount, 1)
        XCTAssertEqual(pv.infoCount, 2)
        XCTAssertEqual(pv.recent.count, 7)
    }

    // HV-33 B-4：验证层不再按标点拆句/延后碎句/折叠重复/超长截尾，只做观测告警。
    func testFloodSegmentationObserveOnlyNoTruncation() {
        let flood = (1...70).map { "第\($0)句。" }.joined()
        let v = ProcessVerifier.verifySegmentation(flood, hasTerminalPunct: true)
        XCTAssertTrue(v.isOK)
        XCTAssertNil(v.output)
        let split = ProcessVerifier.splitSentences(flood)
        XCTAssertEqual(split.count, 70)
        XCTAssertTrue(ProcessGateAdapter.isOversizedFinal(flood))
        let gate = ProcessGateAdapter(engine: TranslationEngine())
        let r = gate.filterOversizedFinal(flood)
        XCTAssertEqual(r.pieces.count, 70)
        XCTAssertEqual(r.droppedOverLimit, 0)
    }

    func testTwoSentencesSplitLexicon() {
        XCTAssertEqual(ProcessVerifier.splitSentences("Hello. Thank you."), ["Hello", "Thank you"])
    }

    func testSixAndSevenSentencesSplitWithoutCap() {
        let six = (1...6).map { "第\($0)句。" }.joined()
        XCTAssertEqual(ProcessVerifier.splitSentences(six).count, 6)
        let seven = (1...7).map { "第\($0)句。" }.joined()
        XCTAssertEqual(ProcessVerifier.splitSentences(seven).count, 7)
    }

    func testRepeatedSegmentationDoesNotFoldRealRepeats() {
        let v = ProcessVerifier.verifySegmentation("好的好的好的。", hasTerminalPunct: true)
        XCTAssertTrue(v.isOK)
        XCTAssertNil(v.output)
        XCTAssertNil(ProcessVerifier.collapseRepetition("好的好的好的。"))
        let rec = ProcessVerifier.verifyRecognition("好的好的好的。", locale: "zh")
        if case .fixed = rec.action { XCTFail("真实重复不得折叠改写") }
        if let out = rec.output { XCTAssertNotEqual(out, "好的。") }
    }

    // F5：端点规则：没标点刚过 2.2s 才多等；有标点/太早/超长不拦
    func testEndpointRules() {
        if case .deferUntilNextBlock = ProcessVerifier.verifyEndpoint(tailSilence: 2.3, hasTerminalPunct: false, duration: 3).action {
        } else { XCTFail("2.3s 没标点应 defer") }
        XCTAssertTrue(ProcessVerifier.verifyEndpoint(tailSilence: 2.3, hasTerminalPunct: true, duration: 3).isOK)
        XCTAssertTrue(ProcessVerifier.verifyEndpoint(tailSilence: 1.2, hasTerminalPunct: false, duration: 3).isOK)
        let long = ProcessVerifier.verifyEndpoint(tailSilence: 0.5, hasTerminalPunct: true, duration: 15)
        XCTAssertTrue(long.note?.contains("14 秒") == true)
    }

    // F1：4B 回复带「修正后的完整中文译文：」前缀/换行也能解析成修正译文
    func testReviewReplyCleansLabelPrefix() {
        let p = ProcessReviewer.parseReply("修正后的完整中文译文：\n会议明天下午三点半开始。")
        XCTAssertEqual(p, .correction("会议明天下午三点半开始。"))
        let p2 = ProcessReviewer.parseReply("OK")
        XCTAssertEqual(p2, .passed)
    }

    // F1：提示词包含漏译判断要求与示例
    func testReviewPromptRequiresNumbersAndHasExamples() {
        let prompt = LocalLLMTranslator.reviewSystemPrompt(target: "zh-Hans")
        XCTAssertTrue(prompt.contains("数字"))
        XCTAssertTrue(prompt.contains("示例"))
        XCTAssertTrue(prompt.contains("只回复 OK"))
    }

    // F6：降级标记进入 Cue / OverlayContent
    func testDegradedFlagPropagatesToCueAndOverlayContent() {
        let cue = Cue(source: "Hello", target: "Hello", isFinal: true, degraded: true)
        XCTAssertTrue(cue.degraded)
        let content = OverlayContent(target: "Hello", source: "Hello", degraded: true, previousDegraded: true)
        XCTAssertTrue(content.degraded)
        XCTAssertTrue(content.previousDegraded)
        let def = Cue(source: "Hi", target: "嗨", isFinal: true)
        XCTAssertFalse(def.degraded)
    }
    // P1-1：复核回复标签无冒号/单独一行、多行正文保留；纯标签不能当译文
    func testReviewReplyLabelWithoutColonAndMultiline() {
        XCTAssertEqual(ProcessReviewer.parseReply("修正后的完整中文译文\n会议明天下午 3:30 开始。"),
                       .correction("会议明天下午 3:30 开始。"))
        if case .unusable = ProcessReviewer.parseReply("修正后的完整中文译文") {
        } else { XCTFail("纯标签应为 unusable") }
        XCTAssertEqual(ProcessReviewer.parseReply("修正后的完整中文译文：\n会议明天下午\n3:30 开始。"),
                       .correction("会议明天下午 3:30 开始。"))
        XCTAssertEqual(ProcessReviewer.parseReply("会议明天下午\n3:30 开始。"),
                       .correction("会议明天下午 3:30 开始。"))
        XCTAssertEqual(ProcessReviewer.cleanReviewReply("修正后的译文 = “会议明天下午 3:30 开始。”"),
                       "会议明天下午 3:30 开始。")
        XCTAssertEqual(ProcessReviewer.validateCorrection(source: "The meeting starts at 3:30 tomorrow afternoon.",
                                                          original: "会议明天下午开始。",
                                                          candidate: "修正后的完整中文译文",
                                                          targetLocale: "zh-Hans"), "像标签不像译文")
    }

    // P1-2：双车道复核采纳同步车道字幕并清降级，历史同步
    func testAdoptReviewUpdatesLaneCaptionAndClearsDegraded() {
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
        let src = "The meeting starts at 3:30 tomorrow afternoon."
        let bad = "会议明天下午开始。"
        let fix = "会议明天下午 3:30 开始。"
        stage.updateLane(origin: .system, source: src, target: bad, provisional: false,
                         degraded: true, sentenceID: 779, revision: 1)
        recorder.cues.append(Cue(source: src, target: bad, isFinal: true,
                                 sentenceID: 779, revision: 1, origin: .system, degraded: true))
        let res = gate.adoptReviewedTranslation(source: src, translation: bad, fixed: fix,
                                                sentenceID: 779, revision: 1)
        XCTAssertTrue(res.screen)
        XCTAssertTrue(res.history)
        XCTAssertEqual(stage.laneCaptions[.system]?.target, fix)
        XCTAssertEqual(stage.laneCaptions[.system]?.degraded, false)
        XCTAssertEqual(stage.currentTarget, fix)
        XCTAssertFalse(stage.currentDegraded)
        XCTAssertEqual(recorder.cues.first?.target, fix)
        XCTAssertEqual(recorder.cues.first?.degraded, false)
    }

    // P2-1：过程验证关闭 + 队列超时占位不算降级
    func testQueueTimeoutNotDegradedWhenProcessVerificationOff() {
        let engine = TranslationEngine()
        let gate = ProcessGateAdapter(engine: engine)
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.runMode = .transformer
        let style = TestSupport.makeStyleStore()
        let overlay = FakeOverlay()
        let stage = SubtitleStage(settings: settings, styleStore: style, overlay: overlay)
        let recorder = CueRecorder()
        let queue = SentenceQueue(engine: engine)
        gate.settings = settings; gate.stage = stage; gate.queue = queue; gate.recorder = recorder
        queue.settings = settings; queue.stage = stage; queue.recorder = recorder; queue.gate = gate
        let pv = gate.processVerification
        let oldEnabled = pv.enabled
        defer { pv.enabled = oldEnabled }
        pv.enabled = false
        queue.enqueueSettled("This is a long queue timeout sentence.", translate: false)
        XCTAssertEqual(queue.pending.count, 1)
        queue.pending[0].settledAt = RuntimeClock.now() - 10
        queue.advanceQueue()
        XCTAssertFalse(stage.currentDegraded)
        XCTAssertFalse(overlay.contents.last?.degraded ?? true)
    }

    // P2-1：取最好结果（仍校验不过）必须标降级；过程验证关闭时返回原样不降级
    func testBestResultMarksDegraded() async {
        let engine = TranslationEngine()
        let gate = ProcessGateAdapter(engine: engine)
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.targetLocale = "zh-Hans"
        let stage = SubtitleStage(settings: settings, styleStore: TestSupport.makeStyleStore(), overlay: FakeOverlay())
        let queue = SentenceQueue(engine: engine)
        gate.settings = settings; gate.stage = stage; gate.queue = queue; gate.recorder = CueRecorder()
        let pv = gate.processVerification
        let oldEnabled = pv.enabled
        defer { pv.enabled = oldEnabled }
        pv.enabled = true
        let src = "The meeting starts at 3:30 tomorrow afternoon."
        let r = await gate.processVerifiedFinal(source: src, translation: "会议明天下午开始。", elapsed: 0.1,
                                                retranslate: { _ in ("会议明天下午开始吧。", 0.05) },
                                                fallback: { _ in nil })
        XCTAssertEqual(r.text, "会议明天下午开始吧。")
        XCTAssertTrue(r.degraded)
        pv.enabled = false
        let off = await gate.processVerifiedFinal(source: src, translation: "", elapsed: 0.1,
                                                  retranslate: { _ in nil }, fallback: { _ in nil })
        XCTAssertFalse(off.degraded)
    }

    // P2-2：机翻通道的严格重译不再命中缓存做无效重试（直接抛 machineRoute）
    func testMachineRetranslateStrictSkipsCache() async {
        let engine = TranslationEngine()
        engine.configure(runMode: .fallbackOnly, model: .qwen3_0_8b, policy: .default)
        do {
            _ = try await engine.retranslateStrict("The meeting starts at 3:30.")
            XCTFail("机翻通道应跳过严格重译")
        } catch TranslationEngine.RetranslateError.machineRoute {
            // expected
        } catch {
            XCTFail("错误类型不符: \(error)")
        }
    }

    // P3-1：英文缩写不误拆句
    func testAbbreviationsDoNotSplitSentences() {
        XCTAssertEqual(ProcessVerifier.splitSentences("Mr. Smith will see you at 3:30.").count, 1)
        let parts = ProcessVerifier.splitSentences("Dr. Lee met Mrs. Brown in the U.S. yesterday. They talked.")
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts.first, "Dr. Lee met Mrs. Brown in the U.S. yesterday")
        XCTAssertEqual(ProcessVerifier.splitSentences("The U.S. government said no. Next sentence.").count, 2)
        // HV-33 统一词法向量（与 Python 桥同表）
        XCTAssertEqual(ProcessVerifier.splitSentences("3.14 is pi.").count, 1)
        XCTAssertEqual(ProcessVerifier.splitSentences("Hello... world.").count, 1)
        XCTAssertEqual(ProcessVerifier.splitSentences("He said, wait; I left.").count, 1)
    }

    // P3-3：超长段落的 splitTotal 与折叠后句数一致
    func testFloodSplitTotalMatchesSplitCount() {
        let flood = (1...70).map { "第\($0)句。" }.joined()
        XCTAssertEqual(ProcessVerifier.splitSentences(flood).count, 70)
    }

    // P2-3 / P3-4：llama 日志在私有目录（文件名 llama-<port>.log），默认路径不含 /tmp
    func testLlamaLogPathIsPrivate() {
        let url = LocalLLMTranslator.llamaLogURL(port: 8089)
        XCTAssertEqual(url.lastPathComponent, "llama-8089.log")
        XCTAssertFalse(url.path.hasPrefix("/tmp/"))
    }

}
