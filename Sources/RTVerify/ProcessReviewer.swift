import Foundation
import RTCore
import RTModel
import RTASR
import RTTranslation

/// 档位只决定哪些句子需要复核、最多检查多少句。所有修正共用同一采纳校验。
public enum ProcessReviewLevel: String, CaseIterable, Sendable {
    case high, medium, low

    public var label: String {
        switch self {
        case .high: return "高"
        case .medium: return "中"
        case .low: return "低"
        }
    }

    public var help: String {
        switch self {
        case .high: return "所有定稿都会复核；长句、专名、疑点句优先排队"
        case .medium: return "所有定稿都会复核；疑点和短句优先排队"
        case .low: return "所有定稿都会复核；只优先明确异常句"
        }
    }

    public var budgetRatio: Double { self == .high ? 0.5 : 0.25 }
}

// 过程验证第二层：Transformer 复核（2026-12-28；方案《过程验证-Transformer复核方案.md》§11–§15，v2 已确认口径）
//
// 定位：第一层规则（ProcessVerifier.swift）定稿后「有疑点」的译文，异步交给 LocalLLMTranslator.review：
// 本机有 4B 时优先用独立 4B llama-server（8089，不与 0.8B 翻译抢槽）；没有 4B 才退回当前翻译模型。
//   · 没问题 → 模型只回 OK → 什么都不改；
//   · 有修改 → 回复一条完整修正译文 → 二次校验（规则）通过才原位换字（不重淡入、不动计时）；
//   · 任何失败（未就绪 / 超时 / 翻译忙 / 回复不可用 / 校验未过）→ 放弃并记一条日志，屏幕原样不动。
//
// 硬约束：
//   · 不占 LLMGate、不走翻译缓存 / 单飞，不计 transformerLatencyMs / lastRoute / mtSwitch —— 绝不拖慢翻译；
//   · 只有与翻译共用同一个 llama-server 时，翻译请求开始才取消在途复核；独立 4B 时互不抢占，新句最多排队 1 条；
//   · 只要翻译没走 Transformer（fallback_only / auto_fallback 已切兜底 / 模拟延迟 RTCAP_SIM_TRANSFORMER_MS>0）
//     或总开关 / 二级开关（processReviewEnabled）关掉 → 整层不触发；
//   · 只写当前句 / 上一句 / 双车道字幕 / cues / SubtitleLog，不碰识别、翻译、切句、hold 计时。
//
// 数值口径（方案 §14 默认值；要调整只改这里的 static let，并同步方案文档）：
//   · 低档检查明确异常；中档加查低置信和短句；高档再加长句和专名。
//   · 滑动窗口每 4 句中、低档最多 1 条，高档最多 2 条；请求过期后不再发送/采纳。
//   · 空档等待 ≤0.5s（50ms 轮询）；复核超时：0.8B 1.5s / 4B 25s（首次拉起服务端 35s）；同时在途 ≤1 + 最多 1 条待复核排队。
//   · 修正采纳校验：非空、≠原译文、非解释、长度比 0.5–2.0、ProcessVerifier.verifyFinalTranslation == .ok。

@MainActor
public final class ProcessReviewer {

    public init() {}

    // MARK: 阈值（方案 §14 默认口径）

    public static let longSourceChars = 32
    public static let longSourceWords = 12
    public static let sampleEvery = 5
    public static let idleWaitLimit = 0.5
    public static let idlePollInterval = 0.05
    public static let timeoutSmall = 3.0
    /// 4B 独立复核给足时间（含首次按需拉起服务端加载权重约 11s；F1）
    public static let timeoutBig = 25.0
    /// 首次 4B 复核（服务端可能冷启动加载权重）额外给足到 35s
    public static let timeoutBigFirst = 35.0
    public static let adoptMinRatio = 0.5
    public static let adoptMaxRatio = 2.0
    /// P1-2：复核请求有效期（默认 8s；过期未发/未回的结果一律丢弃）。
    public static let requestTTL: Double = 8.0

    // MARK: 数据

    /// 一条待复核的定稿译文。index 从 1 起（定稿句序号）。
    /// P1-2：带目标语言、低置信标记、创建时间与截止时间；句子离开屏幕/历史或超时一律丢弃。
    public struct Request: Sendable {
        public let source: String
        public let translation: String
        public let sentenceID: Int?
        public let revision: Int?
        public let ruleFlagged: Bool
        public let index: Int
        public let targetLocale: String
        public let lowConfidence: Bool
        public let level: ProcessReviewLevel
        public let createdAt: Double
        public let deadline: Double?
        /// 翻译时的最近对话上下文（仅参考，用于消解代词/专名；不得出现在输出中）。
        public let context: String
        /// 极短句双译一致性的第二译文（直译提示；仅作对照证据，不直接上屏）。
        public let alternate: String?
        /// 两份译文差异超阈值或第二译文违反语言合同时为 true（复核优先裁决）。
        public let alternateConflict: Bool
        /// 阶段3根因修复：定稿译文一律进入顺序复核队列，不再被 25% 固定预算或“无风险”预筛丢掉。
        public let forceReview: Bool

