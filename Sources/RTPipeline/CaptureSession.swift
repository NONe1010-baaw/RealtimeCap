import AVFoundation
import Foundation
import RTCore
import RTModel
import RTASR

/// 采集编排：电脑内部（SystemAudioTap）/ 外部（MicrophoneCapture）/ 混音（CaptureMixer）/
/// 抗干扰（EchoGuard L2+L4 与麦克风 AEC L1）/ 会议录音与记录（MeetingRecorder + MeetingRecordWriter）。
/// 识别后端不归这里管（暂停时只停采集源，不销毁识别后端）。
@MainActor
public final class CaptureSession {

    public enum CaptureError: Error, CustomStringConvertible {
        case meetingFolder(String)
        public var description: String {
            switch self {
            case .meetingFolder(let m): return m
            }
        }
    }

    public let settings: SettingsStore
    public let speechLight: TTSActivityLight?

    /// 合并/单源缓冲 → 识别（由 SessionController 接到 asrFeed 或车道分发；可能在音频线程被调）。
    public var feed: ((AVAudioPCMBuffer, CaptureSourceTag?) -> Void)?
    /// 分开识别：来源 + 缓冲（由 SessionController 切主线程送入对应车道）。
    public var laneSink: ((AVAudioPCMBuffer, CaptureSourceTag) -> Void)?
    /// 系统音频时间基准（第一块到达时触发，与老 tap 回调一致）。
    public var clockMark: (() -> Void)?
    public var onWriteError: ((String) -> Void)?
    public var onEchoSuppressed: ((Bool) -> Void)?

    public private(set) var active = false
    public private(set) var paused = false
    public private(set) var systemTap: SystemAudioTap?
    public private(set) var micCapture: MicrophoneCapture?
    public private(set) var mixer: CaptureMixer?
    public private(set) var echoGuard: EchoGuard?
    public private(set) var recorder: MeetingRecorder?
    public private(set) var writer: MeetingRecordWriter?
    public private(set) var lastMeetingFolder: URL?
    public private(set) var voiceProcessingApplied = false
    public private(set) var voiceProcessingNote: String?

    private let stats = CaptureStats()

    private var configSystem = true
    private var configMic = false
    private var configMeeting = false
    private var configDual: DualCaptureMode = .mix
    private var configEcho = true
    private var runtime: CaptureRuntime?

    public init(settings: SettingsStore, speechLight: TTSActivityLight?) {
        self.settings = settings
        self.speechLight = speechLight
        stats.onEchoChange = { [weak self] on in
            Task { @MainActor [weak self] in self?.onEchoSuppressed?(on) }
        }
    }

    public var isSeparateActive: Bool {
        configSystem && configMic && configDual == .separate
    }

    public var collectionLabel: String {
        if configSystem && configMic { return "电脑内部 + 外部" }
        if configSystem { return "电脑内部" }
        if configMic { return "外部" }
        return "未选择"
    }

    public var recognitionLabel: String {
        isSeparateActive ? DualCaptureMode.separate.label : DualCaptureMode.mix.label
    }

    private func applyConfigFromSettings() {
        configSystem = settings.captureSystemOn
        configMic = settings.captureMicOn
        configMeeting = settings.meetingModeOn
        configDual = settings.dualCaptureMode
        configEcho = settings.echoGuardOn
    }

    // MARK: 启动

    /// 返回 false = 两个采集源都关（调用方静默不启动，不设 errorText）。
    @discardableResult
    public func start(at date: Date = Date()) async throws -> Bool {
        guard !active else { return true }
        let sys = settings.captureSystemOn
        let mic = settings.captureMicOn
        guard sys || mic else { return false }
        applyConfigFromSettings()
        stats.reset()
        if !configMeeting { lastMeetingFolder = nil }

        // 会议模式：先建目录/记录（失败直接不启动，避免白开采集）
        if configMeeting {
            do {
                try prepareMeeting(at: date, lateNote: false)
            } catch {
                Log.write("meeting: 会议目录创建失败 \(error)")
                throw CaptureError.meetingFolder("会议模式需要访问「文稿」文件夹")
            }
        }

        do {
            if mic {
                let ok = await MicrophoneCapture.requestAccess()
                guard ok else { throw MicrophoneCapture.MicError.permissionDenied }
            }
            try startSources()
        } catch {
            stopSources()
            recorder?.finish()
            recorder = nil
            writer = nil
            // 启动失败不留下空会议目录（本次新建、尚未录到任何声音）
            if configMeeting, let dir = lastMeetingFolder {
                try? FileManager.default.removeItem(at: dir)
                lastMeetingFolder = nil
            }
            throw error
        }
        active = true
        paused = false
        return true
    }

