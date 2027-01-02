import Darwin
import Foundation
import RTCore
import RTModel

// MARK: - 本机 LLM 翻译（Qwen3.5）

/// 多模态 Transformer 翻译模型（Qwen3.5）的客户端。
///
/// 两个模型都跑在本机 llama-server 上（OpenAI 兼容 /v1/chat/completions）：
///   - qwen3.5-0.8b → 127.0.0.1:8088（GGUF: 翻译模型/qwen3.5-0.8b/Qwen3.5-0.8B-Q4_K_M.gguf）
///   - qwen3.5-4b   → 127.0.0.1:8089（GGUF: 翻译模型/qwen3.5-4b-abliterated/Huihui-Qwen3.5-4B-abliterated.Q4_K_M.gguf）
/// 服务没起时由本类用 llama-server 拉起（已就绪的实例不重复起）。
///
/// 只负责「发请求 → 拿译文」；超时、兜底、切换都在 TranslationEngine 里。
/// 不修改任何模型权重 / Modelfile。
///
/// 2026-12-27 全链路验证后的加固（只改本类，不动模型权重 / 旧配置键）：
///  1) 探活超时 2s → 5s 并重试 2 次；拉起前先 TCP 探测端口，已被别的进程占用就等 /health 就绪并复用
///     （日志「复用已有服务」），不再在高负载下重复拉起第二个 llama-server；自己拉起的进程失败要清掉。
///  2) 同一文本的进行中请求合并（in-flight 单飞），并且同时最多 `maxInFlight`（默认 1，可配 1–2）个在途请求。
///  3) 系统提示词补充时间/数字/货币约束 + 返回后的确定性数字校验（不通过用更严格提示词重试 1 次）。
///  4) RTCAP_SIM_TRANSFORMER_MS > 0 时只模拟延迟并返回固定译文，不打真实服务、不读写缓存。
public final class LocalLLMTranslator: @unchecked Sendable {

    public enum LLMError: Error, CustomStringConvertible {
        case badURL
        case http(Int, String)
        case empty
        case serverNotReady(String)
        case truncated
        case degenerate

        public var description: String {
            switch self {
            case .badURL: return "翻译服务地址无效"
            case .http(let code, let body): return "翻译服务返回 HTTP \(code)：\(body.prefix(120))"
            case .empty: return "翻译服务返回空译文"
            case .serverNotReady(let s): return "翻译服务未就绪：\(s)"
            case .truncated: return "翻译服务输出达到 token 上限被截断"
            case .degenerate: return "翻译服务输出退化重复，已丢弃"
            }
        }
    }

    /// Transformer 复核（过程验证第二层，2026-12-28）的失败原因：上层据此决定「跳过 / 放弃」，不改屏。
    public enum ReviewError: Error, CustomStringConvertible {
        case simMode
        case notReady(String)
        case empty

        public var description: String {
            switch self {
            case .simMode: return "模拟延迟模式（RTCAP_SIM_TRANSFORMER_MS > 0）跳过复核"
            case .notReady(let s): return "llama-server 未就绪（\(s)）"
            case .empty: return "复核回复为空"
            }
        }
    }

    /// 系统提示词（总纲 §5：资源文件 `Resources/prompts/translate-zh-<version>.txt`，版本号 `PromptLibrary.version`）。
    public static var systemPrompt: String {
        PromptLibrary.raw("translate-zh-\(PromptLibrary.version).txt")
    }

    /// 数字/时间校验没过时的更严格重试提示词（`Resources/prompts/translate-strict-zh-<version>.txt`）。
    public static var strictPrompt: String {
        PromptLibrary.raw("translate-strict-zh-\(PromptLibrary.version).txt")
    }

    /// 翻译侧语言 id（mtLanguages）→ 提示词里的语言名。
    public static func targetLanguageName(_ id: String) -> String {
        switch id {
        case "zh-Hans": return "简体中文"
        case "zh-Hant": return "繁体中文"
        case "en": return "英语"
        case "ja": return "日语"
        case "ko": return "韩语"
        case "es": return "西班牙语"
        case "fr": return "法语"
        case "de": return "德语"
        case "it": return "意大利语"
        case "pt": return "葡萄牙语"
        case "ru": return "俄语"
        case "nl": return "荷兰语"
        case "pl": return "波兰语"
        case "tr": return "土耳其语"
        case "uk": return "乌克兰语"
        case "vi": return "越南语"
        case "th": return "泰语"
        case "id": return "印尼语"
        case "hi": return "印地语"
        case "ar": return "阿拉伯语"
        default: return "简体中文"
        }
    }

    /// 按目标语言生成系统提示词（资源模板 `translate-zh-other-<version>.txt` / `translate-other-<version>.txt`）。
    public static func systemPrompt(target: String) -> String {
        if target == "zh-Hans" { return systemPrompt }
        let name = targetLanguageName(target)
        if target.hasPrefix("zh") {
            return PromptLibrary.template("translate-zh-other-\(PromptLibrary.version).txt", vars: ["language": name])
        }
        return PromptLibrary.template("translate-other-\(PromptLibrary.version).txt", vars: [
            "language": name,
            "numberRule": "时间、数字、货币必须原样保留或等价表达，不得省略、不得四舍五入。",
        ])
    }

    /// 数字/时间校验没过时的更严格重试提示词（资源模板 `translate-strict-other-<version>.txt`）。
    public static func strictPrompt(target: String) -> String {
        if target == "zh-Hans" { return strictPrompt }
        return PromptLibrary.template("translate-strict-other-\(PromptLibrary.version).txt", vars: [
            "base": systemPrompt(target: target),
        ])
    }

    /// 极短句双译一致性用的第二提示（直译）：与主翻译（口语意译）独立取一次译文，
    /// 结果只作为独立复核模型的对照证据，不直接上屏，不写翻译缓存。
    public static func literalPrompt(target: String) -> String {
        if target == "zh-Hans" {
            return PromptLibrary.raw("translate-literal-zh-\(PromptLibrary.version).txt")
        }
        let name = targetLanguageName(target)
        if target.hasPrefix("zh") {
            return PromptLibrary.template("translate-literal-zh-other-\(PromptLibrary.version).txt", vars: ["language": name])
        }
        return PromptLibrary.template("translate-literal-other-\(PromptLibrary.version).txt", vars: [
            "language": name,
            "numberRule": "时间、数字、货币必须原样保留或等价表达，不得省略、不得四舍五入。",
        ])
    }

    public static let port8088 = 8088
    public static let port8089 = 8089
    public static let port8090 = 8090
    public static let port8091 = 8091
    /// 本地回环非密凭据说明（B-5）：
    /// 8088 是用户/外部脚本常驻的 0.8B llama-server，沿用既有启动参数里的本机回环 key，
    /// 不是保密凭据（只监听 127.0.0.1，仅用于避免误连）。新起进程优先使用环境变量覆盖。
    public static let legacyLoopbackKey8088 = "llama-b00f3cee65daa9e7c515486c3c9de0c5"
    /// 复核/应用自管服务的本地回环 key（不再源码常驻固定值，也不再每次进程启动随机变）。
    /// 2026-12-30 根因修复：此前 8089/8090/8091 的 key 每次启动随机生成，强杀 App 留下的孤儿
    /// llama-server 仍带旧随机 key；下次启动 `ensureServer` 只看 /health 就复用，随后请求 401 卡死。
    /// 现在每个端口把 key 持久化到 Application Support/RealtimeCap/keys（目录 0700、文件 0600），
    /// 同机同一用户重启 App 仍用同一 key，既能复用孤儿服务，也保留本地回环鉴权。
    public static let processReviewKey8089: String = loadOrCreateReviewKey(
        port: 8089, envName: "RTCAP_REVIEW_KEY", prefix: "rtcap-review-")
    public static var key8088: String {
        if let env = ProcessInfo.processInfo.environment["RTCAP_LOOPBACK_KEY_8088"], !env.isEmpty { return env }
        return legacyLoopbackKey8088
    }
    public static var key8089: String { processReviewKey8089 }
    public static let processReviewKey8090: String = loadOrCreateReviewKey(
        port: 8090, envName: "RTCAP_REVIEW_KEY_8090", prefix: "rtcap-8090-")
    public static let processReviewKey8091: String = loadOrCreateReviewKey(
        port: 8091, envName: "RTCAP_REVIEW_KEY_8091", prefix: "rtcap-8091-")

