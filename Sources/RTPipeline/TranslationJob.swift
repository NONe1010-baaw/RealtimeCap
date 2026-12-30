import Foundation
import RTModel
import RTTranslation

/// 一条按 `sentenceID#sourceRevision` 聚合的翻译作业（P0-2 单飞）。
/// preview / final / backfill 共享同一 `rawTask`，最终只调用一次 engine.translate；
/// final 在已有 raw 结果时只补跑定稿校验，不重复请求引擎。
@MainActor
public final class TranslationJob {
    public let key: String
    public let source: String
    public let sentenceID: Int?
    public let revision: Int?
    public let createdAt: Double
    /// 根因修复：被更新 revision / 定稿取代或超期的作业，结果不得再写入屏幕/历史/缓存。
    public internal(set) var cancelled = false
    /// 分阶段截止时间（RuntimeClock 秒）：preview 与 final 各自计时，final 不得继承 preview 的 8s。
    public var previewDeadline: Double?
    public var finalDeadline: Double?
    public var isPreviewExpired: Bool {
        guard let previewDeadline else { return false }
        return RuntimeClock.now() > previewDeadline
    }
    /// 当前阶段的截止时间是否已过：finalRequested 后只看 finalDeadline（final 可延长预算）。
    public var isExpired: Bool {
        if finalRequested {
            guard let finalDeadline else { return false }
            return RuntimeClock.now() > finalDeadline
        }
        return isPreviewExpired
    }
    public var isActive: Bool { !cancelled && !isExpired }

    public internal(set) var rawTask: Task<RawTranslationResult, Never>?
    public internal(set) var rawTaskGeneration = UUID()
    public internal(set) var rawTaskRequest: TranslationRequest?
    public internal(set) var rawResult: RawTranslationResult?
    /// rawResult 对应的请求上下文（context）；final 带上下文时不得复用空上下文的 preview 结果。
    public internal(set) var rawResultContext: String = ""
    public internal(set) var finalTask: Task<TranslationOutcome, Never>?
    public internal(set) var finalOutcome: TranslationOutcome?
    public internal(set) var previewTask: Task<TranslationOutcome, Never>?
    public internal(set) var previewOutcome: TranslationOutcome?
    public internal(set) var previewApplied = false
    public internal(set) var finalDelivered = false
    public var finalRequested = false
    public var previewRequested = false

    public init(key: String, source: String, sentenceID: Int?, revision: Int?, createdAt: Double) {
        self.key = key
        self.source = source
        self.sentenceID = sentenceID
        self.revision = revision
        self.createdAt = createdAt
    }
}