        public init(source: String, translation: String, sentenceID: Int?, revision: Int?, ruleFlagged: Bool, index: Int,
                    targetLocale: String = "zh-Hans", lowConfidence: Bool = false,
                    createdAt: Double = 0, deadline: Double? = nil, context: String = "",
                    alternate: String? = nil, alternateConflict: Bool = false,
                    level: ProcessReviewLevel = .medium, forceReview: Bool = false) {
            self.source = source; self.translation = translation; self.sentenceID = sentenceID
            self.revision = revision; self.ruleFlagged = ruleFlagged; self.index = index
            self.targetLocale = targetLocale; self.lowConfidence = lowConfidence
            self.level = level
            self.createdAt = createdAt; self.deadline = deadline; self.context = context
            self.alternate = alternate; self.alternateConflict = alternateConflict
            self.forceReview = forceReview
        }

        /// 生成带创建时间/截止时间的副本（调用方未显式给 deadline 时按 TTL 计算）。
        public func stamped(now: Double, ttl: Double) -> Request {
            Request(source: source, translation: translation, sentenceID: sentenceID, revision: revision,
                    ruleFlagged: ruleFlagged, index: index, targetLocale: targetLocale,
                    lowConfidence: lowConfidence, createdAt: now, deadline: deadline ?? (now + ttl),
                    context: context, alternate: alternate, alternateConflict: alternateConflict,
                    level: level, forceReview: forceReview)
        }

        /// 复核真正开始执行后的有效截止时间（4B 冷启动/排队不能用 TTL 把执行本身掐断）。
        public func withDeadline(_ newDeadline: Double) -> Request {
            Request(source: source, translation: translation, sentenceID: sentenceID, revision: revision,
                    ruleFlagged: ruleFlagged, index: index, targetLocale: targetLocale,
                    lowConfidence: lowConfidence, createdAt: createdAt, deadline: newDeadline,
                    context: context, alternate: alternate, alternateConflict: alternateConflict,
                    level: level, forceReview: forceReview)
        }
    }

    /// 风险类型（确定性列表；任何一类命中才送复核）。
    public enum RiskKind: String, CaseIterable, Sendable {
        case ruleFlagged = "rule-flagged"
        case lowConfidence = "low-confidence"
        case numberMissing = "number-missing"
        case languageMismatch = "language-mismatch"
        case abnormalLength = "abnormal-length"
        case repeatedPattern = "repeated-pattern"
        /// 短问句/口语问答的语义风险（例如 "Do I?" → "是的。" 表面字数/语言都合法但答错）。
        case dialogueMismatch = "dialogue-mismatch"
        /// 短句/口语短句：模型最容易在习语、否定、反问上出错（如 "No way." → "这真是一句。"）。
        case shortUtterance = "short-utterance"
        case longSentence = "long-sentence"
        case properNoun = "proper-noun"
        /// 极短句双译（口语意译 vs 忠实直译）差异超阈值或第二译文语言合同失败。
        case doubleTranslationMismatch = "double-translation-mismatch"
    }

    /// 固定窗口复核预算：每 windowSize 句最多 floor(windowSize * maxRatio) 条；
    /// 默认 0.25 → 每 4 句最多 1 条（≤25%），高精度模式可传 0.5/1.0。
    public struct ReviewBudget: Equatable, Sendable {
        public private(set) var maxRatio: Double
        public let windowSize: Int
        private var decisions: [Bool] = []

        public init(maxRatio: Double = 0.25, windowSize: Int = 4) {
            self.maxRatio = max(0, min(1, maxRatio))
            self.windowSize = max(1, windowSize)
        }

        public var maxReviewsPerWindow: Int {
            max(1, Int((Double(windowSize) * maxRatio).rounded(.down)))
        }

        /// 记录本句是否送复核；返回是否放行。
        public mutating func record(isRisk: Bool) -> Bool {
            let recent = decisions.suffix(max(0, windowSize - 1)).filter { $0 }.count
            let allow = isRisk && recent < maxReviewsPerWindow
            decisions.append(allow)
            if decisions.count > windowSize { decisions.removeFirst(decisions.count - windowSize) }
            return allow
        }

        public mutating func reset() { decisions.removeAll() }

        /// 换档保留最近几句的使用记录，避免反复切换绕过滑动窗口。
        public mutating func apply(_ level: ProcessReviewLevel) { maxRatio = level.budgetRatio }
    }

    /// 模型回复的解析结果。
    public enum ParsedReply: Equatable, Sendable {
        case passed
        case correction(String)
        case unusable(String)

        public var label: String {
            switch self {
            case .passed: return "pass"
            case .correction(let t): return "corr(\(t))"
            case .unusable(let why): return "unusable(\(why))"
            }
        }
    }