    private func prepareMeeting(at date: Date, lateNote: Bool) throws {
        let rec = try MeetingRecorder(date: date)
        let w = MeetingRecordWriter(folderURL: rec.folderURL, separateColumn: isSeparateActive)
        rec.onWriteError = { [weak self] msg in self?.onWriteError?(msg) }
        w.onWriteError = { [weak self] msg in self?.onWriteError?(msg) }
        if lateNote {
            w.markLateMeetingStart(at: date)
        } else {
            w.markStart(at: date, collection: collectionLabel, recognition: recognitionLabel, meetingOn: true)
        }
        recorder = rec
        writer = w
        lastMeetingFolder = rec.folderURL
        Log.write("meeting: 记录开始 dir=\(rec.folderURL.path) 采集=\(collectionLabel) 识别=\(recognitionLabel)\(lateNote ? "（暂停期间打开）" : "")")
    }

    /// 按当前 config 建源并启动。
    private func startSources() throws {
        stopSources()
        voiceProcessingApplied = false
        voiceProcessingNote = nil
        let both = configSystem && configMic

        if both {
            let dual = configDual
            let rec = configMeeting ? recorder : nil
            let feedSink = feed
            let stats = self.stats
            mixer = CaptureMixer { block in
                stats.addMixFrames(Int(block.frameLength))
                if dual == .mix {
                    feedSink?(block, nil)
                    rec?.append(block)
                } else if rec != nil {
                    // 分开识别：混音只用于会议录音
                    rec?.append(block)
                }
            }
        }
        echoGuard = (configMic && configEcho) ? EchoGuard() : nil

        let rt = CaptureRuntime(
            both: both,
            separate: isSeparateActive,
            systemOnly: configSystem && !configMic,
            micOnly: configMic && !configSystem,
            meetingOn: configMeeting,
            echo: echoGuard,
            mixer: mixer,
            recorder: configMeeting ? recorder : nil,
            feed: feed,
            laneSink: laneSink,
            clockMark: clockMark,
            speechLight: speechLight,
            stats: stats)
        runtime = rt

        if configSystem { try startSystemTap(rt) }
        if configMic { try startMic(rt) }
        Log.write("capture: 源已启动 \(captureSummary())")
    }

    private func captureSummary() -> String {
        var parts: [String] = []
        if configSystem { parts.append("电脑内部=开") }
        if configMic { parts.append("外部=开 voiceProcessing=\(voiceProcessingApplied)") }
        if configEcho { parts.append("抗干扰=开") }
        if configMeeting { parts.append("会议=开") }
        if configSystem && configMic { parts.append("识别=\(configDual.label)") }
        return parts.joined(separator: " ")
    }

    private func startSystemTap(_ rt: CaptureRuntime) throws {
        let excluded = AudioProcesses.selfAndSpeechSynthesisIDs()
        RuntimeClock.trace("tap: 排除 \(excluded.count) 个进程 \(excluded)")
        let tap = SystemAudioTap(excludedProcessIDs: excluded) { buffer in
            rt.handleSystem(buffer)
        }
        do {
            try tap.start()
            systemTap = tap
            Log.write("tap: 系统音频已启动 \(tap.format?.description ?? "")")
        } catch {
            Log.write("tap: 系统音频启动失败 \(error)")
            throw error
        }
    }

    private func startMic(_ rt: CaptureRuntime) throws {
        // A-P0-1.7：macOS AVAudioEngine 语音处理（VP）在本机可能因 5ch/7ch 格式反复变化不稳定，
        // 默认关（settings.voiceProcessingOn 默认 false），做成独立可选开关；未开 VP 时仍保留软件抗干扰
        // （EchoGuard + 文本去重 + 朗读窗口保护/仅外部无参考不因 TTS 抑制）。
        let useVP = settings.voiceProcessingOn
        let cap = MicrophoneCapture(voiceProcessing: useVP) { buffer in
            rt.handleMic(buffer)
        }
        try cap.start()
        micCapture = cap
        voiceProcessingApplied = cap.voiceProcessingApplied
        voiceProcessingNote = cap.voiceProcessingError
        if let note = cap.voiceProcessingError {
            Log.write("capture: 语音处理不可用，软件防回声继续（\(note)）")
        }
    }

    // MARK: 暂停 / 继续 / 停止

