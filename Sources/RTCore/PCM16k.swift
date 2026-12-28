import AVFoundation
import Foundation

/// 任意输入 PCM → 16 kHz / 单声道 / float32 非交错。每个输入源一个实例（内部缓存 converter）。
public final class PCM16kConverter: @unchecked Sendable {
    public static let format: AVAudioFormat = {
        guard let f = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                    sampleRate: 16_000, channels: 1,
                                    interleaved: false) else {
            fatalError("无法创建 16kHz 单声道 float32 标准格式")
        }
        return f
    }()

    private let lock = NSLock()
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?

    public init() {}

    public func convert(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard input.frameLength > 0 else { return nil }
        if input.format.commonFormat == .pcmFormatFloat32,
           input.format.sampleRate == 16_000,
           input.format.channelCount == 1,
           !input.format.isInterleaved {
            return input
        }
        lock.lock()
        if inputFormat != input.format {
            inputFormat = input.format
            converter = AVAudioConverter(from: input.format, to: Self.format)
        }
        let conv = converter
        lock.unlock()
        guard let conv else { return nil }
        let ratio = 16_000.0 / max(1, input.format.sampleRate)
        let cap = AVAudioFrameCount(max(1, Int(Double(input.frameLength) * ratio) + 256))
        guard let out = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: cap) else { return nil }
        var err: NSError?
        var used = false
        let st = conv.convert(to: out, error: &err) { _, status in
            if used { status.pointee = .noDataNow; return nil }
            used = true
            status.pointee = .haveData
            return input
        }
        if st == .error || err != nil { return nil }
        guard out.frameLength > 0 else { return nil }
        return out
    }

    public func convertToSamples(_ input: AVAudioPCMBuffer) -> [Float] {
        if input.format.commonFormat == .pcmFormatFloat32,
           input.format.sampleRate == 16_000,
           input.format.channelCount == 1,
           !input.format.isInterleaved,
           let p = input.floatChannelData?[0] {
            return Array(UnsafeBufferPointer(start: p, count: Int(input.frameLength)))
        }
        guard let out = convert(input), let p = out.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: p, count: Int(out.frameLength)))
    }

    public static func buffer(samples: [Float]) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty,
              let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let p = buf.floatChannelData?[0] else { return nil }
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            if let base = src.baseAddress { memcpy(p, base, samples.count * MemoryLayout<Float>.size) }
        }
        return buf
    }

    public static func samples(of buffer: AVAudioPCMBuffer) -> [Float] {
        guard let p = buffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: p, count: Int(buffer.frameLength)))
    }
}