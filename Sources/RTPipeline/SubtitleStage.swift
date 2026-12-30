import Combine
import Foundation
import SwiftUI
import RTCore
import RTModel
import RTASR
import RTTranslation
import RTVerify
import RTStyle

// MARK: - SubtitleStage（阶段 3.4）
//
// 屏上这一块的状态机：当前句 / 上一句 / 临时态 / 停留计时 / 清屏 / 预览 / 浮层快照推送。
// 0.2.4 字幕体验根因修复：
//   · 预览是显式模式：预览激活时只展示预览快照，live 与 preview 永不混排；
//   · 停留计时由当前可见文本驱动（内容变化会重排停留，不再只在单个提交点手动排一次）；
//   · 双车道（分开识别）也走本状态机的投影/停留/活跃车道规则，不再旁路覆盖 current*；
//   · 预览结束/清屏按“先更新内容快照，再恢复层级”的事务顺序执行。

@MainActor
public final class SubtitleStage: ObservableObject {

    public let settings: SettingsStore
    public let styleStore: StyleStore
    public let overlay: OverlayRendering
    /// 当前句/上一句对应的历史标记（仅定稿入历史后非 nil；历史行自身更新译文允许）
    @Published public var currentHistoryMark: HistoryMark?
    @Published public var previousHistoryMark: HistoryMark?
    /// HV-32：当前/上一句所属的话语实例（屏上判重/改写合并按它，不按文本）。
    public var currentUtteranceKey: UtteranceKey?
    public var previousUtteranceKey: UtteranceKey?
    /// HV-34：当前句终态（provisional 只显示不入历史）、语音证据（供准入/验证统计用）
    public var currentSentenceState: SentenceState?
    /// 根因修复：当前屏上句的源识别是否已终态（provisional 为 false）。
    /// 终稿历史准入以“源已终态 + 译文已终态”双条件判定，不能只看调用点参数。
    public var currentSourceFinal = false
    public var currentVoicedMs: Int = -1
    public var currentSpeechProbability: Double = -1.0
    /// 可注入时钟（单测用假时钟；生产默认走 RuntimeClock）。
    public var clock: Clock = RuntimeClockSource()

    /// 清屏 / 停留到期时顺带复位别的对象：
    /// onResetQueueIDs → 队列里的句号与 revision（原 clearOnScreen/scheduleHold 里的那几行）；
    /// onClearOnScreen → 翻译补翻计数（原 clearOnScreen 末尾的 completionTries/lastCompletionAt）。
    public var onResetQueueIDs: (() -> Void)?
    public var onClearOnScreen: (() -> Void)?

    public init(settings: SettingsStore, styleStore: StyleStore, overlay: OverlayRendering) {
        self.settings = settings
        self.styleStore = styleStore
        self.overlay = overlay
    }

    /// 当前正在滚动的这一行
    // B-2：SubtitleStage 改为纯投影（准入已在调用前由 SubtitleAdmissionService 完成）。
    @Published public var currentSource = "" {
        didSet {
            // 源文变化后重新校验已有译文：不允许旧译文/原文占位继续挂在译文位。
            if !storedTarget.isEmpty {
                let st = TargetStateValidator.make(source: currentSource, candidate: storedTarget,
                                                   targetLocale: settings.targetLocale,
                                                   provisional: targetIsProvisional)
                currentTargetState = st
                if !st.isDisplayable { storedTarget = "" }
            }
            pushOverlayContent()
        }
    }
    /// 译文槽存储：只保存通过语言契约的译文；未翻译/失败时为空串 + currentTargetState。
    @Published private var storedTarget = "" {
        didSet {
            pushOverlayContent()
            rescheduleHoldIfCommitted()
        }
    }
    public var currentTarget: String {
        get { storedTarget }
        set { applyTargetCandidate(newValue) }
    }

    /// 统一译文写入入口：通过语言契约才写入 storedTarget，否则进入 failed/pending（绝不把原文塞进译文位）。
    private func applyTargetCandidate(_ raw: String) {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty {
            if !storedTarget.isEmpty { storedTarget = "" }
            currentTargetState = .pending
            pushOverlayContent()
            return
        }
        let st = TargetStateValidator.make(source: currentSource, candidate: clean,
                                           targetLocale: settings.targetLocale,
                                           provisional: targetIsProvisional,
                                           verified: currentTargetState.verified)
        currentTargetState = st
        if st.isDisplayable {
            if storedTarget != st.text { storedTarget = st.text }
            else { pushOverlayContent(); rescheduleHoldIfCommitted() }
        } else {
            RuntimeClock.trace("target: 拒绝写入不可用译文 [\(st.failureReason ?? "未知")]")
            if !storedTarget.isEmpty { storedTarget = "" }
            pushOverlayContent()
        }
    }

