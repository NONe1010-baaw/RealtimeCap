import Foundation

// MARK: - 音频中断重复 final 护栏（0.2.14）
//
// 稳定性缺陷：切桌面、暂停播放或音频流断开后，识别框架（系统 SpeechTranscriber 或本地
// 桥在 gap/reset 后）可能把最后一句反复吐成 final。每一条都可能是「新 UtteranceKey」
// （新 epoch、新 seq、不重叠区间），按实例判重无法拦截，于是同一句反复落历史/刷屏。
//
// 根因修复：在统一准入之前，对「连续同文 final」要求独立的新增语音证据：
//   - 同一 epoch：新 final 的音频区间相对上一条已放行 final 至少新增 250ms；
//   - 新 epoch（静音 reset / 音频流断开重建）：本句自身区间跨度至少 250ms；
//   - 只要带声学证据（voicedMs >= 0），本句的有效语音还须 >= 300ms
//     （纯静音/噪声段即使被模型幻觉重复吐出，voicedMs 为 0，直接拦截）。
// 「几十毫秒一条」的中断重复定稿必然落在这两个门槛之外；同时保留 App 已有的快速短句
// 重复契约（如 300ms 窗口的真实 "Yes." 第二遍仍须入历史），不按文本指纹拦截非连续新句。

public final class RepeatedFinalGuard: @unchecked Sendable {

    public struct Anchor: Equatable, Sendable {
        public let normText: String
        public let epoch: Int
        public let startMs: Int
        public let endMs: Int
        public let voicedMs: Int
    }

    /// 同文连续 final 至少需要 250ms 独立新增音频（阻断几十毫秒级重复 final，兼容 300ms 快速短句重复）。
    public static let minNovelSpeechMs = 250
    /// 有效语音证据下限（voicedMs 未知的旧夹具/系统识别不参与此项判定）。
    public static let minVoicedMs = 300

    private let lock = NSLock()
    private var _anchor: Anchor?
    private var _droppedCount = 0

    public init() {}

    /// 最近一条已放行的 final（只按连续同文比较）。
    public var anchor: Anchor? {
        lock.lock(); defer { lock.unlock() }
        return _anchor
    }

    /// 被本护栏拦截的重复 final 数量（诊断/验收用）。
    public var droppedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _droppedCount
    }

    /// 是否应拦截这条 final。调用方仅在「新实例、非回放候选」时调用。
    public func shouldDrop(text: String, epoch: Int, startMs: Int, endMs: Int,
                           voicedMs: Int) -> Bool {
        let norm = HistoryMark.normalizedText(text)
        guard !norm.isEmpty else { return false }
        lock.lock(); defer { lock.unlock() }
        guard let a = _anchor, a.normText == norm else { return false }

        let lo = min(startMs, endMs)
        let hi = max(startMs, endMs)
        let duration = max(0, hi - lo)
        let novelMs: Int
        if epoch == a.epoch {
            let lastHi = max(a.startMs, a.endMs)
            novelMs = hi > lastHi ? max(0, hi - max(lo, lastHi)) : 0
        } else if epoch > a.epoch {
            // 新 epoch 的本地音频时钟从 0 起算；本句完整区间即候选新增证据。
            // epoch 回退（旧 epoch 延迟事件）不当作新语音。
            novelMs = duration
        } else {
            novelMs = 0
        }
        let voicedOK = voicedMs < 0 || voicedMs >= Self.minVoicedMs
        let enoughSpeech = novelMs >= Self.minNovelSpeechMs && voicedOK
        if !enoughSpeech {
            _droppedCount += 1
            return true
        }
        return false
    }

    /// 记录一条已通过准入的 final，作为后续连续同文判重的锚点。
    public func noteAccepted(text: String, epoch: Int, startMs: Int, endMs: Int,
                             voicedMs: Int) {
        let norm = HistoryMark.normalizedText(text)
        guard !norm.isEmpty else { return }
        lock.lock()
        _anchor = Anchor(normText: norm, epoch: epoch,
                         startMs: min(startMs, endMs), endMs: max(startMs, endMs),
                         voicedMs: voicedMs)
        lock.unlock()
    }

    /// 会话切换/测试清理：清掉锚点与计数。
    public func reset() {
        lock.lock()
        _anchor = nil
        _droppedCount = 0
        lock.unlock()
    }
}
