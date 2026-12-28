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
}

@MainActor
public final class ProcessGateAdapter {

    public var settings: SettingsStore!
    public var stage: SubtitleStage!
    public var queue: SentenceQueue!
    public var recorder: CueRecorder!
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

    /// 过程验证（识别）：返回修正后的文本；被丢弃返回 nil。`handle(.result)` 与探针共用。
    /// 关掉总开关（或探针挂起）时原样返回。
    public func applyProcessRecognition(_ text: String) -> String? {
        guard processVerification.isActive else { return text }
        let verdict = ProcessVerifier.verifyRecognition(text, locale: settings.sourceLocale)
        switch verdict.action {
        case .fixed(let why):
            if let out = verdict.output, !out.isEmpty, out != text {
                processVerification.record(stage: "识别", text: "\(why) → 已去掉重复尾段")
                RuntimeClock.trace("procverify: 识别 · \(why) → 已修正为「\(out.prefix(24))」")
                return out
            }
            return text
        case .reject(let why):
            processVerification.record(stage: "识别", text: "\(why) → 已丢弃这段")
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
    public func processSegGate(_ text: String) -> ProcSegGate {
        guard processVerification.isActive else { return .pass }
        let verdict = ProcessVerifier.verifySegmentation(text, hasTerminalPunct: ProcessVerifier.hasTerminalPunct(text))
        switch verdict.action {
        case .deferUntilNextBlock(let why):
            RuntimeClock.trace("procverify: 断句 · \(why) → 已并到下一句（暂不定稿）")
            processVerification.record(stage: "断句", text: "\(why) → 已并到下一句")
            return .deferred
        case .fixed(let why):
            if let out = verdict.output {
                let pieces = out.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
                if pieces.count >= 2 {
                    RuntimeClock.trace("procverify: 断句 · \(why) → 已按标点拆开成 \(pieces.count) 句")
                    processVerification.record(stage: "断句", text: "\(why) → 已按标点拆开成 \(pieces.count) 句")
                    return .split(pieces)
                }
            }
            return .pass
        case .ok, .reject:
            return .pass
        }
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
            processVerification.record(stage: "递进翻译", text: "\(why) → 已压回、等定稿")
        }
        return why
    }

    /// 过程验证（定稿翻译）：校验 → ① 重试一次（严格重译）→ ② 兜底机翻 → ③ 取最好的结果上屏 / 都不行保留原文并标「降级」。
    /// 调用方（`requestTranslation(final:)` / `finishTranslate`）在写 cues 与上屏前调用；关掉总开关时原样返回。
    /// `retranslate` / `fallback` 只给探针注入桩用，正常链路走 `engine.translate` / `engine.machineFallback`。
    /// 返回 `flagged`：第一层规则是否曾不通过 / 被修过（给第二层 Transformer 复核做触发依据，2026-12-28）。
    public func processVerifiedFinal(source: String, translation: String, elapsed: Double,
                              countChecked: Bool = true,
                              retranslate: ((String) async -> (String, Double)?)? = nil,
                              fallback: ((String) async -> String?)? = nil) async -> (text: String, elapsed: Double, flagged: Bool) {
        guard processVerification.isActive else { return (translation, elapsed, false) }
        if countChecked { processVerification.countChecked() }
        let src = source.trimmingCharacters(in: .whitespacesAndNewlines)
        var best = translation
        let verdict = ProcessVerifier.verifyFinalTranslation(source: src, translation: translation, targetLocale: settings.targetLocale)
        let problem: String
        switch verdict.action {
        case .ok:
            return (translation, elapsed, false)
        case .fixed(let s), .reject(let s), .deferUntilNextBlock(let s):
            problem = s
        }
        // 只有「重复」这类能原样改好的（带 output）直接采用
        if case .fixed = verdict.action, let out = verdict.output, !out.isEmpty {
            processVerification.record(stage: "定稿翻译", text: "\(problem) → 已当场修正")
            RuntimeClock.trace("procverify: 定稿翻译 · \(problem) → 已当场修正")
            return (out, elapsed, true)
        }
        RuntimeClock.trace("procverify: 定稿翻译 · \(problem) → 开始修正")
        var spent = elapsed

        // ① 重试（严格重译）
        let retry: (String, Double)?
        if let retranslate {
            retry = await retranslate(src)
        } else {
            retry = try? await engine.translate(src)
        }
        if let (r, e) = retry, !r.isEmpty, CueText.normalizedForCompare(r) != CueText.normalizedForCompare(src) {
            spent += e
            if ProcessVerifier.verifyFinalTranslation(source: src, translation: r, targetLocale: settings.targetLocale).isOK {
                processVerification.record(stage: "定稿翻译", text: "\(problem) → 已重译补全")
                RuntimeClock.trace("procverify: 定稿翻译 · \(problem) → 已重译补全")
                return (r, spent, true)
            }
            best = r
        }

        // ② 兜底机翻（不经过 Transformer / 校验重试链）
        let fb: String?
        if let fallback {
            fb = await fallback(src)
        } else {
            fb = await engine.machineFallback(src, timeout: 0.9).map { $0.0 }
        }
        if let f = fb, !f.isEmpty, CueText.normalizedForCompare(f) != CueText.normalizedForCompare(src) {
            if ProcessVerifier.verifyFinalTranslation(source: src, translation: f, targetLocale: settings.targetLocale).isOK {
                processVerification.record(stage: "定稿翻译", text: "\(problem) → 已用兜底机翻补全")
                RuntimeClock.trace("procverify: 定稿翻译 · \(problem) → 已用兜底机翻补全")
                return (f, spent, true)
            }
            if best.isEmpty || CueText.normalizedForCompare(best) == CueText.normalizedForCompare(src) { best = f }
        }

        // ③ 取校验后最好的结果；都不行保留原文并标「降级」（绝不空白 / 静默失败）
        if !best.isEmpty, CueText.normalizedForCompare(best) != CueText.normalizedForCompare(src) {
            processVerification.record(stage: "定稿翻译", text: "\(problem) → 仍不达标，取当前最好结果上屏")
            RuntimeClock.trace("procverify: 定稿翻译 · \(problem) → 取当前最好结果上屏")
            return (best, spent, true)
        }
        processVerification.record(stage: "定稿翻译", text: "\(problem) → 无法修正，保留原文并标「降级」")
        RuntimeClock.trace("procverify: 定稿翻译 · \(problem) → 无法修正，保留原文并标「降级」")
        // 返回原文（调用方据此判为不可用 → 队列走「原文上屏 + 降级」路径，绝不空白）
        return (translation.isEmpty ? src : translation, spent, true)
    }

    // MARK: 过程验证第二层：Transformer 复核（2026-12-28）

    /// 装配复核器依赖闭包：全部弱引用 self、只读现有状态，不改原状态机 / 默认值。
    public func installProcessReviewerWiring() {
        processReviewer.canRun = { [weak self] in self?.reviewAllowedNow ?? false }
        processReviewer.isTranslatorBusy = { [weak self] in self?.engine.isTranslating ?? false }
        processReviewer.modelIsSmall = { [weak self] in (self?.settings.mtTransformerModel ?? .qwen3_0_8b) == .qwen3_0_8b }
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
            self.processVerification.record(stage: "Transformer 复核", text: note)
            var line = "procverify: Transformer 复核 · 已采纳修正 #\(id)（\(req.translation.count)→\(fixed.count) 字，\(Int(ms.rounded()))ms）"
            if !res.screen && !res.history { line += "（该句已不在屏幕 / 历史）" }
            RuntimeClock.trace(line)
        }
        processReviewer.onReject = { [weak self] req, reason in
            guard let self else { return }
            self.processVerification.countReviewed()
            let note = "复核给出的修改未通过校验（\(reason)）→ 已忽略，不改屏"
            self.processVerification.record(stage: "Transformer 复核", text: note)
            let id = req.sentenceID.map { String($0) } ?? "-"
            RuntimeClock.trace("procverify: Transformer 复核 · 修正未采纳 #\(id)（\(reason)）")
        }
        processReviewer.onGiveUp = { [weak self] _, reason in
            RuntimeClock.trace("procverify: Transformer 复核 · 跳过（\(reason)）")
        }
        // 翻译永远优先：翻译真要打 llama-server 前触发钩子 → 取消在途复核（让出单槽）
        engine.setTranslationStartHook { [weak self] in
            Task { @MainActor in self?.processReviewer.cancelActive(reason: "翻译请求开始") }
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

    /// 采纳复核修正：把修正译文原位换到「当前句 / 上一句 / 历史」里的同一句（2026-12-28）。
    /// 不改 hold / 停留 / 淡入淡出等任何计时，不弹提示；返回是否命中屏幕句 / 历史列表。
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
            queue.currentTargetRevision = max(queue.currentTargetRevision, rev)
            screen = true
        } else {
            let sameAsPrevious = sentenceID.map { $0 == queue.previousSentenceID }
                ?? CueText.matchesSameCue(source, stage.previousSource)
            if sameAsPrevious, rev >= queue.previousSourceRevision {
                stage.previousTarget = fixed
                stage.previousTargetIsProvisional = false
                queue.previousTargetRevision = max(queue.previousTargetRevision, rev)
                screen = true
            }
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