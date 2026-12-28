import AVFoundation
import Foundation
import SwiftUI
import RTCore
import RTModel
import RTASR
import RTTranslation
import RTVerify
import RTStyle

// MARK: - PipelineCoordinator（阶段 3.11）
//
// 流水线的装配根与编排：把 3.1–3.10 的对象接线，承载原 AppModel 的
// 事件处理 handle / 请求翻译转发 / 提交 commitCurrent / 上移 pushCurrentUp /
// 断句巡检 startEndpoint+tickEndpoint / 语言对互换 / 翻译方式与路由应用 / 清历史 / 预热。
// 所有状态都落在各自对象里，这里只做"按顺序调用"。

@MainActor
public final class PipelineCoordinator {

    public let settings: SettingsStore
    public let engine: TranslationEngine
    public let styleStore: StyleStore
    public let overlay: OverlayRendering
    public let speechOutput: SpeechOutput

    /// B-2：会话级单一字幕准入服务（内部持有 HistoryMarkStore；所有入口统一走 admit）
    public let admission = SubtitleAdmissionService()
    /// 兼容只读视图：历史标记账本本体在 admission 内部
    public var historyMarks: HistoryMarkStore { admission.historyStore }

    public let splitter: EndpointSplitter
    public let recorder: CueRecorder
    public let stage: SubtitleStage
    public let speech: SpeechController
    public let dispatcher: TranslationDispatcher
    public let queue: SentenceQueue
    public let gate: ProcessGateAdapter
    public let modelAsset: ModelAssetService
    public let session: SessionController

    /// 分开识别双车道（仅「两路都开 + 分开识别并标来源」时非空）
    public var lanes: [CaptureSourceTag: RecognitionLane] = [:]
    /// 电脑车道最近提交的句子（L3 现场文本去重 ±3s 用）
    public var recentSystemTexts: [(source: String, at: Double)] = []
    /// HV-32：话语实例身份装配（会话 + 来源 + 桥 epoch/seq/音频区间；无桥元数据的系统识别按到达序号生成新实例）。
    private let utteranceSessionID = UUID().uuidString
    private var noMetaUtteranceSeq = 0

    func makeUtteranceKey(origin: CaptureSourceTag?, meta: UtteranceMeta?,
                          rangeStart: Double, rangeEnd: Double, isSettled: Bool,
                          currentKey: UtteranceKey? = nil) -> UtteranceKey {
        if let meta {
            return UtteranceKey(sessionID: utteranceSessionID, origin: origin,
                                streamEpoch: meta.streamEpoch, audioStartMs: meta.audioStartMs,
                                audioEndMs: meta.audioEndMs, seq: meta.seq)
        }
        // 无桥元数据（系统识别/旧探针）：同一句的 partial 与 final（rangeStart 相同）复用当前实例；
        // 下一句 rangeStart 前进（或已提交后）生成新实例。
        if let currentKey, currentKey.origin == origin,
           abs(Double(currentKey.audioStartMs) / 1000.0 - rangeStart) < 0.15 {
            return currentKey
        }
        noMetaUtteranceSeq += 1
        let startMs = max(0, Int((rangeStart * 1000.0).rounded()))
        let endMs = max(startMs, Int((rangeEnd * 1000.0).rounded()))
        return UtteranceKey(sessionID: utteranceSessionID, origin: origin, streamEpoch: 0,
                            audioStartMs: startMs, audioEndMs: endMs, seq: noMetaUtteranceSeq)
    }

