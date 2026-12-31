import AVFoundation
import Darwin
import Foundation
import RTCore
import RTASR
import RTModel
import RTTranslation
import RTVerify

// MARK: - 模型自身处理延迟测速服务（2026-12-30）
//
// 隔离要求：
//  - ASR 用独立 LocalASRBackend 子进程 + 固定短音频样本，不触碰用户会话的识别桥；
//  - 翻译/复核用临时端口拉起独立 llama-server（随机空闲端口，绝不复用/抢占 8088/8089/8090/8091），
//    每个模型测完立即释放；全程串行，不并发测两个模型；
//  - 测速只测模型自身处理耗时：ASR 取桥端 final 事件的 decode_ms，翻译/复核取请求发出到完整响应的耗时。
//  - 协议可注入假测速器，供推荐/隔离单元测试使用。

public protocol ModelBenchmarking: AnyObject, Sendable {
    func benchmark(stage: ModelStage, modelID: String, hardware: HardwareProfile) async throws -> ModelBenchmarkResult
    func cancel()
}

public enum ModelBenchmarkMetrics {
    public static func p50(_ values: [Double]) -> Double {
        let s = values.sorted()
        guard !s.isEmpty else { return 0 }
        let mid = s.count / 2
        if s.count % 2 == 0 { return (s[mid - 1] + s[mid]) / 2.0 }
        return s[mid]
    }

    /// P90（nearest-rank）：n=10 取第 9 个值。
    public static func p90(_ values: [Double]) -> Double {
        let s = values.sorted()
        guard !s.isEmpty else { return 0 }
        let rank = Int(ceil(0.9 * Double(s.count)))
        return s[min(s.count - 1, max(0, rank - 1))]
    }
}

public enum ModelBenchmarkError: Error, CustomStringConvertible {
    case missingAudio
    case sampleFailed(String)
    case cancelled

    public var description: String {
        switch self {
        case .missingAudio: return "缺少固定测速音频样本 Resources/benchmark/asr-sample.wav"
        case .sampleFailed(let s): return s
        case .cancelled: return "测速已取消"
        }
    }
}

public final class RealModelBenchmarker: ModelBenchmarking, @unchecked Sendable {
    /// 用户正在使用的服务端口：测速临时服务绝不占用它们。
    public static let reservedPorts: Set<Int> = [8088, 8089, 8090, 8091]

    private let lock = NSLock()
    private var currentCancel: (() -> Void)?

    public init() {}

    public func cancel() {
        lock.lock()
        let c = currentCancel
        lock.unlock()
        c?()
    }

    private func setCancel(_ c: (() -> Void)?) {
        lock.lock(); currentCancel = c; lock.unlock()
    }

    public func benchmark(stage: ModelStage, modelID: String,
                          hardware: HardwareProfile) async throws -> ModelBenchmarkResult {
        switch stage {
        case .recognition:
            guard let model = ASRTransformerModel(rawValue: modelID) else {
                return invalid(stage: stage, modelID: modelID, hardware: hardware, reason: "未知识别模型：\(modelID)")
            }
            return try await benchmarkASR(model: model, hardware: hardware)
        case .translation, .review:
            guard let model = TranslateTransformerModel(rawValue: modelID) else {
                return invalid(stage: stage, modelID: modelID, hardware: hardware, reason: "未知翻译/复核模型：\(modelID)")
            }
            return try await benchmarkLLM(model: model, stage: stage, hardware: hardware)
        }
    }

    private func invalid(stage: ModelStage, modelID: String, hardware: HardwareProfile,
                         reason: String, samples: [Double] = []) -> ModelBenchmarkResult {
        ModelBenchmarkResult(
            stage: stage, modelID: modelID,
            p50Ms: ModelBenchmarkMetrics.p50(samples), p90Ms: ModelBenchmarkMetrics.p90(samples),
            sampleCount: samples.count, isValid: false,
            machineFingerprint: hardware.fingerprint,
            samples: samples.map { ModelLatencySample(modelID: modelID, ms: $0) },
            failureReason: reason)
    }

    private func valid(stage: ModelStage, modelID: String, hardware: HardwareProfile,
                       samples: [Double]) -> ModelBenchmarkResult {
        ModelBenchmarkResult(
            stage: stage, modelID: modelID,
            p50Ms: ModelBenchmarkMetrics.p50(samples), p90Ms: ModelBenchmarkMetrics.p90(samples),
            sampleCount: samples.count, isValid: true,
            machineFingerprint: hardware.fingerprint,
            samples: samples.map { ModelLatencySample(modelID: modelID, ms: $0) })
    }

