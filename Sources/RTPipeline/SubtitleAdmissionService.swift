import Foundation
import RTCore
import RTModel
import RTVerify

// MARK: - Utterance（字幕准入的领域模型）
//
// HV-32：一条「话语实例」的身份与生命周期。文本可以重复，实例身份（UtteranceKey）唯一；
// 准入、去重、历史禁回全部围绕 UtteranceKey / HistoryMark 展开，文本指纹只用于诊断。

public enum UtteranceStatus: String, Equatable, Sendable {
    case admitted
    case shown
    case committed
    case history
    case rejected
}

public struct Utterance: Identifiable, Equatable, Sendable {
    public let id: Int64
    /// 话语实例身份；系统识别/旧探针无元数据时可为 nil（仍每条独立成实例）。
    public let key: UtteranceKey?
    public var sourceText: String
    public var normalizedText: String
    public var origin: CaptureSourceTag?
    public var firstSeenAt: Date
    public var status: UtteranceStatus
    public var historyMark: HistoryMark?
    /// 同一实例的改写版本号（partial 更新递增）。
    public var revision: Int
    public var isFinal: Bool

    public init(id: Int64, sourceText: String, origin: CaptureSourceTag? = nil,
                firstSeenAt: Date = Date(), status: UtteranceStatus = .admitted,
                historyMark: HistoryMark? = nil, key: UtteranceKey? = nil,
                revision: Int = 0, isFinal: Bool = false) {
        self.id = id
        self.key = key
        self.sourceText = sourceText
        self.normalizedText = HistoryMark.normalizedText(sourceText)
        self.origin = origin
        self.firstSeenAt = firstSeenAt
        self.status = status
        self.historyMark = historyMark
        self.revision = revision
        self.isFinal = isFinal
    }
}

// MARK: - SubtitleAdmissionService（单一字幕准入层）

/// HV-32：所有字幕文本进入流水线统一走 `admit(text:utteranceKey:...)`。
/// - 同一个 UtteranceKey / 同一个 HistoryMark 已显示或已入历史 → 拒绝（duplicateOccurrence / markedInstance）；
/// - 回放候选（桥 is_replay_candidate）或同源同 epoch 重叠音频区间且文本高度相似 → 拒绝（replaySameInterval）；
/// - 新 UtteranceKey + 新音频区间 → 接受，即使文本与历史某句完全相同；分配全新 Utterance 与全新 HistoryMark；
/// - 显式带标旧 Cue/旧 HistoryMark 从任何入口再进入 → 拒绝（markedInstance）。
/// 文本指纹不再作为上屏否决条件；`aliasHistory` 已删除。
public final class SubtitleAdmissionService: @unchecked Sendable {

    public enum RejectReason: String, Equatable, Sendable {
        case empty
        case duplicateOccurrence    // 同一话语实例（同 UtteranceKey）重复到达
        case markedInstance         // 同一 mark / 带标旧对象再次进入
        case replaySameInterval     // 同源同 epoch 重叠区间回放 / 桥回放候选
        case displayStale           // 保留枚举兼容（显示态已纯投影，正常不再产生）
    }

    public enum Decision: Equatable {
        case accept
        case reject(reason: RejectReason)
        case split(kept: [String], rejected: [String])
    }

    public struct Stats: Equatable, Sendable {
        public var accepted = 0
        public var rejectedEmpty = 0
        public var rejectedDuplicateOccurrence = 0
        public var rejectedMarkedInstance = 0
        public var rejectedReplaySameInterval = 0
        public var displayRejected = 0
        public var splitAccepted = 0
        public var splitRejectedPieces = 0
        /// 兼容旧统计名：历史回放拦截 = replaySameInterval。
        public var rejectedHistory: Int { rejectedReplaySameInterval }
        /// HV-32 已删除短句同文拦截规则，恒 0（保留字段兼容旧读取方）。
        public var blockedNewUtteranceSameText: Int { 0 }
        public var totalRejected: Int {
            rejectedEmpty + rejectedDuplicateOccurrence + rejectedMarkedInstance
                + rejectedReplaySameInterval + displayRejected
        }
    }

