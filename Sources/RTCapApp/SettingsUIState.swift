import Foundation
import SwiftUI

// MARK: - 设置界面状态

/// 翻译走哪条路。用户可选的只有两种,不给"自动"——
/// 自动意味着有一条看不见的降级链,用户以为在用本地、实际每句都上传。
enum TranslationMode: String, CaseIterable, Identifiable {
    case local
    case online

    var id: String { rawValue }
    var label: String { self == .local ? "本地" : "在线" }
    var blurb: String {
        switch self {
        case .local: return "使用端侧模型,不联网。延迟最低,内容不离开本机;需预先下载语言包。"
        case .online: return "使用网络接口,无需下载语言包。需要联网,原文与译文会离开本机。"
        }
    }
}

/// 设置窗口顶部分段的分组(对应 HIG「settings window 的 toolbar 切换 pane」)。
/// 顺序就是分段控件的从左到右。
/// 设置窗口的 4 个页签（2026-12-27 设置精简：语音并入「通用」；页签是自绘纯文字，不用系统玻璃分段）。
enum SettingsPane: String, CaseIterable, Identifiable {
    case general
    case subtitles
    case models
    /// 「验证」= 体验验证（检查识别→断句→端点→递进翻译→定稿翻译，给正常/注意/异常 + 人话建议）
    case verify

    var id: String { rawValue }
    var label: String {
        switch self {
        case .general: return "通用"
        case .subtitles: return "字幕"
        case .models: return "模型"
        case .verify: return "验证"
        }
    }
    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .subtitles: return "captions.bubble"
        case .models: return "shippingbox"
        case .verify: return "checkmark.seal"
        }
    }
}

/// 独立于视图的状态容器。
/// 本机仅有 Command Line Tools,缺少 SwiftUIMacros 插件,`@State` 不可用,
/// 因此把界面临时状态统一放在 ObservableObject 里,用 @ObservedObject 观察。
@MainActor
final class SettingsUIState: ObservableObject {
    @Published var presetName = ""
    @Published var appearanceExpanded = false
    @Published var displayExpanded = false
    @Published var positionExpanded = false
    @Published var presetsExpanded = false
    @Published var speechExpanded = false
    @Published var modelsExpanded = false
    @Published var diagnosticsExpanded = false
    /// 通用页「高级」折叠（默认收起：翻译方式 本地/在线 等不常用项）
    @Published var advancedExpanded = false
    /// 字幕页「位置微调」折叠（格内水平 / 格内垂直；默认收起）
    @Published var offsetsExpanded = false
    @Published var installedPacksExpanded = false
    /// 设置窗口上次停留的分段(HIG: 重新打开时回到最近看过的一页)。
    @Published var settingsPane: SettingsPane = SettingsUIState.initialPane() {
        didSet {
            guard oldValue != settingsPane else { return }
            UserDefaults.standard.set(settingsPane.rawValue, forKey: "settingsPane")
        }
    }

    static func initialPane() -> SettingsPane {
        if let raw = UserDefaults.standard.string(forKey: "settingsPane"),
           let p = SettingsPane(rawValue: raw) {
            return p
        }
        return .general
    }

}
