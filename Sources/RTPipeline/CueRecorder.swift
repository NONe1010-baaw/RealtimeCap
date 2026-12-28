import Combine
import Foundation
import RTCore
import RTModel
import RTASR
import RTTranslation
import RTVerify
import RTStyle

// MARK: - CueRecorder（阶段 3.3）
//
// 历史记录（内存 capped）+ 落盘流水（SubtitleLog）+ 落库队列 + 译文回填。
// 原 AppModel 的 cues / maxCuesInMemory / PendingRecord / recordQueue / drainingRecords /
// updateCueTarget / recordCue / enqueueForRecord / translateForRecord / backfillHistory 原样搬出。
// 与其余对象的联系全部走注入闭包（翻译函数、当前 asr/mt 毫秒、判重/记提交）。

@MainActor
public final class CueRecorder: ObservableObject {

    public init() {}

    /// 落盘流水（默认共享；单测可注入临时文件实例）
    public var subLog: SubtitleLog = .shared

    /// B-2：单一字幕准入服务（由 PipelineCoordinator 注入共享实例；独立使用/单测各有默认）
    public var admission = SubtitleAdmissionService()
    /// 兼容只读访问历史账本本体
    public var historyMarks: HistoryMarkStore { admission.historyStore }

    /// 已提交的历史
    /// 界面用的最近记录。
    ///
    /// 全量流水写在磁盘(`SubtitleLog`),这里只留最近若干条供主窗口滚动查看 ——
    /// 目的是把常驻内存压到常数级,不再随播放时长增长。
    @Published public var cues: [Cue] = []
    /// 内存里保留的条数。够回看一小段即可,再多对用户没有增量价值。
    public static let maxCuesInMemory = 100

    public var recordQueue: [PendingRecord] = []
    public var drainingRecords = false

    // 注入依赖（装配根接线）
    /// 完整句翻译（原 engine.translate）
    public var translator: @MainActor (String) async throws -> (String, Double) = { _ in
        throw CancellationError()
    }
    /// 写入历史条目时记下的当前 asr / mt 毫秒（原 AppModel.currentAsrMs / currentMtMs）
    public var asrMsProvider: @MainActor () -> Double = { 0 }
    public var mtMsProvider: @MainActor () -> Double = { 0 }
    /// 判重 / 记提交（原 AppModel.isRecentCommitted / noteCommitted，属队列判重基准）
    public var checkRecent: @MainActor (String) -> Bool = { _ in false }
    public var noteCommit: @MainActor (String) -> Void = { _ in }

    /// 把一句放进落库队列。
    ///
    /// 有完整译文 → 立即落库;译文缺失或疑似截断 → 先补翻,拿到再落库(最多等 1.5 秒)。
    /// 队列串行,保证历史顺序与说话顺序一致。
    public func enqueueForRecord(text: String, target: String, origin: CaptureSourceTag? = nil) {
        recordQueue.append(PendingRecord(text: text, target: target, origin: origin))
        guard !drainingRecords else { return }
        drainingRecords = true
        Task { @MainActor in
            while !self.recordQueue.isEmpty {
                var item = self.recordQueue[0]
                let t = item.target.trimmingCharacters(in: .whitespacesAndNewlines)
                let truncated = !t.isEmpty && item.text.count >= 12
                    && Double(t.count) < Double(item.text.count) * 0.25
                if t.isEmpty || truncated {
                    if let translated = await self.translateForRecord(item.text) {
                        item.target = translated
                    }
                }
                let finalTarget = item.target.trimmingCharacters(in: .whitespacesAndNewlines)
                self.recordCue(source: item.text, target: finalTarget.isEmpty ? item.text : finalTarget, origin: item.origin)
                self.recordQueue.removeFirst()
            }
            self.drainingRecords = false
        }
    }

