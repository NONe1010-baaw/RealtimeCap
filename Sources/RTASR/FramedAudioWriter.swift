import Foundation

/// 识别桥 framed stdin 协议写入器（与 Python `Resources/asr_audio_timeline.py` 对齐）。
///
/// 帧头（小端，21 字节）：
///   magic "RCA1" (4) | kind u8 (0=audio, 1=gap) | seq u32 | start_sample u64 | n_samples u32
/// audio 帧后跟 `n_samples * 4` 字节 float32 PCM；gap 帧无 payload。
///
/// 为什么需要它：App 侧 `pending` 缓冲溢出时若静默丢最旧块，桥端不知道真实缺口，
/// 既会把采集时钟算短，也可能把缺口两侧语音拼成一句。现在溢出样本计入 `pendingGapSamples`，
/// 下次 drain 先写一个显式 gap 帧（占时间、不解码），桥端据此定稿旧句并重置流式上下文。
public struct FramedAudioWriter {
    public static let magic: [UInt8] = [0x52, 0x43, 0x41, 0x31] // RCA1
    public static let headerBytes = 21
    public static let kindAudio: UInt8 = 0
    public static let kindGap: UInt8 = 1

    public private(set) var nextSeq: UInt32 = 0
    public private(set) var sentSamples: UInt64 = 0
    public private(set) var pendingGapSamples: UInt64 = 0

    public init() {}

    public mutating func recordDropped(samples: UInt64) {
        guard samples > 0 else { return }
        pendingGapSamples &+= samples
    }

    /// 为一块已转换好的 16k float32 单声道 PCM 生成帧：必要时先发 gap 帧，再发 audio 帧。
    public mutating func nextFrames(pcm: Data) -> [Data] {
        var frames: [Data] = []
        while pendingGapSamples > 0 {
            let n = UInt32(min(pendingGapSamples, UInt64(UInt32.max)))
            frames.append(Self.encodeFrame(kind: Self.kindGap, seq: nextSeq,
                                           startSample: sentSamples, nSamples: n))
            nextSeq &+= 1
            sentSamples &+= UInt64(n)
            pendingGapSamples -= UInt64(n)
        }
        let nSamples = pcm.count / MemoryLayout<Float>.size
        if nSamples > 0 {
            let usable = Data(pcm.prefix(nSamples * MemoryLayout<Float>.size))
            frames.append(Self.encodeFrame(kind: Self.kindAudio, seq: nextSeq,
                                           startSample: sentSamples,
                                           nSamples: UInt32(nSamples), payload: usable))
            nextSeq &+= 1
            sentSamples &+= UInt64(nSamples)
        }
        return frames
    }

    public static func encodeFrame(kind: UInt8, seq: UInt32, startSample: UInt64,
                                   nSamples: UInt32, payload: Data = Data()) -> Data {
        var out = Data()
        out.reserveCapacity(headerBytes + payload.count)
        out.append(contentsOf: magic)
        out.append(kind)
        appendLE(seq, to: &out)
        appendLE(startSample, to: &out)
        appendLE(nSamples, to: &out)
        if kind == kindAudio { out.append(payload) }
        return out
    }

    /// 测试/调试：解析帧头字段；长度不足返回 nil。
    public static func decodeHeader(_ data: Data) -> (kind: UInt8, seq: UInt32, startSample: UInt64,
                                                      nSamples: UInt32, payload: Data)? {
        guard data.count >= headerBytes else { return nil }
        let b = [UInt8](data)
        guard Array(b[0..<4]) == magic else { return nil }
        let kind = b[4]
        let seq = UInt32(b[5]) | (UInt32(b[6]) << 8) | (UInt32(b[7]) << 16) | (UInt32(b[8]) << 24)
        var start: UInt64 = 0
        for i in 0..<8 { start |= UInt64(b[9 + i]) << UInt64(8 * i) }
        let n = UInt32(b[17]) | (UInt32(b[18]) << 8) | (UInt32(b[19]) << 16) | (UInt32(b[20]) << 24)
        let payload = Data(data.dropFirst(headerBytes))
        return (kind, seq, start, n, payload)
    }

    private static func appendLE(_ value: UInt32, to data: inout Data) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    private static func appendLE(_ value: UInt64, to data: inout Data) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }
}