    /// 暂停：停源/混音/回声门，录音暂停写；记录文件写 `# 暂停`。
    public func pause(at date: Date = Date()) {
        guard active, !paused else { return }
        stopSources()
        paused = true
        recorder?.suspend()
        writer?.markPause(at: date)
        stats.setEchoSuppressed(false)
        Log.write("pause: 暂停 采集源已停")
    }

    /// 暂停期间设置变化：写会议记录修改行（调用方负责日志 `pause: 修改 …`）。
    public func notePauseModify(_ change: String, at date: Date = Date()) {
        guard paused else { return }
        writer?.markModify(change, at: date)
    }

    /// 暂停期间把会议模式关掉：先写修改行，再写收尾停止行，结束当前录音/记录文件。
    public func closeMeetingDuringPause(at date: Date = Date(), startedAt: Date) {
        guard paused else { return }
        guard let w = writer else { return }
        w.markModify("会议模式 → 关", at: date)
        let dur = max(0, Int(date.timeIntervalSince(startedAt)))
        _ = w.markStop(at: date, durationSeconds: dur)
        recorder?.finish()
        Log.write("pause: 会议模式关闭，录音与记录已收尾 dir=\(w.fileURL.deletingLastPathComponent().path)")
        writer = nil
        recorder = nil
    }

    /// 继续：按当前设置重建采集源；处理暂停期间会议关→开（新建目录、首行注明）。
    /// 两个源都关时返回 false（仍保持暂停，调用方把「继续」置灰）。
    @discardableResult
    public func resume(at date: Date = Date(), startedAt: Date) async throws -> Bool {
        guard active, paused else { return false }
        let prevMeeting = (recorder != nil)
        applyConfigFromSettings()
        guard configSystem || configMic else {
            Log.write("pause: 继续被忽略（两个采集源都已关闭）")
            return false
        }
        // 权限检查先于会议标记写入：被拒绝时保持暂停，不留下假的「继续」行
        if configMic {
            let ok = await MicrophoneCapture.requestAccess()
            guard ok else { throw MicrophoneCapture.MicError.permissionDenied }
        }
        let openedLateMeeting = configMeeting && !prevMeeting
        if openedLateMeeting {
            do {
                try prepareMeeting(at: date, lateNote: true)
            } catch {
                Log.write("meeting: 继续时创建会议目录失败 \(error)")
                throw CaptureError.meetingFolder("会议模式需要访问「文稿」文件夹")
            }
        }
        do {
            try startSources()
        } catch {
            stopSources()
            if openedLateMeeting {
                // 继续失败：这次刚新建的会议目录还没有任何有效录音，收尾并清理，避免空文件夹
                recorder?.finish()
                recorder = nil
                writer = nil
                if let dir = lastMeetingFolder {
                    try? FileManager.default.removeItem(at: dir)
                    lastMeetingFolder = nil
                }
            }
            throw error
        }
        // 采集源已成功起来，再恢复录音写盘并写「继续」标记
        if configMeeting {
            recorder?.resume()
            writer?.separateColumn = isSeparateActive
            writer?.markResume(at: date, collection: collectionLabel, recognition: recognitionLabel, meetingOn: true)
        }
        paused = false
        Log.write("pause: 继续 采集=\(collectionLabel) 识别=\(recognitionLabel) 会议=\(configMeeting ? "开" : "关")")
        return true
    }

    /// 停止：写停止标记、停源、收尾录音、清 writer。
    public func shutdown(at date: Date = Date(), startedAt: Date, cueCount: Int) {
        let dur = max(0, Int(date.timeIntervalSince(startedAt)))
        if let w = writer {
            let count = w.cueCount
            _ = w.markStop(at: date, durationSeconds: dur)
            Log.write("meeting: 停止 时长 \(dur)s 共 \(count) 句 dir=\(w.fileURL.deletingLastPathComponent().path)")
        }
        _ = cueCount
        stopSources()
        recorder?.finish()
        recorder = nil
        writer = nil
        active = false
        paused = false
        stats.setEchoSuppressed(false)
    }

    /// 只停源（不清会议/记录）。
    public func stopSources() {
        // A-P0-2.4：先停系统源，再停麦克风（MicrophoneCapture.stop 会同步 drain 环形缓冲尾帧回调到 runtime），
        // 然后 flush CaptureRuntime 的 20ms 残块与混音器 FIFO 尾帧，最后才停混音器/释放。
        systemTap?.stop()
        systemTap = nil
        micCapture?.stop()
        micCapture = nil
        if let rt = runtime {
            rt.flush()
            runtime = nil
        }
        mixer?.flush()
        mixer?.stop()
        mixer = nil
        echoGuard = nil
    }

