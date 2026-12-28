import AVFoundation
import Foundation

/// 麦克风采集环形缓冲（A-P0-2）：
/// - tap 回调只调用 `write(buffer:)` 把原始帧（所有通道）拷进预分配存储，不分配内存；
/// - 专用串行队列调用 `readMonoPrimary(maxFrames:)` 取出主通道（第 0 通道）做后续下混/重采样/回声门。
/// 容量按 2 秒输入预分配（48 kHz × 2s × 最多 8 通道 ≈ 3 MB），溢出丢最旧帧并计数。
public final class MicrophoneRingBuffer: @unchecked Sendable {
    public let sampleRate: Double
    public let channels: Int
    public let capacityFrames: Int
    private let storage: UnsafeMutablePointer<Float>
    private let lock = NSLock()
    private var writeIndex = 0
    private var readIndex = 0
    private var count = 0
    public private(set) var droppedFrames = 0

    public init(sampleRate: Double, channels: Int, seconds: Double = 2.0) {
        self.sampleRate = sampleRate
        self.channels = max(1, channels)
        self.capacityFrames = max(1024, Int(sampleRate * max(0.2, seconds)))
        storage = UnsafeMutablePointer<Float>.allocate(capacity: capacityFrames * self.channels)
        storage.initialize(repeating: 0, count: capacityFrames * self.channels)
    }

    deinit { storage.deallocate() }

    /// tap 回调：只拷贝原始帧进预分配环形缓冲（帧拷贝在音频线程完成，不做下混/重采样/分配）。
    public func write(_ buffer: AVAudioPCMBuffer) {
        let frames = Int(buffer.frameLength)
        guard frames > 0, let src = buffer.floatChannelData else { return }
        let srcCh = Int(buffer.format.channelCount)
        let chs = min(srcCh, channels)
        let interleaved = buffer.format.isInterleaved
        lock.lock()
        var dropped = 0
        if frames > capacityFrames {
            dropped += frames - capacityFrames
        }
        let incoming = min(frames, capacityFrames)
        if count + incoming > capacityFrames {
            dropped += count + incoming - capacityFrames
            readIndex = (readIndex + dropped) % capacityFrames
            count -= dropped
        }
        let startFrame = frames - incoming
        for c in 0..<chs {
            let dst = storage + c * capacityFrames
            var w = writeIndex
            if interleaved {
                let base = src[0]
                for i in 0..<incoming {
                    dst[w] = base[(startFrame + i) * srcCh + c]
                    w += 1
                    if w == capacityFrames { w = 0 }
                }
            } else {
                let base = src[c]
                for i in 0..<incoming {
                    dst[w] = base[startFrame + i]
                    w += 1
                    if w == capacityFrames { w = 0 }
                }
            }
        }
        writeIndex = (writeIndex + incoming) % capacityFrames
        count += incoming
        droppedFrames += dropped
        lock.unlock()
    }

    public var availableFrames: Int {
        lock.lock(); defer { lock.unlock() }
        return count
    }

    /// 串行处理队列：读主通道（第 0 通道）最多 maxFrames 帧；无数据返回空。
    public func readMonoPrimary(maxFrames: Int) -> [Float] {
        lock.lock()
        let n = min(count, max(1, maxFrames))
        guard n > 0 else { lock.unlock(); return [] }
        var out = [Float](repeating: 0, count: n)
        var r = readIndex
        let ch0 = storage
        for i in 0..<n {
            out[i] = ch0[r]
            r += 1
            if r == capacityFrames { r = 0 }
        }
        readIndex = r
        count -= n
        lock.unlock()
        return out
    }
}

