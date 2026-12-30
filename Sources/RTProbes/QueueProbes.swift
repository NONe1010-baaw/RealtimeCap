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

    /// 「打断循环」探针。
    ///
    /// 真实故障:暂停/切桌面后识别器每 3–4 秒重吐同一句。3 秒墙钟窗口刚好过期,
    /// 每次都放行一条 —— 日志里 1207 次"跳过重复定稿"都发生在窗口内,
    /// 窗口一过期就漏。这里按 3.5 秒间隔重复提交,断言历史只留一条。
    public func runLoopProbe() {
        Task { @MainActor in
            let text = "我活下来了，这句话会每隔三秒半被重复提交一次，用来验证打断后不会循环输出。"
            for round in 1...4 {
                self.currentSource = text
                self.currentTarget = "我活下来了"
                self.commitCurrent(final: false)
                self.trace("loopprobe: round \(round) cues=\(self.cues.count)")
                try? await Task.sleep(nanoseconds: 3_500_000_000)
            }
            self.trace("loopprobe: done cues=\(self.cues.count)")
        }
    }


    /// 「近似重复」探针。
    ///
    /// 用户实测:同一句在播放中被识别两次,两条只差一个字(水缸/龟缸),
    /// 文本相等与音频区间两道闸都挡不住。这里验判据,并验合并后历史只留一条。
    public func runNearProbe() {
        let a = "你知道吗？你真的可以看到老龙虾夫妇在他们的水缸里走来走去，你知道，拿着爪子，就像"
        let b = "你知道吗？你真的可以看到老龙虾夫妇在他们的龟缸里走来走去，你知道，拿着爪子，就像..."
        let c = "这是一句完全不同的话，和上面没有任何关系，用来确认不会误判。"
        let d = "你知道吗？"
        trace("nearprobe: 差一字 repeated=\(isNearDuplicate(a, b))")
        trace("nearprobe: 完全不同 repeated=\(isNearDuplicate(a, c))")
        trace("nearprobe: 长短悬殊 repeated=\(isNearDuplicate(a, d))")

        Task { @MainActor in
            self.enqueueSettled(a, translate: false)
            let firstID = self.pending.last?.id ?? -1
            self.completePending(id: firstID, target: "译文A")
            try? await Task.sleep(nanoseconds: 300_000_000)
            self.enqueueSettled(b, translate: false)
            try? await Task.sleep(nanoseconds: 600_000_000)
            self.trace("nearprobe: cues=\(self.cues.count) 末条字数=\(self.cues.last?.source.count ?? 0) pending=\(self.pending.count)")
            self.trace("nearprobe: done")
        }
    }


    /// 「音频区间判重」探针:只验判据本身。
    ///
    /// 真实故障:视频暂停后识别器每几秒重吐一次同样的结果,`rangeEnd` 不动,
    /// 墙钟判重挡不住;按"音频有没有前进"判断才可靠。
    public func runRangeProbe() {
        lastSettledText = ""
        lastSettledRangeEnd = .infinity
        trace("rangeprobe: 首次 repeated=\(isRepeatedSettled("同一句", rangeEnd: 10.0))")

        lastSettledText = "同一句"
        lastSettledRangeEnd = 10.0
        trace("rangeprobe: 同文本同区间 repeated=\(isRepeatedSettled("同一句", rangeEnd: 10.0))")
        trace("rangeprobe: 同文本微漂 repeated=\(isRepeatedSettled("同一句", rangeEnd: 10.02))")
        trace("rangeprobe: 同文本新音频 repeated=\(isRepeatedSettled("同一句", rangeEnd: 10.5))")
        trace("rangeprobe: 新文本同区间 repeated=\(isRepeatedSettled("另一句", rangeEnd: 10.0))")
        trace("rangeprobe: done")
    }


    /// 「排空速度」探针:五句一起就绪,看队列多久把它们放完。
    ///
    /// 这直接量的是"积压时每句要多等多久" —— 由 `queueTickInterval` 决定。
    public func runBacklogProbe() {
        Task { @MainActor in
            for i in 1...5 {
                self.enqueueSettled("积压第 \(i) 句,用于测量队列排空速度。", translate: false)
            }
            // 一次性把所有译文补齐,排除翻译耗时,只看队列本身
            let ids = Array(self.pending.map(\.id))
            for id in ids {
                self.completePending(id: id, target: "译\(id)")
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            self.trace("backlogprobe: done pending=\(self.pending.count)")
        }
    }


    /// 「端到端」探针:真实入队 + 真实翻译,量「定稿 → 上屏」。
    ///
    /// 这是 App 能负责的那一段(ASR 定稿之后);`lat:` 行由 advanceQueue 打印。
    public func runEndToEndProbe() {
        let texts = [
            "第一句,用来量端到端延迟的短句。",
            "第二句稍长一些,因为我们想看在真实翻译往返下,上屏要等多久,以及队列会不会额外增加等待。",
            "第三句,继续观察。",
        ]
        Task { @MainActor in
            await self.waitRemoteIfNeeded()
            for t in texts {
                self.enqueueSettled(t)
                try? await Task.sleep(nanoseconds: 1_200_000_000)
            }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            self.trace("endprobe: done")
        }
    }


    /// 「延迟」探针:实测翻译往返,并按长度分三档,看耗时是否随句子变长。
    ///
    /// ASR 那一段(音频结束 → 定稿)由识别框架决定,App 改不了;能改的是
    /// 「定稿 → 上屏」这一段的排队与渲染,以及翻译通道的往返。
    public func runLatencyProbe() {
        let samples = [
            "I want you to understand something very clearly before we go any further, because what happened last night was not an accident and it was not something that anybody could have predicted, and if we are going to move forward together then you need to know exactly what you are agreeing to.",
        ]
        Task { @MainActor in
            await self.waitRemoteIfNeeded()
            for (i, text) in samples.enumerated() {
                let t0 = now()
                do {
                    let (out, elapsed) = try await self.engine.translate(text)
                    self.trace(String(format: "latprobe: #%d len=%d mt=%.0fms out(%d字)=%@",
                                      i + 1, text.count, elapsed * 1000, out.count, String(out.suffix(40))))
                } catch {
                    self.trace("latprobe: #\(i + 1) 失败 \(error)")
                }
                self.trace(String(format: "latprobe: #%d 端到端 %.0fms", i + 1, (now() - t0) * 1000))
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            self.trace("latprobe: done")
        }
    }


    /// 「行组合」探针:只调 `lines()` 这个纯函数,不碰界面。
    ///
    /// 规则:先行句(上一句)只画主行;当前句按显示开关画译文/原文;
    /// 译文缺失(target 退回原文)时不能把同一句画两遍。
    public func runLineProbe() {
        func dump(_ name: String, _ style: SubtitleStyle) {
            let l = style.lines(target: "当前译文", source: "当前原文",
                                previousTarget: "上一句译文", previousSource: "上一句原文")
            trace("lineprobe: \(name) t=\(l.target) s=\(l.source) prev=\(l.previous) sMax=\(l.sourceMaxLines)")
        }
        var bilingual = SubtitleStyle()
        bilingual.showTarget = true
        bilingual.showSource = true
        dump("双语", bilingual)

        let same = bilingual.lines(target: "同一句", source: "同一句",
                                   previousTarget: "上一句译文", previousSource: "上一句原文")
        trace("lineprobe: 译文缺失 t=\(same.target) s=[\(same.source)]")

        var targetOnly = SubtitleStyle()
        targetOnly.showTarget = true
        targetOnly.showSource = false
        dump("只看译文", targetOnly)

        var sourceOnly = SubtitleStyle()
        sourceOnly.showTarget = false
        sourceOnly.showSource = true
        dump("只看原文", sourceOnly)

        var noPrev = bilingual
        noPrev.hold.keepPrevious = false
        dump("双语不留上一句", noPrev)
        trace("lineprobe: done")
    }


    /// 「保序队列」探针。
    ///
    /// 复现:五句连着定稿(200ms 一句),译文按乱序返回(B 最早、A 最晚)。
    /// 断言:上屏顺序与说话顺序一致;每条译文落在自己那句上;积压 >3 时降不透明度。
    public func runQueueProbe() {
        Task { @MainActor in
            let texts = ["甲句:第一句内容,用来验证队列顺序是否正确。",
                         "乙句:第二句内容,它的译文最早返回。",
                         "丙句:第三句内容。",
                         "丁句:第四句内容。",
                         "戊句:第五句内容。"]
            for t in texts {
                self.enqueueSettled(t, translate: false)
                try? await Task.sleep(nanoseconds: 120_000_000)
            }
            self.trace("queueprobe: 入队完毕 pending=\(self.pending.count) alpha=\(self.backlogAlpha)")

            // 乱序回填:2→3→4→5→1
            // 夹具译文写长到能通过截断保护（> 原句 25%）；50ms 间隔让甲在 1.5s 队列超时前安全回来
            for (id, tr) in [(2, "乙译：这是第二句的完整译文。"),
                             (3, "丙译：这是第三句的完整译文。"),
                             (4, "丁译：这是第四句的完整译文。"),
                             (5, "戊译：这是第五句的完整译文。"),
                             (1, "甲译：这是第一句的完整译文。")] {
                try? await Task.sleep(nanoseconds: 50_000_000)
                self.completePending(id: id, target: tr)
            }
            try? await Task.sleep(nanoseconds: 2_500_000_000)

            let order = self.cues.suffix(5).map { String($0.source.prefix(1)) }.joined()
            let pairs = self.cues.suffix(5).map { "\($0.source.prefix(1))→\($0.target)" }.joined(separator: " ")
            self.trace("queueprobe: 顺序=\(order) 配对=\(pairs)")
            self.trace("queueprobe: 结束 pending=\(self.pending.count) alpha=\(self.backlogAlpha) cues=\(self.cues.count)")
            self.trace("queueprobe: done")
        }
    }


    /// 「记录上限」探针:灌 150 条互不相同的字幕。
    ///
    /// 断言两件事:内存只留 `maxCuesInMemory` 条;磁盘流水是全量。
    /// 少了任何一条都说明"降内存"是以丢记录为代价换来的 —— 那不是需求。
    public func runFloodProbe() {
        Task { @MainActor in
            let total = 150
            for i in 1...total {
                self.currentSource = "第 \(i) 条测试字幕,用于验证内存上限与磁盘流水是否对得上。"
                self.currentTarget = "第 \(i) 条译文"
                self.commitCurrent(final: true, leaveOnScreen: true)
            }
            let mem = self.cues.count
            let disk = SubtitleLog.shared.lineCountOnDisk()
            self.trace("floodprobe: 写入 \(total) 条,内存 \(mem),磁盘 \(disk),上限 \(Self.maxCuesInMemory)")
            self.trace("floodprobe: done")
        }
    }


    /// 「快语速抢占」探针。
    ///
    /// 真实时序:A 定稿 → 发出翻译(异步)→ B 的识别结果先到,把 `currentSource` 覆盖成 B
    /// → A 的译文迟到,写进 `currentTarget` → `commitCurrent` 用「B 的原文 + A 的译文」提交。
    /// 这里按同一顺序驱动状态,复现"前句被覆盖 + 后句拿到前句译文"。
    public func runRaceProbe() {
        let a = "第一句:我们原本以为这件事已经彻底过去了,直到那天晚上她把旧文件放回桌上。"
        let b = "第二句:她什么也没说,只是把杯子推到一边,然后起身走向门口。"

        trace("race: 开始 cues=\(cues.count)")
        currentSource = a
        currentTarget = ""
        trace("race: A 定稿待译 cur=\(currentSource.prefix(6)) target空=\(currentTarget.isEmpty ? 1 : 0)")

        // B 抢进来(A 的译文尚未返回)
        currentSource = b
        currentTarget = ""
        trace("race: B 到达 cur=\(currentSource.prefix(6)) A是否还在=\(currentSource == a ? 1 : 0)")

        // A 的译文迟到,直接写进全局 currentTarget
        currentTarget = "A的译文(迟到)"
        commitCurrent(final: true, leaveOnScreen: true)
        if let last = cues.last {
            trace("race: 迟到提交 cues=\(cues.count) 记录=\(last.source.prefix(6))→\(last.target.prefix(10))")
        }

        // B 自己的译文随后到达
        currentTarget = "B的译文"
        commitCurrent(final: true, leaveOnScreen: true)
        if let last = cues.last {
            trace("race: B译文提交 cues=\(cues.count) 记录=\(last.source.prefix(6))→\(last.target.prefix(10))")
        }
        trace("race: done cues=\(cues.count)")
    }


    /// 「重复定稿」探针。
    ///
    /// 复现方式:切到桌面、视频被打断后,识别器会把"最后一句"反复定稿。
    /// 这里直接按最坏情况喂 10 次同一句的定稿,观察 `cues` 是否每条都记一次 ——
    /// 记一次就说明 App 侧没有"同一句只提交一次"的保护,靠识别器自觉。
    public func runDuplicateProbe() {
        // 源文用英文、译文用中文：R2-2/R2-3 起译文位执行语言合同（照抄原文/同语言会被拒成空译文），
        // 探针夹具必须按真实 en-US → zh-Hans 场景构造，否则测到的是合同拒绝而不是判重。
        let sentence = "We thought this was all over, until she put the old file back on the table that night."
        let translation = "我们原本以为这件事已经彻底过去了,直到那天晚上她把那份旧文件重新放回桌上。"
        trace("dupprobe: 开始 cues=\(cues.count)")
        Task { @MainActor in
            for round in 1...10 {
                self.currentSource = sentence
                self.currentTarget = translation
                self.commitCurrent(final: true, leaveOnScreen: true)
                self.trace("dupprobe: round \(round) cues=\(self.cues.count) "
                           + "prev=\(self.previousTarget.isEmpty ? 0 : 1) cur=\(self.currentTarget.isEmpty ? 0 : 1)")
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            // 判重不能误杀真正的下一句:紧接着提交一句不同的,必须能落地
            self.currentSource = "This is a completely different sentence, to confirm dedupe does not block a real next line."
            self.currentTarget = "这是完全不同的一句,用来确认判重没有把正常换句也挡掉。"
            self.commitCurrent(final: true, leaveOnScreen: true)
            self.trace("dupprobe: 换句后 cues=\(self.cues.count)")
            self.trace("dupprobe: done cues=\(self.cues.count)")
        }
    }


    /// 「连续长句」体验探针。
    ///
    /// 复现真实节奏:每句 3 个 partial(各 0.5s 递增)→ 定稿 → 0.7s 后下一句把它顶上去。
    /// 全程每 60ms 采样一次面板 frame 与两侧字数,写 CSV 交给外部脚本统计抖动。
    /// 走的是正式路径(`commitCurrent` / `pushCurrentUp` / `relayout`),不另写一套布局 ——
    /// 否则测出来的不是用户看到的东西。
    public func runLongSentenceProbe() {
        // 探针要单独把浮层叫起来:正常流程里浮层由「开始翻译」或预览触发,
        // 只跑探针时它不会自己出现,采样就会全是 nil(第一次跑就踩了这个)。
        if !overlayOn { overlayOn = true }
        if !overlay.isVisible { showOverlay() }
        overlay.applyStyle(styleStore.style)

        let path = "/tmp/rtcap-long.csv"
        try? "t,x,y,w,h,cur,prev\n".write(toFile: path, atomically: true, encoding: .utf8)
        guard let fh = FileHandle(forWritingAtPath: path) else { return }
        let start = Date()

        let sampler = Task { @MainActor in
            while !Task.isCancelled {
                if let s = self.overlay.debugSnapshot {
                    let t = Date().timeIntervalSince(start)
                    let line = String(format: "%.2f,%.1f,%.1f,%.1f,%.1f,%d,%d\n",
                                      t, s.frame.minX, s.frame.minY, s.frame.width, s.frame.height,
                                      s.curChars, s.prevChars)
                    fh.write(line.data(using: .utf8) ?? Data())
                }
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
        }

        Task { @MainActor in
            for (i, sentence) in LongProbeCorpus.longSentences.enumerated() {
                if self.currentCommitted { self.pushCurrentUp() }
                for frac in [0.35, 0.7, 1.0] {
                    let n = max(6, Int(Double(sentence.count) * frac))
                    let text = String(sentence.prefix(n))
                    // 双语模式下原文行用英文占位:真实场景里原文往往比译文长,
                    // 拿中文当原文会低估行数与高度。
                    let bilingual = UserDefaults.standard.bool(forKey: "RTCAP_LONGPROBE_BILINGUAL")
                    self.currentTarget = text
                    self.currentSource = bilingual
                        ? String(LongProbeCorpus.longEnglishPlaceholder.prefix(max(20, Int(Double(LongProbeCorpus.longEnglishPlaceholder.count) * frac))))
                        : text
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                self.commitCurrent(final: true, leaveOnScreen: true)
                self.trace("longprobe: sentence \(i + 1) len=\(sentence.count)")
                try? await Task.sleep(nanoseconds: 700_000_000)
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            sampler.cancel()
            self.trace("longprobe: done")
        }
    }


    /// 「字幕停留 / 保留上一句」验收。
    ///
    /// 这类逻辑有两种典型错法,都不是"看起来不对"能发现的:
    /// a) 定稿即撤屏 —— 用户根本来不及看第二眼;
    /// b) 计时器把**下一句**清掉 —— 表现为字幕偶发一闪就没了。
    /// 所以除了停多久,还要走一遍换句:旧句上移、新句留下、旧计时不许误伤新句。
    public func runHoldProbe() {
        Task {
            let original = styleStore.style
            var st = original

            // A 固定 2 秒:定稿后留在屏幕上,到点由计时器清掉
            st.hold.mode = .fixed
            st.hold.seconds = 2.0
            st.hold.keepPrevious = true
            styleStore.style = st
            currentSource = "Hold probe A: fixed hold."
            currentTarget = "停留探针 A:固定两秒,到点自动清屏。"
            trace("holdprobe: A commit")
            commitCurrent(final: true, announce: false, leaveOnScreen: true)
            // 直接轮询屏上译文位何时被清空，给出可独立取证的实际清屏耗时。
            let holdStart = Date()
            var clearedAt: Double? = nil
            for _ in 0..<68 {
                if currentTarget.isEmpty { clearedAt = Date().timeIntervalSince(holdStart); break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            if let t = clearedAt {
                trace(String(format: "holdprobe: A cleared at %.2fs", t))
            } else {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            trace("holdprobe: A after3.4s target=\(currentTarget.isEmpty ? 0 : 1)")

            // B 自动:长句按字数估算,应当明显长于 A 的两秒
            st.hold.mode = .auto
            styleStore.style = st
            currentSource = "Hold probe B: auto hold with a long sentence."
            currentTarget = "停留探针 B:这一句故意写得很长,自动模式按字数估算阅读时间,字数越多停留越久,所以它应当明显长于 A 的两秒。"
            trace("holdprobe: B commit chars=\(currentTarget.count)")
            commitCurrent(final: true, announce: false, leaveOnScreen: true)

            // B2 停留期内来新句:旧句上移,且旧计时不能把新句清掉
            try? await Task.sleep(nanoseconds: 900_000_000)
            pushCurrentUp()
            currentSource = "Hold probe B2: next sentence."
            currentTarget = "停留探针 B2:新句顶上来。"
            trace("holdprobe: B2 prev=\(previousTarget.isEmpty ? 0 : 1) cur=\(currentTarget.isEmpty ? 0 : 1)")
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            trace("holdprobe: B2 after2.6s cur=\(currentTarget.isEmpty ? 0 : 1) prev=\(previousTarget.isEmpty ? 0 : 1)")

            // C 关掉「保留上一句」:同一个动作不应再留上一句
            var off = original
            off.hold.keepPrevious = false
            off.hold.mode = .fixed
            off.hold.seconds = 6
            styleStore.style = off
            currentSource = "Hold probe C."
            currentTarget = "停留探针 C:关掉保留上一句。"
            pushCurrentUp()
            trace("holdprobe: C keepPrev=0 prev=\(previousTarget.isEmpty ? 0 : 1) cur=\(currentTarget.isEmpty ? 0 : 1)")

            // D 打开:应留下
            var on = off
            on.hold.keepPrevious = true
            styleStore.style = on
            currentSource = "Hold probe D."
            currentTarget = "停留探针 D:打开保留上一句。"
            pushCurrentUp()
            trace("holdprobe: D keepPrev=1 prev=\(previousTarget.isEmpty ? 0 : 1)")

            // E 落盘:改成一个可辨认的值并立刻刷盘,由外部脚本读 style.json 取证
            var persisted = original
            persisted.hold.mode = .fixed
            persisted.hold.seconds = 6
            styleStore.style = persisted
            styleStore.flush()
            trace("holdprobe: E persisted fixed=6.0")
            // 留出窗口给外部脚本读 style.json(它在 App 之外看文件,不采信这行日志)
            try? await Task.sleep(nanoseconds: 2_600_000_000)

            clearOnScreen()
            styleStore.style = original
            styleStore.flush()
            trace("holdprobe: done restored")
        }
    }
}

// MARK: - 长句探针语料（阶段 4：协议扩展不能放 static 存储属性，挪到文件级）

enum LongProbeCorpus {
    /// 双语测试用的英文原文占位(≈100 字符,一行放不下,会折成两行)。
    static let longEnglishPlaceholder =
        "We thought all of this had been over long ago, until she put that old file back on the table that night."
    
    
    /// 测试语料:长度集中在 36–52 字,模拟翻译字幕的典型长句。
    static let longSentences: [String] = [
        "我们原本以为这件事已经彻底过去了,直到那天晚上她把那份旧文件重新放回桌上。",
        "如果你现在就走,我们之前商量好的所有安排都会作废,到时候没人能替你收拾这个局面。",
        "他说这话的时候语气很平静,但手指一直在桌面上敲,那是我第一次觉得他在说谎。",
        "整个房间安静了大概十秒钟,然后她轻声问我,是不是从一开始就知道结果会变成这样。",
        "我知道你不想听这些,可我必须在你做决定之前把那天发生的事原原本本地讲一遍。",
        "外面下着雨,车停在路边一直没有熄火,我们就那样坐着谁也不说话,等了将近半个小时。",
        "那份清单上写着十二个名字,其中三个已经被划掉,而划掉它们的人此刻正坐在我对面。",
        "你也许会觉得我反应过度,但换成任何一个人,在看到那封信的第二页时都会做出同样的选择。",
        "后来我花了很长时间才明白,他那天之所以没有回头,并不是因为他不在乎,而是因为他不敢。",
        "我们把所有的证据按时间顺序摆在桌上,才发现真正的问题从来不是谁撒了谎这么简单。",
        "如果这段对话被第三个人听到,他大概会以为我们在争吵,其实我们只是在确认同一件事。",
        "灯熄掉之后,走廊尽头那扇门开了一条缝,有人站在那里听了很久,然后又悄悄把门关上了。",
    ]
}