    public init(settings: SettingsStore, engine: TranslationEngine, styleStore: StyleStore,
         overlay: OverlayRendering, speechOutput: SpeechOutput) {
        self.settings = settings
        self.engine = engine
        self.styleStore = styleStore
        self.overlay = overlay
        self.speechOutput = speechOutput

        splitter = EndpointSplitter()
        recorder = CueRecorder()
        stage = SubtitleStage(settings: settings, styleStore: styleStore, overlay: overlay)
        speech = SpeechController(settings: settings, output: speechOutput)
        dispatcher = TranslationDispatcher(engine: engine)
        queue = SentenceQueue(engine: engine)
        gate = ProcessGateAdapter(engine: engine)
        modelAsset = ModelAssetService(settings: settings, engine: engine)
        session = SessionController(settings: settings, engine: engine, modelAsset: modelAsset, speechLight: speechOutput.activity)

        // B-2：同一准入服务注入所有组件（历史标记账本为其内部组件）
        recorder.admission = admission
        queue.admission = admission
        gate.admission = admission
        dispatcher.admission = admission
        speechOutput.markedTextFilter = { [weak admission] text in
            admission?.blockIfHistory(text, gate: "SpeechOutput.speak") ?? false
        }

        // 交叉引用
        queue.settings = settings
        queue.stage = stage
        queue.recorder = recorder
        queue.gate = gate
        queue.dispatcher = dispatcher
        queue.coordinator = self

        dispatcher.settings = settings
        dispatcher.stage = stage
        dispatcher.queue = queue
        dispatcher.recorder = recorder
        dispatcher.gate = gate
        dispatcher.session = session
        dispatcher.speech = speech
        dispatcher.coordinator = self

        gate.settings = settings
        gate.stage = stage
        gate.queue = queue
        gate.recorder = recorder
        gate.coordinator = self
        engine.setReviewModelChoice(gate.processVerification.reviewModelChoice)
        engine.onMachineFallback = { [weak gate] in
            gate?.processVerification.recordMachineFallback()
        }

        speech.stage = stage
        speech.admission = admission

        session.splitter = splitter
        session.queue = queue
        session.dispatcher = dispatcher
        session.stage = stage
        session.speech = speech
        session.coordinator = self

        stage.onResetQueueIDs = { [weak self] in self?.queue.resetIDsForScreenClear() }
        stage.onClearOnScreen = { [weak self] in self?.dispatcher.resetCompletion() }

        // CueRecorder 依赖注入（原 AppModel.init 3.3 接线）
        let eng = engine
        let st = stage
        let q = queue
        recorder.translator = { text in
            try await eng.translate(text)
        }
        recorder.asrMsProvider = { [weak st] in st?.currentAsrMs ?? 0 }
        recorder.mtMsProvider = { [weak st] in st?.currentMtMs ?? 0 }
        // HV-32：recordCue 旧路径也不按文本指纹吞重复（新实例逐条写历史、各拿新 mark）。
        recorder.checkRecent = { _ in false }
        recorder.noteCommit = { [weak q] s in q?.noteCommitted(s) }

        splitter.onTick = { [weak self] in self?.tickEndpoint() }
    }

    /// 过程验证第二层：安装 Transformer 复核接线。
    public func installProcessReviewerWiring() {
        gate.installProcessReviewerWiring()
    }

    // MARK: 语言对 / 路由 / 翻译方式

    @discardableResult
    public func swapLanguages() -> Bool {
        guard !session.isRunning,
              let newSource = SettingsStore.mtToASRLocale[settings.targetLocale],
              let newTarget = SettingsStore.asrToMTLocale[settings.sourceLocale] else { return false }
        settings.sourceLocale = newSource
        settings.targetLocale = newTarget
        modelAsset.refreshTranslationConfig()
        Task { await modelAsset.checkPairStatus() }
        RuntimeClock.trace("language: swap -> 识别 \(settings.sourceLocale) → 翻译 \(settings.targetLocale)")
        return true
    }

    /// 让引擎的通道与当前选择对齐。
    /// 运行中也能切:引擎按「有没有 remote」分派,所以这里只需要接上或断开。
    public func applyTranslationMode() {
        switch settings.translationMode {
        case .local:
            engine.dropRemote()
            modelAsset.refreshOfflineInfo()
        case .online:
            engine.noteBackend("在线 · 待探测")
            if !engine.hasRemote {
                Task { await session.probeRemote() }
            }
        }
    }

    /// 当前生效的兜底策略（界面展示 failStreak / recoverStreak / trialIntervalSec 用）
    public var routingPolicy: FallbackPolicy { settings.currentRoutingConfig().policy }

