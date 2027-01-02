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
    /// 0.2.14：音频中断重复 final 护栏（连续同文 final 无新增有效语音证据则拦截）
    public let repeatedFinalGuard = RepeatedFinalGuard()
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
    /// 每次开始监听都换新 sessionID：识别桥每轮从 epoch=1/seq=1/audio=0 重新计数，
    /// 若跨监听复用同一 sessionID，第二轮 key 会与第一轮完全相同而被准入层当成旧句拒收。
    private var utteranceSessionID = UUID().uuidString
    private var noMetaUtteranceSeq = 0
    /// P1-5：最近一次 partial 的音频结束点（秒，与 rangeEnd 同口径），用于 latency-anomaly 解释桥端滞后。
    private var lastPartialAudioEnd: Double = 0

    /// 后续预览约跟上一个 0.5s 识别块，仍由调度器合并在途请求。
    public static let partialGrowThreshold = 4
    public static let partialWaitThreshold = 0.45
    public static let shortImmediateMaxChars = 16

    /// 纯决策：是否值得为一个新的 partial revision 发起预览翻译。
    /// 首稿、短句和改写立即请求。纯追加的小变化合并到下一次更新。
    public static func shouldRequestPartialPreview(text: String, lastTranslated: String,
                                                   waited: Double, isFirstPreview: Bool) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if isFirstPreview { return true }
        let previous = lastTranslated.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != previous else { return false }
        if trimmed.count <= shortImmediateMaxChars { return true }
        // Coalesce a recognizer growing the last word even when that word
        // cannot yet share a displayed translation with its old spelling.
        if !trimmed.hasPrefix(previous) && !CueText.canExtendPreview(from: previous, to: trimmed) { return true }
        if trimmed.count - previous.count >= partialGrowThreshold { return true }
        return waited >= partialWaitThreshold
    }

    /// 开始一次新的监听会话：换新的话语会话身份，并清空准入层本轮的到访/回放窗口，
    /// 保留历史账本与已落盘流水；同轮内 partial→final 继续复用同一 key。
    public func beginNewListeningSession() {
        stage.reader?.reset()
        utteranceSessionID = UUID().uuidString
        noMetaUtteranceSeq = 0
        admission.beginSession()
        repeatedFinalGuard.reset()
        for lane in lanes.values { lane.repeatedFinalGuard.reset() }
        queue.recentCommits.removeAll()
        queue.recentCommitUtteranceKeys.removeAll()
        queue.lastCommittedSource = ""
        queue.lastCommittedAt = 0
        queue.lastSettledText = ""
        queue.lastSettledRangeEnd = .infinity
        queue.lastSettledUtteranceKey = nil
        lastPartialAudioEnd = 0
        stage.resetLatencyMetrics()
    }

    /// 兼容旧命名；等价于 beginNewListeningSession()。
    public func beginListeningSession() { beginNewListeningSession() }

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
        recorder.settings = settings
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
        engine.setReviewPreference(gate.processVerification.reviewPreference)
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

        stage.reader = CaptionReader(stage: stage, dispatcher: dispatcher)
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
        recorder.noteCommitWithKey = { [weak q] source, key in q?.noteCommitted(source, utteranceKey: key) }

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

    /// 目标语言切换：通知引擎并立刻失效旧语种作业/预览缓存。
    public func applyTargetLocaleChange(_ locale: String) {
        engine.targetLocale = locale
        dispatcher.syncRouteIfNeeded()
    }

    /// 设置变更：下发给翻译引擎；正在运行时识别侧也按新配置重建后端。
    public func applyRoutingConfig() {
        let c = settings.currentRoutingConfig()
        session.asrSwitch.policy = c.policy
        engine.configure(runMode: c.runMode, model: c.mtTransformer, policy: c.policy)
        engine.setReviewModelChoice(gate.processVerification.reviewModelChoice)
        engine.setReviewPreference(gate.processVerification.reviewPreference)
        engine.targetLocale = settings.targetLocale
        dispatcher.syncRouteIfNeeded()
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
        engine.reconcileReviewResources() // B1：低内存降级后 ≤2s 释放 4B 复核服务，不等下一次复核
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
        repeatedFinalGuard.reset()
        for lane in lanes.values { lane.repeatedFinalGuard.reset() }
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
        stage.beginDisplayUpdate()
        defer { stage.endDisplayUpdate() }
        let shownFor = stage.fullShownAt > 0 ? max(0, RuntimeClock.now() - stage.fullShownAt) : 0
        let finishedFullShownAt = stage.fullShownAt
        stage.beginReplacement(shownFor: shownFor)
        let finished = stage.currentSource.trimmingCharacters(in: .whitespacesAndNewlines)
        let finishedID = queue.currentSentenceID
        let finishedSourceRevision = queue.currentSourceRevision
        let finishedTargetRevision = queue.currentTargetRevision
        let finishedTranslationState = queue.currentTranslationState
        let finishedWasProvisional = stage.targetIsProvisional
        let finishedDegraded = stage.currentDegraded
        if !finished.isEmpty {
            if stage.currentSentenceState == .provisional {
                // HV-34：provisional 只是实时显示，换句时直接丢弃；不写历史、不注册 HistoryMark、不补翻/补念。
                RuntimeClock.trace("cue: provisional 换句丢弃，不入历史 [\(String(finished.prefix(16)))]")
            } else {
                let wasCommittedFinal = stage.currentCommitted && !stage.targetIsProvisional
                    && TranslationText.isUsableTranslation(source: finished, target: stage.currentTarget, targetLocale: settings.targetLocale)
                // 根因修复（HV-35）：已定稿上屏的句子已经写过终稿历史/已注册 HistoryMark。
                // pushCurrentUp 只负责“离开当前显示并顶到上一行”，不得再以 final:false 调 commitCurrent
                // 追加一条草稿历史行与重复 cue（否则每句换行都会多出一条草稿行、破坏队列/历史顺序）。
                if !wasCommittedFinal {
                    commitCurrent(final: false, performScreenTransition: false)
                }
                // HV-33：队列已定稿上屏的整句无需再补翻（旧路径重翻会把刚拿到的译文覆盖成原文/机翻）。
                if !wasCommittedFinal {
                    dispatcher.finishTranslate(finished, sentenceID: finishedID, revision: finishedSourceRevision)
                }
            }
        }
        let prevMark = stage.currentHistoryMark
        let prevKey = stage.currentUtteranceKey

        stage.cancelHold()

        let t = stage.currentTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        let s = stage.currentSource.trimmingCharacters(in: .whitespacesAndNewlines)

        // 先离开停留态再清字段：避免 currentTarget.didSet 在清屏过程中重排一个空句的停留计时。
        stage.currentCommitted = false
        stage.currentSource = ""
        stage.currentTarget = ""
        stage.targetIsProvisional = false
        stage.fullShownAt = 0
        stage.currentHistoryMark = nil
        stage.currentUtteranceKey = nil
        stage.currentSentenceState = nil
        stage.currentSourceFinal = false
        stage.currentVoicedMs = -1
        stage.currentSpeechProbability = -1.0
        queue.currentSentenceID = nil
        queue.shownSentenceID = nil
        queue.currentSourceRevision = 0
        queue.currentTargetRevision = 0
        queue.currentTranslationState = .pending

        guard !t.isEmpty || !s.isEmpty else { return }
        guard styleStore.style.hold.keepPrevious else {
            stage.clearPreviousBlock()
            queue.previousSentenceID = nil
            queue.previousSourceRevision = 0
            queue.previousTargetRevision = 0
            queue.previousTranslationState = .pending
            return
        }
        stage.setPrevious(source: s, target: t, origin: stage.currentOrigin, historyMark: prevMark,
                          provisional: finishedWasProvisional, degraded: finishedDegraded, utteranceKey: prevKey)
        stage.previousFullShownAt = finishedWasProvisional ? 0 : finishedFullShownAt
        queue.previousSentenceID = finishedID
        queue.previousSourceRevision = finishedSourceRevision
        queue.previousTargetRevision = finishedTargetRevision
        queue.previousTranslationState = finishedTranslationState
        RuntimeClock.trace("hold: 顶上去 prev=\(t.prefix(20))")
    }

    public func commitCurrent(final: Bool, announce: Bool = true, leaveOnScreen: Bool = false,
                       recordHistory: Bool = true,
                       performScreenTransition: Bool = true) {
        // HV-34：provisional 只允许显示；即使调用方要求写历史/补念，也在终态层降级拦截。
        // leaveOnScreen=true 仅保留旧探针/旧调用显式展示兼容（现有 132 项测试口径）；
        // 生产换句 pushCurrentUp 已直接跳过 provisional；default/自动提交遇 provisional 一律拦截历史/补念。
        let isProvisionalCommit = stage.currentSentenceState == .provisional && !leaveOnScreen
        let targetWasProvisional0 = stage.targetIsProvisional
        // 根因修复（RC-1/RC-2）：源终态与译文终态分开判定。
        // 真实 ASR 路径里，源句已 stable_final 但译文仍为占位/草稿/失败时，只写“草稿历史行”：
        // 不注册 HistoryMark、不记最近已提交、isFinal=false，终稿到达时由 finalizeHistory 原子升级。
        // 旧探针没有 currentSentenceState/currentSourceFinal，保留 legacy 参数语义。
        let srcForDraftCheck = stage.currentSource.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawForDraftCheck = stage.currentTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        let usableForDraftCheck = !rawForDraftCheck.isEmpty
            && TranslationText.isUsableTranslation(source: srcForDraftCheck, target: rawForDraftCheck, targetLocale: settings.targetLocale)
        let isPipelineSourceFinal = stage.currentSourceFinal || stage.currentSentenceState == .stableFinal
        let isDraftTargetCommit: Bool = {
            if stage.currentSentenceState == .provisional && !leaveOnScreen { return false }
            if isPipelineSourceFinal {
                return stage.targetIsProvisional || !final || !usableForDraftCheck
            }
            return !final && targetWasProvisional0 && !leaveOnScreen
        }()
        let shouldRecordHistory = recordHistory && !isProvisionalCommit
        let shouldRegisterHistoryMark = shouldRecordHistory && !isDraftTargetCommit
        let shouldAnnounce = announce && !isProvisionalCommit && !isDraftTargetCommit
        if isProvisionalCommit && (recordHistory || announce) {
            RuntimeClock.trace("cue: provisional 提交拦截历史/补念，仅保留屏显")
        }
        let showIDSnapshot = queue.currentSentenceID ?? queue.shownSentenceID
        let targetWasProvisional = stage.targetIsProvisional
        let src = stage.currentSource.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = stage.currentTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        // P0-1：删除「译文长度比例 < 25% 判截断」启发式；任何非空译文都按契约状态上屏，长度异常只做复核标记。
        let translatedSuppressed = false
        var dst = raw.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) ? raw : ""
        if !dst.isEmpty,
           !TranslationText.isUsableTranslation(source: src, target: dst, targetLocale: settings.targetLocale) {
            dst = ""
        }
        guard !src.isEmpty else { return }
        let currentKey = stage.currentUtteranceKey
        if shouldRecordHistory, !isDraftTargetCommit, let ownMark = stage.currentHistoryMark {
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
                        // 同句同文重复定稿：不新增行；非空可用译文按版本/终稿位替换同一行（不再用长度比较）。
                        if !dst.isEmpty {
                            let old = recorder.cues[idx]
                            let shouldReplace = !old.isFinal || !old.targetState.isDisplayable || old.target.isEmpty
                                || final || queue.currentSourceRevision >= old.revision
                            if shouldReplace {
                                recorder.updateCueTarget(idx, dst)
                                recorder.cues[idx].isFinal = old.isFinal || !isDraftTargetCommit
                                if let row = old.logRow {
                                    recorder.subLog.updateTarget(row: row, target: dst)
                                }
                                if stage.currentSource == src { stage.currentTarget = dst }
                                RuntimeClock.trace("cue: 同句重复定稿原位更新(\(dst.count) 字)")
                            }
                        } else {
                            RuntimeClock.trace("admission: 当前实例已入历史 #\(ownMark.id)，跳过重复定稿")
                        }
                        if leaveOnScreen { stage.currentCommitted = true; stage.scheduleHold() }
                        return
                    }
                    // HV-33：同一 sentenceKey/revision 的改写 → 原位替换屏上行、历史同一行/同一 mark。
                    let old = recorder.cues[idx]
                    let newTarget: String
                    if dst.isEmpty {
                        // 译文缺失时保留旧的合法译文（若有），绝不退回原文。
                        newTarget = old.targetState.displayableText ?? ""
                    } else if stage.targetIsProvisional && old.targetState.isDisplayable && !final {
                        newTarget = old.target
                    } else {
                        newTarget = dst
                    }
                    let newState: TargetState = newTarget.isEmpty
                        ? (stage.currentTargetState.isFailed ? .failed(stage.currentTargetState.failureReason ?? "译文不可用") : .pending)
                        : (final && !stage.targetIsProvisional ? .final(newTarget, verified: stage.currentTargetState.verified)
                                                               : .provisional(newTarget))
                    recorder.cues[idx].source = src
                    recorder.cues[idx].target = newTarget
                    recorder.cues[idx].targetState = newState
                    recorder.cues[idx].isFinal = final
                    recorder.cues[idx].revision = queue.currentSourceRevision
                    recorder.cues[idx].utteranceKey = currentKey ?? old.utteranceKey
                    recorder.cues[idx].historyMark = ownMark
                    if let row = old.logRow {
                        recorder.subLog.replaceRow(row: row, source: src, target: newTarget)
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
                    if leaveOnScreen { stage.currentCommitted = true; stage.scheduleHold() }
                    RuntimeClock.trace("cue: 同句 revision 原位更新历史行 [\(old.source.prefix(12))] → [\(src.prefix(16))]")
                    return
                }
            }
        }
        if shouldRecordHistory, queue.isRecentCommitted(src, utteranceKey: currentKey) {
            RuntimeClock.trace("cue: 跳过同 sentenceKey 重复定稿(\(src.count) 字)")
            if leaveOnScreen { stage.currentCommitted = true; stage.scheduleHold() }
            return
        }
        stage.targetIsProvisional = dst.isEmpty || targetWasProvisional || !final
        if !stage.targetIsProvisional { stage.fullShownAt = RuntimeClock.now() }
        RuntimeClock.trace("cue: 提交 src=[\(String(src.prefix(8)))] raw=[\(String(raw.prefix(8)))] dst=[\(String(dst.prefix(8)))] suppressed=\(translatedSuppressed) prov=\(stage.targetIsProvisional)")
        // R2-2/R2-3：译文不可用时 displayed target 只能为空（pending/failed），原文绝不写进译文列。
        let shown = dst
        if dst.isEmpty && !raw.isEmpty { RuntimeClock.trace("cue: 译文无内容(\(raw)),保持待翻译/失败状态") }
        RuntimeClock.trace("cue: \(src.prefix(28)) => \(shown.prefix(28)) | asr=\(Int(stage.currentAsrMs))ms mt=\(Int(stage.currentMtMs))ms")
        var committedHistoryMark: HistoryMark? = shouldRegisterHistoryMark ? stage.currentHistoryMark : nil
        if shouldRecordHistory {
            let origin = stage.currentOrigin
            let newIsFinal = final && !isDraftTargetCommit
            // 历史行身份 = UtteranceKey（无 key 的旧探针/旧调用退回 sentenceID）。
            // 草稿、队列回放同一句的草稿、终稿都原位更新同一条记录，不再追加重复行。
            if let idx = recorder.historyIndex(for: currentKey, sentenceID: showIDSnapshot) {
                let old = recorder.cues[idx]
                let keepOldFinal = old.isFinal
                let newTarget: String
                if keepOldFinal && !newIsFinal {
                    newTarget = old.target
                } else if shown.isEmpty {
                    newTarget = keepOldFinal ? old.target : (old.targetState.isDisplayable ? old.target : "")
                } else {
                    newTarget = shown
                }
                let cueTargetState: TargetState = newTarget.isEmpty
                    ? (old.targetState.isFailed
                        ? old.targetState
                        : (stage.currentTargetState.isFailed
                            ? .failed(stage.currentTargetState.failureReason ?? "译文不可用")
                            : .pending))
                    : ((keepOldFinal || newIsFinal)
                        ? .final(newTarget, verified: stage.currentTargetState.verified)
                        : .provisional(newTarget))
                var mark = old.historyMark
                if shouldRegisterHistoryMark {
                    let registered = admission.registerHistory(
                        text: src, origin: origin, row: old.logRow,
                        utteranceKey: currentKey ?? old.utteranceKey)
                    if let registered {
                        mark = registered
                        if let row = old.logRow {
                            admission.setHistoryRow(id: registered.id, row: row)
                        }
                    }
                }
                recorder.cues[idx].source = src
                recorder.cues[idx].target = newTarget
                recorder.cues[idx].targetState = cueTargetState
                recorder.cues[idx].isFinal = keepOldFinal || newIsFinal
                recorder.cues[idx].revision = max(old.revision, queue.currentSourceRevision)
                recorder.cues[idx].sentenceID = showIDSnapshot ?? old.sentenceID
                recorder.cues[idx].utteranceKey = currentKey ?? old.utteranceKey
                recorder.cues[idx].historyMark = mark
                recorder.cues[idx].asrMs = stage.currentAsrMs
                recorder.cues[idx].mtMs = stage.currentMtMs
                if let row = old.logRow {
                    recorder.subLog.replaceRow(row: row, source: src, target: newTarget)
                    if let mark {
                        recorder.subLog.setMarkID(row: row, markID: mark.id)
                        admission.historyStore.updateSource(id: mark.id, source: src, row: row)
                    }
                }
                committedHistoryMark = mark
                RuntimeClock.trace("cue: 历史行 #\(old.logRow ?? -1) 原位更新 final=\(keepOldFinal || newIsFinal ? 1 : 0) draft=\(isDraftTargetCommit ? 1 : 0) mark=\((mark?.id).map(String.init) ?? "-")")
            } else {
                let mark0: HistoryMark? = shouldRegisterHistoryMark
                    ? admission.registerHistory(text: src, origin: origin, row: nil, utteranceKey: currentKey)
                    : nil
                let row = recorder.subLog.append(source: src, target: shown, origin: origin, markID: mark0?.id)
                var mark = mark0
                if let id = mark0?.id {
                    admission.setHistoryRow(id: id, row: row)
                    mark?.row = row
                }
                committedHistoryMark = mark
                let cueTargetState: TargetState = shown.isEmpty
                    ? (stage.currentTargetState.isFailed
                        ? .failed(stage.currentTargetState.failureReason ?? "译文不可用")
                        : .pending)
                    : (final && !stage.targetIsProvisional
                        ? .final(shown, verified: stage.currentTargetState.verified)
                        : .provisional(shown))
                recorder.cues.append(Cue(
                    source: src,
                    target: shown,
                    targetState: cueTargetState,
                    isFinal: newIsFinal,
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
                RuntimeClock.trace("cue: 历史行 #\(row) final=\(newIsFinal ? 1 : 0) draft=\(isDraftTargetCommit ? 1 : 0) mark=\((mark?.id).map(String.init) ?? "-")")
            }
        }
        if shouldRecordHistory { stage.currentHistoryMark = committedHistoryMark }
        // 根因修复：草稿历史行不计入“最近已提交终稿”，否则真正终稿会被同实例去重跳过。
        if shouldRegisterHistoryMark { queue.noteCommitted(src, utteranceKey: currentKey) }
        if recorder.cues.count > CueRecorder.maxCuesInMemory {
            recorder.cues.removeFirst(recorder.cues.count - CueRecorder.maxCuesInMemory)
        }
        if shouldAnnounce, !dst.isEmpty {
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

    /// 阶段1根因修复：屏上存在「已定稿但译文未终态」的字幕，或队首仍在等译文时，
    /// 屏显必须保持完整，不得让新话语抢占当前行（快照语义：上屏即完整，上移即冻结）。
    private func shouldHoldDisplayForUnsettledFinal() -> Bool {
        if !stage.currentSource.isEmpty, stage.currentSourceFinal {
            let targetReady = stage.currentCommitted
                && !stage.targetIsProvisional
                && stage.currentTargetState.isDisplayable
                && !stage.currentTarget.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if !targetReady { return true }
        }
        if let head = queue.pending.first, head.target == nil { return true }
        return false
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
            // HV-34：终态/声学证据先于识别准入；provisional 只做较低声学门槛，stable_final 需稳定解码证据。
            let meta = t.utterance
            let metaState = meta?.sentenceState
            let isFinalEvent = metaState == .stableFinal || (metaState == nil && t.isSettled)
            let isProvisionalEvent = metaState == .provisional
            let voicedMs = meta?.voicedMs ?? -1
            let speechProb = meta?.speechProbability ?? -1.0
            let stableEvidence: Bool? = isFinalEvent
                ? (metaState == .stableFinal ? true : nil) : nil
            guard let verifiedRecognition = gate.applyProcessRecognition(
                rawText,
                voicedMs: voicedMs >= 0 ? voicedMs : nil,
                stableDecodeEvidence: stableEvidence,
                speechProbability: speechProb >= 0 ? speechProb : nil,
                allowProvisional: isProvisionalEvent) else { return }
            gate.processVerification.recordKeptASR()
            if isProvisionalEvent {
                gate.processVerification.recordProvisional()
            } else if isFinalEvent {
                gate.processVerification.recordStableFinal()
            }
            if voicedMs >= 0 {
                gate.processVerification.recordVoiceEvidence(voicedMs: voicedMs,
                                                             speechProbability: speechProb)
            }

            let bridgeContractEvent = metaState != nil
            if !bridgeContractEvent, stage.reader?.active == true { stage.reader?.reset() }
            var text = verifiedRecognition
            // HV-33：句子状态由桥端句子槽状态机给出；App 不按文本相似度/译文标点/墙钟猜边界。
            let utteranceKey = makeUtteranceKey(origin: nil, meta: meta,
                                                rangeStart: t.rangeStart, rangeEnd: t.rangeEnd,
                                                isSettled: isFinalEvent, currentKey: stage.currentUtteranceKey)
            let replayCandidate = meta?.isReplayCandidate ?? false
            if let meta, isProvisionalEvent {
                lastPartialAudioEnd = t.rangeEnd
                stage.reader?.receive(text, key: utteranceKey, meta: meta)
                return
            }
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
            // 0.2.14：音频中断重复 final 护栏。新 epoch/新 seq/不重叠区间绕得过实例判重，
            // 但连续同文且没有独立新增有效语音证据时一律拦截，避免字幕反复刷同一句。
            if isFinalEvent, !replayCandidate,
               admission.utterance(for: utteranceKey) == nil,
               repeatedFinalGuard.shouldDrop(text: text,
                                             epoch: utteranceKey.streamEpoch,
                                             startMs: utteranceKey.audioStartMs,
                                             endMs: utteranceKey.audioEndMs,
                                             voicedMs: voicedMs) {
                RuntimeClock.trace("admission: 音频中断重复 final 拦截 epoch\(utteranceKey.streamEpoch)#seq\(utteranceKey.seq) [\(String(text.prefix(24)))] (无新增有效语音)")
                return
            }

            // 异常超长多句 final（旧后端兼容）：按句拆分并给每句派生独立 sentenceKey/真实音频区间，不截尾丢句。
            // 阶段2：桥端声学端点定稿的 stable_final 是唯一权威，App 不再按标点二次拆条。
            if isFinalEvent, ProcessGateAdapter.shouldSplitOversizedFinal(
                text, sentenceState: metaState, boundaryReason: meta?.boundaryReason) {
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
                    queue.enqueueSettled(piece, historyFiltered: false, utteranceKey: pieceKey,
                                         voicedMs: voicedMs >= 0 ? voicedMs : nil,
                                         stableDecodeEvidence: stableEvidence,
                                         speechProbability: speechProb >= 0 ? speechProb : nil,
                                         sentenceState: .stableFinal)
                }
                repeatedFinalGuard.noteAccepted(text: text, epoch: utteranceKey.streamEpoch,
                                                startMs: utteranceKey.audioStartMs,
                                                endMs: utteranceKey.audioEndMs,
                                                voicedMs: voicedMs)
                RuntimeClock.trace("seg: 超长 final（\(count) 句 / \(text.count) 字）→ 逐句保留，不截尾丢句")
                return
            }

            // HV-33：同一 sentenceKey 的 revision 更新已在首次准入时通过，不再把同 key 新 revision 当重复拒绝；
            // 但回放候选仍必须走准入拒绝。不同 sentenceKey（新句）照常过统一准入层（同文放行/旧标拒绝）。
            // 质量优先模式桥端 provisional 不写 stage，因此等待译文/待上屏的同一句 key 必须从队列里识别，
            // 否则定稿修订（同 key 新 revision）会被准入层误当成未见过的新 final 或重复 final。
            let pendingSameKey = queue.pending.contains { $0.utteranceKey == utteranceKey }
            let sameKeyRevisionUpdate = (stage.currentUtteranceKey == utteranceKey
                && !stage.currentSource.isEmpty) || pendingSameKey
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

            // 结束当前阅读片段。完整声学段仍单独入队，按序完成历史、复核和朗读。
            if bridgeContractEvent, isFinalEvent, let meta {
                stage.reader?.receive(text, key: utteranceKey, meta: meta)
                repeatedFinalGuard.noteAccepted(text: text, epoch: utteranceKey.streamEpoch,
                                                startMs: utteranceKey.audioStartMs,
                                                endMs: utteranceKey.audioEndMs,
                                                voicedMs: voicedMs)
                stage.lastFinalAsrMs = LatencyClock.asrLatencyMs(now: RuntimeClock.now(),
                                                                 audioOffset: session.audioOffset,
                                                                 rangeEnd: t.rangeEnd)
                // 同 key 新 revision 的 final：在译文就绪前不再先写 stage，改由这里显式推进 revision，
                // 与旧路径「text != stage.currentSource → currentSourceRevision += 1」的编号契约保持一致。
                let activeSameKeySource: String? = pendingSameKey
                    ? queue.pending.first(where: { $0.utteranceKey == utteranceKey })?.source
                    : (stage.currentUtteranceKey == utteranceKey && !stage.currentSource.isEmpty
                        ? stage.currentSource : nil)
                if let activeSameKeySource, activeSameKeySource != text {
                    queue.currentSourceRevision += 1
                }
                queue.lastSettledText = text
                queue.lastSettledRangeEnd = t.rangeEnd
                queue.lastSettledUtteranceKey = utteranceKey
                queue.enqueueSettled(text, utteranceKey: utteranceKey,
                                     voicedMs: voicedMs >= 0 ? voicedMs : nil,
                                     stableDecodeEvidence: stableEvidence,
                                     speechProbability: speechProb >= 0 ? speechProb : nil,
                                     sentenceState: metaState)
                return
            }

            // 阶段1根因修复（字幕条目原子化）：屏上定稿句/队首句的译文尚未进入终态时，
            // 新话语不得抢占当前行（避免空译文上屏、未翻译句被顶成草稿、上一句被迟到译文改写）。
            // final 只入队，等队列在译文齐备后以「原文+译文」整条原子上屏；provisional 暂不显示。
            let incomingIsNewUtterance = !stage.currentSource.isEmpty
                && stage.currentUtteranceKey != utteranceKey
            // 新话语的定稿字幕一律不直接写屏：由队列在「译文就绪」后整条原子上屏，
            // 杜绝短句（Yes./Rich, wait.）来不及预览就直接以空译文占据当前行。
            if incomingIsNewUtterance, isFinalEvent || shouldHoldDisplayForUnsettledFinal() {
                if isFinalEvent {
                    RuntimeClock.trace("cue: 原子化暂存新句（屏上定稿译文未就绪）[\(String(text.prefix(18)))]")
                    repeatedFinalGuard.noteAccepted(text: text, epoch: utteranceKey.streamEpoch,
                                                    startMs: utteranceKey.audioStartMs,
                                                    endMs: utteranceKey.audioEndMs,
                                                    voicedMs: voicedMs)
                    queue.lastSettledText = text
                    queue.lastSettledRangeEnd = t.rangeEnd
                    queue.lastSettledUtteranceKey = utteranceKey
                    queue.enqueueSettled(text, utteranceKey: utteranceKey,
                                         voicedMs: voicedMs >= 0 ? voicedMs : nil,
                                         stableDecodeEvidence: stableEvidence,
                                         speechProbability: speechProb >= 0 ? speechProb : nil,
                                         sentenceState: metaState)
                }
                return
            }

            stage.beginDisplayUpdate()
            defer { stage.endDisplayUpdate() }
            // 已丢弃的开放预览有时会以新序号重发。让这个显示位置沿用原有预览，
            // 定稿和历史仍归属新 key。已提交的重复发言不走这条路径。
            if stage.continueOpenPreview(source: text, key: utteranceKey) {
                stage.currentUtteranceKey = utteranceKey
                queue.currentUtteranceKey = utteranceKey
            }
            let sameUtterance = stage.currentUtteranceKey == utteranceKey
            if !stage.currentSource.isEmpty, !sameUtterance {
                pushCurrentUp()
            }

            if stage.currentSource.isEmpty {
                stage.currentHistoryMark = nil
                stage.currentUtteranceKey = utteranceKey
                stage.currentSentenceState = metaState
                stage.currentSourceFinal = isFinalEvent
                stage.currentVoicedMs = voicedMs
                stage.currentSpeechProbability = speechProb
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
                let oldSource = stage.currentSource
                queue.currentSourceRevision += 1
                if sameUtterance, stage.currentCommitted {
                    // 同句 revision 改写：上一版已定稿过，但新 revision 尚未定稿 → 允许再次入队原位更新同一行。
                    stage.cancelHold()
                    stage.currentCommitted = false
                }
                // 原文与译文分开发布：阶段2声学整句契约下，Qwen3 会在发声过程中把逗号猜成句号/反向改写；
                // 这类非续写 revision 不得撤下当前句已有译文（否则屏上闪空成「只有英文」）。
                // 保留旧译文直到新 revision 的预览/终稿译文返回后原子替换；无可用译文时才进入待翻译态。
                if sameUtterance, !oldSource.isEmpty, !CueText.canExtendPreview(from: oldSource, to: text) {
                    let hasDisplayablePreview = stage.currentTargetState.isDisplayable
                        && !stage.currentTarget.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    if hasDisplayablePreview {
                        if isFinalEvent {
                            RuntimeClock.trace("渐进: 定稿保留已有预览译文")
                        } else {
                            RuntimeClock.trace("渐进: 预览修订保留已有译文，等待新译文原子替换")
                        }
                        stage.targetIsProvisional = true
                    } else {
                        stage.clearTargetPending()
                        stage.targetIsProvisional = true
                        queue.currentTargetRevision = 0
                        queue.currentTranslationState = .pending
                    }
                }
                stage.currentSource = text
                if sameUtterance, !stage.currentTarget.isEmpty {
                    RuntimeClock.trace("渐进: 同句 revision 更新,保留已有译文")
                } else if let cached = dispatcher.cachedTranslation(for: text, exactOnly: isFinalEvent) {
                    dispatcher.noteProgressiveUpdate(sentenceID: queue.currentSentenceID,
                                                        from: stage.currentTarget, to: cached)
                    stage.targetIsProvisional = true
                    stage.currentTarget = cached
                    if isFinalEvent { queue.currentTargetRevision = queue.currentSourceRevision }
                    if !stage.progressiveRecorded {
                        stage.progressiveRecorded = true
                        stage.progressiveLatencyMs = max(0, RuntimeClock.now() - stage.cueStartedAt) * 1000
                    }
                    if let sid = queue.currentSentenceID, recorder.hasHistoryCue(sentenceID: sid) {
                        recorder.backfillHistory(text: text, target: cached, sentenceID: sid,
                                                 revision: queue.currentSourceRevision)
                    }
                } else {
                    // R2-2/R2-3：没有可用译文时保持待翻译态，绝不把原文写进译文位。
                    stage.clearTargetPending()
                    stage.targetIsProvisional = true
                }
            }
            stage.currentUtteranceKey = utteranceKey
            stage.currentSentenceState = metaState
            stage.currentSourceFinal = isFinalEvent
            stage.currentVoicedMs = voicedMs
            stage.currentSpeechProbability = speechProb
            let asrLatencyMs = LatencyClock.asrLatencyMs(now: RuntimeClock.now(),
                                                         audioOffset: session.audioOffset,
                                                         rangeEnd: t.rangeEnd)
            stage.currentAsrMs = asrLatencyMs
            if !isFinalEvent { lastPartialAudioEnd = t.rangeEnd }
            if LatencyClock.isAnomalous(asrLatencyMs) {
                // P1-5：补 lastPartialAt（最近 partial 的音频结束点）与 audioNow（当前采集音频时刻），
                // 两者差值 = 桥端分块/解码滞后；decodeMs 来自桥端事件，用于区分 ASR 慢还是 App 时基错。
                let audioNow = RuntimeClock.now() - session.audioOffset
                RuntimeClock.trace(String(format: "latency-anomaly: asr=%.0fms epoch=%d seq=%d rangeEnd=%.2f lastPartialAt=%.2f audioNow=%.2f decodeMs=%.0f",
                                          asrLatencyMs, t.utterance?.streamEpoch ?? 0,
                                          t.utterance?.seq ?? 0, t.rangeEnd,
                                          lastPartialAudioEnd, audioNow, t.utterance?.decodeMs ?? 0))
            }

            if isFinalEvent {
                repeatedFinalGuard.noteAccepted(text: text, epoch: utteranceKey.streamEpoch,
                                                startMs: utteranceKey.audioStartMs,
                                                endMs: utteranceKey.audioEndMs,
                                                voicedMs: voicedMs)
                stage.lastFinalAsrMs = asrLatencyMs
                queue.lastSettledText = text
                queue.lastSettledRangeEnd = t.rangeEnd
                queue.lastSettledUtteranceKey = utteranceKey
                queue.enqueueSettled(text, utteranceKey: utteranceKey,
                                     voicedMs: voicedMs >= 0 ? voicedMs : nil,
                                     stableDecodeEvidence: stableEvidence,
                                     speechProbability: speechProb >= 0 ? speechProb : nil,
                                     sentenceState: metaState)
            } else {
                let arrival = RuntimeClock.now()
                let sid = queue.currentSentenceID
                let waited = arrival - dispatcher.lastFire
                let isFirst = !dispatcher.hasRequestedPreview(sentenceID: sid)
                if Self.shouldRequestPartialPreview(
                    text: text, lastTranslated: dispatcher.lastTranslated,
                    waited: waited, isFirstPreview: isFirst) {
                    requestTranslation(text, arrival: arrival, audioEnd: t.rangeEnd,
                                       final: false, sentenceID: sid,
                                       revision: queue.currentSourceRevision)
                }
                // 根因修复（RC-1）：provisional 阶段绝不触发定稿补翻；只有源句 final 入队后
                // 才能请求 final（由 SentenceQueue.enqueueSettled / advanceQueue 负责）。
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