/// 外部采集：系统默认麦克风（AVAudioEngine 输入节点）。
/// 启动时可按设置启用 macOS 语音处理（AEC/降噪/AGC）；失败只记日志、降级继续。
///
/// 2026-12-28（《外部采集+断句卡死+历史标记禁回-合并修复方案》A）：
/// - **单引擎走到底**：首次启动只创建一次 AVAudioEngine、只调用一次 setVoiceProcessingEnabled(true)；
///   启用 VP 后先等 150ms 让 5ch/7ch 格式落定，再读格式装 tap/start；
/// - **配置变更只校正不拆机**：AVAudioEngineConfigurationChange 去抖 250ms；去抖后在同一引擎上读当前
///   input.outputFormat，格式变了才 removeTap + 新格式重装 tap（新环形缓冲），engine.isRunning==false 时
///   只 try engine.start()；不再重复调用 setVoiceProcessingEnabled；
/// - **失败才重建**：同引擎 start 抛错 / 启动后自检失败 → 允许重建引擎；10 秒内重建 >2 次仍失败 →
///   自动关闭语音处理，新建普通引擎并记日志 `capture: 语音处理在本机不稳定，已降级为软件抗干扰`；
/// - **音频线程减负**：tap 回调只把原始帧拷入预分配 MicrophoneRingBuffer；专用串行队列定时取出主通道 →
///   单声道 AVAudioPCMBuffer → onBuffer（重采样/回声门/写识别与录音在串行队列完成）；
/// - stop() 先停引擎/拆 tap，再在串行队列同步 drain 完环形缓冲尾帧，之后 CaptureSession 再 flush SampleCarry，
///   保证会议 WAV 时长≈实际采集时长。
public final class MicrophoneCapture: @unchecked Sendable {

    public enum MicError: Error, CustomStringConvertible {
        case permissionDenied
        case noInputDevice
        case engineStartFailed(String)

        public var description: String {
            switch self {
            case .permissionDenied:
                return "外部采集需要麦克风权限：系统设置 › 隐私与安全性 › 麦克风"
            case .noInputDevice:
                return "没有找到麦克风输入设备"
            case .engineStartFailed(let s):
                return "麦克风启动失败：\(s)"
            }
        }
    }

    public static let configDebounceSeconds: TimeInterval = 0.25
    public static let voiceProcessingSettleSeconds: TimeInterval = 0.15
    public static let maxRebuildsPer10s = 2

    private let requestVoiceProcessing: Bool
    private let onBuffer: (AVAudioPCMBuffer) -> Void
    private let processQueue = DispatchQueue(label: "com.realtimecap.mic.process")
    private var drainTimer: DispatchSourceTimer?

    private let stateLock = NSLock()
    private var engine: AVAudioEngine?
    private var inputNode: AVAudioInputNode?
    private var tapFormat: AVAudioFormat?
    private var tapInstalled = false
    private var ring: MicrophoneRingBuffer?
    private var configObserver: NSObjectProtocol?
    private var pendingConfigWork: DispatchWorkItem?
    private var started = false

    private var rebuildTimes: [Date] = []
    private var vpDegraded = false
    private var recoveryFailures = 0
    /// B-3：显式音频输入状态机（idle/configuring/settling/tapping/running/reconciling/stopping/failed/fallback）
    public let inputStateMachine = AudioInputStateMachine()
    public var inputState: AudioInputStateMachine.State { inputStateMachine.state }

    public private(set) var format: AVAudioFormat?
    public private(set) var voiceProcessingApplied = false
    public private(set) var voiceProcessingError: String?
    public private(set) var running = false
    /// 配置变更/重建动作统计（验收/探针/测试可读）。
    public private(set) var tapReinstalls = 0
    public private(set) var sameEngineRestarts = 0
    public private(set) var rebuildCount = 0
    public private(set) var degradedToSoftware = false

    public init(voiceProcessing: Bool, onBuffer: @escaping (AVAudioPCMBuffer) -> Void) {
        self.requestVoiceProcessing = voiceProcessing
        self.onBuffer = onBuffer
    }

    public static func authorizationStatus() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    public static func requestAccess() async -> Bool {
        switch authorizationStatus() {
        case .authorized: return true
        case .notDetermined:
            return await withCheckedContinuation { cont in
                AVCaptureDevice.requestAccess(for: .audio) { ok in cont.resume(returning: ok) }
            }
        case .denied, .restricted: return false
        @unknown default: return false
        }
    }