    /// 落库专用翻译:一次完整句翻译,带 1.5 秒超时(超时返回 nil,由调用方退回原文)。
    public func translateForRecord(_ text: String) async -> String? {
        await withTaskGroup(of: String?.self) { group in
            group.addTask { @MainActor in
                do {
                    let (out, _) = try await self.translator(text)
                    let o = out.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !o.isEmpty,
                          CueText.normalizedForCompare(o) != CueText.normalizedForCompare(text) else { return nil }
                    return o
                } catch { return nil }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// 只负责"写一条历史":历史闸门 + 判重 + 打标(register) + 追加 + 落盘。不碰屏幕、不朗读。
    public func recordCue(source: String, target: String, origin: CaptureSourceTag? = nil,
                          degraded: Bool = false) {
        let clean = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if admission.blockIfHistory(clean, gate: "CueRecorder.recordCue") { return }
        // 判重范围：最近 3 条 + duplicateWindow 时间窗（2026-12-27 P0）
        if checkRecent(clean) {
            Log.write("record: 跳过重复(\(clean.count) 字)")
            return
        }
        noteCommit(clean)
        // C：唯一打标入口 register；先分配 mark 拿 id，再落盘行尾写 #mark=<id>，随后回填 row。
        let mark0 = admission.registerHistory(text: clean, origin: origin, row: nil)
        let row = subLog.append(source: clean, target: target, origin: origin, markID: mark0?.id)
        var mark = mark0
        if let id = mark0?.id {
            admission.setHistoryRow(id: id, row: row)
            mark?.row = row
        }
        cues.append(Cue(source: clean, target: target, isFinal: true,
                        asrMs: asrMsProvider(), mtMs: mtMsProvider(), sentenceID: nil, logRow: row,
                        origin: origin, spokenAt: Date(), degraded: degraded, historyMark: mark))
        Log.write("record: [\(String(clean.prefix(16)))] => [\(String(target.prefix(16)))]")
    }

    /// 改内存里某条 cue 的译文，并同步改磁盘流水的同一行（P0：落盘与内存一致，磁盘不留原文占位）。
    public func updateCueTarget(_ idx: Int, _ target: String) {
        guard cues.indices.contains(idx), cues[idx].target != target else { return }
        cues[idx].target = target
        // F6：一旦换成真正的译文，「降级」小标记就撤掉
        cues[idx].degraded = false
        if let row = cues[idx].logRow {
            subLog.updateTarget(row: row, target: target)
        }
    }

    /// 只改历史行的降级标记（F6：保留原文时显示「降级」小标签；不改落盘格式）
    public func updateCueDegraded(_ idx: Int, _ degraded: Bool) {
        guard cues.indices.contains(idx), cues[idx].degraded != degraded else { return }
        cues[idx].degraded = degraded
    }

    /// 译文到达时回填历史。
    ///
    /// 上移那一刻译文常常还没回来(记进去的是英文原文)。等它到了就把那条补成中文,
    /// 否则历史列表会留下一串"英文原文当译文"的记录。
    public func backfillHistory(text: String, target: String, sentenceID: Int? = nil,
                         revision: Int? = nil,
                         replaceExisting: Bool = false) {
        guard !target.isEmpty else { return }
        // 引擎对某些短句/口语片段会原样返回原文。那不是"译文",写进去只会让
        // 历史里出现两行一模一样的字(用户看到的就是这个)。
        guard CueText.normalizedForCompare(target) != CueText.normalizedForCompare(text) else {
            Log.write("回填: 译文与原文相同(或仅标点差异),跳过")
            return
        }
        if let sentenceID {
            if let idx = cues.lastIndex(where: { $0.sentenceID == sentenceID }) {
                if let revision, revision < cues[idx].revision {
                    Log.write("回填: 丢弃旧版本 #\(sentenceID) rev=\(revision) 当前=\(cues[idx].revision)")
                    return
                }
                if let revision { cues[idx].revision = revision }
                let looksTruncated = cues[idx].target.count * 13 < Int(Double(target.count) * 10)
                if replaceExisting || cues[idx].target == cues[idx].source
                    || cues[idx].target.isEmpty || looksTruncated {
                    updateCueTarget(idx, target)
                    Log.write("cue: 按句号 #\(sentenceID) 回填历史 → \(String(target.prefix(24)))")
                }
            } else {
                Log.write("回填: 句号 #\(sentenceID) 尚无历史记录,暂不按文本猜测")
            }
            return
        }
        if let idx = cues.lastIndex(where: { $0.source == text }) {
            // 除了"退回原文/空",截断的译文也要修:中文常只有原文的 1/2~1/3,
            // 若新译文明显更长(多出 30% 以上),说明旧的是半句,覆盖它。
            let looksTruncated = cues[idx].target.count * 13 < Int(Double(target.count) * 10)
            if cues[idx].target == cues[idx].source || cues[idx].target.isEmpty || looksTruncated {
                let oldT = cues[idx].target
                updateCueTarget(idx, target)
                Log.write("cue: 回填 [\(String(oldT.prefix(10)))] → [\(String(target.prefix(10)))] 源=[\(String(text.prefix(8)))]")
                _ = oldT; _ = (0)
                Log.write("cue: 回填历史 → \(String(cues[idx].target.prefix(24)))(\(cues[idx].target.count) 字)")
            }
            return
        }
        Log.write("回填: 没找到 text=[\(String(text.prefix(16)))] last=[\(String(cues.last?.source.prefix(16) ?? "-"))] n=\(cues.count)")
    }
}