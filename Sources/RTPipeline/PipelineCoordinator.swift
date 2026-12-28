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

    public let splitter: EndpointSplitter
    public let recorder: CueRecorder
    public let stage: SubtitleStage
    public let speech: SpeechController
    public let dispatcher: TranslationDispatcher
    public let queue: SentenceQueue
    public let gate: ProcessGateAdapter
    public let modelAsset: ModelAssetService
    public let session: SessionController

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
        session = SessionController(settings: settings, engine: engine, modelAsset: modelAsset)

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

        speech.stage = stage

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
        recorder.checkRecent = { [weak q] s in q?.isRecentCommitted(s) ?? false }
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
        engine.targetLocale = settings.targetLocale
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

    public func tickEndpoint() {
        session.tickRouting()   // 自动兜底巡检：识别侧到点试切 / 试切超时回兜底
        guard session.isRunning, !dispatcher.busy,
              !stage.currentSource.isEmpty, !stage.currentTarget.isEmpty else { return }
        // 已经定稿、正在等「字幕停留」到期清屏:同一句不要再每 0.25s 断一次。
        // 若定稿后识别器又把这一句改长了(内容与上次提交不同),仍允许再提交一次(走下面的正常路径)。
        if stage.currentCommitted,
           CueText.normalizedForCompare(stage.currentSource) == CueText.normalizedForCompare(queue.lastCommittedSource) {
            return
        }
        let quiet = RuntimeClock.now() - splitter.lastResultAt
        // 译文已经落在句末标点上,说明这句在语义上就结束了,
        // 不必再等满一个普通停顿 —— 这是「朗读别等太久」的主要一环。
        let ended = EndpointSplitter.endsSentence(stage.currentTarget)
        let threshold = ended ? EndpointSplitter.sentenceSilence(for: session.asrActivePlan) : EndpointSplitter.endpointSilence
        let silent = quiet > threshold
        // 一整段没有停顿的独白(旁白、长对白)不会触发静音断句,
        // 再等下去字幕会一直停在同一句,所以给一个最大句长上限。
        let tooLong = RuntimeClock.now() - stage.cueStartedAt > EndpointSplitter.maxCueAge
        // 过程验证（端点）：没标点刚过静音阈值 → 多等一小段再判停（只拦一次/句）；超长强切 → 照旧只标记
        if gate.processVerification.isActive {
            let elapsed = RuntimeClock.now() - stage.cueStartedAt
            let epv = ProcessVerifier.verifyEndpoint(tailSilence: quiet, hasTerminalPunct: ended, duration: elapsed)
            switch epv.action {
            case .deferUntilNextBlock(let why):
                if !stage.endpointWaitLogged {
                    stage.endpointWaitLogged = true
                    let extra = String(format: "%.1f", ProcessVerifier.endpointWaitExtra)
                    RuntimeClock.trace("procverify: 端点 · \(why) → 已多等 \(extra)s 再判停")
                    gate.processVerification.record(stage: "端点", text: "\(why) → 已多等 \(extra)s 再判停")
                }
                return
            case .fixed(let why):
                if tooLong, !stage.endpointLongLogged {
                    stage.endpointLongLogged = true
                    RuntimeClock.trace("procverify: 端点 · \(why) → 强切照旧，已标记")
                    gate.processVerification.record(stage: "端点", text: "\(why)（已标记）", fixed: false)
                }
            default:
                break
            }
        }
        guard silent || tooLong else { return }
        RuntimeClock.trace(String(format: "endpoint: %@ %.2fs 断句%@",
                     silent ? "静音" : "超时",
                     silent ? quiet : RuntimeClock.now() - stage.cueStartedAt,
                     ended ? "(句末标点)" : ""))
        let finished = stage.currentSource.trimmingCharacters(in: .whitespacesAndNewlines)
        let finishedID = queue.currentSentenceID
        let finishedRevision = queue.currentSourceRevision
        commitCurrent(final: true, leaveOnScreen: true)
        // 静音断句是真实场景的主路径,以前它**不做补翻** —— 渐进只翻了片段,
        // 这句就带着英文原文进了历史。补翻回来由 backfillHistory 换成完整中文。
        if !finished.isEmpty {
            dispatcher.finishTranslate(finished, sentenceID: finishedID, revision: finishedRevision)
        }
    }

    // MARK: 清历史

    public func clearHistory() {
        recorder.cues.removeAll()
        stage.clearOnScreen()
        queue.recentCommits.removeAll()
        queue.lastCommittedSource = ""
        queue.lastCommittedAt = 0
        speech.spokenText = ""
        dispatcher.lastTranslated = ""
    }

    /// 预热翻译通道。
    public func warmUpEngine() {
        Task { @MainActor in
            // 按运行模式预热：fallback_only 只热兜底机翻；transformer 只热 Transformer；
            // auto_fallback 热兜底机翻（「engine: 预热完成 …ms」沿用旧口径）并在后台热 Transformer
            if let (out, elapsed) = await engine.warmUp() {
                RuntimeClock.trace(String(format: "engine: 预热完成 %.0fms(out=%@)", elapsed * 1000, out))
            } else {
                RuntimeClock.trace("engine: 预热失败")
            }
        }
    }

    // MARK: 上移与提交

    /// 把正在显示的这句推到上一行。
    ///
    /// 这是「还没看清就被下一句替换」的直接对策:新句不抹掉旧句,而是把它顶上去。
    /// 关掉「保留上一句」时退化成老行为(直接清屏)。
    public func pushCurrentUp() {
        // 老句上移：告诉浮层「屏上这一块要被新句替换了」——浮层冻结当前块为老块快照，
        // 等新句出现时：新块在主位置 0→1 淡入，老块一帧上移到新句正上方，
        // 按「读完所需时间 − 已完整显示多久」保持清晰后再用 oldFadeDuration 淡出。
        let shownFor = stage.fullShownAt > 0 ? max(0, RuntimeClock.now() - stage.fullShownAt) : 0
        overlay.beginReplaceBlock(shownFor: shownFor)
        // 上一句要离开屏幕了:先把它记进历史。
        let finished = stage.currentSource.trimmingCharacters(in: .whitespacesAndNewlines)
        let finishedID = queue.currentSentenceID
        let finishedSourceRevision = queue.currentSourceRevision
        let finishedTargetRevision = queue.currentTargetRevision
        let finishedWasProvisional = stage.targetIsProvisional
        if !finished.isEmpty {
            // 屏幕行为不变(计时/朗读),但**历史不走这里** —— 历史统一由落库队列写,
            // 队列会保证"拿到完整译文之后才落库",从根上消除"译文晚到 → 永远英文"。
            commitCurrent(final: false, performScreenTransition: false)
            dispatcher.finishTranslate(finished, sentenceID: finishedID, revision: finishedSourceRevision)
        }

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
        queue.currentSentenceID = nil
        queue.shownSentenceID = nil
        queue.currentSourceRevision = 0
        queue.currentTargetRevision = 0

        guard !t.isEmpty || !s.isEmpty else { return }
        guard styleStore.style.hold.keepPrevious else {
            stage.previousSource = ""
            stage.previousTarget = ""
            stage.previousTargetIsProvisional = false
            queue.previousSentenceID = nil
            queue.previousSourceRevision = 0
            queue.previousTargetRevision = 0
            return
        }
        stage.previousSource = s
        stage.previousTarget = t
        stage.previousTargetIsProvisional = finishedWasProvisional
        queue.previousSentenceID = finishedID
        queue.previousSourceRevision = finishedSourceRevision
        queue.previousTargetRevision = finishedTargetRevision
        RuntimeClock.trace("hold: 顶上去 prev=\(t.prefix(20))")
        // 上一句在浮层里的可见时长由「老句上移」状态机决定（保持到读完所需时间 → oldFadeDuration 淡出），
        // 不再用 previousHoldSeconds 叠放停留；previous* 字段继续作为老块补翻回填的来源。
    }

    public func commitCurrent(final: Bool, announce: Bool = true, leaveOnScreen: Bool = false,
                       recordHistory: Bool = true,
                       performScreenTransition: Bool = true) {
        let showIDSnapshot = queue.currentSentenceID ?? queue.shownSentenceID
        let targetWasProvisional = stage.targetIsProvisional
        let src = stage.currentSource.trimmingCharacters(in: .whitespacesAndNewlines)
        var raw = stage.currentTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        // 投机译文只覆盖句子的前半段("Makes me want to pee." → "让我")。
        // 它留在屏幕上是"渐进",写进历史就是"截断"。历史只收完整句译文:
        // 交给句子结束时的补翻,回来再回填(backfillHistory 会把空 target 补上)。
        var translatedSuppressed = false
        // 只有"明显截断"才丢:中文通常是原文的 1/2~1/3,低于 1/4 才可能是半句。
        // 之前按"是不是投机译文"一刀切,补翻没回来时历史会一片空白 —— 那比截断更糟。
        let looksTruncated = !raw.isEmpty && src.count >= 12
            && Double(raw.count) < Double(src.count) * 0.25
        var keptScreenTranslation = false
        if looksTruncated {
            raw = ""
            translatedSuppressed = true
            // 2026-12-27（占位回退修复，E2E 实测抓到）：屏上已经是完整白字译文时（targetIsProvisional=false），
            // 不能因为「历史只收完整句译文」就把屏幕退回原文占位 —— 那就是「tgt=源文字数 且 src=0」
            // 的一行英文闪回帧（实测 9 字中文译文 → 47 字英文占位 1 帧，再跳下一句）。
            // 历史照旧不收截断译文（dst 为空 → 等补翻回填），只是屏幕保留原来那句译文。
            if targetWasProvisional || stage.currentTarget.isEmpty {
                stage.currentTarget = src
            } else {
                keptScreenTranslation = true
            }
            RuntimeClock.trace("cue: 译文疑似截断(\(raw.count)/\(stage.currentTarget.count)),等补翻")
        }
        // 端侧翻译对「Cool.」「Hey, pal.」这种碎片会给出空串或纯标点。
        // 一条只有「。」的字幕比显示原文还糟 —— 空译文一律退回原文,
        // 同时也不送去朗读(念一个句号没有任何信息)。
        var dst = raw.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) ? raw : ""
        // 译文与原文一模一样 = 这次翻译没生效(本地模型偶发直接回原文)。
        // 此时不要把英文原文当译文画第二行 —— 双语下会变成两行相同的英文,
        // 看起来像"翻译坏了",实际是"没翻译"。留空,只显示原文那一行。
        if !dst.isEmpty,
           CueText.normalizedForCompare(dst) == CueText.normalizedForCompare(src) {
            dst = ""
        }
        guard !src.isEmpty else { return }
        // 同一句在时间窗内重复定稿（最近 3 条里任意一条都算，2026-12-27 P0）:直接丢弃。
        if queue.isRecentCommitted(src) {
            // 同一句又提交一次。别急着丢:partial 阶段的译文往往被截断
            // ("You used my toothbrush." → "你用了我的"),定稿时才是完整译文。
            // 译文更完整就更新那条,否则丢弃。
            if let idx = recorder.cues.lastIndex(where: { $0.source == src }), !dst.isEmpty,
               recorder.cues[idx].target == recorder.cues[idx].source || dst.count > recorder.cues[idx].target.count {
                // 上一条若退回成了原文(target == source),任何译文都比它好 ——
                // 不能用"更长"判断:中文通常比英文短,永远换不上去。
                recorder.updateCueTarget(idx, dst)   // 内存 + 磁盘同步改，磁盘不留原文占位
                if stage.currentSource == src { stage.currentTarget = dst }
                RuntimeClock.trace("cue: 重复定稿但有了译文(\(dst.count) 字),更新上一条")
            } else {
                RuntimeClock.trace("cue: 跳过重复定稿(\(src.count) 字,距上次 \(Int((RuntimeClock.now() - queue.lastCommittedAt) * 1000))ms)")
            }
            return
        }
        stage.targetIsProvisional = dst.isEmpty || targetWasProvisional || !final
        // 屏上保留了完整白字译文（截断分支没把屏幕打回原文占位）→ 保持白字，不闪回灰/原文
        if keptScreenTranslation && final { stage.targetIsProvisional = false }
        if !stage.targetIsProvisional { stage.fullShownAt = RuntimeClock.now() }
        RuntimeClock.trace("cue: 提交 src=[\(String(src.prefix(8)))] raw=[\(String(raw.prefix(8)))] dst=[\(String(dst.prefix(8)))] suppressed=\(translatedSuppressed) prov=\(stage.targetIsProvisional)")
        // 投机被压制的条目不要退回原文:那会把英文当译文写进历史。
        // 截断被压制时退回原文(完整),不要留空 —— 空白条目比英文更难看。
        // 补翻回来后 backfillHistory 会把这条换成中文。
        let shown = dst.isEmpty ? src : dst
        if dst.isEmpty && !raw.isEmpty { RuntimeClock.trace("cue: 译文无内容(\(raw)),退回原文") }
        RuntimeClock.trace("cue: \(src.prefix(28)) => \(shown.prefix(28)) | asr=\(Int(stage.currentAsrMs))ms mt=\(Int(stage.currentMtMs))ms")
        // P2 #6（2026-12-27）：0.5s 块会把一句话切成「短句 + 它的续写」两条
        // （Hello everyone. → Welcome. → Welcome to today's technology news.）。
        // 上一条是同一句的短片段（同一句号，或上一条是这句的前缀/续写，且都在判重时间窗内）→
        // 用这句把上一条整行替换掉，不新开一条。
        var mergedIntoPrevious = false
        if recordHistory, let lastIdx = recorder.cues.indices.last,
           let lastRec = queue.recentCommits.last,
           RuntimeClock.now() - lastRec.at < Self.duplicateWindow {
            let sameSentenceID = showIDSnapshot != nil && recorder.cues[lastIdx].sentenceID == showIDSnapshot
            if sameSentenceID || queue.isShortPrefixRewrite(previous: lastRec.source, incoming: src) {
                let old = recorder.cues[lastIdx]
                recorder.cues[lastIdx].source = src
                recorder.cues[lastIdx].target = shown
                recorder.cues[lastIdx].isFinal = final
                recorder.cues[lastIdx].asrMs = stage.currentAsrMs
                recorder.cues[lastIdx].mtMs = stage.currentMtMs
                recorder.cues[lastIdx].sentenceID = showIDSnapshot ?? old.sentenceID
                recorder.cues[lastIdx].revision = queue.currentSourceRevision
                if let row = old.logRow {
                    SubtitleLog.shared.replaceRow(row: row, source: src, target: shown)
                }
                mergedIntoPrevious = true
                RuntimeClock.trace("cue: 短句改写合并,替换上一条 [\(String(old.source.prefix(12)))] → [\(String(src.prefix(16)))]")
            }
        }
        if recordHistory && !mergedIntoPrevious {
            // 历史只由"定稿"写入。partial 只是预览,写进去会有两个后果:
            // ① 那时译文往往还没回,提交的是退回的英文原文;
            // ② 它带着上一句的 id,定稿译文回来时按 id 找不到它,只能丢弃。
            // 全量流水实时落盘（append 返回行号，Cue 记住它，P0）；内存只留最近 maxCuesInMemory 条。
            let row = SubtitleLog.shared.append(source: src, target: shown)
            recorder.cues.append(Cue(
                source: src,
                target: shown,
                isFinal: final,
                asrMs: stage.currentAsrMs,
                mtMs: stage.currentMtMs,
                sentenceID: showIDSnapshot,
                revision: queue.currentSourceRevision,
                logRow: row))
        }
        // 只有真正写历史时才更新判重基准（noteCommitted 同时写 lastCommittedSource / lastCommittedAt 与最近 3 条）。
        queue.noteCommitted(src)
        if recorder.cues.count > CueRecorder.maxCuesInMemory {
            recorder.cues.removeFirst(recorder.cues.count - CueRecorder.maxCuesInMemory)
        }
        // 定稿时只补念「还没念过的尾巴」。
        // 这一句的大半在 partial 阶段已经跟着字幕念出去了,
        // 再从头念一遍会让观众听两遍同一句话。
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
        // 计时起点必须跟着换句一起重置。「文本变短 = 换到下一句」那条路径
        // 会在同一个函数里紧接着填入新句,不会走 currentSource.isEmpty 分支,
        // 于是新句继承了旧句的计时 —— 刚开口就被判「超时」切断。
        stage.cueStartedAt = RuntimeClock.now()

        if leaveOnScreen {
            // 定稿了,但先别撤:用户还没看完这一句。
            // 撤的时机交给「字幕停留」—— 固定秒数或按句长自动算。
            stage.currentCommitted = true
            stage.scheduleHold()
        } else if performScreenTransition {
            // 换句或停止:这句已经结束。只有「保留上一句」开着才让它留在上面一行,
            // 关掉时 pushCurrentUp 会直接清屏(老行为)。
            pushCurrentUp()
        }
    }

    public static let duplicateWindow: Double = SentenceQueue.duplicateWindow

    // MARK: 事件处理

    public func handle(_ event: ASREvent) {
        switch event {
        case .log(let msg):
            session.modelNote = msg
            RuntimeClock.trace("asr: \(msg)")
            if msg.contains("下载") { session.status = "正在下载语音模型…" }

        case .failure(let msg):
            // 以前只写界面不写日志,采集起不来时日志里完全看不到原因
            RuntimeClock.trace("asr: 失败 \(msg)")
            session.errorText = msg

        case .result(let t):
            let rawText = t.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawText.isEmpty else { return }
            splitter.lastResultAt = RuntimeClock.now()
            // 过程验证（识别）：去重复尾段 / 丢弃空乱码与语言不符的段（关掉开关直接原样放行）
            guard let verifiedRecognition = gate.applyProcessRecognition(rawText) else { return }
            var text = verifiedRecognition

            // 定稿后这一句还留在屏幕上;此时再来结果,说明是下一句 —— 先把它顶上去。
            // 用前缀判断排除「同一句继续增长」:定稿后偶尔还会补一小段尾音。
            // 2026-12-27：0.5s 小块下识别器会改写当前句（不只是前缀延续）→ 用独立模块的融合判据
            let sameSentence = stage.currentSource.count > 6
                && ASRSentenceFusion.continues(current: stage.currentSource, incoming: text)
            // 换行就顶上去 —— 判据不能挂 `currentCommitted`:真实音频几乎不给 isSettled,
            // 那个标志长期是 false,于是"上一句"永远不出现(用户看到的"不排行")。
            // 现在的判据是"上一行有内容、且新行不是它的延长、也不是近似重复"。
            let startsNewLine = !stage.currentSource.isEmpty && !sameSentence
                && !CueText.isNearDuplicate(text, stage.currentSource)
            if startsNewLine, stage.currentCommitted || stage.currentSource.count > 6 {
                pushCurrentUp()
            } else if !stage.currentCommitted && stage.currentSource.count > 6
                        && text.count < stage.currentSource.count - 2 {
                // 文本明显变短 = 识别器换到了下一句。
                // 若是同一句的另一次识别,不入队;否则把上一句交给队列(定稿 + 完整译文)。
                if CueText.isNearDuplicate(text, stage.currentSource)
                    || ASRSentenceFusion.continues(current: stage.currentSource, incoming: text) {
                    RuntimeClock.trace("asr: 变短但仍是同一句,不提交")
                } else {
                    // 换句路径同样要补翻:真实美剧里绝大多数句子是"文本变短"结束的,
                    // 不走静音断句。之前这条路径没有补翻 → 历史里全是英文原文
                    // (实测 4 分钟 41 条,34 条英文)。
                    let finished = stage.currentSource.trimmingCharacters(in: .whitespacesAndNewlines)
                    let finishedID = queue.currentSentenceID
                    let finishedRevision = queue.currentSourceRevision
                    commitCurrent(final: false)
                    if !finished.isEmpty {
                        dispatcher.finishTranslate(finished, sentenceID: finishedID,
                                                   revision: finishedRevision)
                    }
                }
            }

            if stage.currentSource.isEmpty {
                stage.cueStartedAt = RuntimeClock.now()
                stage.fullShownAt = 0   // 新句开始：还没有「完整文字上屏」
                stage.progressiveRecorded = false
                stage.endpointWaitLogged = false
                stage.endpointLongLogged = false
            }
            if queue.currentSentenceID == nil {
                queue.currentSentenceID = queue.nextSentenceID
                queue.nextSentenceID += 1
                queue.currentSourceRevision = 0
                queue.currentTargetRevision = 0
                dispatcher.completionTries = 0   // 每句最多补翻 1 次（2026-12-27 P1）
            }
            if text != stage.currentSource {
                queue.currentSourceRevision += 1
                // 2026-12-27：不再用「文本不是前缀延续」当换句信号来重置 completionTries ——
                // 0.5s 块会把同一句改写（Welcome. → Welcome to today's…）成非前缀延续，一重置就会对同一句再补翻一次。
                // 现在「每句最多补翻 1 次」只在换句点重置：新句号分配（上面 currentSentenceID == nil 分支）与 clearOnScreen。
                // 同一句在变长(ASR 逐步吐字):**不要清空译文**。
                // 2026-12-27（字更新闪烁修复）：0.5s 流式块会把同一句改写（Today is December 2. → twenty-seventh.），
                // 不是前缀延续但仍是同一句 —— 用与开头 sameSentence 同一个融合判据，避免误走「新句占位」分支
                // 把已有译文退回成原文灰字（闪一下）。
                let sameLine = text.hasPrefix(stage.currentSource) || stage.currentSource.hasPrefix(text)
                    || ASRSentenceFusion.continues(current: stage.currentSource, incoming: text)
                if sameLine, !stage.currentTarget.isEmpty {
                    if stage.targetIsProvisional,
                       CueText.normalizedForCompare(stage.currentTarget)
                            == CueText.normalizedForCompare(stage.currentSource) {
                        stage.currentTarget = text
                        RuntimeClock.trace("渐进: 更新翻译等待占位原文")
                    } else {
                        RuntimeClock.trace("渐进: 同句增长,保留已有译文(不清空)")
                    }
                } else if let cached = dispatcher.cachedTranslation(for: text) {
                    stage.currentTarget = cached
                    stage.targetIsProvisional = true
                    if !stage.progressiveRecorded {
                        stage.progressiveRecorded = true
                        stage.progressiveLatencyMs = max(0, RuntimeClock.now() - stage.cueStartedAt) * 1000
                    }
                    // 这句可能已经因为上移进了历史(记的是英文原文),顺手补上译文。
                    recorder.backfillHistory(text: text, target: cached, sentenceID: queue.currentSentenceID,
                                             revision: queue.currentSourceRevision)
                } else {
                    // 目标语单行模式也不能在翻译等待期间空白。
                    // 用淡化原文占位;双语模式会归一化去重,避免重复显示两行原文。
                    stage.currentTarget = text
                    stage.targetIsProvisional = true
                }
            }
            stage.currentSource = text
            stage.currentAsrMs = max(0, RuntimeClock.now() - session.audioOffset - t.rangeEnd) * 1000

            if t.isSettled {
                if queue.isRepeatedSettled(text, rangeEnd: t.rangeEnd) {
                    RuntimeClock.trace("asr: 同一段音频重复定稿,忽略(rangeEnd=\(String(format: "%.2f", t.rangeEnd)))")
                    return
                }
                // 同一段音频的两种识别(差一两个字):也在这里挡。
                // 关键是"音频没前进"这个前提 —— 相邻两句即使很像,rangeEnd 一定不同,
                // 不会被误并。之前按 8 秒墙钟合并,把真句子也并掉了(记录变少)。
                if abs(t.rangeEnd - queue.lastSettledRangeEnd) < 0.05,
                   CueText.isNearDuplicate(text, queue.lastSettledText) {
                    RuntimeClock.trace("asr: 同段音频近似重复,忽略")
                    return
                }
                queue.lastSettledText = text
                queue.lastSettledRangeEnd = t.rangeEnd
                // 定稿不再直接发翻译:先入队,由队列决定何时上屏。
                queue.enqueueSettled(text)
            } else {
                let arrival = RuntimeClock.now()
                // 渐进翻译:片段一长就翻,不等整句。
                let grew = text.count - dispatcher.lastTranslated.count >= 4
                let waited = RuntimeClock.now() - dispatcher.lastFire >= 0.55
                // 短句(不到 24 字)往往在节流生效前就说完了 —— 屏幕上只来得及显示原文。
                // 对它们不走节流,一出现就翻,任何题材的短对白都受益。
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