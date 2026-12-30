import Foundation
import RTCore
import RTModel
import RTASR
import RTTranslation
import RTVerify
import RTStyle

// MARK: - ProcessGateAdapter（阶段 3.10）
//
// 过程验证接入：识别修正 / 断句闸门 / 递进翻译闸门 / 定稿校验修正 / 递进记录去重 +
// 第二层 Transformer 复核的接线、排程与采纳。
// 原 AppModel 的 ProcSegGate / processVerification / processReviewer / reviewScheduledKeys /
// reviewIndexCounter / procProgRejectLogged / applyProcessRecognition / processSegGate /
// processProgressiveGate / processVerifiedFinal / installProcessReviewerWiring / reviewAllowedNow /
// scheduleTranslationReview / adoptReviewedTranslation 原样搬出。

public enum ProcSegGate {
    case pass
    /// 碎句：暂不定稿、并到下一块再出
    case deferred
    /// 两句粘连：按标点拆开成多句分别入队
    case split([String])
    /// 重复折叠后只改写成一句（不拆）→ 用改写后的文本入队
    case replace(String)
    /// 超长段落里全是历史旧句（历史回放）：整段丢弃
    case drop
}

/// 超长 final 的历史过滤结果。
public struct OversizedFinalFilterResult: Equatable {
    /// 真正新的句子（最多保留最后 6 句）
    public let pieces: [String]
    public let totalPieces: Int
    public let droppedHistory: Int
    public let droppedOverLimit: Int
}

@MainActor
public final class ProcessGateAdapter {

    public var settings: SettingsStore!
    public var stage: SubtitleStage!
    public var queue: SentenceQueue!
    public var recorder: CueRecorder!
    /// B-2：单一字幕准入服务（由 coordinator 注入）
    public var admission: SubtitleAdmissionService?
    /// 兼容旧测试/独立组件：把外部账本包装成同一准入服务（生产路径由 coordinator 注入共享实例）
    public var historyMarks: HistoryMarkStore? {
        get { admission?.historyStore }
        set {
            if let newValue { admission = SubtitleAdmissionService(historyStore: newValue) }
            else { admission = nil }
        }
    }
    private var effectiveAdmission: SubtitleAdmissionService {
        if let admission { return admission }
        let created = coordinator?.admission ?? SubtitleAdmissionService()
        admission = created
        return created
    }
    public weak var coordinator: PipelineCoordinator?
    public let engine: TranslationEngine

    /// 过程验证（设置「验证」页 = 过程验证）：总开关 + 已校验 / 自动修正统计 + 最近修正（默认开）。
    public let processVerification = ProcessVerificationLog()
    /// 过程验证第二层：Transformer 复核（2026-12-28；见 docs/program.md §18）。
    public let processReviewer = ProcessReviewer()
    /// 已排过复核的 "句号#版本" 去重键（无句号不去重）；超过 256 清空。
    public var reviewScheduledKeys: Set<String> = []
    /// 复核句序号（从 1 起；风险触发，不再每 5 句抽样）。
    public var reviewIndexCounter = 0
    /// P1-2 复核预算：默认看剧/直播模式每 4 句最多 1 条（≤25%）；高精度模式可调高。
    public var reviewBudget = ProcessReviewer.ReviewBudget(maxRatio: 0.25)
    /// 观测：复核预算跳过句数 / 过期丢弃句数 / 已排复核句数。
    public private(set) var reviewBudgetSkippedCount = 0
    public private(set) var reviewExpiredCount = 0
    public private(set) var reviewScheduledCount = 0
    /// P0-1：ASR 解码延迟过高（压力信号）时暂缓/跳过复核的次数。
    public private(set) var reviewPressureSkippedCount = 0
    private var lastPressureLogAt = 0.0
    private var lastBudgetSkipLogAt = 0.0
    /// B3：极短句第二译文后台任务（低优先级质量检查；翻译开始/复核服务释放时取消）。
    private var secondaryReviewTask: Task<Void, Never>?
    /// B3 依赖注入：极短句第二译文的实际调用（生产由 installProcessReviewerWiring 接到 engine.translateSecondary；
    /// 单测可替换为假实现，避免单元测试真的拉起 llama-server）。
    internal var secondaryTranslator: ((String) async throws -> (String, Double)?)?
    public static let asrPressureLatencyMs: Double = 1500.0
    public var reviewBudgetRatio: Double {
        get { reviewBudget.maxRatio }
        set {
            let window = reviewBudget.windowSize
            reviewBudget = ProcessReviewer.ReviewBudget(maxRatio: newValue, windowSize: window)
        }
    }
    /// 过程验证（递进翻译）：同一句同一原因只记一条「最近修正」
    public var procProgRejectLogged: Set<String> = []

    public init(engine: TranslationEngine) {
        self.engine = engine
    }

    // MARK: - 旧模糊历史回放规则已删除（B-2）：历史禁回只由 SubtitleAdmissionService 的显式 mark/指纹负责。
    public static let oversizedFinalMaxChars = 200
    public static let oversizedFinalMaxSentences = 4
    public static let segmentedPieceLimit = 6

