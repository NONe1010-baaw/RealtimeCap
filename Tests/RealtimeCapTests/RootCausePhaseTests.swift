import XCTest
import AVFoundation
import RTModel
import RTCore
import RTVerify
import RTTranslation
import RTPipeline

@MainActor
final class RootCausePhaseTests: XCTestCase {

    // MARK: B-2 单一字幕准入层 + Utterance

    func testB2AdmissionServiceUsesOccurrenceAndReplayFlag() {
        let adm = SubtitleAdmissionService()
        let k0 = UtteranceKey(sessionID: "s", origin: nil, streamEpoch: 0, audioStartMs: 0, audioEndMs: 1000, seq: 1)
        adm.registerHistory(text: "This is a long old sentence from the previous movie scene.", utteranceKey: k0)
        adm.registerHistory(text: "Okay.", utteranceKey: k0)
        // 文本指纹不再否决新实例：同文新 UtteranceKey + 新区间允许准入并分配新 mark
        let k1 = UtteranceKey(sessionID: "s", origin: nil, streamEpoch: 0, audioStartMs: 5000, audioEndMs: 6000, seq: 2)
        XCTAssertEqual(adm.admit(text: "This is a long old sentence from the previous movie scene.",
                                 gate: "test", utteranceKey: k1, isFinal: true), .accept)
        let m1 = adm.registerHistory(text: "This is a long old sentence from the previous movie scene.", utteranceKey: k1)
        let m2 = adm.registerHistory(text: "This is a long old sentence from the previous movie scene.", utteranceKey: k0)
        XCTAssertNotNil(m1); XCTAssertNotNil(m2)
        XCTAssertEqual(adm.stats.rejectedHistory, 0)
        XCTAssertEqual(adm.stats.blockedNewUtteranceSameText, 0)
        // 回放候选（桥标记）才按 replaySameInterval 拒绝
        guard case .reject(let replay) = adm.admit(text: "This is a long old sentence.",
                                                  gate: "test-replay", isReplayCandidate: true) else {
            return XCTFail("回放候选应拒绝")
        }
        XCTAssertEqual(replay, .replaySameInterval)
        XCTAssertEqual(adm.stats.rejectedReplaySameInterval, 1)
        // 同文新实例（新的 key）接受；同 key final 重复 duplicateOccurrence；已入历史同 key markedInstance
        let o1 = UtteranceKey(sessionID: "s", origin: nil, streamEpoch: 1, audioStartMs: 0, audioEndMs: 500, seq: 3)
        XCTAssertEqual(adm.admit(text: "Okay.", origin: nil, gate: "test", utteranceKey: o1, isFinal: true), .accept)
        guard case .reject(let dup) = adm.admit(text: "Okay.", gate: "test", utteranceKey: o1, isFinal: true) else {
            return XCTFail("同 key final 重复应拒绝")
        }
        XCTAssertEqual(dup, .duplicateOccurrence)
        let o2 = UtteranceKey(sessionID: "s", origin: nil, streamEpoch: 1, audioStartMs: 1000, audioEndMs: 1500, seq: 4)
        XCTAssertEqual(adm.admit(text: "Okay.", origin: nil, gate: "test", utteranceKey: o2, isFinal: true), .accept)
        XCTAssertEqual(adm.utterances.last?.sourceText, "Okay.")
        XCTAssertEqual(adm.utterances.last?.status, .admitted)
        XCTAssertGreaterThanOrEqual(adm.stats.accepted, 3)
    }

    func testB2DisplayAdmissionIsPureProjection() {
        let adm = SubtitleAdmissionService()
        let mark = adm.registerHistory(text: "History row.", origin: .system)
        XCTAssertTrue(adm.allowsDisplay(text: "History row.", ownedMark: nil, gate: "test"))
        XCTAssertTrue(adm.allowsDisplay(text: "History row.", ownedMark: mark, gate: "test"))
        let other = adm.registerHistory(text: "Another row.", origin: .system)
        XCTAssertTrue(adm.allowsDisplay(text: "History row.", ownedMark: other, gate: "test"))
        XCTAssertTrue(adm.allowsDisplay(text: "", ownedMark: nil, gate: "test"))
        XCTAssertEqual(adm.stats.displayRejected, 0)
    }

