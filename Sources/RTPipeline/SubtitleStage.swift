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
// 原 AppModel 的 current*/previous*/targetIsProvisional/currentAsrMs/currentMtMs/
// previewSample/backlogAlpha/fullShownAt/holdTask/holdGeneration/cueStartedAt/
// progressiveLatencyMs/progressiveRecorded/currentCommitted/endpointWaitLogged/endpointLongLogged
// 以及 display*/pushOverlayContent/showOverlay/toggleOverlay/previewOverlay/scheduleHold/clearOnScreen 原样搬出。

@MainActor
public final class SubtitleStage: ObservableObject {

    public let settings: SettingsStore
    public let styleStore: StyleStore
    public let overlay: OverlayRendering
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
    @Published public var currentSource = "" { didSet { pushOverlayContent() } }
    @Published public var currentTarget = "" { didSet { pushOverlayContent() } }
    /// 被新句「顶上去」的上一句。只保留一层。
    @Published public var previousSource = "" { didSet { pushOverlayContent() } }
    /// 当前译文是否为"投机"结果(尚未定稿)。
    @Published public var targetIsProvisional = false {
        didSet {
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
    public var previousTargetIsProvisional = false { didSet { pushOverlayContent() } }
    /// 浮层读上一句（老块）的灰色状态：老句上移后补翻回来变白 → 原地换色（syncOldWithModel）。
    public var previousProvisionalForOverlay: Bool { previousTargetIsProvisional }
    @Published public var currentAsrMs: Double = 0
    @Published public var currentMtMs: Double = 0

    @Published public var previewSample: PreviewSample?

    /// 当前这句是否已经记进历史(定稿)。
    public var currentCommitted = false
    /// 「这一句的完整文字上屏」的时刻（now() 基准，0 = 还没有）。
    public var fullShownAt: Double = 0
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

    /// 设置积压不透明度（动画由这里统一处理；SentenceQueue 只算目标值）。
    public func setBacklogAlpha(_ target: Double) {
        guard abs(target - backlogAlpha) > 0.001 else { return }
        withAnimation(.easeInOut(duration: 0.2)) { backlogAlpha = target }
    }

    /// 浮层实际显示的内容:预览只在没有实时文本时接管。
    public var displayTarget: String {
        currentTarget.isEmpty ? (previewSample?.target ?? "") : currentTarget
    }
    public var displaySource: String {
        currentSource.isEmpty ? (previewSample?.source ?? "") : currentSource
    }
    /// 上一句只在没有预览样本时显示:调样式时不该混进一句真实的旧台词。
    public var displayPreviousTarget: String {
        previewSample.map { $0.previousTarget } ?? previousTarget
    }
    public var displayPreviousSource: String {
        previewSample.map { $0.previousSource } ?? previousSource
    }

    // MARK: 浮层快照推送（阶段 2 起浮层只吃快照）

    /// 把浮层要显示的内容（文本 / 临时态 / 积压透明度）推给浮层。
    public func pushOverlayContent() {
        overlay.apply(OverlayContent(target: displayTarget,
                                     source: displaySource,
                                     targetIsProvisional: targetIsProvisional,
                                     backlogAlpha: backlogAlpha,
                                     previousTarget: displayPreviousTarget,
                                     previousSource: displayPreviousSource,
                                     previousProvisional: previousTargetIsProvisional))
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
    /// 若此时正在翻译,预览不生效(实时文本优先)。
    public func previewOverlay(seconds: Double = 8) {
        if !settings.overlayOn { settings.overlayOn = true }
        let zhTarget = settings.targetLocale.hasPrefix("zh")
        let zhSource = settings.sourceLocale.hasPrefix("zh")
        previewSample = PreviewSample(
            source: zhSource ? "这是第二句。" : "This is the second sentence.",
            target: zhTarget ? "这是第二句。" : "This is the second sentence.",
            previousSource: zhSource ? "这是第一句。" : "This is the first sentence.",
            previousTarget: zhTarget ? "这是第一句。" : "This is the first sentence.")
        pushOverlayContent()
        if !overlay.isVisible { showOverlay() }
        overlay.applyStyle(styleStore.style)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let self else { return }
            self.previewSample = nil
            self.pushOverlayContent()
            self.overlay.applyStyle(self.styleStore.style)
        }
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
            self.currentSource = ""
            self.currentTarget = ""
            self.previousSource = ""
            self.previousTarget = ""
            self.previousTargetIsProvisional = false
            self.currentCommitted = false
            self.fullShownAt = 0
            self.onResetQueueIDs?()
        }
    }

    /// 停掉停留计时并清空屏幕。
    public func clearOnScreen() {
        holdTask?.cancel(); holdTask = nil
        holdGeneration += 1
        currentSource = ""
        currentTarget = ""
        previousSource = ""
        previousTarget = ""
        previousTargetIsProvisional = false
        targetIsProvisional = false
        fullShownAt = 0
        currentCommitted = false
        onResetQueueIDs?()
        onClearOnScreen?()
    }
}