    /// App 级识别存活看门狗（P0-3）：读取采集缓冲计数与最近一次高于人声下限的能量时间（systemUptime 基准）。
    public func audioActivitySnapshot() -> (systemBuffers: Int, micBuffers: Int, lastVoiceUptime: TimeInterval, inputLevel: Float) {
        let st = stats.snapshot()
        let now = ProcessInfo.processInfo.systemUptime
        let level: Float = (st.lastLevelUptime > 0 && now - st.lastLevelUptime <= 0.5) ? st.inputLevel : 0
        return (st.systemBuffers, st.micBuffers, st.lastVoiceUptime, level)
    }

    /// App 级看门狗兜底：整条采集源重启（停源 flush 尾帧 → 重建 tap/麦克风/混音；会议录音保持打开）。
    @discardableResult
    public func restartSourcesForWatchdog() -> Bool {
        guard active, !paused else { return false }
        stopSources()
        do {
            try startSources()
            Log.write("watchdog: 采集引擎已自动重启 \(captureSummary())")
            return true
        } catch {
            Log.write("watchdog: 采集引擎自动重启失败 \(error)")
            return false
        }
    }

    public func snapshot() -> CaptureStatusSnapshot {
        let st = stats.snapshot()
        return CaptureStatusSnapshot(
            systemOn: configSystem, micOn: configMic, meetingOn: configMeeting,
            dualMode: configDual, echoGuardOn: configEcho,
            isPaused: paused,
            echoSuppressed: st.echoSuppressed || (echoGuard?.isSuppressed ?? false),
            mixFrames: st.mixFrames, micBuffers: st.micBuffers, systemBuffers: st.systemBuffers,
            voiceProcessingApplied: voiceProcessingApplied,
            voiceProcessingNote: voiceProcessingNote,
            meetingFolder: lastMeetingFolder?.path)
    }
}

// MARK: - 音频回调运行时（音频线程/混音线程使用，不碰主线程状态）

private final class CaptureRuntime: @unchecked Sendable {
    let both: Bool
    let separate: Bool
    let systemOnly: Bool
    let micOnly: Bool
    let meetingOn: Bool
    let echo: EchoGuard?
    let mixer: CaptureMixer?
    let recorder: MeetingRecorder?
    let feed: ((AVAudioPCMBuffer, CaptureSourceTag?) -> Void)?
    let laneSink: ((AVAudioPCMBuffer, CaptureSourceTag) -> Void)?
    let clockMark: (() -> Void)?
    let speechLight: TTSActivityLight?
    let stats: CaptureStats

    private let sysRefConv = PCM16kConverter()
    private let sysRecConv = PCM16kConverter()
    private let micConv = PCM16kConverter()
    private let refCarry = BlockAccumulator(size: EchoGuard.frameFrames)
    private let micCarry = BlockAccumulator(size: EchoGuard.frameFrames)

    // A-P1：RTCAP_ASRDEBUG=YES 时每秒输出一条麦克风输入电平摘要（回调/帧/转换后样本/回声门/静音门控）
    private let debugEnabled: Bool
    private let debugLock = NSLock()
    private var dbgLastAt = Date()
    private var dbgBuffers = 0
    private var dbgInputFrames = 0
    private var dbgSamples = 0
    private var dbgEchoSuppressed = false

    init(both: Bool, separate: Bool, systemOnly: Bool, micOnly: Bool, meetingOn: Bool,
         echo: EchoGuard?, mixer: CaptureMixer?, recorder: MeetingRecorder?,
         feed: ((AVAudioPCMBuffer, CaptureSourceTag?) -> Void)?,
         laneSink: ((AVAudioPCMBuffer, CaptureSourceTag) -> Void)?,
         clockMark: (() -> Void)?, speechLight: TTSActivityLight?, stats: CaptureStats) {
        self.both = both; self.separate = separate; self.systemOnly = systemOnly; self.micOnly = micOnly
        self.meetingOn = meetingOn; self.echo = echo; self.mixer = mixer; self.recorder = recorder
        self.feed = feed; self.laneSink = laneSink; self.clockMark = clockMark
        self.speechLight = speechLight; self.stats = stats
        self.debugEnabled = ProcessInfo.processInfo.environment["RTCAP_ASRDEBUG"] == "YES"
            || UserDefaults.standard.bool(forKey: "RTCAP_ASRDEBUG")
    }