    // MARK: - 识别测速（独立桥 + 固定短音频）

    private func benchmarkASR(model: ASRTransformerModel,
                              hardware: HardwareProfile) async throws -> ModelBenchmarkResult {
        guard let audioURL = Self.benchmarkAudioURL() else {
            return invalid(stage: .recognition, modelID: model.rawValue, hardware: hardware,
                           reason: ModelBenchmarkError.missingAudio.description)
        }
        let voiceBlocks: [AVAudioPCMBuffer]
        do {
            voiceBlocks = try Self.load16kBlocks(url: audioURL)
        } catch {
            return invalid(stage: .recognition, modelID: model.rawValue, hardware: hardware,
                           reason: "测速音频读取失败：\(error.localizedDescription)")
        }
        let total = ModelRecommendationRules.warmupCount + ModelRecommendationRules.measuredSampleCount
        var measured: [Double] = []
        do {
            for i in 0..<total {
                try Task.checkCancellation()
                let ms = try await runASRProcessSample(model: model, voiceBlocks: voiceBlocks)
                if i >= ModelRecommendationRules.warmupCount { measured.append(ms) }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return invalid(stage: .recognition, modelID: model.rawValue, hardware: hardware,
                           reason: "识别测速样本失败：\(error)", samples: measured)
        }
        guard measured.count == ModelRecommendationRules.measuredSampleCount else {
            return invalid(stage: .recognition, modelID: model.rawValue, hardware: hardware,
                           reason: "有效样本不足（\(measured.count)/\(ModelRecommendationRules.measuredSampleCount)）",
                           samples: measured)
        }
        return valid(stage: .recognition, modelID: model.rawValue, hardware: hardware, samples: measured)
    }

    /// 每个样本用独立隔离桥进程（模型加载时间不计入），按实时节奏送完固定短音频，
    /// 随后立即 EOF 触发收尾 final；延迟 = 送完最后一块 → 收到 final（不含加载、静音确认/断句等待）。
    private func runASRProcessSample(model: ASRTransformerModel,
                                     voiceBlocks: [AVAudioPCMBuffer]) async throws -> Double {
        let box = ASRBenchmarkEventBox()
        let backend = LocalASRBackend(
            kind: .transformer(model), locale: "en-US", clockStart: nil,
            onEvent: { event in
                let debug = ProcessInfo.processInfo.environment["RTCAP_BENCH_DEBUG"] == "1"
                switch event {
                case .result(let r):
                    if debug { fputs("[bench-asr] result settled=\(r.isSettled) text=\(r.text.prefix(80))\n", stderr) }
                    box.record(r)
                case .failure(let msg):
                    if debug { fputs("[bench-asr] failure \(msg)\n", stderr) }
                    box.recordFailure(msg)
                case .log(let msg):
                    if debug { fputs("[bench-asr] log \(msg.prefix(160))\n", stderr) }
                }
            },
            onLatency: { _ in }, onHealth: nil)
        setCancel { backend.forceTerminate() }
        defer {
            setCancel(nil)
            backend.forceTerminate()
        }
        try Task.checkCancellation()
        do {
            try await backend.prepare()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw ModelBenchmarkError.sampleFailed("识别测速桥启动失败：\(error)")
        }
        let startCount = box.snapshot().count
        for b in voiceBlocks {
            try Task.checkCancellation()
            backend.ingest(b)
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        // 最后一块音频已按实时节奏送入；EOF 立即让桥端 flush final（不是静音端点）。
        let sentAt = Date()
        backend.finish(terminateAfter: 35)
        let deadline = sentAt.addingTimeInterval(30)
        while Date() < deadline {
            try Task.checkCancellation()
            if let f = box.failureMessage() {
                throw ModelBenchmarkError.sampleFailed("识别桥报错：\(f)")
            }
            let snap = box.snapshot()
            if let final = snap.dropFirst(startCount).last(where: { $0.isSettled && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                let elapsed = final.at.timeIntervalSince(sentAt) * 1000.0
                guard elapsed.isFinite, elapsed > 0 else {
                    throw ModelBenchmarkError.sampleFailed("final 耗时无效")
                }
                return elapsed
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw ModelBenchmarkError.sampleFailed("EOF 后 30s 内未收到 final 文本")
    }

    private static func benchmarkAudioURL() -> URL? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let e = ProcessInfo.processInfo.environment["RTCAP_BENCHMARK_AUDIO"], !e.isEmpty { candidates.append(e) }
        if let r = Bundle.main.resourceURL {
            candidates.append(r.appendingPathComponent("benchmark/asr-sample.wav").path)
        }
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        candidates.append(repo.appendingPathComponent("Resources/benchmark/asr-sample.wav").path)
        candidates.append(NSHomeDirectory() + "/Desktop/项目/实时翻译-交接包/Resources/benchmark/asr-sample.wav")
        return candidates.first { fm.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    private static func makeSilenceBlock() -> AVAudioPCMBuffer {
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                channels: 1, interleaved: false)!
        let cap: AVAudioFrameCount = 3200 // 0.2s
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: cap)!
        buf.frameLength = cap
        if let p = buf.floatChannelData?[0] {
            for i in 0..<Int(cap) { p[i] = 0 }
        }
        return buf
    }

    /// 读取 WAV（兼容 16k/其它采样率、16bit/float）转 16k 单声道 float32，切成 0.2s 块。
    private static func load16kBlocks(url: URL) throws -> [AVAudioPCMBuffer] {
        let file = try AVAudioFile(forReading: url)
        let srcFormat = file.processingFormat
        let frameCount = AVAudioFrameCount(file.length)
        guard let src = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: frameCount) else {
            throw ModelBenchmarkError.sampleFailed("无法分配音频读缓冲")
        }
        try file.read(into: src)
        let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                      channels: 1, interleaved: false)!
        let ratio = 16_000.0 / max(1, srcFormat.sampleRate)
        let cap = AVAudioFrameCount(max(1, Int(Double(src.frameLength) * ratio) + 256))
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap),
              let conv = AVAudioConverter(from: srcFormat, to: outFormat) else {
            throw ModelBenchmarkError.sampleFailed("无法创建音频重采样器")
        }
        var supplied = false
        var convErr: NSError?
        let status = conv.convert(to: out, error: &convErr) { _, st in
            if supplied { st.pointee = .noDataNow; return nil }
            supplied = true
            st.pointee = .haveData
            return src
        }
        if status == .error || convErr != nil {
            throw ModelBenchmarkError.sampleFailed("测速音频重采样失败：\(convErr?.localizedDescription ?? "unknown")")
        }
        guard out.frameLength > 0, let p = out.floatChannelData?[0] else {
            throw ModelBenchmarkError.sampleFailed("测速音频为空")
        }
        let total = Int(out.frameLength)
        let chunk = 3200
        var blocks: [AVAudioPCMBuffer] = []
        var offset = 0
        while offset < total {
            let n = min(chunk, total - offset)
            guard let b = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: AVAudioFrameCount(n)) else { break }
            b.frameLength = AVAudioFrameCount(n)
            if let dst = b.floatChannelData?[0] {
                for i in 0..<n { dst[i] = p[offset + i] }
            }
            blocks.append(b)
            offset += n
        }
        guard !blocks.isEmpty else { throw ModelBenchmarkError.sampleFailed("测速音频分块为空") }
        return blocks
    }

