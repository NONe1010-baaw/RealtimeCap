import Foundation

/// P1-3 识别延迟时基：桥端本地 epoch 毫秒 + epoch_base_ms → 全局音频区间；
/// App 侧只用同一单调时钟（RuntimeClock 秒级进程时钟）计算 asr 延迟，reset 后仍单调。
public enum LatencyClock {
    /// 延迟超过 10s 视为时基异常（日志/指标显著标记）
    public static let anomalyThresholdMs: Double = 10_000

    public static func globalRangeMs(epochBaseMs: Int, audioStartMs: Int, audioEndMs: Int) -> (start: Int, end: Int) {
        let base = max(0, epochBaseMs)
        let start = max(0, audioStartMs)
        let end = max(start, audioEndMs)
        return (base + start, base + end)
    }

    /// 秒级：now 与 audioOffset 同源（RuntimeClock 进程单调时钟），rangeEnd 为相对采集起点的音频秒。
    public static func asrLatencyMs(now: Double, audioOffset: Double, rangeEnd: Double) -> Double {
        max(0, now - audioOffset - rangeEnd) * 1000
    }

    public static func isAnomalous(_ latencyMs: Double) -> Bool {
        latencyMs > anomalyThresholdMs
    }
}
