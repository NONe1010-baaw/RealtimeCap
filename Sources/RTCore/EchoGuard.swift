import AVFoundation
import Foundation

/// 朗读窗口的线程安全轻量状态：`SpeechOutput`（主线程）写，音频回调（实时线程）读。
/// 只读一个 Bool，不加主线程依赖；用于抗干扰 L4。
public final class TTSActivityLight: @unchecked Sendable {
    private let lock = NSLock()
    private var active = false

    public init() {}

    public func setSpeaking(_ on: Bool) {
        lock.lock(); active = on; lock.unlock()
    }

    public var isSpeaking: Bool {
        lock.lock(); defer { lock.unlock() }
        return active
    }
}

/// 外部采集抗干扰的软件回声门（L2 + L4）。
///
/// 纯数组算法，不依赖 UI；块长 20 ms（16 kHz 下 320 帧）。
/// - L2：参考信号（系统音频）有声时，在当前麦克风块与最近 0–300 ms 的参考块之间找最大归一化相关；
///       相关 ≥ 0.6 且麦克风能量 < 参考能量 × 0.8 → 判回声，挂起 300 ms（hangover）压麦克风。
/// - L4：朗读窗口内强制压低麦克风，结束后再延 300 ms 恢复，防自激；
///   仅在收到过系统参考音频时启用（仅外部采集没有系统参考，朗读自己的声音由系统 AEC/声卡避免，
///   不能只因为 speechLight.isSpeaking 就把外部麦克风压成 0，否则只开外部时朗读期间完全采不到人声）。
public final class EchoGuard: @unchecked Sendable {

    public struct Output: Sendable {
        public let samples: [Float]
        public let suppressed: Bool
    }

    public static let sampleRate: Double = 16_000
    public static let frameFrames: Int = 320              // 20 ms
    public static let searchMaxFrames: Int = 15           // 0–300 ms，步长 20 ms
    public static let correlationThreshold: Float = 0.6
    /// 自适应残差阈值：对参考块做最小二乘增益估计后的残差能量 ≤ 麦克风能量 × 该比例 → 判回声。
    /// 取代固定“mic < ref×0.8”能量比：扬声器稍响（mic=1.5×ref）也能识别，而近端人声/噪声残差高不误压。
    public static let residualRatioThreshold: Float = 0.25
    public static let hangoverFrames: Int = 15            // 300 ms
    public static let referenceHistoryBlocks: Int = 32    // 640 ms 参考历史

    private let sampleRate: Double
    private let frameFrames: Int
    private let searchMaxFrames: Int
    private let hangoverFrames: Int
    private let frameSeconds: Double

    private let lock = NSLock()
    private var refHistory: [[Float]] = []
    private var hangoverRemaining = 0
    private var ttsHangoverRemaining = 0
    private var suppressedState = false
    private var correlation: Float = 0
    private var framesProcessed = 0
    private var suppressedFrames = 0

    public init(sampleRate: Double = EchoGuard.sampleRate,
                frameFrames: Int = EchoGuard.frameFrames,
                searchMaxFrames: Int = EchoGuard.searchMaxFrames,
                hangoverFrames: Int = EchoGuard.hangoverFrames) {
        self.sampleRate = sampleRate
        self.frameFrames = max(1, frameFrames)
        self.searchMaxFrames = max(0, searchMaxFrames)
        self.frameSeconds = Double(self.frameFrames) / max(1, sampleRate)
        self.hangoverFrames = max(hangoverFrames, Int((0.3 / max(0.001, frameSeconds)).rounded()))
    }

    public func reset() {
        lock.lock()
        refHistory.removeAll()
        hangoverRemaining = 0
        ttsHangoverRemaining = 0
        suppressedState = false
        correlation = 0
        framesProcessed = 0
        suppressedFrames = 0
        lock.unlock()
    }

    /// 压入参考信号（系统音频）块；任意长度，按 20 ms 帧切分后入历史。
    public func pushReference(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        let blocks = Self.slice(samples, size: frameFrames)
        lock.lock()
        for b in blocks {
            refHistory.append(Self.pad(b, to: frameFrames))
        }
        if refHistory.count > EchoGuard.referenceHistoryBlocks {
            refHistory.removeFirst(refHistory.count - EchoGuard.referenceHistoryBlocks)
        }
        lock.unlock()
    }

    /// 允许注入自定义参考历史块（单测用，直接按块对齐）。
    public func pushReferenceBlock(_ block: [Float]) {
        lock.lock()
        refHistory.append(Self.pad(block, to: frameFrames))
        if refHistory.count > EchoGuard.referenceHistoryBlocks {
            refHistory.removeFirst(refHistory.count - EchoGuard.referenceHistoryBlocks)
        }
        lock.unlock()
    }

