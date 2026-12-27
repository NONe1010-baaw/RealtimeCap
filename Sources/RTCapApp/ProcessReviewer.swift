import Foundation

// 过程验证第二层：Transformer 复核（2026-12-28；方案《过程验证-Transformer复核方案.md》§11–§15，v2 已确认口径）
//
// 定位：第一层规则（ProcessVerifier.swift）定稿后「有疑点」的译文，复用当前翻译侧的同一个本机
// Transformer 模型（LocalLLMTranslator / 同一个 llama-server）在翻译空闲空档旁路异步复核：
//   · 没问题 → 模型只回 OK → 什么都不改；
//   · 有修改 → 回复一条完整修正译文 → 二次校验（规则）通过才原位换字（不重淡入、不动计时）；
//   · 任何失败（未就绪 / 超时 / 翻译忙 / 回复不可用 / 校验未过）→ 放弃并记一条日志，屏幕原样不动。
//
// 硬约束：
//   · 不占 LLMGate、不走翻译缓存 / 单飞，不计 transformerLatencyMs / lastRoute / mtSwitch —— 绝不拖慢翻译；
//   · 翻译请求真要打 llama-server 前（LocalLLMTranslator.onTranslationStart）立刻取消在途复核（翻译永远优先）；
//   · 只要翻译没走 Transformer（fallback_only / auto_fallback 已切兜底 / 模拟延迟 RTCAP_SIM_TRANSFORMER_MS>0）
//     或总开关 / 二级开关（processReviewEnabled）关掉 → 整层不触发；
//   · 只写 AppModel 的 currentTarget / previousTarget / cues / SubtitleLog，不碰识别、翻译、切句、hold 计时。
//
// 数值口径（方案 §14 默认值；要调整只改这里的 static let，并同步方案文档）：
//   · 疑点句触发规则：规则曾不通过/被修过；含数字；长句（≥32 字符或 ≥12 词）；含专名；每 5 句抽 1 句。
//   · 空档等待 ≤0.5s（50ms 轮询）；复核超时：0.8B 1.5s / 4B 3.0s；同时在途 ≤1。
//   · 修正采纳校验：非空、≠原译文、非解释、长度比 0.5–2.0、ProcessVerifier.verifyFinalTranslation == .ok。

@MainActor
final class ProcessReviewer {

    // MARK: 阈值（方案 §14 默认口径）

    static let longSourceChars = 32
    static let longSourceWords = 12
    static let sampleEvery = 5
    static let idleWaitLimit = 0.5
    static let idlePollInterval = 0.05
    static let timeoutSmall = 1.5
    static let timeoutBig = 3.0
    static let adoptMinRatio = 0.5
    static let adoptMaxRatio = 2.0

    // MARK: 数据

    /// 一条待复核的定稿译文。index 从 1 起（定稿句序号，抽样用：index % 5 == 0）。
    struct Request: Sendable {
        let source: String
        let translation: String
        let sentenceID: Int?
        let revision: Int?
        let ruleFlagged: Bool
        let index: Int
    }

    /// 模型回复的解析结果。
    enum ParsedReply: Equatable, Sendable {
        case passed
        case correction(String)
        case unusable(String)

        var label: String {
            switch self {
            case .passed: return "pass"
            case .correction(let t): return "corr(\(t))"
            case .unusable(let why): return "unusable(\(why))"
            }
        }
    }

    // MARK: 依赖闭包（AppModel.installProcessReviewerWiring 注入；探针可临时替换）

    var canRun: () -> Bool = { false }
    var isTranslatorBusy: () -> Bool = { false }
    var modelIsSmall: () -> Bool = { true }
    var currentTargetLocale: () -> String = { "zh-Hans" }
    var invoke: @Sendable (String, String) async throws -> (raw: String, ms: Double) = { _, _ in ("OK", 0) }
    var onPass: (Request, Double) -> Void = { _, _ in }
    var onAdopt: (Request, String, Double) -> Void = { _, _, _ in }
    var onReject: (Request, String) -> Void = { _, _ in }
    var onGiveUp: (Request, String) -> Void = { _, _ in }

    // MARK: 状态

    private var activeTask: Task<Void, Never>?
    private var activeID = UUID()

    /// 是否有在途复核（探针等待用）。
    var isBusy: Bool { activeTask != nil }

    private func isActive(_ id: UUID) -> Bool { activeID == id }