    /// 多通道（voiceProcessing 下的 5/7 通道聚合格式）→ 单声道：取第 0 通道（主麦克风），保留原始增益。
    /// 单声道/无法读取时返回 nil，调用方沿用原 buffer。（串行处理队列/单测使用。）
    public static func primaryMonoBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard buffer.format.channelCount > 1,
              buffer.frameLength > 0,
              let src = buffer.floatChannelData,
              let monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                             sampleRate: buffer.format.sampleRate,
                                             channels: 1, interleaved: false),
              let out = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameLength),
              let dst = out.floatChannelData else { return nil }
        let n = Int(buffer.frameLength)
        out.frameLength = buffer.frameLength
        if buffer.format.isInterleaved {
            let stride = Int(buffer.format.channelCount)
            for i in 0..<n { dst[0][i] = src[0][i * stride] }
        } else {
            memcpy(dst[0], src[0], n * MemoryLayout<Float>.size)
        }
        return out
    }

    // MARK: 启动 / 停止

    public func start() throws {
        guard Self.authorizationStatus() == .authorized else {
            _ = inputStateMachine.transition(.failure)
            throw MicError.permissionDenied
        }
        stateLock.lock()
        let already = started
        stateLock.unlock()
        guard !already else { return }
        _ = inputStateMachine.transition(.start)
        rebuildTimes.removeAll()
        recoveryFailures = 0
        tapReinstalls = 0
        sameEngineRestarts = 0
        rebuildCount = 0
        degradedToSoftware = false
        vpDegraded = false
        voiceProcessingError = nil
        stateLock.lock(); started = true; stateLock.unlock()
        do {
            try startFreshEngine(useVoiceProcessing: requestVoiceProcessing && !vpDegraded)
        } catch {
            stateLock.lock(); started = false; stateLock.unlock()
            _ = inputStateMachine.transition(.failure)
            throw error
        }
    }

    /// 首次启动/重建时创建引擎；只有这里会调用 setVoiceProcessingEnabled（每个引擎一次）。
    private func startFreshEngine(useVoiceProcessing: Bool) throws {
        let eng = AVAudioEngine()
        let input = eng.inputNode
        var fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else { throw MicError.noInputDevice }

        var applied = false
        if useVoiceProcessing, inputStateMachine.state == .configuring || inputStateMachine.state == .reconciling {
            do {
                // B-3：只有 configuring（新引擎首次配置）才允许调用 setVoiceProcessingEnabled 一次；
                // running 状态绝不重复设置。
                if inputStateMachine.canEnableVoiceProcessing() {
                    _ = inputStateMachine.recordVoiceProcessingEnable()
                    try input.setVoiceProcessingEnabled(true)
                } else {
                    try input.setVoiceProcessingEnabled(true)
                }
                applied = true
                _ = inputStateMachine.transition(.vpEnabled)
                // A-P0-1.4：启用 VP 后先不装 tap/start，等 100–200ms 让 5ch/7ch 格式落定，
                // 把“自己启用 VP 引发的配置变更”消化在启动前。
                Thread.sleep(forTimeInterval: Self.voiceProcessingSettleSeconds)
                fmt = input.outputFormat(forBus: 0)
            } catch {
                voiceProcessingError = "\(error)"
                Log.write("capture: 语音处理不可用，已降级为软件防回声（\(error)）")
            }
        }
        if inputStateMachine.state == .configuring || inputStateMachine.state == .settling {
            if applied {
                _ = inputStateMachine.transition(.settleFinished)
            } else {
                _ = inputStateMachine.transition(.vpSkipped)
            }
        } else if inputStateMachine.state == .reconciling {
            // 配置变更同一引擎只重装 tap/仅 start，不改 voiceProcessing
        }
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else { throw MicError.noInputDevice }

        let newRing = MicrophoneRingBuffer(sampleRate: fmt.sampleRate, channels: Int(fmt.channelCount))
        stateLock.lock()
        engine = eng
        inputNode = input
        tapFormat = fmt
        ring = newRing
        format = fmt
        voiceProcessingApplied = applied
        tapInstalled = false
        started = true
        if applied { voiceProcessingError = nil }
        stateLock.unlock()

        installTap(engine: eng, input: input, format: fmt, ring: newRing)
        installConfigObserver(engine: eng)

        eng.prepare()
        do {
            try eng.start()
        } catch {
            teardownEngine(stopProcessor: false)
            started = false
            _ = inputStateMachine.transition(.failure)
            throw MicError.engineStartFailed("\(error)")
        }
        running = true
        if inputStateMachine.state == .tapping || inputStateMachine.state == .fallback {
            _ = inputStateMachine.transition(.engineStarted)
        }
        startDrainTimer()
        let chNote = fmt.channelCount > 1 ? "\(fmt.channelCount)ch→mono" : "\(fmt.channelCount)ch"
        Log.write("capture: 麦克风已启动 \(Int(fmt.sampleRate))Hz \(chNote) voiceProcessing=\(applied)")
        Log.write("capture: 环形缓冲预分配 \(newRing.capacityFrames) 帧 × \(newRing.channels) 通道")
        schedulePostStartCheck(engine: eng)
    }

    private func installTap(engine: AVAudioEngine, input: AVAudioInputNode, format fmt: AVAudioFormat,
                            ring newRing: MicrophoneRingBuffer) {
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak newRing] buffer, _ in
            // A-P0-2.1：音频实时线程只做拷贝进预分配环形缓冲；不分配、不下混、不上锁做重活。
            newRing?.write(buffer)
        }
        stateLock.lock(); tapInstalled = true; stateLock.unlock()
        _ = inputStateMachine.transition(.tapInstalled)
    }

    private func installConfigObserver(engine eng: AVAudioEngine) {
        if let token = configObserver {
            NotificationCenter.default.removeObserver(token)
            configObserver = nil
        }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: eng, queue: .main
        ) { [weak self, weak eng] _ in
            guard let self, let eng else { return }
            self.engineConfigurationChanged(eng)
        }
    }

    // MARK: 串行处理队列（下混 + 重采样/回声门交给 onBuffer/CaptureRuntime）

    private func startDrainTimer() {
        processQueue.async { [weak self] in
            guard let self else { return }
            self.drainTimer?.cancel()
            let t = DispatchSource.makeTimerSource(queue: self.processQueue)
            t.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20), leeway: .milliseconds(5))
            t.setEventHandler { [weak self] in self?.drainAvailable() }
            self.drainTimer = t
            t.resume()
        }
    }

    private func currentRing() -> MicrophoneRingBuffer? {
        stateLock.lock(); defer { stateLock.unlock() }
        return ring
    }

    /// 只在 processQueue 上调用：取出环形缓冲里的主通道原始帧 → 单声道硬件采样率 buffer → onBuffer。
    private func drainAvailable(maxChunks: Int = 64) {
        guard let r = currentRing() else { return }
        guard let monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                             sampleRate: r.sampleRate, channels: 1, interleaved: false) else {
            Log.write("capture: 无法创建麦克风 16kHz 单声道输出格式，跳过本轮 drain")
            return
        }
        var chunks = 0
        while chunks < maxChunks {
            let samples = r.readMonoPrimary(maxFrames: 2048)
            if samples.isEmpty { break }
            guard let buf = AVAudioPCMBuffer(pcmFormat: monoFormat,
                                             frameCapacity: AVAudioFrameCount(samples.count)),
                  let p = buf.floatChannelData?[0] else { break }
            buf.frameLength = AVAudioFrameCount(samples.count)
            samples.withUnsafeBufferPointer { src in
                if let base = src.baseAddress { memcpy(p, base, samples.count * MemoryLayout<Float>.size) }
            }
            onBuffer(buf)
            chunks += 1
        }
    }

    /// stop 时在 processQueue 上同步把环形缓冲剩余帧全部回调完。
    private func drainAllAndStopTimer() {
        drainTimer?.cancel()
        drainTimer = nil
        drainAvailable(maxChunks: 4096)
    }

    // MARK: 配置变更：去抖 + 同引擎校正（不拆机）

    private func engineConfigurationChanged(_ changed: AVAudioEngine) {
        stateLock.lock()
        let isCurrent = (changed === engine)
        let active = started
        stateLock.unlock()
        guard isCurrent, active else { return }
        // A-P0-1.2：200–300ms 去抖合并 5ch↔7ch 连续变更通知
        pendingConfigWork?.cancel()
        let work = DispatchWorkItem { [weak self, weak changed] in
            guard let self, let changed, changed === self.engine else { return }
            self.handleConfigurationSettled(engine: changed)
        }
        pendingConfigWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.configDebounceSeconds, execute: work)
    }

    private func handleConfigurationSettled(engine eng: AVAudioEngine) {
        stateLock.lock()
        let active = started
        let input = inputNode
        let oldFormat = tapFormat
        let currentEngine = engine
        stateLock.unlock()
        guard active, currentEngine === eng, let input else { return }
        if inputStateMachine.state == .running || inputStateMachine.state == .fallback {
            _ = inputStateMachine.transition(.configChanged)
        }

        let newFmt = input.outputFormat(forBus: 0)
        guard newFmt.sampleRate > 0, newFmt.channelCount > 0 else {
            Log.write("capture: 配置变更后输入格式无效，忽略本次校正")
            return
        }
        let formatChanged = oldFormat.map {
            $0.sampleRate != newFmt.sampleRate || $0.channelCount != newFmt.channelCount
                || $0.commonFormat != newFmt.commonFormat || $0.isInterleaved != newFmt.isInterleaved
        } ?? true
        var action = ""
        if formatChanged {
            // A-P0-1.3：同一引擎上 removeTap + 新格式重装 tap（新环形缓冲），不拆引擎、不再开 VP
            stateLock.lock()
            let wasInstalled = tapInstalled
            stateLock.unlock()
            if wasInstalled { input.removeTap(onBus: 0) }
            let newRing = MicrophoneRingBuffer(sampleRate: newFmt.sampleRate, channels: Int(newFmt.channelCount))
            stateLock.lock()
            tapFormat = newFmt
            format = newFmt
            ring = newRing
            tapInstalled = false
            stateLock.unlock()
            installTap(engine: eng, input: input, format: newFmt, ring: newRing)
            tapReinstalls += 1
            let o = oldFormat.map { "\(Int($0.sampleRate))Hz \($0.channelCount)ch" } ?? "?"
            action += "重装 tap（\(o)→\(Int(newFmt.sampleRate))Hz \(newFmt.channelCount)ch）"
        }
        if !eng.isRunning {
            do {
                try eng.start()
                sameEngineRestarts += 1
                action += (action.isEmpty ? "" : "；") + "仅 start（同引擎）"
            } catch {
                Log.write("capture: 配置变更后同引擎 start 失败（\(error)），重建引擎")
                _ = inputStateMachine.transition(.reconcileNeedsRebuild)
                rebuildEngine(reason: "同引擎 start 失败")
                return
            }
        }
        if action.isEmpty {
            action = "保持运行（格式未变）"
        }
        if inputStateMachine.state == .reconciling {
            _ = inputStateMachine.transition(.reconcileFinished)
        }
        Log.write("capture: 配置变更已校正：\(action)")
    }

    private func schedulePostStartCheck(engine eng: AVAudioEngine) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self, weak eng] in
            guard let self, let eng, eng === self.engine else { return }
            self.stateLock.lock(); let active = self.started; self.stateLock.unlock()
            guard active, !eng.isRunning else { return }
            // 启动后引擎立刻被系统停掉：同引擎先重试 1 次（不拆机）
            Log.write("capture: 麦克风引擎启动后未运行，同引擎重试 start…")
            do {
                try eng.start()
                self.sameEngineRestarts += 1
                Log.write("capture: 麦克风引擎同引擎重试成功")
            } catch {
                self.recoveryFailures += 1
                Log.write("capture: 麦克风引擎同引擎重试失败（\(error)）")
                self.rebuildEngine(reason: self.recoveryFailures >= 2 ? "连续两次无法恢复" : "启动后同引擎重试失败")
            }
        }
    }

    /// 只有同引擎 start 抛错 / 连续两次无法恢复才重建；10 秒内重建超过 2 次仍失败 → 关闭语音处理降级。
    private func rebuildEngine(reason: String) {
        stateLock.lock()
        let active = started
        stateLock.unlock()
        guard active else { return }
        let now = Date()
        rebuildTimes = rebuildTimes.filter { now.timeIntervalSince($0) <= 10.0 }
        if rebuildTimes.count > Self.maxRebuildsPer10s && voiceProcessingApplied && !vpDegraded {
            vpDegraded = true
            degradedToSoftware = true
            voiceProcessingApplied = false
            voiceProcessingError = "语音处理在本机不稳定，已降级为软件抗干扰"
            _ = inputStateMachine.transition(.degradeFallback)
            Log.write("capture: 语音处理在本机不稳定，已降级为软件抗干扰")
        }
        if rebuildTimes.count >= Self.maxRebuildsPer10s + 2 {
            Log.write("capture: 麦克风引擎重建过于频繁，暂停重建（保留当前状态）")
            return
        }
        rebuildTimes.append(now)
        rebuildCount += 1
        Log.write("capture: 重建麦克风引擎（\(reason)，10s 内第 \(rebuildTimes.count) 次，语音处理=\(requestVoiceProcessing && !vpDegraded)）")
        teardownEngine(stopProcessor: false)
        let useVP = requestVoiceProcessing && !vpDegraded
        if inputStateMachine.state != .failed {
            _ = inputStateMachine.transition(.failure)
        }
        _ = inputStateMachine.transition(.restart)
        stateLock.lock(); started = true; stateLock.unlock()
        do {
            try startFreshEngine(useVoiceProcessing: useVP)
        } catch {
            Log.write("capture: 重建麦克风引擎失败（\(error)）")
            if useVP && !vpDegraded {
                // 重建失败且仍开着语音处理：立即降级为普通引擎再试一次
                vpDegraded = true
                degradedToSoftware = true
                voiceProcessingApplied = false
                voiceProcessingError = "语音处理在本机不稳定，已降级为软件抗干扰"
                _ = inputStateMachine.transition(.degradeFallback)
                Log.write("capture: 语音处理在本机不稳定，已降级为软件抗干扰")
                teardownEngine(stopProcessor: false)
                if inputStateMachine.state == .failed || inputStateMachine.state == .fallback {
                    _ = inputStateMachine.transition(.start)
                    _ = inputStateMachine.transition(.vpSkipped)
                }
                stateLock.lock(); started = true; stateLock.unlock()
                do {
                    try startFreshEngine(useVoiceProcessing: false)
                } catch {
                    stateLock.lock(); started = false; running = false; stateLock.unlock()
                    _ = inputStateMachine.transition(.failure)
                    Log.write("capture: 降级普通麦克风仍失败（\(error)）")
                }
            } else {
                stateLock.lock(); started = false; running = false; stateLock.unlock()
                _ = inputStateMachine.transition(.failure)
            }
        }
    }

    // MARK: 清理

    /// 移除 tap/观察者/计时器并停止引擎；stopProcessor 仅保留参数以兼容旧调用，清理统一异步停计时器。
    private func teardownEngine(stopProcessor: Bool) {
        _ = stopProcessor
        pendingConfigWork?.cancel()
        pendingConfigWork = nil
        if let token = configObserver {
            NotificationCenter.default.removeObserver(token)
            configObserver = nil
        }
        processQueue.async { [weak self] in
            self?.drainTimer?.cancel()
            self?.drainTimer = nil
        }
        stateLock.lock()
        let node = inputNode
        let hadTap = tapInstalled
        tapInstalled = false
        engine?.stop()
        engine = nil
        inputNode = nil
        tapFormat = nil
        ring = nil
        format = nil
        running = false
        stateLock.unlock()
        if hadTap, let node { node.removeTap(onBus: 0) }
    }

    public func stop() {
        stateLock.lock()
        let was = started || engine != nil
        started = false
        stateLock.unlock()
        guard was else {
            if inputStateMachine.state != .idle {
                _ = inputStateMachine.transition(.stop)
                _ = inputStateMachine.transition(.stopped)
            }
            return
        }
        _ = inputStateMachine.transition(.stop)
        pendingConfigWork?.cancel()
        pendingConfigWork = nil
        // 顺序：先停引擎/拆 tap（tap 不再进新帧）→ 同步 drain 环形缓冲尾帧（在 processQueue 上，调用 onBuffer）
        if let token = configObserver {
            NotificationCenter.default.removeObserver(token)
            configObserver = nil
        }
        stateLock.lock()
        let input = inputNode
        let hadTap = tapInstalled
        tapInstalled = false
        engine?.stop()
        stateLock.unlock()
        if hadTap, let input { input.removeTap(onBus: 0) }
        processQueue.sync { [weak self] in self?.drainAllAndStopTimer() }
        stateLock.lock()
        engine = nil
        inputNode = nil
        tapFormat = nil
        ring = nil
        format = nil
        running = false
        stateLock.unlock()
        _ = inputStateMachine.transition(.stopped)
        Log.write("capture: 麦克风已停止")
    }

    deinit {
        pendingConfigWork?.cancel()
        if let token = configObserver { NotificationCenter.default.removeObserver(token) }
        drainTimer?.cancel()
    }
}