    public let historyStore: HistoryMarkStore
    private let lock = NSLock()
    private var _stats = Stats()
    private var _utterances: [Int64: Utterance] = [:]
    private var _utteranceOrder: [Int64] = []
    private var _utteranceByKey: [UtteranceKey: Int64] = [:]
    private var nextUtteranceID: Int64 = 1
    private var lastRejectLogAt: [String: TimeInterval] = [:]
    /// 保留常量兼容旧引用；HV-32 不再有短句同文规则。
    public static let shortUtteranceMaxChars = 24
    public static let maxUtterancesInMemory = 512

    public init(historyStore: HistoryMarkStore = HistoryMarkStore()) {
        self.historyStore = historyStore
    }

    public var stats: Stats {
        lock.lock(); defer { lock.unlock() }
        return _stats
    }

    public var utterances: [Utterance] {
        lock.lock(); defer { lock.unlock() }
        return _utteranceOrder.compactMap { _utterances[$0] }
    }

    public func utterance(id: Int64) -> Utterance? {
        lock.lock(); defer { lock.unlock() }
        return _utterances[id]
    }

    public func utterance(for key: UtteranceKey) -> Utterance? {
        lock.lock(); defer { lock.unlock() }
        guard let id = _utteranceByKey[key] else { return nil }
        return _utterances[id]
    }

    public func updateUtterance(id: Int64, status: UtteranceStatus, historyMark: HistoryMark? = nil) {
        lock.lock()
        if var u = _utterances[id] {
            u.status = status
            if let historyMark { u.historyMark = historyMark }
            _utterances[id] = u
        }
        lock.unlock()
    }

    public func markCommitted(key: UtteranceKey?, mark: HistoryMark?) {
        guard let key else { return }
        lock.lock()
        if let id = _utteranceByKey[key], var u = _utterances[id] {
            u.status = .history
            u.historyMark = mark
            _utterances[id] = u
        }
        lock.unlock()
    }

    private func noteLog(_ gate: String, _ text: String, _ reason: RejectReason, key: UtteranceKey?) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let logKey = key.map { "k:\($0.streamEpoch):\($0.seq):\($0.audioStartMs)" } ?? HistoryMark.fingerprint(clean)
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let shouldLog: Bool
        if let last = lastRejectLogAt[logKey], now - last < 1.0 {
            shouldLog = false
        } else {
            shouldLog = true
            lastRejectLogAt[logKey] = now
            if lastRejectLogAt.count > 512 {
                lastRejectLogAt = lastRejectLogAt.filter { now - $0.value < 2.0 }
            }
        }
        lock.unlock()
        guard shouldLog else { return }
        Log.write("admission: 拒收 [\(gate)] reason=\(reason.rawValue) text=[\(String(clean.prefix(24)))] key=\(key.map { "epoch\($0.streamEpoch)#seq\($0.seq)" } ?? "-")")
    }

    private func reject(_ text: String, gate: String, reason: RejectReason,
                        key: UtteranceKey? = nil, gateSuffix: String? = nil) -> Decision {
        if reason == .replaySameInterval || reason == .markedInstance || reason == .duplicateOccurrence {
            _ = historyStore.reject(text: text, gate: gate + (gateSuffix ?? ""),
                                    reason: reason.rawValue, rejectKey: key.map { "\($0.streamEpoch):\($0.seq):\($0.startMs)" })
        }
        lock.lock()
        switch reason {
        case .empty: _stats.rejectedEmpty += 1
        case .duplicateOccurrence: _stats.rejectedDuplicateOccurrence += 1
        case .markedInstance: _stats.rejectedMarkedInstance += 1
        case .replaySameInterval: _stats.rejectedReplaySameInterval += 1
        case .displayStale: _stats.displayRejected += 1
        }
        lock.unlock()
        noteLog(gate, text, reason, key: key)
        return .reject(reason: reason)
    }

    private func updateExistingUtterance(id: Int64, text: String, isFinal: Bool) -> Decision {
        lock.lock()
        if var u = _utterances[id] {
            u.sourceText = text
            u.normalizedText = HistoryMark.normalizedText(text)
            u.revision += 1
            u.isFinal = u.isFinal || isFinal
            _utterances[id] = u
        }
        lock.unlock()
        return .accept
    }