    // MARK: - 翻译/复核测速（临时 llama-server，不抢占用户端口）

    private func benchmarkLLM(model: TranslateTransformerModel, stage: ModelStage,
                              hardware: HardwareProfile) async throws -> ModelBenchmarkResult {
        guard let binary = RuntimePaths.llamaServerBinary else {
            return invalid(stage: stage, modelID: model.rawValue, hardware: hardware,
                           reason: "找不到 llama-server 运行时")
        }
        guard let gguf = RuntimePaths.translateModelFileURL(relativePath: model.relativeModelFile),
              FileManager.default.fileExists(atPath: gguf.path) else {
            return invalid(stage: stage, modelID: model.rawValue, hardware: hardware,
                           reason: "模型文件缺失：\(model.relativeModelFile)")
        }
        let port = Self.allocateFreePort()
        let key = "rtcap-bench-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("rtcap-bench-\(model.rawValue)-\(port).log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let process = Process()
        process.executableURL = binary
        process.arguments = [
            "-m", gguf.path,
            "-c", (model == .qwen3_0_8b || model == .qwen3_0_8b_uncensored) ? "8192" : "4096",
            "-t", "6", "-ngl", "99",
            "--host", "127.0.0.1", "--port", "\(port)",
            "--alias", model.serverModelID, "--reasoning", "off",
            "--api-key", key, "--no-webui",
        ]
        process.qualityOfService = .utility
        if let fh = try? FileHandle(forWritingTo: logURL) {
            try? fh.truncate(atOffset: 0)
            process.standardOutput = fh
            process.standardError = fh
        }
        let terminated = CancelBox()
        setCancel {
            guard !terminated.isSet else { return }
            terminated.set()
            process.terminate()
            let pid = process.processIdentifier
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) {
                if process.isRunning { kill(pid, SIGKILL) }
            }
        }
        var outcomeSamples: [Double] = []
        var failedReason: String?
        do {
            try process.run()
        } catch {
            setCancel(nil)
            return invalid(stage: stage, modelID: model.rawValue, hardware: hardware,
                           reason: "临时 llama-server 启动失败：\(error)")
        }
        do {
            try await Self.waitHealthy(port: port, key: key, process: process, logURL: logURL)
            let source = "Train leaves in five minutes. So please hurry up."
            let translation = "火车将在五分钟后出发，所以请快点。"
            let system: String
            let user: String
            let maxTokens: Int
            let temperature: Double
            switch stage {
            case .translation:
                system = LocalLLMTranslator.systemPrompt(target: "zh-Hans")
                user = source
                maxTokens = 96
                temperature = 0.2
            case .review:
                system = LocalLLMTranslator.reviewSystemPrompt(target: "zh-Hans")
                user = LocalLLMTranslator.reviewUserMessage(source: source, translation: translation)
                // 与运行时复核请求一致：温度取 params，token 上限取 maxTokens(forTextLength:)。
                maxTokens = PromptLibrary.params.review.maxTokens(forTextLength: translation.count)
                temperature = PromptLibrary.params.review.temperature
            case .recognition:
                fatalError("unreachable")
            }
            if stage == .review {
                // 固定测例的复核回复必须符合运行时输出契约（OK / FIX: ... / UNSURE）；
                // 不计入耗时样本，只负责格式门禁（同时充当一次预热）。
                _ = try await Self.measureLLMRequest(
                    port: port, key: key, alias: model.serverModelID,
                    system: system, user: user, maxTokens: maxTokens,
                    temperature: temperature, stage: stage, source: source,
                    validateReviewReply: true)
            }
            let total = ModelRecommendationRules.warmupCount + ModelRecommendationRules.measuredSampleCount
            for i in 0..<total {
                try Task.checkCancellation()
                // 复核用固定输出长度测吞吐：所有模型都强制生成相同 token 数（ignore_eos），
                // 总耗时只反映 prefill + 固定长度解码速度，不再被 OK/FIX 输出长短左右。
                let fixed = stage == .review ? ModelRecommendationRules.reviewBenchmarkOutputTokens : nil
                let measurement = try await Self.measureLLMRequest(
                    port: port, key: key, alias: model.serverModelID,
                    system: system, user: user, maxTokens: fixed ?? maxTokens,
                    temperature: temperature, stage: stage, source: source,
                    ignoreEOS: fixed != nil, expectedCompletionTokens: fixed)
                if i >= ModelRecommendationRules.warmupCount { outcomeSamples.append(measurement.ms) }
            }
        } catch is CancellationError {
            await Self.stopServer(process)
            setCancel(nil)
            try? FileManager.default.removeItem(at: logURL)
            throw CancellationError()
        } catch {
            failedReason = "\(error)"
        }
        await Self.stopServer(process)
        setCancel(nil)
        if let fh = process.standardOutput as? FileHandle { try? fh.close() }
        try? FileManager.default.removeItem(at: logURL)
        if let reason = failedReason {
            return invalid(stage: stage, modelID: model.rawValue, hardware: hardware,
                           reason: "翻译/复核测速失败：\(reason)", samples: outcomeSamples)
        }
        guard outcomeSamples.count == ModelRecommendationRules.measuredSampleCount else {
            return invalid(stage: stage, modelID: model.rawValue, hardware: hardware,
                           reason: "有效样本不足（\(outcomeSamples.count)/\(ModelRecommendationRules.measuredSampleCount)）",
                           samples: outcomeSamples)
        }
        return valid(stage: stage, modelID: model.rawValue, hardware: hardware, samples: outcomeSamples)
    }

    public static func allocateFreePort() -> Int {
        for _ in 0..<30 {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let bound = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0 else { continue }
            var got = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let named = withUnsafeMutablePointer(to: &got) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &len)
                }
            }
            guard named == 0 else { continue }
            let port = Int(UInt16(bigEndian: got.sin_port))
            if port > 0 && !reservedPorts.contains(port) { return port }
        }
        // 理论上不会走到；明确避开用户服务端口。
        return 18088
    }

    private static func waitHealthy(port: Int, key: String, process: Process,
                                    logURL: URL) async throws {
        let deadline = Date().addingTimeInterval(120)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        while Date() < deadline {
            try Task.checkCancellation()
            if !process.isRunning {
                throw ModelBenchmarkError.sampleFailed("临时 llama-server 提前退出（code \(process.terminationStatus)）")
            }
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/health")!)
            req.timeoutInterval = 2
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            if let (_, resp) = try? await session.data(for: req),
               let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                return
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        throw ModelBenchmarkError.sampleFailed("临时 llama-server 120s 内未就绪")
    }

    /// 复核回复是否为运行时接受的输出格式：OK（含旧版等价词）/ FIX: <译文> / UNSURE。
    @MainActor
    public static func isLegalReviewReply(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased() == "unsure" || trimmed == "不确定" { return true }
        switch ProcessReviewer.parseReply(raw) {
        case .passed, .correction: return true
        case .unusable: return false
        }
    }

    private struct LLMRequestMeasurement {
        let ms: Double
        let content: String
        let completionTokens: Int?
    }

    private static func measureLLMRequest(port: Int, key: String, alias: String,
                                          system: String, user: String, maxTokens: Int,
                                          temperature: Double, stage: ModelStage,
                                          source: String,
                                          ignoreEOS: Bool = false,
                                          expectedCompletionTokens: Int? = nil,
                                          validateReviewReply: Bool = false) async throws -> LLMRequestMeasurement {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        var body: [String: Any] = [
            "model": alias,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user],
            ],
            "temperature": temperature,
            "max_tokens": maxTokens,
            "repeat_penalty": 1.08,
            "frequency_penalty": 0.15,
            "presence_penalty": 0.1,
            "stream": false,
            "chat_template_kwargs": ["enable_thinking": false],
        ]
        if ignoreEOS { body["ignore_eos"] = true }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let t0 = CFAbsoluteTimeGetCurrent()
        let (data, resp) = try await session.data(for: req)
        let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            throw ModelBenchmarkError.sampleFailed("HTTP \(code)：\(String(data: data, encoding: .utf8)?.prefix(120) ?? "")")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let msg = choices.first?["message"] as? [String: Any],
              let content = msg["content"] as? String else {
            throw ModelBenchmarkError.sampleFailed("响应缺少 choices.message.content")
        }
        let cleaned = LocalLLMTranslator.clean(content)
        guard !cleaned.isEmpty else { throw ModelBenchmarkError.sampleFailed("返回空结果") }
        let usage = obj["usage"] as? [String: Any]
        let completionTokens = usage?["completion_tokens"] as? Int
        if let expected = expectedCompletionTokens, completionTokens != expected {
            throw ModelBenchmarkError.sampleFailed(
                "固定输出长度不符（\(completionTokens ?? 0)/\(expected)），强制生成长度未生效")
        }
        if validateReviewReply {
            let legal = await Self.isLegalReviewReply(content)
            guard legal else {
                throw ModelBenchmarkError.sampleFailed(
                    "复核回复不符合 OK / FIX: / UNSURE 格式：\(cleaned.prefix(40))")
            }
        }
        if stage == .translation {
            guard TranslationText.isUsableTranslation(source: source, target: cleaned,
                                                      targetLocale: "zh-Hans") else {
                throw ModelBenchmarkError.sampleFailed("返回的译文不可用：\(cleaned.prefix(40))")
            }
        }
        guard elapsed.isFinite, elapsed > 0 else { throw ModelBenchmarkError.sampleFailed("耗时无效") }
        return LLMRequestMeasurement(ms: elapsed, content: content, completionTokens: completionTokens)
    }

    private static func stopServer(_ process: Process) async {
        guard process.isRunning else { return }
        process.terminate()
        for _ in 0..<20 {
            if !process.isRunning { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }
}

private final class CancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}

private struct ASRBenchmarkFinal: Sendable {
    let text: String
    let decodeMs: Double
    let isSettled: Bool
    let at: Date
}

private final class ASRBenchmarkEventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var finals: [ASRBenchmarkFinal] = []
    private var failure: String?

    func record(_ r: ASRResult) {
        guard r.isSettled else { return }
        let f = ASRBenchmarkFinal(text: r.text, decodeMs: r.utterance?.decodeMs ?? 0,
                                  isSettled: r.isSettled, at: Date())
        lock.lock()
        finals.append(f)
        if finals.count > 64 { finals.removeFirst(finals.count - 64) }
        lock.unlock()
    }

    func recordFailure(_ message: String) {
        lock.lock()
        if failure == nil { failure = message }
        lock.unlock()
    }

    func failureMessage() -> String? {
        lock.lock(); defer { lock.unlock() }
        return failure
    }

    func snapshot() -> [ASRBenchmarkFinal] {
        lock.lock(); defer { lock.unlock() }
        return finals
    }
}