    /// HV-33 B-4：只拦「异常旧后端一次吐多句/超长无标点整块」；正常单句（哪怕略长）不触发。
    public static func isOversizedFinal(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let pieces = ProcessVerifier.splitSentences(trimmed)
        if pieces.count > oversizedFinalMaxSentences { return true }
        // 多句粘在一起的超长 final（如 Qwen3 流式把 3 句并成 244 字）：即使带句末标点也必须逐句拆，
        // 否则整段占屏近 10s、0.8B 译文只译出首句/被截断，字幕体验与译文完整性同时受损。
        if pieces.count > 1 && trimmed.count > oversizedFinalMaxChars { return true }
        if trimmed.count > oversizedFinalMaxChars {
            // 长单句有正常句末标点 = 合法一句，不按超长拆；只有无标点长块（旧后端整段回放）才处理。
            return !trimmed.contains(where: { "。！？!?.".contains($0) })
        }
        return false
    }

    /// 超长 final 保护（HV-33）：逐句过统一准入层后全部保留，不再截尾丢句（可背压由队列节流）。
    public func filterOversizedFinal(_ text: String, utteranceKey: UtteranceKey? = nil,
                                     isReplayCandidate: Bool = false) -> OversizedFinalFilterResult {
        let all = ProcessVerifier.splitSentences(text)
        let admitted = effectiveAdmission.admitPieces(all, gate: "ProcessGateAdapter.filterOversizedFinal",
                                                      utteranceKey: utteranceKey,
                                                      isReplayCandidate: isReplayCandidate)
        return OversizedFinalFilterResult(pieces: admitted.kept, totalPieces: all.count,
                                          droppedHistory: admitted.rejected.count,
                                          droppedOverLimit: 0)
    }

    /// 过程验证（识别）：返回修正后的文本；被丢弃返回 nil。`handle(.result)` 与探针共用。
    /// 关掉总开关（或探针挂起）时原样返回。
    public func applyProcessRecognition(_ text: String, voicedMs: Int? = nil,
                                        stableDecodeEvidence: Bool? = nil,
                                        speechProbability: Double? = nil,
                                        allowProvisional: Bool = false) -> String? {
        guard processVerification.isActive else { return text }
        let verdict = ProcessVerifier.verifyRecognition(text, locale: settings.sourceLocale,
                                                        voicedMs: voicedMs,
                                                        stableDecodeEvidence: stableDecodeEvidence,
                                                        speechProbability: speechProbability,
                                                        allowProvisional: allowProvisional)
        switch verdict.action {
        case .fixed(let why):
            if let out = verdict.output, !out.isEmpty, out != text {
                processVerification.record(stage: "识别", text: "\(why) → 已去掉重复尾段", kind: .fixed)
                RuntimeClock.trace("procverify: 识别 · \(why) → 已修正为「\(out.prefix(24))」")
                return out
            }
            return text
        case .reject(let why):
            processVerification.record(stage: "识别", text: "\(why) → 已丢弃这段", kind: .discarded)
            processVerification.recordRejectedRecognition(reason: why, voicedMs: voicedMs,
                                                          speechProbability: speechProbability)
            RuntimeClock.trace("procverify: 识别 · \(why) → 丢弃这段")
            return nil
        case .deferUntilNextBlock(let why):
            RuntimeClock.trace("procverify: 识别 · \(why)")
            return text
        case .ok:
            return text
        }
    }

    /// 过程验证（断句）闸门：`enqueueSettled` 与探针共用。关掉总开关（或探针挂起）时直接放行。
    public func processSegGate(_ text: String, utteranceKey: UtteranceKey? = nil,
                               isReplayCandidate: Bool = false,
                               voicedMs: Int? = nil,
                               stableDecodeEvidence: Bool? = nil,
                               speechProbability: Double? = nil,
                               allowProvisional: Bool = false) -> ProcSegGate {
        // B-2/HV-32：断句闸门先过统一准入层（即使过程验证总开关关着也生效）：
        // 只有回放候选/显式带标旧对象 → .drop；同文新实例正常放行。
        let adm = effectiveAdmission
        switch adm.admit(text: text, gate: "ProcessGateAdapter.processSegGate",
                         utteranceKey: utteranceKey, isReplayCandidate: isReplayCandidate) {
        case .reject:
            return .drop
        case .split(let kept, let rejected):
            RuntimeClock.trace("admission: 断句 · 保留 \(kept.count) 句新句 / 拒绝 \(rejected.count) 句旧句")
            if kept.isEmpty { return .drop }
            if kept.count == 1 { return .replace(kept[0]) }
            return .split(kept)
        case .accept:
            break
        }
        guard processVerification.isActive else { return .pass }
        // HV-33/34：过程验证层不做边界决策（不拆句/不延后/不折叠/不截尾），但做独立识别质量准入：
        // 纯标点串、有效语音不足、缺少稳定解码证据的片段必须拒绝（不进入历史/翻译），有效短句 Yes./No. 正常放行。
        let verdict = ProcessVerifier.verifySegmentation(text,
                                                         hasTerminalPunct: ProcessVerifier.hasTerminalPunct(text),
                                                         voicedMs: voicedMs,
                                                         stableDecodeEvidence: stableDecodeEvidence,
                                                         speechProbability: speechProbability,
                                                         allowProvisional: allowProvisional)
        switch verdict.action {
        case .reject(let why):
            processVerification.record(stage: "断句", text: "\(why) → 已丢弃片段", kind: .discarded)
            processVerification.recordRejectedRecognition(reason: why, voicedMs: voicedMs,
                                                          speechProbability: speechProbability)
            RuntimeClock.trace("procverify: 断句质量准入 · \(why) → 丢弃片段")
            return .drop
        case .deferUntilNextBlock(let why):
            RuntimeClock.trace("procverify: 断句告警 · \(why)")
        case .fixed(let why):
            RuntimeClock.trace("procverify: 断句告警 · \(why)（不改写边界）")
        case .ok:
            break
        }
        return .pass
    }