    private func recordAdmittedUtterance(_ text: String, origin: CaptureSourceTag?, key: UtteranceKey?, isFinal: Bool) -> Decision {
        lock.lock()
        let id = nextUtteranceID
        nextUtteranceID += 1
        let stored = Utterance(id: id, sourceText: text, origin: origin,
                               firstSeenAt: Date(), status: .admitted, historyMark: nil,
                               key: key, revision: 0, isFinal: isFinal)
        _utterances[id] = stored
        _utteranceOrder.append(id)
        if let key { _utteranceByKey[key] = id }
        if _utteranceOrder.count > Self.maxUtterancesInMemory {
            let overflow = _utteranceOrder.count - Self.maxUtterancesInMemory
            let dropIDs = Array(_utteranceOrder.prefix(overflow))
            _utteranceOrder.removeFirst(overflow)
            for k in dropIDs {
                if let u = _utterances[k] {
                    if let uk = u.key, _utteranceByKey[uk] == k { _utteranceByKey.removeValue(forKey: uk) }
                }
                _utterances.removeValue(forKey: k)
            }
        }
        _stats.accepted += 1
        lock.unlock()
        return .accept
    }

    private func similarText(_ a: String, _ b: String) -> Bool {
        let na = HistoryMark.normalizedText(a)
        let nb = HistoryMark.normalizedText(b)
        guard !na.isEmpty, !nb.isEmpty else { return false }
        if na == nb { return true }
        let shorter = min(na.count, nb.count), longer = max(na.count, nb.count)
        guard shorter >= 4, Double(shorter) >= Double(longer) * 0.8 else { return false }
        return na.contains(nb) || nb.contains(na)
    }

    /// 同源同 epoch 音频区间重叠且文本高度相似 → 回放；新 key + 新不重叠区间 → 放行。
    private func isReplayOverlap(text: String, key: UtteranceKey) -> Bool {
        lock.lock()
        let candidates: [(String, UtteranceKey?)] = _utteranceOrder.compactMap { id in
            guard let u = _utterances[id] else { return nil }
            return (u.sourceText, u.key)
        }
        lock.unlock()
        for (otherText, otherKey) in candidates {
            guard let otherKey else { continue }
            guard key.overlapsAudio(otherKey), key.seq != otherKey.seq else { continue }
            if similarText(text, otherText) { return true }
        }
        return false
    }

    /// 单一准入入口：按话语实例判定。
    @discardableResult
    public func admit(text: String, origin: CaptureSourceTag? = nil, gate: String = "admission",
                      utteranceKey: UtteranceKey? = nil, isReplayCandidate: Bool = false,
                      isFinal: Bool = false, mark: HistoryMark? = nil) -> Decision {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return reject(clean, gate: gate, reason: .empty, key: utteranceKey) }
        // 1) 桥回放候选 / 整段回放（不按文本指纹猜）
        if isReplayCandidate {
            Log.write("admission: 回放候选 [\(gate)] text=[\(String(clean.prefix(24)))] key=\(utteranceKey.map { "epoch\($0.streamEpoch)#seq\($0.seq)" } ?? "-")")
            return reject(clean, gate: gate, reason: .replaySameInterval, key: utteranceKey)
        }
        // 2) 显式带标旧对象（旧 Cue / 旧 HistoryMark）再次进入 → 拒绝
        if mark != nil {
            return reject(clean, gate: gate, reason: .markedInstance, key: utteranceKey)
        }
        // 3) 同一个 UtteranceKey 的重复到达：已入历史/已显示 → 拒绝；未定稿的 partial→final 改写 → 同实例更新
        if let key = utteranceKey {
            lock.lock()
            let existingID = _utteranceByKey[key]
            let existing = existingID.flatMap { _utterances[$0] }
            lock.unlock()
            if let existing {
                if existing.historyMark != nil || existing.status == .history || existing.status == .committed {
                    return reject(clean, gate: gate, reason: .markedInstance, key: key)
                }
                if existing.isFinal && isFinal {
                    return reject(clean, gate: gate, reason: .duplicateOccurrence, key: key)
                }
                if isReplayOverlap(text: clean, key: key) {
                    return reject(clean, gate: gate, reason: .replaySameInterval, key: key)
                }
                return updateExistingUtterance(id: existing.id, text: clean, isFinal: isFinal)
            }
            // 4) 同源同 epoch 不同 seq 但音频区间重叠且文本高度相似 → 同区间回放
            if isReplayOverlap(text: clean, key: key) {
                return reject(clean, gate: gate, reason: .replaySameInterval, key: key)
            }
        }
        // 5) 新 UtteranceKey + 新区间 → 接受，即使文本与历史某句完全一致（新实例新 mark）
        return recordAdmittedUtterance(clean, origin: origin, key: utteranceKey, isFinal: isFinal)
    }

