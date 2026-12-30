import Foundation
import CryptoKit

// MARK: - 字幕条目

public struct Cue: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var source: String
    public var target: String
    public var targetState: TargetState
    public var isFinal: Bool
    public var asrMs: Double
    public var mtMs: Double
    /// 对应队列里的句号;译文迟到时靠它回填,而不是靠原文再比一遍
    public var sentenceID: Int?
    /// 该句原文版本。用于丢弃较旧请求的迟到结果。
    public var revision: Int
    /// 对应 SubtitleLog 落盘流水的行号（2026-12-27 P0：回填/替换时同步改磁盘同一行，磁盘不留原文占位）
    public var logRow: Int?
    /// 分开识别模式的来源标签；单源/合并恒为 nil。
    public var origin: CaptureSourceTag?
    /// 这句话开始说的时间（会议记录第一列）；老调用默认为空。
    public var spokenAt: Date?
    /// 过程验证定稿失败、保留原文 / 未修正结果（F6：历史行显示「降级」小标记）
    public var degraded: Bool
    /// C：进入历史即打上的唯一标记（在途预览可为 nil；凡进历史必非 nil）
    public var historyMark: HistoryMark?
    /// HV-32：该条字幕所属的话语实例（文本相同但 key 不同 = 新一次话语，不是历史回流）。
    public var utteranceKey: UtteranceKey?
    /// R2-4：复核决策状态（未复核/通过/修正/存疑/拒绝）。
    public var reviewDecision: ReviewDecision

    public init(id: UUID = UUID(), source: String, target: String,
         targetState: TargetState? = nil,
         isFinal: Bool = false, asrMs: Double = 0, mtMs: Double = 0,
         sentenceID: Int? = nil, revision: Int = 0, logRow: Int? = nil,
         origin: CaptureSourceTag? = nil, spokenAt: Date? = nil, degraded: Bool = false,
         historyMark: HistoryMark? = nil, utteranceKey: UtteranceKey? = nil,
         reviewDecision: ReviewDecision = .notRun) {
        self.id = id
        self.source = source
        if let targetState {
            self.targetState = targetState
            self.target = targetState.text
        } else {
            self.targetState = target.isEmpty ? .pending : .final(target, verified: isFinal)
            self.target = target
        }
        self.isFinal = isFinal
        self.asrMs = asrMs
        self.mtMs = mtMs
        self.sentenceID = sentenceID
        self.revision = revision
        self.logRow = logRow
        self.origin = origin
        self.spokenAt = spokenAt
        self.degraded = degraded
        self.historyMark = historyMark
        self.utteranceKey = utteranceKey
        self.reviewDecision = reviewDecision
    }

    public var latencyMs: Double { asrMs + mtMs }

    /// 历史列表可见性：未定稿且尚无译文的草稿行只是内部占位，不得把裸原文当译文/记录展示。
    /// 一旦有了可用译文（哪怕暂未定稿）或已定稿，才出现在历史列表。
    public var isVisibleInHistory: Bool { isFinal || !target.isEmpty }
}