    /// 过程验证（递进翻译）闸门：返回 nil = 草稿合格；否则返回拦截原因（该帧不上屏，保留上一帧 / 原文占位）。
    public func processProgressiveGate(source: String, draft: String, sentenceID: Int?) -> String? {
        guard processVerification.isActive else { return nil }
        let verdict = ProcessVerifier.verifyProgressive(source: source, draft: draft, targetLocale: settings.targetLocale)
        guard case .reject(let why) = verdict.action else { return nil }
        // 同一句同一原因只记一条「最近修正」
        let key = "\(sentenceID ?? queue.currentSentenceID ?? -1)#\(why)"
        if procProgRejectLogged.count > 200 { procProgRejectLogged.removeAll() }
        if procProgRejectLogged.insert(key).inserted {
            RuntimeClock.trace("procverify: 递进翻译 · \(why) → 已压回、等定稿")
            processVerification.record(stage: "递进翻译", text: "\(why) → 已压回、等定稿", kind: .discarded)
        }
        return why
    }

    /// B-4：单/双车道共用的定稿编排入口（规则校验 → 空译文普通重试 → 严格重译 → 兜底机翻 → 降级）。
    /// 返回 `TranslationOutcome`（领域结果：来源/有效/降级/重试标记/耗时）。关掉总开关时原样放行。
    public func finalizeSentence(source: String, translation: String, elapsed: Double,
                                 countChecked: Bool = true,
                                 policy: VerificationPolicy? = nil,
                                 normalRetry: ((String) async -> (String, Double)?)? = nil,
                                 retranslate: ((String) async -> (String, Double)?)? = nil,
                                 fallback: ((String) async -> String?)? = nil) async -> TranslationOutcome {
        let active = policy?.enabled ?? processVerification.isActive
        let src = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let orig = translation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard active else {
            let nonEmpty = TranslationText.isUsableTranslation(source: src, target: orig, targetLocale: settings.targetLocale)
            let violation = TranslationText.languageViolation(source: src, target: orig, targetLocale: settings.targetLocale)
            let suspicious = nonEmpty && ProcessVerifier.isSuspiciouslyShort(source: src, translation: orig)
            return TranslationOutcome(text: translation, elapsed: elapsed, route: .transformer,
                                      valid: nonEmpty, degraded: false, flagged: suspicious,
                                      status: nonEmpty ? .translated : (orig.isEmpty ? .empty : .ruleRejected),
                                      reason: nonEmpty ? (suspicious ? "suspicious_short" : "")
                                                       : (orig.isEmpty ? "empty_translation" : (violation ?? "unusable_translation")),
                                      suspiciousShort: suspicious)
        }
        if countChecked { processVerification.countChecked() }
        let pol = policy ?? VerificationPolicy(enabled: true)
        func isUsable(_ t: String) -> Bool {
            let c = t.trimmingCharacters(in: .whitespacesAndNewlines)
            return TranslationText.isUsableTranslation(source: src, target: c, targetLocale: settings.targetLocale)
        }
        let verdict = ProcessVerifier.verifyFinalTranslation(source: src, translation: translation, targetLocale: settings.targetLocale)
        let problem: String
        switch verdict.action {
        case .ok:
            if isUsable(orig) { processVerification.recordTranslatedNonEmpty(); processVerification.recordTranslatedValid() }
            let suspicious = ProcessVerifier.isSuspiciouslyShort(source: src, translation: orig)
            return TranslationOutcome(text: translation, elapsed: elapsed, route: .transformer,
                                      valid: true, degraded: false, flagged: suspicious,
                                      status: .translated,
                                      reason: suspicious ? "suspicious_short" : "",
                                      suspiciousShort: suspicious)
        case .fixed(let s), .reject(let s), .deferUntilNextBlock(let s):
            problem = s
        }
        // 规则能当场改好的（重复折叠等）直接采用
        if case .fixed = verdict.action, let out = verdict.output, isUsable(out) {
            processVerification.record(stage: "定稿翻译", text: "\(problem) → 已当场修正", kind: .fixed)
            RuntimeClock.trace("procverify: 定稿翻译 · \(problem) → 已当场修正")
            processVerification.recordTranslatedNonEmpty(); processVerification.recordTranslatedValid()
            let suspicious = ProcessVerifier.isSuspiciouslyShort(source: src, translation: out)
            return TranslationOutcome(text: out, elapsed: elapsed, route: .transformer,
                                      valid: true, degraded: false, flagged: true, fixedByRule: true,
                                      note: problem, status: .translated, reason: problem,
                                      suspiciousShort: suspicious)
        }
        RuntimeClock.trace("procverify: 定稿翻译 · \(problem) → 开始修正")
        var spent = elapsed
        var best = orig
        var ordinaryRetryUsed = false
        var strictUsed = false

        // ① 空译文：先普通 prompt 重试一次（不绕过缓存/不先上严格提示词），仍空再 strict。
        // 注入桩（retranslate/fallback 非 nil 且未提供 normalRetry）时保持旧探针确定性，不触真实引擎。
        let normalRetryAllowed = pol.normalRetryForEmptyFirst
            && (normalRetry != nil || (retranslate == nil && fallback == nil))
        if orig.isEmpty, normalRetryAllowed, !problem.isEmpty {
            ordinaryRetryUsed = true
            let r: (String, Double)?
            if let normalRetry {
                r = await normalRetry(src)
            } else {
                r = try? await engine.translate(src)
            }
            if let (out, e) = r, !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                spent += e
                if isUsable(out) {
                    let v = ProcessVerifier.verifyFinalTranslation(source: src, translation: out, targetLocale: settings.targetLocale)
                    if v.isOK {
                        processVerification.record(stage: "定稿翻译", text: "\(problem) → 普通重试已补全", kind: .fixed)
                        RuntimeClock.trace("procverify: 定稿翻译 · \(problem) → 普通重试已补全")
                        processVerification.recordTranslatedNonEmpty(); processVerification.recordTranslatedValid()
                        let suspicious = ProcessVerifier.isSuspiciouslyShort(source: src, translation: out)
                        return TranslationOutcome(text: out, elapsed: spent, route: .transformer,
                                                  valid: true, degraded: false, flagged: true,
                                                  normalRetryUsed: true, note: problem,
                                                  status: .translated, reason: problem,
                                                  suspiciousShort: suspicious)
                    }
                    best = out
                }
            }
        }

