import Combine
import Foundation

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
final class SentenceQueue: ObservableObject {

    // 依赖（由 PipelineCoordinator.init 装配）
    var settings: SettingsStore!
    var stage: SubtitleStage!
    var recorder: CueRecorder!
    var gate: ProcessGateAdapter!
    var dispatcher: TranslationDispatcher!
    let engine: TranslationEngine
    weak var coordinator: PipelineCoordinator?

    /// 队首等译文超时后「先走兜底机翻」的小状态（2026-12-27 P1：超时不闪原文）
    enum QueueMachineFallback { case none, running, failed }

    struct PendingSentence {
        let id: Int
        var source: String
        var target: String?
        var settledAt: Double
        var sourceRevision: Int
        var targetRevision: Int?
        /// 兜底机翻占位：none=没试过 / running=正在等结果 / failed=兜底也没拿到（可以退回原文占位）
        var machineFallback: QueueMachineFallback = .none
    }

    var pending: [PendingSentence] = []
    var nextSentenceID = 1
    /// 当前/上一句的稳定 ID。ASR、翻译和界面状态都沿用它,不再只靠文本猜归属。
    var currentSentenceID: Int?
    var previousSentenceID: Int?
    /// 同一句不断增长时递增。晚回的旧译文不能覆盖较新的译文版本。
    var currentSourceRevision = 0
    var currentTargetRevision = 0
    var previousSourceRevision = 0
    var previousTargetRevision = 0
    /// 当前已定稿字幕的 id(用于判断"同一句的重复定稿")
    var shownSentenceID: Int?
    var queueTick: Task<Void, Never>?

    /// 队列里还有多少句没上屏(不含屏上那句)
    @Published private(set) var pendingCount = 0

    static let backlogThreshold = 3
    static let backlogAlphaValue = 0.75
    /// 队首译文等多久就先用原文顶上,避免为了保序把画面憋住。
    static let queueTranslateTimeout: Double = 1.5
    /// 队列等 Transformer 译文超时后，先走兜底机翻最多等这么久（本地约 70ms，在线约 650ms）
    static let queueMachineFallbackTimeout: Double = 0.8
    /// 队列推进的检查间隔。
    static let queueTickInterval: Double = 0.08

    /// 最近一次真正提交的原文,以及提交时刻。
    var lastCommittedSource = ""
    var lastCommittedAt: Double = 0

    /// 上一次定稿对应的音频结束时间与文本。
    var lastSettledRangeEnd: Double = .infinity
    var lastSettledText = ""
    /// 同句判重窗口。
    static let duplicateWindow: Double = 12

    /// 最近真正写进历史的原文（最多 3 条）+ 时刻（2026-12-27 P0）。
    var recentCommits: [(source: String, key: String, at: Double)] = []
    static let recentCommitLimit = 3
    /// 「短句被改写」合并的上限
    static let shortRewriteMaxChars = 24

    init(engine: TranslationEngine) {
        self.engine = engine
    }

    /// 清屏 / 停留到期时复位句号与版本号（原 clearOnScreen / scheduleHold 里的那几行）。
    func resetIDsForScreenClear() {
        currentSentenceID = nil
        previousSentenceID = nil
        shownSentenceID = nil
        currentSourceRevision = 0
        currentTargetRevision = 0
        previousSourceRevision = 0
        previousTargetRevision = 0
    }

    /// 这句是不是最近 duplicateWindow 秒内已经落过库的句子（最近 3 条里任意一条）。
    func isRecentCommitted(_ source: String) -> Bool {
        let key = CueText.normalizedForCompare(source)
        let t = RuntimeClock.now()
        for r in recentCommits.reversed() where r.key == key {
            if t - r.at < Self.duplicateWindow { return true }
        }
        return false
    }

    /// 记下一条真正写进历史的原文（判重基准）。
    func noteCommitted(_ source: String) {
        let key = CueText.normalizedForCompare(source)
        recentCommits.removeAll { $0.key == key }
        recentCommits.append((source: source, key: key, at: RuntimeClock.now()))
        if recentCommits.count > Self.recentCommitLimit {
            recentCommits.removeFirst(recentCommits.count - Self.recentCommitLimit)
        }
        lastCommittedSource = source
        lastCommittedAt = RuntimeClock.now()
    }

