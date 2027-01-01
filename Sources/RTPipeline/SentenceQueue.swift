import Combine
import Foundation
import RTCore
import RTModel
import RTASR
import RTTranslation
import RTVerify
import RTStyle

// MARK: - SentenceQueue（阶段 3.4）
//
// 保序队列：入队、定稿、按 id 回填、推进队首、重复/近似去重、积压计数。
// 原 AppModel 的 PendingSentence / QueueMachineFallback / pending / nextSentenceID /
// currentSentenceID / previousSentenceID / 四个 revision / shownSentenceID / queueTick /
// pendingCount / 所有队列常量 / lastCommitted* / lastSettled* / recentCommits /
// isRecentCommitted / noteCommitted / isShortPrefixRewrite / isRepeatedSettled /
// enqueueSettled / completePending / advanceQueue / machineFallbackForQueueHead / refreshBacklog 原样搬出。
// 与其余对象的联系由配置好的引用 + 协调器承担。

@MainActor
public final class SentenceQueue: ObservableObject {

    // 依赖（由 PipelineCoordinator.init 装配）
    public var settings: SettingsStore!
    public var stage: SubtitleStage!
    public var recorder: CueRecorder!
    public var gate: ProcessGateAdapter!
    public var dispatcher: TranslationDispatcher!
    /// B-2：单一字幕准入服务（由 coordinator 注入）
    public var admission: SubtitleAdmissionService?
    public let engine: TranslationEngine
    weak var coordinator: PipelineCoordinator?

    public var pending: [PendingSentence] = []
    public var nextSentenceID = 1
    /// 当前/上一句的稳定 ID。ASR、翻译和界面状态都沿用它,不再只靠文本猜归属。
    public var currentSentenceID: Int?
    public var previousSentenceID: Int?
    /// 同一句不断增长时递增。晚回的旧译文不能覆盖较新的译文版本。
    public var currentSourceRevision = 0
    public var currentTargetRevision = 0
    public var previousSourceRevision = 0
    public var previousTargetRevision = 0
    /// P0-1：屏上当前句/上一句的译文状态（pending / placeholder / failed / translated / verified）
    public var currentTranslationState: PendingTranslationState = .pending
    public var previousTranslationState: PendingTranslationState = .pending
    /// 当前已定稿字幕的 id(用于判断"同一句的重复定稿")
    public var shownSentenceID: Int?
    public var queueTick: Task<Void, Never>?

    /// 队列里还有多少句没上屏(不含屏上那句)
    @Published public private(set) var pendingCount = 0

    public static let backlogThreshold = 3
    public static let backlogAlphaValue = 0.75
    /// 队首译文等多久就先用原文顶上,避免为了保序把画面憋住。
    /// 阶段1根因修复：1.5s 占位超时不再是正常路径（译文 P95 < 0.5s，正常句在译码完成后原子上屏）。
    /// 仅作为「翻译彻底失联」的逃生上限：超过后才允许以失败/兜底译文占位，避免队列永久卡死。
    public static let queueTranslateTimeout: Double = 4.0
    /// 队列等 Transformer 译文超时后，先走兜底机翻最多等这么久（本地约 70ms，在线约 650ms）
    public static let queueMachineFallbackTimeout: Double = 0.8
    /// 队列推进的检查间隔。
    public static let queueTickInterval: Double = 0.08

    /// 最近一次真正提交的原文,以及提交时刻。
    public var lastCommittedSource = ""
    public var lastCommittedAt: Double = 0
    /// HV-32：当前队首/屏上句所属话语实例 + 最近提交的实例 key（判重按 key，不按文本）。
    public var currentUtteranceKey: UtteranceKey?
    public var recentCommitUtteranceKeys: [UtteranceKey?] = []

    /// 上一次定稿对应的音频结束时间与文本。
    public var lastSettledRangeEnd: Double = .infinity
    public var lastSettledText = ""
    public var lastSettledUtteranceKey: UtteranceKey?
    /// 同句判重窗口。
    public static let duplicateWindow: Double = 12
    /// 最近真正写进历史的原文（最多 3 条）+ 时刻（2026-12-27 P0）。
    public var recentCommits: [(source: String, key: String, at: Double)] = []
    public static let recentCommitLimit = 3
    /// HV-33：跨句短句改写合并已删除；保留常量兼容旧探针签名，不参与分句。
    public static let shortRewriteMaxChars = 24