    // MARK: B-3 音频输入显式状态机

    func testB3AudioInputStateMachineTransitionsAndVoiceProcessingOncePerConfiguring() {
        let sm = AudioInputStateMachine()
        XCTAssertEqual(sm.state, .idle)
        XCTAssertTrue(sm.transition(.start))
        XCTAssertEqual(sm.state, .configuring)
        XCTAssertTrue(sm.canEnableVoiceProcessing())
        XCTAssertTrue(sm.recordVoiceProcessingEnable())
        XCTAssertFalse(sm.recordVoiceProcessingEnable(), "configuring 每个新引擎只记一次 VP")
        XCTAssertTrue(sm.transition(.vpEnabled))
        XCTAssertEqual(sm.state, .settling)
        XCTAssertTrue(sm.transition(.settleFinished))
        XCTAssertEqual(sm.state, .tapping)
        XCTAssertTrue(sm.transition(.tapInstalled))
        XCTAssertTrue(sm.transition(.engineStarted))
        XCTAssertEqual(sm.state, .running)
        // running 状态禁止再次 setVoiceProcessingEnabled
        XCTAssertFalse(sm.canEnableVoiceProcessing())
        XCTAssertFalse(sm.recordVoiceProcessingEnable())
        XCTAssertGreaterThanOrEqual(sm.invalidTransitionCount, 1)
        // 配置变更只走 reconciling，然后返回 running
        XCTAssertTrue(sm.transition(.configChanged))
        XCTAssertEqual(sm.state, .reconciling)
        XCTAssertEqual(sm.reconcileCount, 1)
        XCTAssertFalse(sm.transition(.vpEnabled), "reconciling 不允许重新 VP")
        XCTAssertTrue(sm.transition(.reconcileFinished))
        XCTAssertEqual(sm.state, .running)
        // 失败重建
        XCTAssertTrue(sm.transition(.configChanged))
        XCTAssertTrue(sm.transition(.reconcileNeedsRebuild))
        XCTAssertEqual(sm.state, .failed)
        XCTAssertTrue(sm.transition(.restart))
        XCTAssertEqual(sm.state, .configuring)
        // 降级 fallback
        XCTAssertTrue(sm.transition(.degradeFallback))
        XCTAssertEqual(sm.state, .fallback)
        XCTAssertEqual(sm.fallbackCount, 1)
        XCTAssertTrue(sm.transition(.tapInstalled))
        XCTAssertEqual(sm.state, .fallback)
        XCTAssertTrue(sm.transition(.engineStarted))
        XCTAssertEqual(sm.state, .fallback)
        XCTAssertTrue(sm.transition(.stop))
        XCTAssertEqual(sm.state, .stopping)
        XCTAssertTrue(sm.transition(.stopped))
        XCTAssertEqual(sm.state, .idle)
        XCTAssertEqual(sm.stopCount, 1)
        XCTAssertEqual(AudioInputStateMachine.nextState(from: .idle, event: .stopped), nil)
        XCTAssertEqual(AudioInputStateMachine.nextState(from: .running, event: .configChanged), .reconciling)
    }

    // MARK: B-4 复核模型选择 / ReviewModelService / 策略 / 率统计

