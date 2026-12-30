import AppKit
import AVFoundation
import Foundation
import RTCore
import SwiftUI
import RTModel
import RTASR
import RTTranslation
import RTStyle
import RTVerify
import RTPipeline
import RTUI

@MainActor
extension ProbeHost {
    // MARK: Transformer 复核探针辅助（RTCAP_REVIEWPROBE 专用；不影响正常流程）

    public func reviewProbeResetIndex() { reviewIndexCounter = 0; resetReviewBudgetForProbe() }

    public func reviewProbeSetCurrent(source: String, translation: String, sentenceID: Int, revision: Int) {
        currentSource = source
        currentTarget = translation
        currentSentenceID = sentenceID
        currentSourceRevision = revision
        currentTargetRevision = revision
        targetIsProvisional = false
        // 桩注入的是“刚完整上屏的当前句”：与真实 final 上屏一致记录 fullShownAt，
        // 否则 2.5s 复核回改窗口会把它误判为已超时（探针应覆盖窗口内回改路径）。
        pipeline.stage.fullShownAt = RuntimeClock.now()
    }

    public func reviewProbeClear() {
        currentSource = ""
        currentTarget = ""
        currentSentenceID = nil
        currentSourceRevision = 0
        currentTargetRevision = 0
        targetIsProvisional = false
        previousSource = ""
        previousTarget = ""
        previousSentenceID = nil
        previousSourceRevision = 0
        previousTargetRevision = 0
        previousTargetIsProvisional = false
        pipeline.stage.clearLanes()
        pipeline.stage.currentDegraded = false
        pipeline.stage.previousDegraded = false
        cues = []
        reviewScheduledKeys = []
    }

    public func reviewProbeSetLane(origin: CaptureSourceTag, source: String, target: String,
                                   sentenceID: Int, revision: Int, degraded: Bool) {
        pipeline.stage.updateLane(origin: origin, source: source, target: target, provisional: false,
                                  degraded: degraded, sentenceID: sentenceID, revision: revision)
        cues.append(Cue(source: source, target: target, isFinal: true, sentenceID: sentenceID,
                        revision: revision, origin: origin, degraded: degraded))
    }

    public func reviewProbeAppendCue(source: String, target: String, sentenceID: Int, revision: Int) {
        cues.append(Cue(source: source, target: target, isFinal: true, sentenceID: sentenceID, revision: revision))
    }

    public func reviewProbeCueTarget(sentenceID: Int) -> String? {
        cues.first(where: { $0.sentenceID == sentenceID })?.target
    }

    public func reviewProbeDropCue(sentenceID: Int) {
        cues.removeAll { $0.sentenceID == sentenceID }
    }
}

