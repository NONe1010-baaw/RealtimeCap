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
    /// 「模型模式」验收探针（RTCAP_MODEPROBE=YES）。
    ///
    /// 不开采集、不碰音频：直接走 `engine.translate` 打几枪，看路由落点与切换日志。
    ///   fallback_only → 应全部 route=machine，无 Transformer 调用
    ///   transformer   → 应全部 route=transformer
    ///   auto_fallback → 先把 Transformer 模拟成 2000ms（> 阈值）打 3 次：前 2 次尝试 transformer
    ///                   但落点 machine（译文不断），第 3 次直接 machine；随后恢复 0ms、过试切间隔
    ///                   再打 3 次 → 全部 transformer（切回）
    /// 最后用独立状态机实例验一遍识别侧的阈值 / 判定窗口 / 切回逻辑。
    public func runModeProbe() {
        Task { @MainActor in
            let c = self.currentRoutingConfig()
            self.trace("modeprobe: start runMode=\(c.runMode.rawValue) mt=\(c.mtTransformer.rawValue) threshold=\(Int(c.policy.thresholdMs))ms fail=\(c.policy.failStreak) recover=\(c.policy.recoverStreak) trial=\(Int(c.policy.trialIntervalSec))s asrPlan=\(self.desiredASRPlan().tag)")

            func hit(_ i: Int) async {
                await self.modeProbeHit(i)
            }

            switch c.runMode {
            case .fallbackOnly, .transformer:
                for i in 1...3 {
                    await hit(i)
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
            case .autoFallback:
                LocalLLMTranslator.simulatedLatencyMs = 2000
                self.trace("modeprobe: 阶段1 模拟 Transformer 延迟 2000ms（> \(Int(c.policy.thresholdMs))ms）")
                for i in 1...3 {
                    await hit(i)
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
                self.trace("modeprobe: 阶段1 结束 phase=\(self.engine.mtPhase.rawValue) route=\(self.engine.routeText)")

                // 2026-12-27：恢复阶段改用模拟延迟 100ms（模拟路径只睡不打真实服务）——
                // 以前设回 0ms 依赖真实 llama-server 回得比阈值快，高负载下实测 1506ms > 1500ms 误判失败。
                LocalLLMTranslator.simulatedLatencyMs = 100
                let wait = c.policy.trialIntervalSec + 0.4
                self.trace(String(format: "modeprobe: 阶段2 恢复 100ms（模拟延迟，不打真实服务），等 %.1fs 过试切间隔", wait))
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                for i in 4...6 {
                    await hit(i)
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
                self.trace("modeprobe: 阶段2 结束 phase=\(self.engine.mtPhase.rawValue) route=\(self.engine.routeText)")
                LocalLLMTranslator.simulatedLatencyMs = 0
            }

            // 识别侧状态机（独立实例，不碰正在用的状态）：阈值 → 连续 N 次切兜底 → 到点试切 → 连续 M 次正常切回
            let p = c.policy
            let sw = AutoFallbackSwitch(side: "识别", policy: p)
            var transitionedToFallback = false
            for _ in 0..<p.failStreak {
                if case .toFallback = sw.note(p.thresholdMs + 200) { transitionedToFallback = true }
            }
            let phaseAfterFail = sw.phase.rawValue
            let later = Date().addingTimeInterval(p.trialIntervalSec + 0.01)
            let canProbe = sw.shouldProbe(now: later)
            let probed = sw.beginProbe(now: later)
            var transitionedBack = false
            for _ in 0..<p.recoverStreak {
                if case .toTransformer = sw.note(p.thresholdMs - 200) { transitionedBack = true }
            }
            self.trace("modeprobe: asrmachine threshold=\(Int(p.thresholdMs)) failStreak=\(p.failStreak) recoverStreak=\(p.recoverStreak) toFallback=\(transitionedToFallback) afterFail=\(phaseAfterFail) canProbe=\(canProbe) began=\(probed) toTransformer=\(transitionedBack) final=\(sw.phase.rawValue)")
            self.trace("modeprobe: done")
        }
    }


    /// modeprobe 的一枪：走 engine.translate 并打印 尝试→落点→耗时→译文
    private func modeProbeHit(_ i: Int) async {
        do {
            let (out, elapsed) = try await engine.translate("Hello everyone, welcome to today's technology news.")
            trace(String(format: "modeprobe: #%d tried=%@ route=%@ ms=%.0f out=%@ state=%@",
                         i, engine.lastTried, engine.lastRoute, elapsed * 1000,
                         String(out.prefix(28)), engine.mtDebugState))
        } catch {
            trace("modeprobe: #\(i) 失败 \(error)")
        }
    }


    /// 队列「等译文超时 → 先走兜底机翻」验收探针（RTCAP_QPROBE=YES，2026-12-27 新增）。
    /// 造一个已超时、还没译文的队首（#900），走真实的 advanceQueue：
    ///   auto_fallback / fallback_only → 不直接上原文，先 machineFallback（≤0.8s）拿到译文再上屏；
    ///   transformer → 保持原行为（原文占位）。
    public func runQProbe() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.clearHistory()
            self.pending.removeAll()
            self.pending.append(PendingSentence(
                id: 900, source: "Hello everyone, welcome to today's technology news.",
                target: nil, settledAt: self.now() - 2.0, sourceRevision: 1, targetRevision: nil))
            self.advanceQueue()
            let deadline = Date().addingTimeInterval(3)
            while self.pending.contains(where: { $0.id == 900 }) && Date() < deadline {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            let same = Self.normalizedForCompare(self.currentTarget) == Self.normalizedForCompare(self.currentSource)
            self.trace("qprobe: mode=\(self.runMode.rawValue) source=[\(self.currentSource.prefix(20))] target=[\(self.currentTarget.prefix(28))] sameAsSource=\(same) committed=\(self.currentCommitted)")
            self.clearHistory()
            self.trace("qprobe: done")
        }
    }


    /// 「历史与落盘」验收探针（RTCAP_CUEPROBE=YES，2026-12-27 新增）。
    /// 直接走 commitCurrent / updateCueTarget 同一套路径，覆盖：
    ///   s1 基本写入（内存 cues 与磁盘流水逐行一致）
    ///   s2 A→B→A（最近 3 条判重：同一句不再落第二条）
    ///   s3 短句改写合并（「Welcome.」→「Welcome to today's…」替换上一条，不新开）
    ///   s4 同一句号变长（仍替换同一行）
    ///   s5 原文占位提交 → 迟到译文回填（内存 + 磁盘同步改，磁盘不留原文占位）
    ///   final 全场一致 + 无重复
    public func runCueProbe() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            // 注意：局部函数在 Swift 5 里不继承 @MainActor 隔离 —— 这里用闭包（继承 MainActor 隔离）
            let disk: () -> [String] = { SubtitleLog.shared.snapshot().map { "\($0.source)||\($0.target)" } }
            let mem: () -> [String] = { self.cues.map { "\($0.source)||\($0.target)" } }
            let commit: (String, String, Int?) -> Void = { src, dst, sid in
                self.currentSource = src
                self.currentTarget = dst
                self.currentSentenceID = sid
                self.shownSentenceID = sid
                self.currentSourceRevision = 1
                self.currentTargetRevision = 1
                self.targetIsProvisional = false
                self.commitCurrent(final: true, announce: false, leaveOnScreen: true)
            }
            self.clearHistory()
            commit("Hello everyone.", "大家好。", 1)
            commit("Welcome.", "欢迎。", 2)
            self.trace("cueprobe: s1 cues=\(self.cues.count) rows=\(disk().count) sync=\(mem() == disk())")
            commit("Hello everyone.", "大家好。", 3)   // A→B→A
            self.trace("cueprobe: s2-aba cues=\(self.cues.count) rows=\(disk().count) last=\(disk().last ?? "-")")
            commit("Welcome to today's technology news.", "欢迎收听今天的科技新闻。", 4)
            self.trace("cueprobe: s3-merge cues=\(self.cues.count) rows=\(disk().count) last=\(disk().last ?? "-") sync=\(mem() == disk())")
            commit("Welcome to today's technology news. More details later.", "欢迎收听今天的科技新闻。稍后有更多报道。", 4)
            self.trace("cueprobe: s4-grow cues=\(self.cues.count) rows=\(disk().count) last=\(disk().last ?? "-") sync=\(mem() == disk())")
            commit("Please subscribe to our channel.", "Please subscribe to our channel.", 5)
            let before = disk().last ?? "-"
            if let idx = self.cues.lastIndex(where: { $0.sentenceID == 5 }) {
                self.updateCueTarget(idx, "请订阅我们的频道。")
            }
            self.trace("cueprobe: s5-backfill sync=\(mem() == disk()) before=\(before) after=\(disk().last ?? "-")")
            let keys = self.cues.map { Self.normalizedForCompare($0.source) }
            self.trace("cueprobe: final cues=\(self.cues.count) rows=\(disk().count) sync=\(mem() == disk()) dup=\(keys.count != Set(keys).count)")
            self.clearHistory()
            self.trace("cueprobe: done")
        }
    }


    /// Transformer 客户端验收探针（RTCAP_LLMPROBE=YES，2026-12-27 新增）：
    ///   same x6 —— 同一文本 6 路并发 → 只发 1 个请求（in-flight 合并）
    ///   cache-hit —— 第二次同一文本 → 0 个请求
    ///   sim 200ms —— 模拟延迟只睡不打服务、不读写缓存
    ///   two-different —— 两个不同文本并发 → 闸门默认 1：2 个请求串行
    public func runLLMProbe() {
        Task.detached {
            let llm = LocalLLMTranslator(model: .qwen3_0_8b)
            let stamp = Int(Date().timeIntervalSince1970)
            let text = "Probe sentence \(stamp): the meeting starts at 3:30 tomorrow afternoon."
            let before = LocalLLMTranslator.requestCount
            let t0 = Date()
            let outs: [String] = await withTaskGroup(of: String?.self) { g in
                for _ in 0..<6 { g.addTask { try? await llm.translate(text).0 } }
                var r: [String] = []
                for await o in g { if let o { r.append(o) } }
                return r
            }
            let wall = Date().timeIntervalSince(t0) * 1000
            let req = LocalLLMTranslator.requestCount - before
            Log.write(String(format: "llmprobe: same x6 wall=%.0fms requests=%d ok=%d unique=%d out=%@",
                                             wall, req, outs.count, Set(outs).count, String(outs.first?.prefix(40) ?? "-")))
            let b2 = LocalLLMTranslator.requestCount
            _ = try? await llm.translate(text)
            Log.write("llmprobe: cache-hit requests=\(LocalLLMTranslator.requestCount - b2)")
            let b3 = LocalLLMTranslator.requestCount
            LocalLLMTranslator.simulatedLatencyMs = 200
            let s0 = Date()
            let simOut = try? await llm.translate("sim probe \(stamp)")
            let simMs = Date().timeIntervalSince(s0) * 1000
            LocalLLMTranslator.simulatedLatencyMs = 0
            Log.write(String(format: "llmprobe: sim 200ms → %.0fms requests=%d out=%@",
                                             simMs, LocalLLMTranslator.requestCount - b3, String(simOut?.0.prefix(24) ?? "-")))
            let b4 = LocalLLMTranslator.requestCount
            let t1 = Date()
            await withTaskGroup(of: String?.self) { g in
                g.addTask { try? await llm.translate("Second probe sentence \(stamp) about the weather.").0 }
                g.addTask { try? await llm.translate("Third probe sentence \(stamp) about sports news.").0 }
                for await _ in g {}
            }
            Log.write(String(format: "llmprobe: two-different wall=%.0fms requests=%d",
                                             Date().timeIntervalSince(t1) * 1000, LocalLLMTranslator.requestCount - b4))
            Log.write("llmprobe: done")
        }
    }


    /// 验收用:「显示译文 / 显示原文」两个开关的四种组合各走一遍。
    ///
    /// 只测「浮层看起来对不对」是不够的 —— 错法是**面板高度按两行算、实际只画一行**,
    /// 肉眼看着正常,换句长点的话就开始裁字。所以这里从渲染前的测量口取值:
    /// 每种组合打印「解析出的两行」和「量出来的浮层宽高」,由外部脚本断言相对关系。
    public func runDisplayProbe() {
        let target = "我们得谈谈昨晚发生的事,它的影响比我们想的大得多。"
        let source = "We need to talk about what happened last night, because it changes more than we thought."
        let maxWidth = CGFloat(900)
        let original = styleStore.style

        for (t, s) in [(true, true), (true, false), (false, true), (false, false)] {
            var st = original
            st.showTarget = t
            st.showSource = s
            let lines = st.lines(target: target, source: source)
            let size = lines.isEmpty
                ? .zero
                : SubtitleMetrics.size(style: st, lines: lines, maxWidth: maxWidth)
            trace("displayprobe: 译文=\(t ? 1 : 0) 原文=\(s ? 1 : 0)"
                  + " 行=\(lines.target.isEmpty ? 0 : 1)/\(lines.source.isEmpty ? 0 : 1)"
                  + " 原文行数=\(lines.sourceMaxLines) 空=\(lines.isEmpty)"
                  + " w=\(Int(size.width)) h=\(Int(size.height))")
        }

        styleStore.style = original
        trace("displayprobe: 已还原译文=\(original.showTarget ? 1 : 0) 原文=\(original.showSource ? 1 : 0)")
    }
}
