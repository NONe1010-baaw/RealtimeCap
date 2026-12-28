import Foundation
import RTCore
import RTModel
import RTVerify

/// C / HV-32：历史标记账本（会话级，按话语实例记账）
/// 进入历史 = 进入「已播清单」：每条新话语都分配全新的 HistoryMark（即使文本相同）。
/// 标记只属于一个 UtteranceKey；文本指纹仅保留用于诊断/同实例改写审计，绝不再作为上屏否决索引。
public final class HistoryMarkStore: @unchecked Sendable {

    public enum Admission: Equatable {
        case accept
        case rejectMarked
        case rejectReplay
        case split(kept: [String], rejected: [String])
    }

    public struct Stats: Equatable {
        public let markedCount: Int
        public let rejectedCount: Int
        public let lastRejectedAt: Date?
    }

    private let lock = NSLock()
    private var _entries: [HistoryMark] = []
    private var byID: [Int64: HistoryMark] = [:]
    /// 话语实例索引：一个 mark 只属于一个 UtteranceKey；同 key 改写复用同 mark。
    private var byUtteranceKey: [UtteranceKey: Int64] = [:]
    /// 仅诊断/审计：同指纹可对应多条历史（副歌重复三遍 = 3 个 mark）。
    private var diagnosticIDsByFingerprint: [String: [Int64]] = [:]
    private var nextID: Int64 = 1
    private var rejectedCount = 0
    private var lastRejectedAt: Date?
    private var lastRejectLogAt: [String: TimeInterval] = [:]

    public init(existing: [HistoryMark] = []) {
        for var m in existing {
            if let k = m.utteranceKey, let oldID = byUtteranceKey[k], let old = byID[oldID] {
                // 旧流水同实例多行：保留原 mark，不重复分配
                if let idx = _entries.firstIndex(where: { $0.id == old.id }) { _entries[idx] = m }
                byID[old.id] = m
                nextID = max(nextID, m.id + 1)
                continue
            }
            _entries.append(m)
            byID[m.id] = m
            if let k = m.utteranceKey { byUtteranceKey[k] = m.id }
            if !m.fingerprint.isEmpty { diagnosticIDsByFingerprint[m.fingerprint, default: []].append(m.id) }
            nextID = max(nextID, m.id + 1)
        }
    }

    // MARK: 只读快照

    public var entries: [HistoryMark] {
        lock.lock(); defer { lock.unlock() }
        return _entries
    }

    public var stats: Stats {
        lock.lock(); defer { lock.unlock() }
        return Stats(markedCount: _entries.count, rejectedCount: rejectedCount,
                     lastRejectedAt: lastRejectedAt)
    }

    public func mark(id: Int64) -> HistoryMark? {
        lock.lock(); defer { lock.unlock() }
        return byID[id]
    }

    public func mark(for key: UtteranceKey) -> HistoryMark? {
        lock.lock(); defer { lock.unlock() }
        guard let id = byUtteranceKey[key] else { return nil }
        return byID[id]
    }

    public func markID(forKey key: UtteranceKey) -> Int64? {
        lock.lock(); defer { lock.unlock() }
        return byUtteranceKey[key]
    }

    /// 仅诊断/查询：返回最近一条同文本历史 mark id；不参与任何准入否决。
    public func markID(for text: String) -> Int64? {
        let fp = HistoryMark.fingerprint(text)
        guard !fp.isEmpty else { return nil }
        lock.lock(); defer { lock.unlock() }
        return diagnosticIDsByFingerprint[fp]?.last
    }

    /// 所有同文本历史 mark（诊断/测试：验证重复三句各自新 mark）。
    public func markIDs(for text: String) -> [Int64] {
        let fp = HistoryMark.fingerprint(text)
        guard !fp.isEmpty else { return [] }
        lock.lock(); defer { lock.unlock() }
        return diagnosticIDsByFingerprint[fp] ?? []
    }

    // MARK: 唯一打标入口