    // MARK: 依赖闭包（主模型 installProcessReviewerWiring 注入；探针可临时替换）

    public var canRun: () -> Bool = { false }
    public var isTranslatorBusy: () -> Bool = { false }
    public var modelIsSmall: () -> Bool = { true }
    /// 根因修复：ASR 正在解码时复核让路（最低优先级，不抢统一内存/GPU）。
    public var isASRBusy: () -> Bool = { false }
    public var currentTargetLocale: () -> String = { "zh-Hans" }
    /// 压力门禁：ASR 解码延迟过高时复核先等待压力下降，不直接丢弃已排队的候选。
    public var isPressureHigh: () -> Bool = { false }
    /// 复核调用：传入 source/translation/context（context 只作参考，不得进输出）。
    public var invoke: @Sendable (String, String, String) async throws -> (raw: String, ms: Double) = { _, _, _ in ("OK", 0) }
    /// 带第二译文（直译）的复核调用；未注入时回退 `invoke`，并把对照译文附在 context 末尾（兼容旧单测/探针）。
    public var invokeAlternate: (@Sendable (String, String, String, String) async throws -> (raw: String, ms: Double))?
    public var onPass: (Request, Double) -> Void = { _, _ in }
    public var onAdopt: (Request, String, Double) -> Void = { _, _, _ in }
    public var onReject: (Request, String) -> Void = { _, _ in }
    public var onGiveUp: (Request, String) -> Void = { _, _ in }
    /// 句子是否仍在屏幕/历史（由 ProcessGateAdapter 注入；默认 true 兼容单测）。
    public var isStillRelevant: (Request) -> Bool = { _ in true }
    /// 当前时间（秒；单测可注入）。
    public var now: () -> Double = { Date().timeIntervalSince1970 }
    /// 排队等翻译空闲的最长时间（默认到请求 TTL；不再等 0.5s 就丢，避免连续对白时复核被饿死）。
    public var busyWaitLimit: Double = ProcessReviewer.requestTTL

    // MARK: 状态

    private var activeTask: Task<Void, Never>?
    private var activeID = UUID()
    /// 是否已经跑过至少一次大模型复核（决定首次冷启动用更长超时）
    private var hasStartedBigReview = false
    /// 阶段3根因修复：FIFO 复核队列（上限 8），新句/新风险句不再覆盖旧候选；
    /// 风险句插队到普通句前面，保证短时间优先审最可能出错的句子。
    public static let maxPendingRequests = 8
    private var pendingRequests: [Request] = []
    private var activeRequest: Request?

    /// P1-2 观测：过期/失效丢弃计数（采纳率、复核率由 ProcessVerificationLog 统计）。
    public private(set) var expiredCount = 0
    public private(set) var staleDroppedCount = 0
    public private(set) var scheduledCount = 0

    /// 是否有在途复核（探针等待用）。
    public var isBusy: Bool { activeTask != nil }

    private func requestIsCurrent(_ req: Request) -> Bool {
        if let d = req.deadline, now() > d { return false }
        return isStillRelevant(req)
    }

    private func isActive(_ id: UUID) -> Bool { activeID == id }

    private func clearActive(_ id: UUID) {
        guard activeID == id else { return }
        activeTask = nil
        activeRequest = nil
        activeID = UUID()
    }

    // MARK: 触发规则（纯静态，方案 §11.2）

    /// 原文/译文含数字（阿拉伯数字）。
    public static func containsDigit(_ s: String) -> Bool { ProcessVerifier.containsDigit(s) }

    /// 长句：字符 ≥32 或词（按空白切）≥12。
    public static func isLongSentence(_ source: String) -> Bool {
        let s = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count >= longSourceChars { return true }
        return s.split(whereSeparator: { $0.isWhitespace }).count >= longSourceWords
    }

