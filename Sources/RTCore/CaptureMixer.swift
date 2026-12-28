import AVFoundation
import Foundation

/// 双源混音器：两路输入各自转 16 kHz 单声道 float32 → FIFO → 20 ms 定时取 320 帧相加。
/// 软限幅（|sum| > 0.89 时 tanh）、漂移对齐（差值 > 200 ms 丢较长一路的旧样本）、双路 FIFO 上限 10 秒。
public final class CaptureMixer: @unchecked Sendable {

    /// 混音两路（RTCore 不依赖 RTModel，用本地枚举；CaptureSession 负责映射来源标签）。
    public enum Channel { case system, mic }

    public static let chunkFrames = 320          // 20 ms @ 16 kHz
    public static let maxFIFOSeconds = 10.0
    public static let maxFIFOFrames = 160_000
    public static let driftFrames = 3_200         // 200 ms
    public static let clipThreshold: Float = 0.89

    public let outputFormat = PCM16kConverter.format

    private let lock = NSLock()
    private let onBlock: (AVAudioPCMBuffer) -> Void
    private let queue = DispatchQueue(label: "com.realtimecap.capture.mixer")
    private var timer: DispatchSourceTimer?
    private var convA = PCM16kConverter()
    private var convB = PCM16kConverter()
    private var fifoA: [Float] = []
    private var fifoB: [Float] = []
    private var fedA = false
    private var fedB = false

    public private(set) var totalOutputFrames = 0
    public private(set) var droppedFrames = 0
    public private(set) var maxPeak: Float = 0
    public private(set) var emittedBlocks = 0
    public private(set) var driftDrops = 0
    public private(set) var active = false

    public init(autoStart: Bool = true, onBlock: @escaping (AVAudioPCMBuffer) -> Void) {
        self.onBlock = onBlock
        if autoStart { startTimer() }
    }

    public func startTimer() {
        lock.lock()
        guard timer == nil else { lock.unlock(); return }
        active = true
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20), leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in self?.tick() }
        timer = t
        t.resume()
        lock.unlock()
    }

    public func ingest(_ buffer: AVAudioPCMBuffer, source: Channel) {
        let samples = (source == .system ? convA : convB).convertToSamples(buffer)
        ingest(samples: samples, source: source)
    }

    /// 直接喂 16 kHz 单声道样本（测试用）。
    public func ingest(samples: [Float], source: Channel) {
        guard !samples.isEmpty else { return }
        lock.lock()
        if source == .system {
            fedA = true
            fifoA.append(contentsOf: samples)
            if fifoA.count > Self.maxFIFOFrames {
                let drop = fifoA.count - Self.maxFIFOFrames
                fifoA.removeFirst(drop)
                droppedFrames += drop
            }
        } else {
            fedB = true
            fifoB.append(contentsOf: samples)
            if fifoB.count > Self.maxFIFOFrames {
                let drop = fifoB.count - Self.maxFIFOFrames
                fifoB.removeFirst(drop)
                droppedFrames += drop
            }
        }
        lock.unlock()
    }

    /// 处理一个 20 ms 节拍；单测可直接调用。
    public func tick() {
        lock.lock()
        // 漂移对齐：两路都有数据且长度差 > 200 ms，丢较长一路的旧样本
        if fedA, fedB, !fifoA.isEmpty, !fifoB.isEmpty, abs(fifoA.count - fifoB.count) > Self.driftFrames {
            let drop: Int
            if fifoA.count > fifoB.count {
                drop = fifoA.count - fifoB.count
                fifoA.removeFirst(drop)
            } else {
                drop = fifoB.count - fifoA.count
                fifoB.removeFirst(drop)
            }
            if drop > 0 {
                driftDrops += 1
                Log.write("capture: 混音漂移 对齐丢 \(drop) 帧")
            }
        }
        let hasData = !fifoA.isEmpty || !fifoB.isEmpty
        guard hasData else { lock.unlock(); return }
        let n = Self.chunkFrames
        let a = takeLocked(&fifoA, count: n)
        let b = takeLocked(&fifoB, count: n)
        let useA = fedA, useB = fedB
        totalOutputFrames += n
        emittedBlocks += 1
        lock.unlock()

        var out = [Float](repeating: 0, count: n)
        var peak: Float = 0
        for i in 0..<n {
            var sum: Float = 0
            if useA, i < a.count { sum += a[i] }
            if useB, i < b.count { sum += b[i] }
            if sum > Self.clipThreshold || sum < -Self.clipThreshold {
                sum = tanhf(sum)
            }
            // 单路超幅（例如合成测试 0.8 但另一路 0 不会触发软限幅）不裁；
            // 峰值仅做统计；输出保持可测。
            out[i] = sum
            let v = abs(sum)
            if v > peak { peak = v }
        }
        lock.lock()
        if peak > maxPeak { maxPeak = peak }
        lock.unlock()

        guard let buf = PCM16kConverter.buffer(samples: out) else { return }
        onBlock(buf)
    }

    private func takeLocked(_ fifo: inout [Float], count: Int) -> [Float] {
        guard !fifo.isEmpty else { return [] }
        let k = min(count, fifo.count)
        let out = Array(fifo.prefix(k))
        fifo.removeFirst(k)
        return out
    }

    /// 收尾：把两路 FIFO 里不足 20ms 的尾帧立刻混成一个块发出（会议录音/识别尾音不丢）。
    /// 在 mixer 串行队列上同步执行，保证不与定时 tick 抢 FIFO。
    public func flush() {
        queue.sync { [weak self] in self?.flushLocked() }
    }

    private func flushLocked() {
        lock.lock()
        let n = max(fifoA.count, fifoB.count)
        guard n > 0 else { lock.unlock(); return }
        let a = fifoA
        let b = fifoB
        let useA = fedA, useB = fedB
        fifoA.removeAll()
        fifoB.removeAll()
        totalOutputFrames += n
        emittedBlocks += 1
        lock.unlock()
        var out = [Float](repeating: 0, count: n)
        var peak: Float = 0
        for i in 0..<n {
            var sum: Float = 0
            if useA, i < a.count { sum += a[i] }
            if useB, i < b.count { sum += b[i] }
            if sum > Self.clipThreshold || sum < -Self.clipThreshold {
                sum = tanhf(sum)
            }
            out[i] = sum
            let v = abs(sum)
            if v > peak { peak = v }
        }
        lock.lock()
        if peak > maxPeak { maxPeak = peak }
        lock.unlock()
        guard let buf = PCM16kConverter.buffer(samples: out) else { return }
        onBlock(buf)
    }

    public func stop() {
        lock.lock()
        timer?.cancel()
        timer = nil
        active = false
        fifoA.removeAll()
        fifoB.removeAll()
        fedA = false
        fedB = false
        lock.unlock()
    }

    deinit { stop() }
}