    /// 处理一块麦克风音频（任意长度）；返回同样长度的输出与是否处于压制态。
    public func process(mic: [Float], isTTSActive: Bool) -> Output {
        let chunks = Self.slice(mic, size: frameFrames)
        var out: [Float] = []
        out.reserveCapacity(mic.count)
        var anySuppressed = false
        lock.lock()
        let hasReferenceAtStart = !refHistory.isEmpty
        if hasReferenceAtStart {
            if isTTSActive {
                // L4：朗读窗口内强制压麦克风；结束再延 300 ms（仅在有系统参考音频时）
                ttsHangoverRemaining = max(ttsHangoverRemaining, hangoverFrames)
            } else if ttsHangoverRemaining > 0 {
                ttsHangoverRemaining -= 1
            }
        } else {
            ttsHangoverRemaining = 0
        }
        // A-P0-2：没有系统参考音频（仅外部采集 / 双源但系统尚未来块）时，不因 TTS 朗读窗口抑制麦克风，
        // 只走参考相关性的软件回声残留判断（无参考即不压制）。有参考时保持原 L4 朗读窗口保护。
        let hasReference = !refHistory.isEmpty
        if !hasReference {
            ttsHangoverRemaining = 0
        }
        for (idx, rawChunk) in chunks.enumerated() {
            let chunk = Self.pad(rawChunk, to: frameFrames)
            framesProcessed += 1
            let ttsActive = hasReference && (isTTSActive || ttsHangoverRemaining > 0)
            var echoDetected = false
            if !refHistory.isEmpty {
                var bestCorr: Float = 0
                var bestRefEnergy: Float = 0
                let micEnergy = Self.energy(chunk)
                let maxLag = min(searchMaxFrames, refHistory.count - 1)
                if micEnergy > 1e-9 {
                    for lag in 0...maxLag {
                        let ref = refHistory[refHistory.count - 1 - lag]
                        let refEnergy = Self.energy(ref)
                        guard refEnergy > 1e-6 else { continue }
                        let c = Self.correlation(chunk, ref, energyA: micEnergy, energyB: refEnergy)
                        if c > bestCorr {
                            bestCorr = c
                            bestRefEnergy = refEnergy
                        }
                    }
                    // 最小二乘增益预测回声分量后的残差比 = 1 - corr²（块内最优标量增益）。
                    let residualRatio = max(0, 1 - bestCorr * bestCorr)
                    if bestCorr >= EchoGuard.correlationThreshold,
                       bestRefEnergy > 1e-6,
                       residualRatio <= EchoGuard.residualRatioThreshold {
                        echoDetected = true
                        hangoverRemaining = hangoverFrames
                    }
                }
                correlation = bestCorr
            } else {
                correlation = 0
            }
            let finalSuppress = ttsActive || echoDetected || hangoverRemaining > 0
            if hangoverRemaining > 0 { hangoverRemaining -= 1 }
            if finalSuppress {
                out.append(contentsOf: [Float](repeating: 0, count: frameFrames))
                suppressedFrames += 1
                anySuppressed = true
                suppressedState = true
            } else {
                out.append(contentsOf: chunk)
                suppressedState = false
            }
            _ = idx
        }
        let total = mic.count
        let result = Array(out.prefix(total))
        lock.unlock()
        return Output(samples: result, suppressed: anySuppressed)
    }

    public var isSuppressed: Bool {
        lock.lock(); defer { lock.unlock() }
        return suppressedState
    }

    public var lastCorrelation: Float {
        lock.lock(); defer { lock.unlock() }
        return correlation
    }

    public var stats: (frames: Int, suppressedFrames: Int) {
        lock.lock(); defer { lock.unlock() }
        return (framesProcessed, suppressedFrames)
    }

    // MARK: 纯函数（单测可单独调）

    public static func energy(_ x: [Float]) -> Float {
        guard !x.isEmpty else { return 0 }
        var sum: Float = 0
        for v in x { sum += v * v }
        return sum / Float(x.count)
    }

    public static func correlation(_ a: [Float], _ b: [Float],
                                   energyA: Float? = nil, energyB: Float? = nil) -> Float {
        let n = min(a.count, b.count)
        guard n > 0 else { return 0 }
        let ea = energyA ?? energy(Array(a.prefix(n)))
        let eb = energyB ?? energy(Array(b.prefix(n)))
        guard ea > 1e-12, eb > 1e-12 else { return 0 }
        var dot: Float = 0
        for i in 0..<n { dot += a[i] * b[i] }
        return dot / (Float(n) * sqrt(ea * eb))
    }

    static func slice(_ x: [Float], size: Int) -> [[Float]] {
        guard size > 0, !x.isEmpty else { return [] }
        var out: [[Float]] = []
        var i = 0
        while i < x.count {
            let j = min(x.count, i + size)
            out.append(Array(x[i..<j]))
            i = j
        }
        return out
    }

    static func pad(_ x: [Float], to size: Int) -> [Float] {
        if x.count == size { return x }
        if x.count > size { return Array(x.prefix(size)) }
        return x + [Float](repeating: 0, count: size - x.count)
    }
}