    public init(engine: TranslationEngine) {
        self.engine = engine
    }

    /// 清屏 / 停留到期时复位句号与版本号（原 clearOnScreen / scheduleHold 里的那几行）。
    public func resetIDsForScreenClear() {
        currentSentenceID = nil
        previousSentenceID = nil
        shownSentenceID = nil
        currentSourceRevision = 0
        currentTargetRevision = 0
        previousSourceRevision = 0
        previousTargetRevision = 0
        currentTranslationState = .pending
        previousTranslationState = .pending
    }

    /// 这句是不是最近 duplicateWindow 秒内已经落过库的句子（最近 3 条里任意一条）。
    /// HV-33：只按 sentenceKey(UtteranceKey) 幂等判重；删除跨 key 的 12s 文本判重。
    public func isRecentCommitted(_ source: String, utteranceKey: UtteranceKey? = nil) -> Bool {
        _ = source
        guard let utteranceKey else { return false }
        let t = RuntimeClock.now()
        for (idx, r) in recentCommits.reversed().enumerated() {
            guard t - r.at < Self.duplicateWindow else { continue }
            let keyIdx = recentCommitUtteranceKeys.count - 1 - idx
            if keyIdx >= 0, recentCommitUtteranceKeys[keyIdx] == utteranceKey { return true }
        }
        return false
    }

    /// 记下一条真正写进历史的原文（判重基准）。
    public func noteCommitted(_ source: String, utteranceKey: UtteranceKey? = nil) {
        let key = CueText.normalizedForCompare(source)
        recentCommits.append((source: source, key: key, at: RuntimeClock.now()))
        recentCommitUtteranceKeys.append(utteranceKey)
        while recentCommits.count > Self.recentCommitLimit {
            recentCommits.removeFirst()
            if !recentCommitUtteranceKeys.isEmpty { recentCommitUtteranceKeys.removeFirst() }
        }
        while recentCommitUtteranceKeys.count < recentCommits.count {
            recentCommitUtteranceKeys.insert(nil, at: 0)
        }
        lastCommittedSource = source
        lastCommittedAt = RuntimeClock.now()
    }

    /// 是否是"同一段音频被重复定稿"。
    public func isRepeatedSettled(_ text: String, rangeEnd: Double, utteranceKey: UtteranceKey? = nil) -> Bool {
        guard !lastSettledText.isEmpty else { return false }
        if let utteranceKey, let lastSettledUtteranceKey, utteranceKey != lastSettledUtteranceKey {
            return false
        }
        let sameText = text == lastSettledText
        let audioStuck = abs(rangeEnd - lastSettledRangeEnd) < 0.05
        return sameText && audioStuck
    }