    /// 清空译文槽并进入待翻译状态（新句/换句/未拿到译文时调用；不写原文占位）。
    public func clearTargetPending() {
        if !storedTarget.isEmpty { storedTarget = "" }
        currentTargetState = .pending
    }

    /// 译文确实不可用（不是还没回来）：保持空译文位并记录失败原因，绝不回填原文。
    public func markTargetFailed(_ reason: String) {
        if !storedTarget.isEmpty { storedTarget = "" }
        currentTargetState = .failed(reason)
        pushOverlayContent()
    }
    /// 当前句来源（仅分开识别模式非 nil；合并/单源为 nil 时界面与浮层都不显示标签）。
    @Published public var currentOrigin: CaptureSourceTag? = nil { didSet { pushOverlayContent() } }
    /// 过程验证定稿失败、当前句保留原文/未修正结果（F6：浮层显示很小「降级」标签）
    @Published public var currentDegraded: Bool = false { didSet { pushOverlayContent() } }
    /// 分开识别模式：电脑 / 现场两条当前句（主窗口舞台分栏显示；合并/单源为空）。
    @Published public var laneCaptions: [CaptureSourceTag: LaneCaption] = [:]
    /// 被新句「顶上去」的上一句。只保留一层。
    @Published public var previousSource = "" { didSet { pushOverlayContent() } }
    /// 当前译文是否为"投机"结果(尚未定稿)。
    @Published public var targetIsProvisional = false {
        didSet {
            if let text = currentTargetState.displayableText {
                currentTargetState = targetIsProvisional ? .provisional(text)
                    : .final(text, verified: currentTargetState.verified)
            }
            pushOverlayContent()
            // 2026-12-27 第二版（老句上移）：「完整文字上屏」的时刻。老句上移后要在正上方保持到
            // 「读完所需时间 − 已完整显示多久」满足再淡出；灰色占位不算完整文字（占位期间为 0）。
            if targetIsProvisional {
                fullShownAt = 0
            } else if oldValue {
                fullShownAt = clock.now()
            }
        }
    }
    @Published public var previousTarget = "" { didSet { pushOverlayContent() } }
    @Published public var previousOrigin: CaptureSourceTag? = nil { didSet { pushOverlayContent() } }
    @Published public var previousDegraded: Bool = false { didSet { pushOverlayContent() } }
    public var previousTargetIsProvisional = false { didSet { pushOverlayContent() } }
    /// 浮层读上一句（老块）的灰色状态：老句上移后补翻回来变白 → 原地换色（syncOldWithModel）。
    public var previousProvisionalForOverlay: Bool { previousTargetIsProvisional }
    /// 诊断用：最近一次 ASR 回调的 partial 结束点滞后（长句无新 partial 时会持续增长，不可当状态栏指标）。
    @Published public var currentAsrMs: Double = 0
    @Published public var currentMtMs: Double = 0
    /// 状态栏展示的“上句”指标：只在 final 事件/定稿上屏时更新，流式 partial 不再把它推高。
    @Published public var lastFinalAsrMs: Double = 0
    @Published public var lastFinalMtMs: Double = 0

    /// 启停/换会话时清零全部延迟指标，避免上一轮的上万毫秒残留到新一轮。
    public func resetLatencyMetrics() {
        currentAsrMs = 0
        currentMtMs = 0
        lastFinalAsrMs = 0
        lastFinalMtMs = 0
    }

    /// 状态栏延迟摘要（只读稳定终稿指标，不读会持续膨胀的 partial lag）。
    public var latencySummaryText: String {
        String(format: "上句 识别 %.0fms · 翻译 %.0fms", lastFinalAsrMs, lastFinalMtMs)
    }

