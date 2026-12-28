import Foundation

// MARK: - 设置相关枚举（阶段 4 从 SettingsUIState 下沉 RTModel）

/// 翻译走哪条路。用户可选的只有两种,不给"自动"——
/// 自动意味着有一条看不见的降级链,用户以为在用本地、实际每句都上传。
public enum TranslationMode: String, CaseIterable, Identifiable {
    case local
    case online

    public var id: String { rawValue }
    public var label: String { self == .local ? "本地" : "在线" }
    public var blurb: String {
        switch self {
        case .local: return "使用端侧模型,不联网。延迟最低,内容不离开本机;需预先下载语言包。"
        case .online: return "使用网络接口,无需下载语言包。需要联网,原文与译文会离开本机。"
        }
    }
}

/// 设置窗口顶部分段的分组(对应 HIG「settings window 的 toolbar 切换 pane」)。
/// 顺序就是分段控件的从左到右。
/// 设置窗口的 4 个页签（2026-12-27 设置精简：语音并入「通用」；页签是自绘纯文字，不用系统玻璃分段）。
public enum SettingsPane: String, CaseIterable, Identifiable {
    case general
    case subtitles
    case models
    /// 「验证」= 体验验证（检查识别→断句→端点→递进翻译→定稿翻译，给正常/注意/异常 + 人话建议）
    case verify

    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .general: return "通用"
        case .subtitles: return "字幕"
        case .models: return "模型"
        case .verify: return "验证"
        }
    }
    public var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .subtitles: return "captions.bubble"
        case .models: return "shippingbox"
        case .verify: return "checkmark.seal"
        }
    }
}