    /// 入历史时调用：同一 UtteranceKey 复用同一 mark；新 key（即使文本相同）分配全新单调 id。
    @discardableResult
    public func register(text: String, origin: CaptureSourceTag? = nil, row: Int? = nil,
                         utteranceKey: UtteranceKey? = nil) -> HistoryMark? {
        let src = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let fp = HistoryMark.fingerprint(src)
        guard !fp.isEmpty else { return nil }
        lock.lock()
        if let key = utteranceKey, let existingID = byUtteranceKey[key], var existing = byID[existingID] {
            if let row { existing.row = row }
            existing.utteranceKey = key
            byID[existing.id] = existing
            if let idx = _entries.firstIndex(where: { $0.id == existing.id }) { _entries[idx] = existing }
            lock.unlock()
            Log.write("history-mark: 同实例复用 #\(existing.id) 原文=[\(String(src.prefix(24)))] 指纹=\(fp.prefix(12)) keySeq=\(key.seq)")
            return existing
        }
        let mark = HistoryMark(id: nextID, fingerprint: fp, source: src,
                               origin: origin, recordedAt: Date(), row: row,
                               utteranceKey: utteranceKey)
        nextID += 1
        _entries.append(mark)
        byID[mark.id] = mark
        if let key = utteranceKey { byUtteranceKey[key] = mark.id }
        diagnosticIDsByFingerprint[fp, default: []].append(mark.id)
        lock.unlock()
        Log.write("history-mark: #\(mark.id) 原文=[\(String(src.prefix(24)))] 来源=\(origin?.rawValue ?? "-") 行=\(row.map(String.init) ?? "-") 指纹=\(fp.prefix(12)) keySeq=\(utteranceKey?.seq ?? -1)")
        NotificationCenter.default.post(name: .realtimeCapHistoryMarked, object: self,
                                        userInfo: ["mark": mark])
        return mark
    }

    /// 由已有 Cue 打标（若已带 mark 则原样返回；带入其 utteranceKey）。
    @discardableResult
    public func register(cue: Cue, row: Int? = nil) -> HistoryMark? {
        if let existing = cue.historyMark {
            if let r = row, existing.row == nil { setRow(id: existing.id, row: r) }
            return existing
        }
        return register(text: cue.source, origin: cue.origin, row: row ?? cue.logRow,
                        utteranceKey: cue.utteranceKey)
    }

    /// 同实例短句改写：只更新该实例 mark 的原文与指纹（供日志显示），不登记跨实例别名索引。
    public func updateSource(id: Int64, source: String, row: Int? = nil) {
        let src = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let fp = HistoryMark.fingerprint(src)
        guard !fp.isEmpty else { return }
        lock.lock()
        guard var m = byID[id] else { lock.unlock(); return }
        m = HistoryMark(id: m.id, fingerprint: fp, source: src, origin: m.origin,
                        recordedAt: m.recordedAt, row: row ?? m.row, utteranceKey: m.utteranceKey)
        byID[id] = m
        if let idx = _entries.firstIndex(where: { $0.id == id }) { _entries[idx] = m }
        diagnosticIDsByFingerprint[fp, default: []].append(id)
        lock.unlock()
    }

    public func setRow(id: Int64, row: Int) {
        lock.lock()
        if var m = byID[id] {
            m.row = row
            byID[id] = m
            if let idx = _entries.firstIndex(where: { $0.id == id }) {
                _entries[idx].row = row
            }
        }
        lock.unlock()
    }

    // MARK: 查询 / 闸门（指纹不再做否决）

    /// 诊断查询：该指纹是否在历史中出现过（不用于准入）。
    public func isMarked(fingerprint: String) -> Bool {
        guard !fingerprint.isEmpty else { return false }
        lock.lock(); defer { lock.unlock() }
        return diagnosticIDsByFingerprint[fingerprint] != nil
    }

    public func isMarked(text: String) -> Bool {
        isMarked(fingerprint: HistoryMark.fingerprint(text))
    }