    /// 显式预览模式：非 nil 时浮层只展示这份预览快照，live 字段继续在后台更新，预览结束立即恢复 live。
    @Published public var previewSample: PreviewSample? {
        didSet {
            if (oldValue != nil) != (previewSample != nil) {
                pushOverlayContent()
            } else if previewSample != nil {
                pushOverlayContent()
            }
        }
    }
    /// 预览代次：重复点「预览」时旧定时不能提前清掉新预览。
    private var previewGeneration = 0
    /// 点预览前用户是否关闭了浮层；预览结束后恢复（避免预览把用户关掉的浮层永久打开）。
    private var previewRestoreOverlayOn: Bool?

    /// 当前这句是否已经记进历史(定稿)。
    public var currentCommitted = false
    /// 「这一句的完整文字上屏」的时刻（now() 基准，0 = 还没有）。
    public var fullShownAt: Double = 0
    /// P1-4：上一句（被顶上去的那一行）完整译文上屏的时刻；0 = 无/未知。
    /// 已经顶上去的上一句不再允许复核回改屏幕，只更新历史。
    public var previousFullShownAt: Double = 0
    /// 当前句的停留计时(到期清屏)
    public var holdTask: Task<Void, Never>?
    /// 计时令牌:新句一到就作废旧计时,否则旧 timer 会把新句清掉。
    public var holdGeneration = 0
    /// 体验验证「递进翻译」用：最近一次「从这句开口 → 第一份灰色渐进译文上屏」的延迟（毫秒；0 = 还没观测到）。
    @Published public var progressiveLatencyMs: Double = 0
    /// 本句是否已经记过一次递进延迟（每句只记第一份灰色预览）
    public var progressiveRecorded = false
    /// 单句计时起点
    public var cueStartedAt: Double = 0
    /// 过程验证（端点）：本句是否已经记过「多等一小段」/「超长强切标记」（每句只记一次）
    public var endpointWaitLogged = false
    public var endpointLongLogged = false
    /// 积压超过阈值时整体降低不透明度,提示"字幕在追赶"
    @Published public private(set) var backlogAlpha: Double = 1 { didSet { pushOverlayContent() } }

    // MARK: 双车道内部状态（每条车道独立身份 + 独立停留计时 + 活跃序号）
    /// 每条车道自己的历史标记/话语实例/句法状态；不能靠 current* 的 nil 默认值清空。
    private var laneHistoryMarks: [CaptureSourceTag: HistoryMark] = [:]
    private var laneUtteranceKeys: [CaptureSourceTag: UtteranceKey] = [:]
    private var laneSentenceStates: [CaptureSourceTag: SentenceState] = [:]
    private var laneVoicedValues: [CaptureSourceTag: Int] = [:]
    private var laneSpeechProbValues: [CaptureSourceTag: Double] = [:]
    private var laneActivitySeq: [CaptureSourceTag: Int] = [:]
    private var laneActivityCounter = 0
    private var laneHoldTasks: [CaptureSourceTag: Task<Void, Never>] = [:]
    private var laneHoldGenerations: [CaptureSourceTag: Int] = [:]
    /// 译文槽状态：pending / provisional / final / failed；target 只能经 TargetStateValidator 进入。
    @Published public private(set) var currentTargetState: TargetState = .pending
    /// 舞台生命周期（idle/stopped 不渲染“翻译中”占位；历史列表不再参与舞台是否有内容的判断）。
    @Published public var displayState: StageDisplayState = .idle

    /// 设置积压不透明度（SentenceQueue 只算目标值）。
    /// 不在这里用全局 withAnimation：它会把整棵 SwiftUI 树拉进事务，实测一次可阻塞主线程 100–200ms，
    /// 正好卡在队列跨积压阈值时把字幕延迟抬高；这里只改浮层内容的数值，不做全局动画事务。
    public func setBacklogAlpha(_ target: Double) {
        guard abs(target - backlogAlpha) > 0.001 else { return }
        backlogAlpha = target
    }

    /// 显式预览模式判定。
    public var isPreviewing: Bool { previewSample != nil }

    /// 浮层实际显示的内容：预览激活时只展示预览快照（不再出现「实时源文 + 预览译文」混排）。
    public var displayTarget: String {
        previewSample?.target ?? currentTarget
    }
    public var displaySource: String {
        previewSample?.source ?? currentSource
    }
    public var displayPreviousTarget: String {
        previewSample?.previousTarget ?? previousTarget
    }
    public var displayPreviousSource: String {
        previewSample?.previousSource ?? previousSource
    }

    // MARK: 浮层快照推送（阶段 2 起浮层只吃快照）

