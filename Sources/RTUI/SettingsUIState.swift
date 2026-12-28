import Foundation
import RTModel
import SwiftUI
import RTCore
import RTStyle
import RTVerify
import RTPipeline
import RTTranslation

// MARK: - 设置界面状态

/// 独立于视图的状态容器。
/// 本机仅有 Command Line Tools,缺少 SwiftUIMacros 插件,`@State` 不可用,
/// 因此把界面临时状态统一放在 ObservableObject 里,用 @ObservedObject 观察。
@MainActor
public final class SettingsUIState: ObservableObject {
    public init() {}
    @Published public var presetName = ""
    @Published public var appearanceExpanded = false
    @Published public var displayExpanded = false
    @Published public var positionExpanded = false
    @Published public var presetsExpanded = false
    @Published public var speechExpanded = false
    @Published public var modelsExpanded = false
    @Published public var diagnosticsExpanded = false
    /// 通用页「高级」折叠（默认收起：翻译方式 本地/在线 等不常用项）
    @Published public var advancedExpanded = false
    /// 字幕页「位置微调」折叠（格内水平 / 格内垂直；默认收起）
    @Published public var offsetsExpanded = false
    @Published public var installedPacksExpanded = false
    /// 设置窗口上次停留的分段(HIG: 重新打开时回到最近看过的一页)。
    @Published public var settingsPane: SettingsPane = SettingsUIState.initialPane() {
        didSet {
            guard oldValue != settingsPane else { return }
            UserDefaults.standard.set(settingsPane.rawValue, forKey: "settingsPane")
        }
    }

    public static func initialPane() -> SettingsPane {
        if let raw = UserDefaults.standard.string(forKey: "settingsPane"),
           let p = SettingsPane(rawValue: raw) {
            return p
        }
        return .general
    }

}