    /// 模型页「当前」一行的文案（2026-12-27 模型页改动：原「当前识别 / 当前翻译」两行合并）。
    public var routingStatusText: String {
        if session.isRunning {
            return "识别 \(session.asrRouteText) · 翻译 \(engine.routeText)"
        }
        let asr = settings.runMode == .fallbackOnly ? settings.asrFallbackModel.label : settings.asrTransformerModel.label
        let mt = settings.runMode == .fallbackOnly ? "兜底机翻" : settings.mtTransformerModel.label
        return "\(asr) → \(mt) · 未启动"
    }

    /// 设置变更：下发给翻译引擎；正在运行时识别侧也按新配置重建后端。
    public func applyRoutingConfig() {
        let c = settings.currentRoutingConfig()
        session.asrSwitch.policy = c.policy
        engine.configure(runMode: c.runMode, model: c.mtTransformer, policy: c.policy)
        engine.setReviewModelChoice(gate.processVerification.reviewModelChoice)
        engine.targetLocale = settings.targetLocale
        // P2-3：切到非 Transformer 通道时立即释放 4B 复核服务端
        if !engine.transformerRouteActive {
            LocalLLMTranslator.shutdownReviewServer(reason: "翻译路由不使用 Transformer")
        }
        if session.isRunning { session.applyASRPlan(reason: "设置变更") }
    }

    /// 识别侧：选择识别模型（Transformer 侧 / 兜底侧）。
    /// 运行中立刻按新模式重建识别后端；未运行只落配置，下次启动生效。
    public func selectModel(transformer: ASRTransformerModel? = nil, fallback: ASRFallbackModel? = nil) {
        if let transformer, transformer != settings.asrTransformerModel { settings.asrTransformerModel = transformer }
        if let fallback, fallback != settings.asrFallbackModel { settings.asrFallbackModel = fallback }
        RuntimeClock.trace("model: select_model asrTransformer=\(settings.asrTransformerModel.rawValue) asrFallback=\(settings.asrFallbackModel.rawValue)")
    }

    /// 翻译侧：手动切到兜底机翻（true）/ 切回 Transformer（false）。仅 auto_fallback 有效。
    @discardableResult
    public func useTranslateFallback(_ on: Bool) -> Bool {
        guard settings.runMode == .autoFallback else { return false }
        return engine.useFallback(on)
    }

    // MARK: 断句

    /// 识别器对连续语音几乎不给 final,只能靠「停顿」判断一句话说完。
    public func startEndpoint() {
        splitter.lastResultAt = RuntimeClock.now()
        splitter.startTimer()
    }

    public var endpointSentenceSilence: Double { EndpointSplitter.sentenceSilence(for: session.asrActivePlan) }

    /// 过程验证（端点）统一判定（单路与双车道共用；探针可直接测）。
    /// 返回 `deferNote`：没标点 + 刚过静音阈值 2.2s（<2.8s）→ 应多等 0.6s；
    /// `longNote`：超长强切（>14s）→ 照旧强切但标一条提示。
    public func endpointVerificationPlan(quiet: Double, ended: Bool, elapsed: Double) -> (deferNote: String?, longNote: String?) {
        guard gate.processVerification.isActive else { return (nil, nil) }
        let epv = ProcessVerifier.verifyEndpoint(tailSilence: quiet, hasTerminalPunct: ended, duration: elapsed)
        switch epv.action {
        case .deferUntilNextBlock(let why): return (why, nil)
        case .fixed(let why): return (nil, why)
        default: return (nil, nil)
        }
    }

    public func tickEndpoint() {
        // 暂停期间不跑识别路由与端点判定
        guard !session.isPaused else { return }
        session.tickRouting()   // 自动兜底巡检：识别侧到点试切 / 试切超时回兜底
        session.tickASRWatchdog() // B-1.2 监控告警观测器（4s 无输出仅告警，不做自动恢复）
        if !lanes.isEmpty {
            tickLaneEndpoints()
            return
        }
        // HV-33 B-3：源句子边界唯一由桥端句子事件(stable_final: punctuation_stable/silence/max_duration/eof)决定；
        // App 的静音/译文标点/14s 墙钟计时器不再提交、不再切分源句（显示停留/队列保护留在 UI 层）。
    }