    func testB4ReviewModelResolutionMatrix() {
        // auto: 有 4B 用 4B 独立；无 4B 退回当前
        let a1 = ReviewModelService.resolve(choice: .auto, translationModel: .qwen3_0_8b, hasBigModel: true)
        XCTAssertEqual(a1.model, .qwen3_4b)
        XCTAssertTrue(a1.usesBigModel)
        XCTAssertFalse(a1.sharesTranslationServer)
        XCTAssertFalse(a1.missingBigModelFallback)
        let a2 = ReviewModelService.resolve(choice: .auto, translationModel: .qwen3_0_8b, hasBigModel: false)
        XCTAssertEqual(a2.model, .qwen3_0_8b)
        XCTAssertFalse(a2.usesBigModel)
        XCTAssertTrue(a2.sharesTranslationServer)
        // same-as-translation: 永远当前翻译模型，共用服务
        let s1 = ReviewModelService.resolve(choice: .sameAsTranslation, translationModel: .qwen3_0_8b, hasBigModel: true)
        XCTAssertEqual(s1.model, .qwen3_0_8b)
        XCTAssertFalse(s1.usesBigModel)
        XCTAssertTrue(s1.sharesTranslationServer)
        // 显式 4B 且文件存在 → 独立 4B
        let b1 = ReviewModelService.resolve(choice: .qwen3_4b, translationModel: .qwen3_0_8b, hasBigModel: true)
        XCTAssertEqual(b1.model, .qwen3_4b)
        XCTAssertTrue(b1.usesBigModel)
        XCTAssertFalse(b1.sharesTranslationServer)
        // 显式 4B 但文件缺失 → 回退当前翻译模型并标 missing
        let b2 = ReviewModelService.resolve(choice: .qwen3_4b, translationModel: .qwen3_0_8b, hasBigModel: false)
        XCTAssertEqual(b2.model, .qwen3_0_8b)
        XCTAssertFalse(b2.usesBigModel)
        XCTAssertTrue(b2.missingBigModelFallback)
        // 当前翻译模型本身是 4B：共用翻译的 4B，不是独立 8089
        let t4 = ReviewModelService.resolve(choice: .auto, translationModel: .qwen3_4b, hasBigModel: true)
        XCTAssertEqual(t4.model, .qwen3_4b)
        XCTAssertTrue(t4.usesBigModel)
        XCTAssertTrue(t4.sharesTranslationServer)
    }

    func testB4LocalTranslatorReviewModelFollowsChoice() {
        let llm = LocalLLMTranslator(model: .qwen3_0_8b)
        llm.reviewChoiceProvider = { .sameAsTranslation }
        XCTAssertEqual(llm.reviewModel, .qwen3_0_8b)
        XCTAssertTrue(llm.reviewSharesTranslationServer)
        llm.reviewChoiceProvider = { .auto }
        let hasBig = LocalLLMTranslator.hasReviewBigModel
        XCTAssertEqual(llm.reviewModel, hasBig ? .qwen3_4b : .qwen3_0_8b)
        XCTAssertEqual(llm.reviewSharesTranslationServer, !hasBig)
        llm.reviewChoiceProvider = { .qwen3_4b }
        XCTAssertEqual(llm.reviewResolution.missingBigModelFallback, !hasBig)
        XCTAssertEqual(llm.reviewModel, hasBig ? .qwen3_4b : .qwen3_0_8b)
    }

    func testB4ProcessVerificationLogPersistsReviewModelChoice() {
        let d = UserDefaults.standard
        let saved = d.object(forKey: ProcessReviewModelChoice.defaultsKey)
        defer {
            if let saved { d.set(saved, forKey: ProcessReviewModelChoice.defaultsKey) }
            else { d.removeObject(forKey: ProcessReviewModelChoice.defaultsKey) }
        }
        d.removeObject(forKey: ProcessReviewModelChoice.defaultsKey)
        let pv = ProcessVerificationLog()
        XCTAssertEqual(pv.reviewModelChoice, .auto)
        pv.reviewModelChoice = .sameAsTranslation
        XCTAssertEqual(d.string(forKey: ProcessReviewModelChoice.defaultsKey), "same-as-translation")
        let pv2 = ProcessVerificationLog()
        XCTAssertEqual(pv2.reviewModelChoice, .sameAsTranslation)
        pv2.reviewModelChoice = .qwen3_4b
        XCTAssertEqual(pv2.reviewModelChoice, .qwen3_4b)
        XCTAssertEqual(pv2.reviewModelFallbackWarning, !LocalLLMTranslator.hasReviewBigModel)
        pv2.reviewModelChoice = .auto
        XCTAssertFalse(pv2.reviewModelFallbackWarning)
    }