        // ② 严格重译（绕过缓存 + strictPrompt），最多 maxStrictRetries 次
        for _ in 0..<max(0, pol.maxStrictRetries) {
            let retry: (String, Double)?
            if let retranslate {
                retry = await retranslate(src)
            } else {
                retry = try? await engine.retranslateStrict(src)
            }
            strictUsed = true
            processVerification.recordRetranslateStrict()
            if let (r, e) = retry, isUsable(r) {
                spent += e
                if ProcessVerifier.verifyFinalTranslation(source: src, translation: r, targetLocale: settings.targetLocale).isOK {
                    processVerification.record(stage: "定稿翻译", text: "\(problem) → 已重译补全", kind: .fixed)
                    RuntimeClock.trace("procverify: 定稿翻译 · \(problem) → 已重译补全")
                    processVerification.recordTranslatedNonEmpty(); processVerification.recordTranslatedValid()
                    let suspicious = ProcessVerifier.isSuspiciouslyShort(source: src, translation: r)
                    return TranslationOutcome(text: r, elapsed: spent, route: .transformer,
                                              valid: true, degraded: false, flagged: true,
                                              normalRetryUsed: ordinaryRetryUsed, strictRetryUsed: true,
                                              note: problem, status: .translated, reason: problem,
                                              suspiciousShort: suspicious)
                }
                best = r
            }
            break
        }

