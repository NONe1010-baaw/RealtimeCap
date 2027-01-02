import Foundation

// MARK: - 跨模块端口协议与只读快照（阶段 4 从 RTUI/SubtitleOverlay 下沉 RTModel）

/// 浮层要显示的全部内容（文本 / 临时态 / 积压透明度）。
/// 样式由 `applyStyle(_:)` 单独下发；浮层只吃这份只读值，不再持有/读取主模型。
public struct OverlayContent: Equatable {
    public init(target: String = "", source: String = "", targetIsProvisional: Bool = false, backlogAlpha: Double = 1,
                previousTarget: String = "", previousSource: String = "", previousProvisional: Bool = false,
                origin: CaptureSourceTag? = nil, previousOrigin: CaptureSourceTag? = nil,
                degraded: Bool = false, previousDegraded: Bool = false,
                utteranceKey: UtteranceKey? = nil, previousUtteranceKey: UtteranceKey? = nil) {
        self.target = target; self.source = source; self.targetIsProvisional = targetIsProvisional; self.backlogAlpha = backlogAlpha
        self.previousTarget = previousTarget; self.previousSource = previousSource
        self.previousProvisional = previousProvisional
        self.origin = origin; self.previousOrigin = previousOrigin
        self.degraded = degraded; self.previousDegraded = previousDegraded
        self.utteranceKey = utteranceKey; self.previousUtteranceKey = previousUtteranceKey
    }
    /// Live reading segments can share the same acoustic utterance.
    /// Pending source lines stay separate from translated pairs. Never sent to history or speech.
    public struct PendingSource: Equatable, Identifiable {
        public let id: Int
        public let source: String
        public let origin: CaptureSourceTag?
        public init(id: Int, source: String, origin: CaptureSourceTag?) {
            self.id = id
            self.source = source
            self.origin = origin
        }
        public var label: String { "› " + (origin.map { $0.displayName + "  " } ?? "") + source }
    }
    public var pendingSources: [PendingSource] = []
    public var readingID: Int?
    public var previousReadingID: Int?
    public var utteranceKey: UtteranceKey?
    public var previousUtteranceKey: UtteranceKey?
    public var target: String = ""
    public var source: String = ""
    public var targetIsProvisional: Bool = false
    public var backlogAlpha: Double = 1
    /// 上一句（屏幕上方老块）的文字快照。补翻/复核回填后由宿主更新，浮层据此原地改字并重新计可读时间。
    public var previousTarget: String = ""
    public var previousSource: String = ""
    public var previousProvisional: Bool = false
    /// 分开识别模式的来源标签；单源/合并恒为 nil（不影响旧渲染）。
    public var origin: CaptureSourceTag? = nil
    public var previousOrigin: CaptureSourceTag? = nil
    /// 过程验证定稿降级标记（F6：字幕块画很小的「降级」标签；默认 false 不影响旧渲染）
    public var degraded: Bool = false
    public var previousDegraded: Bool = false
}

/// 时钟端口：让状态机与单测脱离真实时间。默认实现 `RuntimeClockSource` 仍走 `RuntimeClock.now()` 的进程启动基准。
@MainActor
public protocol Clock: AnyObject {
    func now() -> Double
}