    func testB4FinalizeSentenceEmptyNormalRetryThenStrictAndFallbackGuard() async {
        let (defaults, suite) = TestSupport.makeDefaults()
        defer { TestSupport.cleanDefaults(suite) }
        let settings = SettingsStore(defaults: defaults)
        let gate = ProcessGateAdapter(engine: TranslationEngine())
        gate.settings = settings
        gate.stage = SubtitleStage(settings: settings, styleStore: TestSupport.makeStyleStore(), overlay: FakeOverlay())
        gate.queue = SentenceQueue(engine: TranslationEngine())
        gate.recorder = CueRecorder()
        gate.coordinator = nil
        let pv = gate.processVerification
        let oldEnabled = pv.enabled
        defer { pv.enabled = oldEnabled }
        pv.suspendedForProbe = false
        pv.enabled = true

        var normalCalls = 0, strictCalls = 0
        let o1 = await gate.finalizeSentence(
            source: "The meeting starts at 3:30.", translation: "", elapsed: 0.1,
            normalRetry: { _ in normalCalls += 1; return ("会议 3:30 开始。", 0.02) },
            retranslate: { _ in strictCalls += 1; return ("不应调用。", 0.02) },
            fallback: { _ in nil })
        XCTAssertEqual(normalCalls, 1)
        XCTAssertEqual(strictCalls, 0, "空译文先普通重试成功，不应走严格重译")
        XCTAssertTrue(o1.valid)
        XCTAssertTrue(o1.normalRetryUsed)
        XCTAssertFalse(o1.strictRetryUsed)
        XCTAssertFalse(o1.degraded)
        XCTAssertEqual(o1.text, "会议 3:30 开始。")

        // 普通重试仍空 → 走 strict
        let o2 = await gate.finalizeSentence(
            source: "The meeting starts at 3:30.", translation: "", elapsed: 0.1,
            normalRetry: { _ in ("", 0.01) },
            retranslate: { _ in strictCalls += 1; return ("会议下午 3:30 开始。", 0.03) },
            fallback: { _ in nil })
        XCTAssertEqual(normalCalls, 1)
        XCTAssertEqual(strictCalls, 1)
        XCTAssertTrue(o2.strictRetryUsed)
        XCTAssertTrue(o2.valid)

        // 兜底机翻与原文相同 / 命中禁词 → 不当作译文，标 degraded 并退回原文
        let o3 = await gate.finalizeSentence(
            source: "The meeting starts at 3:30.", translation: "会议明天下午开始。", elapsed: 0.1,
            normalRetry: nil,
            retranslate: { _ in nil },
            fallback: { _ in "The meeting starts at 3:30." })
        XCTAssertTrue(o3.degraded)
        XCTAssertFalse(o3.valid)
        XCTAssertNotEqual(o3.text, "The meeting starts at 3:30.", "兜底机翻与原文相同不得当作译文")

        let o4 = await gate.finalizeSentence(
            source: "The meeting starts at 3:30.", translation: "会议明天下午开始。", elapsed: 0.1,
            normalRetry: nil,
            retranslate: { _ in nil },
            fallback: { _ in "抱歉，我无法翻译这句话。" })
        XCTAssertTrue(o4.degraded)
        XCTAssertFalse(o4.valid)
        XCTAssertTrue(pv.degradedCount >= 2)
    }

    func testB4VerificationPolicyFallbackGuardAndSegmentationShortWord() {
        let p = VerificationPolicy.default
        XCTAssertFalse(p.machineFallbackIsUsable(source: "Hello.", candidate: "Hello."))
        XCTAssertFalse(p.machineFallbackIsUsable(source: "Hello.", candidate: "无法翻译"))
        XCTAssertTrue(p.machineFallbackIsUsable(source: "Hello.", candidate: "你好。"))
        // HV-33：验证层不再延后碎句/按标点拆句（只由桥端句子事件定界）
        let terminal = ProcessVerifier.verifySegmentation("The.", hasTerminalPunct: false)
        XCTAssertTrue(terminal.isOK)
        let frag = ProcessVerifier.verifySegmentation("go", hasTerminalPunct: false)
        XCTAssertTrue(frag.isOK)
        // 率统计口径分开：历史拦截不计入识别保留
        XCTAssertEqual(ProcessVerificationLog().reviewModelChoice, ProcessReviewModelChoice.load())
    }