    /// 复核服务 key 持久化目录（可用 RTCAP_KEYS_DIR 覆盖，便于测试/隔离）。
    public static func keyDirectoryURL() -> URL {
        if let override = ProcessInfo.processInfo.environment["RTCAP_KEYS_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("RealtimeCap", isDirectory: true)
            .appendingPathComponent("keys", isDirectory: true)
    }

    /// 读取/创建某端口的持久回环 key：优先环境变量覆盖，其次合法旧文件，最后生成并 0600 落盘。
    public static func loadOrCreateReviewKey(port: Int, envName: String, prefix: String,
                                             directory: URL? = nil) -> String {
        if let env = ProcessInfo.processInfo.environment[envName], !env.isEmpty { return env }
        let fm = FileManager.default
        let dir = directory ?? keyDirectoryURL()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let file = dir.appendingPathComponent("port-\(port).key")
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        if let raw = try? String(contentsOf: file, encoding: .utf8) {
            let k = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if k.hasPrefix(prefix), k.count >= 20, k.unicodeScalars.allSatisfy({ allowed.contains($0) }) {
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                return k
            }
        }
        let k = prefix + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        fm.createFile(atPath: file.path, contents: Data(k.utf8),
                      attributes: [.posixPermissions: 0o600])
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return k
    }

    /// 验收钩子：>0 时每次调用只按这个毫秒数睡一觉，然后直接返回固定译文 —— **不请求真实 llama-server**
    /// （模拟延迟的语义；键 RTCAP_SIM_TRANSFORMER_MS，默认不设置，读出来是 0）。
    public static let simKey = "RTCAP_SIM_TRANSFORMER_MS"

    public static var simulatedLatencyMs: Double {
        get { UserDefaults.standard.double(forKey: simKey) }
        set { UserDefaults.standard.set(newValue, forKey: simKey) }
    }

    /// 模拟延迟模式返回的固定译文（含 3:30 → 3:30，和数字校验口径一致）。
    public static let simulatedOutput = "大家好，欢迎收看今天的科技新闻。会议明天下午3:30开始。"

    /// 同时在途的 Transformer 请求上限（新键 RTCAP_LLM_MAX_INFLIGHT，默认 1，夹在 1…2）。
    /// 单槽 llama-server 排队会被放大：同一时刻只放 1 个请求进去，其余在闸门外排。
    public static let maxInflightKey = "RTCAP_LLM_MAX_INFLIGHT"

    public static var maxInFlight: Int {
        let v = UserDefaults.standard.integer(forKey: maxInflightKey)
        if v <= 0 { return 1 }
        return min(max(v, 1), 2)
    }

    public let model: TranslateTransformerModel

    /// 目标语言（mtLanguages 的 id，如 zh-Hans / en / ja）。由 TranslationEngine 下发。
    /// 提示词、缓存都跟着它走：换目标语言会清掉旧缓存，不会把旧语种的译文当缓存命中。
    private let localeLock = NSLock()
    private var _targetLocale = "zh-Hans"
    public var targetLocale: String {
        get { localeLock.lock(); defer { localeLock.unlock() }; return _targetLocale }
        set {
            localeLock.lock()
            let v = newValue.isEmpty ? "zh-Hans" : newValue
            let changed = v != _targetLocale
            _targetLocale = v
            localeLock.unlock()
            if changed { cacheLock.lock(); cache.removeAll(); cacheLock.unlock() }
        }
    }

    /// 近期成功译文的小缓存：同一句话会被多处重复要（队列定稿 / 补翻 / 回填）。
    /// 不缓存的话每句要打 4~10 次 llama-server（单槽排队）→ 延迟从 ~600ms 堆到 1.5s+，
    /// 把 auto_fallback 的阈值判定拖成误报。只缓存成功结果，60s 过期，最多 64 条。
    /// 验收模拟延迟（RTCAP_SIM_TRANSFORMER_MS > 0）时不走缓存，保证每次调用都按模拟值变慢。
    private let cacheLock = NSLock()
    private var cache: [(text: String, out: String, at: Date)] = []
    private static let cacheTTL: TimeInterval = 60
    private static let cacheMax = 64

    // MARK: 在途请求合并（in-flight 单飞）

    /// 一个文本对应的「正在翻」的请求。先到的调用成为执行者（leader），后到的挂到 waiters 上等同一个结果。
    private final class Flight {
        var waiters: [CheckedContinuation<String, Error>] = []
        /// 执行者收尾时写入；极端时序下 waiters 还没来得及挂上（join 与 register 之间执行者已结束）时直接补发结果。
        var finished: Result<String, Error>?
    }

    private enum FlightRole {
        case leader
        case follower(Flight)
    }

    /// 本实例只服务一个模型、只翻到同一个目标语种 —— 用 text 做键就等价于 (text, 源语言, 目标语言, 模型)。
    private let flightLock = NSLock()
    private var flights: [String: Flight] = [:]
    /// 并发闸门：同时最多 maxInFlight 个请求真的打到 llama-server。
    private let gate = LLMGate()

    // MARK: Transformer 复核用的旁路信号（2026-12-28，过程验证第二层）
    //
    //  · translationBusy：正在打 llama-server 的翻译请求数 > 0（runOnce 真实分支 +1 / -1）；
    //    复核只在它为 false 的翻译空闲空档里发（不占 LLMGate，不挡翻译）。
    //  · onTranslationStart：翻译真要打 llama-server 前触发（AppModel 接到「取消在途复核」上）——
    //    翻译永远优先：新翻译一来先把正在跑的复核取消掉，让出单槽。

    private let busyLock = NSLock()
    private var _busyCount = 0
    public var translationBusy: Bool {
        busyLock.lock(); defer { busyLock.unlock() }
        return _busyCount > 0
    }
    private func bumpBusy(_ d: Int) {
        busyLock.lock()
        _busyCount = max(0, _busyCount + d)
        busyLock.unlock()
    }

    private let startHookLock = NSLock()
    private var _onTranslationStart: ((TranslationPriority) -> Void)?
    public var onTranslationStart: ((TranslationPriority) -> Void)? {
        get { startHookLock.lock(); defer { startHookLock.unlock() }; return _onTranslationStart }
        set { startHookLock.lock(); _onTranslationStart = newValue; startHookLock.unlock() }
    }
    private func fireTranslationStart(_ priority: TranslationPriority) {
        let h = onTranslationStart
        h?(priority)
    }

    public init(model: TranslateTransformerModel) {
        self.model = model
        Self.lock.lock()
        Self.currentTranslationModel = model
        Self.lock.unlock()
    }

    private func requestKey(_ request: TranslationRequest) -> String {
        "\(self.model.rawValue)\u{1F}\(request.coversFullSource)\u{1F}\(request.targetLocale.isEmpty ? targetLocale : request.targetLocale)\u{1F}\(request.context)\u{1F}\(request.text)"
    }

    private func cacheLookup(_ text: String) -> String? {
        cacheLock.lock(); defer { cacheLock.unlock() }
        let now = Date()
        cache.removeAll { now.timeIntervalSince($0.at) > Self.cacheTTL }
        return cache.last(where: { $0.text == text })?.out
    }

    private func cacheStore(_ text: String, _ out: String) {
        cacheLock.lock(); defer { cacheLock.unlock() }
        cache.removeAll { $0.text == text }
        cache.append((text, out, Date()))
        if cache.count > Self.cacheMax { cache.removeFirst(cache.count - Self.cacheMax) }
    }

    private func joinFlight(_ text: String) -> FlightRole {
        flightLock.lock(); defer { flightLock.unlock() }
        if let f = flights[text] { return .follower(f) }
        flights[text] = Flight()
        return .leader
    }

    private func registerWaiter(_ flight: Flight, _ c: CheckedContinuation<String, Error>) {
        flightLock.lock()
        if let done = flight.finished {
            // 执行者已经收尾并把它从表里摘掉了：直接把结果交回去（不挂 waiter）。
            flightLock.unlock()
            c.resume(with: done)
            return
        }
        flight.waiters.append(c)
        flightLock.unlock()
    }

    /// 执行者收尾：摘掉 flight，把结果发给所有等待者（含成功 / 失败 / 被取消）。
    private func leaveFlight(_ text: String, result: Result<String, Error>) {
        flightLock.lock()
        let f = flights.removeValue(forKey: text)
        guard let f else { flightLock.unlock(); return }
        f.finished = result
        let ws = f.waiters
        f.waiters.removeAll()
        flightLock.unlock()
        for w in ws { w.resume(with: result) }
    }

    /// 翻译一句话。返回（译文, 本次实测毫秒）。失败抛错（包括被 Task 取消）。
    ///
    /// 并发语义（2026-12-27）：
    ///  - 同一文本的进行中请求只打一次 llama-server，其余调用等同一个结果（in-flight 合并）；
    ///  - 同时最多 `maxInFlight`（默认 1）个请求在途，超出的在闸门外排队；
    ///  - 执行者失败/被取消时，等待者会被唤醒并拿同一文本重新争当执行者，不会陪跑失败；
    ///  - RTCAP_SIM_TRANSFORMER_MS > 0 时只按模拟值睡一觉并返回固定译文（不打真实服务、不读写缓存）。
    public func translate(_ text: String) async throws -> (String, Double) {
        try await translate(TranslationRequest(text: text, targetLocale: targetLocale))
    }

    /// 结构化翻译请求（根因修复：上下文/动态 token 预算/截断检测/cache key 含目标语言与上下文）。
    public func translate(_ request: TranslationRequest) async throws -> (String, Double) {
        let t0 = Date()
        let sim = Self.simulatedLatencyMs
        if sim <= 0, PersonalNames.inSource(request.text).onlyNames { return (request.text, 0) }
        let key = requestKey(request)
        if sim <= 0, let hit = cacheLookup(key) {
            return (hit, Date().timeIntervalSince(t0) * 1000)
        }
        while true {
            try Task.checkCancellation()
            switch joinFlight(key) {
            case .leader:
                do {
                    let out = try await runOnce(request, sim: sim)
                    leaveFlight(key, result: .success(out))
                    if sim <= 0 { cacheStore(key, out) }
                    return (out, Date().timeIntervalSince(t0) * 1000)
                } catch {
                    leaveFlight(key, result: .failure(error))
                    throw error
                }
            case .follower(let flight):
                do {
                    let out: String = try await withCheckedThrowingContinuation { c in
                        registerWaiter(flight, c)
                    }
                    return (out, Date().timeIntervalSince(t0) * 1000)
                } catch {
                    if Task.isCancelled { throw CancellationError() }
                    continue
                }
            }
        }
    }

    /// 只探活（发一句 "ok" 看服务通不通）。engine 启动前用。
    public func probe() async throws -> Double {
        let (_, ms) = try await translate("ok")
        return ms
    }

    /// 启动预热：真正打一次 llama-server 完成进程/模型加载与首次 prefill，但限制只生成 2 个 token。
    /// 不用 translate("ok")（完整系统提示词 + 96 token 译文）：输出长度/提示词前缀会随负载波动，
    /// 把预热耗时不稳定地拉高到秒级（验收口径 <400ms）。
    public func warmUp() async throws -> (String, Double) {
        let t0 = Date()
        let sim = Self.simulatedLatencyMs
        if sim > 0 {
            try await Task.sleep(nanoseconds: UInt64(sim * 1_000_000))
            return (Self.simulatedOutput, Date().timeIntervalSince(t0) * 1000)
        }
        fireTranslationStart(.preview)
        bumpBusy(1)
        defer { bumpBusy(-1) }
        try await gate.acquire(priority: .preview)
        do {
            // 冷启动时服务尚未监听。与首条翻译共用启动、鉴权与并发控制，
            // 避免直接请求一个空端口后误报已预热。
            try await Self.ensureServer(for: model)
            try Task.checkCancellation()
            let out = try await call(model: model, text: "ok",
                                     prompt: "只输出译文。",
                                     maxTokens: 2)
            await gate.release()
            return (out, Date().timeIntervalSince(t0) * 1000)
        } catch {
            await gate.release()
            throw error
        }
    }

    // MARK: 诊断计数（验收探针 RTCAP_LLMPROBE 用：看真实打到 llama-server 的请求数）

    private static let statsLock = NSLock()
    private static var _requestCount = 0
    public static var requestCount: Int {
        statsLock.lock(); defer { statsLock.unlock() }
        return _requestCount
    }
    private static func countRequest() {
        statsLock.lock(); _requestCount += 1; statsLock.unlock()
    }

    // MARK: 执行一次真实请求

    private func runOnce(_ request: TranslationRequest, sim: Double) async throws -> String {
        if sim > 0 {
            // 模拟延迟：用可被打断的 sleep（外层超时取消时这里直接抛 CancellationError）；
            // 睡完直接返回固定译文，不打真实服务（验收/探针用，不依赖机器负载）。
            try await Task.sleep(nanoseconds: UInt64(sim * 1_000_000))
            return Self.simulatedOutput
        }
        // 翻译永远优先：先通知 AppModel 取消在途复核（让出 llama-server 单槽），再把自己记为「翻译进行中」
        fireTranslationStart(request.priority)
        bumpBusy(1)
        defer { bumpBusy(-1) }
        try await gate.acquire(priority: request.priority)
        do {
            let out = try await performNetwork(request)
            await gate.release()
            return out
        } catch {
            await gate.release()
            throw error
        }
    }

    /// 极短句第二译文（直译提示）：不写缓存、不参与单飞，优先级最低；失败抛错由上层忽略。
    /// B3：与复核同属后台质量检查 → 走 `.review` 优先级统一闸门；不再触发“翻译开始”钩子去取消复核。
    public func translateLiteral(_ text: String) async throws -> (String, Double) {
        let t0 = Date()
        let sim = Self.simulatedLatencyMs
        if sim > 0 {
            try await Task.sleep(nanoseconds: UInt64(sim * 1_000_000))
            return (Self.simulatedOutput, Date().timeIntervalSince(t0) * 1000)
        }
        try Task.checkCancellation()
        try await gate.acquire(priority: .review)
        do {
            Self.countRequest()
            try await Self.ensureServer(for: model)
            let target = targetLocale
            let out = Self.clean(try await call(model: model, text: TranslationInput.normalizeAmounts(text),
                                                prompt: Self.literalPrompt(target: target),
                                                temperature: PromptLibrary.params.translation.temperature,
                                                maxTokens: PromptLibrary.params.translation.maxTokens))
            await gate.release()
            guard !out.isEmpty else { throw LLMError.empty }
            return (out, Date().timeIntervalSince(t0) * 1000)
        } catch {
            await gate.release()
            throw error
        }
    }

    /// F2 真重译：绕过翻译缓存 / 单飞，直接用更严格提示词重打一次模型（定稿校验失败后的重试用）。
    /// 走独立的 gate + busy 计数（不挡翻译并发上限），不写缓存；模拟延迟模式下按原模拟输出返回。
    public func translateStrict(_ text: String) async throws -> (String, Double) {
        let t0 = Date()
        let sim = Self.simulatedLatencyMs
        if sim > 0 {
            try await Task.sleep(nanoseconds: UInt64(sim * 1_000_000))
            return (Self.simulatedOutput, Date().timeIntervalSince(t0) * 1000)
        }
        try Task.checkCancellation()
        fireTranslationStart(.final)
        bumpBusy(1)
        defer { bumpBusy(-1) }
        try await gate.acquire(priority: .final)
        do {
            Self.countRequest()
            try await Self.ensureServer(for: model)
            Log.write("llm: 定稿严格重译（绕过翻译缓存，strictPrompt） \(String(text.prefix(24)))")
            let target = targetLocale
            let out = Self.clean(try await call(model: model, text: TranslationInput.normalizeAmounts(text),
                                                prompt: Self.strictPrompt(target: target),
                                                temperature: PromptLibrary.params.strictRetry.temperature,
                                                maxTokens: PromptLibrary.params.strictRetry.maxTokens(forTextLength: text.count)))
            await gate.release()
            guard !out.isEmpty else { throw LLMError.empty }
            return (out, Date().timeIntervalSince(t0) * 1000)
        } catch {
            await gate.release()
            throw error
        }
    }

    /// 预览只翻译稳定最近子句：超长 partial 截到末尾 80 字符，并优先从子句边界开始。
    public static func previewSource(_ text: String, maxChars: Int = 80) -> String {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard maxChars > 0 else { return "" }
        guard s.count > maxChars else { return s }
        let start = s.index(s.endIndex, offsetBy: -maxChars)
        var tail = s[start...]
        if s[s.index(before: start)].isASCII, s[s.index(before: start)].isLetter,
           s[start].isLetter, let space = tail.firstIndex(where: \.isWhitespace) {
            tail = s[space...]
        }
        var result = tail.trimmingCharacters(in: .whitespacesAndNewlines)
        while let cut = CaptionBoundary.cut(result, limit: maxChars * 2, confirmed: result.count) {
            let next = result[cut...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard next.count >= 4 else { break }
            result = next
        }
        return result
    }

    /// 定稿超长源文按子句边界分段（每段 ≤ maxChars），逐段翻译后拼接，避免单次预算被截断。
    public static func splitForFinal(_ text: String, maxChars: Int = 120) -> [String] {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count > maxChars else { return s.isEmpty ? [] : [s] }
        var tail = s
        var parts: [String] = []
        while let cut = CaptionBoundary.cut(tail, limit: maxChars) {
            let part = tail[..<cut].trimmingCharacters(in: .whitespacesAndNewlines)
            if !part.isEmpty { parts.append(part) }
            tail = tail[cut...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if !tail.isEmpty { parts.append(tail) }
        return parts
    }

    private static let previewTokenCap = 96
    private static let finalTokenCap = 192

    private static func finalBudget(for text: String) -> Int {
        min(finalTokenCap, max(96, text.count * 2 + 32))
    }

    /// 真实网络请求 + 分场景 token 预算 + 截断/退化检测 + 数字/时间校验。
    ///  - preview：只译稳定最近子句（≤80 字），max_tokens 固定 ≤96；截断/退化直接抛错由上层隔离；
    ///  - final：按完整源文估算但硬上限 192，超长分段；finish_reason=length 最多一次严格重试，
    ///    仍截断则抛错（不把半句译文上屏，保留已有预览/待补翻状态）。
    private func performNetwork(_ request: TranslationRequest) async throws -> String {
        Self.countRequest()
        try await Self.ensureServer(for: model)
        let target = request.targetLocale.isEmpty ? targetLocale : request.targetLocale
        let fullText = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if request.priority != .preview, fullText.count > 120 {
            let parts = Self.splitForFinal(fullText, maxChars: 120)
            var outs: [String] = []
            for (i, part) in parts.enumerated() {
                var sub = request
                sub.text = part
                sub.maxTokens = min(Self.finalTokenCap, request.maxTokens ?? Self.finalBudget(for: part))
                let out = try await performNetworkSingle(sub, target: target, preview: false,
                                                        partInfo: "\(i + 1)/\(parts.count)")
                outs.append(out)
            }
            return outs.joined(separator: target.hasPrefix("zh") ? "" : " ")
        }
        return try await performNetworkSingle(request, target: target,
                                              preview: request.priority == .preview, partInfo: nil)
    }

    private static let timeScope = PromptLibrary.raw("time-scope-zh-\(PromptLibrary.version).txt")

    static func translationPrompt(for text: String, target: String, context: String) -> String {
        var base = systemPrompt(target: target)
        if target == "zh-Hans", TranslationInput.hasNegatedTimeBound(text) { base += timeScope }
        return systemPromptWithContext(base, context: context)
    }

    private func performNetworkSingle(_ request: TranslationRequest, target: String,
                                      preview: Bool, partInfo: String?) async throws -> String {
        let text = TranslationInput.normalizeAmounts(preview ? Self.previewSource(request.text) : request.text)
        let prompt = Self.translationPrompt(for: text, target: target, context: request.context)
        let cap = preview ? Self.previewTokenCap : Self.finalTokenCap
        let initial = preview
            ? min(Self.previewTokenCap, max(48, request.maxTokens ?? Self.previewTokenCap))
            : min(Self.finalTokenCap, max(96, request.maxTokens ?? Self.finalBudget(for: text)))
        var budget = initial
        var bumped = false
        let tag = preview ? "preview" : "final" + (partInfo.map { "[\($0)]" } ?? "")
        let prefix = String(text.prefix(32)).replacingOccurrences(of: "\n", with: " ")
        func logResult(_ finish: String?, _ note: String = "") {
            TranslationEngine.writeLog("llm: \(tag) sourcePrefix=「\(prefix)」 len=\(text.count) budget=\(budget) bumped=\(bumped) finishReason=\(finish ?? "nil") \(note)")
        }
        var result = try await callWithMeta(model: model, text: text, prompt: prompt, maxTokens: budget, locale: target)
        logResult(result.finishReason)
        if result.finishReason == "length" {
            if !preview {
                let next = min(Self.finalTokenCap, max(budget + 48, budget * 2))
                if next > budget {
                    TranslationEngine.writeLog("llm: \(tag) 译文达到 token 上限（\(budget)）→ 加大预算重试 1 次（上限 \(Self.finalTokenCap)）")
                    budget = next
                    bumped = true
                    result = try await callWithMeta(model: model, text: text, prompt: prompt, maxTokens: budget, locale: target)
                    logResult(result.finishReason, "bumped=true")
                }
            }
            if result.finishReason == "length" {
                TranslationEngine.writeLog("llm: \(tag) 截断丢弃（不显示半句译文）sourcePrefix=「\(prefix)」 len=\(text.count) budget=\(budget) bumped=\(bumped) finishReason=length")
                throw LLMError.truncated
            }
        }
        let firstRaw = Self.clean(result.content)
        guard !firstRaw.isEmpty else { throw LLMError.empty }

        func strictRetry(note: String) async -> String? {
            TranslationEngine.writeLog("llm: \(tag) \(note) → 严格提示词重试 1 次")
            let retryBudget = min(cap, max(96, PromptLibrary.params.strictRetry.maxTokens(forTextLength: text.count)))
            do {
                let r = try await callWithMeta(model: model, text: text,
                                               prompt: Self.strictPrompt(target: target),
                                               temperature: PromptLibrary.params.strictRetry.temperature,
                                               maxTokens: retryBudget, locale: target)
                TranslationEngine.writeLog("llm: \(tag) strict retry budget=\(retryBudget) finishReason=\(r.finishReason ?? "nil")")
                guard r.finishReason != "length" else {
                    TranslationEngine.writeLog("llm: \(tag) 严格重试仍被截断 → 丢弃")
                    return nil
                }
                let cleaned = Self.clean(r.content)
                guard !cleaned.isEmpty else { return nil }
                return cleaned
            } catch is CancellationError {
                return nil
            } catch {
                TranslationEngine.writeLog("llm: \(tag) 严格重试请求失败（\(error)）")
                return nil
            }
        }

        var chosen = firstRaw
        if let problem = TranslationText.languageViolation(source: text, target: chosen, targetLocale: target) {
            if let second = await strictRetry(note: "译文语言校验未通过（\(problem)）"),
               TranslationText.languageViolation(source: text, target: second, targetLocale: target) == nil {
                chosen = second
            } else {
                TranslationEngine.writeLog("llm: \(tag) 严格重试仍不满足语言契约，保留首次结果待上层拒绝")
            }
        }
        if let rep = TranslationText.degenerateRepetition(source: text, target: chosen) {
            if let second = await strictRetry(note: "译文退化重复（\(rep)）"),
               TranslationText.languageViolation(source: text, target: second, targetLocale: target) == nil,
               TranslationText.degenerateRepetition(source: text, target: second) == nil {
                chosen = second
            }
        }
        if let rep = TranslationText.degenerateRepetition(source: text, target: chosen) {
            TranslationEngine.writeLog("llm: \(tag) 译文退化重复丢弃（不显示）sourcePrefix=「\(prefix)」 len=\(text.count) reason=\(rep)")
            throw LLMError.degenerate
        }
        let first = chosen
        // 数字/时间确定性校验（认中文数字/「点半」）只对中文目标启用；其他目标语言只靠提示词约束。
        if !preview, target.hasPrefix("zh"), let problem = Self.numberMismatch(source: text, translation: first) {
            TranslationEngine.writeLog("llm: \(tag) 数字校验未通过（\(problem)）→ 用更严格提示词重试 1 次")
            let retryBudget = min(cap, max(96, PromptLibrary.params.strictRetry.maxTokens(forTextLength: text.count)))
            let retry = try await callWithMeta(model: model, text: text,
                                               prompt: Self.systemPromptWithContext(Self.strictPrompt(target: target), context: request.context),
                                               temperature: PromptLibrary.params.strictRetry.temperature,
                                               maxTokens: retryBudget, locale: target)
            guard retry.finishReason != "length" else {
                TranslationEngine.writeLog("llm: \(tag) 数字校验重试被截断 → 保留首次结果")
                return first
            }
            let second = Self.clean(retry.content)
            guard !second.isEmpty else {
                TranslationEngine.writeLog("llm: \(tag) 重试返回空译文 → 仍用首次结果")
                return first
            }
            if let again = Self.numberMismatch(source: text, translation: second) {
                TranslationEngine.writeLog("llm: \(tag) 数字校验重试后仍未通过（\(again)）→ 仍采用重试结果")
            }
            return second
        }
        return first
    }

    /// 有界上下文只作为系统提示参考，不进入用户原句，降低“把上下文也翻译出来”的风险。
    /// 2026-12-30 真实《老友记》实测：0.8B 看到前句「原文+译文」会把前句译文整句复读到当前句。
    /// 因此上下文仅保留上一句原文/专名参考，并明确要求只译本次用户原句。
    public static func systemPromptWithContext(_ base: String, context: String) -> String {
        let c = context.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty else { return base }
        return base + "\n\n参考上下文（仅用于理解代词/称呼/专名；不要翻译或复述上下文，绝不可把上下文中的句子或译文当作本句答案输出，只翻译用户输入的本句）：\n" + String(c.prefix(360))
    }

    // MARK: Transformer 复核（过程验证第二层，2026-12-28）
    //
    // F1 根因修复：复核不再用「产生译文的同一个 0.8B 自查」——
    // 默认让 4B 模型跑在它自己的 8089 服务端上做独立审校（和翻译的 0.8B/8088 互不抢槽），
    // 翻译开始也不会取消复核；4B 模型文件不存在时才退回当前模型（共用服务端，由 hook 取消保证翻译优先）。

    /// 4B 模型 GGUF 是否在本机模型目录里（复核优先用它）。
    public static var hasReviewBigModel: Bool {
        modelInstalled(.qwen3_4b)
    }

    /// 某个翻译/复核模型的 GGUF 是否在本机（旧目录、模型包目录、内嵌模型均可）。
    public static func modelInstalled(_ model: TranslateTransformerModel) -> Bool {
        RuntimePaths.translateModelFileURL(relativePath: modelFile(for: model)) != nil
    }

    /// 旧复核选择来源（读 UserDefaults `processReviewModel`；单测/探针可注入覆盖，保留兼容）。
    public var reviewChoiceProvider: () -> ProcessReviewModelChoice = { ProcessReviewModelChoice.load() }

    /// 新模型策略：复核阶段独立选择官方/自由版模型（默认官方）；未注入时给旧探针走旧解析。
    public var reviewPreferenceProvider: (() -> ReviewModelPreference?)? = nil
    /// 资源保护快照来源（单测/探针可注入；生产走 ReviewResourcePolicy.cachedSnapshot）。
    public var reviewResourceSnapshotProvider: (() -> ReviewResourceSnapshot)? = nil
    /// 复核服务生命周期测试钩子：非 nil 时只记录期望保留的复核端口（nil=释放全部复核服务）与原因，不真实停进程。
    public var reviewServerReconcileHandler: ((Int?, String) -> Void)? = nil
    /// 复核服务即将被资源生命周期停掉时回调（接线层用于取消在途复核）。
    public var reviewWillStopHandler: (() -> Void)? = nil
    private static let downgradeLogLock = NSLock()
    private static var lastDowngradeLogNote = ""

    /// 旧解析结果（choice + 当前翻译模型 + 4B 文件是否存在）。
    public var reviewResolution: ReviewModelService.Resolution {
        ReviewModelService.current(choice: reviewChoiceProvider(), translationModel: model)
    }

    /// 模型策略解析：只接受显式选中的模型，缺失返回 installed=false（不偷换模型）。
    public func preferredReviewTarget() -> ReviewModelTarget {
        let pref = reviewPreferenceProvider?() ?? ReviewModelPreference.defaultChoice
        let target: TranslateTransformerModel
        switch pref {
        case .sameAsTranslation: target = model
        default: target = pref.fixedModel ?? .qwen3_0_8b
        }
        return ReviewModelTarget(preference: pref, model: target,
                                 isInstalled: Self.modelInstalled(target),
                                 sharesTranslationServer: target == model)
    }

    /// 是否启用新复核模型策略（生产 App 注入；旧单测/探针保持旧矩阵）。
    private var usesPreferenceStrategy: Bool { reviewPreferenceProvider != nil }

    /// 资源保护后的实际复核目标：低内存/低电量/低电量模式/≤8GB 机器时把 4B 自动降为同风格 0.8B。
    /// 旧单测/探针未注入 reviewPreferenceProvider 时保持旧矩阵不降级。
    public func effectiveReviewTarget() -> EffectiveReviewTarget {
        let base = preferredReviewTarget()
        guard usesPreferenceStrategy else {
            return EffectiveReviewTarget(base: base, target: base, downgradedFrom: nil,
                                         downgradeReason: nil, unavailableReason: nil)
        }
        let snap = reviewResourceSnapshotProvider?() ?? ReviewResourcePolicy.cachedSnapshot()
        let resident: Bool
        if ReviewResourcePolicy.isBigModel(base.model) {
            resident = Self.isSpawnedPort(Self.port(for: base.model))
        } else {
            resident = false
        }
        let eff = ReviewResourcePolicy.effectiveTarget(base: base, translationModel: model, snapshot: snap,
                                                      currentlyResident: resident)
        if eff.didDowngrade, let reason = eff.downgradeReason {
            let note = "\(eff.downgradedFrom?.label ?? "4B")→\(eff.target.model.label)（\(reason)）"
            let dedupeKey = "\(eff.downgradedFrom?.label ?? "4B")→\(eff.target.model.label)"
            Self.downgradeLogLock.lock()
            let shouldLog = dedupeKey != Self.lastDowngradeLogNote
            if shouldLog { Self.lastDowngradeLogNote = dedupeKey }
            Self.downgradeLogLock.unlock()
            if shouldLog {
                TranslationEngine.writeLog("procverify: 资源保护自动降级复核模型 \(note)；可用内存 \(String(format: "%.2f", snap.availableGB))GB")
            }
        }
        // 根因修复（B1）：降级/复核目标不再是独立 4B 时，立即释放已拉起的 4B 复核服务并取消续期；
        // 不变量：8090/8089 独立复核服务存在 ⇔ 当前 effective target 确实是该独立服务。
        reconcileReviewResidency(eff)
        return eff
    }

    /// 幂等对账当前复核服务驻留状态：保留当前有效独立复核目标对应的端口，停掉其他复核端口。
    /// 由 effectiveReviewTarget() 与管线周期巡检共同调用（不依赖“下一次复核”或空闲 180s 才发现降级）。
    private let reconcileLock = NSLock()
    private var lastReconcileAt: TimeInterval = 0
    public func reconcileReviewResources(force: Bool = false) {
        guard usesPreferenceStrategy else { return }
        let now = Date().timeIntervalSince1970
        reconcileLock.lock()
        let due = force || (now - lastReconcileAt >= 2.0)
        if due { lastReconcileAt = now }
        reconcileLock.unlock()
        guard due else { return }
        _ = effectiveReviewTarget()
    }

    private func reconcileReviewResidency(_ eff: EffectiveReviewTarget) {
        let desired: TranslateTransformerModel? = {
            guard eff.target.isInstalled, !eff.target.sharesTranslationServer else { return nil }
            return eff.target.model
        }()
        let desiredPort = desired.map { Self.port(for: $0) }
        let reason: String
        if let reason0 = eff.downgradeReason {
            reason = "资源保护降级复核模型（\(reason0)）"
        } else if eff.target.sharesTranslationServer {
            reason = "复核改用共享服务（\(eff.target.model.label)）"
        } else {
            reason = "复核模型 \(eff.target.model.label)"
        }
        if let hook = reviewServerReconcileHandler {
            if desiredPort == nil { reviewWillStopHandler?() }
            hook(desiredPort, reason)
        } else {
            if Self.hasSpawnedReviewServers(except: desiredPort) { reviewWillStopHandler?() }
            Self.shutdownReviewServers(except: desiredPort, reason: reason)
        }
    }

    /// 复核实际使用的模型（含资源保护自动降级 4B→同风格 0.8B）。
    public var reviewModel: TranslateTransformerModel {
        usesPreferenceStrategy ? effectiveReviewTarget().target.model : reviewResolution.model
    }

    /// 用户当前选择的复核模型（不随瞬时内存压力变化）：用于设置页“当前复核”展示与选择独立性契约。
    /// 实际执行仍以 `effectiveReviewTarget()` 为准，避免把容量降级写成用户改了设置。
    public var configuredReviewModel: TranslateTransformerModel {
        usesPreferenceStrategy ? preferredReviewTarget().model : reviewResolution.model
    }

    /// 复核是否与翻译共用同一个 llama-server（共用时翻译开始要取消在途复核；独立服务端则互不打断）。
    public var reviewSharesTranslationServer: Bool {
        usesPreferenceStrategy ? effectiveReviewTarget().target.sharesTranslationServer : reviewResolution.sharesTranslationServer
    }

    /// 复核用系统提示词（按当前目标语言填语言名；F1 强化：明确只输出 OK 或修正译文）。
    public static func reviewSystemPrompt(target: String) -> String {
        let lang = targetLanguageName(target)
        let base = lang.contains("中文") ? "review-zh" : "review-other"
        let file = "\(base)-\(PromptLibrary.version).txt"
        return PromptLibrary.template(file, vars: ["language": lang])
    }

    /// 复核用 user 消息：携带翻译时的最近对话上下文（仅作参考，不参与输出）。
    public static func reviewUserMessage(source: String, translation: String, context: String = "",
                                         alternate: String = "") -> String {
        let c = context.trimmingCharacters(in: .whitespacesAndNewlines)
        let a = alternate.trimmingCharacters(in: .whitespacesAndNewlines)
        var msg = "原文：\(source)\n译文：\(translation)"
        if !a.isEmpty {
            msg += "\n另一份独立直译（仅供比对，可能有误；不要照抄，也不要把两份机械拼接）：\(a)"
        }
        if !c.isEmpty {
            msg += "\n对话上下文（仅参考理解代词/专名，不要复述或翻译）：\n" + String(c.prefix(360))
        }
        return msg
    }

    /// 复核一条定稿译文：严格使用用户所选复核模型，缺失/未就绪时明确报错，不静默换模型。
    ///  - 不走翻译缓存 / in-flight 合并 / 并发闸门，不计延迟与 auto_fallback 统计；
    ///  - 独立复核服务端不在线时会按需拉起（不抢翻译服务端的槽）；
    ///    与翻译共用同一模型时只做 1s 探活（不额外拉起，翻译优先）；
    ///  - `RTCAP_SIM_TRANSFORMER_MS > 0`（模拟延迟验收）直接抛 `simMode` 跳过，旧验收脚本不受影响。
    /// 返回模型原始回复文本与耗时（毫秒）。
    public func review(source: String, translation: String, context: String = "",
                       alternate: String = "") async throws -> (raw: String, ms: Double) {
        if Self.simulatedLatencyMs > 0 { throw ReviewError.simMode }
        let rm: TranslateTransformerModel
        let separate: Bool
        if usesPreferenceStrategy {
            let target = effectiveReviewTarget().target
            guard target.isInstalled else {
                throw ReviewError.notReady("所选复核模型未安装：\(target.model.label)（请在模型管理安装模型包或改选复核模型）")
            }
            rm = target.model
            separate = !target.sharesTranslationServer
        } else {
            let resolution = reviewResolution
            rm = resolution.model
            separate = !resolution.sharesTranslationServer
        }
        if separate {
            // 根因修复（B1）：只有本次真正要使用独立复核服务时才续期它的空闲计时器；
            // 降级到共享 0.8B 时不得再给 4B 续命（旧实现放在解析模型之前，导致 4B 永不释放）。
            if Self.shouldScheduleReviewIdleShutdown(separate: separate) {
                Self.scheduleReviewIdleShutdown()
            }
            do {
                try await Self.ensureServer(for: rm)
            } catch {
                throw ReviewError.notReady("\(rm.label) 服务未就绪：\(error)")
            }
        } else {
            // 共享翻译服务时，若当前模型解析已经不是独立目标，立即对账释放旧 4B（幂等）。
            if usesPreferenceStrategy { reconcileReviewResources() }
            let port = Self.port(for: rm)
            guard await Self.portReady(port, timeout: 1.0) else {
                throw ReviewError.notReady(usesPreferenceStrategy
                    ? "所选复核模型 \(rm.label) 与翻译共用服务，翻译服务尚未就绪（不自动改用其他模型）"
                    : "健康检查 1s 未通过")
            }
        }
        try Task.checkCancellation()
        let target = targetLocale
        let maxTokens = PromptLibrary.params.review.maxTokens(forTextLength: translation.count)
        let t0 = Date()
        // B3 统一调度契约：复核若与翻译共享同一个 llama-server（降级到 0.8B），必须与主翻译/预览/
        // 直译/严格重译共用同一个 LLMGate，以 .review 最低优先级排队；绝不绕过闸门直接打共享端口。
        let priority = Self.reviewGatePriority(sharesTranslationServer: !separate)
        var acquiredSharedGate = false
        if let priority {
            try await gate.acquire(priority: priority)
            acquiredSharedGate = true
            if Task.isCancelled {
                await gate.release()
                throw CancellationError()
            }
        }
        do {
            let raw = try await call(model: rm,
                                     text: Self.reviewUserMessage(source: source, translation: translation,
                                                                  context: context, alternate: alternate),
                                     prompt: Self.reviewSystemPrompt(target: target),
                                     temperature: PromptLibrary.params.review.temperature, maxTokens: maxTokens, protectNames: false)
            if acquiredSharedGate { await gate.release() }
            return (raw, Date().timeIntervalSince(t0) * 1000)
        } catch {
            if acquiredSharedGate { await gate.release() }
            throw error
        }
    }

    /// 统一闸门优先级契约：共享翻译服务时必须走 .review（最低）；独立复核服务端由 ProcessReviewer 串行。
    internal static func reviewGatePriority(sharesTranslationServer: Bool) -> TranslationPriority? {
        sharesTranslationServer ? .review : nil
    }

    // MARK: 数字 / 时间确定性校验

    /// 从原文里提取「时间」和「数字」token，检查译文有没有保留等价表达。
    ///
    /// 规则（2026-12-27，针对 0.8B 把 3:30 译成「三点整 / 三点开始」丢「半」）：
    ///  1) 时间 token `H:MM`（如 3:30、15:05）。译文满足其一即通过：
    ///     · 原样数字：`3:30`、`3：30`、`03:30`（也接受 12 小时制写法：15:30 → 3:30）；
    ///     · 中文时刻：小时（中文数字/阿拉伯数字，2 点也认「两点」；13–23 点也认减 12 的写法）
    ///       后面跟「点 / 时」，再跟分钟：`半`（30 分）/ `三十` / `30` / `30分` …；
    ///       整点（:00）只要求出现「H点 / H时」。
    ///  2) 其余数字 token `\d+(\.\d+)?`（排除已经按时间匹配掉的数字）：译文里必须出现同样的
    ///     数字串（`10`、`3.5`）或它的中文写法（`十`、`三`）；2 也认「两」。小数只认字面。
    /// 只做「有没有」的确定性检查，不判语序 —— 宁可宽松放过，也不误报正常译文。
    /// 不通过返回一句原因（写日志用）；通过返回 nil。
    public static func numberMismatch(source: String, translation: String) -> String? {
        let source = TranslationInput.normalizeAmounts(source)
        let ns = source as NSString
        let t = translation
        guard let timeRe = try? NSRegularExpression(pattern: #"(\d{1,2})[:：](\d{2})"#) else { return nil }
        let timeMatches = timeRe.matches(in: source, range: NSRange(location: 0, length: ns.length))
        var timeRanges: [NSRange] = []
        for m in timeMatches {
            timeRanges.append(m.range)
            let h = Int(ns.substring(with: m.range(at: 1))) ?? 0
            let mm = Int(ns.substring(with: m.range(at: 2))) ?? 0
            if h > 23 || mm > 59 { continue }
            if !containsTime(t, hour: h, minute: mm) {
                return "时间 \(h):\(String(format: "%02d", mm)) 在译文里没有对应表达"
            }
        }
        guard let numRe = try? NSRegularExpression(pattern: #"\d+(?:\.\d+)?"#) else { return nil }
        for m in numRe.matches(in: source, range: NSRange(location: 0, length: ns.length)) {
            if timeRanges.contains(where: { NSLocationInRange(m.range.location, $0) }) { continue }
            let token = ns.substring(with: m.range)
            if containsNumber(token, in: t) { continue }
            return "数字 \(token) 在译文里没有对应表达"
        }
        return nil
    }

    private static func containsNumber(_ token: String, in t: String) -> Bool {
        if t.contains(token) { return true }
        if token.contains(".") { return false }   // 小数只认字面
        guard let n = Int(token), n >= 0, n < 10000 else { return false }
        if t.contains(chineseNumeral(n)) { return true }
        if n == 2, t.contains("两") { return true }
        return false
    }

    private static func containsTime(_ t: String, hour h: Int, minute m: Int) -> Bool {
        // 1) 数字写法（含 12 小时制换算）
        var hours = [h]
        let h12 = h % 12 == 0 ? 12 : h % 12
        if h12 != h { hours.append(h12) }
        for hh in hours {
            let mm = String(format: "%02d", m)
            for sep in [":", "："] {
                if t.contains("\(hh)\(sep)\(mm)") { return true }
                if t.contains(String(format: "%02d", hh) + sep + mm) { return true }
            }
        }
        // 2) 中文时刻写法
        var hForms: [String] = []
        for hh in hours {
            hForms.append(chineseNumeral(hh))
            hForms.append("\(hh)")
        }
        if hours.contains(2) { hForms.append("两") }
        var mForms: [String] = []
        if m > 0 {
            let zhM = chineseNumeral(m)
            mForms = [zhM, "\(m)", String(format: "%02d", m), "\(zhM)分", "\(m)分"]
            if m == 30 { mForms.append("半") }
        }
        let chars = Array(t)
        func matches(_ start: Int, _ f: String) -> Bool {
            let fc = Array(f)
            guard start >= 0, start + fc.count <= chars.count else { return false }
            return Array(chars[start..<(start + fc.count)]) == fc
        }
        for hf in hForms {
            for sep in ["点", "时"] {
                let key = Array(hf + sep)
                guard chars.count >= key.count else { continue }
                for i in 0...(chars.count - key.count) where Array(chars[i..<(i + key.count)]) == key {
                    if m == 0 { return true }   // 整点：H点 / H时 即可
                    var j = i + key.count
                    // 「三点零五分」里的「零 / 0」
                    if m < 10, j < chars.count, chars[j] == "零" || chars[j] == "0" { j += 1 }
                    for mf in mForms where matches(j, mf) { return true }
                }
            }
        }
        return false
    }

    /// 0–9999 的基础中文数字（十 / 百 / 千），够校验数字与时间用：30 → 三十，15 → 十五，3 → 三。
    public static func chineseNumeral(_ n: Int) -> String {
        let digits = ["零", "一", "二", "三", "四", "五", "六", "七", "八", "九"]
        guard n > 0, n < 10000 else { return n == 0 ? "零" : "\(n)" }
        if n < 10 { return digits[n] }
        if n < 20 { return "十" + (n % 10 == 0 ? "" : digits[n % 10]) }
        if n < 100 {
            let tens = n / 10, ones = n % 10
            return digits[tens] + "十" + (ones == 0 ? "" : digits[ones])
        }
        if n < 1000 {
            let h = n / 100, rest = n % 100
            if rest == 0 { return digits[h] + "百" }
            if rest < 10 { return digits[h] + "百零" + digits[rest] }
            if rest < 20 { return digits[h] + "百一十" + (rest % 10 == 0 ? "" : digits[rest % 10]) }
            return digits[h] + "百" + chineseNumeral(rest)
        }
        let th = n / 1000, rest = n % 1000
        if rest == 0 { return digits[th] + "千" }
        if rest < 100 { return digits[th] + "千零" + chineseNumeral(rest) }
        return digits[th] + "千" + chineseNumeral(rest)
    }

    // MARK: HTTP

    private func call(model: TranslateTransformerModel, text: String,
                      prompt: String = LocalLLMTranslator.systemPrompt,
                      temperature: Double? = nil, maxTokens: Int? = nil,
                      protectNames: Bool = true) async throws -> String {
        try await callWithMeta(model: model, text: text, prompt: prompt,
                               temperature: temperature, maxTokens: maxTokens, protectNames: protectNames, review: !protectNames).content
    }

    private struct CallResult {
        let content: String
        let finishReason: String?
    }

    private func callWithMeta(model: TranslateTransformerModel, text: String,
                              prompt: String = LocalLLMTranslator.systemPrompt,
                              temperature: Double? = nil, maxTokens: Int? = nil,
                              protectNames: Bool = true, locale: String? = nil, review: Bool = false) async throws -> CallResult {
        let names = protectNames ? PersonalNames.inSource(text) : nil
        let locale = locale ?? targetLocale
        if names?.onlyNames == true { return CallResult(content: text, finishReason: "stop") }
        let temperature = temperature ?? PromptLibrary.params.translation.temperature
        let maxTokens = maxTokens ?? PromptLibrary.params.translation.maxTokens
        let port = Self.port(for: model)
        guard let url = URL(string: "http://127.0.0.1:\(port)/v1/chat/completions") else {
            throw LLMError.badURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = PromptLibrary.params.translation.timeoutSeconds
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(Self.key(for: model))", forHTTPHeaderField: "Authorization")
        var body: [String: Any] = [
            "model": model.serverModelID,
            "messages": [
                ["role": "system", "content": prompt],
                ["role": "user", "content": names?.input ?? text],
            ],
            "temperature": temperature,
            "max_tokens": maxTokens,
            "stream": false,
            "chat_template_kwargs": ["enable_thinking": false],
        ]
        // Translation often needs to repeat a name, digit or pronoun from
        // the input. Novelty penalties can force an invented continuation.
        // Retain the reviewer's original sampling settings.
        if review {
            body["repeat_penalty"] = 1.08
            body["frequency_penalty"] = 0.15
            body["presence_penalty"] = 0.1
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            throw LLMError.http(code, String(data: data, encoding: .utf8) ?? "")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let msg = choices.first?["message"] as? [String: Any],
              let content = msg["content"] as? String else {
            throw LLMError.empty
        }
        let finish = choices.first?["finish_reason"] as? String
        if let names, finish != "length" {
            if let restored = names.restore(content) {
                return CallResult(content: restored, finishReason: finish)
            }
            // Retry a lost marker once with target-language aliases when available.
            // Neither a damaged marker nor a guessed name may escape this call.
            try Task.checkCancellation()
            let alternate = names.encoded(for: locale)
            let useAliases = alternate != names.input
            let retry = try await callWithMeta(model: model, text: useAliases ? alternate : text, prompt: prompt,
                                               temperature: 0, maxTokens: maxTokens, protectNames: false)
            if useAliases {
                guard let restored = names.restore(retry.content, for: locale) else { throw LLMError.empty }
                return CallResult(content: restored, finishReason: retry.finishReason)
            }
            guard names.excludingNames(from: retry.content) != nil else { throw LLMError.empty }
            return retry
        }
        return CallResult(content: content, finishReason: finish)
    }

    /// 清掉首尾空白与成对引号（模型偶尔会自带引号）。
    /// 根因修复（RC-3）：多行输出不再按首个换行静默截断（会把半句译文当完整译文上屏）；
    /// 去掉空行后以空格拼接保留全部内容。
    public static func clean(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        for q in ["\"", "“", "”", "「", "」"] {
            if t.hasPrefix(q) && t.hasSuffix(q) && t.count > q.count * 2 {
                t = String(t.dropFirst(q.count).dropLast(q.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let lines = t.split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return TranslationText.subtitleContent(lines.joined(separator: " "))
    }

    // MARK: 本机 llama-server 管理

    private static let lock = NSLock()
    /// 本进程拉起的 llama-server（按端口记，避免重复拉起）
    private static var spawned: [Int: Process] = [:]
    /// 当前翻译引擎正在用的模型（P2-3：避免关复核时误杀翻译用的 4B 服务 8089）
    private static var currentTranslationModel: TranslateTransformerModel = .qwen3_0_8b
    /// 复核空闲自动停 4B 的计时（P2-3）
    public static let reviewIdleTimeout: TimeInterval = 180
    private static var reviewIdleGeneration = 0
    private static var reviewIdleWorkItem: DispatchWorkItem?
    /// llama-server 日志私有目录（P2-3：~/Library/Application Support/RealtimeCap/logs，目录 0700、文件 0600）
    public static func llamaLogURL(port: Int) -> URL {
        let dir: URL
        if let override = ProcessInfo.processInfo.environment["RTCAP_LLAMA_LOG_DIR"], !override.isEmpty {
            dir = URL(fileURLWithPath: override)
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            dir = base.appendingPathComponent("RealtimeCap", isDirectory: true)
                .appendingPathComponent("logs", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        return dir.appendingPathComponent("llama-\(port).log")
    }

    public static func port(for model: TranslateTransformerModel) -> Int {
        switch model {
        case .qwen3_0_8b: return port8088
        case .qwen3_4b: return port8089
        case .qwen3_4b_official: return port8090
        case .qwen3_0_8b_uncensored: return port8091
        }
    }

    public static func key(for model: TranslateTransformerModel) -> String {
        switch model {
        case .qwen3_0_8b: return key8088
        case .qwen3_4b: return key8089
        case .qwen3_4b_official: return processReviewKey8090
        case .qwen3_0_8b_uncensored: return processReviewKey8091
        }
    }

    /// 单次健康检查：/health 返回 200 算就绪。
    /// 超时 2s → 5s（2026-12-27：高负载时 2s 探活被当成「没起」，于是又拉起一个 llama-server）。
    public static func portReady(_ port: Int, timeout: TimeInterval = 5) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/health") else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        return http.statusCode == 200
    }

    /// 探活 + 重试 2 次（每次都按 5s 超时）。
    public static func probeHealthy(_ port: Int) async -> Bool {
        if await portReady(port) { return true }
        for _ in 0..<2 {
            try? await Task.sleep(nanoseconds: 400_000_000)
            if Task.isCancelled { return false }
            if await portReady(port) { return true }
        }
        return false
    }

    /// TCP 连接探测：端口上有没有进程在监听（不依赖 /health 回得快不快）。
    public static func portListening(_ port: Int, timeout: TimeInterval = 0.5) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port)).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let r = withUnsafeMutablePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if r == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&pfd, 1, Int32(timeout * 1000)) > 0 else { return false }
        var err: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) == 0 else { return false }
        return err == 0
    }

    /// 请求 /v1/models 检查服务是否接受本应用的 key（返回 HTTP 状态码；连不上返回 nil）。
    /// 用于在复用“端口已有服务”前发现旧孤儿 llama-server 的 401，不再等业务请求才报错。
    public static func serverAuthorizationStatus(port: Int, key: String, timeout: TimeInterval = 2) async -> Int? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/v1/models") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else { return nil }
        return http.statusCode
    }

    public static func serverAuthorized(port: Int, key: String, timeout: TimeInterval = 2) async -> Bool {
        await serverAuthorizationStatus(port: port, key: key, timeout: timeout) == 200
    }

    /// 指定模型服务端口当前监听进程的物理内存占用（RSS 合计，MB）；未运行返回 0。
    /// 设置 › 验证页「复核模型内存」显示用。
    public static func serverMemoryMB(for model: TranslateTransformerModel) -> Double {
        let port = Self.port(for: model)
        var totalKB = 0.0
        for p in listeningProcesses(port: port) where p.uid == getuid() {
            let ps = Process()
            ps.executableURL = URL(fileURLWithPath: "/bin/ps")
            ps.arguments = ["-p", "\(p.pid)", "-o", "rss="]
            let out = Pipe()
            ps.standardOutput = out
            ps.standardError = FileHandle.nullDevice
            guard (try? ps.run()) != nil else { continue }
            let d = out.fileHandleForReading.readDataToEndOfFile()
            ps.waitUntilExit()
            if let kb = Double((String(data: d, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)) {
                totalKB += kb
            }
        }
        return totalKB / 1024.0
    }

    /// 等待端口真正释放（终止旧进程后避免立刻 spawn 撞 address in use）。
    private static func waitPortClosed(_ port: Int, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !portListening(port) { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return !portListening(port)
    }

    /// 列出监听该端口的本用户进程 (pid, 命令)。
    private static func listeningProcesses(port: Int) -> [(pid: Int32, command: String, uid: UInt32)] {
        let lsof = Process()
        lsof.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        lsof.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-t"]
        let out = Pipe()
        lsof.standardOutput = out
        lsof.standardError = FileHandle.nullDevice
        do { try lsof.run() } catch { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        lsof.waitUntilExit()
        let pids = String(data: data, encoding: .utf8)?
            .split(whereSeparator: { $0.isWhitespace })
            .compactMap { Int32($0) } ?? []
        var result: [(pid: Int32, command: String, uid: UInt32)] = []
        for pid in pids {
            let ps = Process()
            ps.executableURL = URL(fileURLWithPath: "/bin/ps")
            ps.arguments = ["-p", "\(pid)", "-o", "uid=,command="]
            let pOut = Pipe()
            ps.standardOutput = pOut
            ps.standardError = FileHandle.nullDevice
            guard (try? ps.run()) != nil else { continue }
            let d = pOut.fileHandleForReading.readDataToEndOfFile()
            ps.waitUntilExit()
            let line = (String(data: d, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard let sp = line.firstIndex(of: " "), let uid = UInt32(line[..<sp]) else { continue }
            result.append((pid, String(line[sp...]).trimmingCharacters(in: .whitespaces), uid))
        }
        return result
    }

    /// 清理本应用历史遗留的孤儿复核 llama-server（仅限本用户、命令含 llama-server + 同端口 + `--api-key rtcap-`）。
    /// 用户自己的其他 llama-server 不自动终止；返回是否清掉了至少一个。
    private static func killStaleReviewListener(port: Int) -> Bool {
        var killed = false
        for p in listeningProcesses(port: port) where p.uid == getuid() {
            let cmd = p.command
            guard cmd.contains("llama-server"),
                  cmd.contains("--port \(port)"),
                  cmd.contains("--api-key rtcap-") else { continue }
            TranslationEngine.writeLog("llm: 发现旧孤儿复核服务 port=\(port) pid=\(p.pid) 鉴权不一致，清理后重启")
            kill(p.pid, SIGTERM)
            usleep(300_000)
            if kill(p.pid, 0) == 0 { kill(p.pid, SIGKILL) }
            killed = true
        }
        return killed
    }

    /// 端口有服务但鉴权不一致（旧孤儿随机 key / 其他服务占用）时的根因恢复：
    /// - 8088（可能是用户自己常驻的 0.8B 服务）：绝不自动杀，直接报清楚原因；
    /// - 8089/8090/8091（本应用自管复核端口）：清理本应用旧孤儿或自己拉起的旧进程，等端口释放后重新拉起并验鉴权。
    private static func recoverUnauthorizedServer(for model: TranslateTransformerModel) async throws {
        let port = port(for: model)
        TranslationEngine.writeLog("llm: 端口 \(port) 鉴权不一致（401），开始恢复")
        if port == port8088 {
            throw LLMError.serverNotReady("端口 8088 已有 llama-server 但鉴权不一致（HTTP 401）：不会自动终止外部/用户服务；请关闭占用 8088 的旧进程，或设置 RTCAP_LOOPBACK_KEY_8088 与之一致后重启应用")
        }
        lock.lock()
        let own = spawned[port]
        lock.unlock()
        if let own, own.isRunning {
            terminateSpawned(port: port, reason: "端口鉴权不一致，重启本应用复核服务")
            _ = await waitPortClosed(port, timeout: 2.0)
        }
        if portListening(port) {
            let killed = killStaleReviewListener(port: port)
            if !killed {
                throw LLMError.serverNotReady("端口 \(port) 被非本应用进程占用且鉴权失败（HTTP 401），未自动终止；请关闭该进程后重试")
            }
            if !(await waitPortClosed(port, timeout: 3.0)) {
                throw LLMError.serverNotReady("端口 \(port) 旧孤儿进程已清理但端口 3s 内未释放")
            }
        }
        let proc = try spawnIfNeeded(for: model)
        let k = key(for: model)
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            if await portReady(port) {
                if await serverAuthorized(port: port, key: k) { return }
                TranslationEngine.writeLog("llm: 重启后的端口 \(port) 仍未通过鉴权，继续等待")
            }
            if let proc, !proc.isRunning {
                terminateSpawned(port: port, reason: "进程提前退出 code=\(proc.terminationStatus)")
                throw LLMError.serverNotReady("重启 llama-server(\(port)) 提前退出（code \(proc.terminationStatus)）")
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        if proc != nil { terminateSpawned(port: port, reason: "鉴权恢复等待 120s 超时") }
        throw LLMError.serverNotReady("端口 \(port) 重启 llama-server 后 120s 内未就绪")
    }

    /// 确保端口上可用的服务不只是 /health 200，还必须接受本应用 key。
    private static func verifyOrRecoverAuthorized(model: TranslateTransformerModel) async throws {
        let port = Self.port(for: model)
        let k = key(for: model)
        for attempt in 0..<3 {
            let status = await serverAuthorizationStatus(port: port, key: k, timeout: 2)
            if status == 200 { return }
            if status == 401 || status == 403 {
                try await recoverUnauthorizedServer(for: model)
                return
            }
            if attempt < 2 {
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
        throw LLMError.serverNotReady("端口 \(port) 已监听，但无法确认本应用鉴权（/v1/models 无 200 响应）")
    }

    /// 模型的 GGUF 相对路径（相对 翻译模型/）。模型页「模型文件」清单（LocalModelFiles）也用它，别另抄一份。
    public static func modelFile(for model: TranslateTransformerModel) -> String {
        model.relativeModelFile
    }

    /// 确保对应模型的 llama-server 可用（2026-12-27 重写，修「高负载下重复拉起 llama-server」）：
    ///  1) 先探活（5s 超时，最多 3 次）；
    ///  2) 还不通就看端口上是否已有进程在监听 —— 有就等它 /health 就绪并复用（日志「复用已有服务」），不再另起；
    ///  3) 端口确实没人监听，才自己用 翻译模型/ 里的 GGUF 拉起（最多等 120s）；
    ///     期限内没就绪、或进程提前退出 → 清掉自己拉起的子进程并记原因。
    public static func ensureServer(for model: TranslateTransformerModel) async throws {
        let port = Self.port(for: model)
        lock.lock()
        let liveOwned = Set(spawned.values.map { $0.processIdentifier })
        lock.unlock()
        LlamaServerSupervisor.cleanupStaleLedger(reason: "拉起 llama-server 前清理遗留",
                                                 currentKeys: [port: key(for: model)],
                                                 excludePIDs: liveOwned)
        // P2-3：先快速看健康（1s）；端口在监听但还在加载时直接进入「复用已有服务」轮询，
        // 不再先做 3×5s 的 probeHealthy 把首次 4B 冷启动复核的 25s 预算耗光。
        if await portReady(port, timeout: 1.0) {
            try await verifyOrRecoverAuthorized(model: model)
            return
        }
        if portListening(port) {
            TranslationEngine.writeLog("llm: 复用已有服务 port=\(port)（端口已监听，等 /health 就绪，不再另起进程）")
            let deadline = Date().addingTimeInterval(120)
            while Date() < deadline {
                if await portReady(port, timeout: 2.0) {
                    // 根因修复：健康检查通过不代表 key 一致；必须先验 /v1/models，401 则恢复/报错。
                    try await verifyOrRecoverAuthorized(model: model)
                    return
                }
                do { try await Task.sleep(nanoseconds: 500_000_000) } catch {
                    // 被取消（例如外层超时）：等待中止。进程不是我们起的，不用管。
                    throw error
                }
            }
            throw LLMError.serverNotReady("port \(port) 已有服务在监听，但 120s 内 /health 未就绪（复用已有服务失败）")
        }
        let proc = try spawnIfNeeded(for: model)
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            if await portReady(port) {
                try await verifyOrRecoverAuthorized(model: model)
                return
            }
            if let proc, !proc.isRunning {
                terminateSpawned(port: port, reason: "进程提前退出 code=\(proc.terminationStatus)")
                let logPath = llamaLogURL(port: port).path
                throw LLMError.serverNotReady("llama-server(\(port)) 启动后提前退出（code \(proc.terminationStatus)），见 \(logPath)")
            }
            do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch {
                // 被取消（例如外层超时）：等待中止。自己拉起的进程留着继续加载（spawned 表里还记着），下次调用复用。
                throw error
            }
        }
        if proc != nil { terminateSpawned(port: port, reason: "120s 内 /health 未就绪") }
        throw LLMError.serverNotReady("port \(port) 的 llama-server 120s 内未就绪")
    }

    /// 同步段：加锁检查并拉起服务（锁只在同步函数里拿，避免在 async 上下文里锁 NSLock）。
    /// 本次真的新起了进程就返回它；已有本进程拉起的在跑则返回 nil。
    @discardableResult
    private static func spawnIfNeeded(for model: TranslateTransformerModel) throws -> Process? {
        let port = Self.port(for: model)
        // 根因修复（B1）：独立 4B 复核服务启动前做容量准入；低内存/低电量/≤8GB 机器不再新拉起 4B，
        // 即使调用方仍持有旧的 4B 目标，也必须先重新解析到降级目标。
        lock.lock()
        let translationModel = currentTranslationModel
        lock.unlock()
        if model != translationModel, ReviewResourcePolicy.isBigModel(model) {
            let snap = ReviewResourcePolicy.cachedSnapshot(forceRefresh: true)
            if let reason = ReviewResourcePolicy.admissionFailure(for: model, translationModel: translationModel, snapshot: snap) {
                throw LLMError.serverNotReady(reason)
            }
        }
        lock.lock()
        defer { lock.unlock() }
        if spawned[port]?.isRunning == true { return nil }
        guard let binary = RuntimePaths.llamaServerBinary else {
            throw LLMError.serverNotReady("找不到 llama-server（~/LocalEngines/llama-b13171/llama-server）")
        }
        guard let gguf = RuntimePaths.translateModelFileURL(relativePath: modelFile(for: model)) else {
            throw LLMError.serverNotReady("模型未安装：\(model.label)（缺少 \(modelFile(for: model))，请安装模型包或改选模型）")
        }
        let p = Process()
        p.executableURL = binary
        p.arguments = [
            "-m", gguf.path,
            "-c", (model == .qwen3_0_8b || model == .qwen3_0_8b_uncensored) ? "8192" : "4096",
            "-t", "6", "-ngl", "99",
            "--host", "127.0.0.1", "--port", "\(port)",
            "--alias", model.serverModelID, "--reasoning", "off",
            "--api-key", key(for: model), "--no-webui",
        ]
        // P0-1/P1-1：降 LLM 服务调度优先级，减少与 1.7B 流式 ASR 抢 CPU/GPU；线程 4B 用 4 线程。
        p.qualityOfService = .utility
        let logURL = llamaLogURL(port: port)
        // 每次重新拉起先截断旧日志，权限 0600（同机其他用户不可读）
        FileManager.default.createFile(atPath: logURL.path, contents: nil,
                                       attributes: [.posixPermissions: 0o600])
        if let fh = try? FileHandle(forWritingTo: logURL) {
            try? fh.truncate(atOffset: 0)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logURL.path)
            p.standardOutput = fh
            p.standardError = fh
        }
        do {
            try p.run()
            spawned[port] = p
            LlamaServerSupervisor.recordSpawn(pid: p.processIdentifier, port: port,
                                              modelPath: gguf.path, key: key(for: model))
            LlamaServerSupervisor.installWatchdog(port: port, serverPID: p.processIdentifier)
            TranslationEngine.writeLog("llm: llama-server 已拉起 port=\(port) pid=\(p.processIdentifier) model=\(model.serverModelID)")
            return p
        } catch {
            throw LLMError.serverNotReady("拉起 llama-server(\(port)) 失败：\(error)")
        }
    }

    /// 清理本进程自己拉起、却没能在期限内就绪的 llama-server，并记下原因。
    /// 复核空闲 N 秒自动停 4B 服务端（每次复核开始重新计时；P2-3）。
    /// 复核空闲计时契约：只有实际使用独立复核服务的目标才续期；共享翻译服务（降级 0.8B）绝不续期 4B idle。
    internal static func shouldScheduleReviewIdleShutdown(separate: Bool) -> Bool { separate }

    private static func scheduleReviewIdleShutdown() {
        lock.lock()
        reviewIdleGeneration += 1
        let gen = reviewIdleGeneration
        reviewIdleWorkItem?.cancel()
        let item = DispatchWorkItem {
            lock.lock()
            let stillCurrent = (gen == reviewIdleGeneration)
            if stillCurrent { reviewIdleWorkItem = nil }
            lock.unlock()
            if stillCurrent {
                shutdownReviewServer(reason: "复核空闲 \(Int(reviewIdleTimeout))s，停 4B 服务释放内存")
            }
        }
        reviewIdleWorkItem = item
        lock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + reviewIdleTimeout, execute: item)
    }

    internal static func hasSpawnedReviewServers(except desiredPort: Int?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let translationPort = port(for: currentTranslationModel)
        let reviewPorts = [port8089, port8090, port8091, port8088]
        return reviewPorts.contains { p in
            p != translationPort && p != desiredPort && spawned[p]?.isRunning == true
        }
    }

    /// B1 容量迟滞判断：该端口上是否已有本应用拉起的服务在运行（决定 4B 用启动门槛还是驻留门槛）。
    internal static func isSpawnedPort(_ targetPort: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return spawned[targetPort]?.isRunning == true
    }

    /// 退出应用 / 关闭复核 / 切到非 Transformer 通道 / 空闲超时时，停掉本进程为复核拉起的 4B 服务端。
    /// 不碰用户原本就在跑的 0.8B 服务；若当前翻译模型本身是 4B（共用 8089），也不能停（翻译还要用）。
    public static func shutdownReviewServer(reason: String = "退出应用") {
        shutdownReviewServers(except: nil, reason: reason)
    }

    /// 只保留 `desiredPort`（当前有效独立复核目标）的复核服务，其余复核端口全部停掉并释放。
    /// `desiredPort == nil` 表示当前复核不再需要任何独立服务（降级/共享/关闭）→ 取消空闲计时并停全部复核端口。
    internal static func shutdownReviewServers(except desiredPort: Int?, reason: String) {
        lock.lock()
        let translationPort = port(for: currentTranslationModel)
        var reviewPorts = [port8089, port8090, port8091, port8088].filter {
            $0 != translationPort && $0 != desiredPort
        }
        if desiredPort == nil {
            reviewIdleGeneration += 1
            reviewIdleWorkItem?.cancel()
            reviewIdleWorkItem = nil
        }
        var toStop: [(Int, Process)] = []
        for port in reviewPorts {
            if let p = spawned.removeValue(forKey: port) { toStop.append((port, p)) }
        }
        if !toStop.isEmpty {
            // 切换/释放后旧 idle 计时不能按旧时限误停新保留的复核服务。
            reviewIdleGeneration += 1
            reviewIdleWorkItem?.cancel()
            reviewIdleWorkItem = nil
        }
        reviewPorts.removeAll()
        lock.unlock()
        for (port, p) in toStop {
            let pid = p.processIdentifier
            LlamaServerSupervisor.cancelWatchdog(port: port)
            LlamaServerSupervisor.removeRecord(pid: pid)
            guard p.isRunning else { continue }
            p.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) {
                if p.isRunning { kill(pid, SIGKILL) }
            }
            let name = (port == port8089 || port == port8090) ? "4B 复核服务" : "复核服务"
            TranslationEngine.writeLog("llm: 停止 \(name) port=\(port) pid=\(pid)（\(reason)）")
        }
    }

    /// 应用退出时停掉本应用拉起的全部 llama-server（包括翻译端口），外部服务不在 spawned 表绝不碰。
    public static func shutdownAllSpawnedServers(reason: String = "退出应用") {
        lock.lock()
        reviewIdleGeneration += 1
        reviewIdleWorkItem?.cancel()
        reviewIdleWorkItem = nil
        let all = spawned
        spawned.removeAll()
        lock.unlock()
        LlamaServerSupervisor.cancelAllWatchdogs()
        for (port, p) in all {
            let pid = p.processIdentifier
            LlamaServerSupervisor.removeRecord(pid: pid)
            if p.isRunning {
                p.terminate()
                usleep(150_000)
                if p.isRunning { kill(pid, SIGKILL) }
            }
            TranslationEngine.writeLog("llm: 退出清理本次拉起的 llama-server port=\(port) pid=\(pid)（\(reason)）")
        }
        LlamaServerSupervisor.cleanupStaleLedger(reason: reason)
    }

    private static func terminateSpawned(port: Int, reason: String) {
        lock.lock()
        let p = spawned.removeValue(forKey: port)
        lock.unlock()
        guard let p else { return }
        let pid = p.processIdentifier
        LlamaServerSupervisor.cancelWatchdog(port: port)
        LlamaServerSupervisor.removeRecord(pid: pid)
        if p.isRunning { p.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
            if p.isRunning { kill(pid, SIGKILL) }
        }
        TranslationEngine.writeLog("llm: 清理本次拉起的 llama-server port=\(port) pid=\(pid)（\(reason)）")
    }
}

// MARK: - 并发闸门

/// 异步并发闸门：限制同时在途的 Transformer 请求数（`LocalLLMTranslator.maxInFlight`，默认 1，可配 1–2）。
/// 根因修复（RC-3）：按 TranslationPriority 调度（final > preview > review），同优先级 FIFO；
/// 等待者被取消时从队列移除并唤醒取消错误，不占用后续名额。
actor LLMGate {
    private struct Waiter {
        let id: UInt64
        let priority: TranslationPriority
        let continuation: CheckedContinuation<Void, Error>
    }
    private let maxInFlight: Int
    private var active = 0
    private var nextWaiterID: UInt64 = 1
    private var waiters: [Waiter] = []
    private var cancelledIDs: Set<UInt64> = []

    init(maxInFlight: Int = LocalLLMTranslator.maxInFlight) {
        self.maxInFlight = max(1, maxInFlight)
    }

    public func acquire(priority: TranslationPriority = .preview) async throws {
        try Task.checkCancellation()
        if active < maxInFlight {
            active += 1
            return
        }
        let id = nextWaiterID
        nextWaiterID += 1
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                waiters.append(Waiter(id: id, priority: priority, continuation: c))
            }
        } onCancel: {
            Task { await self.cancel(id: id) }
        }
    }

    private func cancel(id: UInt64) {
        cancelledIDs.insert(id)
        guard let idx = waiters.firstIndex(where: { $0.id == id }) else { return }
        let w = waiters.remove(at: idx)
        cancelledIDs.remove(id)
        w.continuation.resume(throwing: CancellationError())
    }

    public func release() {
        while !waiters.isEmpty {
            var bestIdx = 0
            for i in 1..<waiters.count {
                if waiters[i].priority > waiters[bestIdx].priority { bestIdx = i }
            }
            let w = waiters.remove(at: bestIdx)
            if cancelledIDs.remove(w.id) != nil {
                w.continuation.resume(throwing: CancellationError())
                continue
            }
            w.continuation.resume()
            return
        }
        active = max(0, active - 1)
    }
}