    /// 上一条落库的句子是不是「这句的短片段」
    func isShortPrefixRewrite(previous: String, incoming: String) -> Bool {
        let p = CueText.normalizedForCompare(previous)
        let n = CueText.normalizedForCompare(incoming)
        guard p.count >= 2, p.count <= Self.shortRewriteMaxChars, n.count >= p.count + 4 else { return false }
        return n.hasPrefix(p) || ASRSentenceFusion.continues(current: previous, incoming: incoming)
    }

    /// 是否是"同一段音频被重复定稿"。
    func isRepeatedSettled(_ text: String, rangeEnd: Double) -> Bool {
        guard !lastSettledText.isEmpty else { return false }
        let sameText = text == lastSettledText
        let audioStuck = abs(rangeEnd - lastSettledRangeEnd) < 0.05
        return sameText && audioStuck
    }

    /// 定稿入队。
    func enqueueSettled(_ text: String, translate: Bool = true, presetTarget: String? = nil,
                        verify: Bool = true) {
        // 过程验证（断句）：碎句（<4 字无标点）暂不定稿、并到下一块；两句粘连按标点拆开
        if verify, gate.processVerification.isActive {
            switch gate.processSegGate(text) {
            case .deferred:
                return
            case .split(let pieces):
                for piece in pieces {
                    enqueueSettled(piece, translate: translate, presetTarget: presetTarget, verify: false)
                }
                return
            case .pass:
                break
            }
        }
        if stage.currentCommitted, stage.currentSource == text {
            RuntimeClock.trace("queue: 跳过(屏上同句)")
            return
        }
        if isRecentCommitted(text) {
            RuntimeClock.trace("queue: 跳过(最近已提交过同句)")
            return
        }
        if let last = pending.last, last.source == text {
            RuntimeClock.trace("queue: 跳过(队尾同句)")
            return
        }
        let reusesCurrentID = currentSentenceID != nil
            && CueText.matchesSameCue(text, stage.currentSource)
        let id = reusesCurrentID ? currentSentenceID! : nextSentenceID
        let sourceRevision = reusesCurrentID ? currentSourceRevision : 1
        if !reusesCurrentID { nextSentenceID += 1 }
        pending.append(PendingSentence(id: id, source: text,
                                       target: presetTarget?.isEmpty == false ? presetTarget : nil,
                                       settledAt: RuntimeClock.now(), sourceRevision: sourceRevision,
                                       targetRevision: nil))
        RuntimeClock.trace("queue: 入队 #\(id) len=\(text.count) pending=\(pending.count)")
        if translate, presetTarget?.isEmpty != false {
            coordinator?.requestTranslation(text, arrival: RuntimeClock.now(), audioEnd: 0, final: true,
                                            sentenceID: id, revision: sourceRevision)
        }
        refreshBacklog()
        advanceQueue()
    }

    /// 某句的译文回来了:按 id 回填,然后尝试推进队首。
    func completePending(id: Int, target: String, revision: Int? = nil) {
        guard let idx = pending.firstIndex(where: { $0.id == id }) else {
            // 已经因为超时用原文上屏了 —— 这句还在屏上就原地补上译文,
            // 不新增历史记录,也不改动别的句子。
            let resultRevision = revision ?? currentSourceRevision
            if (shownSentenceID == id || currentSentenceID == id)
                && resultRevision >= currentTargetRevision
                && resultRevision >= currentSourceRevision {
                if !target.isEmpty {
                    stage.currentTarget = target
                    currentTargetRevision = resultRevision
                    stage.targetIsProvisional = false
                    stage.fullShownAt = RuntimeClock.now()
                    RuntimeClock.trace("queue: #\(id) 译文迟到,原地补上")
                }
            }
            if previousSentenceID == id && resultRevision >= previousTargetRevision
                && resultRevision >= previousSourceRevision {
                if !target.isEmpty {
                    stage.previousTarget = target
                    previousTargetRevision = resultRevision
                    stage.previousTargetIsProvisional = false
                    RuntimeClock.trace("queue: #\(id) 译文迟到,补到上一句")
                }
            }
            // 已经进了历史记录的那条也要补上译文,否则用户回看时永远是原文。
            if !target.isEmpty,
               let idx = recorder.cues.lastIndex(where: { $0.sentenceID == id }),
               (revision ?? recorder.cues[idx].revision) >= recorder.cues[idx].revision {
                recorder.updateCueTarget(idx, target)        // 内存 + 磁盘同步改（P0）
                if let revision { recorder.cues[idx].revision = revision }
                RuntimeClock.trace("queue: #\(id) 译文迟到,回填历史记录")
            } else {
                RuntimeClock.trace("queue: 译文迟到且无处可放(#\(id)),丢弃")
            }
            return
        }
        let targetRevision = revision ?? pending[idx].sourceRevision
        guard targetRevision >= pending[idx].sourceRevision,
              pending[idx].targetRevision.map({ targetRevision >= $0 }) ?? true else {
            RuntimeClock.trace("queue: #\(id) 丢弃旧版本译文 rev=\(targetRevision)")
            return
        }
        pending[idx].target = target
        pending[idx].targetRevision = targetRevision
        RuntimeClock.trace("queue: #\(id) 译文就绪 pending=\(pending.count)")
        advanceQueue()
    }

