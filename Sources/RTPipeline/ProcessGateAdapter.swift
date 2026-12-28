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
    /// 复核抽样计数（从 1 起；每 5 句抽 1 句）。
    public var reviewIndexCounter = 0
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
    public func applyProcessRecognition(_ text: String) -> String? {
        guard processVerification.isActive else { return text }
        let verdict = ProcessVerifier.verifyRecognition(text, locale: settings.sourceLocale)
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
                               isReplayCandidate: Bool = false) -> ProcSegGate {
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
        // HV-33 B-4：过程验证层不再按标点拆句/延后碎句/折叠重复/超长截尾——
        // 句界由桥端 sentenceKey 唯一权威，验证只做质量观测/告警，不改写边界。
        let verdict = ProcessVerifier.verifySegmentation(text, hasTerminalPunct: ProcessVerifier.hasTerminalPunct(text))
        if case .deferUntilNextBlock(let why) = verdict.action {
            RuntimeClock.trace("procverify: 断句告警 · \(why)")
        } else if case .fixed(let why) = verdict.action {
            RuntimeClock.trace("procverify: 断句告警 · \(why)（不改写边界）")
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
            let nonEmpty = !orig.isEmpty && CueText.normalizedForCompare(orig) != CueText.normalizedForCompare(src)
            return TranslationOutcome(text: translation, elapsed: elapsed, route: .transformer,
                                      valid: nonEmpty, degraded: false, flagged: false)
        }
        if countChecked { processVerification.countChecked() }
        let pol = policy ?? VerificationPolicy(enabled: true)
        func isUsable(_ t: String) -> Bool {
            let c = t.trimmingCharacters(in: .whitespacesAndNewlines)
            return !c.isEmpty && CueText.normalizedForCompare(c) != CueText.normalizedForCompare(src)
        }
        let verdict = ProcessVerifier.verifyFinalTranslation(source: src, translation: translation, targetLocale: settings.targetLocale)
        let problem: String
        switch verdict.action {
        case .ok:
            if isUsable(orig) { processVerification.recordTranslatedNonEmpty(); processVerification.recordTranslatedValid() }
            return TranslationOutcome(text: translation, elapsed: elapsed, route: .transformer,
                                      valid: true, degraded: false, flagged: false)
        case .fixed(let s), .reject(let s), .deferUntilNextBlock(let s):
            problem = s
        }
        // 规则能当场改好的（重复折叠等）直接采用
        if case .fixed = verdict.action, let out = verdict.output, isUsable(out) {
            processVerification.record(stage: "定稿翻译", text: "\(problem) → 已当场修正", kind: .fixed)
            RuntimeClock.trace("procverify: 定稿翻译 · \(problem) → 已当场修正")
            processVerification.recordTranslatedNonEmpty(); processVerification.recordTranslatedValid()
            return TranslationOutcome(text: out, elapsed: elapsed, route: .transformer,
                                      valid: true, degraded: false, flagged: true, fixedByRule: true,
                                      note: problem)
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
                        return TranslationOutcome(text: out, elapsed: spent, route: .transformer,
                                                  valid: true, degraded: false, flagged: true,
                                                  normalRetryUsed: true, note: problem)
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
                    return TranslationOutcome(text: r, elapsed: spent, route: .transformer,
                                              valid: true, degraded: false, flagged: true,
                                              normalRetryUsed: ordinaryRetryUsed, strictRetryUsed: true,
                                              note: problem)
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
                return TranslationOutcome(text: f, elapsed: spent, route: .machineFallback,
                                          valid: true, degraded: false, flagged: true,
                                          normalRetryUsed: ordinaryRetryUsed, strictRetryUsed: strictUsed,
                                          fallbackMachineUsed: true, note: problem)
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
                                      fallbackMachineUsed: fb != nil, note: problem)
        }
        processVerification.record(stage: "定稿翻译", text: "\(problem) → 无法修正，保留原文并标「降级」", kind: .failed)
        RuntimeClock.trace("procverify: 定稿翻译 · \(problem) → 无法修正，保留原文并标「降级」")
        processVerification.recordDegraded()
        return TranslationOutcome(text: orig.isEmpty ? src : orig, elapsed: spent,
                                  route: .sourceFallback, valid: false, degraded: true, flagged: true,
                                  normalRetryUsed: ordinaryRetryUsed, strictRetryUsed: strictUsed,
                                  fallbackMachineUsed: fb != nil, note: problem)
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
        processReviewer.canRun = { [weak self] in self?.reviewAllowedNow ?? false }
        processReviewer.isTranslatorBusy = { [weak self] in
            guard let self else { return false }
            // 复核用独立 4B 服务端时不和翻译抢同一个 llama-server，不需要等翻译空闲
            if !self.engine.reviewSharesTranslationServer { return false }
            return self.engine.isTranslating
        }
        processReviewer.modelIsSmall = { [weak self] in
            // 复核固定优先用 4B（独立服务端）→ 按「大模型超时」算
            guard let self else { return true }
            return !self.engine.reviewerUsesBigModel
        }
        processReviewer.currentTargetLocale = { [weak self] in self?.settings.targetLocale ?? "zh-Hans" }
        processReviewer.invoke = { [weak self] source, translation in
            guard let self else { throw LocalLLMTranslator.ReviewError.notReady("engine 已释放") }
            return try await self.engine.reviewTranslation(source: source, translation: translation)
        }
        processReviewer.onPass = { [weak self] req, ms in
            guard let self else { return }
            self.processVerification.countReviewed()
            let id = req.sentenceID.map { String($0) } ?? "-"
            RuntimeClock.trace("procverify: Transformer 复核 · 通过 #\(id)（\(Int(ms.rounded()))ms）")
        }
        processReviewer.onAdopt = { [weak self] req, fixed, ms in
            guard let self else { return }
            self.processVerification.countReviewed()
            self.processVerification.countAdopted()
            let res = self.adoptReviewedTranslation(source: req.source, translation: req.translation,
                                                    fixed: fixed, sentenceID: req.sentenceID, revision: req.revision)
            let id = req.sentenceID.map { String($0) } ?? "-"
            let note = "定稿译文经复核已修正（\(req.translation.count)→\(fixed.count) 字）→ 已原位换字"
            self.processVerification.record(stage: "Transformer 复核", text: note, kind: .fixed)
            var line = "procverify: Transformer 复核 · 已采纳修正 #\(id)（\(req.translation.count)→\(fixed.count) 字，\(Int(ms.rounded()))ms）"
            if !res.screen && !res.history { line += "（该句已不在屏幕 / 历史）" }
            RuntimeClock.trace(line)
        }
        processReviewer.onReject = { [weak self] req, reason in
            guard let self else { return }
            self.processVerification.countReviewed()
            self.processVerification.recordReviewRejected()
            let note = "复核给出的修改未通过校验（\(reason)）→ 已忽略，不改屏"
            self.processVerification.record(stage: "Transformer 复核", text: note, kind: .ignored)
            let id = req.sentenceID.map { String($0) } ?? "-"
            RuntimeClock.trace("procverify: Transformer 复核 · 修正未采纳 #\(id)（\(reason)）")
        }
        processReviewer.onGiveUp = { [weak self] _, reason in
            RuntimeClock.trace("procverify: Transformer 复核 · 跳过（\(reason)）")
        }
        // 只有复核和翻译共用同一个 llama-server（例如当前翻译模型本身就是 4B）时，翻译开始才取消在途复核；
        // 默认 0.8B 翻译 + 4B 独立复核 → 互不抢占，不再取消（F1）。
        engine.setTranslationStartHook { [weak self] in
            Task { @MainActor in
                guard let self, self.engine.reviewSharesTranslationServer else { return }
                self.processReviewer.cancelActive(reason: "翻译请求开始")
            }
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

    /// 定稿译文出来后按触发规则排一次旁路复核（只排队，不阻塞、不改本次返回；2026-12-28）。
    /// 触发规则见 `ProcessReviewer.shouldReview`；去重键 "句号#版本"（无句号不去重）。
    public func scheduleTranslationReview(source: String, translation: String, sentenceID: Int?,
                                  revision: Int?, ruleFlagged: Bool) {
        guard reviewAllowedNow else { return }
        let src = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let tgt = translation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !src.isEmpty, !tgt.isEmpty,
              CueText.normalizedForCompare(src) != CueText.normalizedForCompare(tgt) else { return }
        if let sid = sentenceID {
            let key = "\(sid)#\(revision ?? -1)"
            if reviewScheduledKeys.contains(key) { return }
            if reviewScheduledKeys.count > 256 { reviewScheduledKeys.removeAll() }
            reviewScheduledKeys.insert(key)
        }
        reviewIndexCounter += 1
        let req = ProcessReviewer.Request(source: src, translation: tgt, sentenceID: sentenceID,
                                          revision: revision, ruleFlagged: ruleFlagged,
                                          index: reviewIndexCounter)
        processReviewer.consider(req)
    }

    /// 采纳复核修正：把修正译文原位换到「当前句 / 上一句 / 双车道字幕 / 历史」里的同一句（2026-12-28）。
    /// P1-2：双车道模式也同步屏幕上对应车道的字幕（原实现只改主路/历史，屏幕保持旧错译）。
    /// P2-1：采纳后清除屏幕/车道上的「降级」小标记（历史由 updateCueTarget 自动清）。
    /// 不改 hold / 停留 / 淡入淡出等任何计时，不弹提示；返回是否命中屏幕字幕 / 历史列表。
    @discardableResult
    public func adoptReviewedTranslation(source: String, translation: String, fixed: String,
                                  sentenceID: Int?, revision: Int?) -> (screen: Bool, history: Bool) {
        let rev = revision ?? 0
        var screen = false
        let sameAsCurrent = sentenceID.map { $0 == queue.currentSentenceID }
            ?? CueText.matchesSameCue(source, stage.currentSource)
        if sameAsCurrent, rev >= queue.currentSourceRevision {
            stage.currentTarget = fixed
            stage.targetIsProvisional = false
            stage.currentDegraded = false
            queue.currentTargetRevision = max(queue.currentTargetRevision, rev)
            screen = true
        } else {
            let sameAsPrevious = sentenceID.map { $0 == queue.previousSentenceID }
                ?? CueText.matchesSameCue(source, stage.previousSource)
            if sameAsPrevious, rev >= queue.previousSourceRevision,
               stage.setPreviousTarget(fixed, provisional: false, degraded: false) {
                queue.previousTargetRevision = max(queue.previousTargetRevision, rev)
                screen = true
            }
        }
        // P1-2：分开双车道模式按车道字幕里的句号/版本匹配，原位换字并清降级
        for (origin, cap) in stage.laneCaptions {
            let matches: Bool
            if let sid = sentenceID, let capSID = cap.sentenceID {
                matches = capSID == sid
            } else {
                matches = CueText.matchesSameCue(source, cap.source) || CueText.matchesSameCue(cap.source, source)
            }
            guard matches, rev >= cap.revision else { continue }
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
           sentenceID.map({ coordinator?.lanes[origin]?.sentenceID == $0 }) ?? false {
            // 字幕已不在 laneCaptions（例如 keepDisplay=false 后清掉），但主舞台镜像仍是这句时也同步
            stage.currentTarget = fixed
            stage.targetIsProvisional = false
            stage.currentDegraded = false
            screen = true
        }
        var history = false
        if let sid = sentenceID {
            for idx in recorder.cues.indices where recorder.cues[idx].sentenceID == sid {
                if recorder.cues[idx].target != fixed {
                    recorder.updateCueTarget(idx, fixed)
                    recorder.cues[idx].revision = max(recorder.cues[idx].revision, rev)
                }
                history = true
            }
        } else if let idx = recorder.cues.lastIndex(where: { CueText.matchesSameCue(source, $0.source) }) {
            if recorder.cues[idx].target != fixed { recorder.updateCueTarget(idx, fixed) }
            history = true
        }
        return (screen, history)
    }
}