    /// 逐片段准入（拆句/过程验证/超长 final 用）：新实例片段全部保留；整段回放才拒绝。
    public func admitPieces(_ pieces: [String], gate: String = "admission-pieces",
                            utteranceKey: UtteranceKey? = nil,
                            isReplayCandidate: Bool = false) -> (kept: [String], rejected: [String]) {
        if isReplayCandidate {
            for p in pieces where !p.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                _ = reject(p, gate: gate, reason: .replaySameInterval, key: utteranceKey)
            }
            return ([], pieces)
        }
        var kept: [String] = []
        var rejected: [String] = []
        for raw in pieces {
            let p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !p.isEmpty else { continue }
            switch admit(text: p, gate: gate, utteranceKey: nil, isReplayCandidate: false, isFinal: false) {
            case .accept:
                kept.append(p)
            case .split(let k, let r):
                kept.append(contentsOf: k); rejected.append(contentsOf: r)
            case .reject:
                rejected.append(p)
            }
        }
        return (kept, rejected)
    }

    // MARK: 下游入口查询（统一经此，不再各自读 HistoryMarkStore）

    /// 诊断查询：文本是否在历史中出现过（不参与准入）。
    public func isMarked(text: String) -> Bool {
        historyStore.isMarked(text: text)
    }

    /// 仅诊断：最近一条同文本历史 mark id（不参与准入）。
    public func markID(for text: String) -> Int64? {
        historyStore.markID(for: text)
    }

    public func markID(forKey key: UtteranceKey) -> Int64? {
        historyStore.markID(forKey: key)
    }

    /// 下游旧文本闸门：HV-32 已废除文本指纹否决；只有显式带标对象才拒（调用点传 mark 不走这里）。
    public func blockIfHistory(_ text: String, gate: String) -> Bool {
        _ = text; _ = gate
        return false
    }

    public func blockIfMarked(_ mark: HistoryMark?, text: String = "", gate: String = "marked-object") -> Bool {
        guard mark != nil else { return false }
        _ = reject(text, gate: gate, reason: .markedInstance)
        return true
    }

    /// 显示态纯投影：新实例同文允许上屏；带标行自身更新译文也允许。
    public func allowsDisplay(text: String, ownedMark: HistoryMark?, gate: String = "display") -> Bool {
        _ = text; _ = ownedMark; _ = gate
        return true
    }

    /// 写历史时打唯一标记：同 UtteranceKey 复用同 mark；新 key（即使同文本）分配全新 mark。
    @discardableResult
    public func registerHistory(text: String, origin: CaptureSourceTag? = nil, row: Int? = nil,
                                utteranceKey: UtteranceKey? = nil) -> HistoryMark? {
        let mark = historyStore.register(text: text, origin: origin, row: row, utteranceKey: utteranceKey)
        if let utteranceKey { markCommitted(key: utteranceKey, mark: mark) }
        return mark
    }

    public func registerHistory(cue: Cue, row: Int? = nil) -> HistoryMark? {
        if let existing = cue.historyMark {
            if let r = row, existing.row == nil { historyStore.setRow(id: existing.id, row: r) }
            return existing
        }
        let mark = historyStore.register(cue: cue, row: row)
        if let key = cue.utteranceKey { markCommitted(key: key, mark: mark) }
        return mark
    }

    public func setHistoryRow(id: Int64, row: Int) {
        historyStore.setRow(id: id, row: row)
    }

    /// 开始一次新的监听会话：只清空“本轮会话的在途话语/回放判定窗口与日志限频”，
    /// 保留 historyStore 里的历史标记与已落盘流水（历史仍用于诊断/后续 UI，不随新监听丢失）。
    /// 话语身份由 PipelineCoordinator 在 beginListeningSession 时换新 sessionID，
    /// 避免识别桥每轮重新从 epoch=1/seq=1/audio=[0,...] 计数时与上一轮 key 撞车。
    public func beginSession() {
        lock.lock()
        _utterances.removeAll()
        _utteranceOrder.removeAll()
        _utteranceByKey.removeAll()
        lastRejectLogAt.removeAll()
        lock.unlock()
    }

    public func clearHistory() {
        historyStore.clear()
        lock.lock()
        _utterances.removeAll()
        _utteranceOrder.removeAll()
        _utteranceByKey.removeAll()
        lastRejectLogAt.removeAll()
        lock.unlock()
    }
}