    /// 带标对象判断：只有显式携带 HistoryMark 的旧对象才算带标；纯文本相同不算。
    public func isMarked(text: String, historyMark: HistoryMark?) -> Bool {
        _ = text
        return historyMark != nil
    }

    @discardableResult
    public func reject(text: String, gate: String, reason: String = "markedInstance", rejectKey: String? = nil) -> Admission {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let logKey = rejectKey ?? HistoryMark.fingerprint(clean)
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        rejectedCount += 1
        lastRejectedAt = Date()
        var shouldLog = false
        if let last = lastRejectLogAt[logKey], now - last < 1.0 {
            shouldLog = false
        } else {
            shouldLog = true
            lastRejectLogAt[logKey] = now
            if lastRejectLogAt.count > 512 {
                lastRejectLogAt = lastRejectLogAt.filter { now - $0.value < 2.0 }
            }
        }
        let hitID = diagnosticIDsByFingerprint[HistoryMark.fingerprint(clean)]?.last
        lock.unlock()
        if shouldLog {
            let idNote = hitID.map { " #\($0)" } ?? ""
            Log.write("history-gate: 拒收 [\(gate)] reason=\(reason) [\(String(clean.prefix(30)))]\(idNote)")
        }
        return reason == "replaySameInterval" ? .rejectReplay : .rejectMarked
    }

    /// 入口闸门：只有「显式带标对象」或「回放候选」才拒绝；文本相同的新实例一律放行。
    public func admit(text: String, gate: String = "gate", mark: HistoryMark? = nil,
                      isReplayCandidate: Bool = false) -> Admission {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return reject(text: clean, gate: gate, reason: "empty") }
        if isReplayCandidate {
            return reject(text: clean, gate: gate, reason: "replaySameInterval")
        }
        if mark != nil {
            return reject(text: clean, gate: gate, reason: "markedInstance")
        }
        return .accept
    }

    /// 逐片段闸门：新实例同文片段全部保留；只有整段回放候选才拒绝。
    public func admitPieces(_ pieces: [String], gate: String = "pieces",
                            isReplayCandidate: Bool = false) -> (kept: [String], rejected: [String]) {
        let clean = pieces.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if isReplayCandidate {
            for p in clean { _ = reject(text: p, gate: gate, reason: "replaySameInterval") }
            return ([], clean)
        }
        return (clean, [])
    }

    public func clear() {
        lock.lock()
        _entries.removeAll()
        byID.removeAll()
        byUtteranceKey.removeAll()
        diagnosticIDsByFingerprint.removeAll()
        rejectedCount = 0
        lastRejectedAt = nil
        lock.unlock()
    }

    /// 启动/恢复会话：从已有流水行批量回填标记（有 markID 保留原 id；旧行无标记则补 register）。
    public func registerExisting(rows: [SubtitleLog.Row]) {
        for row in rows {
            let src = row.source.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !src.isEmpty else { continue }
            let fp = HistoryMark.fingerprint(src)
            let mark = HistoryMark(id: row.markID ?? nextAvailableID(),
                                   fingerprint: fp, source: src,
                                   origin: row.origin, recordedAt: Date(),
                                   row: row.markID == nil ? nil : 0,
                                   utteranceKey: nil)
            registerExisting(mark: mark)
        }
    }

    private func nextAvailableID() -> Int64 {
        lock.lock(); defer { lock.unlock() }
        let id = nextID
        nextID += 1
        return id
    }

    public func registerExisting(mark: HistoryMark) {
        lock.lock()
        if byID[mark.id] == nil {
            _entries.append(mark)
            byID[mark.id] = mark
            if let key = mark.utteranceKey { byUtteranceKey[key] = mark.id }
            if !mark.fingerprint.isEmpty { diagnosticIDsByFingerprint[mark.fingerprint, default: []].append(mark.id) }
            nextID = max(nextID, mark.id + 1)
        }
        lock.unlock()
    }
}
