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

        public var description: String {
            switch self {
            case .badURL: return "翻译服务地址无效"
            case .http(let code, let body): return "翻译服务返回 HTTP \(code)：\(body.prefix(120))"
            case .empty: return "翻译服务返回空译文"
            case .serverNotReady(let s): return "翻译服务未就绪：\(s)"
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

    /// 系统提示词（2026-12-27 追加时间/数字/货币约束）。
    /// 起因：0.8B 在实测里稳定把「3:30」译成「三点整」「三点开始开会」，丢掉了「半」；
    /// 4B 同句正确（「下午三点半开始」）。默认模型仍是 0.8B，靠提示词 + 返回后的确定性校验兜住。
    public static let systemPrompt = "你是实时字幕翻译器。把用户输入的一句话翻译成自然、口语化的简体中文。只输出译文，不要解释，不要加引号。"
        + "时间、数字、货币必须原样保留或等价表达：3:30 可以写成 3:30 或 三点半／三点三十分，"
        + "不得省略「半」或「30 分」；其他数字和金额同样不得省略、不得四舍五入。"

    /// 数字/时间校验没过时的更严格重试提示词（只重试 1 次，见 `performNetwork`）。
    public static let strictPrompt = systemPrompt
        + " 特别注意：原文里出现的时间和数字必须在译文里逐一出现 —— 阿拉伯数字可原样保留（如 3:30），"
        + "或写成等价的中文表达（如 三点半、三点三十分）；宁可保留 3:30 这样的阿拉伯数字，也不要写成「三点整」「三点开始」。"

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

    /// 按目标语言生成系统提示词（2026-12-27：以前写死「简体中文」，现在跟主窗口「翻译为」的选择走）。
    /// `zh-Hans` 与历史提示词 `systemPrompt` 逐字一致，老行为不变。
    public static func systemPrompt(target: String) -> String {
        if target == "zh-Hans" { return systemPrompt }
        let name = targetLanguageName(target)
        let base = "你是实时字幕翻译器。把用户输入的一句话翻译成自然、口语化的\(name)。只输出译文，不要解释，不要加引号。"
        if target.hasPrefix("zh") {
            return base + "时间、数字、货币必须原样保留或等价表达：3:30 可以写成 3:30 或 三点半／三点三十分，"
                + "不得省略「半」或「30 分」；其他数字和金额同样不得省略、不得四舍五入。"
        }
        return base + "时间、数字、货币必须原样保留或等价表达，不得省略、不得四舍五入。"
    }

    /// 数字/时间校验没过时的更严格重试提示词（按目标语言）。
    public static func strictPrompt(target: String) -> String {
        if target == "zh-Hans" { return strictPrompt }
        return systemPrompt(target: target) + " 特别注意：原文里出现的时间和数字必须在译文里逐一出现，不得省略或改错。"
    }

    public static let port8088 = 8088
    public static let port8089 = 8089
    /// 本地回环非密凭据说明（B-5）：
    /// 8088 是用户/外部脚本常驻的 0.8B llama-server，沿用既有启动参数里的本机回环 key，
    /// 不是保密凭据（只监听 127.0.0.1，仅用于避免误连）。新起进程优先使用环境变量覆盖。
    public static let legacyLoopbackKey8088 = "llama-b00f3cee65daa9e7c515486c3c9de0c5"
    /// 8089 复核服务每次进程启动随机生成的本地回环 key（不再源码常驻固定值）。
    /// 由 spawnIfNeeded 通过 --api-key 传给本进程拉起的 llama-server，请求 Authorization 用同一值。
    public static let processReviewKey8089: String = {
        if let env = ProcessInfo.processInfo.environment["RTCAP_REVIEW_KEY"], !env.isEmpty { return env }
        return "rtcap-review-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }()
    public static var key8088: String {
        if let env = ProcessInfo.processInfo.environment["RTCAP_LOOPBACK_KEY_8088"], !env.isEmpty { return env }
        return legacyLoopbackKey8088
    }
    public static var key8089: String { processReviewKey8089 }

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
    private var _onTranslationStart: (() -> Void)?
    public var onTranslationStart: (() -> Void)? {
        get { startHookLock.lock(); defer { startHookLock.unlock() }; return _onTranslationStart }
        set { startHookLock.lock(); _onTranslationStart = newValue; startHookLock.unlock() }
    }
    private func fireTranslationStart() {
        let h = onTranslationStart
        h?()
    }

    public init(model: TranslateTransformerModel) {
        self.model = model
        Self.lock.lock()
        Self.currentTranslationModel = model
        Self.lock.unlock()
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
        let t0 = Date()
        let sim = Self.simulatedLatencyMs
        if sim <= 0, let hit = cacheLookup(text) {
            return (hit, Date().timeIntervalSince(t0) * 1000)
        }
        while true {
            try Task.checkCancellation()
            switch joinFlight(text) {
            case .leader:
                do {
                    let out = try await runOnce(text, sim: sim)
                    leaveFlight(text, result: .success(out))
                    if sim <= 0 { cacheStore(text, out) }
                    return (out, Date().timeIntervalSince(t0) * 1000)
                } catch {
                    leaveFlight(text, result: .failure(error))
                    throw error
                }
            case .follower(let flight):
                do {
                    let out: String = try await withCheckedThrowingContinuation { c in
                        registerWaiter(flight, c)
                    }
                    return (out, Date().timeIntervalSince(t0) * 1000)
                } catch {
                    // 执行者那边失败或被取消了：回到循环顶重新来一轮（多半自己成为新的执行者）。
                    // 自己的任务若已被取消，循环顶的 checkCancellation 会立刻抛出。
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

    private func runOnce(_ text: String, sim: Double) async throws -> String {
        if sim > 0 {
            // 模拟延迟：用可被打断的 sleep（外层超时取消时这里直接抛 CancellationError）；
            // 睡完直接返回固定译文，不打真实服务（验收/探针用，不依赖机器负载）。
            try await Task.sleep(nanoseconds: UInt64(sim * 1_000_000))
            return Self.simulatedOutput
        }
        // 翻译永远优先：先通知 AppModel 取消在途复核（让出 llama-server 单槽），再把自己记为「翻译进行中」
        fireTranslationStart()
        bumpBusy(1)
        defer { bumpBusy(-1) }
        try await gate.acquire()
        do {
            let out = try await performNetwork(text)
            await gate.release()
            return out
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
        fireTranslationStart()
        bumpBusy(1)
        defer { bumpBusy(-1) }
        try await gate.acquire()
        do {
            Self.countRequest()
            try await Self.ensureServer(for: model)
            Log.write("llm: 定稿严格重译（绕过翻译缓存，strictPrompt） \(String(text.prefix(24)))")
            let target = targetLocale
            let out = Self.clean(try await call(model: model, text: text,
                                                prompt: Self.strictPrompt(target: target),
                                                temperature: 0.0,
                                                maxTokens: min(256, max(96, text.count * 2 + 64))))
            await gate.release()
            guard !out.isEmpty else { throw LLMError.empty }
            return (out, Date().timeIntervalSince(t0) * 1000)
        } catch {
            await gate.release()
            throw error
        }
    }

    /// 真实网络请求 + 数字/时间校验（不通过用更严格提示词重试 1 次）。
    private func performNetwork(_ text: String) async throws -> String {
        Self.countRequest()
        try await Self.ensureServer(for: model)
        let target = targetLocale
        let first = Self.clean(try await call(model: model, text: text, prompt: Self.systemPrompt(target: target)))
        guard !first.isEmpty else { throw LLMError.empty }
        // 数字/时间确定性校验（认中文数字/「点半」）只对中文目标启用；其他目标语言只靠提示词约束。
        if target.hasPrefix("zh"), let problem = Self.numberMismatch(source: text, translation: first) {
            TranslationEngine.writeLog("llm: 数字校验未通过（\(problem)）→ 用更严格提示词重试 1 次")
            let second = Self.clean(try await call(model: model, text: text, prompt: Self.strictPrompt(target: target)))
            guard !second.isEmpty else {
                TranslationEngine.writeLog("llm: 重试返回空译文 → 仍用首次结果")
                return first
            }
            if let again = Self.numberMismatch(source: text, translation: second) {
                TranslationEngine.writeLog("llm: 数字校验重试后仍未通过（\(again)）→ 仍采用重试结果")
            }
            return second
        }
        return first
    }

    // MARK: Transformer 复核（过程验证第二层，2026-12-28）
    //
    // F1 根因修复：复核不再用「产生译文的同一个 0.8B 自查」——
    // 默认让 4B 模型跑在它自己的 8089 服务端上做独立审校（和翻译的 0.8B/8088 互不抢槽），
    // 翻译开始也不会取消复核；4B 模型文件不存在时才退回当前模型（共用服务端，由 hook 取消保证翻译优先）。

    /// 4B 模型 GGUF 是否在本机模型目录里（复核优先用它）。
    public static var hasReviewBigModel: Bool {
        guard let dir = RuntimePaths.translateModelsDir() else { return false }
        let url = dir.appendingPathComponent(modelFile(for: .qwen3_4b))
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// 复核模型选择来源（默认读 UserDefaults `processReviewModel`；单测/探针可注入覆盖）。
    public var reviewChoiceProvider: () -> ProcessReviewModelChoice = { ProcessReviewModelChoice.load() }

    /// 复核模型解析结果（选择 + 当前翻译模型 + 4B 文件是否存在 → 实际模型/是否独立/是否缺失回退）。
    public var reviewResolution: ReviewModelService.Resolution {
        ReviewModelService.current(choice: reviewChoiceProvider(), translationModel: model)
    }

    /// 复核实际使用的模型：由 ReviewModelService 按 `processReviewModel` 解析，不再写死 4B。
    public var reviewModel: TranslateTransformerModel { reviewResolution.model }

    /// 复核是否与翻译共用同一个 llama-server（共用时翻译开始要取消在途复核；独立 4B 服务端则互不打断）。
    public var reviewSharesTranslationServer: Bool { reviewResolution.sharesTranslationServer }

    /// 复核用系统提示词（按当前目标语言填语言名；F1 强化：明确只输出 OK 或修正译文）。
    public static func reviewSystemPrompt(target: String) -> String {
        let lang = targetLanguageName(target)
        if lang.contains("中文") {
            // 4B 实测：带「OK / 修正译文」对照示例的提示词才能稳定在漏译时给出修正、好译文回 OK
            return "你是严格的字幕翻译质检员。逐词对照原文和\(lang)译文："
                + "\n- 完全准确、没有漏词或错译：只回复 OK"
                + "\n- 只要漏了任何信息（数字、时间、地点、人名、动作）或译错：只回复修正后的完整\(lang)译文"
                + "\n示例：\n原文：Good morning.\n译文：早上好。\n回复：OK"
                + "\n原文：The meeting starts at 3:30.\n译文：会议开始。\n回复：会议 3:30 开始。"
                + "\n不要解释，不要加前缀或引号。"
        }
        return "你是严格的字幕翻译质检员。逐词对照原文和\(lang)译文："
            + "\n- 完全准确、没有漏词或错译：只回复 OK"
            + "\n- 只要漏了任何信息（数字、时间、地点、人名、动作）或译错：只回复修正后的完整\(lang)译文"
            + "\n不要解释，不要加前缀或引号。"
    }

    /// 复核用 user 消息。
    public static func reviewUserMessage(source: String, translation: String) -> String {
        "原文：\(source)\n译文：\(translation)"
    }

    /// 复核一条定稿译文：优先用独立的 4B 模型（8089 服务端；不存在时退回当前翻译模型）。
    ///  - 不走翻译缓存 / in-flight 合并 / 并发闸门，不计延迟与 auto_fallback 统计；
    ///  - 独立 4B 服务端不在线时会按需拉起（不依赖翻译的 0.8B 服务端，不抢它的槽）；
    ///    退回共用当前模型时仍只做 1s 探活（不额外拉起，翻译优先）；
    ///  - `RTCAP_SIM_TRANSFORMER_MS > 0`（模拟延迟验收）直接抛 `simMode` 跳过，旧验收脚本不受影响。
    /// 返回模型原始回复文本与耗时（毫秒）。
    public func review(source: String, translation: String) async throws -> (raw: String, ms: Double) {
        if Self.simulatedLatencyMs > 0 { throw ReviewError.simMode }
        Self.scheduleReviewIdleShutdown()
        let resolution = reviewResolution
        let rm = resolution.model
        let separate = !resolution.sharesTranslationServer
        if separate {
            do {
                try await Self.ensureServer(for: rm)
            } catch {
                throw ReviewError.notReady("\(rm.label) 服务未就绪：\(error)")
            }
        } else {
            let port = Self.port(for: rm)
            guard await Self.portReady(port, timeout: 1.0) else {
                throw ReviewError.notReady("健康检查 1s 未通过")
            }
        }
        try Task.checkCancellation()
        let target = targetLocale
        let maxTokens = min(320, max(120, translation.count * 2 + 64))
        let t0 = Date()
        let raw = try await call(model: rm,
                                 text: Self.reviewUserMessage(source: source, translation: translation),
                                 prompt: Self.reviewSystemPrompt(target: target),
                                 temperature: 0.0, maxTokens: maxTokens)
        return (raw, Date().timeIntervalSince(t0) * 1000)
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
                      temperature: Double = 0.2, maxTokens: Int = 96) async throws -> String {
        let port = Self.port(for: model)
        guard let url = URL(string: "http://127.0.0.1:\(port)/v1/chat/completions") else {
            throw LLMError.badURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(Self.key(for: model))", forHTTPHeaderField: "Authorization")
        let body: [String: Any] = [
            "model": model.serverModelID,
            "messages": [
                ["role": "system", "content": prompt],
                ["role": "user", "content": text],
            ],
            "temperature": temperature,
            "max_tokens": maxTokens,
            "stream": false,
            "chat_template_kwargs": ["enable_thinking": false],
        ]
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
        return content
    }

    /// 清掉首尾空白与成对引号（模型偶尔会自带引号）；多行只取第一行
    public static func clean(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        for q in ["\"", "“", "”", "「", "」"] {
            if t.hasPrefix(q) && t.hasSuffix(q) && t.count > q.count * 2 {
                t = String(t.dropFirst(q.count).dropLast(q.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if let nl = t.firstIndex(where: { $0 == "\n" || $0 == "\r" }) {
            t = String(t[..<nl]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return t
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
        model == .qwen3_0_8b ? port8088 : port8089
    }

    public static func key(for model: TranslateTransformerModel) -> String {
        model == .qwen3_0_8b ? key8088 : key8089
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

    /// 模型的 GGUF 相对路径（相对 翻译模型/）。模型页「模型文件」清单（LocalModelFiles）也用它，别另抄一份。
    public static func modelFile(for model: TranslateTransformerModel) -> String {
        switch model {
        case .qwen3_0_8b: return "qwen3.5-0.8b/Qwen3.5-0.8B-Q4_K_M.gguf"
        case .qwen3_4b: return "qwen3.5-4b-abliterated/Huihui-Qwen3.5-4B-abliterated.Q4_K_M.gguf"
        }
    }

    /// 确保对应模型的 llama-server 可用（2026-12-27 重写，修「高负载下重复拉起 llama-server」）：
    ///  1) 先探活（5s 超时，最多 3 次）；
    ///  2) 还不通就看端口上是否已有进程在监听 —— 有就等它 /health 就绪并复用（日志「复用已有服务」），不再另起；
    ///  3) 端口确实没人监听，才自己用 翻译模型/ 里的 GGUF 拉起（最多等 120s）；
    ///     期限内没就绪、或进程提前退出 → 清掉自己拉起的子进程并记原因。
    public static func ensureServer(for model: TranslateTransformerModel) async throws {
        let port = Self.port(for: model)
        // P2-3：先快速看健康（1s）；端口在监听但还在加载时直接进入「复用已有服务」轮询，
        // 不再先做 3×5s 的 probeHealthy 把首次 4B 冷启动复核的 25s 预算耗光。
        if await portReady(port, timeout: 1.0) { return }
        if portListening(port) {
            TranslationEngine.writeLog("llm: 复用已有服务 port=\(port)（端口已监听，等 /health 就绪，不再另起进程）")
            let deadline = Date().addingTimeInterval(120)
            while Date() < deadline {
                if await portReady(port, timeout: 2.0) { return }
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
            if await portReady(port) { return }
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
        lock.lock()
        defer { lock.unlock() }
        if spawned[port]?.isRunning == true { return nil }
        guard let binary = RuntimePaths.llamaServerBinary else {
            throw LLMError.serverNotReady("找不到 llama-server（~/LocalEngines/llama-b13171/llama-server）")
        }
        guard let dir = RuntimePaths.translateModelsDir() else {
            throw LLMError.serverNotReady("找不到翻译模型目录（models/mt）")
        }
        let gguf = dir.appendingPathComponent(modelFile(for: model))
        guard FileManager.default.fileExists(atPath: gguf.path) else {
            throw LLMError.serverNotReady("找不到 GGUF：\(gguf.path)")
        }
        let p = Process()
        p.executableURL = binary
        p.arguments = [
            "-m", gguf.path,
            "-c", model == .qwen3_0_8b ? "8192" : "4096",
            "-t", "6", "-ngl", "99",
            "--host", "127.0.0.1", "--port", "\(port)",
            "--alias", model.serverModelID, "--reasoning", "off",
            "--api-key", key(for: model), "--no-webui",
        ]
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
            TranslationEngine.writeLog("llm: llama-server 已拉起 port=\(port) pid=\(p.processIdentifier) model=\(model.serverModelID)")
            return p
        } catch {
            throw LLMError.serverNotReady("拉起 llama-server(\(port)) 失败：\(error)")
        }
    }

    /// 清理本进程自己拉起、却没能在期限内就绪的 llama-server，并记下原因。
    /// 复核空闲 N 秒自动停 4B 服务端（每次复核开始重新计时；P2-3）。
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

    /// 退出应用 / 关闭复核 / 切到非 Transformer 通道 / 空闲超时时，停掉本进程为复核拉起的 4B 服务端。
    /// 不碰用户原本就在跑的 0.8B 服务；若当前翻译模型本身是 4B（共用 8089），也不能停（翻译还要用）。
    public static func shutdownReviewServer(reason: String = "退出应用") {
        let port = port8089
        lock.lock()
        reviewIdleGeneration += 1
        reviewIdleWorkItem?.cancel()
        reviewIdleWorkItem = nil
        let sharedWithTranslation = (currentTranslationModel == .qwen3_4b)
        if sharedWithTranslation {
            lock.unlock()
            TranslationEngine.writeLog("llm: 4B 服务当前兼作翻译通道，保留 port=\(port)（\(reason)）")
            return
        }
        let p = spawned[port]
        spawned[port] = nil
        lock.unlock()
        guard let p, p.isRunning else { return }
        let pid = p.processIdentifier
        p.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) {
            if p.isRunning { kill(pid, SIGKILL) }
        }
        TranslationEngine.writeLog("llm: 停止 4B 复核服务 port=\(port) pid=\(pid)（\(reason)）")
    }

    private static func terminateSpawned(port: Int, reason: String) {
        lock.lock()
        let p = spawned.removeValue(forKey: port)
        lock.unlock()
        guard let p else { return }
        let pid = p.processIdentifier
        if p.isRunning { p.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
            if p.isRunning { kill(pid, SIGKILL) }
        }
        TranslationEngine.writeLog("llm: 清理本次拉起的 llama-server port=\(port) pid=\(pid)（\(reason)）")
    }
}

// MARK: - 并发闸门

/// 异步并发闸门：限制同时在途的 Transformer 请求数（`LocalLLMTranslator.maxInFlight`，默认 1，可配 1–2）。
/// 名额用满后后来的调用挂在 continuations 上排队；release 时直接把名额转给下一个等待者。
private actor LLMGate {
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public func acquire() async throws {
        if active < LocalLLMTranslator.maxInFlight {
            active += 1
            return
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            waiters.append(c)
        }
        if Task.isCancelled {
            release()
            throw CancellationError()
        }
    }

    public func release() {
        if !waiters.isEmpty {
            // 名额直接转给下一个等待者（active 不变）
            waiters.removeFirst().resume()
        } else {
            active = max(0, active - 1)
        }
    }
}