    /// 推进队首:译文就绪,或等待超过阈值(用原文先顶上)。
    func advanceQueue() {
        guard let first = pending.first else { refreshBacklog(); return }
        let ready = first.target != nil
            || RuntimeClock.now() - first.settledAt >= Self.queueTranslateTimeout
        guard ready else { refreshBacklog(); return }

        // 已提交过的句子直接从队里丢掉,不再重新上屏。
        if isRecentCommitted(first.source) {
            RuntimeClock.trace("queue: #\(first.id) 已定稿提交过,跳过重复上屏")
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
        let hasTranslation = !translated.isEmpty
            && CueText.normalizedForCompare(translated) != CueText.normalizedForCompare(first.source)
        if !hasTranslation {
            RuntimeClock.trace("queue: #\(first.id) 译文未回,先用原文上屏")
        }

        // 屏上是另一句已定稿的内容 → 顶上去;若只是未定稿的实时行,直接覆盖
        if stage.currentCommitted && stage.currentSource != first.source {
            coordinator?.pushCurrentUp()
        }
        let waitedMs = (RuntimeClock.now() - first.settledAt) * 1000
        let degraded = !hasTranslation
        RuntimeClock.trace(String(format: "lat: #%d 定稿→上屏 %.0fms translated=%d pending=%d",
                     first.id, waitedMs, degraded ? 0 : 1, pending.count - 1))
        stage.currentSource = first.source
        // 超时先上屏时用原文占位,双语模式会自动去重;目标语单行模式也不会空白。
        stage.currentTarget = hasTranslation ? translated : first.source
        currentSentenceID = first.id
        currentSourceRevision = first.sourceRevision
        currentTargetRevision = hasTranslation ? (first.targetRevision ?? first.sourceRevision) : 0
        stage.targetIsProvisional = !hasTranslation
        stage.currentCommitted = false
        pending.removeFirst()
        shownSentenceID = first.id
        coordinator?.commitCurrent(final: true, leaveOnScreen: true)
        // 队首是"超时降级"上屏时译文为空,这条会带着原文进历史 —— 补翻一次。
        if !hasTranslation {
            dispatcher?.finishTranslate(first.source, sentenceID: first.id, revision: first.sourceRevision)
        }
        refreshBacklog()
    }

    /// auto_fallback / fallback_only 下队首等 Transformer 译文超时后：先走兜底机翻顶一下（最多等 800ms），
    /// 拿到译文再上屏；只有兜底也失败才退回「原文占位」。
    func machineFallbackForQueueHead(id: Int) async {
        guard let idx = pending.firstIndex(where: { $0.id == id }), pending[idx].target == nil else {
            advanceQueue()
            return
        }
        let src = pending[idx].source
        let t0 = RuntimeClock.now()
        let r = await engine.machineFallback(src, timeout: Self.queueMachineFallbackTimeout)
        let ms = (RuntimeClock.now() - t0) * 1000
        guard let idx2 = pending.firstIndex(where: { $0.id == id }), pending[idx2].target == nil else {
            advanceQueue()
            return
        }
        if let r, !r.0.isEmpty,
           CueText.normalizedForCompare(r.0) != CueText.normalizedForCompare(src) {
            pending[idx2].target = r.0
            pending[idx2].targetRevision = pending[idx2].sourceRevision
            RuntimeClock.trace(String(format: "queue: #%d 兜底机翻上屏 %.0fms(等 Transformer 译文超时后,不再闪原文)", id, ms))
        } else {
            pending[idx2].machineFallback = .failed
            RuntimeClock.trace(String(format: "queue: #%d 兜底机翻也失败(%.0fms) → 先用原文占位上屏", id, ms))
        }
        advanceQueue()
    }

    /// 更新积压计数与不透明度,并安排下一次定时检查。
    func refreshBacklog() {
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