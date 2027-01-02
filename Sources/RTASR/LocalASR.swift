import AVFoundation
import Darwin
import Foundation
import RTCore
import RTModel

// MARK: - 识别后端统一接口

/// 识别侧的公共接口。系统 `StreamTranscriber`（RTCore，未改动）与本地桥
/// `LocalASRBackend` 都实现它，AppModel 只认这个协议。
public protocol ASRBackend: AnyObject {
    func prepare() async throws
    func ingest(_ buffer: AVAudioPCMBuffer)
    func finish()
    /// App 级识别存活看门狗（P0-3）：让桥立即重同步断句/恢复喂块；非本地桥默认空实现。
    func requestResync()
}

public extension ASRBackend {
    func requestResync() {}
}

/// 系统识别直接复用：签名本来就一致，不改 RTCore 一行。
extension StreamTranscriber: ASRBackend {}

// MARK: - App 侧识别事件
//
// RTCore 的 `StreamTranscriber.Transcription` 没有 public init（核心库不动），
// 所以 App 侧用自己的一套事件类型；系统识别的事件在 makeTranscriber 里转一下。

public struct ASRResult: Sendable {
    public let text: String
    public let rangeStart: Double
    public let rangeEnd: Double
    public let finalizationTime: Double
    public let asrLatency: Double
    public let isSettled: Bool
    /// HV-32：桥透传的话语实例元数据；系统识别/旧探针为 nil。
    public let utterance: UtteranceMeta?

    public init(text: String, rangeStart: Double, rangeEnd: Double, finalizationTime: Double,
         asrLatency: Double, isSettled: Bool, utterance: UtteranceMeta? = nil) {
        self.text = text
        self.rangeStart = rangeStart
        self.rangeEnd = rangeEnd
        self.finalizationTime = finalizationTime
        self.asrLatency = asrLatency
        self.isSettled = isSettled
        self.utterance = utterance
    }

    public init(_ t: StreamTranscriber.Transcription) {
        self.init(text: t.text, rangeStart: t.rangeStart, rangeEnd: t.rangeEnd,
                  finalizationTime: t.finalizationTime, asrLatency: t.asrLatency,
                  isSettled: t.isSettled, utterance: nil)
    }
}

public enum ASREvent: Sendable {
    case result(ASRResult)
    case failure(String)
    case log(String)

    public init(_ e: StreamTranscriber.Event) {
        switch e {
        case .result(let t): self = .result(ASRResult(t))
        case .failure(let s): self = .failure(s)
        case .log(let s): self = .log(s)
        }
    }
}

/// B2 桥端前瞻健康信号：在最终识别结果返回前报告“解码超出块预算”或“队列丢块”，
/// 供自动兜底与复核压力控制使用，不再只依赖结果返回后的滞后延迟。
public struct ASRHealthEvent: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case decodeSlow = "decode_slow"
        case queueDrop = "queue_drop"
    }
    public let kind: Kind
    public let decodeMs: Double
    public let budgetMs: Double
    public let consecutive: Int
    public let droppedMs: Int
    public let source: String
    public let streamEpoch: Int

    public init(kind: Kind, decodeMs: Double = 0, budgetMs: Double = 0, consecutive: Int = 0,
                droppedMs: Int = 0, source: String = "", streamEpoch: Int = 0) {
        self.kind = kind
        self.decodeMs = decodeMs
        self.budgetMs = budgetMs
        self.consecutive = consecutive
        self.droppedMs = droppedMs
        self.source = source
        self.streamEpoch = streamEpoch
    }
}

/// 音频线程与主线程之间的后端引用盒。
/// tap 回调（实时线程）只认它调 `ingest`；主线程切后端时只换里面的引用，不打断采集。
public final class ASRFeed: @unchecked Sendable {
    public init() {}
    private let lock = NSLock()
    private var backend: ASRBackend?

    public func set(_ b: ASRBackend?) {
        lock.lock(); backend = b; lock.unlock()
    }

    public func ingest(_ buffer: AVAudioPCMBuffer) {
        lock.lock(); let b = backend; lock.unlock()
        b?.ingest(buffer)
    }
}

extension LocalASRBackend.Kind {
    /// 从路由计划映射到本地后端类型（.none 与 .fallback(.system) 返回 nil）。
    public init?(_ plan: ASRPlan) {
        switch plan {
        case .transformer(let m): self = .transformer(m)
        case .fallback(let m):
            guard m != .system else { return nil }   // 系统识别走 StreamTranscriber，不起子进程
            self = .fallback(m)
        case .none: return nil
        }
    }
}

