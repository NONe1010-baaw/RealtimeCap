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

    /// 暂停/继续后的音频时基补偿：音频采样时钟（桥端 rangeEnd）只累计实际送出的音频，
    /// 不包含暂停时长；wall clock 的 now 却会继续走。每次继续把 audioOffset 顺延暂停时长，
    /// 否则暂停 22s 会被误算成识别延迟 22s（并触发 4B 复核持续暂缓）。
    public static func activeAudioOffset(clockStartOffset: Double, pausedSeconds: Double) -> Double {
        clockStartOffset + max(0, pausedSeconds)
    }

    public static func isAnomalous(_ latencyMs: Double) -> Bool {
        latencyMs > anomalyThresholdMs
    }
}