    // MARK: 清历史

    public func clearHistory() {
        recorder.cues.removeAll()
        stage.clearOnScreen()
        stage.currentHistoryMark = nil
        stage.previousHistoryMark = nil
        stage.currentUtteranceKey = nil
        stage.previousUtteranceKey = nil
        admission.clearHistory()
        queue.recentCommits.removeAll()
        queue.recentCommitUtteranceKeys.removeAll()
        queue.lastCommittedSource = ""
        queue.lastCommittedAt = 0
        speech.spokenText = ""
        dispatcher.lastTranslated = ""
    }

    /// 预热翻译通道。
    public func warmUpEngine() {
        Task { @MainActor in
            if let (out, elapsed) = await engine.warmUp() {
                RuntimeClock.trace(String(format: "engine: 预热完成 %.0fms(out=%@)", elapsed * 1000, out))
            } else {
                RuntimeClock.trace("engine: 预热失败")
            }
        }
    }

    // MARK: 上移与提交

    /// 把正在显示的这句推到上一行（HV-33：同 sentenceKey 原位更新，不同 key 才顶行）。
    public func pushCurrentUp() {
        let shownFor = stage.fullShownAt > 0 ? max(0, RuntimeClock.now() - stage.fullShownAt) : 0
        overlay.beginReplaceBlock(shownFor: shownFor)
        let finished = stage.currentSource.trimmingCharacters(in: .whitespacesAndNewlines)
        let finishedID = queue.currentSentenceID
        let finishedSourceRevision = queue.currentSourceRevision
        let finishedTargetRevision = queue.currentTargetRevision
        let finishedWasProvisional = stage.targetIsProvisional
        if !finished.isEmpty {
            let wasCommittedFinal = stage.currentCommitted && !stage.targetIsProvisional
                && !stage.currentTarget.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && CueText.normalizedForCompare(stage.currentTarget) != CueText.normalizedForCompare(finished)
            commitCurrent(final: false, performScreenTransition: false)
            // HV-33：队列已定稿上屏的整句无需再补翻（旧路径重翻会把刚拿到的译文覆盖成原文/机翻）。
            if !wasCommittedFinal {
                dispatcher.finishTranslate(finished, sentenceID: finishedID, revision: finishedSourceRevision)
            }
        }
        let prevMark = stage.currentHistoryMark
        let prevKey = stage.currentUtteranceKey

        stage.holdTask?.cancel()
        stage.holdTask = nil
        stage.holdGeneration += 1

        let t = stage.currentTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        let s = stage.currentSource.trimmingCharacters(in: .whitespacesAndNewlines)

        stage.currentSource = ""
        stage.currentTarget = ""
        stage.targetIsProvisional = false
        stage.fullShownAt = 0
        stage.currentCommitted = false
        stage.currentHistoryMark = nil
        stage.currentUtteranceKey = nil
        queue.currentSentenceID = nil
        queue.shownSentenceID = nil
        queue.currentSourceRevision = 0
        queue.currentTargetRevision = 0

        guard !t.isEmpty || !s.isEmpty else { return }
        guard styleStore.style.hold.keepPrevious else {
            stage.previousSource = ""
            stage.previousTarget = ""
            stage.previousTargetIsProvisional = false
            stage.previousHistoryMark = nil
            stage.previousUtteranceKey = nil
            queue.previousSentenceID = nil
            queue.previousSourceRevision = 0
            queue.previousTargetRevision = 0
            return
        }
        stage.previousSource = s
        stage.previousTarget = t
        stage.previousTargetIsProvisional = finishedWasProvisional
        stage.previousHistoryMark = prevMark
        stage.previousUtteranceKey = prevKey
        queue.previousSentenceID = finishedID
        queue.previousSourceRevision = finishedSourceRevision
        queue.previousTargetRevision = finishedTargetRevision
        RuntimeClock.trace("hold: 顶上去 prev=\(t.prefix(20))")
    }

