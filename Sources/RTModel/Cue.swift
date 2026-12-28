import Foundation
import CryptoKit

// MARK: - 字幕条目

public struct Cue: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var source: String
    public var target: String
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

    public init(id: UUID = UUID(), source: String, target: String,
         isFinal: Bool = false, asrMs: Double = 0, mtMs: Double = 0,
         sentenceID: Int? = nil, revision: Int = 0, logRow: Int? = nil,
         origin: CaptureSourceTag? = nil, spokenAt: Date? = nil, degraded: Bool = false,
         historyMark: HistoryMark? = nil, utteranceKey: UtteranceKey? = nil) {
        self.id = id
        self.source = source
        self.target = target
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
    }

    public var latencyMs: Double { asrMs + mtMs }
}