    /// 专名：首词之后出现「大写字母 + 至少 2 个小写字母」开头的 token（`I'm` 这种缩写不算）。
    public static func hasProperNoun(_ source: String) -> Bool {
        let tokens = source.split(whereSeparator: { $0.isWhitespace })
        guard tokens.count > 1 else { return false }
        guard let re = try? NSRegularExpression(pattern: #"^[A-Z][a-z]{2,}"#) else { return false }
        let leading = CharacterSet(charactersIn: "\"'“”‘’([{（【")
        for raw in tokens.dropFirst() {
            var tok = String(raw)
            while let f = tok.unicodeScalars.first, leading.contains(f) { tok.removeFirst() }
            guard !tok.isEmpty else { continue }
            if re.firstMatch(in: tok, range: NSRange(location: 0, length: (tok as NSString).length)) != nil {
                return true
            }
        }
        return false
    }

    /// 目标语言是否在译文中有对应文字，且不夹杂原文语言（统一走 TranslationText 契约）。
    public static func hasLanguageMismatch(source: String, translation: String, targetLocale: String) -> Bool {
        TranslationText.languageViolation(source: source, target: translation, targetLocale: targetLocale) != nil
    }

    /// 数字/时间缺失：中文目标复用 LocalLLMTranslator.numberMismatch；其他目标只查数字 token 是否保留。
    public static func isNumberOrTimeMissing(source: String, translation: String, targetLocale: String) -> Bool {
        let low = targetLocale.lowercased()
        if low.hasPrefix("zh") {
            if let _ = LocalLLMTranslator.numberMismatch(source: source, translation: translation) { return true }
        } else if containsDigit(source) {
            let ns = source as NSString
            guard let re = try? NSRegularExpression(pattern: #"\d+(?:\.\d+)?"#) else { return false }
            for m in re.matches(in: source, range: NSRange(location: 0, length: ns.length)) {
                let token = ns.substring(with: m.range)
                if !translation.contains(token) { return true }
            }
        }
        // 英文数字词（one..twenty/thousand）译成中文时，译文至少应出现数字或中文数字。
        let numberWords = ["one","two","three","four","five","six","seven","eight","nine","ten",
                           "eleven","twelve","thirteen","fourteen","fifteen","sixteen","seventeen",
                           "eighteen","nineteen","twenty","thirty","forty","fifty","sixty","seventy",
                           "eighty","ninety","hundred","thousand","million"]
        let tokens = source.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        if tokens.contains(where: { numberWords.contains($0) }) {
            let hasNumber = translation.unicodeScalars.contains {
                CharacterSet.decimalDigits.contains($0) || "零一二三四五六七八九十百千万亿两".unicodeScalars.contains($0)
            }
            if !hasNumber { return true }
        }
        return false
    }

    /// 长度异常：明显过短（跨语言按中文/西文字符密度放宽，避免把正常中文字幕误报）或异常膨胀。
    public static func hasAbnormalLength(source: String, translation: String) -> Bool {
        let s = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = translation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !t.isEmpty else { return false }
        let sCJK = s.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
        let tCJK = t.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
        if s.count >= 10 {
            let ratio = Double(t.count) / Double(s.count)
            let lower = (sCJK != tCJK) ? 0.15 : 0.3
            if ratio < lower { return true }
        }
        if s.count >= 8, Double(t.count) > Double(s.count) * 3.0 + 8 { return true }
        return false
    }

    /// 短问句语义风险：源句是问句而目标译文没有问句/疑问词形态（"Do I?" → "是的。" 类错译）。
    public static func hasShortQuestionMismatch(source: String, translation: String, targetLocale: String) -> Bool {
        let s = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = translation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.contains("?") || s.contains("？") else { return false }
        guard s.count <= 32 else { return false }
        let low = targetLocale.lowercased()
        if low.hasPrefix("zh") {
            let questionMarkers = ["？", "?", "吗", "呢", "怎么", "为什么", "为何", "谁", "哪", "何时", "是否", "有没有", "几", "多少"]
            return !questionMarkers.contains(where: { t.contains($0) })
        }
        if low.hasPrefix("ja") {
            return !(t.contains("？") || t.contains("?") || t.contains("か") || t.contains("の"))
        }
        if low.hasPrefix("en") || low.hasPrefix("fr") || low.hasPrefix("de") || low.hasPrefix("es") || low.hasPrefix("it") {
            return !t.contains("?")
        }
        return false
    }

    /// 重复/异常句式：连续重复词/短语/字符，或异常标点堆叠。
    public static func hasRepeatedOrAbnormalPattern(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        let ns = t as NSString
        let patterns = [
            #"([^\s\p{P}]{1,6})\1{2,}"#,
            #"(?i)\b([\p{L}]+)(?:\s+\1){2,}\b"#,
            #"\.{4,}|\?{4,}|!{4,}|？{4,}|！{4,}"#,
        ]
        for p in patterns {
            if let re = try? NSRegularExpression(pattern: p),
               re.firstMatch(in: t, range: NSRange(location: 0, length: ns.length)) != nil {
                return true
            }
        }
        return false
    }

    /// 短句/口语短句（≤6 词或 ≤24 字符）在中、高档进入候选。
    public static func isShortUtterance(_ source: String) -> Bool {
        let s = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return false }
        let words = s.split(whereSeparator: { $0.isWhitespace }).count
        return words <= 6 || s.count <= 24
    }

    /// 确定性风险列表：空或与原文相同由上游拦截；短句/口语短句也会命中 shortUtterance。
    public static func riskReasons(source: String, translation: String, ruleFlagged: Bool,
                                   index: Int = 0, targetLocale: String = "zh-Hans",
                                   lowConfidence: Bool = false, level: ProcessReviewLevel = .medium) -> [RiskKind] {
        let s = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = translation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !t.isEmpty else { return [] }
        if ProcessVerifier.normalized(t) == ProcessVerifier.normalized(s) { return [] }
        var reasons: [RiskKind] = []
        if ruleFlagged { reasons.append(.ruleFlagged) }
        if level != .low && lowConfidence { reasons.append(.lowConfidence) }
        if isNumberOrTimeMissing(source: s, translation: t, targetLocale: targetLocale) {
            reasons.append(.numberMissing)
        }
        if hasLanguageMismatch(source: s, translation: t, targetLocale: targetLocale) {
            reasons.append(.languageMismatch)
        }
        if hasAbnormalLength(source: s, translation: t) { reasons.append(.abnormalLength) }
        if hasRepeatedOrAbnormalPattern(t) || hasRepeatedOrAbnormalPattern(s) {
            reasons.append(.repeatedPattern)
        }
        if hasShortQuestionMismatch(source: s, translation: t, targetLocale: targetLocale) {
            reasons.append(.dialogueMismatch)
        }
        if level != .low && isShortUtterance(s) {
            reasons.append(.shortUtterance)
        }
        if level == .high {
            if isLongSentence(s) { reasons.append(.longSentence) }
            if hasProperNoun(s) { reasons.append(.properNoun) }
        }
        return reasons
    }

    /// 按本句提交时的档位检查。排队期间切换档位不改变已提交的请求。
    public static func shouldReview(source: String, translation: String, ruleFlagged: Bool, index: Int,
                                    targetLocale: String = "zh-Hans", lowConfidence: Bool = false,
                                    level: ProcessReviewLevel = .medium) -> Bool {
        !riskReasons(source: source, translation: translation, ruleFlagged: ruleFlagged, index: index,
                     targetLocale: targetLocale, lowConfidence: lowConfidence, level: level).isEmpty
    }

    // MARK: 回复解析与二次校验（纯静态，方案 §11.3 / §11.4）

    /// 解析复核回复：
    ///  · 「OK」（只看字母，忽略大小写与标点）→ passed；
    ///  · ≤6 字符且以 ok 开头 → passed；
    ///  · 空 → unusable("空回复")；
    ///  · 像解释不像译文 → unusable("像解释不像译文")；
    ///  · 否则 → correction(清理后的完整译文)。
    /// 复核回复里可能出现的标签（长标签优先匹配）。
    public static let reviewReplyLabels = [
        "修改后的完整中文译文", "修正后的完整中文译文", "修正后的完整译文",
        "修改后的中文译文", "修正后的中文译文", "修改后的译文", "修正后的译文",
        "完整中文译文", "中文译文", "修正结果", "译文", "翻译",
        "Corrected translation", "Suggested translation", "Correction", "FIX",
    ].sorted { $0.count > $1.count }

    /// 去掉空白与标点，用来判断候选是不是「只有标签没有正文」。
    private static func strippedForLabelCheck(_ s: String) -> String {
        let junk = CharacterSet.whitespacesAndNewlines.union(
            CharacterSet(charactersIn: "：:=＝\"\\.。!！?？、,，;；()（）[]【】「」“”‘’'"))
        return String(s.unicodeScalars.filter { !junk.contains($0) })
    }

    /// 整句就是（或包含）复核标签本身 → 不能当译文。
    public static func isReviewLabelOnly(_ s: String) -> Bool {
        let norm = strippedForLabelCheck(s)
        guard !norm.isEmpty else { return false }
        // 只认“完整标签词”；不要把泛词「译文」「翻译」当作标签误杀正常解释/译文
        let rejectLabels = reviewReplyLabels.filter { $0.count >= 4 }
        for label in rejectLabels {
            let ln = strippedForLabelCheck(label)
            if !ln.isEmpty, norm == ln || norm.contains(ln) { return true }
        }
        return false
    }

    /// 清理模型回复的「修正后的完整中文译文：」这类标签前缀（4B 有时会带前缀或把前缀单独放一行）。
    /// 保留多行正文（用空格拼接），不调用只取首行的 `LocalLLMTranslator.clean`，避免把半句译文截断后采纳。
    public static func cleanReviewReply(_ raw: String) -> String {
        var t = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sep = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "：:=＝"))
        // 标签前缀匹配 + 可选冒号/等号/空白；标签单独一行时丢掉整行取后面的正文；循环到稳定
        var guardCount = 0
        while guardCount < 8 {
            guardCount += 1
            guard let label = reviewReplyLabels.first(where: { t.hasPrefix($0) }) else { break }
            var rest = String(t.dropFirst(label.count))
            // 标签后必须跟冒号/等号/空白/行尾，避免误剥「译文很通顺」这类正常正文
            guard let first = rest.unicodeScalars.first else {
                t = ""
                break
            }
            guard sep.contains(first) else { break }
            rest = rest.trimmingCharacters(in: sep)
            if rest.isEmpty {
                t = ""
                break
            }
            t = rest
        }
        // 去掉成对引号（只裁首尾）
        for (open, close) in [("\"", "\""), ("“", "”"), ("「", "」"), ("‘", "’")] {
            if t.hasPrefix(open), t.hasSuffix(close), t.count > open.count + close.count {
                t = String(t.dropFirst(open.count).dropLast(close.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        // 多行正文：逐行 trim，丢掉空行，用空格拼接（保留完整句子，不截断第一行）
        let lines = t.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return lines.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func parseReply(_ raw: String) -> ParsedReply {
        var t = cleanReviewReply(raw)
        // v2 结构化协议：FIX: <完整译文> / PASS / UNSURE；同时兼容旧版 OK / 直接给修正译文。
        let trimmedRaw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // 输出契约：一次复核只能针对当前句输出一条 FIX；多条 FIX 说明模型把上下文句子也当成了评审对象，
        // 合并后即使长度比侥幸通过也会替换成无关句子，在解析层直接拒绝为 malformed。
        let fixMarks = trimmedRaw.components(separatedBy: "FIX:")
            .count - 1 + trimmedRaw.components(separatedBy: "fix:").count - 1
            + trimmedRaw.components(separatedBy: "Fix:").count - 1
        if fixMarks > 1 { return .unusable("多条修正") }
        if trimmedRaw.lowercased() == "unsure" || trimmedRaw == "不确定" {
            return .unusable("复核不确定")
        }
        if let r = t.range(of: "FIX:", options: [.anchored, .caseInsensitive]) {
            t = String(t[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty { return .unusable("空回复") }
            if looksLikeExplanation(t) { return .unusable("像解释不像译文") }
            return .correction(t)
        }
        let letters = String(t.lowercased().unicodeScalars.filter { CharacterSet.letters.contains($0) }.map { Character($0) })
        if !letters.isEmpty, letters == "ok" { return .passed }
        if t.count <= 6, t.lowercased().hasPrefix("ok") { return .passed }
        let compact = String(letters)
        if compact == "pass" || compact == "passed" || compact == "通过" || compact == "正确" { return .passed }
        if isReviewLabelOnly(t) || (t.isEmpty && isReviewLabelOnly(raw)) {
            return .unusable("像标签不像译文")
        }
        if t.isEmpty { return .unusable("空回复") }
        if looksLikeExplanation(t) { return .unusable("像解释不像译文") }
        return .correction(t)
    }

    /// 像解释不像译文：常见说明性措辞，或 OK 开头的长句。
    public static func looksLikeExplanation(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if TranslationText.subtitleContent(t) != t { return true }
        let low = t.lowercased()
        if low.hasPrefix("ok"), t.count > 6 { return true }
        let markers = [
            "没有问题", "无需修改", "不需要修改", "无需更改", "不需要更改",
            "建议改为", "建议修改", "建议译为", "建议翻译为", "建议改成",
            "译文：", "译文:", "原文：", "原文:",
            "漏译了", "存在漏译", "没有漏译", "翻译正确", "翻译无误", "翻译准确",
            "译文正确", "译文准确", "译文无误", "意思完整", "语病",
            "no changes needed", "no change needed", "translation is correct",
            "correct translation", "suggested translation:", "suggestion:",
        ]
        return markers.contains { t.contains($0) }
    }

    /// 采纳前的二次校验：返回拒绝原因（nil = 通过，可采纳）。
    public static func validateCorrection(source: String, original: String, candidate: String,
                                   targetLocale: String) -> String? {
        let c = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        if c.isEmpty { return "空译文" }
        if isReviewLabelOnly(c) { return "像标签不像译文" }
        if ProcessVerifier.normalized(c) == ProcessVerifier.normalized(original) { return "与原译文相同" }
        if looksLikeExplanation(c) { return "像解释不像译文" }
        let ratio = Double(c.count) / Double(max(1, original.count))
        if ratio < adoptMinRatio || ratio > adoptMaxRatio {
            return String(format: "长度比 %.2f 超出 %.1f–%.1f", ratio, adoptMinRatio, adoptMaxRatio)
        }
        let v = ProcessVerifier.verifyFinalTranslation(source: source, translation: c, targetLocale: targetLocale)
        if !v.isOK { return v.note ?? "规则校验未通过" }
        return nil
    }

    // MARK: 调度（方案 §11.4）

    /// 提交一条候选：门禁 + 触发规则都过了才真正发；同时只跑 1 条复核。
    /// F1：在途时新句不再取消旧复核，只记下最新候选，当前复核完成后再跑（避免 86% 复核被新句取消）。
    public func consider(_ req: Request) {
        guard canRun() else { return }
        let risky = req.alternateConflict || Self.shouldReview(source: req.source, translation: req.translation,
                                ruleFlagged: req.ruleFlagged, index: req.index,
                                targetLocale: req.targetLocale, lowConfidence: req.lowConfidence, level: req.level)
        guard req.forceReview || risky else { return }
        let stamped = req.createdAt > 0 ? req : req.stamped(now: now(), ttl: Self.requestTTL)
        guard requestIsCurrent(stamped) else {
            staleDroppedCount += 1
            onGiveUp(stamped, "句子已离开屏幕/历史或复核已过期 → 不发送")
            return
        }
        if activeTask != nil {
            enqueuePending(stamped, risky: risky)
            return
        }
        start(stamped)
    }

    private func enqueuePending(_ req: Request, risky: Bool) {
        if pendingRequests.count >= Self.maxPendingRequests {
            let dropped = pendingRequests.removeFirst()
            onGiveUp(dropped, "复核队列过载 → 丢弃最旧候选")
            Log.write("procverify: 复核队列过载，丢弃最旧候选 #\(dropped.sentenceID.map(String.init) ?? "-")")
        }
        if risky {
            pendingRequests.insert(req, at: 0)
        } else {
            pendingRequests.append(req)
        }
    }

    private func startPendingIfAny() {
        guard activeTask == nil else { return }
        while !pendingRequests.isEmpty {
            let next = pendingRequests.removeFirst()
            guard requestIsCurrent(next) else {
                staleDroppedCount += 1
                onGiveUp(next, "排队复核已过期/句子已翻页 → 丢弃")
                continue
            }
            start(next)
            return
        }
    }

    private func start(_ req: Request) {
        scheduledCount += 1
        let id = UUID()
        activeID = id
        activeRequest = req
        let inv = invoke
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // 1) 等翻译独占槽空闲：不再 0.5s 就丢；最多等到请求排队 TTL / busyWaitLimit。
            //    压力高/复核被临时关闭时先等待，不把已排队的候选直接丢掉。
            let waitStart = self.now()
            while self.isTranslatorBusy() || self.isASRBusy() || self.isPressureHigh() || !self.canRun() {
                if self.now() - waitStart >= self.busyWaitLimit || !self.requestIsCurrent(req) {
                    if self.isActive(id) {
                        if self.requestIsCurrent(req) { self.finishGiveUp(req, "翻译长时间占用，排队超时 → 跳过这次复核", id) }
                        else {
                            self.expiredCount += 1
                            self.finishGiveUp(req, "排队等待过期（句子已翻页/超出 TTL）→ 丢弃", id)
                        }
                    }
                    return
                }
                try? await Task.sleep(nanoseconds: UInt64(Self.idlePollInterval * 1_000_000_000))
                if Task.isCancelled { return }
            }
            guard !Task.isCancelled, self.isActive(id) else { return }
            guard self.canRun() else { self.clearActive(id); return }
            if self.isTranslatorBusy() {
                self.finishGiveUp(req, "翻译长时间占用，排队超时 → 跳过这次复核", id)
                return
            }
            if !self.requestIsCurrent(req) {
                if self.isActive(id) {
                    self.expiredCount += 1
                    self.finishGiveUp(req, "句子已翻页/复核过期 → 不发送", id)
                }
                return
            }
            // 2) 发复核请求 + 超时（0.8B 1.5s / 4B 25s，首次冷启动 35s）
            //    根因修复：TTL 只约束“排队等待是否还新鲜”；一旦开始执行，给 4B 冷启动完整预算，
            //    执行截止时间取 max(原 deadline, now + timeout + 1s)，不再用 8s TTL 掐断 35s 冷启动。
            let small = self.modelIsSmall()
            let timeout = small ? Self.timeoutSmall
                : (self.hasStartedBigReview ? Self.timeoutBig : Self.timeoutBigFirst)
            let startedAt = self.now()
            let executionDeadline = max(req.deadline ?? 0, startedAt + timeout + 1.0)
            let activeReq = req.withDeadline(executionDeadline)
            if !small { self.hasStartedBigReview = true }
            do {
                let src = req.source, tgt = req.translation, ctx = req.context
                let alt = req.alternate ?? ""
                let invAlt = self.invokeAlternate
                let r = try await Self.runWithTimeout(timeout) {
                    if let invAlt, !alt.isEmpty {
                        return try await invAlt(src, tgt, alt, ctx)
                    }
                    let fallbackCtx = alt.isEmpty ? ctx : (ctx + (ctx.isEmpty ? "" : "\n") + "另一份独立直译（仅比对）：\(alt)")
                    return try await inv(src, tgt, fallbackCtx)
                }
                guard !Task.isCancelled, self.isActive(id) else { return }
                guard self.canRun() else { self.clearActive(id); return }
                guard self.requestIsCurrent(activeReq) else {
                    // P1-2：结果回来时句子已翻页/离开历史/超出执行截止时间 → 丢弃，不改屏、不计采纳/拒绝
                    self.expiredCount += 1
                    self.finishGiveUp(activeReq, "复核结果过期（句子已翻页/离开历史）→ 丢弃", id)
                    return
                }
                self.handle(raw: r.raw, req: activeReq, ms: r.ms, id: id)
            } catch is CancellationError {
                return                                  // cancelActive 已清理并记日志
            } catch is ReviewTimeoutError {
                if self.isActive(id) {
                    if req.deadline != nil { self.expiredCount += 1 }
                    self.finishGiveUp(req, "复核超时（>\(Int(timeout * 1000))ms）", id)
                }
            } catch {
                if self.isActive(id) { self.finishGiveUp(req, "复核失败：\(error)", id) }
            }
        }
    }

    private func handle(raw: String, req: Request, ms: Double, id: UUID) {
        switch Self.parseReply(raw) {
        case .passed:
            clearActive(id)
            onPass(req, ms)
            startPendingIfAny()
        case .unusable(let why):
            finishGiveUp(req, why, id)
        case .correction(let text):
            // 根因修复：复核把原译文原样返回（no-op）等价于通过，不记成“修正未采纳/拒绝”。
            if ProcessVerifier.normalized(text) == ProcessVerifier.normalized(req.translation) {
                clearActive(id)
                onPass(req, ms)
                startPendingIfAny()
                return
            }
            // 同模型（0.8B 自查）只允许修复硬契约问题（数字/语言/重复/长度等）；
            // 原译文已通过全部确定性校验时，风格性改写一律忽略，避免把“火车请抓紧”改成“请速发”。
            if self.modelIsSmall(),
               ProcessVerifier.verifyFinalTranslation(source: req.source, translation: req.translation,
                                                       targetLocale: req.targetLocale).isOK {
                clearActive(id)
                onPass(req, ms)
                startPendingIfAny()
                return
            }
            if let reason = Self.validateCorrection(source: req.source, original: req.translation,
                                                    candidate: text, targetLocale: req.targetLocale) {
                clearActive(id)
                onReject(req, reason)
                startPendingIfAny()
            } else {
                clearActive(id)
                onAdopt(req, text, ms)
                startPendingIfAny()
            }
        }
    }

    private func finishGiveUp(_ req: Request, _ reason: String, _ id: UUID) {
        guard isActive(id) else { return }
        clearActive(id)
        onGiveUp(req, reason)
        startPendingIfAny()
    }

    /// 取消全部复核（复核服务降级/释放/退出）：清空队列与在途结果，不改屏、不计统计。
    public func cancelActive(reason: String) {
        pendingRequests.removeAll()
        activeRequest = nil
        guard let t = activeTask else { return }
        t.cancel()
        activeTask = nil
        activeID = UUID()
        Log.write("procverify: Transformer 复核 · 取消在途复核（\(reason)）")
    }

    /// 根因修复：共用翻译服务时，新定稿翻译需要立刻让路；只打断当前一条并重新排队，
    /// 不清空队列，避免连续对白把复核全部饿死。独立 4B 复核服务不会调用这里。
    public func interruptActiveForTranslation(reason: String) {
        guard let task = activeTask else { return }
        let req = activeRequest
        task.cancel()
        activeTask = nil
        activeID = UUID()
        activeRequest = nil
        if let req, requestIsCurrent(req) {
            if pendingRequests.count >= Self.maxPendingRequests {
                let dropped = pendingRequests.removeFirst()
                onGiveUp(dropped, "复核队列过载 → 丢弃最旧候选")
            }
            pendingRequests.insert(req, at: 0)
        }
        Log.write("procverify: Transformer 复核 · 翻译让路（\(reason)），当前复核已重排")
        // 让路后立刻拉起队首复核：start() 会等翻译独占槽空闲再真正发请求，不会抢占当前翻译。
        startPendingIfAny()
    }

    /// 探针用：清掉在途任务（不计日志）。
    public func resetStateForProbe() {
        pendingRequests.removeAll()
        activeRequest = nil
        activeTask?.cancel()
        activeTask = nil
        activeID = UUID()
        expiredCount = 0
        staleDroppedCount = 0
        scheduledCount = 0
    }

    // MARK: 超时

    private struct ReviewTimeoutError: Error {}

    /// 给复核请求加超时：超时抛 ReviewTimeoutError；外层任务被取消时抛 CancellationError。
    private static func runWithTimeout(_ seconds: Double,
                                       _ op: @escaping @Sendable () async throws -> (raw: String, ms: Double))
        async throws -> (raw: String, ms: Double) {
        try await withThrowingTaskGroup(of: (raw: String, ms: Double).self) { group in
            group.addTask { try await op() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(0.05, seconds) * 1_000_000_000))
                throw ReviewTimeoutError()
            }
            guard let r = try await group.next() else { throw ReviewTimeoutError() }
            group.cancelAll()
            return r
        }
    }
}

/// 探针计调用次数（跨 @Sendable 闭包安全）。
public final class ReviewProbeCounter: @unchecked Sendable {
    public init() {}
    private let lock = NSLock()
    private var _n = 0
    public var n: Int { lock.lock(); defer { lock.unlock() }; return _n }
    public func inc() { lock.lock(); _n += 1; lock.unlock() }
}
