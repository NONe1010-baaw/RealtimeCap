import Foundation

// MARK: - 跨模块端口协议与只读快照（阶段 4 从 RTUI/SubtitleOverlay 下沉 RTModel）

/// 浮层要显示的全部内容（文本 / 临时态 / 积压透明度）。
/// 样式由 `applyStyle(_:)` 单独下发；浮层只吃这份只读值，不再持有/读取主模型。
public struct OverlayContent: Equatable {
    public init(target: String = "", source: String = "", targetIsProvisional: Bool = false, backlogAlpha: Double = 1) {
        self.target = target; self.source = source; self.targetIsProvisional = targetIsProvisional; self.backlogAlpha = backlogAlpha
    }
    public var target: String = ""
    public var source: String = ""
    public var targetIsProvisional: Bool = false
    public var backlogAlpha: Double = 1
}

/// 时钟端口：让状态机与单测脱离真实时间。默认实现 `RuntimeClockSource` 仍走 `RuntimeClock.now()` 的进程启动基准。
@MainActor
public protocol Clock: AnyObject {
    func now() -> Double
}