    public func commitCurrent(final: Bool, announce: Bool = true, leaveOnScreen: Bool = false,
                       recordHistory: Bool = true,
                       performScreenTransition: Bool = true) {
        let showIDSnapshot = queue.currentSentenceID ?? queue.shownSentenceID
        let targetWasProvisional = stage.targetIsProvisional
        let src = stage.currentSource.trimmingCharacters(in: .whitespacesAndNewlines)
        var raw = stage.currentTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        var translatedSuppressed = false
        let looksTruncated = !raw.isEmpty && src.count >= 12
            && Double(raw.count) < Double(src.count) * 0.25
        var keptScreenTranslation = false
        if looksTruncated {
            raw = ""
            translatedSuppressed = true
            if targetWasProvisional || stage.currentTarget.isEmpty {
                stage.currentTarget = src
            } else {
                keptScreenTranslation = true
            }
            RuntimeClock.trace("cue: 译文疑似截断(\(raw.count)/\(stage.currentTarget.count)),等补翻")
        }
        var dst = raw.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) ? raw : ""
        if !dst.isEmpty,
           CueText.normalizedForCompare(dst) == CueText.normalizedForCompare(src) {
            dst = ""
        }
        guard !src.isEmpty else { return }
        let currentKey = stage.currentUtteranceKey
        if recordHistory, let ownMark = stage.currentHistoryMark {
            let sameSource = ownMark.source == src
                || ownMark.fingerprint == HistoryMark.fingerprint(src)
            // HV-33：有 sentenceKey 时同 key = 同句（revision 可改写原位更新）；
            // 旧探针/无 key 直调 commitCurrent 时只在同文同句才视作同实例，不同文本按新句入历史。
            let sameOccurrence: Bool
            if let currentKey {
                sameOccurrence = ownMark.utteranceKey == currentKey
            } else {
                sameOccurrence = ownMark.utteranceKey == nil && sameSource
            }
            if sameOccurrence {
                if let idx = recorder.cues.lastIndex(where: { $0.historyMark?.id == ownMark.id || $0.logRow == ownMark.row }) {
                    if sameSource {
                        // 同句同文重复定稿：不新增行；若此时才有更好译文则补到同一行。
                        if !dst.isEmpty,
                           recorder.cues[idx].target == recorder.cues[idx].source
                            || dst.count > recorder.cues[idx].target.count {
                            recorder.updateCueTarget(idx, dst)
                            if stage.currentSource == src { stage.currentTarget = dst }
                            RuntimeClock.trace("cue: 同句重复定稿补译文(\(dst.count) 字)，原位更新")
                        } else {
                            RuntimeClock.trace("admission: 当前实例已入历史 #\(ownMark.id)，跳过重复定稿")
                        }
                        return
                    }
                    // HV-33：同一 sentenceKey/revision 的改写 → 原位替换屏上行、历史同一行/同一 mark。
                    let old = recorder.cues[idx]
                    let newTarget: String
                    if dst.isEmpty {
                        newTarget = src
                    } else if stage.targetIsProvisional && old.target != old.source && !final {
                        newTarget = old.target
                    } else {
                        newTarget = dst
                    }
                    recorder.cues[idx].source = src
                    recorder.cues[idx].target = newTarget
                    recorder.cues[idx].isFinal = final
                    recorder.cues[idx].revision = queue.currentSourceRevision
                    recorder.cues[idx].utteranceKey = currentKey ?? old.utteranceKey
                    recorder.cues[idx].historyMark = ownMark
                    if let row = old.logRow {
                        SubtitleLog.shared.replaceRow(row: row, source: src, target: newTarget)
                    }
                    admission.historyStore.updateSource(id: ownMark.id, source: src, row: old.logRow)
                    if let updated = admission.historyStore.mark(id: ownMark.id) {
                        stage.currentHistoryMark = updated
                    } else {
                        var updated = ownMark
                        updated.source = src
                        stage.currentHistoryMark = updated
                    }
                    stage.targetIsProvisional = dst.isEmpty || targetWasProvisional || !final
                    RuntimeClock.trace("cue: 同句 revision 原位更新历史行 [\(old.source.prefix(12))] → [\(src.prefix(16))]")
                    return
                }
            }
        }
        if recordHistory, queue.isRecentCommitted(src, utteranceKey: currentKey) {
            RuntimeClock.trace("cue: 跳过同 sentenceKey 重复定稿(\(src.count) 字)")
            return
        }
        stage.targetIsProvisional = dst.isEmpty || targetWasProvisional || !final
        if keptScreenTranslation && final { stage.targetIsProvisional = false }
        if !stage.targetIsProvisional { stage.fullShownAt = RuntimeClock.now() }
        RuntimeClock.trace("cue: 提交 src=[\(String(src.prefix(8)))] raw=[\(String(raw.prefix(8)))] dst=[\(String(dst.prefix(8)))] suppressed=\(translatedSuppressed) prov=\(stage.targetIsProvisional)")
        let shown = dst.isEmpty ? src : dst
        if dst.isEmpty && !raw.isEmpty { RuntimeClock.trace("cue: 译文无内容(\(raw)),退回原文") }
        RuntimeClock.trace("cue: \(src.prefix(28)) => \(shown.prefix(28)) | asr=\(Int(stage.currentAsrMs))ms mt=\(Int(stage.currentMtMs))ms")
        var committedHistoryMark: HistoryMark? = stage.currentHistoryMark
        if recordHistory {
            let origin = stage.currentOrigin
            let mark0 = admission.registerHistory(text: src, origin: origin, row: nil, utteranceKey: currentKey)
            let row = SubtitleLog.shared.append(source: src, target: shown, origin: origin, markID: mark0?.id)
            var mark = mark0
            if let id = mark0?.id {
                admission.setHistoryRow(id: id, row: row)
                mark?.row = row
            }
            committedHistoryMark = mark
            recorder.cues.append(Cue(
                source: src,
                target: shown,
                isFinal: final,
                asrMs: stage.currentAsrMs,
                mtMs: stage.currentMtMs,
                sentenceID: showIDSnapshot,
                revision: queue.currentSourceRevision,
                logRow: row,
                origin: origin,
                spokenAt: Date(),
                degraded: stage.currentDegraded,
                historyMark: mark,
                utteranceKey: currentKey))
        }
        if recordHistory { stage.currentHistoryMark = committedHistoryMark }
        queue.noteCommitted(src, utteranceKey: currentKey)
        if recorder.cues.count > CueRecorder.maxCuesInMemory {
            recorder.cues.removeFirst(recorder.cues.count - CueRecorder.maxCuesInMemory)
        }
        if announce, !dst.isEmpty {
            let tail = speech.unspokenTail(of: dst)
            if !tail.isEmpty {
                speechOutput.append(tail, targetLocale: settings.targetLocale)
                speech.lastSpeakAt = RuntimeClock.now()
            }
            RuntimeClock.trace("speech=: 定稿补念 \(tail.count) 字(整句 \(dst.count),已念 \(speech.spokenText.count))")
        }
        speech.spokenText = ""
        dispatcher.lastTranslated = ""
        stage.cueStartedAt = RuntimeClock.now()

