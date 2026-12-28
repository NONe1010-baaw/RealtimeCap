import Foundation
import RTCore
import RTModel
import RTASR
import RTTranslation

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
//   · 疑点句触发规则：规则曾不通过/被修过；含数字；长句（≥32 字符或 ≥12 词）；含专名；每 5 句抽 1 句。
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
    public static let timeoutSmall = 1.5
    /// 4B 独立复核给足时间（含首次按需拉起服务端加载权重约 11s；F1）
    public static let timeoutBig = 25.0
    /// 首次 4B 复核（服务端可能冷启动加载权重）额外给足到 35s
    public static let timeoutBigFirst = 35.0
    public static let adoptMinRatio = 0.5
    public static let adoptMaxRatio = 2.0

    // MARK: 数据

    /// 一条待复核的定稿译文。index 从 1 起（定稿句序号，抽样用：index % 5 == 0）。
    public struct Request: Sendable {
        public let source: String
        public let translation: String
        public let sentenceID: Int?
        public let revision: Int?
        public let ruleFlagged: Bool
        public let index: Int

        public init(source: String, translation: String, sentenceID: Int?, revision: Int?, ruleFlagged: Bool, index: Int) {
            self.source = source; self.translation = translation; self.sentenceID = sentenceID
            self.revision = revision; self.ruleFlagged = ruleFlagged; self.index = index
        }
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
    public var currentTargetLocale: () -> String = { "zh-Hans" }
    public var invoke: @Sendable (String, String) async throws -> (raw: String, ms: Double) = { _, _ in ("OK", 0) }
    public var onPass: (Request, Double) -> Void = { _, _ in }
    public var onAdopt: (Request, String, Double) -> Void = { _, _, _ in }
    public var onReject: (Request, String) -> Void = { _, _ in }
    public var onGiveUp: (Request, String) -> Void = { _, _ in }

    // MARK: 状态

    private var activeTask: Task<Void, Never>?
    private var activeID = UUID()
    /// 是否已经跑过至少一次大模型复核（决定首次冷启动用更长超时）
    private var hasStartedBigReview = false
    /// F1：复核慢于新句时不再取消在途复核，只把最新一条候选排队（最多 1 条），当前这条完成后接着复核。
    private var pendingRequest: Request?

    /// 是否有在途复核（探针等待用）。
    public var isBusy: Bool { activeTask != nil }

    private func isActive(_ id: UUID) -> Bool { activeID == id }

    private func clearActive(_ id: UUID) {
        guard activeID == id else { return }
        activeTask = nil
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

    /// 这一句要不要送复核（任一命中即送；空 / 原文占位不送）。
    public static func shouldReview(source: String, translation: String, ruleFlagged: Bool, index: Int) -> Bool {
        let s = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = translation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !t.isEmpty else { return false }
        if ProcessVerifier.normalized(t) == ProcessVerifier.normalized(s) { return false }
        if ruleFlagged { return true }
        if containsDigit(s) || containsDigit(t) { return true }
        if isLongSentence(s) { return true }
        if hasProperNoun(s) { return true }
        if index > 0, index % sampleEvery == 0 { return true }
        return false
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
        let t = cleanReviewReply(raw)
        let letters = String(t.lowercased().unicodeScalars.filter { CharacterSet.letters.contains($0) }.map { Character($0) })
        if !letters.isEmpty, letters == "ok" { return .passed }
        if t.count <= 6, t.lowercased().hasPrefix("ok") { return .passed }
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
        let low = t.lowercased()
        if low.hasPrefix("ok"), t.count > 6 { return true }
        let markers = [
            "没有问题", "无需修改", "不需要修改", "无需更改", "不需要更改",
            "建议改为", "建议修改", "建议译为", "建议翻译为", "建议改成",
            "译文：", "译文:", "原文：", "原文:",
            "漏译了", "存在漏译", "没有漏译", "翻译正确", "翻译无误", "翻译准确",
            "译文正确", "译文准确", "译文无误", "意思完整", "语病",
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
        guard Self.shouldReview(source: req.source, translation: req.translation,
                                ruleFlagged: req.ruleFlagged, index: req.index) else { return }
        if activeTask != nil {
            pendingRequest = req
            return
        }
        start(req)
    }

    private func startPendingIfAny() {
        guard activeTask == nil, let next = pendingRequest else { return }
        pendingRequest = nil
        guard canRun(), Self.shouldReview(source: next.source, translation: next.translation,
                                          ruleFlagged: next.ruleFlagged, index: next.index) else { return }
        start(next)
    }

    private func start(_ req: Request) {
        let id = UUID()
        activeID = id
        let inv = invoke
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // 1) 等翻译空闲空档（≤ idleWaitLimit；每 idlePollInterval 查一次）
            let waitStart = Date()
            while self.isTranslatorBusy() {
                if Date().timeIntervalSince(waitStart) >= Self.idleWaitLimit {
                    if self.isActive(id) { self.finishGiveUp(req, "翻译正忙，空档不足 → 跳过这次复核", id) }
                    return
                }
                try? await Task.sleep(nanoseconds: UInt64(Self.idlePollInterval * 1_000_000_000))
                if Task.isCancelled { return }
            }
            guard !Task.isCancelled, self.isActive(id) else { return }
            guard self.canRun() else { self.clearActive(id); return }
            if self.isTranslatorBusy() {
                self.finishGiveUp(req, "翻译正忙，空档不足 → 跳过这次复核", id)
                return
            }
            // 2) 发复核请求 + 超时（0.8B 1.5s / 4B 25s，首次冷启动 35s）
            let small = self.modelIsSmall()
            let timeout = small ? Self.timeoutSmall
                : (self.hasStartedBigReview ? Self.timeoutBig : Self.timeoutBigFirst)
            if !small { self.hasStartedBigReview = true }
            do {
                let src = req.source, tgt = req.translation
                let r = try await Self.runWithTimeout(timeout) { try await inv(src, tgt) }
                guard !Task.isCancelled, self.isActive(id) else { return }
                guard self.canRun() else { self.clearActive(id); return }
                self.handle(raw: r.raw, req: req, ms: r.ms, id: id)
            } catch is CancellationError {
                return                                  // cancelActive 已清理并记日志
            } catch is ReviewTimeoutError {
                if self.isActive(id) { self.finishGiveUp(req, "复核超时（>\(Int(timeout * 1000))ms）", id) }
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
            if let reason = Self.validateCorrection(source: req.source, original: req.translation,
                                                    candidate: text, targetLocale: currentTargetLocale()) {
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

    /// 取消在途复核（翻译请求开始 / 新句覆盖旧句）。旧结果一律丢弃，不改屏、不计统计。
    public func cancelActive(reason: String) {
        pendingRequest = nil
        guard let t = activeTask else { return }
        t.cancel()
        activeTask = nil
        activeID = UUID()
        Log.write("procverify: Transformer 复核 · 取消在途复核（\(reason)）")
    }

    /// 探针用：清掉在途任务（不计日志）。
    public func resetStateForProbe() {
        pendingRequest = nil
        activeTask?.cancel()
        activeTask = nil
        activeID = UUID()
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