    /// B-2：纯投影。上一句显示态清空（准入已由 PipelineCoordinator 调用前完成）。
    public func clearPreviousBlock() {
        previousHistoryMark = nil
        previousFullShownAt = 0
        previousUtteranceKey = nil
        previousSource = ""
        previousTarget = ""
        previousOrigin = nil
        previousTargetIsProvisional = false
        previousDegraded = false
        pushOverlayContent()
    }

    /// B-2：纯投影。调用前 source/target 已通过 SubtitleAdmissionService。
    @discardableResult
    public func setPrevious(source: String, target: String, origin: CaptureSourceTag?,
                            historyMark: HistoryMark?, provisional: Bool, degraded: Bool,
                            utteranceKey: UtteranceKey? = nil) -> Bool {
        previousHistoryMark = historyMark
        previousUtteranceKey = utteranceKey
        previousSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
        previousTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
        previousOrigin = origin
        previousTargetIsProvisional = provisional
        previousDegraded = degraded
        previousFullShownAt = 0
        return true
    }

    /// B-2：纯投影。调用前译文已通过准入（迟到补翻/复核换字由上游校验）。
    @discardableResult
    public func setPreviousTarget(_ target: String, provisional: Bool? = nil, degraded: Bool? = nil) -> Bool {
        let clean = target.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty { previousTarget = clean }
        if let provisional { previousTargetIsProvisional = provisional }
        if let degraded { previousDegraded = degraded }
        return true
    }

    /// 把浮层要显示的内容（文本 / 临时态 / 积压透明度）推给浮层。
    /// B-2：纯投影（准入已在所有入口之前统一完成，不再在显示层做二次历史闸门）。
    public func pushOverlayContent() {
        let content: OverlayContent
        if let p = previewSample {
            content = OverlayContent(target: p.target, source: p.source,
                                     targetIsProvisional: false,
                                     backlogAlpha: 1,
                                     previousTarget: p.previousTarget,
                                     previousSource: p.previousSource,
                                     previousProvisional: false,
                                     origin: nil, previousOrigin: nil,
                                     degraded: false, previousDegraded: false)
        } else {
            content = OverlayContent(target: currentTarget,
                                     source: currentSource,
                                     targetIsProvisional: targetIsProvisional,
                                     backlogAlpha: backlogAlpha,
                                     previousTarget: previousTarget,
                                     previousSource: previousSource,
                                     previousProvisional: previousTargetIsProvisional,
                                     origin: currentOrigin,
                                     previousOrigin: previousOrigin,
                                     degraded: currentDegraded,
                                     previousDegraded: previousDegraded)
        }
        overlay.apply(content)
    }

    /// 显示浮层：先把当前内容与样式推齐再显示。
    public func showOverlay() {
        pushOverlayContent()
        overlay.applyStyle(styleStore.style)
        overlay.show()
    }

    public func toggleOverlay() {
        settings.overlayOn.toggle()
    }

