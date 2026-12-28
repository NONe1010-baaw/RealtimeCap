import Foundation

/// B-5：在线翻译数据出口同意状态。
/// 首次使用在线兜底前必须明示「识别文本将发送到第三方服务（腾讯 / 有道 / MyMemory）」并由用户选择；
/// 未同意前 RemoteTranslator 不发送任何网络请求（含探活）。
public enum OnlineTranslationConsent {

    public enum Status: String, Sendable {
        case undecided
        case granted
        case denied
    }

    public static let key = "onlineTranslationConsentGranted"

    public static var status: Status {
        guard let obj = UserDefaults.standard.object(forKey: key) else { return .undecided }
        if let b = obj as? Bool { return b ? .granted : .denied }
        if let n = obj as? NSNumber { return n.boolValue ? .granted : .denied }
        return .undecided
    }

    public static var isGranted: Bool { status == .granted }
    public static var hasDecided: Bool { status != .undecided }

    public static func grant() {
        UserDefaults.standard.set(true, forKey: key)
    }

    public static func deny() {
        UserDefaults.standard.set(false, forKey: key)
    }

    public static func reset() {
        UserDefaults.standard.removeObject(forKey: key)
    }

    /// 单测用隔离默认域。
    public static func status(in defaults: UserDefaults) -> Status {
        guard let obj = defaults.object(forKey: key) else { return .undecided }
        if let b = obj as? Bool { return b ? .granted : .denied }
        if let n = obj as? NSNumber { return n.boolValue ? .granted : .denied }
        return .undecided
    }
}