// MARK: - 本地识别后端（Python 子进程桥）

/// 本地 ASR 后端：起一个 `asr_bridge.py` 子进程，把 16k 单声道 float32 PCM 写进它的 stdin，
/// 从 stdout 读 JSON 行（ready / partial / final / error）。
///
/// 延迟口径：`lag = 收到结果时的墙钟 − (第一块缓冲的墙钟 + audio_t)`，
/// 即「音频已经播到 audio_t 秒，可结果现在才到」——大于 0 说明解码落后于实时。
public final class LocalASRBackend: ASRBackend, @unchecked Sendable {

    public enum Kind {
        case transformer(ASRTransformerModel)
        case fallback(ASRFallbackModel)

        public var backend: String {
            switch self {
            case .transformer: return "qwen3"
            case .fallback(let m):
                switch m {
                case .senseVoice: return "sensevoice"
                case .zipformer: return "zipformer"
                case .system: return ""     // 不会走到（init? 已拦）
                }
            }
        }

        public var modelDirName: String {
            switch self {
            case .transformer(let m): return m.dirName
            case .fallback(let m): return m.dirName
            }
        }

        public var label: String {
            switch self {
            case .transformer(let m): return m.label
            case .fallback(let m): return m.label
            }
        }
    }

    public enum LocalASRError: Error, CustomStringConvertible {
        case missingRuntime(String)
        case missingModel(String)
        case startFailed(String)
        case modelLoadFailed(String)
        case exited(Int32)

        public var description: String {
            switch self {
            case .missingRuntime(let s): return "本地识别运行时缺失：\(s)"
            case .missingModel(let s): return "本地识别模型缺失：\(s)"
            case .startFailed(let s): return "本地识别启动失败：\(s)"
            case .modelLoadFailed(let s): return "本地识别模型加载失败：\(s)"
            case .exited(let c): return "本地识别进程提前退出（code \(c)）"
            }
        }
    }

    /// 可替换的桥运行时（单测/Debug 注入；生产为 nil，走 RuntimePaths）。
    public struct RuntimeOverride {
        public let python: URL
        public let bridge: URL
        public let modelDir: URL
        public init(python: URL, bridge: URL, modelDir: URL) {
            self.python = python
            self.bridge = bridge
            self.modelDir = modelDir
        }
    }
    public let runtimeOverride: RuntimeOverride?

    public let kind: Kind
    public let locale: String
    /// 采集时间轴的 0 点（第一个系统音频缓冲到达的时刻）。用来把本地音频时间换算回 App 的时间轴。
    public let clockStart: AudioClockStart?
    /// 根因修复：桥进程的 stream_epoch 是进程内计数（每次启动从 0 开始），自动兜底切到另一个
    /// 识别后端/重启桥时会生成与原进程相同的 epoch0#seqN，导致 UtteranceKey 与已提交历史碰撞、
    /// 第二轮字幕被准入层以 markedInstance 拒收。每个 LocalASRBackend 实例分配独立 epoch 命名空间。
    public let streamEpochBase: Int
    private static let epochBaseLock = NSLock()
    private static var epochBaseCounter = 0
    public static func allocateStreamEpochBase() -> Int {
        epochBaseLock.lock(); defer { epochBaseLock.unlock() }
        epochBaseCounter += 1
        return epochBaseCounter * 1_000_000
    }
    public let onEvent: (ASREvent) -> Void
    /// 每个结果 event 的实测滞后（毫秒），自动兜底状态机用。
    public let onLatency: (Double) -> Void
    /// B2 前瞻健康信号（可选；老单测/探针不传时忽略）。
    public let onHealth: ((ASRHealthEvent) -> Void)?

    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()

    private let lock = NSLock()
    private var readyContinuation: CheckedContinuation<Void, Error>?
    private var readyResult: Result<Void, Error>?
    private var stdoutBuffer = Data()
    private var stderrText = ""
    private var pending: [AVAudioPCMBuffer] = []
    /// 根因修复：待写管道缓冲硬上限（约 1.6–3.2s，取决于采集回调块长）；
    /// 溢出块不再静默消失：估算其 16k 输出样本数，drain 时先发显式 gap 帧给桥端。
    private static let maxPendingBuffers = 16
    private var droppedPendingBuffers = 0
    private var droppedPendingSamples: UInt64 = 0
    private var framedWriter = FramedAudioWriter()
    private var firstBufferAt: Date?
    // Consumed by the serial bridge reader, in global input audio time.
    private var lastProgressTime = 0.0
    private var gap: Double = 0
    private var lastCut: Double = 0
    private var converter: AVAudioConverter?
    private var finished = false
    private var inputClosed = false

