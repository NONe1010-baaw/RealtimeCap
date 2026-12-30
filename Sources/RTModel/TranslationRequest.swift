import Foundation

// MARK: - 翻译请求契约（根因修复：上下文、模型角色、优先级、预算、截止时间进入接口）

/// 推理作业优先级：定稿必须能抢在旧预览前面；复核最低，只能填翻译空闲。
public enum TranslationPriority: Int, Comparable, Sendable {
    case review = 0
    case preview = 1
    case final = 2

    public static func < (lhs: TranslationPriority, rhs: TranslationPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// 发送给翻译引擎的结构化请求（不再只传一个孤立字符串）。
public struct TranslationRequest: Equatable, Sendable {
    /// 待翻译原文。
    public var text: String
    /// 源语言标识（如 en-US / zh-CN / zh-Hans），用于请求契约与诊断。
    public var sourceLocale: String
    /// 目标语言标识（如 zh-Hans / en / ja）。
    public var targetLocale: String
    /// 最近已定稿的上下文（有界；仅参考，不得翻译进输出；为空表示无上下文）。
    public var context: String
    /// 模型角色：定稿优先于预览。
    public var priority: TranslationPriority
    /// 显式 token 上限；nil 表示由执行器按源文长度动态计算。
    public var maxTokens: Int?
    /// 截止时间（秒，从请求创建起算）；超时后结果不得写入状态。nil 表示不限制。
    public var deadlineSeconds: Double?

    public init(text: String, sourceLocale: String = "", targetLocale: String = "zh-Hans",
                context: String = "", priority: TranslationPriority = .preview,
                maxTokens: Int? = nil, deadlineSeconds: Double? = nil) {
        self.text = text
        self.sourceLocale = sourceLocale
        self.targetLocale = targetLocale
        self.context = context
        self.priority = priority
        self.maxTokens = maxTokens
        self.deadlineSeconds = deadlineSeconds
    }
}