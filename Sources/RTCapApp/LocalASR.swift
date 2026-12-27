import AVFoundation
import Foundation
import RTCore

// MARK: - 识别后端统一接口

/// 识别侧的公共接口。系统 `StreamTranscriber`（RTCore，未改动）与本地桥
/// `LocalASRBackend` 都实现它，AppModel 只认这个协议。
protocol ASRBackend: AnyObject {
    func prepare() async throws
    func ingest(_ buffer: AVAudioPCMBuffer)
    func finish()
}

/// 系统识别直接复用：签名本来就一致，不改 RTCore 一行。
extension StreamTranscriber: ASRBackend {}

// MARK: - App 侧识别事件
//
// RTCore 的 `StreamTranscriber.Transcription` 没有 public init（核心库不动），
// 所以 App 侧用自己的一套事件类型；系统识别的事件在 makeTranscriber 里转一下。

struct ASRResult: Sendable {
    let text: String
    let rangeStart: Double
    let rangeEnd: Double
    let finalizationTime: Double
    let asrLatency: Double
    let isSettled: Bool

    init(text: String, rangeStart: Double, rangeEnd: Double, finalizationTime: Double,
         asrLatency: Double, isSettled: Bool) {
        self.text = text
        self.rangeStart = rangeStart
        self.rangeEnd = rangeEnd
        self.finalizationTime = finalizationTime
        self.asrLatency = asrLatency
        self.isSettled = isSettled
    }

    init(_ t: StreamTranscriber.Transcription) {
        self.init(text: t.text, rangeStart: t.rangeStart, rangeEnd: t.rangeEnd,
                  finalizationTime: t.finalizationTime, asrLatency: t.asrLatency,
                  isSettled: t.isSettled)
    }
}

enum ASREvent: Sendable {
    case result(ASRResult)
    case failure(String)
    case log(String)

    init(_ e: StreamTranscriber.Event) {
        switch e {
        case .result(let t): self = .result(ASRResult(t))
        case .failure(let s): self = .failure(s)
        case .log(let s): self = .log(s)
        }
    }
}

/// 音频线程与主线程之间的后端引用盒。
/// tap 回调（实时线程）只认它调 `ingest`；主线程切后端时只换里面的引用，不打断采集。
final class ASRFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var backend: ASRBackend?

    func set(_ b: ASRBackend?) {
        lock.lock(); backend = b; lock.unlock()
    }

    func ingest(_ buffer: AVAudioPCMBuffer) {
        lock.lock(); let b = backend; lock.unlock()
        b?.ingest(buffer)
    }
}

extension LocalASRBackend.Kind {
    /// 从路由计划映射到本地后端类型（.none 与 .fallback(.system) 返回 nil）。
    init?(_ plan: ASRPlan) {
        switch plan {
        case .transformer(let m): self = .transformer(m)
        case .fallback(let m):
            guard m != .system else { return nil }   // 系统识别走 StreamTranscriber，不起子进程
            self = .fallback(m)
        case .none: return nil
        }
    }
}

// MARK: - 路径解析

