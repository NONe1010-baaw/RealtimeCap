import Foundation
import CryptoKit

// MARK: - 历史标记（C：进入历史即打标，带标不得再进字幕）

/// 进入历史记录那一刻打的唯一标记；之后同 mark 或同指纹文本在任何入口一律拒绝回流字幕。
public extension Notification.Name {
    /// C：新历史标记写入时广播（每入历史一条一次；验收/观察者可用）。
    static let realtimeCapHistoryMarked = Notification.Name("RealtimeCap.HistoryMarked")
}

public struct HistoryMark: Equatable, Codable, Hashable, Sendable {
    /// 全局唯一、单调递增
    public let id: Int64
    /// 原文归一化指纹：去首尾空白、NFKC 统一全半角、小写、去标点空白后 SHA-256
    public let fingerprint: String
    /// 入历史时原文
    public var source: String
    /// 来源（电脑/现场）
    public let origin: CaptureSourceTag?
    /// 入历史时间
    public let recordedAt: Date
    /// SubtitleLog 行号（写入流水后回填）
    public var row: Int?
    /// HV-32：该历史标记只属于哪一个话语实例（旧流水行/旧调用为 nil）。
    public var utteranceKey: UtteranceKey?

    public init(id: Int64, fingerprint: String, source: String,
                origin: CaptureSourceTag? = nil, recordedAt: Date = Date(), row: Int? = nil,
                utteranceKey: UtteranceKey? = nil) {
        self.id = id
        self.fingerprint = fingerprint
        self.source = source
        self.origin = origin
        self.recordedAt = recordedAt
        self.row = row
        self.utteranceKey = utteranceKey
    }

    public var audioStartMs: Int? { utteranceKey?.audioStartMs }
    public var audioEndMs: Int? { utteranceKey?.audioEndMs }
    public var seq: Int? { utteranceKey?.seq }

    /// 原文归一化：去首尾空白、NFKC（统一全半角/兼容字符）、小写、去标点与空白，再 SHA-256。
    /// （与 CueText.normalizedForCompare 同口径去标点/空白，额外统一大小写/全半角以满足历史指纹严格匹配。）
    public static func normalizedText(_ text: String) -> String {
        let unified = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCompatibilityMapping
            .lowercased()
        let scalars = unified.unicodeScalars.filter {
            !CharacterSet.punctuationCharacters.contains($0)
                && !CharacterSet.whitespacesAndNewlines.contains($0)
        }
        return String(String.UnicodeScalarView(scalars))
    }

    public static func fingerprint(_ text: String) -> String {
        let base = normalizedText(text)
        // 全是标点/符号（如 "..." / "♪"）时归一化为空：退回去空白后的统一小写原文，
        // 保证任何非空历史原文都有稳定、可查询的指纹（不会出现入历史却 mark=nil）。
        let key: String
        if !base.isEmpty {
            key = base
        } else {
            let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
                .precomposedStringWithCompatibilityMapping.lowercased()
            guard !raw.isEmpty else { return "" }
            key = "raw:" + raw
        }
        let digest = SHA256.hash(data: Data(key.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}