    private let writerQueue = DispatchQueue(label: "rtcap.localasr.writer", qos: .userInitiated)
    private var dbgBlocks = 0
    private var dbgBytes = 0
    private var dbgConverterLogged = false

    /// 调试日志：RTCAP_ASRDEBUG=YES 时才写（排查「识别没出结果」用，平时不吵）
    private func dbg(_ s: String) {
        if UserDefaults.standard.bool(forKey: "RTCAP_ASRDEBUG") {
            Log.write("localasr[\(kind.backend)]: " + s)
        }
    }
    private let outFormat: AVAudioFormat = {
        guard let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                    channels: 1, interleaved: false) else {
            fatalError("无法创建 16kHz 单声道 float32 音频格式")
        }
        return f
    }()

    public init(kind: Kind,
         locale: String,
         clockStart: AudioClockStart?,
         streamEpochBase: Int? = nil,
         runtimeOverride: RuntimeOverride? = nil,
         onEvent: @escaping (ASREvent) -> Void,
         onLatency: @escaping (Double) -> Void,
         onHealth: ((ASRHealthEvent) -> Void)? = nil) {
        self.kind = kind
        self.locale = locale
        self.clockStart = clockStart
        self.runtimeOverride = runtimeOverride
        self.streamEpochBase = streamEpochBase ?? Self.allocateStreamEpochBase()
        self.onEvent = onEvent
        self.onLatency = onLatency
        self.onHealth = onHealth
    }

    /// 领域热词/专名（可选）：RTCAP_ASR_CONTEXT（环境变量，最多 200 字），桥以 --context 传给 Qwen3-ASR。
    public static func configuredContext() -> String {
        let raw = ProcessInfo.processInfo.environment["RTCAP_ASR_CONTEXT"] ?? ""
        return String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
    }

    /// 是否使用自动语言（显式 RTCAP_ASR_LANG=auto 或 RTCAP_ASR_MIXED=1）：混合语料不强制单语 --lang。
    public static func usesAutoLanguage(locale: String) -> Bool {
        let env = ProcessInfo.processInfo.environment
        let lang = (env["RTCAP_ASR_LANG"] ?? "").lowercased()
        if lang == "auto" { return true }
        return env["RTCAP_ASR_MIXED"] == "1" && RuntimePaths.qwenLanguage(for: locale) != nil
    }

    /// 纯函数构造桥参数（可测试）：固定 0.2s 分块；Qwen3 支持 --context；混合/auto 策略时不传单语 --lang。
    public static func bridgeArguments(kind: Kind, modelDir: String, bridgePath: String,
                                       locale: String, vadPath: String?,
                                       context: String, debugLevels: Bool,
                                       autoLanguage: Bool? = nil) -> [String] {
        var args: [String] = [bridgePath, "--backend", kind.backend, "--model-dir", modelDir, "--threads", "6"]
        let useAuto = autoLanguage ?? usesAutoLanguage(locale: locale)
        switch kind {
        case .transformer(let m):
            args += ["--chunk-sec", String(m.chunkSec),
                     "--max-audio-queue-sec", String(m.maxAudioQueueSec)]
            if !useAuto, let lang = RuntimePaths.qwenLanguage(for: locale) { args += ["--lang", lang] }
            if let vadPath, FileManager.default.fileExists(atPath: vadPath) { args += ["--vad", vadPath] }
            let clean = String(context.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
            if !clean.isEmpty { args += ["--context", clean] }
        case .fallback(let m):
            if m == .senseVoice {
                args += ["--lang", useAuto ? "auto" : RuntimePaths.senseVoiceLanguage(for: locale)]
                if let vadPath { args += ["--vad", vadPath] }
            }
        }
        args += ["--framed-stdin"]
        if debugLevels { args += ["--debug-levels"] }
        return args
    }

    // MARK: prepare

    public func prepare() async throws {
        let python: URL
        let bridge: URL
        let modelDir: URL
        if let ov = runtimeOverride {
            python = ov.python; bridge = ov.bridge; modelDir = ov.modelDir
        } else {
            guard let p = RuntimePaths.pythonURL else {
                throw LocalASRError.missingRuntime("找不到 Python（默认 ~/LocalEngines/asr-test/venv/bin/python）")
            }
            guard let b = RuntimePaths.bridgeURL else {
                throw LocalASRError.missingRuntime("找不到 asr_bridge.py")
            }
            guard let m = RuntimePaths.speechModelDirectory(named: kind.modelDirName) else {
                throw LocalASRError.missingModel("识别模型 \(kind.modelDirName) 未安装（请在模型管理安装对应模型包）")
            }
            python = p; bridge = b; modelDir = m
        }
        guard FileManager.default.fileExists(atPath: modelDir.path) else {
            throw LocalASRError.missingModel(modelDir.path)
        }

        var args = Self.bridgeArguments(kind: kind, modelDir: modelDir.path, bridgePath: bridge.path,
                                        locale: locale,
                                        vadPath: RuntimePaths.sharedVADFileURL()?.path,
                                        context: Self.configuredContext(),
                                        debugLevels: UserDefaults.standard.bool(forKey: "RTCAP_ASRDEBUG")
                                            || ProcessInfo.processInfo.environment["RTCAP_ASRDEBUG"] == "YES")
        process.executableURL = python
        process.arguments = args
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            self?.consumeStdout(d)
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            guard let self else { return }
            let s = String(data: d, encoding: .utf8) ?? ""
            self.lock.lock(); self.stderrText += s; self.lock.unlock()
        }
        process.terminationHandler = { [weak self] p in
            self?.handleExit(code: p.terminationStatus)
        }

        do { try process.run() } catch {
            throw LocalASRError.startFailed("\(error)")
        }
        // 写端设置 SO_NOSIGPIPE：桥进程退出/被关之后 drain() 再写只抛 EPIPE（catch 得到），
        // 不会让整个 App 收到 SIGPIPE 直接退出。2026-12-27 实测：auto_fallback 自动切
        // 识别后端（Qwen3-ASR → SenseVoice）后 App 以 SIGPIPE 退出，就是这里没设防。
        let nosig: Int32 = 1
        _ = fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, nosig)

        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            lock.lock()
            if let r = readyResult { lock.unlock(); c.resume(with: r); return }
            readyContinuation = c
            lock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + 90) { [weak self] in
                self?.failReady(LocalASRError.modelLoadFailed("等待模型加载超时（90s）—— 首次运行若系统弹窗询问是否允许「实时翻译」访问「桌面」文件夹，请点「允许」后重新开始"))
            }
        }
    }

    private func completeReady(_ r: Result<Void, Error>) {
        lock.lock()
        readyResult = r
        let c = readyContinuation
        readyContinuation = nil
        lock.unlock()
        c?.resume(with: r)
    }

    private func failReady(_ e: Error) {
        lock.lock()
        guard readyResult == nil else { lock.unlock(); return }
        readyResult = .failure(e)
        let c = readyContinuation
        readyContinuation = nil
        lock.unlock()
        c?.resume(throwing: e)
    }

    private func handleExit(code: Int32) {
        lock.lock()
        let hadReady = readyResult
        let err = stderrText
        let wasFinished = finished
        lock.unlock()
        if hadReady == nil {
            failReady(LocalASRError.exited(code))
        } else if !wasFinished {
            onEvent(.failure(LocalASRError.exited(code).description
                + (err.isEmpty ? "" : "：\(err.suffix(200))")))
        }
    }

    // MARK: stdout 解析

    private func consumeStdout(_ data: Data) {
        lock.lock()
        stdoutBuffer.append(data)
        var lines: [String] = []
        while let nl = stdoutBuffer.firstIndex(of: 0x0A) {
            let lineData = stdoutBuffer.subdata(in: stdoutBuffer.startIndex..<nl)
            stdoutBuffer.removeSubrange(stdoutBuffer.startIndex...nl)
            if let s = String(data: lineData, encoding: .utf8), !s.isEmpty { lines.append(s) }
        }
        lock.unlock()
        for line in lines { handle(line: line) }
    }

    private func handle(line: String) {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let type = obj["type"] as? String else { return }
        switch type {
        case "ready":
            let ms = obj["load_ms"] as? Double ?? 0
            onEvent(.log(String(format: "本地识别就绪 %@ 加载 %.0fms", kind.label, ms)))
            completeReady(.success(()))
        case "error":
            let msg = obj["message"] as? String ?? "unknown"
            if readyResult == nil {
                failReady(LocalASRError.modelLoadFailed(msg))
            } else {
                onEvent(.failure("本地识别错误：\(msg)"))
            }
        case "log":
            // 2026-12-28：桥的诊断日志（silence:/cutter:/level:）以前直接落空，静音门控有没有吞音频完全看不见。
            let msg = obj["message"] as? String ?? ""
            if !msg.isEmpty {
                dbg("桥: \(msg)")
                onEvent(.log("桥: \(msg)"))
            }
        case "gap":
            // 桥端显式缺口：已定稿旧 epoch 并重置流式上下文；App 侧只记录，后续事件时间戳自动跳过缺口。
            let ms = obj["dropped_ms"] as? Int ?? 0
            let src = obj["source"] as? String ?? "unknown"
            let oldE = obj["stream_epoch"] as? Int ?? 0
            let newE = obj["new_stream_epoch"] as? Int ?? 0
            let msg = String(format: "音频丢块跳过 %.2fs（来源 %@，epoch %d→%d），已重置识别上下文", Double(ms) / 1000.0, src, oldE, newE)
            dbg(msg)
            onEvent(.log("桥: " + msg))
        case "decode_progress":
            guard let frontier = obj["processed_t"] as? Double, frontier.isFinite,
                  frontier > lastProgressTime else { return }
            lastProgressTime = frontier
            lock.lock()
            let started = firstBufferAt
            lock.unlock()
            if let started {
                onLatency(max(0, Date().timeIntervalSince(started) - frontier) * 1000)
            }
        case "health":
            guard let rawKind = obj["kind"] as? String,
                  let kind = ASRHealthEvent.Kind(rawValue: rawKind) else { return }
            let health = ASRHealthEvent(
                kind: kind,
                decodeMs: obj["decode_ms"] as? Double ?? 0,
                budgetMs: obj["budget_ms"] as? Double ?? 0,
                consecutive: obj["consecutive"] as? Int ?? 0,
                droppedMs: obj["dropped_ms"] as? Int ?? 0,
                source: obj["source"] as? String ?? "",
                streamEpoch: obj["stream_epoch"] as? Int ?? 0)
            dbg("health: \(rawKind) decode=\(health.decodeMs)ms budget=\(health.budgetMs)ms dropped=\(health.droppedMs)ms")
            onHealth?(health)
        case "partial", "final":
            dbg("← \(line.prefix(140))")
            guard let text = obj["text"] as? String, !text.isEmpty else { return }
            let audioT = obj["audio_t"] as? Double ?? 0
            let now = Date()
            lock.lock()
            let first = firstBufferAt
            let g = gap
            lock.unlock()
            guard let first else { return }
            let lag = max(0, now.timeIntervalSince(first) - audioT)
            let meta: UtteranceMeta?
            if obj["stream_epoch"] != nil || obj["seq"] != nil || obj["audio_start_ms"] != nil {
                let stateRaw = obj["state"] as? String ?? (type == "final" ? "stable_final" : "provisional")
                meta = UtteranceMeta(
                    streamEpoch: obj["stream_epoch"] as? Int ?? 0,
                    seq: obj["seq"] as? Int ?? 0,
                    audioStartMs: obj["audio_start_ms"] as? Int ?? 0,
                    audioEndMs: obj["audio_end_ms"] as? Int ?? Int(audioT * 1000),
                    isReplayCandidate: obj["is_replay_candidate"] as? Bool ?? false,
                    revision: obj["revision"] as? Int ?? 0,
                    sentenceState: SentenceState(rawValue: stateRaw) ?? (type == "final" ? .stableFinal : .provisional),
                    boundaryReason: obj["boundary_reason"] as? String ?? "",
                    decodeId: obj["decode_id"] as? Int ?? 0,
                    stableText: obj["stable_text"] as? String,
                    voicedMs: obj["voiced_ms"] as? Int ?? -1,
                    speechProbability: obj["speech_probability"] as? Double ?? -1.0,
                    epochBaseMs: obj["epoch_base_ms"] as? Int ?? 0,
                    tailComplete: obj["tail_complete"] as? Bool ?? true,
                    decodeMs: obj["decode_ms"] as? Double ?? 0,
                    turnPrefix: obj["turn_prefix"] as? String).addingStreamEpochBase(self.streamEpochBase)
            } else {
                meta = nil
            }
            // R2-4：ASR 终态词尾不完整（如 "kidding m"）的事件不进入 App 链路/历史，等待桥端补齐。
            if type == "final", let meta, !meta.tailComplete {
                dbg("丢弃词尾不完整的 final 事件：\(text.prefix(40))")
                return
            }
            // HV-33：句子音频区间取桥端真实 epoch 音频时钟（audio_start_ms/end_ms），不再共用全局 audio_t。
            // P1-3：epoch 本地毫秒必须加 epoch_base_ms 还原为全局音频时间；reset 后区间与延迟保持单调。
            let rangeEnd: Double
            let rangeStart: Double
            if let meta, meta.audioEndMs > 0 || meta.audioStartMs > 0 {
                let global = LatencyClock.globalRangeMs(epochBaseMs: meta.epochBaseMs,
                                                        audioStartMs: meta.audioStartMs,
                                                        audioEndMs: meta.audioEndMs)
                rangeStart = g + Double(global.start) / 1000.0
                rangeEnd = max(rangeStart, g + Double(global.end) / 1000.0)
            } else {
                rangeStart = lastCut
                rangeEnd = g + audioT
            }
            let t = ASRResult(
                text: text,
                rangeStart: rangeStart,
                rangeEnd: rangeEnd,
                finalizationTime: rangeEnd + lag,
                asrLatency: lag,
                isSettled: type == "final",
                utterance: meta)
            if type == "final" { lastCut = rangeEnd }
            if obj["separate_progress"] as? Bool != true { onLatency(lag * 1000) }
            onEvent(.result(t))
        default:
            break
        }
    }

    // MARK: 音频输入

    /// 估算输入缓冲重采样到 16k 后的输出样本数（用于 pending 丢弃时给桥端 gap 帧计数）。
    static func outputSampleEstimate(for buffer: AVAudioPCMBuffer) -> UInt64 {
        let sr = buffer.format.sampleRate > 0 ? buffer.format.sampleRate : 16_000
        let n = Double(buffer.frameLength) * 16_000.0 / sr
        return UInt64(max(1, n.rounded()))
    }

    public func ingest(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        if finished { lock.unlock(); return }
        let isFirst = firstBufferAt == nil
        if isFirst {
            firstBufferAt = Date()
            if let c = clockStart?.date { gap = max(0, Date().timeIntervalSince(c)) }
        }
        pending.append(buffer)
        if pending.count > Self.maxPendingBuffers {
            let drop = pending.count - Self.maxPendingBuffers
            let removed = Array(pending.prefix(drop))
            pending.removeFirst(drop)
            droppedPendingBuffers += drop
            droppedPendingSamples &+= removed.reduce(UInt64(0)) { $0 + Self.outputSampleEstimate(for: $1) }
            if droppedPendingBuffers == drop || droppedPendingBuffers % 32 < drop {
                Log.write("localasr[\(kind.backend)]: 音频待写积压超限，丢弃最旧 \(drop) 块（累计 \(droppedPendingBuffers)，累计 \(droppedPendingSamples) 样本，将通知桥端 gap）")
            }
        }
        lock.unlock()
        if isFirst {
            dbg("首块缓冲 frames=\(buffer.frameLength) sr=\(buffer.format.sampleRate)"
                + " ch=\(buffer.format.channelCount) interleaved=\(buffer.format.isInterleaved)")
        }
        writerQueue.async { [weak self] in self?.drain() }
    }

    private func drain() {
        lock.lock()
        if inputClosed { pending.removeAll(); droppedPendingSamples = 0; lock.unlock(); return }
        let items = pending
        pending.removeAll()
        let pendingGap = droppedPendingSamples
        droppedPendingSamples = 0
        lock.unlock()
        if pendingGap > 0 {
            framedWriter.recordDropped(samples: pendingGap)
            Log.write("localasr[\(kind.backend)]: 向桥端显式发送 gap \(String(format: "%.2f", Double(pendingGap) / 16000.0))s（\(pendingGap) 样本）")
        }
        for b in items {
            guard let data = convert(b) else { continue }
            let frames = framedWriter.nextFrames(pcm: data)
            do {
                for frame in frames {
                    try stdinPipe.fileHandleForWriting.write(contentsOf: frame)
                }
                dbgBlocks += 1
                dbgBytes += data.count
                if dbgBlocks % 25 == 0 {
                    dbg("已写入 \(dbgBlocks) 块 / \(dbgBytes / 4) 采样（\(String(format: "%.1f", Double(dbgBytes / 4) / 16000))s）")
                }
            } catch {
                onEvent(.failure("本地识别写入失败：\(error)"))
                break
            }
        }
    }

    /// 系统音频（48k 浮点等）→ 16k 单声道 float32。
    private func convert(_ input: AVAudioPCMBuffer) -> Data? {
        if converter == nil { converter = AVAudioConverter(from: input.format, to: outFormat) }
        guard let conv = converter else {
            if !dbgConverterLogged {
                dbgConverterLogged = true
                dbg("AVAudioConverter 创建失败：\(input.format) → \(outFormat)")
            }
            return nil
        }
        let ratio = 16000.0 / input.format.sampleRate
        let cap = AVAudioFrameCount(max(1, Int(Double(input.frameLength) * ratio) + 128))
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { return nil }
        var err: NSError?
        var used = false
        let st = conv.convert(to: out, error: &err) { _, status in
            if used { status.pointee = .noDataNow; return nil }
            used = true
            status.pointee = .haveData
            return input
        }
        if st == .error || err != nil { return nil }
        guard out.frameLength > 0, let p = out.floatChannelData?[0] else { return nil }
        return Data(bytes: p, count: Int(out.frameLength) * MemoryLayout<Float>.size)
    }

    // MARK: 看门狗 resync（P0-3）

    /// App 级看门狗第一步：向桥进程发 SIGUSR1（Python 侧 signal handler 置 resync 标志，
    /// 主循环每 0.2s 检查一次：立即 force_resync + 绕过静音门控强制喂 1 秒）。
    public func requestResync() {
        lock.lock()
        let running = !finished && process.isRunning
        lock.unlock()
        guard running else { return }
        dbg("→ requestResync 发送 SIGUSR1")
        _ = kill(process.processIdentifier, SIGUSR1)
    }

    /// 看门狗重启识别桥时立即结束旧进程（finish 已置 finished，handleExit 不再误报/触发自动重启）。
    /// 若旧桥卡在同步 MLX decode 中，SIGTERM 可能迟迟不被处理：1s 后补 SIGKILL，保证资源及时释放。
    public func forceTerminate() {
        finish()
        let p = process
        guard p.isRunning else { return }
        let pid = p.processIdentifier
        p.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) {
            if p.isRunning { kill(pid, SIGKILL) }
        }
    }

    // MARK: 收尾

    /// 收尾：先让 writerQueue 把已 ingest 的尾巴 PCM 全部写进桥，再关 stdin；
    /// **保留 stdout readabilityHandler 直到桥把 EOF 的 final/done 写完退出**。
    /// 根因修复（2026-12-30）：以前这里一进来就把 stdout handler 清空，桥收到 EOF 后
    /// 解出的尾音 final 事件没人消费，auto_fallback 切后端时最后一小段话只剩预览、进不了历史。
    public func finish() {
        finish(terminateAfter: 6)
    }

    /// 关闭输入触发桥端 flush final。`terminateAfter` 是关闭输入后等待 final 的兜底强杀时间：
    /// 正常会话保持 6s；离线测速需要给 1.7B 等较慢模型留足解码时间，避免误杀。
    public func finish(terminateAfter: TimeInterval) {
        lock.lock()
        if finished { lock.unlock(); return }
        finished = true
        lock.unlock()
        writerQueue.async { [weak self] in
            guard let self else { return }
            self.drain() // 把关闭前已经 ingest 的尾巴块写完（drain 只看 inputClosed，不看 finished）
            self.lock.lock()
            self.inputClosed = true
            self.lock.unlock()
            try? self.stdinPipe.fileHandleForWriting.close()
        }
        let p = process
        DispatchQueue.global().asyncAfter(deadline: .now() + terminateAfter) { [weak self] in
            guard let self, p.isRunning else { return }
            p.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [weak self] in
                if p.isRunning { kill(p.processIdentifier, SIGKILL) }
                // 进程彻底结束后再摘下 handler，EOF 之前不再提前丢 final。
                self?.stdoutPipe.fileHandleForReading.readabilityHandler = nil
                self?.stderrPipe.fileHandleForReading.readabilityHandler = nil
            }
        }
    }

    deinit {
        if process.isRunning { process.terminate() }
    }
}