/// 模型 / 运行时路径。模型都在 实时翻译-交接包/{识别模型,翻译模型}，
/// 运行时（Python venv、llama-server）在 ~/LocalEngines。
/// 支持用环境变量 / UserDefaults 覆盖（见各函数注释）。
enum RuntimePaths {
    /// 实时翻译-交接包 根目录（下面有 识别模型/、翻译模型/）。
    /// 查找顺序：环境变量 RTCAP_ASSETS_DIR → UserDefaults assetsDir → 从 App bundle 往上找 → 桌面默认路径。
    static func assetsRoot() -> URL? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let e = ProcessInfo.processInfo.environment["RTCAP_ASSETS_DIR"], !e.isEmpty { candidates.append(e) }
        if let d = UserDefaults.standard.string(forKey: "assetsDir"), !d.isEmpty { candidates.append(d) }
        var u = Bundle.main.bundleURL
        for _ in 0..<6 {
            candidates.append(u.path)
            u = u.deletingLastPathComponent()
        }
        candidates.append(NSHomeDirectory() + "/Desktop/项目/实时翻译-交接包")
        for c in candidates {
            if fm.fileExists(atPath: URL(fileURLWithPath: c).appendingPathComponent("识别模型").path) {
                return URL(fileURLWithPath: c)
            }
        }
        return nil
    }

    static func speechModelsDir() -> URL? {
        assetsRoot()?.appendingPathComponent("识别模型")
    }

    static func translateModelsDir() -> URL? {
        assetsRoot()?.appendingPathComponent("翻译模型")
    }

    /// 跑本地识别桥的 Python。默认 ~/LocalEngines/asr-test/venv/bin/python（带 mlx_qwen3_asr + sherpa_onnx）。
    static var pythonURL: URL? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let e = ProcessInfo.processInfo.environment["RTCAP_PYTHON"], !e.isEmpty { candidates.append(e) }
        if let d = UserDefaults.standard.string(forKey: "pythonPath"), !d.isEmpty { candidates.append(d) }
        candidates.append(NSHomeDirectory() + "/LocalEngines/asr-test/venv/bin/python")
        return candidates.first { fm.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    /// 识别桥脚本：App bundle 的 Resources/asr_bridge.py（build.sh 拷贝）。
    /// 开发时（swift run 没打包）退回到源码里的 Resources/asr_bridge.py。
    static var bridgeURL: URL? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let e = ProcessInfo.processInfo.environment["RTCAP_ASR_BRIDGE"], !e.isEmpty { candidates.append(e) }
        if let r = Bundle.main.resourceURL { candidates.append(r.appendingPathComponent("asr_bridge.py").path) }
        if let a = assetsRoot() {
            candidates.append(a.appendingPathComponent("GitHub项目/实时翻译/Resources/asr_bridge.py").path)
        }
        return candidates.first { fm.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    /// llama-server 可执行文件（4B 翻译模型按需拉起时用）。
    static var llamaServerBinary: URL? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let e = ProcessInfo.processInfo.environment["RTCAP_LLAMA_SERVER"], !e.isEmpty { candidates.append(e) }
        candidates.append(NSHomeDirectory() + "/LocalEngines/llama-b13171/llama-server")
        return candidates.first { fm.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    /// 把 App 的 locale（en-US / zh-CN / ja-JP …）映射成 Qwen3-ASR 的语言码。
    /// 认不出来的返回 nil（让模型自动判别）。
    static func qwenLanguage(for locale: String) -> String? {
        let l = locale.lowercased()
        if l.hasPrefix("zh") { return "zh" }
        if l.hasPrefix("yue") { return "yue" }
        for code in ["en", "ja", "ko", "es", "fr", "de", "it", "pt", "hi", "ar", "ru", "th", "vi", "id"] {
            if l.hasPrefix(code) { return code }
        }
        return nil
    }

    /// SenseVoice 只认 zh/en/ja/ko/yue，其他一律 auto。
    static func senseVoiceLanguage(for locale: String) -> String {
        let l = locale.lowercased()
        if l.hasPrefix("zh") { return "zh" }
        if l.hasPrefix("yue") { return "yue" }
        for code in ["en", "ja", "ko"] where l.hasPrefix(code) { return code }
        return "auto"
    }
}

// MARK: - 本地识别后端（Python 子进程桥）

/// 本地 ASR 后端：起一个 `asr_bridge.py` 子进程，把 16k 单声道 float32 PCM 写进它的 stdin，
/// 从 stdout 读 JSON 行（ready / partial / final / error）。
///
/// 延迟口径：`lag = 收到结果时的墙钟 − (第一块缓冲的墙钟 + audio_t)`，
/// 即「音频已经播到 audio_t 秒，可结果现在才到」——大于 0 说明解码落后于实时。
final class LocalASRBackend: ASRBackend, @unchecked Sendable {

    enum Kind {
        case transformer(ASRTransformerModel)
        case fallback(ASRFallbackModel)

        var backend: String {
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

        var modelDirName: String {
            switch self {
            case .transformer(let m): return m.dirName
            case .fallback(let m): return m.dirName
            }
        }

        var label: String {
            switch self {
            case .transformer(let m): return m.label
            case .fallback(let m): return m.label
            }
        }
    }

    enum LocalASRError: Error, CustomStringConvertible {
        case missingRuntime(String)
        case missingModel(String)
        case startFailed(String)
        case modelLoadFailed(String)
        case exited(Int32)

        var description: String {
            switch self {
            case .missingRuntime(let s): return "本地识别运行时缺失：\(s)"
            case .missingModel(let s): return "本地识别模型缺失：\(s)"
            case .startFailed(let s): return "本地识别启动失败：\(s)"
            case .modelLoadFailed(let s): return "本地识别模型加载失败：\(s)"
            case .exited(let c): return "本地识别进程提前退出（code \(c)）"
            }
        }
    }

    let kind: Kind
    let locale: String
    /// 采集时间轴的 0 点（第一个系统音频缓冲到达的时刻）。用来把本地音频时间换算回 App 的时间轴。
    let clockStart: AppModel.AudioClockStart?
    let onEvent: (ASREvent) -> Void
    /// 每个结果 event 的实测滞后（毫秒），自动兜底状态机用。
    let onLatency: (Double) -> Void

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
    private var firstBufferAt: Date?
    private var gap: Double = 0
    private var lastCut: Double = 0
    private var converter: AVAudioConverter?
    private var finished = false

    private let writerQueue = DispatchQueue(label: "rtcap.localasr.writer", qos: .userInitiated)
    private var dbgBlocks = 0
    private var dbgBytes = 0
    private var dbgConverterLogged = false

    /// 调试日志：RTCAP_ASRDEBUG=YES 时才写（排查「识别没出结果」用，平时不吵）
    private func dbg(_ s: String) {
        if UserDefaults.standard.bool(forKey: "RTCAP_ASRDEBUG") {
            TranslationEngine.writeLog("localasr[\(kind.backend)]: " + s)
        }
    }
    private let outFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!

    init(kind: Kind,
         locale: String,
         clockStart: AppModel.AudioClockStart?,
         onEvent: @escaping (ASREvent) -> Void,
         onLatency: @escaping (Double) -> Void) {
        self.kind = kind
        self.locale = locale
        self.clockStart = clockStart
        self.onEvent = onEvent
        self.onLatency = onLatency
    }

    // MARK: prepare

    func prepare() async throws {
        guard let python = RuntimePaths.pythonURL else {
            throw LocalASRError.missingRuntime("找不到 Python（默认 ~/LocalEngines/asr-test/venv/bin/python）")
        }
        guard let bridge = RuntimePaths.bridgeURL else {
            throw LocalASRError.missingRuntime("找不到 asr_bridge.py")
        }
        guard let modelsDir = RuntimePaths.speechModelsDir() else {
            throw LocalASRError.missingRuntime("找不到「识别模型」目录")
        }
        let modelDir = modelsDir.appendingPathComponent(kind.modelDirName)
        guard FileManager.default.fileExists(atPath: modelDir.path) else {
            throw LocalASRError.missingModel(modelDir.path)
        }

        var args: [String] = [
            bridge.path,
            "--backend", kind.backend,
            "--model-dir", modelDir.path,
            "--threads", "6",
        ]
        switch kind {
        case .transformer(let m):
            args += ["--chunk-sec", String(m.chunkSec)]
            if let lang = RuntimePaths.qwenLanguage(for: locale) { args += ["--lang", lang] }
        case .fallback(let m):
            if m == .senseVoice {
                args += ["--lang", RuntimePaths.senseVoiceLanguage(for: locale)]
                args += ["--vad", modelsDir.appendingPathComponent("silero_vad.onnx").path]
            }
        }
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
            let rangeEnd = g + audioT
            let t = ASRResult(
                text: text,
                rangeStart: lastCut,
                rangeEnd: rangeEnd,
                finalizationTime: rangeEnd + lag,
                asrLatency: lag,
                isSettled: type == "final")
            if type == "final" { lastCut = rangeEnd }
            onLatency(lag * 1000)
            onEvent(.result(t))
        default:
            break
        }
    }

    // MARK: 音频输入

    func ingest(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        if finished { lock.unlock(); return }
        let isFirst = firstBufferAt == nil
        if isFirst {
            firstBufferAt = Date()
            if let c = clockStart?.date { gap = max(0, Date().timeIntervalSince(c)) }
        }
        pending.append(buffer)
        lock.unlock()
        if isFirst {
            dbg("首块缓冲 frames=\(buffer.frameLength) sr=\(buffer.format.sampleRate)"
                + " ch=\(buffer.format.channelCount) interleaved=\(buffer.format.isInterleaved)")
        }
        writerQueue.async { [weak self] in self?.drain() }
    }

    private func drain() {
        lock.lock()
        if finished { pending.removeAll(); lock.unlock(); return }
        let items = pending
        pending.removeAll()
        lock.unlock()
        for b in items {
            guard let data = convert(b) else { continue }
            do {
                try stdinPipe.fileHandleForWriting.write(contentsOf: data)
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

    // MARK: 收尾

    func finish() {
        lock.lock()
        if finished { lock.unlock(); return }
        finished = true
        lock.unlock()
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        // 关掉 stdin → 桥把尾巴解完（final/done）后退出。
        // 放到 writerQueue 上关，保证和 drain() 的写入串行，不会出现「边写边关」。
        writerQueue.async { [stdinPipe] in
            try? stdinPipe.fileHandleForWriting.close()
        }
        let p = process
        DispatchQueue.global().asyncAfter(deadline: .now() + 4) {
            if p.isRunning { p.terminate() }
        }
    }

    deinit {
        if process.isRunning { process.terminate() }
    }
}