    /// 定稿入队。
    /// `historyFiltered`：仅「超长段落拆出来 / 历史回放过滤后的片段」传 true 时启用 100 条×5 分钟历史去重；
    /// 普通入队仍沿用原来的最近 3 条 + 12 秒判重（避免吞掉 5 分钟内正常重复的 "Okay." / "Oh!"）。
    public func enqueueSettled(_ text: String, translate: Bool = true, presetTarget: String? = nil,
                        verify: Bool = true, historyFiltered: Bool = false,
                        historyMark: HistoryMark? = nil,
                        utteranceKey: UtteranceKey? = nil,
                        voicedMs: Int? = nil, stableDecodeEvidence: Bool? = nil,
                        speechProbability: Double? = nil,
                        sentenceState: SentenceState? = nil) {
        // HV-34：只有 stable_final 允许入队定稿；provisional 只做预览，绝不能进入队列/历史。
        if sentenceState == .provisional { return }
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanText.isEmpty else { return }
        // B-2：入队统一走单一准入层（带标/同指纹历史旧句一律不入队；混合块只入新句）。
        if historyMark != nil {
            RuntimeClock.trace("admission: 入队拒绝带标旧句 [\(String(cleanText.prefix(24)))]")
            return
        }
        let adm = admission ?? recorder?.admission
        if let adm {
            // 主入口（coordinator/lane）已用同一 UtteranceKey 完成准入时，这里只做内部移交，不再把
            // 同一 final 当重复到达二次判重；未准入的独立调用仍走 admit。
            let alreadyAdmitted: Bool = {
                guard let key = utteranceKey, let u = adm.utterance(for: key) else { return false }
                if u.historyMark == nil && u.status != .history && u.status != .committed { return true }
                // HV-33：同 sentenceKey 的新 revision（文本已改写）允许进入队列原位更新同一历史行/同一 mark。
                return stage.revisesActiveMark(source: cleanText, key: key)
            }()
            if alreadyAdmitted {
                // 直接进入后续过程验证/入队
            } else {
            switch adm.admit(text: cleanText, gate: "SentenceQueue.enqueueSettled",
                             utteranceKey: utteranceKey, isFinal: true) {
            case .reject:
                return
            case .split(let kept, let rejected):
                RuntimeClock.trace("admission: 入队混合块保留 \(kept.count) 句新句 / 拒绝 \(rejected.count) 句旧句")
                for piece in kept {
                    enqueueSettled(piece, translate: translate, presetTarget: presetTarget,
                                   verify: verify, historyFiltered: historyFiltered, historyMark: nil,
                                   utteranceKey: nil, voicedMs: voicedMs,
                                   stableDecodeEvidence: stableDecodeEvidence,
                                   speechProbability: speechProbability,
                                   sentenceState: sentenceState)
                }
                return
            case .accept:
                break
            }
            }
        }
        _ = historyFiltered  // 旧模糊历史去重开关已废弃：历史禁回统一由准入层按历史标记判定
        // 过程验证（断句）：碎句（<4 字无标点）暂不定稿、并到下一块；两句粘连按标点拆开
        if verify, gate.processVerification.isActive {
            switch gate.processSegGate(text, utteranceKey: utteranceKey,
                                       voicedMs: voicedMs,
                                       stableDecodeEvidence: stableDecodeEvidence,
                                       speechProbability: speechProbability) {
            case .deferred:
                return
            case .split(let pieces):
                for piece in pieces {
                    // P3-1：拆分后的碎片仍走断句校验（短碎片不再以 verify:false 绕过 2 字碎句保护）
                    enqueueSettled(piece, translate: translate, presetTarget: presetTarget,
                                   verify: true, historyFiltered: historyFiltered, historyMark: historyMark,
                                   utteranceKey: nil, voicedMs: voicedMs,
                                   stableDecodeEvidence: stableDecodeEvidence,
                                   speechProbability: speechProbability,
                                   sentenceState: sentenceState)
                }
                return
            case .replace(let rewritten):
                enqueueSettled(rewritten, translate: translate, presetTarget: presetTarget,
                               verify: false, historyFiltered: historyFiltered, historyMark: historyMark,
                               utteranceKey: utteranceKey, voicedMs: voicedMs,
                               stableDecodeEvidence: stableDecodeEvidence,
                               speechProbability: speechProbability,
                               sentenceState: sentenceState)
                return
            case .drop:
                RuntimeClock.trace("queue: 整段丢弃(保留句均为历史旧句)")
                return
            case .pass:
                break
            }
        }
        if let key = utteranceKey,
           pending.contains(where: { $0.utteranceKey == key && $0.source == cleanText }) {
            RuntimeClock.trace("queue: 跳过(同 key 已在队列)")
            return
        }
        let sameOccurrenceAsScreen = (utteranceKey == nil && stage.currentUtteranceKey == nil)
            || (utteranceKey != nil && utteranceKey == stage.currentUtteranceKey)
        if stage.currentCommitted, stage.currentSource == text, sameOccurrenceAsScreen {
            RuntimeClock.trace("queue: 跳过(屏上同实例同句)")
            return
        }
        let normText = CueText.normalizedForCompare(text)
        // A → B → A 时要与当前行的 B 比，首次提交的 A 已经被改写。
        let committedSource = sameOccurrenceAsScreen ? stage.currentHistoryMark?.source : nil
        let sameCommittedText = CueText.normalizedForCompare(committedSource ?? lastCommittedSource) == normText
        if isRecentCommitted(text, utteranceKey: utteranceKey), sameCommittedText {
            // HV-33：同一 sentenceKey 的同文重复才幂等跳过；同 key 新 revision（改写文本）允许原位更新。
            RuntimeClock.trace("queue: 跳过(最近已提交过同实例)")
            return
        }
        let sameKeyAsCurrent = utteranceKey == nil ? currentUtteranceKey == nil : utteranceKey == currentUtteranceKey
        // 质量优先契约下 provisional 不再提前占用屏上位置：同一话语 key 的定稿修订可能
        // 在首版仍在 pending（未上屏）时到达，必须原位合并到同一 pending 项并递增 revision，
        // 不能因 currentSentenceID 尚未分配就追加第二条重复待译句。
        let pendingSameIdx: Int? = utteranceKey.flatMap { key in
            pending.firstIndex(where: { $0.utteranceKey == key })
        }
        let reusesCurrentID = pendingSameIdx != nil || (currentSentenceID != nil && sameKeyAsCurrent)
        let id: Int
        if let idx = pendingSameIdx {
            id = pending[idx].id
        } else if reusesCurrentID {
            id = currentSentenceID!
        } else {
            id = nextSentenceID
        }
        let sourceRevision: Int
        if let idx = pendingSameIdx {
            sourceRevision = max(pending[idx].sourceRevision + 1, currentSourceRevision)
        } else if reusesCurrentID {
            sourceRevision = max(currentSourceRevision, 1)
        } else {
            sourceRevision = 1
        }
        if pendingSameIdx == nil && !reusesCurrentID { nextSentenceID += 1 }
        if pendingSameIdx == nil && !reusesCurrentID { currentUtteranceKey = utteranceKey }
        let hasPreset = presetTarget?.isEmpty == false
        let item = PendingSentence(id: id, source: cleanText,
                                   target: hasPreset ? presetTarget : nil,
                                   settledAt: RuntimeClock.now(), sourceRevision: sourceRevision,
                                   targetRevision: nil, historyMark: historyMark,
                                   utteranceKey: utteranceKey,
                                   translationState: hasPreset ? .translated : .pending)
        // 识别器可在旧定稿译文返回前修订同一实例。复用排队位置，撤销旧译文和兜底状态。
        if let key = utteranceKey, let idx = pending.firstIndex(where: { $0.id == id && $0.utteranceKey == key }) {
            guard sourceRevision > pending[idx].sourceRevision else { return }
            pending[idx] = item
        } else {
            pending.append(item)
        }
        RuntimeClock.trace("queue: 入队 #\(id) len=\(text.count) pending=\(pending.count)")
        if translate, !hasPreset {
            coordinator?.requestTranslation(text, arrival: RuntimeClock.now(), audioEnd: 0, final: true,
                                            sentenceID: id, revision: sourceRevision)
        }
        refreshBacklog()
        advanceQueue()
    }

