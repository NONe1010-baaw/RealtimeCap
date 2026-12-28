import Foundation

// MARK: - 句子事件契约（HV-33 B-1）
//
// 句子身份 = (origin, sessionID, streamEpoch, seq)，只由 ASR 桥句子槽状态机分配；
// revision 为同一句的改写版本；state 区分 provisional / stable_final；
// 音频起止来自桥端真实 epoch 音频块时钟；boundaryReason 说明定稿原因。

public enum SentenceState: String, Codable, Sendable {
    case provisional = "provisional"
    case stableFinal = "stable_final"
}

public struct SentenceKey: Hashable, Codable, Sendable {
    public let sessionID: String
    public let origin: CaptureSourceTag?
    public let streamEpoch: Int
    public let seq: Int

    public init(sessionID: String, origin: CaptureSourceTag? = nil,
                streamEpoch: Int, seq: Int) {
        self.sessionID = sessionID
        self.origin = origin
        self.streamEpoch = streamEpoch
        self.seq = seq
    }
}

public struct SentenceEvent: Equatable, Sendable {
    public let key: SentenceKey
    public let revision: Int
    public let state: SentenceState
    public let text: String
    public let audioStartMs: Int
    public let audioEndMs: Int
    public let boundaryReason: String
    public let isReplayCandidate: Bool

    public init(key: SentenceKey, revision: Int, state: SentenceState, text: String,
                audioStartMs: Int, audioEndMs: Int, boundaryReason: String,
                isReplayCandidate: Bool = false) {
        self.key = key
        self.revision = revision
        self.state = state
        self.text = text
        self.audioStartMs = audioStartMs
        self.audioEndMs = audioEndMs
        self.boundaryReason = boundaryReason
        self.isReplayCandidate = isReplayCandidate
    }

    /// 与 HV-32 UtteranceKey 对齐：一个 sentenceKey 对应一条话语实例（音频区间另存，不进身份）。
    public func utteranceKey(sessionID: String, origin: CaptureSourceTag?) -> UtteranceKey {
        UtteranceKey(sessionID: sessionID, origin: origin, streamEpoch: key.streamEpoch,
                     audioStartMs: audioStartMs, audioEndMs: audioEndMs, seq: key.seq)
    }
}