        // ③ 兜底机翻：与原文相同 / 命中禁词 / 空 → 不当作译文（禁止原文当译文上屏），标 degraded
        let fb: String?
        if let fallback {
            fb = await fallback(src)
        } else {
            fb = await engine.machineFallback(src, timeout: 0.9).map { $0.0 }
        }
        if let f = fb, pol.machineFallbackIsUsable(source: src, candidate: f), isUsable(f) {
            processVerification.recordMachineFallback()
            if ProcessVerifier.verifyFinalTranslation(source: src, translation: f, targetLocale: settings.targetLocale).isOK {
                processVerification.record(stage: "定稿翻译", text: "\(problem) → 已用兜底机翻补全", kind: .fixed)
                RuntimeClock.trace("procverify: 定稿翻译 · \(problem) → 已用兜底机翻补全")
                processVerification.recordTranslatedNonEmpty(); processVerification.recordTranslatedValid()
                let suspicious = ProcessVerifier.isSuspiciouslyShort(source: src, translation: f)
                return TranslationOutcome(text: f, elapsed: spent, route: .machineFallback,
                                          valid: true, degraded: false, flagged: true,
                                          normalRetryUsed: ordinaryRetryUsed, strictRetryUsed: strictUsed,
                                          fallbackMachineUsed: true, note: problem,
                                          status: .translated, reason: problem,
                                          suspiciousShort: suspicious)
            }
            if !isUsable(best) || best.isEmpty { best = f }
        } else if let f = fb, !f.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // 命中禁词/同原文：明确记一条，不让原文伪装成译文
            RuntimeClock.trace("procverify: 兜底机翻不可用（与原文相同/禁词/空）→ 不采用")
        }

        // ④ 取校验后最好的结果；仍不行保留原文并标「降级」
        if isUsable(best) {
            processVerification.record(stage: "定稿翻译", text: "\(problem) → 仍不达标，取当前最好结果上屏", kind: .failed)
            RuntimeClock.trace("procverify: 定稿翻译 · \(problem) → 取当前最好结果上屏")
            processVerification.recordDegraded()
            processVerification.recordTranslatedNonEmpty()
            return TranslationOutcome(text: best, elapsed: spent, route: .transformer,
                                      valid: false, degraded: true, flagged: true,
                                      normalRetryUsed: ordinaryRetryUsed, strictRetryUsed: strictUsed,
                                      fallbackMachineUsed: fb != nil, note: problem,
                                      status: .verifierRejected, reason: problem)
        }
        processVerification.record(stage: "定稿翻译", text: "\(problem) → 无法修正，保留原文并标「降级」", kind: .failed)
        RuntimeClock.trace("procverify: 定稿翻译 · \(problem) → 无法修正，保留原文并标「降级」")
        processVerification.recordDegraded()
        return TranslationOutcome(text: orig.isEmpty ? src : orig, elapsed: spent,
                                  route: .sourceFallback, valid: false, degraded: true, flagged: true,
                                  normalRetryUsed: ordinaryRetryUsed, strictRetryUsed: strictUsed,
                                  fallbackMachineUsed: fb != nil, note: problem,
                                  status: .sourcePlaceholder, reason: problem)
    }

    /// 兼容旧签名：返回 (text, elapsed, flagged, degraded)，内部统一走 `finalizeSentence`。
    public func processVerifiedFinal(source: String, translation: String, elapsed: Double,
                              countChecked: Bool = true,
                              retranslate: ((String) async -> (String, Double)?)? = nil,
                              fallback: ((String) async -> String?)? = nil) async -> (text: String, elapsed: Double, flagged: Bool, degraded: Bool) {
        if !processVerification.isActive { return (translation, elapsed, false, false) }
        let o = await finalizeSentence(source: source, translation: translation, elapsed: elapsed,
                                       countChecked: countChecked,
                                       normalRetry: nil, retranslate: retranslate, fallback: fallback)
        return (o.text, o.elapsed, o.flagged, o.degraded)
    }

    // MARK: 过程验证第二层：Transformer 复核（2026-12-28）

    /// 装配复核器依赖闭包：全部弱引用 self、只读现有状态，不改原状态机 / 默认值。
    public func installProcessReviewerWiring() {
        processReviewer.canRun = { [weak self] in
            guard let self else { return false }
            return self.reviewAllowedNow && !self.isASRPressureHigh
        }
        // B3：接线真实 ASR 忙状态（最近 1.2s 内有原始识别输出/正在解码）；复核在 ASR 解码忙碌时让路，
        // 不再写死 false。连续对白时复核等 TTL 内空档，超时丢弃而不是抢占识别/翻译资源。
        processReviewer.isASRBusy = { [weak self] in
            guard let self else { return false }
            return self.coordinator?.session.isSpeechActive ?? false
        }
        processReviewer.isTranslatorBusy = { [weak self] in
            guard let self else { return false }
            // 只在翻译独占槽确实被终稿请求占用时排队：dispatcher 正在请求或复核与翻译共用同一 llama-server。
            if self.coordinator?.dispatcher.busy == true { return true }
            if !self.engine.reviewSharesTranslationServer { return false }
            return self.engine.isTranslating
        }
        processReviewer.modelIsSmall = { [weak self] in
            // 复核固定优先用 4B（独立服务端）→ 按「大模型超时」算
            guard let self else { return true }
            return !self.engine.reviewerUsesBigModel
        }
        processReviewer.currentTargetLocale = { [weak self] in self?.settings.targetLocale ?? "zh-Hans" }
        processReviewer.invoke = { [weak self] source, translation, context in
            guard let self else { throw LocalLLMTranslator.ReviewError.notReady("engine 已释放") }
            return try await self.engine.reviewTranslation(source: source, translation: translation,
                                                          context: context)
        }
        processReviewer.invokeAlternate = { [weak self] source, translation, alternate, context in
            guard let self else { throw LocalLLMTranslator.ReviewError.notReady("engine 已释放") }
            return try await self.engine.reviewTranslation(source: source, translation: translation,
                                                          context: context, alternate: alternate)
        }
        processReviewer.isStillRelevant = { [weak self] req in
            self?.isReviewRequestRelevant(req) ?? false
        }
        processReviewer.onPass = { [weak self] req, ms in
            guard let self else { return }
            self.markCueReviewDecision(req: req, decision: .passed)
            self.processVerification.countReviewed()
            let id = req.sentenceID.map { String($0) } ?? "-"
            RuntimeClock.trace("procverify: Transformer 复核 · 通过 #\(id)（\(Int(ms.rounded()))ms）")
        }
        processReviewer.onAdopt = { [weak self] req, fixed, ms in
            guard let self else { return }
            self.processVerification.countReviewed()
            self.processVerification.countAdopted()
            self.markCueReviewDecision(req: req, decision: .fixed(fixed))
            let res = self.adoptReviewedTranslation(source: req.source, translation: req.translation,
                                                    fixed: fixed, sentenceID: req.sentenceID, revision: req.revision)
            let id = req.sentenceID.map { String($0) } ?? "-"
            let effect = Self.reviewAdoptionEffect(screen: res.screen, history: res.history)
            let note = "定稿译文经复核已修正（\(req.translation.count)→\(fixed.count) 字）\(effect)"
            self.processVerification.record(stage: "Transformer 复核", text: note, kind: .fixed)
            let line = "procverify: Transformer 复核 · 已采纳修正 #\(id)（\(req.translation.count)→\(fixed.count) 字，\(Int(ms.rounded()))ms）\(effect)"
            RuntimeClock.trace(line)
        }
        processReviewer.onReject = { [weak self] req, reason in
            guard let self else { return }
            self.markCueReviewDecision(req: req, decision: .rejected(reason))
            self.processVerification.countReviewed()
            self.processVerification.recordReviewRejected()
            let note = "复核给出的修改未通过校验（\(reason)）→ 已忽略，不改屏"
            self.processVerification.record(stage: "Transformer 复核", text: note, kind: .ignored)
            let id = req.sentenceID.map { String($0) } ?? "-"
            RuntimeClock.trace("procverify: Transformer 复核 · 修正未采纳 #\(id)（\(reason)）")
        }
        processReviewer.onGiveUp = { [weak self] req, reason in
            if reason.contains("过期") || reason.contains("翻页") || reason.contains("离开屏幕") {
                self?.reviewExpiredCount += 1
            } else {
                self?.markCueReviewDecision(req: req, decision: .unsure(reason))
            }
            RuntimeClock.trace("procverify: Transformer 复核 · 跳过 #\(req.sentenceID.map(String.init) ?? "-")（\(reason)）")
        }
        // 只有复核和翻译共用同一个 llama-server（例如当前翻译模型本身就是 4B）时，翻译开始才取消在途复核；
        // 默认 0.8B 翻译 + 4B 独立复核 → 互不抢占，不再取消（F1）。
        engine.setTranslationStartHook { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                // B3：翻译是真优先级最高路径；共享服务时取消在途复核，同时取消极短句第二译文，避免挡 final。
                self.secondaryReviewTask?.cancel()
                guard self.engine.reviewSharesTranslationServer else { return }
                self.processReviewer.cancelActive(reason: "翻译请求开始")
            }
        }
        // B1：资源保护降级/复核服务释放时，取消在途 4B 复核与双译任务，避免等超时或结果回写到新目标期。
        engine.setReviewServerWillStopHook { [weak self] in
            Task { @MainActor in
                self?.secondaryReviewTask?.cancel()
                self?.processReviewer.cancelActive(reason: "复核服务降级/释放")
            }
        }
        secondaryTranslator = { [weak self] text in
            guard let self else { return nil }
            return try await self.engine.translateSecondary(text)
        }
    }

    /// 第二层「Transformer 复核」当前是否放行：
    /// 总开关 + 二级开关（processReviewEnabled）+ 非模拟延迟 + 当前翻译走 Transformer 通道。
    public var reviewAllowedNow: Bool {
        processVerification.isActive
            && processVerification.isReviewActive
            && LocalLLMTranslator.simulatedLatencyMs <= 0
            && engine.transformerRouteActive
    }

    /// B3 压力模型：不仅看已返回结果的滞后，还看桥端前瞻健康信号（连续 decode 超块预算）。
    /// 前瞻信号在结果返回前就能触发复核暂缓/降级，避免慢解码期间继续加 4B/双译负载。
    public var isASRPressureHigh: Bool {
        if let stage, max(stage.currentAsrMs, stage.lastFinalAsrMs) > Self.asrPressureLatencyMs {
            return true
        }
        if let session = coordinator?.session,
           session.asrHealthSlowStreak >= 2,
           session.watchdogClock() - session.lastASRHealthAt <= 3.0 {
            return true
        }
        return false
    }

    /// P1-2：复核请求是否仍指向屏幕/历史中的同一句（防止已翻页/旧 revision 的复核结果回写）。
    public func isReviewRequestRelevant(_ req: ProcessReviewer.Request) -> Bool {
        guard let stage, let queue else { return true }
        let rev = req.revision ?? 0
        func matches(id: Int?, source: String, revision: Int?) -> Bool {
            // 根因修复：复核只能作用于精确的 sentenceID + sourceRevision（且同一句源文），
            // 不能拿“>= 当前版本”的宽松比较接受旧/未来版本。
            if let rid = req.sentenceID {
                guard let id, id == rid else { return false }
                guard rev == (revision ?? 0) else { return false }
                return !source.isEmpty && CueText.matchesSameCue(req.source, source)
            }
            return !source.isEmpty && CueText.matchesSameCue(req.source, source) && rev == (revision ?? 0)
        }
        if matches(id: queue.currentSentenceID, source: stage.currentSource, revision: queue.currentSourceRevision) {
            return true
        }
        if matches(id: queue.previousSentenceID, source: stage.previousSource, revision: queue.previousSourceRevision) {
            return true
        }
        for cap in stage.laneCaptions.values
        where matches(id: cap.sentenceID, source: cap.source, revision: cap.revision) {
            return true
        }
        if let recorder, let sid = req.sentenceID,
           recorder.cues.contains(where: { $0.sentenceID == sid && $0.revision == rev
               && CueText.matchesSameCue(req.source, $0.source) }) {
            return true
        }
        if let recorder, req.sentenceID == nil,
           recorder.cues.contains(where: { CueText.matchesSameCue(req.source, $0.source) && $0.revision == rev }) {
            return true
        }
        return false
    }

    /// 定稿译文出来后按风险触发 + 预算排一次旁路复核（只排队，不阻塞、不改本次返回；2026-12-28）。
    /// 风险列表见 `ProcessReviewer.riskReasons`；普通清晰短句不触发；预算默认每 4 句最多 1 条。
    /// 去重键 "句号#版本"（无句号不去重）。
    /// 极短句（≤6 词或 ≤24 字符）额外走一次直译提示取第二译文，对照差异超阈值/语言合同失败时
    /// 标 `alternateConflict` 并在复核时把两份译文一起交给独立复核模型裁决（不直接改屏）。
    public func scheduleTranslationReview(source: String, translation: String, sentenceID: Int?,
                                  revision: Int?, ruleFlagged: Bool,
                                  lowConfidence: Bool = false, context: String = "") {
        guard reviewAllowedNow else { return }
        if isASRPressureHigh {
            reviewPressureSkippedCount += 1
            let now = RuntimeClock.now()
            if now - lastPressureLogAt >= 5.0 {
                lastPressureLogAt = now
                RuntimeClock.trace(String(format: "procverify: ASR 延迟 %.0fms 超过压力阈值 %.0fms，暂缓复核（累计 %d 次）",
                                          max(stage?.currentAsrMs ?? 0, stage?.lastFinalAsrMs ?? 0),
                                          Self.asrPressureLatencyMs, reviewPressureSkippedCount))
            }
            return
        }
        let src = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let tgt = translation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !src.isEmpty, !tgt.isEmpty,
              TranslationText.isUsableTranslation(source: src, target: tgt, targetLocale: settings?.targetLocale ?? "zh-Hans") else { return }
        var key: String?
        if let sid = sentenceID {
            let k = "\(sid)#\(revision ?? -1)"
            if reviewScheduledKeys.contains(k) { return }
            key = k
        }
        reviewIndexCounter += 1
        let index = reviewIndexCounter
        let locale = settings?.targetLocale ?? "zh-Hans"
        let risks = ProcessReviewer.riskReasons(source: src, translation: tgt, ruleFlagged: ruleFlagged,
                                                index: index, targetLocale: locale,
                                                lowConfidence: lowConfidence)
        guard !risks.isEmpty else {
            _ = reviewBudget.record(isRisk: false)
            return
        }
        // B3 恢复复核预算为生产调度门禁：风险句按预算总量排队，不能每个短句都送审。
        // （R2-4 把预算改成只观测后，短句全量复核 + 双译把 0.8B 服务压到 P90 1.5s/max 3.18s。）
        guard reviewBudget.record(isRisk: true) else {
            reviewBudgetSkippedCount += 1
            let now = RuntimeClock.now()
            if now - lastBudgetSkipLogAt >= 5.0 {
                lastBudgetSkipLogAt = now
                RuntimeClock.trace("procverify: 复核预算已满（比例 \(String(format: "%.2f", reviewBudget.maxRatio))，累计跳过 \(reviewBudgetSkippedCount) 次）→ 本句不入复核")
            }
            return
        }
        if let key {
            if reviewScheduledKeys.count > 256 { reviewScheduledKeys.removeAll() }
            reviewScheduledKeys.insert(key)
        }
        // 先同步排本次复核（不阻塞定稿主链路、保持既有排程语义）；极短句再异步取直译第二译文，
        // 发现分歧时追加一次带对照译文的复核，由独立复核模型裁决（不直接改屏）。
        enqueueTranslationReview(source: src, translation: tgt, sentenceID: sentenceID,
                                 revision: revision, ruleFlagged: ruleFlagged,
                                 lowConfidence: lowConfidence, context: context,
                                 index: index, locale: locale, alternate: nil, alternateConflict: false)
        // B3：双译属于后台质量检查，只对通过预算的风险短句发起，走 .review 最低优先级闸门；
        // 一次只保留最新一条双译任务（翻译开始/压力升高/复核释放时取消），不再每个短句都额外占一次生成。
        guard ProcessReviewer.isShortUtterance(src), let secondaryTranslator else { return }
        secondaryReviewTask?.cancel()
        secondaryReviewTask = Task { @MainActor [weak self] in
            guard let self,
                  let pair = try? await secondaryTranslator(src) else { return }
            guard !Task.isCancelled, self.reviewAllowedNow, !self.isASRPressureHigh else { return }
            let verdict = ShortUtteranceConsistency.judge(source: src, primary: tgt,
                                                          alternate: pair.0, targetLocale: locale)
            guard verdict.alternateUsable, verdict.conflict else {
                if !verdict.alternateUsable {
                    RuntimeClock.trace("procverify: 双译一致性 · 第二译文不可用（\(verdict.reason)）→ 坚持已排复核")
                }
                return
            }
            RuntimeClock.trace("procverify: 双译一致性 · 存在分歧（\(verdict.reason)）→ 追加带对照译文的复核")
            let alt = pair.0.trimmingCharacters(in: .whitespacesAndNewlines)
            self.processReviewer.consider(ProcessReviewer.Request(
                source: src, translation: tgt, sentenceID: sentenceID, revision: revision,
                ruleFlagged: ruleFlagged, index: index, targetLocale: locale,
                lowConfidence: lowConfidence, context: context,
                alternate: alt, alternateConflict: true))
        }
    }

    private func enqueueTranslationReview(source: String, translation: String, sentenceID: Int?,
                                          revision: Int?, ruleFlagged: Bool, lowConfidence: Bool,
                                          context: String, index: Int, locale: String,
                                          alternate: String?, alternateConflict: Bool) {
        guard reviewAllowedNow else { return }
        reviewScheduledCount += 1
        let req = ProcessReviewer.Request(source: source, translation: translation, sentenceID: sentenceID,
                                          revision: revision, ruleFlagged: ruleFlagged,
                                          index: index, targetLocale: locale,
                                          lowConfidence: lowConfidence, context: context,
                                          alternate: alternate, alternateConflict: alternateConflict)
        processReviewer.consider(req)
    }

    /// R2-4：把复核决策写回对应 `sentenceID + revision + source` 的历史 Cue（旧 revision 不覆盖新句）。
    private func markCueReviewDecision(req: ProcessReviewer.Request, decision: ReviewDecision) {
        let rev = req.revision ?? 0
        for idx in recorder.cues.indices {
            let c = recorder.cues[idx]
            if let sid = req.sentenceID {
                guard c.sentenceID == sid else { continue }
            } else if !CueText.matchesSameCue(req.source, c.source) { continue }
            guard c.revision == rev, CueText.matchesSameCue(req.source, c.source) else { continue }
            recorder.cues[idx].reviewDecision = decision
        }
    }

    /// P1-4（2026-12-30 已拍板）：复核修正只在完整译文上屏后的 2.5s 内允许回改屏幕；
    /// 超过窗口（读者已开始读）或已顶到上一句时只更新历史/落盘，避免字幕“变魔术”。
    public static let reviewScreenRewriteWindow: Double = 2.5

    public static func canRewriteScreen(fullShownAt: Double, now: Double,
                                        window: Double = reviewScreenRewriteWindow) -> Bool {
        guard fullShownAt > 0, now >= fullShownAt else { return false }
        return now - fullShownAt <= window
    }

    /// 复核采纳后的日志/验证记录后缀：必须明确区分“回改屏幕”和“仅更新历史”。
    public static func reviewAdoptionEffect(screen: Bool, history: Bool) -> String {
        if screen { return "→ 已原位换字" }
        if history { return "→ 仅更新历史（已超 2.5s 回改窗口或已上移/离开屏幕）" }
        return "（该句已不在屏幕 / 历史）"
    }

    /// 采纳复核修正：把修正译文原位换到「当前句 / 上一句 / 双车道字幕 / 历史」里的同一句（2026-12-28）。
    /// P1-2：双车道模式也同步屏幕上对应车道的字幕（原实现只改主路/历史，屏幕保持旧错译）。
    /// P2-1：采纳后清除屏幕/车道上的「降级」小标记（历史由 updateCueTarget 自动清）。
    /// 不改 hold / 停留 / 淡入淡出等任何计时，不弹提示；返回是否命中屏幕字幕 / 历史列表。
    @discardableResult
    public func adoptReviewedTranslation(source: String, translation: String, fixed: String,
                                  sentenceID: Int?, revision: Int?) -> (screen: Bool, history: Bool) {
        // 非法修正不得清空已经可读的字幕或覆盖历史。
        guard TranslationText.isUsableTranslation(source: source, target: fixed,
                                                   targetLocale: settings?.targetLocale ?? "zh-Hans") else {
            return (false, false)
        }
        let rev = revision ?? 0
        let now = stage.clock.now()
        var screen = false
        let sameAsCurrent = sentenceID.map { $0 == queue.currentSentenceID }
            ?? CueText.matchesSameCue(source, stage.currentSource)
        if sameAsCurrent, rev == queue.currentSourceRevision,
           Self.canRewriteScreen(fullShownAt: stage.fullShownAt, now: now) {
            stage.currentTarget = fixed
            stage.targetIsProvisional = false
            stage.currentDegraded = false
            queue.currentTargetRevision = max(queue.currentTargetRevision, rev)
            screen = true
        }
        // 已顶到上一句的字幕读者已经读过/正在读：即使 revision 匹配也只改历史，不回改屏幕。
        // P1-2：分开双车道模式按车道字幕里的句号/版本匹配；同样受 2.5s 上屏回改窗口约束。
        for (origin, cap) in stage.laneCaptions {
            let matches: Bool
            if let sid = sentenceID, let capSID = cap.sentenceID {
                matches = capSID == sid
            } else {
                matches = CueText.matchesSameCue(source, cap.source) || CueText.matchesSameCue(cap.source, source)
            }
            guard matches, rev == cap.revision,
                  Self.canRewriteScreen(fullShownAt: cap.fullShownAt, now: now) else { continue }
            stage.patchLane(origin: origin, target: fixed, provisional: false, degraded: false, revision: rev)
            if let lane = coordinator?.lanes[origin],
               sentenceID.map({ lane.sentenceID == $0 }) ?? CueText.matchesSameCue(source, lane.currentSource) {
                if !lane.currentSource.isEmpty {
                    lane.currentTarget = fixed
                    lane.targetIsProvisional = false
                }
                lane.degraded = false
            }
            screen = true
        }
        if !screen, let origin = stage.currentOrigin,
           sentenceID.map({ coordinator?.lanes[origin]?.sentenceID == $0 }) ?? false,
           Self.canRewriteScreen(fullShownAt: stage.fullShownAt, now: now) {
            // 字幕已不在 laneCaptions（例如 keepDisplay=false 后清掉），但主舞台镜像仍是这句时也同步
            stage.currentTarget = fixed
            stage.targetIsProvisional = false
            stage.currentDegraded = false
            screen = true
        }
        var history = false
        if let sid = sentenceID {
            for idx in recorder.cues.indices where recorder.cues[idx].sentenceID == sid {
                // 根因修复：旧 revision 复核不得改写新版本历史行；必须同一 revision + 同源文。
                guard recorder.cues[idx].revision == rev,
                      CueText.matchesSameCue(source, recorder.cues[idx].source) else { continue }
                if recorder.cues[idx].target != fixed {
                    recorder.updateCueTarget(idx, fixed)
                    recorder.cues[idx].revision = rev
                }
                history = true
            }
        } else if let idx = recorder.cues.lastIndex(where: {
            CueText.matchesSameCue(source, $0.source) && $0.revision == rev
        }) {
            if recorder.cues[idx].target != fixed { recorder.updateCueTarget(idx, fixed) }
            history = true
        }
        return (screen, history)
    }
}