    /// 某句的译文回来了:按 id 回填,然后尝试推进队首。
    /// `degraded` = 过程验证定稿失败、只能保留原文/未修正结果（F6：字幕与历史显示「降级」小标记）。
    public func completePending(id: Int, target: String, revision: Int? = nil, degraded: Bool = false,
                                state: PendingTranslationState? = nil, reason: String = "") {
        let cleanTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
        /// P0-1：空译文/降级明确落 failed；有译文且走过程验证通过落 verified；普通译文落 translated。
        let effectiveState: PendingTranslationState = {
            if let state { return state }
            if cleanTarget.isEmpty { return degraded ? .failed : .failed }
            if degraded { return .failed }
            return .translated
        }()
        guard let idx = pending.firstIndex(where: { $0.id == id }) else {
            patchDisplayed(id: id, target: cleanTarget, revision: revision,
                           degraded: degraded, state: effectiveState, reason: reason)
            return
        }
        let targetRevision = revision ?? pending[idx].sourceRevision
        guard targetRevision >= pending[idx].sourceRevision,
              pending[idx].targetRevision.map({ targetRevision >= $0 }) ?? true else {
            RuntimeClock.trace("queue: #\(id) 丢弃旧版本译文 rev=\(targetRevision)")
            return
        }
        // 已有有效译文时，后来的空/失败结果不得把译文清空或降级占位。
        let hadUsable = !(pending[idx].target ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (pending[idx].translationState == .translated || pending[idx].translationState == .verified)
        if cleanTarget.isEmpty, hadUsable {
            RuntimeClock.trace("queue: #\(id) 忽略空结果,保留已有有效译文 state=\(pending[idx].translationState.rawValue)")
            return
        }
        if cleanTarget.isEmpty {
            pending[idx].target = nil
            pending[idx].targetRevision = nil
            pending[idx].translationState = effectiveState
            pending[idx].degraded = degraded
        } else {
            if effectiveState == .verified || effectiveState == .translated {
                stage.reader?.complete(pending[idx].utteranceKey, source: pending[idx].source, target: cleanTarget)
            }
            pending[idx].target = cleanTarget
            pending[idx].targetRevision = targetRevision
            pending[idx].translationState = effectiveState
            // 过程验证定稿降级：只认显式 degraded（P2-1：单纯译文未到/为空不是降级）
            pending[idx].degraded = degraded
        }
        RuntimeClock.trace("queue: #\(id) 译文就绪 pending=\(pending.count) state=\(pending[idx].translationState.rawValue) degraded=\(pending[idx].degraded ? 1 : 0)")
        advanceQueue()
    }

    /// 已显示的句子只更新自己现有的位置和历史，不重新占用当前行。
    private func patchDisplayed(id: Int, target cleanTarget: String, revision: Int?,
                                degraded: Bool, state effectiveState: PendingTranslationState, reason: String) {
        let resultRevision = revision ?? (previousSentenceID == id ? previousSourceRevision : currentSourceRevision)
        if (currentSentenceID ?? shownSentenceID) == id
            && resultRevision >= currentTargetRevision
            && resultRevision >= currentSourceRevision {
            let screenIsFinished = (currentTranslationState == .translated || currentTranslationState == .verified)
                && resultRevision == currentTargetRevision
            if !screenIsFinished, TranslationText.isUsableTranslation(
                source: stage.currentSource, target: cleanTarget, targetLocale: settings.targetLocale) {
                stage.currentTarget = cleanTarget
                currentTargetRevision = resultRevision
                currentTranslationState = effectiveState
                stage.targetIsProvisional = false
                stage.currentDegraded = degraded
                stage.fullShownAt = RuntimeClock.now()
                RuntimeClock.trace("queue: #\(id) 译文迟到,原地补上 state=\(effectiveState.rawValue)")
            } else if degraded {
                stage.currentDegraded = true
                if currentTranslationState != .verified { currentTranslationState = .failed }
            }
        }
        // 阶段1根因修复（上移即冻结）：上一句已经是只读快照，迟到译文/复核结果只允许回填历史，
        // 绝不改写屏上上一句（避免「等一下嘛→等一下」「上一句迟到补中文」这类整屏重写）。
        if previousSentenceID == id && resultRevision >= previousTargetRevision
            && resultRevision >= previousSourceRevision && degraded {
            if previousTranslationState != .verified { previousTranslationState = .failed }
        }
        // 已经进了历史记录的那条也要补上译文,否则用户回看时永远是原文。
        if !cleanTarget.isEmpty,
           let idx = recorder.cues.lastIndex(where: { $0.sentenceID == id }),
           (revision ?? recorder.cues[idx].revision) >= recorder.cues[idx].revision {
            // 根因修复：草稿历史行升终稿统一走 finalizeHistory（注册 HistoryMark/写盘/记提交一次完成），
            // 不再在这里手工把 isFinal 置 true 绕过历史标记与草稿规则。
            if recorder.finalizeHistory(sentenceID: id, target: cleanTarget, revision: revision,
                                        verified: effectiveState == .verified) {
                let cue = recorder.cues[idx]
                stage.reader?.complete(cue.utteranceKey, source: cue.source, target: cleanTarget)
                stage.completeBufferedCut(cue)
                if currentSentenceID == id, let mark = recorder.cues[idx].historyMark {
                    stage.currentHistoryMark = mark
                }
                if previousSentenceID == id, let mark = recorder.cues[idx].historyMark {
                    stage.previousHistoryMark = mark
                }
                RuntimeClock.trace("queue: #\(id) 译文迟到,回填历史记录")
            }
        } else if degraded,
                  let idx = recorder.cues.lastIndex(where: { $0.sentenceID == id }) {
            recorder.updateCueDegraded(idx, true)
        } else if cleanTarget.isEmpty {
            RuntimeClock.trace("queue: #\(id) 定稿译文不可用 reason=\(reason),保留现有屏显")
        } else {
            RuntimeClock.trace("queue: 译文迟到且无处可放(#\(id)),丢弃")
        }
    }

    /// 推进队首:译文就绪,或等待超过阈值(用原文先顶上)。
    public func advanceQueue() {
        guard let first = pending.first else { refreshBacklog(); return }
        let ready = first.target != nil
            || RuntimeClock.now() - first.settledAt >= Self.queueTranslateTimeout
        guard ready else { refreshBacklog(); return }

        // 新一版原文可能仍在识别，已失效的旧版不能重占同一句的显示位置。
        let superseded = first.utteranceKey != nil && first.utteranceKey == stage.currentUtteranceKey
            && currentSentenceID == first.id && currentSourceRevision > first.sourceRevision
        if first.historyMark != nil || superseded {
            pending.removeFirst()
            refreshBacklog()
            advanceQueue()
            return
        }
        // HV-33：同一 sentenceKey 的 revision 改写允许原位更新同一行；只有同 key 同文重复才幂等跳过。
        let updatingSameSentence = stage.revisesActiveMark(source: first.source, key: first.utteranceKey)
        if isRecentCommitted(first.source, utteranceKey: first.utteranceKey), !updatingSameSentence {
            RuntimeClock.trace("queue: #\(first.id) 同实例已定稿提交过,跳过重复上屏")
            pending.removeFirst()
            refreshBacklog()
            advanceQueue()
            return
        }

        // 2026-12-27 P1：auto_fallback / fallback_only 下队列等到超时，不直接把原文顶上屏 ——
        // 先走兜底机翻（最多等 800ms），拿到译文再上屏。
        if first.target == nil, settings.runMode != .transformer {
            switch first.machineFallback {
            case .none:
                pending[0].machineFallback = .running
                RuntimeClock.trace("queue: #\(first.id) 队列等译文超时,先走兜底机翻(最多等 \(Int(Self.queueMachineFallbackTimeout * 1000))ms)")
                Task { @MainActor [weak self] in await self?.machineFallbackForQueueHead(id: first.id) }
                return
            case .running:
                refreshBacklog()
                return
            case .failed:
                break   // 兜底也没拿到译文 → 落到下面用原文占位
            }
        }

        let translated = first.target ?? ""
        let hasTranslation = TranslationText.isUsableTranslation(source: first.source, target: translated, targetLocale: settings?.targetLocale ?? "zh-Hans")
        let shownState: PendingTranslationState = hasTranslation
            ? (first.translationState == .verified ? .verified : .translated)
            : (first.translationState == .failed ? .failed : .placeholder)
        // 换句可早于翻译完成。pushCurrentUp 已为该 id 留下草稿（即使关闭保留上一句），
        // 不能让迟到的队首把新句挤走，或在两行同时显示同一实例。
        if currentSentenceID != first.id,
           previousSentenceID == first.id || recorder?.hasHistoryCue(sentenceID: first.id) == true {
            pending.removeFirst()
            if hasTranslation {
                patchDisplayed(id: first.id, target: translated, revision: first.targetRevision ?? first.sourceRevision,
                               degraded: first.degraded, state: shownState, reason: "")
            } else {
                dispatcher?.finishTranslate(first.source, sentenceID: first.id, revision: first.sourceRevision)
            }
            refreshBacklog()
            advanceQueue()
            return
        }
        // 同一版本的有效预览可以继续读，超时不能将其清空或提升为终稿。
        let keepPreview = !hasTranslation && currentSentenceID == first.id
            && currentTargetRevision == first.sourceRevision && stage.currentSource == first.source
            && stage.targetIsProvisional && stage.currentTargetState.isDisplayable
        if !hasTranslation && !keepPreview {
            RuntimeClock.trace("queue: #\(first.id) 译文未回,先用原文上屏")
        }

        stage.beginDisplayUpdate()
        defer { stage.endDisplayUpdate() }
        // 屏上是另一句/另一次话语已定稿的内容 → 顶上去（同文但新实例也要上移）;未定稿行直接覆盖
        if stage.currentCommitted, !updatingSameSentence,
           (stage.currentSource != first.source
            || stage.currentUtteranceKey != first.utteranceKey) {
            coordinator?.pushCurrentUp()
        }
        let waitedMs = (RuntimeClock.now() - first.settledAt) * 1000
        stage.lastFinalMtMs = waitedMs
        // P2-1：队列单纯超时占位不算降级；只有过程验证开着且定稿明确判降级才标
        let degraded = (gate?.processVerification.isActive ?? false) && first.degraded
        RuntimeClock.trace(String(format: "lat: #%d 定稿→上屏 %.0fms translated=%d pending=%d degraded=%d",
                     first.id, waitedMs, hasTranslation ? 1 : 0, pending.count - 1, first.degraded ? 1 : 0))
        // C：将上屏的是未标记新句（已带标记上面已拦）；清掉上一句的历史标记所有权再写入显示态。
        // HV-33：同 sentenceKey 的 revision 改写保留自己的 mark 供 commitCurrent 原位更新同一历史行。
        if !updatingSameSentence { stage.currentHistoryMark = nil }
        currentUtteranceKey = first.utteranceKey
        stage.currentUtteranceKey = first.utteranceKey
        gate?.processVerification.recordShown()
        stage.currentSource = first.source
        // R2-2/R2-3：译文未回/不可用时进入待翻译或失败态，绝不把原文塞进译文位。
        if hasTranslation {
            stage.currentTarget = translated
        } else if !keepPreview && first.translationState == .failed {
            stage.markTargetFailed("定稿译文不可用")
        } else if !keepPreview {
            stage.clearTargetPending()
        }
        currentSentenceID = first.id
        currentSourceRevision = first.sourceRevision
        currentTargetRevision = hasTranslation || keepPreview ? (first.targetRevision ?? first.sourceRevision) : 0
        currentTranslationState = shownState
        stage.targetIsProvisional = !hasTranslation
        if hasTranslation, first.translationState == .verified {
            stage.markCurrentTargetVerified()
        }
        // F6：过程验证定稿失败降级（原文占位或未修正结果）要让浮层/历史看见
        stage.currentDegraded = degraded
        stage.currentCommitted = false
        pending.removeFirst()
        shownSentenceID = first.id
        // 根因修复（RC-2）：队列项都已 settled（源句终态），把终态如实写进 stage，
        // 让 commitCurrent 按「源终态 + 译文终态」判定；超时原文占位只有草稿、不注册 mark。
        stage.currentSentenceState = .stableFinal
        stage.currentSourceFinal = true
        coordinator?.commitCurrent(final: hasTranslation, leaveOnScreen: true)
        // 队首是"超时降级"上屏时译文为空,这条会带着原文进草稿历史 —— 补翻一次。
        if !hasTranslation {
            dispatcher?.finishTranslate(first.source, sentenceID: first.id, revision: first.sourceRevision)
        }
        refreshBacklog()
    }

    /// auto_fallback / fallback_only 下队首等 Transformer 译文超时后：先走兜底机翻顶一下（最多等 800ms），
    /// 拿到译文再上屏；只有兜底也失败才退回「原文占位」。
    public func machineFallbackForQueueHead(id: Int) async {
        guard let idx = pending.firstIndex(where: { $0.id == id }), pending[idx].target == nil else {
            advanceQueue()
            return
        }
        let src = pending[idx].source
        let revision = pending[idx].sourceRevision
        let t0 = RuntimeClock.now()
        let r = await engine.machineFallback(src, timeout: Self.queueMachineFallbackTimeout)
        let ms = (RuntimeClock.now() - t0) * 1000
        guard let idx2 = pending.firstIndex(where: { $0.id == id && $0.sourceRevision == revision }),
              pending[idx2].target == nil else {
            advanceQueue()
            return
        }
        if let r, TranslationText.isUsableTranslation(source: src, target: r.0, targetLocale: settings?.targetLocale ?? "zh-Hans") {
            pending[idx2].target = r.0
            pending[idx2].targetRevision = pending[idx2].sourceRevision
            pending[idx2].translationState = .translated
            RuntimeClock.trace(String(format: "queue: #%d 兜底机翻上屏 %.0fms(等 Transformer 译文超时后,不再闪原文)", id, ms))
        } else {
            pending[idx2].machineFallback = .failed
            RuntimeClock.trace(String(format: "queue: #%d 兜底机翻也失败(%.0fms) → 先用原文占位上屏", id, ms))
        }
        advanceQueue()
    }

    /// 更新积压计数与不透明度,并安排下一次定时检查。
    public func refreshBacklog() {
        pendingCount = pending.count
        let target = pending.count > Self.backlogThreshold ? Self.backlogAlphaValue : 1.0
        if abs(target - stage.backlogAlpha) > 0.001 {
            stage.setBacklogAlpha(target)
            RuntimeClock.trace("queue: 积压 \(pending.count) 句 → 不透明度 \(target)")
        }
        // 队首可能在等超时,没有新事件时也要能自己往前走
        if !pending.isEmpty {
            queueTick?.cancel()
            queueTick = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.queueTickInterval * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                self.advanceQueue()
            }
        }
    }
}
