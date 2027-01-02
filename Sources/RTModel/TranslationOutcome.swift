import Foundation

// MARK: - B-4 翻译结果与验证策略（规则/复核/翻译统一编排的领域模型）

/// 译文来源与质量状态：单车道 / 双车道 / 补翻都返回同一种结果，便于统一统计验证前后率。
public enum TranslationRouteKind: String, Equatable, Sendable {
    case transformer      // 主 Transformer 模型产出
    case machineFallback  // 兜底机翻
    case sourceFallback   // 无法翻译，退回原文占位（必须标 degraded）
}

/// 翻译契约状态：不再用「长度比例」否决译文，结果状态由流程契约显式给出。
public enum TranslationOutcomeStatus: String, Equatable, Sendable {
    case translated        // 有可用译文（可能带 suspiciousShort 诊断标记）
    case empty             // 空译文
    case requestFailed     // 翻译请求抛错/超时
    case ruleRejected      // 规则层拒绝（且未找到可上屏结果）
    case verifierRejected  // 校验器拒绝，保留最好结果并标 degraded
    case cacheHit          // 缓存命中（不重复请求）
    case degraded          // 降级结果
    case sourcePlaceholder // 退回原文占位（不是译文）
}

public struct TranslationOutcome: Equatable, Sendable {
    /// 最终文本（失败时可能为原文占位；调用方据 status/degraded 标记显示）
    public var text: String
    public var elapsed: Double
    /// 来源：Transformer / 兜底机翻 / 原文占位
    public var route: TranslationRouteKind
    /// 是否通过契约校验（verifyFinalTranslation == ok）；未启用验证时按非空且非原文算 true
    public var valid: Bool
    /// 是否降级（保留原文或未修正结果）
    public var degraded: Bool
    /// 规则层是否曾标出问题（复核触发依据）
    public var flagged: Bool
    /// 是否规则当场修正（如重复折叠）
    public var fixedByRule: Bool
    /// 是否先走普通 prompt 重试过一次（空译文场景）
    public var normalRetryUsed: Bool
    /// 是否走了严格提示词/绕过缓存重译
    public var strictRetryUsed: Bool
    /// 是否使用了兜底机翻
    public var fallbackMachineUsed: Bool
    /// 说明（日志/展示用）
    public var note: String
    /// 流程契约状态（空/请求失败/规则拒绝/校验器拒绝/缓存/降级等）
    public var status: TranslationOutcomeStatus
    /// 状态原因（日志/诊断用，不参与展示否决）
    public var reason: String
    /// 长度启发式只作为复核/诊断标记，绝不允许否决译文或触发重复翻译
    public var suspiciousShort: Bool

    public init(text: String, elapsed: Double = 0, route: TranslationRouteKind = .transformer,
                valid: Bool = false, degraded: Bool = false, flagged: Bool = false,
                fixedByRule: Bool = false, normalRetryUsed: Bool = false,
                strictRetryUsed: Bool = false, fallbackMachineUsed: Bool = false,
                note: String = "", status: TranslationOutcomeStatus? = nil,
                reason: String = "", suspiciousShort: Bool = false) {
        self.text = text
        self.elapsed = elapsed
        self.route = route
        self.valid = valid
        self.degraded = degraded
        self.flagged = flagged
        self.fixedByRule = fixedByRule
        self.normalRetryUsed = normalRetryUsed
        self.strictRetryUsed = strictRetryUsed
        self.fallbackMachineUsed = fallbackMachineUsed
        self.note = note
        if let status {
            self.status = status
        } else if degraded || route == .sourceFallback {
            self.status = route == .sourceFallback ? .sourcePlaceholder : .verifierRejected
        } else if valid {
            self.status = .translated
        } else {
            self.status = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .empty : .verifierRejected
        }
        self.reason = reason
        self.suspiciousShort = suspiciousShort
    }

    /// 是否有可展示的文本：非空且不是请求失败/纯原文占位。
    /// 降级但保留「最好结果」仍可展示（界面用 degraded 标记提示）。
    public var isDisplayable: Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        switch status {
        case .empty, .requestFailed, .ruleRejected, .sourcePlaceholder:
            return false
        case .translated, .verifierRejected, .cacheHit, .degraded:
            return true
        }
    }

    public static func requestFailed(reason: String, elapsed: Double = 0) -> TranslationOutcome {
        TranslationOutcome(text: "", elapsed: elapsed, route: .transformer,
                           valid: false, degraded: false, flagged: false,
                           status: .requestFailed, reason: reason)
    }
}

/// 定稿翻译校验/修正策略（集中阈值与重试顺序，单/双车道共用）。
public struct VerificationPolicy: Equatable, Sendable {
    /// 空译文先普通 prompt 重试一次，再 strict 重译（避免一上来严格提示词/绕过缓存）
    public var normalRetryForEmptyFirst: Bool
    /// 最多严格重译次数
    public var maxStrictRetries: Int
    /// 兜底机翻禁止词（命中视为不可上屏，标 degraded）
    public var machineFallbackForbiddenSubstrings: [String]
    /// 兜底机翻结果与原文相同时不当作译文
    public var rejectMachineFallbackSameAsSource: Bool
    /// 关闭总开关时完全按原流程直出
    public var enabled: Bool
    /// 复核是否使用大模型决定超时（ReviewModelService 按选择提供）
    public var reviewUsesBigModel: Bool

    public init(enabled: Bool = true,
                normalRetryForEmptyFirst: Bool = true,
                maxStrictRetries: Int = 1,
                machineFallbackForbiddenSubstrings: [String] = ["无法翻译", "翻译失败", "抱歉，我", "作为AI", "作为一个AI", "原文：", "译文："],
                rejectMachineFallbackSameAsSource: Bool = true,
                reviewUsesBigModel: Bool = false) {
        self.enabled = enabled
        self.normalRetryForEmptyFirst = normalRetryForEmptyFirst
        self.maxStrictRetries = max(0, maxStrictRetries)
        self.machineFallbackForbiddenSubstrings = machineFallbackForbiddenSubstrings
        self.rejectMachineFallbackSameAsSource = rejectMachineFallbackSameAsSource
        self.reviewUsesBigModel = reviewUsesBigModel
    }

    public func machineFallbackIsUsable(source: String, candidate: String) -> Bool {
        let c = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty else { return false }
        if rejectMachineFallbackSameAsSource,
           normalized(c) == normalized(source), !PersonalNames.inSource(source).onlyNames { return false }
        for bad in machineFallbackForbiddenSubstrings where c.contains(bad) { return false }
        return true
    }

    private func normalized(_ s: String) -> String {
        s.lowercased().unicodeScalars.filter {
            !CharacterSet.punctuationCharacters.contains($0)
                && !CharacterSet.whitespacesAndNewlines.contains($0)
        }.map(String.init).joined()
    }

    public static let `default` = VerificationPolicy()
}
