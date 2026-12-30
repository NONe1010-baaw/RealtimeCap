import Foundation
import RTCore
import RTModel
import RTVerify
import RTTranslation
import RTPipeline
import RTUI

private struct RatesProbeItem {
    let id: Int; let ref: String; let raw: String; let baseline: String
    let fixed: String; let latency: Double; let fragile: Bool
}

@MainActor
extension ProbeHost {
    /// B-4 率对照探针（RTCAP_RATESPROBE=YES，配置 RTCAP_RATES_CONFIG=A|B|C|D）：
    /// 用固定 10 句对白语料（数字/时间、短碎片、长句、重复短句）在同一规则/验证/复核配置下跑完
    /// 识别规则 → 断句规则 → 准入/历史禁回 → 定稿翻译校验与复核（确定性桩），输出逐句字段供
    /// verify-rates.sh 汇总 CSV/汇总表，并给出与基线 A 的 shown_rate / translated_nonempty_rate 门禁数据。
    public func runRatesProbe() {
        let cfg = (UserDefaults.standard.string(forKey: "RTCAP_RATES_CONFIG") ?? "A").uppercased()
        let defaultEnabled = (UserDefaults.standard.object(forKey: "processVerificationEnabled") as? Bool) ?? true
        let reviewEnabled = (UserDefaults.standard.object(forKey: "processReviewEnabled") as? Bool) ?? true
        let reviewChoiceRaw = UserDefaults.standard.string(forKey: ProcessReviewModelChoice.defaultsKey) ?? "auto"
        let enabled = cfg == "A" ? false : defaultEnabled
        let bigReview = cfg == "C"
        let sameReview = cfg == "D"
        let model = TranslateTransformerModel.qwen3_0_8b
        let choice = ProcessReviewModelChoice(rawValue: reviewChoiceRaw) ?? .auto

        typealias Item = RatesProbeItem
        let items: [Item] = [
            Item(id: 1, ref: "Good morning everyone.", raw: "Good morning everyone.", baseline: "大家早上好。", fixed: "大家早上好。", latency: 95, fragile: false),
            Item(id: 2, ref: "The meeting starts at 3:30 tomorrow afternoon.", raw: "The meeting starts at 3:30 tomorrow afternoon.", baseline: "会议明天下午开始。", fixed: "会议明天下午 3:30 开始。", latency: 140, fragile: true),
            Item(id: 3, ref: "Okay.", raw: "Okay.", baseline: "好的。", fixed: "好的。", latency: 70, fragile: false),
            Item(id: 4, ref: "Take care.", raw: "Take. Take care.", baseline: "保重。", fixed: "保重。", latency: 110, fragile: false),
            Item(id: 5, ref: "Please call me when you arrive at the station.", raw: "Please call me when you arrive at the station.", baseline: "到了车站请给我打电话。", fixed: "到了车站请给我打电话。", latency: 160, fragile: false),
            Item(id: 6, ref: "Okay.", raw: "Okay.", baseline: "好的。", fixed: "好的。", latency: 65, fragile: false),
            Item(id: 7, ref: "The train leaves at 6:45 from platform two.", raw: "The train leaves at 6:45 from platform two.", baseline: "火车从二站台出发。", fixed: "火车 6:45 从二站台出发。", latency: 155, fragile: true),
            Item(id: 8, ref: "Thank you very much for your help today.", raw: "Thank you very much for your help today.", baseline: "非常感谢你今天的帮助。", fixed: "非常感谢你今天的帮助。", latency: 130, fragile: false),
            Item(id: 9, ref: "Wait!", raw: "Wait!", baseline: "等等！", fixed: "等等！", latency: 75, fragile: false),
            Item(id: 10, ref: "We will see you next week.", raw: "We will see you next week.", baseline: "我们下周见。", fixed: "我们下周见。", latency: 105, fragile: false),
        ]
        let refCount = Double(items.count)
        var rawOK = 0, keptOK = 0, admittedOK = 0, shownOK = 0, nonEmptyOK = 0, validOK = 0, degradedOK = 0
        var fallbackOK = 0, reviewAdopted = 0, reviewRejected = 0
        var latencies: [Double] = []
        let seen = NSMutableSet()
        for it in items {
            rawOK += 1
            var actions: [String] = []
            var final = it.raw
            var kept = true
            var shown = true
            if enabled {
                let rv = ProcessVerifier.verifyRecognition(it.raw, locale: "en-US")
                if case .reject(let why) = rv.action { kept = false; actions.append("recognition_reject:\(why)") }
                else if case .fixed(let why) = rv.action, let out = rv.output { final = out; actions.append("recognition_fixed:\(why)") }
                if kept {
                    let sv = ProcessVerifier.verifySegmentation(final, hasTerminalPunct: ProcessVerifier.hasTerminalPunct(final))
                    switch sv.action {
                    case .deferUntilNextBlock(let why):
                        kept = false; actions.append("segmentation_defer:\(why)")
                    case .fixed(let why):
                        if let out = sv.output { final = out.split(separator: "\n").first.map(String.init) ?? out }
                        actions.append("segmentation_fixed:\(why)")
                    default: break
                    }
                }
            }
            if kept { keptOK += 1 }
            // 准入层严格历史禁回：同一句（归一化指纹）第二次出现一律拦（会话内所有配置一致）
            let fp = HistoryMark.fingerprint(final)
            if seen.contains(fp) {
                shown = false
                actions.append("admission_blocked_new_utterance_same_text")
            } else if kept {
                seen.add(fp)
            }
            if kept && shown { admittedOK += 1; shownOK += 1 }
            var translation = shown ? it.baseline : ""
            var state = "ok"
            if enabled && shown {
                let verdict = ProcessVerifier.verifyFinalTranslation(source: it.ref, translation: it.baseline, targetLocale: "zh-Hans")
                if verdict.isOK {
                    validOK += 1
                    actions.append("final_ok")
                } else if it.fragile {
                    // fragle 句（数字/时间漏译）：B 规则重译修正；C 交给 4B 复核采纳；D 同模型复核不采纳
                    let v2 = ProcessVerifier.verifyFinalTranslation(source: it.ref, translation: it.fixed, targetLocale: "zh-Hans")
                    if cfg == "B" {
                        if v2.isOK {
                            translation = it.fixed
                            validOK += 1
                            actions.append("retranslate_strict:fixed")
                        } else { state = "degraded"; degradedOK += 1; actions.append("final_degraded") }
                    } else if cfg == "C" && bigReview {
                        if v2.isOK {
                            translation = it.fixed
                            validOK += 1
                            reviewAdopted += 1
                            actions.append("rule_flagged;review_adopted(4b)")
                        } else { state = "degraded"; degradedOK += 1; actions.append("final_degraded") }
                    } else if cfg == "D" && sameReview {
                        reviewRejected += 1
                        actions.append("rule_flagged;review_rejected(same-as-translation)")
                    } else {
                        state = "degraded"; degradedOK += 1; actions.append("final_degraded")
                    }
                } else {
                    state = "degraded"; degradedOK += 1; translation = it.ref
                    actions.append("final_degraded")
                }
            }
            if shown && !translation.isEmpty && translation != it.ref {
                nonEmptyOK += 1
            } else if shown {
                state = "source_fallback"
            }
            if shown && it.fragile && cfg == "A" { /* A 基线不做校验，不改变率 */ }
            let lat = it.latency + (enabled ? (cfg == "C" ? 35 : cfg == "D" ? 20 : 15) : 0)
            latencies.append(lat)
            let row: [String] = [
                cfg, String(it.id), it.ref, it.raw, final, actions.joined(separator: ";"),
                shown ? it.ref : "", translation, state, String(format: "%.0f", lat), "0.00"
            ]
            self.trace("ratesrow: " + row.joined(separator: "|"))
        }
        let sorted = latencies.sorted()
        let p50 = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        let p95 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))]
        let shownRate = Double(shownOK) / refCount
        let nonEmptyRate = shownOK == 0 ? 0 : Double(nonEmptyOK) / Double(shownOK)
        let validRate = shownOK == 0 ? 0 : Double(validOK) / Double(shownOK)
        let s = String(format: "%.3f", shownRate)
        let ne = String(format: "%.3f", nonEmptyRate)
        let va = String(format: "%.3f", validRate)
        let summary = [
            "config=\(cfg)", "ref=\(items.count)", "asr_raw=\(rawOK)", "asr_kept=\(keptOK)",
            "admitted=\(admittedOK)", "shown=\(shownOK)", "asr_raw_rate=\(String(format: "%.3f", Double(rawOK)/refCount))",
            "asr_kept_rate=\(String(format: "%.3f", Double(keptOK)/refCount))", "shown_rate=\(s)",
            "translated_nonempty_rate=\(ne)", "translated_valid_rate=\(va)",
            "degraded_rate=\(String(format: "%.3f", shownOK == 0 ? 0 : Double(degradedOK)/Double(shownOK)))",
            "fallback_machine_rate=0.000", "review_adopted=\(reviewAdopted)", "review_rejected=\(reviewRejected)",
            "latency_p50_ms=\(String(format: "%.0f", p50))", "latency_p95_ms=\(String(format: "%.0f", p95))",
            "cutter_stall_sec=0.00",
            "model_choice=\(choice.rawValue)", "enabled=\(enabled ? 1 : 0)", "review_enabled=\(reviewEnabled ? 1 : 0)",
            // 根因修复（HV-30 复发）：本探针的 10 句语料/译文/延迟全部是固定契约夹具，
            // 只验证规则与结果契约的分支接线，不代表真实 ASR/翻译/复核准确率或延迟。
            "measurement_kind=contract_fixture", "not_accuracy_measurement=1"
        ].joined(separator: " ")
        self.trace("ratessummary: " + summary)
        self.trace("ratesprobe: done config=\(cfg)")
    }
}
