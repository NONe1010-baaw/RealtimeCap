import Foundation

// MARK: - 队列共享值类型（阶段 4 从 SentenceQueue 下沉 RTModel）

/// 队首等译文超时后「先走兜底机翻」的小状态（2026-12-27 P1：超时不闪原文）
public enum QueueMachineFallback { case none, running, failed }

public struct PendingSentence {
    public init(id: Int, source: String, target: String?, settledAt: Double, sourceRevision: Int, targetRevision: Int?, machineFallback: QueueMachineFallback = .none) {
        self.id = id; self.source = source; self.target = target; self.settledAt = settledAt; self.sourceRevision = sourceRevision; self.targetRevision = targetRevision; self.machineFallback = machineFallback
    }
    public let id: Int
    public var source: String
    public var target: String?
    public var settledAt: Double
    public var sourceRevision: Int
    public var targetRevision: Int?
    /// 兜底机翻占位：none=没试过 / running=正在等结果 / failed=兜底也没拿到（可以退回原文占位）
    public var machineFallback: QueueMachineFallback = .none
}

public struct PendingRecord {
    public init(text: String, target: String) { self.text = text; self.target = target }
    public let text: String
    public var target: String
}

public struct PreviewSample {
    public init(source: String, target: String, previousSource: String = "", previousTarget: String = "") {
        self.source = source; self.target = target; self.previousSource = previousSource; self.previousTarget = previousTarget
    }
    public let source: String
    public let target: String
    public var previousSource: String = ""
    public var previousTarget: String = ""
}
