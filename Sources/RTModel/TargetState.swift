import Foundation

/// 译文槽的显式状态：把“还没翻译好 / 正式译文 / 翻译失败”从裸 String 中独立出来。
/// 任何展示、历史、日志只允许读取 `.displayableText`；原文永远不会伪装成译文。
public enum TargetState: Equatable, Sendable {
    case pending
    case provisional(String)
    case final(String, verified: Bool)
    case failed(String)

    public var displayableText: String? {
        switch self {
        case .provisional(let text), .final(let text, _):
            return text
        case .pending, .failed:
            return nil
        }
    }

    public var text: String { displayableText ?? "" }

    public var isDisplayable: Bool { displayableText != nil }

    public var isPending: Bool {
        if case .pending = self { return true }
        return false
    }

    public var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }

    public var verified: Bool {
        if case .final(_, let verified) = self { return verified }
        return false
    }

    public var failureReason: String? {
        if case .failed(let reason) = self { return reason }
        return nil
    }
}

/// 纯值构造器：所有进入译文槽的文本必须通过 `TranslationText.languageViolation`。
/// 任何调用方都无法把原文、空串、夹杂原文语言的字符串写成可显示译文。
public enum TargetStateValidator {
    public static func make(source: String, candidate: String, targetLocale: String,
                            provisional: Bool, verified: Bool = false) -> TargetState {
        let clean = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty { return .pending }
        if let why = TranslationText.languageViolation(source: source, target: clean, targetLocale: targetLocale) {
            return .failed(why)
        }
        return provisional ? .provisional(clean) : .final(clean, verified: verified)
    }

    public static func evaluate(source: String, candidate: String, targetLocale: String) -> String? {
        let clean = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty { return "译文为空" }
        return TranslationText.languageViolation(source: source, target: clean, targetLocale: targetLocale)
    }
}
/// 字幕舞台生命周期：视图只按这个状态决定是否显示“翻译中/翻译失败”占位。
public enum StageDisplayState: String, Equatable, Sendable {
    case idle
    case live
    case paused
    case stopped
}

/// R2-4：复核决策显式状态。任何 final 译文在复核开启时都应伴随非 `.notRun` 的决策；
/// 低于 4B/同模型自审或复核失败时保留原译并明确记录 `.unsure`，不假装通过。
public enum ReviewDecision: Equatable, Sendable {
    case notRun
    case passed
    case fixed(String)
    case unsure(String)
    case rejected(String)

    public var isPassed: Bool {
        if case .passed = self { return true }
        return false
    }

    public var label: String {
        switch self {
        case .notRun: return "未复核"
        case .passed: return "复核通过"
        case .fixed: return "复核已修正"
        case .unsure(let why): return "复核存疑：\(why)"
        case .rejected(let why): return "复核修正未采纳：\(why)"
        }
    }
}
