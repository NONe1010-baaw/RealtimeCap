import Foundation

// MARK: - EndpointSplitter（阶段 3.2）
//
// 断句判定：句末标点 / 静音阈值 / 单句寿命 / 0.25s 巡检计时器。
// 原 AppModel 的 `endpointTimer` / `lastResultAt` / `endpointSilence` / `maxCueAge` /
// `endsSentence` / `endpointSentenceSilence` 原样搬出；行为与数值逐字不变。

@MainActor
final class EndpointSplitter {

    /// 静音多久算一句说完（2.2s：电影对白句中换气常超 1.2s）。
    static let endpointSilence: Double = 2.2

    /// 单句最长时长（14s：防止一口气念三分钟旁白）。
    static let maxCueAge = 14.0

    /// 识别结果最近一次到达的时刻（now() 基准）；静音判定用。
    var lastResultAt: Double = 0

    /// 0.25s 巡检计时器（原 AppModel.endpointTimer）
    var endpointTimer: Timer?

    /// 每次到点由装配根/协调器接到主流程的 tickEndpoint。
    var onTick: (() -> Void)?

    /// 起一个 0.25s 重复计时器（原 AppModel.startEndpoint 的 Timer 部分）。
    func startTimer() {
        endpointTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.onTick?() }
        }
        RunLoop.main.add(timer, forMode: .common)
        endpointTimer = timer
    }

    func stopTimer() {
        endpointTimer?.invalidate()
        endpointTimer = nil
    }

    /// 句末标点判定（原 AppModel.endsSentence 逐字照搬）。
    static func endsSentence(_ s: String) -> Bool {
        guard let c = s.trimmingCharacters(in: .whitespacesAndNewlines).last else { return false }
        return "。！？!?…".contains(c)
    }

    /// 译文已经落在句末标点上时用更短的阈值（原 AppModel.endpointSentenceSilence 逐字照搬）。
    static func sentenceSilence(for plan: ASRPlan) -> Double {
        if case .transformer(let m) = plan {
            return max(1.2, m.chunkSec + 0.6)
        }
        return 1.2
    }

    /// 一次静音判定的输入/输出快照（供 tickEndpoint / 过程验证复用）。
    struct QuietState {
        let ended: Bool
        let quiet: Double
        let tooLong: Bool
        let silent: Bool
        let threshold: Double
    }

    /// 计算当前静音时长与断句条件（原 AppModel.tickEndpoint 的判据部分逐字照搬）。
    static func evaluate(now: Double, lastResultAt: Double, cueStartedAt: Double,
                         currentTarget: String, plan: ASRPlan) -> QuietState {
        let quiet = now - lastResultAt
        let ended = endsSentence(currentTarget)
        let threshold = ended ? sentenceSilence(for: plan) : endpointSilence
        let silent = quiet > threshold
        let tooLong = now - cueStartedAt > maxCueAge
        return QuietState(ended: ended, quiet: quiet, tooLong: tooLong, silent: silent, threshold: threshold)
    }
}