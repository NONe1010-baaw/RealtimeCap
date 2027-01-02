import Foundation

// MARK: - 话语实例身份（HV-32）
//
// 同一个文本可以反复出现（副歌/口头禅/重复说同一句），文本内容不能当事件身份。
// 一条话语由「会话 + 来源 + 流纪元 + 音频起止毫秒 + 序号」唯一标识；
// 桥（asr_bridge.py）产出 UtteranceMeta，App 侧组装 UtteranceKey，历史标记与准入全部按它判定。

public struct UtteranceMeta: Equatable, Sendable {
    public let streamEpoch: Int
    public let seq: Int
    public let audioStartMs: Int
    public let audioEndMs: Int
    public let isReplayCandidate: Bool
    /// HV-33：同一句改写版本号、状态（provisional/stable_final）、桥端定稿原因。
    public let revision: Int
    public let sentenceState: SentenceState?
    public let boundaryReason: String
    /// HV-34：解码器契约与声学语音证据（旧后端/旧夹具未知时为 -1 / 0）。
    public let decodeId: Int
    public let stableText: String?
    /// Prefix ending at a detected speaker change in this revision, local to this seq.
    public let turnPrefix: String?
    public let voicedMs: Int
    public let speechProbability: Double
    /// P1-3：事件所在 epoch 的全局音频基准（毫秒）；旧事件缺省为 0。
    public let epochBaseMs: Int
    /// R2-4：ASR 终态词尾完整性合同（旧后端缺省 true 兼容）。
    public let tailComplete: Bool
    /// P1-5：桥端这一次解码/事件耗时（毫秒；旧探针缺省 0）。用于 latency-anomaly 日志区分
    /// “桥端分块/解码慢”与“App 时基错误”。
    public let decodeMs: Double

    public init(streamEpoch: Int = 0, seq: Int = 0, audioStartMs: Int = 0,
                audioEndMs: Int = 0, isReplayCandidate: Bool = false,
                revision: Int = 0, sentenceState: SentenceState? = nil,
                boundaryReason: String = "", decodeId: Int = 0,
                stableText: String? = nil, voicedMs: Int = -1,
                speechProbability: Double = -1.0, epochBaseMs: Int = 0,
                tailComplete: Bool = true, decodeMs: Double = 0, turnPrefix: String? = nil) {
        self.streamEpoch = streamEpoch
        self.seq = seq
        self.audioStartMs = audioStartMs
        self.audioEndMs = audioEndMs
        self.isReplayCandidate = isReplayCandidate
        self.revision = revision
        self.sentenceState = sentenceState
        self.boundaryReason = boundaryReason
        self.decodeId = decodeId
        self.stableText = stableText
        self.turnPrefix = turnPrefix
        self.voicedMs = voicedMs
        self.speechProbability = speechProbability
        self.epochBaseMs = max(0, epochBaseMs)
        self.tailComplete = tailComplete
        self.decodeMs = max(0, decodeMs)
    }

    /// 把桥进程内的本地 epoch 映射到 App 级命名空间：每个 LocalASRBackend 实例分配唯一 base，
    /// 防止识别后端中途切换/重启后新进程从 epoch0 重新计数，与旧进程的 UtteranceKey 碰撞被误判为重复。
    public func addingStreamEpochBase(_ base: Int) -> UtteranceMeta {
        UtteranceMeta(streamEpoch: base + streamEpoch, seq: seq,
                      audioStartMs: audioStartMs, audioEndMs: audioEndMs,
                      isReplayCandidate: isReplayCandidate, revision: revision,
                      sentenceState: sentenceState, boundaryReason: boundaryReason,
                      decodeId: decodeId, stableText: stableText, voicedMs: voicedMs,
                      speechProbability: speechProbability, epochBaseMs: epochBaseMs,
                      tailComplete: tailComplete, decodeMs: decodeMs, turnPrefix: turnPrefix)
    }

    public var globalAudioStartMs: Int { LatencyClock.globalRangeMs(epochBaseMs: epochBaseMs, audioStartMs: audioStartMs, audioEndMs: audioEndMs).start }
    public var globalAudioEndMs: Int { LatencyClock.globalRangeMs(epochBaseMs: epochBaseMs, audioStartMs: audioStartMs, audioEndMs: audioEndMs).end }

    public var isProvisional: Bool { sentenceState == .provisional }
    public var isStableFinal: Bool { sentenceState == .stableFinal }

    public func sentenceEvent(sessionID: String, origin: CaptureSourceTag?, text: String) -> SentenceEvent {
        SentenceEvent(key: SentenceKey(sessionID: sessionID, origin: origin,
                                       streamEpoch: streamEpoch, seq: seq),
                      revision: revision,
                      state: sentenceState ?? .provisional,
                      text: text, audioStartMs: audioStartMs, audioEndMs: audioEndMs,
                      boundaryReason: boundaryReason, isReplayCandidate: isReplayCandidate,
                      decodeId: decodeId, stableText: stableText,
                      voicedMs: voicedMs, speechProbability: speechProbability)
    }
}

public struct UtteranceKey: Hashable, Codable, Sendable {
    public let sessionID: String
    public let origin: CaptureSourceTag?
    public let streamEpoch: Int
    public let audioStartMs: Int
    public let audioEndMs: Int
    public let seq: Int

    // HV-33：身份 = (sessionID, origin, streamEpoch, seq)；音频区间是实例属性，
    // 同一句 partial→final 音频区间变化时仍是同一个句/话语实例（revision 递增）。
    public static func == (lhs: UtteranceKey, rhs: UtteranceKey) -> Bool {
        lhs.sessionID == rhs.sessionID && lhs.origin == rhs.origin
            && lhs.streamEpoch == rhs.streamEpoch && lhs.seq == rhs.seq
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(sessionID)
        hasher.combine(origin)
        hasher.combine(streamEpoch)
        hasher.combine(seq)
    }

    public init(sessionID: String, origin: CaptureSourceTag? = nil, streamEpoch: Int,
                audioStartMs: Int, audioEndMs: Int, seq: Int) {
        self.sessionID = sessionID
        self.origin = origin
        self.streamEpoch = streamEpoch
        self.audioStartMs = audioStartMs
        self.audioEndMs = audioEndMs
        self.seq = seq
    }

    public var startMs: Int { audioStartMs }

    /// 同一音频区间（同源、同 epoch、毫秒区间重叠）判断。
    public func overlapsAudio(_ other: UtteranceKey) -> Bool {
        guard sessionID == other.sessionID, origin == other.origin,
              streamEpoch == other.streamEpoch else { return false }
        let a0 = min(audioStartMs, audioEndMs), a1 = max(audioStartMs, audioEndMs)
        let b0 = min(other.audioStartMs, other.audioEndMs), b1 = max(other.audioStartMs, other.audioEndMs)
        return a0 < b1 && b0 < a1
    }
}
