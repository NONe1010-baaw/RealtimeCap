import Foundation
import RTCore
import RTModel
import RTASR
import RTTranslation
import RTVerify
import RTStyle

// MARK: - SpeechController（阶段 3.7）
//
// 边说边念：已念前缀、最近朗读时刻、首个/后续片段阈值、增量接念与待念尾巴。
// 原 AppModel 的 spokenText / lastSpeakAt / speakFirstChars / speakChunkChars / speakMinGap /
// speakIncrementally / unspokenTail 原样搬出；SpeechOutput 实例仍归 AppModel 持有，从 init 注入。

@MainActor
public final class SpeechController {

    public let settings: SettingsStore
    public let output: SpeechOutput
    public var stage: SubtitleStage!

    /// 本句译文里**已经交给 TTS 念过**的前缀。定稿时只补念它之后的部分,
    /// 否则同一句会被从头念一遍。
    public var spokenText = ""
    public var lastSpeakAt = -1.0

    /// 首个片段要够长才开口,否则会把「我们」这样的半截词单独念一句。
    public static let speakFirstChars = 6
    /// 后续追加片段的最小长度。太小会把一句话念成一顿一顿的碎词。
    public static let speakChunkChars = 6
    /// 两次追加之间的最小间隔,避免 partial 密集时把队列塞成碎片。
    public static let speakMinGap = 0.45

    public init(settings: SettingsStore, output: SpeechOutput) {
        self.settings = settings
        self.output = output
    }

    /// 译文每往前推一段,就把新增部分接进朗读队列。
    ///
    /// 这是「停顿太久」的根因修复:朗读时机不再由断句判据决定,
    /// 而是由字幕本身决定 —— 字幕显示到哪,声音就念到哪。
    public func speakIncrementally() {
        guard output.enabled else { return }
        let t = stage.currentTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }

        if !spokenText.isEmpty && !t.hasPrefix(spokenText) {
            // 译文被改写:前面已经念出去的话收不回来。
            // 按公共前缀回退等于把中间一段重念一遍,观众会听到明显的重复,
            // 所以一律不回退 —— 直接从已念长度往后接,宁可漏掉被改写的几个字。
            if t.count <= spokenText.count {
                // 新文本比已念的还短,没法接。给两秒等它长回来;
                // 超时说明这句确实缩了,以新文本为准重新开始。
                guard RuntimeClock.now() - lastSpeakAt > 2.0 else { return }
                RuntimeClock.trace("speech: 译文缩短到 \(t.count) 字(已念 \(spokenText.count)),重开")
                spokenText = t
                return
            }
            RuntimeClock.trace("speech: 译文改写,从已念的 \(spokenText.count) 字处直接续读")
        }

        let rest = String(t.dropFirst(spokenText.count))
        let need = spokenText.isEmpty ? Self.speakFirstChars : Self.speakChunkChars
        guard rest.count >= need else { return }
        guard RuntimeClock.now() - lastSpeakAt >= Self.speakMinGap else { return }

        output.append(rest, targetLocale: settings.targetLocale)
        spokenText = t
        lastSpeakAt = RuntimeClock.now()
        RuntimeClock.trace("speech+: 接念 \(rest.count) 字,已念 \(spokenText.count)/\(t.count)")
    }

    /// 这句里还没念过的部分。
    public func unspokenTail(of dst: String) -> String {
        guard !spokenText.isEmpty else { return dst }
        if dst.hasPrefix(spokenText) {
            return String(dst.dropFirst(spokenText.count))
        }
        // 中段被改写过:重念只会让观众听到重复,从已念长度接着念。
        guard dst.count > spokenText.count else { return "" }
        return String(dst.dropFirst(spokenText.count))
    }
}