        if leaveOnScreen {
            stage.currentCommitted = true
            stage.scheduleHold()
        } else if performScreenTransition {
            pushCurrentUp()
        }
    }

    public static let duplicateWindow: Double = SentenceQueue.duplicateWindow

    // MARK: 事件处理

    public func handle(_ event: ASREvent, origin: CaptureSourceTag? = nil) {
        // P0-3：任何原始 ASR partial/final（history-gate 拒收前）都算“识别还活着”。
        if case .result = event { session.noteASROutput() }
        if let origin {
            handleLaneEvent(origin, event)
            return
        }
        handleMain(event)
    }

    private func handleMain(_ event: ASREvent) {
        switch event {
        case .log(let msg):
            session.modelNote = msg
            RuntimeClock.trace("asr: \(msg)")
            if msg.contains("下载") { session.status = "正在下载语音模型…" }

        case .failure(let msg):
            RuntimeClock.trace("asr: 失败 \(msg)")
            session.errorText = msg

        case .result(let t):
            let rawText = t.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawText.isEmpty else { return }
            splitter.lastResultAt = RuntimeClock.now()
            gate.processVerification.recordRawASR()
            guard let verifiedRecognition = gate.applyProcessRecognition(rawText) else { return }
            gate.processVerification.recordKeptASR()

            var text = verifiedRecognition
            // HV-33：句子状态由桥端句子槽状态机给出；App 不按文本相似度/译文标点/墙钟猜边界。
            let metaState = t.utterance?.sentenceState
            let isFinalEvent = metaState == .stableFinal || (metaState == nil && t.isSettled)
            let utteranceKey = makeUtteranceKey(origin: nil, meta: t.utterance,
                                                rangeStart: t.rangeStart, rangeEnd: t.rangeEnd,
                                                isSettled: isFinalEvent, currentKey: stage.currentUtteranceKey)
            let replayCandidate = t.utterance?.isReplayCandidate ?? false
            if isFinalEvent {
                // 验收日志：每条 final 带 sentenceKey/revision/真实音频区间/定稿原因（HV-33）
                let ep = t.utterance?.streamEpoch ?? utteranceKey.streamEpoch
                let sq = t.utterance?.seq ?? utteranceKey.seq
                let rev = t.utterance?.revision ?? 0
                let a0 = t.utterance?.audioStartMs ?? utteranceKey.audioStartMs
                let a1 = t.utterance?.audioEndMs ?? utteranceKey.audioEndMs
                let br = t.utterance?.boundaryReason ?? "backend_final"
                RuntimeClock.trace("sentence-final: key=epoch\(ep)#seq\(sq) rev=\(rev) audio=[\(a0),\(a1)] boundary=\(br)")
            }

            // 异常超长多句 final（旧后端兼容）：按句拆分并给每句派生独立 sentenceKey/真实音频区间，不截尾丢句。
            if isFinalEvent, ProcessGateAdapter.isOversizedFinal(text) {
                if replayCandidate {
                    _ = admission.admit(text: text, origin: nil, gate: "PipelineCoordinator.handleMain-oversized-replay",
                                        utteranceKey: utteranceKey, isReplayCandidate: true, isFinal: true)
                    return
                }
                let allPieces = ProcessVerifier.splitSentences(text)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                guard !allPieces.isEmpty else { return }
                let count = allPieces.count
                let span = max(1, utteranceKey.audioEndMs - utteranceKey.audioStartMs)
                let per = max(1, span / count)
                for (idx, piece) in allPieces.enumerated() {
                    let startMs = utteranceKey.audioStartMs + idx * per
                    let rawEnd = startMs + per
                    let endMs = idx == count - 1
                        ? max(startMs + 1, utteranceKey.audioEndMs)
                        : min(max(startMs + 1, rawEnd), max(startMs + 1, utteranceKey.audioEndMs))
                    let pieceKey = UtteranceKey(sessionID: utteranceKey.sessionID, origin: utteranceKey.origin,
                                                streamEpoch: utteranceKey.streamEpoch,
                                                audioStartMs: startMs, audioEndMs: endMs,
                                                seq: utteranceKey.seq * 1000 + idx + 1)
                    queue.enqueueSettled(piece, historyFiltered: false, utteranceKey: pieceKey)
                }
                RuntimeClock.trace("seg: 超长 final（\(count) 句 / \(text.count) 字）→ 逐句保留，不截尾丢句")
                return
            }

            // HV-33：同一 sentenceKey 的 revision 更新已在首次准入时通过，不再把同 key 新 revision 当重复拒绝；
            // 但回放候选仍必须走准入拒绝。不同 sentenceKey（新句）照常过统一准入层（同文放行/旧标拒绝）。
            let sameKeyRevisionUpdate = stage.currentUtteranceKey == utteranceKey
                && !stage.currentSource.isEmpty
            if sameKeyRevisionUpdate, !replayCandidate {
                gate.processVerification.recordAdmitted()
            } else {
                switch admission.admit(text: text, origin: nil, gate: "PipelineCoordinator.handleMain",
                                       utteranceKey: utteranceKey, isReplayCandidate: replayCandidate,
                                       isFinal: isFinalEvent) {
                case .reject:
                    return
                case .split(let kept, let rejected):
                    gate.processVerification.recordAdmitted(kept.count)
                    RuntimeClock.trace("admission: 混合块保留 \(kept.count) 句新句 / 拒绝 \(rejected.count) 句旧句")
                    text = kept.joined(separator: " ")
                case .accept:
                    gate.processVerification.recordAdmitted()
                    break
                }
            }

            // HV-33：句子边界唯一由 sentenceKey 决定：同 key revision 原位更新，不同 key 才顶行。
            let sameUtterance = stage.currentUtteranceKey == utteranceKey
            if !stage.currentSource.isEmpty, !sameUtterance {
                pushCurrentUp()
            }

            if stage.currentSource.isEmpty {
                stage.currentHistoryMark = nil
                stage.currentUtteranceKey = utteranceKey
                queue.currentUtteranceKey = utteranceKey
                stage.cueStartedAt = RuntimeClock.now()
                stage.fullShownAt = 0
                stage.currentDegraded = false
                stage.progressiveRecorded = false
                stage.endpointWaitLogged = false
                stage.endpointLongLogged = false
            }
            if queue.currentSentenceID == nil {
                queue.currentSentenceID = queue.nextSentenceID
                queue.nextSentenceID += 1
                queue.currentSourceRevision = 0
                queue.currentTargetRevision = 0
                dispatcher.completionTries = 0
            }
            if text != stage.currentSource {
                queue.currentSourceRevision += 1
                if sameUtterance, stage.currentCommitted {
                    // 同句 revision 改写：上一版已定稿过，但新 revision 尚未定稿 → 允许再次入队原位更新同一行。
                    stage.currentCommitted = false
                }
                let sameLine = sameUtterance || stage.currentSource.isEmpty
                if sameLine, !stage.currentTarget.isEmpty {
                    if stage.targetIsProvisional,
                       CueText.normalizedForCompare(stage.currentTarget)
                            == CueText.normalizedForCompare(stage.currentSource) {
                        stage.currentTarget = text
                        RuntimeClock.trace("渐进: 更新翻译等待占位原文")
                    } else {
                        RuntimeClock.trace("渐进: 同句 revision 更新,保留已有译文")
                    }
                } else if let cached = dispatcher.cachedTranslation(for: text) {
                    stage.currentTarget = cached
                    stage.targetIsProvisional = true
                    if !stage.progressiveRecorded {
                        stage.progressiveRecorded = true
                        stage.progressiveLatencyMs = max(0, RuntimeClock.now() - stage.cueStartedAt) * 1000
                    }
                    recorder.backfillHistory(text: text, target: cached, sentenceID: queue.currentSentenceID,
                                             revision: queue.currentSourceRevision)
                } else {
                    stage.currentTarget = text
                    stage.targetIsProvisional = true
                }
            }
            stage.currentSource = text
            stage.currentUtteranceKey = utteranceKey
            stage.currentAsrMs = max(0, RuntimeClock.now() - session.audioOffset - t.rangeEnd) * 1000

            if isFinalEvent {
                queue.lastSettledText = text
                queue.lastSettledRangeEnd = t.rangeEnd
                queue.lastSettledUtteranceKey = utteranceKey
                queue.enqueueSettled(text, utteranceKey: utteranceKey)
            } else {
                let arrival = RuntimeClock.now()
                let grew = text.count - dispatcher.lastTranslated.count >= 4
                let waited = RuntimeClock.now() - dispatcher.lastFire >= 0.55
                let isShort = text.count <= 24
                if !dispatcher.busy && text != dispatcher.lastTranslated && (grew || waited || isShort) {
                    requestTranslation(text, arrival: arrival, audioEnd: t.rangeEnd,
                                       final: false, sentenceID: queue.currentSentenceID,
                                       revision: queue.currentSourceRevision)
                }
                dispatcher.maybeCompleteOnScreen()
            }
        }
    }

    public func requestTranslation(_ text: String, arrival: Double, audioEnd: Double,
                            final: Bool, sentenceID: Int? = nil,
                            revision: Int? = nil) {
        dispatcher.requestTranslation(text, arrival: arrival, audioEnd: audioEnd,
                                      final: final, sentenceID: sentenceID, revision: revision)
    }
}