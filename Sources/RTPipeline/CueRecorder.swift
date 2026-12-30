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

    /// 当前设置（仅用于读取目标语言；弱引用，避免与设置存储循环持有）
    public weak var settings: SettingsStore?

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
    /// 根因修复：带话语实例 key 的“终稿已提交”登记（草稿升终稿后用，避免队列再把它当未提交重复上屏）。
    public var noteCommitWithKey: @MainActor (String, UtteranceKey?) -> Void = { _, _ in }

    /// 把一句放进落库队列。
    ///
    /// 有译文 → 立即落库；译文为空（如占位）→ 补翻后落库（最多等 1.5 秒）。
    /// P0-1：不再用跨语言长度比判“截断”触发重复翻译；长度只作诊断/复核标记。
    /// 队列串行,保证历史顺序与说话顺序一致。
    public func enqueueForRecord(text: String, target: String, origin: CaptureSourceTag? = nil) {
        recordQueue.append(PendingRecord(text: text, target: target, origin: origin))
        guard !drainingRecords else { return }
        drainingRecords = true
        Task { @MainActor in
            while !self.recordQueue.isEmpty {
                var item = self.recordQueue[0]
                let t = item.target.trimmingCharacters(in: .whitespacesAndNewlines)
                if t.isEmpty {
                    if let translated = await self.translateForRecord(item.text) {
                        item.target = translated
                    }
                }
                let finalTarget = item.target.trimmingCharacters(in: .whitespacesAndNewlines)
                // R2-2/R2-3：取不到合法译文时写空译文位，不把原文伪装成译文。
                self.recordCue(source: item.text, target: finalTarget, origin: item.origin)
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
                    guard TranslationText.isUsableTranslation(source: text, target: o, targetLocale: self.settings?.targetLocale ?? "zh-Hans") else { return nil }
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
        let st = TargetStateValidator.make(source: clean, candidate: target,
                                           targetLocale: settings?.targetLocale ?? "zh-Hans",
                                           provisional: false)
        let safeTarget = st.text
        let row = subLog.append(source: clean, target: safeTarget, origin: origin, markID: mark0?.id)
        var mark = mark0
        if let id = mark0?.id {
            admission.setHistoryRow(id: id, row: row)
            mark?.row = row
        }
        cues.append(Cue(source: clean, target: safeTarget, targetState: st, isFinal: true,
                        asrMs: asrMsProvider(), mtMs: mtMsProvider(), sentenceID: nil, logRow: row,
                        origin: origin, spokenAt: Date(), degraded: degraded, historyMark: mark))
        Log.write("record: [\(String(clean.prefix(16)))] => [\(String(safeTarget.prefix(16)))]")
    }

    /// 历史行稳定身份查找：UtteranceKey 优先；无 key 的旧探针/旧调用退回 sentenceID。
    /// 只在同一话语实例内合并：已有行带不同 UtteranceKey 时绝不复用（同文不同句必须各自成行）。
    public func historyIndex(for utteranceKey: UtteranceKey?, sentenceID: Int?) -> Int? {
        if let utteranceKey,
           let idx = cues.firstIndex(where: { $0.utteranceKey == utteranceKey }) {
            return idx
        }
        if let sentenceID {
            return cues.firstIndex(where: { cue in
                guard cue.sentenceID == sentenceID else { return false }
                guard let utteranceKey else { return true }
                return cue.utteranceKey == nil || cue.utteranceKey == utteranceKey
            })
        }
        return nil
    }

    /// 改内存里某条 cue 的译文，并同步改磁盘流水的同一行（P0：落盘与内存一致，磁盘不留原文占位）。
    public func updateCueTarget(_ idx: Int, _ target: String, verified: Bool? = nil) {
        guard cues.indices.contains(idx) else { return }
        let st = TargetStateValidator.make(source: cues[idx].source, candidate: target,
                                           targetLocale: settings?.targetLocale ?? "zh-Hans",
                                           provisional: !cues[idx].isFinal,
                                           verified: verified ?? cues[idx].targetState.verified)
        let safeTarget = st.text
        guard cues[idx].target != safeTarget || cues[idx].targetState != st else { return }
        cues[idx].target = safeTarget
        cues[idx].targetState = st
        // F6：一旦换成真正的译文，「降级」小标记就撤掉；不可用译文不撤
        if st.isDisplayable { cues[idx].degraded = false }
        if let row = cues[idx].logRow {
            subLog.updateTarget(row: row, target: safeTarget)
        }
    }

    /// 只改历史行的降级标记（F6：保留原文时显示「降级」小标签；不改落盘格式）
    public func updateCueDegraded(_ idx: Int, _ degraded: Bool) {
        guard cues.indices.contains(idx), cues[idx].degraded != degraded else { return }
        cues[idx].degraded = degraded
    }


    /// 根因修复：把同一句此前以草稿形式上屏的历史行升为定稿（草稿不注册终稿去重，
    /// 终稿到达必须能替换历史文本并登记已提交，不能被“同实例已定稿提交过”跳过）。
    @discardableResult
    public func finalizeHistory(sentenceID: Int, target: String, revision: Int?,
                                utteranceKey: UtteranceKey? = nil, verified: Bool = false) -> Bool {
        // 同一句草稿行按稳定身份只应占一行；若旧数据残留多条，升级最早一条（其余不再新增）。
        // 有 UtteranceKey 时优先按它定位（pushCurrentUp 可能已清掉 sentenceID）；否则退回句号。
        let matchedIdx: Int? = {
            if let utteranceKey, let keyIdx = cues.firstIndex(where: { $0.utteranceKey == utteranceKey }) {
                return keyIdx
            }
            return cues.firstIndex(where: { $0.sentenceID == sentenceID })
        }()
        guard let idx = matchedIdx else { return false }
        if cues[idx].sentenceID == nil { cues[idx].sentenceID = sentenceID }
        if let revision, revision < cues[idx].revision { return false }
        // 终稿译文必须是可用译文；源文占位/同文不算终稿（草稿保持原样，等下一次有效结果）。
        guard TranslationText.isUsableTranslation(source: cues[idx].source, target: target, targetLocale: settings?.targetLocale ?? "zh-Hans") else {
            Log.write("回填: 句号 #\(sentenceID) 终稿译文不可用,保留草稿历史行")
            return false
        }
        let wasFinal = cues[idx].isFinal
        let alreadySameFinalTarget = wasFinal && cues[idx].target == target
        if let revision { cues[idx].revision = revision }
        if !alreadySameFinalTarget || (verified && !cues[idx].targetState.verified) {
            cues[idx].isFinal = true
            updateCueTarget(idx, target, verified: verified)
            cues[idx].degraded = false
        }
        // 草稿行创建时不注册 HistoryMark（不能让未翻译原文进入已播清单）；
        // 只有终稿到达才分配/绑定 mark，并同步更新磁盘行尾 #mark=。
        if cues[idx].historyMark == nil {
            let mark0 = admission.registerHistory(text: cues[idx].source, origin: cues[idx].origin,
                                                  row: cues[idx].logRow,
                                                  utteranceKey: cues[idx].utteranceKey)
            cues[idx].historyMark = mark0
            if let id = mark0?.id, let row = cues[idx].logRow {
                subLog.setMarkID(row: row, markID: id)
            }
        }
        if !wasFinal { noteCommitWithKey(cues[idx].source, cues[idx].utteranceKey) }
        // 终稿交付与队列迟到回填可能会各调一次 finalizeHistory：同一行已是终稿时幂等返回，
        // 不再重复写日志/重复打标（日志一句最多一条「草稿升终稿」）。
        if !alreadySameFinalTarget {
            Log.write("cue: 草稿升终稿 #\(sentenceID) → \(String(target.prefix(24))) mark=\((cues[idx].historyMark?.id).map(String.init) ?? "-")")
        }
        return true
    }

    /// 译文到达时回填历史。
    ///
    /// 上移那一刻译文常常还没回来(记进去的是英文原文)。等它到了就把那条补成中文,
    /// 否则历史列表会留下一串"英文原文当译文"的记录。
    /// P0-2：历史回填只针对已经存在的历史行（草稿/终稿）。预览缓存或待入队阶段尚无行时，
    /// 调用方必须先查询，不要把“还没有行”当成异常写日志或猜文本。
    public func hasHistoryCue(sentenceID: Int) -> Bool {
        cues.contains { $0.sentenceID == sentenceID }
    }

    public func backfillHistory(text: String, target: String, sentenceID: Int? = nil,
                         revision: Int? = nil,
                         replaceExisting: Bool = false) {
        guard !target.isEmpty else { return }
        // 引擎对某些短句/口语片段会原样返回原文。那不是"译文",写进去只会让
        // 历史里出现两行一模一样的字(用户看到的就是这个)。
        guard TranslationText.isUsableTranslation(source: text, target: target, targetLocale: settings?.targetLocale ?? "zh-Hans") else {
            Log.write("回填: 译文与原文相同(或仅标点差异),跳过")
            return
        }
        if let sentenceID {
            if let idx = cues.firstIndex(where: { $0.sentenceID == sentenceID }) {
                if let revision, revision < cues[idx].revision {
                    Log.write("回填: 丢弃旧版本 #\(sentenceID) rev=\(revision) 当前=\(cues[idx].revision)")
                    return
                }
                if let revision { cues[idx].revision = revision }
                // P0-1：非空译文一律按契约上屏/回填；不再用长度比否决或覆盖已有有效译文。
                if replaceExisting || !cues[idx].targetState.isDisplayable
                    || cues[idx].target.isEmpty {
                    updateCueTarget(idx, target)
                    Log.write("cue: 按句号 #\(sentenceID) 回填历史 → \(String(target.prefix(24)))")
                }
            } else {
                Log.write("回填: 句号 #\(sentenceID) 尚无历史记录,暂不按文本猜测")
            }
            return
        }
        if let idx = cues.lastIndex(where: { $0.source == text }) {
            // P0-1：只修“退回原文/空占位”；已有有效译文不因长度比被覆盖。
            if !cues[idx].targetState.isDisplayable || cues[idx].target.isEmpty {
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
