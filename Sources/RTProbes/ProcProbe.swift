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

// MARK: - 验收探针（RTCAP_PROCPROBE=YES，2026-12-27 第四版）

extension ProbeHost {
    /// 过程验证验收探针：走同一套 `ProcessVerifier` + `AppModel` 闸门（不另写假实现）：
    ///   1) 识别重复循环 → 去掉重复尾段
    ///   2) 断句 2 字碎句 → 并到下一句（deferred、不定稿、记一条修正）
    ///   3) 递进翻译语言不对 → 压回（闸门返回非 nil、记一条修正）
    ///   4) 定稿翻译数字 3:30 漏了 → 重译补全 / 兜底机翻补全 / 无法修正保留原文标降级
    ///   5) 关掉总开关 → 同样输入原样放行（行为回原样、不记修正）
    /// 日志前缀 `procprobe:`。
    @MainActor
    public func runProcProbe() {
        Task { @MainActor in
            let pv = self.processVerification
            func log(_ s: String) { Log.write(s) }
            func vtext(_ v: ProcessVerdict) -> String {
                switch v.action {
                case .ok: return "ok"
                case .fixed(let s): return "fixed(\(s))"
                case .deferUntilNextBlock(let s): return "defer(\(s))"
                case .reject(let s): return "reject(\(s))"
                }
            }
            pv.enabled = true
            pv.suspendedForProbe = false
            pv.resetForProbe()
            log("procprobe: locale src=\(self.sourceLocale) tgt=\(self.targetLocale) enabled=\(pv.enabled ? 1 : 0)")

            // 1) 识别 · 重复（HV-33：真实重复不折叠、不改写；用识别语言一致的英文重复输入）
            let repIn = "Hahahahaha"
            let rv = ProcessVerifier.verifyRecognition(repIn, locale: self.sourceLocale)
            let rOut = self.applyProcessRecognition(repIn) ?? "<nil>"
            log("procprobe: recognition unit=\(vtext(rv)) modelOut=\(rOut) outLen=\(rOut.count) inLen=\(repIn.count) recent=\(pv.recent.first?.text ?? "-")")
            log("procprobe: recognition normal=\(self.applyProcessRecognition("Hello everyone.") ?? "<nil>")")

            // 2) 断句 · 2 字碎句
            pv.resetForProbe()
            let shortSeg = "好的"
            let sv = ProcessVerifier.verifySegmentation(shortSeg, hasTerminalPunct: false)
            let gate = self.processSegGate(shortSeg)
            var deferred = false
            if case .deferred = gate { deferred = true }
            log("procprobe: segmentation unit=\(vtext(sv)) deferred=\(deferred ? 1 : 0) recent=\(pv.recent.first?.text ?? "-")")
            let gate2 = self.processSegGate("我们开始吧。")
            var pass2 = false
            if case .pass = gate2 { pass2 = true }
            log("procprobe: segmentation complete=\(pass2 ? 1 : 0)")

            // 3) 递进翻译 · 语言不对 → 压回
            pv.resetForProbe()
            let psrc = "Hello everyone, welcome to today's technology news."
            let pvBad = ProcessVerifier.verifyProgressive(source: psrc, draft: "Bonjour à tous", targetLocale: "zh-Hans")
            let pvGood = ProcessVerifier.verifyProgressive(source: psrc, draft: "大家好，欢迎收看今天的科技新闻。", targetLocale: "zh-Hans")
            let blocked = self.processProgressiveGate(source: psrc, draft: "Bonjour à tous", sentenceID: 9001)
            log("procprobe: progressive bad=\(vtext(pvBad)) good=\(vtext(pvGood)) gateBlocked=\(blocked == nil ? 0 : 1) recent=\(pv.recent.first?.text ?? "-")")
            let passGate = self.processProgressiveGate(source: psrc, draft: "大家好，欢迎收看今天的科技新闻。", sentenceID: 9002)
            log("procprobe: progressive goodGateBlocked=\(passGate == nil ? 0 : 1)")

            // 4) 定稿翻译 · 数字 3:30 漏了
            let fsrc = "The meeting starts at 3:30 tomorrow afternoon."
            let fbad = "会议明天下午开始。"
            pv.resetForProbe()
            let fv = ProcessVerifier.verifyFinalTranslation(source: fsrc, translation: fbad, targetLocale: "zh-Hans")
            log("procprobe: final unit=\(vtext(fv))")
            let fOkSrc = ProcessVerifier.verifyFinalTranslation(source: "Thank you.", translation: "谢谢。", targetLocale: "zh-Hans")
            let same = await self.processVerifiedFinal(source: "Thank you.", translation: "谢谢。", elapsed: 0.01,
                                                       countChecked: true, retranslate: { _ in nil }, fallback: { _ in nil })
            log("procprobe: final normal unit=\(vtext(fOkSrc)) out=\(same.text) checked=\(pv.checkedCount) degraded=\(same.degraded ? 1 : 0)")

            pv.resetForProbe()
            let retried = await self.processVerifiedFinal(source: fsrc, translation: fbad, elapsed: 0.30,
                                                          countChecked: true, retranslate: { _ in ("会议明天下午 3:30 开始。", 0.06) },
                                                          fallback: { _ in nil })
            log("procprobe: final retry ok=\(retried.text.contains("3:30") ? 1 : 0) out=\(retried.text) recent=\(pv.recent.first?.text ?? "-") fixed=\(pv.fixedCount) failed=\(pv.failedCount) degraded=\(retried.degraded ? 1 : 0)")

            pv.resetForProbe()
            let fell = await self.processVerifiedFinal(source: fsrc, translation: fbad, elapsed: 0.30,
                                                       retranslate: { _ in (fbad, 0.05) },
                                                       fallback: { _ in "会议明天下午 3:30 开始。" })
            log("procprobe: final fallback ok=\(fell.text.contains("3:30") ? 1 : 0) out=\(fell.text) recent=\(pv.recent.first?.text ?? "-")")

            pv.resetForProbe()
            let best = await self.processVerifiedFinal(source: fsrc, translation: fbad, elapsed: 0.30,
                                                       retranslate: { _ in ("会议明天下午开始吧。", 0.05) },
                                                       fallback: { _ in nil })
            log("procprobe: final best out=\(best.text) degraded=\(best.degraded ? 1 : 0) fixed=\(pv.fixedCount) failed=\(pv.failedCount) recent=\(pv.recent.first?.text ?? "-")")

            pv.resetForProbe()
            let empty = await self.processVerifiedFinal(source: fsrc, translation: "", elapsed: 0.30,
                                                        retranslate: { _ in nil }, fallback: { _ in nil })
            let degradedToSource = (empty.text == fsrc)
            log("procprobe: final degrade toSource=\(degradedToSource ? 1 : 0) out=\(empty.text) degraded=\(empty.degraded ? 1 : 0) fixed=\(pv.fixedCount) failed=\(pv.failedCount) recent=\(pv.recent.first?.text ?? "-")")
            // F6：降级标记从定稿验证结果流到字幕舞台与历史 Cue
            let cue = Cue(source: fsrc, target: empty.text, isFinal: true, degraded: empty.degraded)
            log("procprobe: degraded cue=\(cue.degraded ? 1 : 0) text=\(cue.target.prefix(20))")

            // 4b) F4：拆句上限 —— 一段 70 句只留最后 6 句（记提示，不算修正）；重复循环先折叠再改写
            pv.resetForProbe()
            let flood = (1...70).map { "第\($0)句。" }.joined()
            let floodV = ProcessVerifier.verifySegmentation(flood, hasTerminalPunct: true)
            let floodGate = self.processSegGate(flood)
            var floodSplit = 0
            if case .split(let pieces) = floodGate { floodSplit = pieces.count }
            log("procprobe: segmentation flood verdict=\(vtext(floodV)) gateSplit=\(floodSplit) fixed=\(pv.fixedCount) info=\(pv.infoCount) recent=\(pv.recent.first?.text ?? "-")")
            pv.resetForProbe()
            let repSeg = "好的好的好的。"
            let repV = ProcessVerifier.verifySegmentation(repSeg, hasTerminalPunct: true)
            let repGate = self.processSegGate(repSeg)
            var repReplaced = ""
            if case .replace(let one) = repGate { repReplaced = one }
            log("procprobe: segmentation repeat verdict=\(vtext(repV)) replaced=\(repReplaced) fixed=\(pv.fixedCount)")

            // 4c) F5：端点验证规则（走协调器真实判定入口；没标点刚过 2.2s → 多等 0.6s；有标点/超长各自处理）
            let epPlan = self.endpointVerificationPlan(quiet: 2.3, ended: false, elapsed: 3.0)
            let epPunctPlan = self.endpointVerificationPlan(quiet: 2.3, ended: true, elapsed: 3.0)
            let epLongPlan = self.endpointVerificationPlan(quiet: 0.5, ended: true, elapsed: 15.0)
            let epQuietPlan = self.endpointVerificationPlan(quiet: 1.2, ended: false, elapsed: 3.0)
            log("procprobe: endpoint defer=\(epPlan.deferNote != nil ? 1 : 0) note=\(epPlan.deferNote ?? "-") punctHold=\(epPunctPlan.deferNote != nil ? 1 : 0) long=\(epLongPlan.longNote ?? "-") earlyHold=\(epQuietPlan.deferNote != nil ? 1 : 0)")

            // 5) 关掉总开关 → 原样直出（行为回原样）
            pv.enabled = false
            pv.resetForProbe()
            let offRecog = self.applyProcessRecognition(repIn) ?? "<nil>"
            let offGate = self.processSegGate(shortSeg)
            var offDeferred = false
            if case .deferred = offGate { offDeferred = true }
            let offBad = self.processProgressiveGate(source: psrc, draft: "Bonjour à tous", sentenceID: 9003)
            let offFinal = await self.processVerifiedFinal(source: fsrc, translation: fbad, elapsed: 0.30,
                                                           retranslate: { _ in ("should-not-run", 0.01) },
                                                           fallback: { _ in "should-not-run" })
            log("procprobe: disabled recogSame=\(offRecog == repIn ? 1 : 0) segDeferred=\(offDeferred ? 1 : 0) progBlocked=\(offBad == nil ? 0 : 1) finalSame=\(offFinal.text == fbad ? 1 : 0) fixed=\(pv.fixedCount) checked=\(pv.checkedCount)")
            pv.enabled = true
            // 末尾重放一遍 4 种修正：让设置页「验证」能看到真实统计与最近修正（探针进程内，便于截图验收）
            pv.resetForProbe()
            _ = self.applyProcessRecognition(repIn)
            _ = self.processSegGate(shortSeg)
            _ = self.processProgressiveGate(source: psrc, draft: "Bonjour à tous", sentenceID: 9100)
            _ = await self.processVerifiedFinal(source: fsrc, translation: fbad, elapsed: 0.30,
                                                retranslate: { _ in ("会议明天下午 3:30 开始。", 0.06) },
                                                fallback: { _ in nil })
            _ = await self.processVerifiedFinal(source: "Thank you.", translation: "谢谢。", elapsed: 0.01,
                                                retranslate: { _ in nil }, fallback: { _ in nil })
            log("procprobe: stats checked=\(pv.checkedCount) fixed=\(pv.fixedCount) failed=\(pv.failedCount) ignored=\(pv.ignoredCount) discarded=\(pv.discardedCount) deferred=\(pv.deferredCount) info=\(pv.infoCount) recent=\(pv.recent.count)")
            log("procprobe: recent=\(pv.recent.map { "[\($0.stage)] \($0.text)" }.joined(separator: " | "))")
            log("procprobe: done")
        }
    }
}
