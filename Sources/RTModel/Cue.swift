import Foundation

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

    public init(id: UUID = UUID(), source: String, target: String,
         isFinal: Bool = false, asrMs: Double = 0, mtMs: Double = 0,
         sentenceID: Int? = nil, revision: Int = 0, logRow: Int? = nil) {
        self.id = id
        self.source = source
        self.target = target
        self.isFinal = isFinal
        self.asrMs = asrMs
        self.mtMs = mtMs
        self.sentenceID = sentenceID
        self.revision = revision
        self.logRow = logRow
    }

    public var latencyMs: Double { asrMs + mtMs }
}