extension ProbeHost {
    /// RTCAP_REVIEWPROBE 验收探针（verify-review.sh 断言 `reviewprobe:` 日志）：8 步。
    /// 只改探针隔离副本里的状态；桩替换的闭包在最后全部恢复；不改用户 defaults（pv 开关会写，但副本独立 domain）。
    public func runReviewProbe() {
        Task { @MainActor in
            let r = processReviewer
            let pv = processVerification
            func log(_ s: String) { Log.write("reviewprobe: " + s) }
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
                r.busyWaitLimit = ProcessReviewer.requestTTL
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

            // ①-B-4 复核模型可选矩阵 + 选择持久化/日志（不改主翻译模型）
            let autoBig = ReviewModelService.resolve(choice: .auto, translationModel: .qwen3_0_8b, hasBigModel: true)
            let autoSmall = ReviewModelService.resolve(choice: .auto, translationModel: .qwen3_0_8b, hasBigModel: false)
            let same = ReviewModelService.resolve(choice: .sameAsTranslation, translationModel: .qwen3_0_8b, hasBigModel: true)
            let missing = ReviewModelService.resolve(choice: .qwen3_4b, translationModel: .qwen3_0_8b, hasBigModel: false)
            log("modelmatrix auto_big=\(autoBig.model.rawValue) auto_big_shared=\(autoBig.sharesTranslationServer ? 1 : 0)"
                + " auto_small=\(autoSmall.model.rawValue) same=\(same.model.rawValue) same_shared=\(same.sharesTranslationServer ? 1 : 0)"
                + " missing_fallback=\(missing.missingBigModelFallback ? 1 : 0) missing_model=\(missing.model.rawValue)"
                + " key_random=\(LocalLLMTranslator.key8089 != "rtcap-local" ? 1 : 0)")
            let savedChoice = pv.reviewModelChoice
            pv.reviewModelChoice = .sameAsTranslation
            let persistedChoice = UserDefaults.standard.string(forKey: ProcessReviewModelChoice.defaultsKey) ?? "-"
            pv.reviewModelChoice = savedChoice
            log("choice persist=\(persistedChoice) restored=\(pv.reviewModelChoice.rawValue)")

            // ① 触发规则
            let plain = ProcessReviewer.shouldReview(source: "Hello there.", translation: "你好。",
                                                     ruleFlagged: false, index: 1)
            let sample5 = ProcessReviewer.shouldReview(source: "Hello there.", translation: "你好。",
                                                       ruleFlagged: false, index: 5)
            let flagged = ProcessReviewer.shouldReview(source: "Hello there.", translation: "你好。",
                                                       ruleFlagged: true, index: 1)
            let digit = ProcessReviewer.shouldReview(source: "The meeting starts at 3:30.",
                                                     translation: "会议明天下午开始。",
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
            let pLabel = ProcessReviewer.parseReply("修正后的完整中文译文\n会议明天下午 3:30 开始。")
            let pLabelOnly = ProcessReviewer.parseReply("修正后的完整中文译文")
            let pMulti = ProcessReviewer.parseReply("修正后的完整中文译文：\n会议明天下午\n3:30 开始。")
            log("parse ok=\(pOK.label) ok2=\(pOK2.label) corr=\(pCorr.label) empty=\(pEmpty.label) explanation=\(pExpl.label)"
                + " label=\(pLabel.label) labelOnly=\(pLabelOnly.label) multi=\(pMulti.label)")

            // ③a 桩回 OK（通过）：复核 +1、不采纳、无最近修正
            pv.enabled = true
            pv.reviewEnabled = true
            self.reviewProbeClear()
            pv.resetForProbe()
            r.resetStateForProbe()
            self.reviewProbeResetIndex()
            r.isTranslatorBusy = { false }
            r.currentTargetLocale = { "zh-Hans" }
            r.invoke = { _, _, _ in ("OK", 12) }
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
            self.pipeline.stage.currentDegraded = true
            r.invoke = { _, _, _ in (fixB, 18) }
            self.scheduleTranslationReview(source: srcB, translation: badB,
                                           sentenceID: 777, revision: 1, ruleFlagged: true)
            await settle()
            let screenOK = self.currentTarget == fixB
            let historyOK = self.reviewProbeCueTarget(sentenceID: 777) == fixB
            let degradedCleared = !self.pipeline.stage.currentDegraded
            log("adopt screen=\(screenOK ? 1 : 0) history=\(historyOK ? 1 : 0) adopted=\(pv.adoptedCount)"
                + " degradedCleared=\(degradedCleared ? 1 : 0) recent=\(pv.recent.first?.text ?? "-")")

            // ③d P1-2：分开双车道模式采纳复核修正 → 车道字幕原位换字、清「降级」、历史同步
            self.reviewProbeClear()
            pv.resetForProbe()
            self.reviewProbeResetIndex()
            self.reviewProbeSetLane(origin: .system, source: srcB, target: badB,
                                    sentenceID: 779, revision: 1, degraded: true)
            r.invoke = { _, _, _ in (fixB, 16) }
            self.scheduleTranslationReview(source: srcB, translation: badB,
                                           sentenceID: 779, revision: 1, ruleFlagged: true)
            await settle()
            let laneCap = self.pipeline.stage.laneCaptions[.system]
            let laneOK = laneCap?.target == fixB
            let laneDegradedCleared = laneCap?.degraded == false
            let laneHistoryOK = self.reviewProbeCueTarget(sentenceID: 779) == fixB
            log("lane screen=\(laneOK ? 1 : 0) history=\(laneHistoryOK ? 1 : 0) degradedCleared=\(laneDegradedCleared ? 1 : 0) adopted=\(pv.adoptedCount)")

            // ③c 桩回非法修正（目标是中文却回法语）：校验拒绝、当前句不动、采纳不增、最近修正记「未通过校验」
            self.reviewProbeClear()
            pv.resetForProbe()
            self.reviewProbeResetIndex()
            let origC = "会议将会在明天下午三点正式开始。"
            let frC = "Réunion demain après-midi."
            self.reviewProbeSetCurrent(source: srcB, translation: origC, sentenceID: 778, revision: 1)
            r.invoke = { _, _, _ in (frC, 15) }
            self.scheduleTranslationReview(source: srcB, translation: origC,
                                           sentenceID: 778, revision: 1, ruleFlagged: true)
            await settle()
            let unchanged = self.currentTarget == origC
            let rejectedNote = pv.recent.first?.text ?? "-"
            log("reject targetUnchanged=\(unchanged ? 1 : 0) adopted=\(pv.adoptedCount) ignored=\(pv.ignoredCount) fixed=\(pv.fixedCount) recent=\(rejectedNote)")

            // ④ 翻译忙（isTranslatorBusy 恒 true）→ 等到 busyWaitLimit 后放弃，不调模型、不动统计
            self.reviewProbeClear()
            pv.resetForProbe()
            self.reviewProbeResetIndex()
            let busyCalls = ReviewProbeCounter()
            r.busyWaitLimit = 0.2
            r.isTranslatorBusy = { true }
            r.invoke = { _, _, _ in busyCalls.inc(); return ("OK", 10) }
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
            r.invoke = { _, _, _ in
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

            // ⑤b F1：新句不取消在途复核（排队复核；前一条照常采纳、后一条也复核）
            // P1-2 预算默认每 4 句最多 1 条；本步骤专门验证排队语义，先清预算窗口。
            self.resetReviewBudgetForProbe()
            self.reviewProbeClear()
            pv.resetForProbe()
            self.reviewProbeResetIndex()
            r.isTranslatorBusy = { false }
            r.currentTargetLocale = { "zh-Hans" }
            let queueCalls = ReviewProbeCounter()
            r.invoke = { _, t, _ in
                queueCalls.inc()
                if t == badB {
                    try await Task.sleep(nanoseconds: 250_000_000)
                    return (fixB, 250)
                }
                return ("OK", 10)
            }
            self.reviewProbeSetCurrent(source: srcB, translation: badB, sentenceID: 780, revision: 1)
            self.reviewProbeAppendCue(source: srcB, target: badB, sentenceID: 780, revision: 1)
            self.scheduleTranslationReview(source: srcB, translation: badB,
                                           sentenceID: 780, revision: 1, ruleFlagged: true)
            try? await Task.sleep(nanoseconds: 40_000_000)
            // 清预算窗口，让第二条风险句进入 pending（本步骤只测 F1 排队，不测预算）。
            self.resetReviewBudgetForProbe()
            self.reviewProbeSetCurrent(source: "Next sentence.", translation: "下一句。", sentenceID: 781, revision: 1)
            self.scheduleTranslationReview(source: "Next sentence.", translation: "下一句。",
                                           sentenceID: 781, revision: 1, ruleFlagged: true)
            await settle(4000)
            let queueFirstFixed = self.reviewProbeCueTarget(sentenceID: 780) == fixB
            log("queue firstAdopted=\(queueFirstFixed ? 1 : 0) calls=\(queueCalls.n) reviewed=\(pv.reviewedCount)"
                + " adopted=\(pv.adoptedCount) current=\(self.currentTarget) fixed=\(pv.fixedCount) ignored=\(pv.ignoredCount)")

            // ⑥ 门禁：总开关关 / 二级开关关 / 非 Transformer 通道 / 模拟延迟 → 都不发复核
            self.reviewProbeClear()
            pv.resetForProbe()
            self.reviewProbeResetIndex()
            let gateCalls = ReviewProbeCounter()
            r.isTranslatorBusy = { false }
            r.invoke = { _, _, _ in gateCalls.inc(); return ("OK", 5) }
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
            r.modelIsSmall = { false }
            r.invoke = { [weak self] s, t, ctx in
                guard let self else { throw LocalLLMTranslator.ReviewError.notReady("app 释放") }
                return try await self.engine.reviewTranslation(source: s, translation: t, context: ctx)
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
            await settle(30000)
            log("live good=\(liveOutcome)")

            liveOutcome = "none"
            self.reviewProbeSetCurrent(source: srcB, translation: badB, sentenceID: 951, revision: 1)
            self.reviewProbeResetIndex()
            self.scheduleTranslationReview(source: srcB, translation: badB,
                                           sentenceID: 951, revision: 1, ruleFlagged: true)
            await settle(30000)
            log("live bad=\(liveOutcome)")

            // ⑧ P2-3：关掉复核二级开关 → 4B 复核服务端应被停掉（端口不再监听）
            pv.reviewEnabled = false
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            let stillListening = LocalLLMTranslator.portListening(8089)
            log("lifecycle reviewOffStopped=\(stillListening ? 0 : 1) listening=\(stillListening ? 1 : 0)")

            restore()
            log("done")
        }
    }
}