    /// 人声下限（dBFS）：只给 App 级识别存活看门狗判断“采到声音没有”，不参与桥内静音门控。
    private static let watchdogVoiceFloorDbfs = -60.0

    private static func samplesDbfs(_ samples: [Float]) -> Double? {
        guard !samples.isEmpty else { return nil }
        var sum = 0.0
        for v in samples { sum += Double(v) * Double(v) }
        let rms = (sum / Double(samples.count)).squareRoot()
        return 20.0 * log10(max(rms, 1e-9))
    }

    private static func bufferDbfs(_ buffer: AVAudioPCMBuffer) -> Double? {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return nil }
        let channels = max(1, Int(buffer.format.channelCount))
        let interleaved = buffer.format.isInterleaved
        let stride = interleaved ? channels : 1
        // 交错格式（系统 tap 的 AVAudioPCMBuffer 是 interleaved float32）floatChannelData 可能为 nil，
        // 回退读 audioBufferList 的原始 mData，保证内部音频也能被 App 级看门狗判到能量。
        var ptr: UnsafePointer<Float>?
        if let data = buffer.floatChannelData {
            ptr = UnsafePointer(data[0])
        } else {
            let abl = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            if let raw = abl.first?.mData {
                ptr = UnsafePointer(raw.assumingMemoryBound(to: Float.self))
            }
        }
        guard let p = ptr else { return nil }
        var sum = 0.0
        for i in 0..<frames {
            let v = Double(p[i * stride])
            sum += v * v
        }
        let rms = (sum / Double(frames)).squareRoot()
        return 20.0 * log10(max(rms, 1e-9))
    }

    func handleSystem(_ buffer: AVAudioPCMBuffer) {
        clockMark?()
        stats.bumpSystem()
        if let db = Self.bufferDbfs(buffer) {
            stats.noteLevel(db)
            if db > Self.watchdogVoiceFloorDbfs { stats.noteVoice() }
        }
        if both {
            mixer?.ingest(buffer, source: .system)
            if separate { laneSink?(buffer, .system) }
        } else if systemOnly {
            feed?(buffer, nil)
        }
        if echo != nil {
            let samples = sysRefConv.convertToSamples(buffer)
            for block in refCarry.append(samples) { echo?.pushReferenceBlock(block) }
        }
        if systemOnly, meetingOn, let recorder {
            if let b = sysRecConv.convert(buffer) { recorder.append(b) }
        }
    }

    func handleMic(_ buffer: AVAudioPCMBuffer) {
        stats.bumpMic()
        let frames = Int(buffer.frameLength)
        let samples = micConv.convertToSamples(buffer)
        guard !samples.isEmpty else { return }
        if let db = Self.samplesDbfs(samples) {
            stats.noteLevel(db)
            if db > Self.watchdogVoiceFloorDbfs { stats.noteVoice() }
        }
        recordDebug(frames: frames, samples: samples.count)
        var out: [Float] = []
        var anySuppressed = false
        if let echo {
            for block in micCarry.append(samples) {
                let active = speechLight?.isSpeaking ?? false
                let r = echo.process(mic: block, isTTSActive: active)
                out.append(contentsOf: r.samples)
                if r.suppressed { anySuppressed = true }
            }
            guard !out.isEmpty else { return }
        } else {
            out = samples
        }
        routeMic(out, anySuppressed: anySuppressed)
    }

    /// 停止收尾（A-P0-2.4）：把 micCarry 里不足 20ms 的尾帧也过回声门并送入识别/混音/会议录音。
    func flush() {
        guard let echo else {
            let rest = micCarry.flushRemainder()
            if !rest.isEmpty { routeMic(rest, anySuppressed: false) }
            return
        }
        let rest = micCarry.flushRemainder()
        guard !rest.isEmpty else { return }
        let active = speechLight?.isSpeaking ?? false
        let r = echo.process(mic: rest, isTTSActive: active)
        routeMic(r.samples, anySuppressed: r.suppressed)
        if debugEnabled {
            Log.write("capture-debug: mic 收尾 flush 残帧 \(rest.count) 样本")
        }
    }

    private func routeMic(_ out: [Float], anySuppressed: Bool) {
        guard !out.isEmpty else { return }
        if echo != nil {
            stats.setEchoSuppressed(anySuppressed || (echo?.isSuppressed ?? false))
        }
        guard let buf = PCM16kConverter.buffer(samples: out) else { return }
        if both {
            mixer?.ingest(buf, source: .mic)
            if separate { laneSink?(buf, .mic) }
        } else if micOnly {
            feed?(buf, nil)
            if meetingOn { recorder?.append(buf) }
        }
    }

    private func recordDebug(frames: Int, samples: Int) {
        guard debugEnabled else { return }
        debugLock.lock()
        dbgBuffers += 1
        dbgInputFrames += frames
        dbgSamples += samples
        let now = Date()
        let elapsed = now.timeIntervalSince(dbgLastAt)
        guard elapsed >= 1.0 else { debugLock.unlock(); return }
        let b = dbgBuffers, f = dbgInputFrames, s = dbgSamples
        dbgBuffers = 0; dbgInputFrames = 0; dbgSamples = 0
        dbgLastAt = now
        debugLock.unlock()
        let echoOn = echo != nil
        let suppressed = echo?.isSuppressed ?? false
        let tts = speechLight?.isSpeaking ?? false
        // 静音门控在 Python 桥内执行（LocalASR 透传 --debug-levels，桥以 `[asr-debug]` 输出 RMS/门槛）；
        // 这里在 Swift 侧落一条每秒输入摘要，和桥侧电平日志对照。
        Log.write(String(format: "capture-debug: mic 1s 摘要 回调=%d 输入帧=%d 转换后样本=%d 回声门=%@ 压低=%@ TTS窗口=%@ 静音门控=桥侧(%@)",
                         b, f, s, echoOn ? "开" : "关", suppressed ? "yes" : "no", tts ? "yes" : "no",
                         echoOn ? "参见 asr-debug" : "无回声门直通"))
    }
}