    func testB4AutoFallbackWarmupStateResetsOnModelChange() {
        let engine = TranslationEngine()
        engine.configure(runMode: .autoFallback, model: .qwen3_0_8b, policy: .default)
        XCTAssertFalse(engine.transformerWarmedUp)
        engine.setTransformerWarmedUpForProbe(true)
        XCTAssertTrue(engine.transformerWarmedUp)
        engine.selectTranslateModel(.qwen3_4b)
        XCTAssertFalse(engine.transformerWarmedUp)
        engine.setTransformerWarmedUpForProbe(true)
        engine.configure(runMode: .transformer, model: .qwen3_0_8b, policy: .default)
        XCTAssertFalse(engine.transformerWarmedUp)
        engine.resetSwitch()
        XCTAssertFalse(engine.transformerWarmedUp)
    }

    // MARK: B-5 安全与隐私边界

    func testB5OnlineConsentGateBlocksWithoutConsent() async {
        let saved = UserDefaults.standard.object(forKey: OnlineTranslationConsent.key)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: OnlineTranslationConsent.key) }
            else { UserDefaults.standard.removeObject(forKey: OnlineTranslationConsent.key) }
        }
        OnlineTranslationConsent.reset()
        XCTAssertEqual(OnlineTranslationConsent.status, .undecided)
        XCTAssertFalse(OnlineTranslationConsent.isGranted)
        let remote = RemoteTranslator()
        do {
            _ = try await remote.translate("Hello")
            XCTFail("未同意前不得发送在线翻译请求")
        } catch let e as RemoteTranslator.TranslateError {
            if case .consentRequired = e {} else { XCTFail("应抛 consentRequired，实际 \(e)") }
        } catch { XCTFail("错误类型不对：\(error)") }
        do {
            _ = try await remote.probe()
            XCTFail("未同意前不得探活在线后端")
        } catch let e as RemoteTranslator.TranslateError {
            if case .consentRequired = e {} else { XCTFail("probe 应抛 consentRequired，实际 \(e)") }
        } catch { XCTFail("错误类型不对：\(error)") }
        OnlineTranslationConsent.grant()
        XCTAssertEqual(OnlineTranslationConsent.status, .granted)
        OnlineTranslationConsent.deny()
        XCTAssertEqual(OnlineTranslationConsent.status, .denied)
    }

    func testB5LoopbackReviewKeyRandomPerProcess() {
        XCTAssertNotEqual(LocalLLMTranslator.key8089, "rtcap-local")
        XCTAssertTrue(LocalLLMTranslator.key8089.hasPrefix("rtcap-review-"))
        XCTAssertGreaterThan(LocalLLMTranslator.key8089.count, 20)
        XCTAssertEqual(LocalLLMTranslator.key(for: .qwen3_4b), LocalLLMTranslator.processReviewKey8089)
        XCTAssertEqual(LocalLLMTranslator.key(for: .qwen3_0_8b), LocalLLMTranslator.key8088)
    }

    func testB5MeetingFilesAndFoldersPermissions() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rtcap-perm-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let rec = try MeetingRecorder(root: root, date: Date(), create: true)
        defer { rec.finish() }
        let fm = FileManager.default
        func perms(_ url: URL) -> Int {
            (try? fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
        }
        XCTAssertEqual(perms(rec.folderURL) & 0o777, 0o700)
        XCTAssertEqual(perms(rec.wavURL) & 0o777, 0o600)
        let w = MeetingRecordWriter(folderURL: rec.folderURL)
        w.appendCue(logRow: 0, at: Date(), source: "Hello", target: "你好", origin: .system)
        XCTAssertEqual(perms(w.fileURL) & 0o777, 0o600)
        XCTAssertEqual(perms(rec.folderURL) & 0o777, 0o700)
    }
}