    private func clearActive(_ id: UUID) {
        guard activeID == id else { return }
        activeTask = nil
        activeID = UUID()
    }

    // MARK: 触发规则（纯静态，方案 §11.2）

    /// 原文/译文含数字（阿拉伯数字）。
    static func containsDigit(_ s: String) -> Bool { ProcessVerifier.containsDigit(s) }

    /// 长句：字符 ≥32 或词（按空白切）≥12。
    static func isLongSentence(_ source: String) -> Bool {
        let s = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count >= longSourceChars { return true }
        return s.split(whereSeparator: { $0.isWhitespace }).count >= longSourceWords
    }

    /// 专名：首词之后出现「大写字母 + 至少 2 个小写字母」开头的 token（`I'm` 这种缩写不算）。
    static func hasProperNoun(_ source: String) -> Bool {
        let tokens = source.split(whereSeparator: { $0.isWhitespace })
        guard tokens.count > 1 else { return false }
        let re = try! NSRegularExpression(pattern: #"^[A-Z][a-z]{2,}"#)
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
    static func shouldReview(source: String, translation: String, ruleFlagged: Bool, index: Int) -> Bool {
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
    static func parseReply(_ raw: String) -> ParsedReply {
        let t = LocalLLMTranslator.clean(raw)
        let letters = String(t.lowercased().unicodeScalars.filter { CharacterSet.letters.contains($0) }.map { Character($0) })
        if !letters.isEmpty, letters == "ok" { return .passed }
        if t.count <= 6, t.lowercased().hasPrefix("ok") { return .passed }
        if t.isEmpty { return .unusable("空回复") }
        if looksLikeExplanation(t) { return .unusable("像解释不像译文") }
        return .correction(t)
    }

    /// 像解释不像译文：常见说明性措辞，或 OK 开头的长句。
    static func looksLikeExplanation(_ s: String) -> Bool {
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
    static func validateCorrection(source: String, original: String, candidate: String,
                                   targetLocale: String) -> String? {
        let c = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        if c.isEmpty { return "空译文" }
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

    /// 提交一条候选：门禁 + 触发规则都过了才真正发；在途最多 1 条（新句顶掉旧句）。
    func consider(_ req: Request) {
        guard canRun() else { return }
        guard Self.shouldReview(source: req.source, translation: req.translation,
                                ruleFlagged: req.ruleFlagged, index: req.index) else { return }
        start(req)
    }

    private func start(_ req: Request) {
        cancelActive(reason: "新句覆盖旧句")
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
            // 2) 发复核请求 + 超时（0.8B 1.5s / 4B 3.0s）
            let timeout = self.modelIsSmall() ? Self.timeoutSmall : Self.timeoutBig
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
        case .unusable(let why):
            finishGiveUp(req, why, id)
        case .correction(let text):
            if let reason = Self.validateCorrection(source: req.source, original: req.translation,
                                                    candidate: text, targetLocale: currentTargetLocale()) {
                clearActive(id)
                onReject(req, reason)
            } else {
                clearActive(id)
                onAdopt(req, text, ms)
            }
        }
    }

    private func finishGiveUp(_ req: Request, _ reason: String, _ id: UUID) {
        guard isActive(id) else { return }
        clearActive(id)
        onGiveUp(req, reason)
    }

    /// 取消在途复核（翻译请求开始 / 新句覆盖旧句）。旧结果一律丢弃，不改屏、不计统计。
    func cancelActive(reason: String) {
        guard let t = activeTask else { return }
        t.cancel()
        activeTask = nil
        activeID = UUID()
        TranslationEngine.writeLog("procverify: Transformer 复核 · 取消在途复核（\(reason)）")
    }

    /// 探针用：清掉在途任务（不计日志）。
    func resetStateForProbe() {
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
final class ReviewProbeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _n = 0
    var n: Int { lock.lock(); defer { lock.unlock() }; return _n }
    func inc() { lock.lock(); _n += 1; lock.unlock() }
}

extension AppModel {
    /// RTCAP_REVIEWPROBE 验收探针（verify-review.sh 断言 `reviewprobe:` 日志）：8 步。
    /// 只改探针隔离副本里的状态；桩替换的闭包在最后全部恢复；不改用户 defaults（pv 开关会写，但副本独立 domain）。
    func runReviewProbe() {
        Task { @MainActor in
            let r = processReviewer
            let pv = processVerification
            func log(_ s: String) { TranslationEngine.writeLog("reviewprobe: " + s) }
            @MainActor func settle(_ maxMs: Int = 1500) async {
                let t0 = Date()
                while r.isBusy, Date().timeIntervalSince(t0) < Double(maxMs) / 1000 {
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
            }

            // 保存原闭包，最后恢复
            let savedInvoke = r.invoke
            let savedBusy = r.isTranslatorBusy
            let savedCanRun = r.canRun
            let savedSmall = r.modelIsSmall
            let savedLocale = r.currentTargetLocale
            let savedPass = r.onPass
            let savedAdopt = r.onAdopt
            let savedReject = r.onReject
            let savedGiveUp = r.onGiveUp
            let savedPVEnabled = pv.enabled
            let savedReviewEnabled = pv.reviewEnabled
            let savedSim = UserDefaults.standard.object(forKey: LocalLLMTranslator.simKey)
            @MainActor func restore() {
                r.resetStateForProbe()
                r.invoke = savedInvoke
                r.isTranslatorBusy = savedBusy
                r.canRun = savedCanRun
                r.modelIsSmall = savedSmall
                r.currentTargetLocale = savedLocale
                r.onPass = savedPass
                r.onAdopt = savedAdopt
                r.onReject = savedReject
                r.onGiveUp = savedGiveUp
                pv.enabled = savedPVEnabled
                pv.reviewEnabled = savedReviewEnabled
                engine.probeForceTransformerInactive = false
                if let v = savedSim { UserDefaults.standard.set(v, forKey: LocalLLMTranslator.simKey) }
                else { UserDefaults.standard.removeObject(forKey: LocalLLMTranslator.simKey) }
                reviewProbeClear()
                self.reviewProbeResetIndex()
            }

            pv.suspendedForProbe = false
            self.engine.probeForceTransformerInactive = false
            UserDefaults.standard.removeObject(forKey: LocalLLMTranslator.simKey)

            // ① 触发规则
            let plain = ProcessReviewer.shouldReview(source: "Hello there.", translation: "你好。",
                                                     ruleFlagged: false, index: 1)
            let sample5 = ProcessReviewer.shouldReview(source: "Hello there.", translation: "你好。",
                                                       ruleFlagged: false, index: 5)
            let flagged = ProcessReviewer.shouldReview(source: "Hello there.", translation: "你好。",
                                                       ruleFlagged: true, index: 1)
            let digit = ProcessReviewer.shouldReview(source: "The meeting starts at 3:30.",
                                                     translation: "会议三点半开始。",
                                                     ruleFlagged: false, index: 1)
            let long = ProcessReviewer.shouldReview(
                source: "we went down to the river and then we walked along the path",
                translation: "我们一路走到河边又沿着小路走。", ruleFlagged: false, index: 1)
            let proper = ProcessReviewer.shouldReview(source: "we met Alice near the river.",
                                                     translation: "我们在河边遇到爱丽丝。",
                                                     ruleFlagged: false, index: 1)
            let contraction = ProcessReviewer.shouldReview(source: "I'm fine and it's ok.",
                                                           translation: "我没事，还行。",
                                                           ruleFlagged: false, index: 1)
            log("rules plain=\(plain ? 1 : 0) sample5=\(sample5 ? 1 : 0) flagged=\(flagged ? 1 : 0)"
                + " digit=\(digit ? 1 : 0) long=\(long ? 1 : 0) proper=\(proper ? 1 : 0)"
                + " contraction=\(contraction ? 1 : 0)")

            // ② 回复解析
            let pOK = ProcessReviewer.parseReply("OK")
            let pOK2 = ProcessReviewer.parseReply("  ok。\n")
            let pCorr = ProcessReviewer.parseReply("会议明天下午 3:30 开始。")
            let pEmpty = ProcessReviewer.parseReply("   ")
            let pExpl = ProcessReviewer.parseReply("译文没有问题，无需修改。")
            log("parse ok=\(pOK.label) ok2=\(pOK2.label) corr=\(pCorr.label) empty=\(pEmpty.label) explanation=\(pExpl.label)")

            // ③a 桩回 OK（通过）：复核 +1、不采纳、无最近修正
            pv.enabled = true
            pv.reviewEnabled = true
            self.reviewProbeClear()
            pv.resetForProbe()
            r.resetStateForProbe()
            self.reviewProbeResetIndex()
            r.isTranslatorBusy = { false }
            r.currentTargetLocale = { "zh-Hans" }
            r.invoke = { _, _ in ("OK", 12) }
            self.reviewProbeSetCurrent(source: "Hello there.", translation: "你好。", sentenceID: 800, revision: 1)
            self.scheduleTranslationReview(source: "Hello there.", translation: "你好。",
                                           sentenceID: 800, revision: 1, ruleFlagged: true)
            await settle()
            log("pass reviewed=\(pv.reviewedCount) adopted=\(pv.adoptedCount) recent=\(pv.recent.count)")

            // ③b 桩回合法修正（当前句 3:30 漏了 → 补全）：当前句 + 历史都换字，采纳 +1，最近修正记一条
            self.reviewProbeClear()
            pv.resetForProbe()
            self.reviewProbeResetIndex()
            let srcB = "The meeting starts at 3:30 tomorrow afternoon."
            let badB = "会议明天下午开始。"
            let fixB = "会议明天下午 3:30 开始。"
            self.reviewProbeSetCurrent(source: srcB, translation: badB, sentenceID: 777, revision: 1)
            self.reviewProbeAppendCue(source: srcB, target: badB, sentenceID: 777, revision: 1)
            r.invoke = { _, _ in (fixB, 18) }
            self.scheduleTranslationReview(source: srcB, translation: badB,
                                           sentenceID: 777, revision: 1, ruleFlagged: true)
            await settle()
            let screenOK = self.currentTarget == fixB
            let historyOK = self.reviewProbeCueTarget(sentenceID: 777) == fixB
            log("adopt screen=\(screenOK ? 1 : 0) history=\(historyOK ? 1 : 0) adopted=\(pv.adoptedCount)"
                + " recent=\(pv.recent.first?.text ?? "-")")

            // ③c 桩回非法修正（目标是中文却回法语）：校验拒绝、当前句不动、采纳不增、最近修正记「未通过校验」
            self.reviewProbeClear()
            pv.resetForProbe()
            self.reviewProbeResetIndex()
            let origC = "会议将会在明天下午三点正式开始。"
            let frC = "Réunion demain après-midi."
            self.reviewProbeSetCurrent(source: srcB, translation: origC, sentenceID: 778, revision: 1)
            r.invoke = { _, _ in (frC, 15) }
            self.scheduleTranslationReview(source: srcB, translation: origC,
                                           sentenceID: 778, revision: 1, ruleFlagged: true)
            await settle()
            let unchanged = self.currentTarget == origC
            let rejectedNote = pv.recent.first?.text ?? "-"
            log("reject targetUnchanged=\(unchanged ? 1 : 0) adopted=\(pv.adoptedCount) recent=\(rejectedNote)")

            // ④ 翻译忙（isTranslatorBusy 恒 true）→ 等 0.5s 空档放弃，不调模型、不动统计
            self.reviewProbeClear()
            pv.resetForProbe()
            self.reviewProbeResetIndex()
            let busyCalls = ReviewProbeCounter()
            r.isTranslatorBusy = { true }
            r.invoke = { _, _ in busyCalls.inc(); return ("OK", 10) }
            self.reviewProbeSetCurrent(source: srcB, translation: badB, sentenceID: 801, revision: 1)
            let reviewedBeforeBusy = pv.reviewedCount
            self.scheduleTranslationReview(source: srcB, translation: badB,
                                           sentenceID: 801, revision: 1, ruleFlagged: true)
            await settle(2000)
            r.isTranslatorBusy = { false }
            let skipped = !r.isBusy && busyCalls.n == 0
            log("busy skipped=\(skipped ? 1 : 0) calls=\(busyCalls.n)"
                + " reviewedUnchanged=\(pv.reviewedCount == reviewedBeforeBusy ? 1 : 0)")

            // ⑤ 慢复核（0.4s）被新句取消 → 旧结果不写屏、统计不变
            self.reviewProbeClear()
            pv.resetForProbe()
            self.reviewProbeResetIndex()
            self.reviewProbeSetCurrent(source: srcB, translation: badB, sentenceID: 900, revision: 1)
            r.invoke = { _, _ in
                try await Task.sleep(nanoseconds: 400_000_000)
                return (fixB, 400)
            }
            self.scheduleTranslationReview(source: srcB, translation: badB,
                                           sentenceID: 900, revision: 1, ruleFlagged: true)
            try? await Task.sleep(nanoseconds: 60_000_000)
            self.reviewProbeSetCurrent(source: "Next sentence.", translation: "下一句。", sentenceID: 901, revision: 1)
            r.cancelActive(reason: "新句覆盖旧句")
            try? await Task.sleep(nanoseconds: 500_000_000)
            let staleOK = self.currentTarget == "下一句。"
            log("stale staleNotApplied=\(staleOK ? 1 : 0) reviewedDelta=\(pv.reviewedCount) adoptedDelta=\(pv.adoptedCount)")

            // ⑥ 门禁：总开关关 / 二级开关关 / 非 Transformer 通道 / 模拟延迟 → 都不发复核
            self.reviewProbeClear()
            pv.resetForProbe()
            self.reviewProbeResetIndex()
            let gateCalls = ReviewProbeCounter()
            r.isTranslatorBusy = { false }
            r.invoke = { _, _ in gateCalls.inc(); return ("OK", 5) }
            self.reviewProbeSetCurrent(source: srcB, translation: badB, sentenceID: 910, revision: 1)

            var mark = 0
            pv.enabled = false
            self.scheduleTranslationReview(source: srcB, translation: badB, sentenceID: 910, revision: 1, ruleFlagged: true)
            await settle(100)
            let disabledCalls = gateCalls.n - mark; mark = gateCalls.n
            pv.enabled = true

            pv.reviewEnabled = false
            self.scheduleTranslationReview(source: srcB, translation: badB, sentenceID: 911, revision: 1, ruleFlagged: true)
            await settle(100)
            let subOffCalls = gateCalls.n - mark; mark = gateCalls.n
            pv.reviewEnabled = true

            self.engine.probeForceTransformerInactive = true
            self.scheduleTranslationReview(source: srcB, translation: badB, sentenceID: 912, revision: 1, ruleFlagged: true)
            await settle(100)
            let fallbackCalls = gateCalls.n - mark; mark = gateCalls.n
            self.engine.probeForceTransformerInactive = false

            UserDefaults.standard.set(1500, forKey: LocalLLMTranslator.simKey)
            self.scheduleTranslationReview(source: srcB, translation: badB, sentenceID: 913, revision: 1, ruleFlagged: true)
            await settle(100)
            let simCalls = gateCalls.n - mark
            if let v = savedSim { UserDefaults.standard.set(v, forKey: LocalLLMTranslator.simKey) }
            else { UserDefaults.standard.removeObject(forKey: LocalLLMTranslator.simKey) }

            log("gates disabledCalls=\(disabledCalls) subOffCalls=\(subOffCalls) fallbackCalls=\(fallbackCalls)"
                + " simCalls=\(simCalls) reviewedUnchanged=\(pv.reviewedCount == 0 ? 1 : 0)")

            // ⑦ 真模型冒烟（llama-server 在线时）：好译文应 pass；漏 3:30 的译文给出 corr/adopt 或 skip
            self.reviewProbeClear()
            pv.resetForProbe()
            self.reviewProbeResetIndex()
            r.isTranslatorBusy = { [weak self] in self?.engine.isTranslating ?? false }
            r.invoke = { [weak self] s, t in
                guard let self else { throw LocalLLMTranslator.ReviewError.notReady("app 释放") }
                return try await self.engine.reviewTranslation(source: s, translation: t)
            }
            var liveOutcome = "none"
            r.onPass = { req, ms in savedPass(req, ms); liveOutcome = "pass" }
            r.onAdopt = { req, fixed, ms in savedAdopt(req, fixed, ms); liveOutcome = "corr/adopt" }
            r.onReject = { req, why in savedReject(req, why); liveOutcome = "corr/reject" }
            r.onGiveUp = { req, why in savedGiveUp(req, why); liveOutcome = "skip(\(why))" }

            let goodSrc = "Hello there."
            let goodT = "你好。"
            self.reviewProbeSetCurrent(source: goodSrc, translation: goodT, sentenceID: 950, revision: 1)
            self.scheduleTranslationReview(source: goodSrc, translation: goodT,
                                           sentenceID: 950, revision: 1, ruleFlagged: true)
            await settle(6000)
            log("live good=\(liveOutcome)")

            liveOutcome = "none"
            self.reviewProbeSetCurrent(source: srcB, translation: badB, sentenceID: 951, revision: 1)
            self.reviewProbeResetIndex()
            self.scheduleTranslationReview(source: srcB, translation: badB,
                                           sentenceID: 951, revision: 1, ruleFlagged: true)
            await settle(6000)
            log("live bad=\(liveOutcome)")

            restore()
            log("done")
        }
    }
}