/// 线程安全采集统计（音频线程写、主线程/探针读）。
final class CaptureStats: @unchecked Sendable {
    struct Snapshot {
        var systemBuffers: Int
        var micBuffers: Int
        var mixFrames: Int
        var echoSuppressed: Bool
        var lastVoiceUptime: TimeInterval
        var inputLevel: Float
        var lastLevelUptime: TimeInterval
    }
    private let lock = NSLock()
    private var sys = 0, mic = 0, mix = 0, echo = false
    private var lastVoice: TimeInterval = -1
    private var inputLevel: Float = 0
    private var lastLevelUptime: TimeInterval = -1
    var onEchoChange: ((Bool) -> Void)?

    func bumpSystem() { lock.lock(); sys += 1; lock.unlock() }
    func bumpMic() { lock.lock(); mic += 1; lock.unlock() }
    func addMixFrames(_ n: Int) { lock.lock(); mix += n; lock.unlock() }
    func noteVoice(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.lock()
        if uptime > lastVoice { lastVoice = uptime }
        lock.unlock()
    }
    /// P2-6：输入电平条用；dBFS -60…0 归一化到 0…1（低于 -60 记 0），0.5s 无新回调由快照归零。
    func noteLevel(_ db: Double, at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let clamped = max(0.0, min(1.0, (db + 60.0) / 60.0))
        lock.lock()
        inputLevel = Float(clamped)
        if uptime > lastLevelUptime { lastLevelUptime = uptime }
        lock.unlock()
    }
    func reset() {
        lock.lock()
        sys = 0; mic = 0; mix = 0; echo = false; lastVoice = -1; inputLevel = 0; lastLevelUptime = -1
        lock.unlock()
    }

    func setEchoSuppressed(_ value: Bool) {
        lock.lock()
        let changed = (echo != value)
        let callback = onEchoChange
        echo = value
        lock.unlock()
        if changed { callback?(value) }
    }

    func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        return Snapshot(systemBuffers: sys, micBuffers: mic, mixFrames: mix, echoSuppressed: echo,
                        lastVoiceUptime: lastVoice, inputLevel: inputLevel, lastLevelUptime: lastLevelUptime)
    }
}

/// 按固定块长累积样本；仅在单一音频回调线程使用。
final class BlockAccumulator: @unchecked Sendable {
    private let size: Int
    private var buf: [Float] = []
    init(size: Int) { self.size = max(1, size) }
    func append(_ samples: [Float]) -> [[Float]] {
        buf.append(contentsOf: samples)
        var out: [[Float]] = []
        while buf.count >= size {
            out.append(Array(buf.prefix(size)))
            buf.removeFirst(size)
        }
        return out
    }

    /// 收尾：取出不足一块的残留样本并清空（供 stop flush，会议 WAV 尾帧不丢）。
    func flushRemainder() -> [Float] {
        let rest = buf
        buf.removeAll()
        return rest
    }
}