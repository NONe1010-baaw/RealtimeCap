import Foundation
import Network

/// 在线翻译后端。
///
/// 为什么需要它:Apple 的端侧 `TranslationSession` 在 macOS 27.2 上无法获得
/// 语言包——`prepareTranslation()` 立即返回成功却不产生任何下载(实测:
/// `~/Library/Translation/AssetsV3` 始终为空、UAF 订阅表 0 条、`isReady`
/// 永久为 false)。在 Apple 修复此前,端侧翻译不可用,必须有一条能真正出译文的通道。
///
/// 2026-12-27 修(见《实时翻译方案.md》§4):
/// - 探活三家并发,拿到第一个健康结果就返回(首次 3.5s 预算 / 之后 1.2s),
///   记「健康 + 最近延迟」
/// - 每句先打最快的健康后端;400ms 没回就补发次选(hedged),谁先成功用谁
/// - 单句预算 1.5s,超时抛 timeout(调用方不再等 6s)
/// - 某后端连续 2 次超时 → 熔断 60s
///
/// 实测修正(2026-12-27,本机网络):
/// - 腾讯 transmart.qq.com TCP 都不通 → 只能等超时
/// - 有道 aidemo 返回 `{"code":401,"msg":"not login"}` → 判不可用
/// - MyMemory 是唯一可用后端;URLSession TLS1.3 握手 2.3s、锁 TLS1.2 后 0.95s、热连接 0.65s
public actor RemoteTranslator {

    public struct Outcome: Sendable {
        public let targetText: String
        public let elapsed: Double
        public let backend: String
        public let backendLatencyMs: Double
    }

    /// 探活结果:最快的健康后端 + 它的往返耗时。
    public struct ProbeResult: Sendable {
        public let backend: Backend
        public let latencyMs: Double
    }

    public enum Backend: String, CaseIterable, Sendable {
        case tencent = "腾讯"
        case youdao = "有道"
        case myMemory = "MyMemory"
    }

    public enum TranslateError: Error, CustomStringConvertible {
        case emptyResponse(String)
        case rateLimited(String)
        case http(Int, String)
        case network(String)
        case timeout(String)
        case consentRequired

        public var description: String {
            switch self {
            case .emptyResponse(let b): return "\(b) 返回空译文"
            case .rateLimited(let b): return "\(b) 频率受限"
            case .http(let c, let b): return "\(b) HTTP \(c)"
            case .network(let m): return "网络错误: \(m)"
            case .timeout(let m): return "翻译超时: \(m)"
            case .consentRequired:
                return "在线翻译需先确认：识别文本将发送到第三方翻译服务（腾讯 / 有道 / MyMemory）"
            }
        }
    }

    /// 字幕译文高度重复(同一句会被反复请求),缓存能显著减少请求量与延迟。
    private var cache: [String: String] = [:]
    private var cacheOrder: [String] = []
    private let cacheLimit = 600

    private let session: URLSession
    private let source: String   // "en"
    private let target: String   // "zh"

    // MARK: 调度参数(与《实时翻译方案.md》§4 一致)

    /// 第一家在等多久后补发次选(hedged request)
    public static let hedgeDelay: TimeInterval = 0.4
    /// 单句总预算:到点直接抛 timeout,绝不无限等
    public static let sentenceBudget: TimeInterval = 1.5
    /// 探活单家超时。方案里写的是 0.8s,实测不成立:
/// - MyMemory 首次连接(URLSession)要 ~3.1s(其中 TLS 握手 2.3s),之后复用连接 0.64s
/// - 0.8s / 1.2s 都会把唯一可用的后端判死
/// 所以首次探活给 3.5s,连接热了以后按 1.2s 算。
    public static let probeTimeout: TimeInterval = 1.2
    public static let probeTimeoutFirst: TimeInterval = 3.5
    /// 连续超时几次就熔断
    public static let circuitThreshold = 2
    /// 熔断停用时长
    public static let circuitCooldown: TimeInterval = 60
    /// 健康数据多久算过期(过期后下一次请求顺带重探)
    public static let healthMaxAge: TimeInterval = 60

    private struct BackendHealth {
        var lastLatencyMs: Double?
        var consecutiveTimeouts = 0
        var disabledUntil: Date?
    }
    private var health: [Backend: BackendHealth] = [:]
    private var lastProbeAt: Date?
    private var probeCount = 0

    public init(sourceLocale: String = "en-US", targetLocale: String = "zh-Hans") {
        let cfg = URLSessionConfiguration.ephemeral
        // 单句预算由 race() 管;URL 层给一个稍大的上限,避免先被 URLSession 掐断
        cfg.timeoutIntervalForRequest = 6
        cfg.timeoutIntervalForResource = 8
        // 复用连接:首次 TLS 握手 ~200ms,热连接只有 ~100ms
        cfg.httpMaximumConnectionsPerHost = 4
        // B-5：移除不必要的 TLS 1.2 上限，让 URLSession 按系统默认协商最高可用版本（TLS 1.3）。
        // 旧版本为省首次握手约 1s 锁过 TLS 1.2；在线翻译可能传对白文本，安全边界优先。
        _ = cfg
        self.session = URLSession(configuration: cfg)

        self.source = RemoteTranslator.normalize(sourceLocale)
        self.target = RemoteTranslator.normalize(targetLocale)
    }

    /// 把 BCP-47 语言标签(如 en-US / zh-Hans)映射成后端接受的短码。
    private static func normalize(_ id: String) -> String {
        let low = id.lowercased()
        if low.hasPrefix("zh") { return "zh" }
        if low.hasPrefix("en") { return "en" }
        if low.hasPrefix("ja") { return "ja" }
        if low.hasPrefix("ko") { return "ko" }
        return String(low.prefix(2))
    }

    // MARK: 对外接口

    /// 并发探活三家,记录「健康 + 最近延迟」,返回第一个健康的后端。
    ///
    /// 拿到第一个健康结果就收工(不等慢的/挂掉的后端到超时)——
    /// 本机网络下腾讯连 TCP 都不通,等它超时会白白拖慢点「开始」后的启动。
    public func probe() async throws -> ProbeResult {
        guard OnlineTranslationConsent.isGranted else { throw TranslateError.consentRequired }
        struct One: Sendable { let backend: Backend; let ms: Double?; let err: String?; let isTimeout: Bool }

        let timeout = probeCount == 0 ? Self.probeTimeoutFirst : Self.probeTimeout
        probeCount += 1
        let results: [One] = await withTaskGroup(of: One.self) { group in
            for b in Backend.allCases {
                group.addTask { [weak self] in
                    guard let self else { return One(backend: b, ms: nil, err: "已释放", isTimeout: false) }
                    let t0 = Date()
                    do {
                        let s = try await self.withTimeout(timeout) {
                            try await self.callBackend(b, text: "Good morning.")
                        }
                        if s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            return One(backend: b, ms: nil, err: "空译文", isTimeout: false)
                        }
                        return One(backend: b, ms: Date().timeIntervalSince(t0) * 1000, err: nil, isTimeout: false)
                    } catch {
                        var to = false
                        if let te = error as? TranslateError, case .timeout = te { to = true }
                        return One(backend: b, ms: nil, err: "\(error)", isTimeout: to)
                    }
                }
            }
            var out: [One] = []
            for await r in group {
                out.append(r)
                if r.ms != nil { group.cancelAll(); break }
            }
            return out
        }
        for r in results {
            if let e = r.err { trace("remote probe: \(r.backend.rawValue) 失败(\(e)) @\(timeout)s") }
        }

        let now = Date()
        for r in results {
            var h = health[r.backend] ?? BackendHealth()
            if let ms = r.ms {
                h.lastLatencyMs = ms
                h.consecutiveTimeouts = 0
                h.disabledUntil = nil
            } else if r.isTimeout {
                h.lastLatencyMs = nil
                h.consecutiveTimeouts += 1
                if h.consecutiveTimeouts >= Self.circuitThreshold {
                    h.disabledUntil = now.addingTimeInterval(Self.circuitCooldown)
                    h.consecutiveTimeouts = 0
                }
            } else {
                h.lastLatencyMs = nil
            }
            health[r.backend] = h
        }
        lastProbeAt = now

        guard let best = results.first(where: { $0.ms != nil }), let ms = best.ms else {
            throw TranslateError.network("三家在线后端探活都失败")
        }
        return ProbeResult(backend: best.backend, latencyMs: ms)
    }

    public func translate(_ text: String) async throws -> Outcome {
        // B-5 数据出口层：未同意前不把任何识别文本（甚至缓存查询）发往在线服务
        guard OnlineTranslationConsent.isGranted else { throw TranslateError.consentRequired }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return Outcome(targetText: "", elapsed: 0, backend: "缓存", backendLatencyMs: 0)
        }
        if let hit = cache[trimmed] {
            return Outcome(targetText: hit, elapsed: 0, backend: "缓存", backendLatencyMs: 0)
        }

        // 健康数据 60s 过期:过期后这一次照常翻,同时后台重探。
        if let lp = lastProbeAt, Date().timeIntervalSince(lp) > Self.healthMaxAge {
            lastProbeAt = Date()
            Task { _ = try? await self.probe() }
        }

        let t0 = Date()
        let (result, backend, latencyMs) = try await race(trimmed, limit: Self.sentenceBudget)
        let dt = Date().timeIntervalSince(t0)
        store(trimmed, result)
        return Outcome(targetText: result, elapsed: dt,
                       backend: backend.rawValue, backendLatencyMs: latencyMs)
    }

    public func clearCache() { cache.removeAll(); cacheOrder.removeAll() }

    // MARK: 并发竞速

    private struct RaceResult: Sendable {
        let text: String
        let backend: Backend
        let latencyMs: Double
        let error: String?
        let isTimeout: Bool
        let cancelled: Bool
    }

    /// 按健康顺序派发:第一家立刻发,400ms 没回补发第二家,再 400ms 补发第三家。
    /// 谁先成功用谁,其余取消;总时长超过 limit 抛 timeout。
    private func race(_ text: String, limit: TimeInterval) async throws -> (String, Backend, Double) {
        let order = orderedBackends()
        return try await withThrowingTaskGroup(of: RaceResult.self) { group in
            for (i, b) in order.enumerated() {
                group.addTask { [weak self] in
                    if i > 0 {
                        try? await Task.sleep(nanoseconds: UInt64(Self.hedgeDelay * Double(i) * 1_000_000_000))
                    }
                    if Task.isCancelled {
                        return RaceResult(text: "", backend: b, latencyMs: 0,
                                          error: nil, isTimeout: false, cancelled: true)
                    }
                    guard let self else {
                        return RaceResult(text: "", backend: b, latencyMs: 0,
                                          error: "已释放", isTimeout: false, cancelled: true)
                    }
                    return await self.raceOne(b, text: text, limit: limit)
                }
            }
            // 总预算:到点直接抛 timeout(其余子任务随 group 一起取消)
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
                throw TranslateError.timeout(String(format: "超过单句预算 %.1fs", limit))
            }

            do {
                while let r = try await group.next() {
                    if r.cancelled { continue }
                    if let e = r.error {
                        if r.isTimeout {
                            recordTimeout(r.backend)
                            trace("remote: \(r.backend.rawValue) 超时(\(e))")
                        } else {
                            trace("remote: \(r.backend.rawValue) 失败(\(e))")
                        }
                        continue
                    }
                    if r.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                    group.cancelAll()
                    recordSuccess(r.backend, latencyMs: r.latencyMs)
                    return (r.text, r.backend, r.latencyMs)
                }
                throw TranslateError.emptyResponse("全部在线后端")
            } catch let e as TranslateError {
                if case .timeout = e {
                    // 到预算还没人回:把已经派出去的后端都记一次超时(熔断计数)
                    for b in order { recordTimeout(b) }
                }
                throw e
            }
        }
    }

    /// 单独试一家(不抛错,把结果/错误都装进 RaceResult)。
    private func raceOne(_ b: Backend, text: String, limit: TimeInterval) async -> RaceResult {
        let t0 = Date()
        do {
            let s = try await withTimeout(limit) { [weak self] in
                guard let self else { throw TranslateError.network("已释放") }
                return try await self.callBackend(b, text: text)
            }
            return RaceResult(text: s, backend: b,
                              latencyMs: Date().timeIntervalSince(t0) * 1000,
                              error: nil, isTimeout: false, cancelled: false)
        } catch {
            if Task.isCancelled {
                return RaceResult(text: "", backend: b, latencyMs: 0,
                                  error: nil, isTimeout: false, cancelled: true)
            }
            var isTimeout = false
            if let te = error as? TranslateError, case .timeout = te { isTimeout = true }
            return RaceResult(text: "", backend: b, latencyMs: 0,
                              error: "\(error)", isTimeout: isTimeout, cancelled: false)
        }
    }

    /// 可用后端按「最近延迟」升序(没探过的排后面;熔断中的排除,全熔断时才退回全量)。
    private func orderedBackends() -> [Backend] {
        let now = Date()
        var enabled: [Backend] = []
        for b in Backend.allCases {
            if let until = health[b]?.disabledUntil, until > now { continue }
            enabled.append(b)
        }
        let pool = enabled.isEmpty ? Backend.allCases : enabled
        let idx: (Backend) -> Int = { Backend.allCases.firstIndex(of: $0) ?? 99 }
        return pool.sorted { a, b in
            switch (health[a]?.lastLatencyMs, health[b]?.lastLatencyMs) {
            case let (x?, y?): return x == y ? idx(a) < idx(b) : x < y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return idx(a) < idx(b)
            }
        }
    }

    private func recordSuccess(_ b: Backend, latencyMs: Double) {
        var h = health[b] ?? BackendHealth()
        h.lastLatencyMs = latencyMs
        h.consecutiveTimeouts = 0
        h.disabledUntil = nil
        health[b] = h
    }

    private func recordTimeout(_ b: Backend) {
        var h = health[b] ?? BackendHealth()
        h.consecutiveTimeouts += 1
        if h.consecutiveTimeouts >= Self.circuitThreshold {
            h.disabledUntil = Date().addingTimeInterval(Self.circuitCooldown)
            h.consecutiveTimeouts = 0
            trace("remote: \(b.rawValue) 连续 \(Self.circuitThreshold) 次超时 → 熔断 \(Int(Self.circuitCooldown))s")
        }
        health[b] = h
    }

    /// 统一走 RTCore.Log（遵守 RTCAP_LOG_PATH 覆盖 + 0600 私有权限，与主日志同一份）。
    private nonisolated func trace(_ s: String) {
        Log.write(s)
    }

    /// 给单次调用套一个超时:超时抛 TranslateError.timeout。
    private func withTimeout<T: Sendable>(_ seconds: TimeInterval,
                                          _ op: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await op() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw TranslateError.timeout(String(format: "超过 %.1fs", seconds))
            }
            guard let r = try await group.next() else {
                throw TranslateError.timeout("超时")
            }
            group.cancelAll()
            return r
        }
    }

    private func callBackend(_ b: Backend, text: String) async throws -> String {
        switch b {
        case .tencent: return try await tencent(text)
        case .youdao: return try await youdao(text)
        case .myMemory: return try await myMemory(text)
        }
    }

    // MARK: 腾讯交互翻译

    private func tencent(_ text: String) async throws -> String {
        guard let url = URL(string: "https://transmart.qq.com/api/imt") else {
            throw TranslateError.network("URL 无效")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("https://transmart.qq.com/", forHTTPHeaderField: "Referer")
        req.setValue("https://transmart.qq.com", forHTTPHeaderField: "Origin")

        let body: [String: Any] = [
            "header": [
                "fn": "auto_translation",
                "client_key": "browser-chrome-120.0.0-Mac_OS_X-10.15.7"
            ],
            "type": "plain",
            "model_category": "normal",
            "source": ["lang": source, "text_list": [text]],
            "target": ["lang": target]
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await send(req, backend: Backend.tencent.rawValue)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TranslateError.emptyResponse(Backend.tencent.rawValue)
        }
        let header = obj["header"] as? [String: Any]
        let code = header?["ret_code"] as? String ?? ""
        guard code == "succ" else {
            if code.contains("limit") || code.contains("frequ") {
                throw TranslateError.rateLimited(Backend.tencent.rawValue)
            }
            throw TranslateError.http(0, "\(Backend.tencent.rawValue) ret_code=\(code)")
        }
        guard let arr = obj["auto_translation"] as? [String], let first = arr.first else {
            throw TranslateError.emptyResponse(Backend.tencent.rawValue)
        }
        _ = resp
        return first
    }

    // MARK: 有道(备份)

    private func youdao(_ text: String) async throws -> String {
        guard var comps = URLComponents(string: "https://aidemo.youdao.com/trans") else {
            throw TranslateError.network("有道接口地址无效")
        }
        comps.queryItems = [
            URLQueryItem(name: "q", value: text),
            URLQueryItem(name: "from", value: source == "zh" ? "zh-CHS" : source),
            URLQueryItem(name: "to", value: target == "zh" ? "zh-CHS" : target)
        ]
        guard let url = comps.url else { throw TranslateError.network("有道请求 URL 无效") }
        var req = URLRequest(url: url)
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

        let (data, _) = try await send(req, backend: Backend.youdao.rawValue)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TranslateError.emptyResponse(Backend.youdao.rawValue)
        }
        let code = obj["errorCode"] as? Int ?? -1
        if code == 411 { throw TranslateError.rateLimited(Backend.youdao.rawValue) }
        guard code == 0, let arr = obj["translation"] as? [String], let first = arr.first else {
            throw TranslateError.emptyResponse(Backend.youdao.rawValue)
        }
        return first
    }

    // MARK: MyMemory(最后兜底)

    private func myMemory(_ text: String) async throws -> String {
        guard var comps = URLComponents(string: "https://api.mymemory.translated.net/get") else {
            throw TranslateError.network("MyMemory 接口地址无效")
        }
        comps.queryItems = [
            URLQueryItem(name: "q", value: text),
            URLQueryItem(name: "langpair", value: "\(source)|\(target == "zh" ? "zh-CN" : target)")
        ]
        guard let url = comps.url else { throw TranslateError.network("MyMemory 请求 URL 无效") }
        var req = URLRequest(url: url)
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

        let (data, _) = try await send(req, backend: Backend.myMemory.rawValue)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rd = obj["responseData"] as? [String: Any],
              let t = rd["translatedText"] as? String else {
            throw TranslateError.emptyResponse(Backend.myMemory.rawValue)
        }
        // MyMemory 超额度时会返回一句提示语而不是译文
        if t.contains("MYMEMORY WARNING") { throw TranslateError.rateLimited(Backend.myMemory.rawValue) }
        return t
    }

    // MARK: 基础设施

    private func send(_ req: URLRequest, backend: String) async throws -> (Data, URLResponse) {
        do {
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                if http.statusCode == 429 { throw TranslateError.rateLimited(backend) }
                throw TranslateError.http(http.statusCode, backend)
            }
            return (data, resp)
        } catch let e as TranslateError {
            throw e
        } catch let e as URLError {
            if e.code == .cancelled { throw e }
            throw TranslateError.network("\(backend): \(e.localizedDescription)")
        } catch {
            throw TranslateError.network("\(backend): \(error)")
        }
    }

    private func store(_ key: String, _ value: String) {
        if cache[key] == nil { cacheOrder.append(key) }
        cache[key] = value
        while cacheOrder.count > cacheLimit {
            let old = cacheOrder.removeFirst()
            cache.removeValue(forKey: old)
        }
    }

    private static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
}