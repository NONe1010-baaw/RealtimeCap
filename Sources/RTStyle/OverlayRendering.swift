import Foundation
import RTModel

// MARK: - 浮层渲染端口（阶段 4 从 RTModel 挪到 RTStyle：签名引用 SubtitleStyle，只能同模块或向下依赖）

/// 浮层渲染端口：只吃快照，不认识主模型。
@MainActor
public protocol OverlayRendering: AnyObject {
    var isVisible: Bool { get }
    func show()
    func hide()
    func setSettingsVisible(_ visible: Bool)
    /// 显式预览（「预览浮层 / 预览字幕样式」）：期间即使设置窗口在前台也要压到最上层，结束恢复让位。
    func setPreviewing(_ active: Bool)
    func apply(_ content: OverlayContent)          // 文本 / 临时态 / 积压透明度
    func applyStyle(_ style: SubtitleStyle)        // 样式变化
    func beginReplaceBlock(shownFor: Double)       // 换块动画开始
    var onPositionEdited: ((Double, Double) -> Void)? { get set }    // 拖拽写回坐标（格内 0…1）
    var onPositionEditEnded: (() -> Void)? { get set }               // 拖拽结束 → 立即落盘
}