    /// 调样式时即时看到效果:铺两句示例字幕,8 秒后自动收起。
    /// 显式预览：即使正在实时翻译也展示预览快照；live 状态保留在后台，预览结束立即恢复。
    public func previewOverlay(seconds: Double = 8) {
        let wasPreviewing = previewSample != nil
        if !wasPreviewing { previewRestoreOverlayOn = settings.overlayOn }
        if !settings.overlayOn { settings.overlayOn = true }
        previewGeneration += 1
        let gen = previewGeneration
        let zhTarget = settings.targetLocale.hasPrefix("zh")
        let zhSource = settings.sourceLocale.hasPrefix("zh")
        previewSample = PreviewSample(
            source: zhSource ? "这是第二句。" : "This is the second sentence.",
            target: zhTarget ? "这是第二句。" : "This is the second sentence.",
            previousSource: zhSource ? "这是第一句。" : "This is the first sentence.",
            previousTarget: zhTarget ? "这是第一句。" : "This is the first sentence.")
        // 用户明确点预览：先让浮层压过设置窗口（以前设置窗口在前台时浮层被压到后面，看起来像点了没反应）。
        overlay.setPreviewing(true)
        if !overlay.isVisible { showOverlay() }
        overlay.applyStyle(styleStore.style)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let self, gen == self.previewGeneration else { return }
            self.finishPreview()
        }
    }

    /// 预览结束事务：先清 previewSample 让 pushOverlayContent 推出最新 live/空快照，
    /// 再通知浮层退出 previewing，最后恢复用户的 overlayOn；顺序反了会让空浮层压在设置窗口上。
    private func finishPreview() {
        previewSample = nil
        overlay.setPreviewing(false)
        overlay.applyStyle(styleStore.style)
        if let wasOn = previewRestoreOverlayOn {
            previewRestoreOverlayOn = nil
            if settings.overlayOn != wasOn { settings.overlayOn = wasOn }
        }
    }

    /// 当前可见文本变化且屏幕句已定稿（处于停留阶段）时，按新内容重排停留；
    /// 单车道走 scheduleHold，双车道走对应车道的 scheduleLaneHold。
    private func rescheduleHoldIfCommitted() {
        guard currentCommitted, !currentSource.isEmpty, !currentTarget.isEmpty else { return }
        if !laneCaptions.isEmpty, let origin = currentOrigin, laneCaptions[origin] != nil {
            scheduleLaneHold(origin: origin)
        } else if laneCaptions.isEmpty {
            scheduleHold()
        }
    }

    /// 供迟到译文 / 复核采纳等路径显式触发（currentTarget didSet 已自动调用，保留此入口给上游语义化调用）。
    public func rescheduleHoldIfNeeded() {
        rescheduleHoldIfCommitted()
    }

    /// 定稿后按「字幕停留」的设定把这一句留在屏幕上,到期才清。
    public func scheduleHold() {
        holdTask?.cancel()
        holdGeneration += 1
        let gen = holdGeneration
        let style = styleStore.style
        let secs = style.holdSeconds(target: currentTarget, source: currentSource)
        let main = style.showTarget ? currentTarget : currentSource
        RuntimeClock.trace(String(format: "hold: 停留 %.2fs mode=%@ chars=%d",
                     secs, style.hold.mode.rawValue, main.count))
        holdTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
            guard let self, !Task.isCancelled, gen == self.holdGeneration else { return }
            RuntimeClock.trace("hold: 到期,清掉当前句")
            self.clearLiveDisplay(clearLanesToo: true)
            self.onResetQueueIDs?()
        }
    }

    // MARK: 双车道（分开识别）统一状态机

    /// 分开识别：送入一条车道的实时句（活事件），更新该车道并成为活跃展示车道。
    public func presentLane(origin: CaptureSourceTag, source: String, target: String, provisional: Bool,
                            degraded: Bool = false, sentenceID: Int? = nil, revision: Int = 0,
                            historyMark: HistoryMark? = nil, utteranceKey: UtteranceKey? = nil,
                            sentenceState: SentenceState? = nil, voicedMs: Int = -1,
                            speechProbability: Double = -1.0) {
        cancelLaneHold(origin)
        let oldCap = laneCaptions[origin]
        let sameSentence = oldCap?.sentenceID == sentenceID && laneUtteranceKeys[origin] == utteranceKey
        var cap = LaneCaption(source: source, target: target, provisional: provisional, degraded: degraded,
                              sentenceID: sentenceID, revision: revision,
                              targetLocale: settings.targetLocale)
        let now = clock.now()
        if let oldCap, sameSentence {
            if provisional {
                cap.fullShownAt = 0
            } else if oldCap.provisional || oldCap.fullShownAt <= 0 {
                cap.fullShownAt = now
            } else {
                cap.fullShownAt = oldCap.fullShownAt
            }
        } else {
            cap.fullShownAt = provisional ? 0 : now
        }
        laneCaptions[origin] = cap
        if let historyMark {
            laneHistoryMarks[origin] = historyMark
        } else if !sameSentence {
            laneHistoryMarks.removeValue(forKey: origin)
        }
        if let utteranceKey {
            laneUtteranceKeys[origin] = utteranceKey
        } else if !sameSentence {
            laneUtteranceKeys.removeValue(forKey: origin)
        }
        if let sentenceState {
            laneSentenceStates[origin] = sentenceState
        } else if !sameSentence {
            laneSentenceStates.removeValue(forKey: origin)
        }
        if voicedMs >= 0 { laneVoicedValues[origin] = voicedMs } else if !sameSentence { laneVoicedValues.removeValue(forKey: origin) }
        if speechProbability >= 0 { laneSpeechProbValues[origin] = speechProbability } else if !sameSentence { laneSpeechProbValues.removeValue(forKey: origin) }
        laneActivityCounter += 1
        laneActivitySeq[origin] = laneActivityCounter
        // 新实时事件到达：该车道重新进入 live（未定稿），按最近活跃切换投影，但不带旧车道的身份。
        currentCommitted = false
        applyLaneProjection(origin: origin)
    }

    /// 兼容旧调用名：等价于 presentLane（内部实时路径已改用语义化入口；保留给旧探针/单测）。
    public func updateLane(origin: CaptureSourceTag, source: String, target: String, provisional: Bool,
                           degraded: Bool = false, sentenceID: Int? = nil, revision: Int = 0,
                           historyMark: HistoryMark? = nil, utteranceKey: UtteranceKey? = nil,
                           sentenceState: SentenceState? = nil, voicedMs: Int = -1,
                           speechProbability: Double = -1.0) {
        presentLane(origin: origin, source: source, target: target, provisional: provisional,
                    degraded: degraded, sentenceID: sentenceID, revision: revision,
                    historyMark: historyMark, utteranceKey: utteranceKey,
                    sentenceState: sentenceState, voicedMs: voicedMs, speechProbability: speechProbability)
    }

    /// 双车道非活跃更新：只改指定车道（翻译返回/定稿回填），绝不切换活跃车道，也绝不把未提供的身份清成 nil。
    /// 若该车道正是当前展示车道则同步 current*（内容变化由 currentTarget.didSet 重排停留）；
    /// 若该车道处于“保留展示/停留”状态则重排它自己的停留计时。
    public func updateLaneCaption(origin: CaptureSourceTag, target: String, provisional: Bool, degraded: Bool,
                                  revision: Int, historyMark: HistoryMark? = nil,
                                  expectedSentenceID: Int? = nil, expectedSource: String? = nil,
                                  failedReason: String? = nil) {
        guard var cap = laneCaptions[origin] else {
            if currentOrigin == origin {
                if let historyMark { currentHistoryMark = historyMark; laneHistoryMarks[origin] = historyMark }
                currentTarget = target
                if targetIsProvisional != provisional { targetIsProvisional = provisional }
                currentDegraded = degraded
            }
            return
        }
        if let eid = expectedSentenceID, cap.sentenceID != eid { return }
        if let es = expectedSource, cap.source != es { return }
        if revision < cap.revision { return }
        let wasProvisional = cap.provisional
        if let failedReason, target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            cap.target = ""
            cap.targetState = .failed(failedReason)
            cap.provisional = provisional
            cap.degraded = degraded
            cap.revision = max(cap.revision, revision)
            cap.fullShownAt = 0
        } else {
            cap.applyTarget(target, source: cap.source, targetLocale: settings.targetLocale,
                            provisional: provisional, degraded: degraded, revision: revision)
            if provisional {
                cap.fullShownAt = 0
            } else if wasProvisional || cap.fullShownAt <= 0 {
                cap.fullShownAt = clock.now()
            }
        }
        laneCaptions[origin] = cap
        if let historyMark { laneHistoryMarks[origin] = historyMark }
        if currentOrigin == origin {
            if let historyMark { currentHistoryMark = historyMark }
            if storedTarget != cap.targetState.text { storedTarget = cap.targetState.text }
            if targetIsProvisional != provisional { targetIsProvisional = provisional }
            currentTargetState = cap.targetState
            currentDegraded = degraded
            fullShownAt = cap.provisional ? 0 : cap.fullShownAt
        }
        if currentOrigin != origin, laneHoldTasks[origin] != nil {
            scheduleLaneHold(origin: origin)
        }
    }

    /// 分开识别：复核采纳原位换字只改该车道字幕，不切换「最近活跃车道」；若它是当前展示车道同步舞台字段。
    public func patchLane(origin: CaptureSourceTag, target: String, provisional: Bool, degraded: Bool, revision: Int) {
        if laneCaptions[origin] != nil {
            updateLaneCaption(origin: origin, target: target, provisional: provisional,
                              degraded: degraded, revision: revision)
        } else if currentOrigin == origin {
            let st = TargetStateValidator.make(source: currentSource, candidate: target,
                                               targetLocale: settings.targetLocale, provisional: provisional)
            currentTargetState = st
            if storedTarget != st.text { storedTarget = st.text }
            if targetIsProvisional != provisional { targetIsProvisional = provisional }
            currentTargetState = st
            currentDegraded = degraded
        }
    }

    /// 分开识别：交出该车道已提交历史的身份（供复核/历史回填精确定位），不改活跃投影。
    public func markLaneCommitted(origin: CaptureSourceTag, historyMark: HistoryMark?, utteranceKey: UtteranceKey?) {
        if let historyMark { laneHistoryMarks[origin] = historyMark }
        if let utteranceKey { laneUtteranceKeys[origin] = utteranceKey }
        if currentOrigin == origin {
            currentHistoryMark = historyMark
            currentUtteranceKey = utteranceKey
            currentCommitted = true
        }
    }

    /// 分开识别：清掉某条车道的当前句。
    /// keepDisplay=true：保留最后一行并启动该车道的停留计时（到期自动消失，不再永久停留）。
    public func clearLane(origin: CaptureSourceTag, keepDisplay: Bool = false) {
        if keepDisplay {
            guard laneCaptions[origin] != nil else { return }
            if currentOrigin == origin { currentCommitted = true }
            scheduleLaneHold(origin: origin)
            return
        }
        cancelLaneHold(origin)
        laneCaptions.removeValue(forKey: origin)
        laneHistoryMarks.removeValue(forKey: origin)
        laneUtteranceKeys.removeValue(forKey: origin)
        laneSentenceStates.removeValue(forKey: origin)
        laneVoicedValues.removeValue(forKey: origin)
        laneSpeechProbValues.removeValue(forKey: origin)
        laneActivitySeq.removeValue(forKey: origin)
        guard currentOrigin == origin else { return }
        currentCommitted = false
        if let other = mostRecentLane() {
            applyLaneProjection(origin: other)
            currentCommitted = laneHoldTasks[other] != nil
        } else {
            clearActiveLaneProjection()
        }
    }

    public func clearLanes() {
        cancelAllLaneHolds()
        laneCaptions.removeAll()
        laneHistoryMarks.removeAll()
        laneUtteranceKeys.removeAll()
        laneSentenceStates.removeAll()
        laneVoicedValues.removeAll()
        laneSpeechProbValues.removeAll()
        laneActivitySeq.removeAll()
        currentCommitted = false
        clearActiveLaneProjection()
    }

    /// 停掉停留计时并清空屏幕（含预览、双车道、上一句与队列身份复位）。
    public func clearOnScreen() {
        holdTask?.cancel(); holdTask = nil
        holdGeneration += 1
        cancelAllLaneHolds()
        laneHistoryMarks.removeAll()
        laneUtteranceKeys.removeAll()
        laneSentenceStates.removeAll()
        laneVoicedValues.removeAll()
        laneSpeechProbValues.removeAll()
        laneActivitySeq.removeAll()
        clearLiveDisplay(clearLanesToo: true)
        previousHistoryMark = nil
        previousUtteranceKey = nil
        previousSource = ""
        previousTarget = ""
        previousOrigin = nil
        previousDegraded = false
        previousTargetIsProvisional = false
        previousFullShownAt = 0
        onResetQueueIDs?()
        onClearOnScreen?()
        // 清屏同时结束显式预览（不能在停止监听后还留着示例字幕）。
        previewGeneration += 1
        let hadPreview = previewSample != nil
        previewSample = nil
        if hadPreview { overlay.setPreviewing(false) }
        if let wasOn = previewRestoreOverlayOn {
            previewRestoreOverlayOn = nil
            if settings.overlayOn != wasOn { settings.overlayOn = wasOn }
        }
        displayState = .stopped
    }

    public func laneTargetState(for origin: CaptureSourceTag) -> TargetState {
        laneCaptions[origin]?.targetState ?? .pending
    }

    // MARK: 内部清屏/投影 helpers

    private func resetLaneIdentityDictionaries() {
        laneHistoryMarks.removeAll()
        laneUtteranceKeys.removeAll()
        laneSentenceStates.removeAll()
        laneVoicedValues.removeAll()
        laneSpeechProbValues.removeAll()
        laneActivitySeq.removeAll()
    }

    /// 清掉所有实时屏显字段（不碰 previous / preview / 回调）。先把 currentCommitted 置 false
    /// 再改 currentTarget，防止 didSet 误排新停留计时。
    private func clearLiveDisplay(clearLanesToo: Bool) {
        holdTask?.cancel(); holdTask = nil
        holdGeneration += 1
        currentCommitted = false
        currentHistoryMark = nil
        currentUtteranceKey = nil
        currentSentenceState = nil
        currentSourceFinal = false
        currentVoicedMs = -1
        currentSpeechProbability = -1.0
        currentSource = ""
        if !storedTarget.isEmpty { storedTarget = "" }
        currentTargetState = .pending
        currentOrigin = nil
        currentDegraded = false
        targetIsProvisional = false
        fullShownAt = 0
        if clearLanesToo {
            cancelAllLaneHolds()
            laneCaptions.removeAll()
            resetLaneIdentityDictionaries()
        }
    }

    private func clearActiveLaneProjection() {
        currentCommitted = false
        currentHistoryMark = nil
        currentUtteranceKey = nil
        currentSentenceState = nil
        currentSourceFinal = false
        currentVoicedMs = -1
        currentSpeechProbability = -1.0
        currentOrigin = nil
        currentSource = ""
        if !storedTarget.isEmpty { storedTarget = "" }
        currentTargetState = .pending
        targetIsProvisional = false
        currentDegraded = false
    }

    private func applyLaneProjection(origin: CaptureSourceTag) {
        guard let cap = laneCaptions[origin] else {
            clearActiveLaneProjection()
            return
        }
        currentOrigin = origin
        currentSource = cap.source
        if storedTarget != cap.targetState.text { storedTarget = cap.targetState.text }
        targetIsProvisional = cap.provisional
        currentTargetState = cap.targetState
        currentDegraded = cap.degraded
        currentHistoryMark = laneHistoryMarks[origin]
        currentUtteranceKey = laneUtteranceKeys[origin]
        currentSentenceState = laneSentenceStates[origin]
        currentVoicedMs = laneVoicedValues[origin] ?? -1
        currentSpeechProbability = laneSpeechProbValues[origin] ?? -1.0
        // targetIsProvisional 的 didSet 会把 fullShownAt 清零/写成 now；车道已有完整上屏时刻时以车道为准。
        fullShownAt = cap.provisional ? 0 : cap.fullShownAt
    }

    private func mostRecentLane() -> CaptureSourceTag? {
        laneCaptions.keys.max { (laneActivitySeq[$0] ?? 0) < (laneActivitySeq[$1] ?? 0) }
    }

    private func scheduleLaneHold(origin: CaptureSourceTag) {
        cancelLaneHold(origin)
        guard let cap = laneCaptions[origin], !cap.source.isEmpty else { return }
        let gen = (laneHoldGenerations[origin] ?? 0) + 1
        laneHoldGenerations[origin] = gen
        let style = styleStore.style
        let secs = style.holdSeconds(target: cap.target, source: cap.source)
        let main = style.showTarget ? cap.target : cap.source
        RuntimeClock.trace(String(format: "hold[%@]: 停留 %.2fs mode=%@ chars=%d",
                                  origin.displayName, secs, style.hold.mode.rawValue, main.count))
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
            guard let self, !Task.isCancelled, self.laneHoldGenerations[origin] == gen else { return }
            self.laneHoldTasks.removeValue(forKey: origin)
            self.laneCaptions.removeValue(forKey: origin)
            self.laneHistoryMarks.removeValue(forKey: origin)
            self.laneUtteranceKeys.removeValue(forKey: origin)
            self.laneSentenceStates.removeValue(forKey: origin)
            self.laneVoicedValues.removeValue(forKey: origin)
            self.laneSpeechProbValues.removeValue(forKey: origin)
            self.laneActivitySeq.removeValue(forKey: origin)
            guard self.currentOrigin == origin else { return }
            RuntimeClock.trace("hold[\(origin.displayName)]: 到期,清掉当前句")
            self.currentCommitted = false
            if let other = self.mostRecentLane() {
                self.applyLaneProjection(origin: other)
                self.currentCommitted = self.laneHoldTasks[other] != nil
            } else {
                self.clearActiveLaneProjection()
            }
        }
        laneHoldTasks[origin] = task
    }

    private func cancelLaneHold(_ origin: CaptureSourceTag) {
        laneHoldTasks[origin]?.cancel()
        laneHoldTasks.removeValue(forKey: origin)
        laneHoldGenerations[origin] = (laneHoldGenerations[origin] ?? 0) + 1
    }

    private func cancelAllLaneHolds() {
        for origin in Array(laneHoldTasks.keys) { cancelLaneHold(origin) }
        laneHoldTasks.removeAll()
    }
}
