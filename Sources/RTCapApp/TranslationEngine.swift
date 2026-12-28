import AppKit
import AVFoundation
import Foundation
import RTCore
import SwiftUI
import Translation

// MARK: - 翻译引擎

/// 持有 SwiftUI `.translationTask` 提供的会话,串行消费翻译请求。
/// 之所以必须由 UI 承载:命令行环境下 `canRequestDownloads == false`,
/// 无法触发语言包下载;只有 SwiftUI 会话才能唤起系统的下载流程。
@MainActor
final class TranslationEngine: ObservableObject {

    enum EngineError: Error, CustomStringConvertible {
        case noSession
        case notReady
        case failed(String)

        var description: String {
            switch self {
            case .noSession: return "翻译会话未建立"
            case .notReady: return "翻译引擎未就绪"
            case .failed(let s): return s
            }
        }
    }

    /// 语言包准备状态。下载必须由 SwiftUI 会话驱动,因此这个状态
    /// 是「用户到底能不能翻译」的唯一真相来源。
    enum Prep: Equatable {
        case idle
        case noSession
        case preparing
        case ready
        case failed(String)
        /// 调用超时:系统下载框没出现,或用户没有确认
        case stalled

        var isReady: Bool { self == .ready }
        var isBusy: Bool { self == .preparing }
    }

    @Published private(set) var ready = false
    @Published private(set) var lastLatencyMs: Double = 0
    @Published private(set) var lastError: String?
    @Published private(set) var pairStatus: String = "未知"
    @Published private(set) var prep: Prep = .idle
    /// 会话自身是否有权请求下载(命令行环境下恒为 false)
    @Published private(set) var canRequestDownloads = false
    /// 当前实际在用的翻译通道。端侧语言包能不能用要看机器（2026-12-27 实测：语言包已装好的
    /// 机器上端侧 TranslationSession 可用、机翻 68–75ms；旧说法「macOS 27.2 语言包装不上」已过时）,
    /// 所以界面上必须明确告诉用户"现在到底走的是哪条路"。
    @Published private(set) var activeBackend = "未就绪"
    /// 在线通道探活耗时
    @Published private(set) var remoteLatencyMs: Double = 0

    // MARK: 翻译路由（运行模式 / Transformer 翻译模型 / 自动兜底）— 2026-12-27

    /// 翻译侧当前生效通道（设置页「当前翻译」和主窗状态栏用）
    @Published private(set) var routeText = "未就绪"
    /// Transformer 翻译模型最近一次实测耗时（毫秒）
    @Published private(set) var transformerLatencyMs: Double = 0
    /// 最近一次 translate 的尝试顺序与实际落点（验收日志 / 探针用）
    private(set) var lastTried = "machine"
    private(set) var lastRoute = "machine"

    private var runMode: RunMode = .autoFallback
    private var mtModel: TranslateTransformerModel = .qwen3_0_8b
    private var policy: FallbackPolicy = .default
    private var mtSwitch = AutoFallbackSwitch(side: "翻译", policy: .default)
    private var llm = LocalLLMTranslator(model: .qwen3_0_8b)

    /// 当前目标语言（翻译侧 mtLanguages id）。2026-12-27：Transformer 提示词跟着它走，
    /// 由 AppModel 在启动 / 切语言 / 改路由时下发。
    var targetLocale: String = "zh-Hans" {
        didSet {
            guard oldValue != targetLocale else { return }
            llm.targetLocale = targetLocale
        }
    }

    var mtPhase: AutoFallbackSwitch.Phase { mtSwitch.phase }

    private var remote: RemoteTranslator?

    var hasRemote: Bool { remote != nil }

    func attachRemote(_ r: RemoteTranslator, latencyMs: Double, backend: String) {
        self.remote = r
        self.remoteLatencyMs = latencyMs
        self.activeBackend = Self.onlineLabel(backend: backend, latencyMs: latencyMs)
        self.lastError = nil
        refreshRouteText()
    }

    func noteRemoteLatency(_ ms: Double, backend: String? = nil) {
        remoteLatencyMs = ms
        if let backend {
            activeBackend = Self.onlineLabel(backend: backend, latencyMs: ms)
        } else {
            activeBackend = String(format: "在线 · %.0fms", ms)
        }
        refreshRouteText()
    }

    /// 状态栏统一口径:在线 · 有道 · 84ms
    private static func onlineLabel(backend: String, latencyMs: Double) -> String {
        "在线 · \(backend) · \(Int(latencyMs.rounded()))ms"
    }

    func noteBackend(_ s: String) { activeBackend = s; refreshRouteText() }

    /// 切到本地：断开在线通道，后续全部走端侧会话。
    /// 这里把 `remote` 置空而不是加一个 "别用远端" 的判断——
    /// 少一个开关就少一条「某处忘了看这个开关」的路径。
    func dropRemote() {
        remote = nil
        remoteLatencyMs = 0
        activeBackend = "本地 · 端侧"
        refreshRouteText()
    }

    /// 在线通道探测失败时的落点。必须清掉 `remote`,
    /// 否则引擎会继续把请求交给一个已经不可用的对象。
    func noteRemoteFailure(_ msg: String) {
        remote = nil
        remoteLatencyMs = 0
        activeBackend = "在线 · 不可用"
        lastError = msg
        refreshRouteText()
    }

    private struct Job {
        let text: String
        let continuation: CheckedContinuation<(String, Double), Error>
    }

    private var session: TranslationSession?
    private var jobs: [Job] = []
    private var pumping = false

    func attach(_ session: TranslationSession) {
        self.session = session
        self.canRequestDownloads = session.canRequestDownloads
        self.ready = true
        self.lastError = nil
        if !pumping {
            pumping = true
            Task { await pump() }
        }
        Task { await watchReadiness() }
    }

    /// 独立于 prepare 的就绪监控。
    /// 下载可能在超时之后才完成,所以不能只靠 prepare 的一次性判断,
    /// 否则界面会一直显示「未响应」而实际已经可用。
    private func watchReadiness() async {
        while true {
            guard let s = session else { return }
            if await s.isReady {
                if prep != .ready {
                    prep = .ready
                    pairStatus = "installed"
                    trace("watch: isReady -> ready")
                }
                return
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    private func trace(_ s: String) {
        Self.writeLog("engine: " + s)
    }

    /// 非隔离的日志写入,便于从 detached task 里调用。
    ///
    /// 路径只留这一份字面量。AppModel 里曾另抄了一份一模一样的代码,
    /// 那是典型的"改一处漏一处":一旦以后把日志挪出 /tmp,
    /// 只有一半的日志会跟着搬,另一半静默留在旧位置。
    /// 日志路径。默认 /tmp/rtcap.log；验收用独立副本时可用环境变量 RTCAP_LOG_PATH 指到别处，
    /// 避免和用户正在用的 App 抢同一个日志文件（只影响日志路径，不影响行为）。
    nonisolated static let logURL: URL = {
        if let p = ProcessInfo.processInfo.environment["RTCAP_LOG_PATH"], !p.isEmpty {
            return URL(fileURLWithPath: p)
        }
        return URL(fileURLWithPath: "/tmp/rtcap.log")
    }()

    nonisolated static func writeLog(_ s: String) {
        let line = "[\(Date().formatted(date: .omitted, time: .standard))] \(s)\n"
        let url = logURL
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(line.data(using: .utf8)!)
            try? h.close()
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    func detach() {
        session = nil
        ready = false
        canRequestDownloads = false
        // 悬挂的请求统一失败,避免调用方永久等待
        let pending = jobs
        jobs.removeAll()
        for job in pending { job.continuation.resume(throwing: EngineError.noSession) }
    }

    /// 触发系统下载语言包。
    ///
    /// 坑:`prepareTranslation()` 在 macOS 27.2 上可能**永不返回**（2026-12-27 实测：语言包已装好时
    /// 端侧 TranslationSession 照样能用、机翻 68–75ms；不可靠的是 App 内触发下载这条路）——
    /// 既不成功也不报错,连 TaskGroup 的超时兜底都拿不回控制权
    /// (主线程本身没卡死,runloop 正常,是这个 await 永远不恢复)。
    /// 因此这里改成「发射后不管 + 轮询 isReady」,由我们自己掌握超时。
    func prepare(timeout: TimeInterval = 90) async {
        guard let s = session else {
            prep = .noSession
            trace("prepare: 无会话")
            return
        }
        prep = .preparing
        trace("prepare: fire canDownload=\(s.canRequestDownloads)")

        // 不 await 它,否则整个界面卡在「下载中」
        Task.detached {
            do {
                try await s.prepareTranslation()
                Self.writeLog("engine: prepareTranslation 返回成功")
            } catch {
                Self.writeLog("engine: prepareTranslation 抛错 \(error)")
            }
        }

        let deadline = Date().addingTimeInterval(timeout)
        var ticks = 0
        while Date() < deadline {
            if await s.isReady {
                prep = .ready
                pairStatus = "installed"
                trace("prepare: ready after \(ticks)s")
                return
            }
            ticks += 1
            if ticks % 10 == 0 { trace("prepare: 等待中 \(ticks)s, isReady=false") }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }

        // 超时前最后再确认一次,避免刚好卡在边界
        if await s.isReady {
            prep = .ready
            pairStatus = "installed"
            trace("prepare: ready at deadline")
            return
        }
        prep = .stalled
        pairStatus = "未下载"
        trace("prepare: stalled after \(ticks)s")
    }

    func setPairStatus(_ s: String) {
        pairStatus = s
    }

    func translate(_ text: String) async throws -> (String, Double) {
        // 不再分段:实测把 186 字符切成 3 段后,拼接结果反而更短、还出现误译
        // ("anybody could have predicted" → "身体可以预测")。引擎对长句做的是
        // 摘要式翻译(51/186 字),语义完整;分段牺牲准确率换覆盖率,得不偿失。
        //
        // 2026-12-27 起按运行模式分派（三种模式显式配置，见 ModelRouting.swift）：
        //   fallback_only → 只用兜底机翻；transformer → 只用 Transformer；
        //   auto_fallback → 优先 Transformer，超阈值自动切兜底（translateAuto）。
        switch runMode {
        case .fallbackOnly:
            lastTried = "machine"; lastRoute = "machine"
            return try await translateMachine(text)
        case .transformer:
            lastTried = "transformer"; lastRoute = "transformer"
            let r = try await translateTransformer(text, timeout: nil)
            transformerLatencyMs = r.1 * 1000
            return r
        case .autoFallback:
            return try await translateAuto(text)
        }
    }

    /// 强制走端上通道(用于在线返回原文时的兜底)。
    func translateOffline(_ text: String) async throws -> (String, Double) {
        guard session != nil else { throw EngineError.noSession }
        return try await withCheckedThrowingContinuation { cont in
            jobs.append(Job(text: text, continuation: cont))
        }
    }

    private func translateSingle(_ text: String) async throws -> (String, Double) {
        // 在线通道优先。端侧语言包在这台机器上无法安装(见 RemoteTranslator 注释),
        // 保留 session 分支是为了 Apple 修好后无需改架构即可切回。
        if let r = remote {
            let o = try await r.translate(text)
            if o.elapsed > 0 {
                noteRemoteLatency(o.backendLatencyMs > 0 ? o.backendLatencyMs : o.elapsed * 1000,
                                  backend: o.backend)
            }
            return (o.targetText, o.elapsed)
        }
        guard session != nil else { throw EngineError.noSession }
        return try await withCheckedThrowingContinuation { cont in
            jobs.append(Job(text: text, continuation: cont))
        }
    }

    // MARK: 翻译模型选择 / 自动兜底（2026-12-27）

    /// 显式指定通道（translateWithModel 用）：Transformer 或兜底机翻
    enum ExplicitRoute: String { case transformer, machine }

    enum RoutingError: Error, CustomStringConvertible {
        case timeout(ms: Double)
        var description: String {
            switch self {
            case .timeout(let ms): return String(format: "超过 %.0fms 延迟阈值", ms)
            }
        }
    }

    /// 下发路由配置（启动时 / 设置变更时由 AppModel 调用）。
    /// 只有运行模式或 Transformer 翻译模型变了才清空兜底状态；只改阈值不动已有计数。
    func configure(runMode: RunMode, model: TranslateTransformerModel, policy: FallbackPolicy) {
        let modeChanged = runMode != self.runMode || model != self.mtModel
        self.runMode = runMode
        if model != self.mtModel {
            mtModel = model
            llm = LocalLLMTranslator(model: model)
            llm.onTranslationStart = onTranslationStartHook
        }
        llm.targetLocale = targetLocale
        self.policy = policy
        mtSwitch.policy = policy
        if modeChanged { mtSwitch.reset(phase: .transformer) }
        refreshRouteText()
        trace("routing: runMode=\(runMode.rawValue) mtModel=\(model.rawValue)"
            + " thresholdMs=\(Int(policy.thresholdMs)) failStreak=\(policy.failStreak)"
            + " recoverStreak=\(policy.recoverStreak) trialIntervalSec=\(Int(policy.trialIntervalSec))")
    }

    /// 翻译侧：切换 Transformer 翻译模型（0.8B / 4B）。运行中立即生效。
    func selectTranslateModel(_ m: TranslateTransformerModel) {
        guard m != mtModel else { return }
        mtModel = m
        llm = LocalLLMTranslator(model: m)
        llm.onTranslationStart = onTranslationStartHook
        llm.targetLocale = targetLocale
        trace("model: select_translate_model -> \(m.rawValue)")
        refreshRouteText()
    }

    /// 翻译侧：显式指定本次用哪条通道（不参与自动兜底统计）。
    func translateWithModel(_ text: String, model: ExplicitRoute) async throws -> (String, Double) {
        switch model {
        case .transformer: return try await translateTransformer(text, timeout: nil)
        case .machine: return try await translateMachine(text)
        }
    }

    /// 探活 Transformer 翻译通道（用当前选的模型发一句 "ok"）。失败抛错。
    @discardableResult
    func probeTransformer() async throws -> Double {
        let ms = try await llm.probe()
        transformerLatencyMs = ms
        return ms
    }

    /// 预热翻译通道（不进自动兜底统计）。
    /// 兜底机翻照旧预热并返回（「engine: 预热完成 …ms」沿用旧口径）；
    /// auto_fallback 下 Transformer 在后台单独热一次。
    func warmUp() async -> (String, Double)? {
        switch runMode {
        case .fallbackOnly:
            return try? await translateMachine("ok")
        case .transformer:
            return try? await translateTransformer("ok", timeout: nil)
        case .autoFallback:
            let llm = self.llm
            Task.detached {
                if let (_, ms) = try? await llm.translate("ok") {
                    Self.writeLog(String(format: "engine: Transformer 预热 %.0fms", ms))
                } else {
                    Self.writeLog("engine: Transformer 预热失败")
                }
            }
            return try? await translateMachine("ok")
        }
    }

    /// 每次启动从 Transformer 重新试起（自动兜底状态不跨会话）。
    func resetSwitch() {
        mtSwitch.reset(phase: .transformer)
        refreshRouteText()
    }

    /// 翻译侧手动切到兜底（true）/ 切回 Transformer（false）。返回是否真的发生了切换。
    @discardableResult
    func useFallback(_ on: Bool) -> Bool {
        let changed = on ? mtSwitch.forceFallback() : mtSwitch.forceTransformer()
        if changed {
            trace("fallback: 翻译 手动\(on ? "切到兜底" : "切回 Transformer")")
            refreshRouteText()
        }
        return changed
    }

    /// 验收/排查用：翻译侧兜底状态机的当前计数
    var mtDebugState: String {
        "\(mtSwitch.phase.rawValue) ok=\(mtSwitch.okCount) fail=\(mtSwitch.failCount)"
    }

    private func refreshRouteText() {
        switch runMode {
        case .fallbackOnly:
            routeText = "兜底机翻 · \(activeBackend)"
        case .transformer:
            routeText = "Transformer · \(mtModel.label)"
        case .autoFallback:
            routeText = mtSwitch.phase == .fallback
                ? "兜底机翻（自动兜底中）"
                : "Transformer · \(mtModel.label)"
        }
    }

    // MARK: Transformer 复核（过程验证第二层，2026-12-28）

    /// 是否有翻译请求正在打 llama-server（= LocalLLMTranslator.translationBusy，runOnce 真实分支 +1 / -1；
    /// 复核只在它为 false 的翻译空闲空档发）。
    var isTranslating: Bool { llm.translationBusy }

    /// 复核门禁：当前翻译通道是否在走 Transformer。
    /// fallbackOnly → false；transformer → true；autoFallback → 未处在兜底相位（mtSwitch.phase != .fallback）。
    /// `probeForceTransformerInactive` 只给验收探针用（强制视为非 Transformer 通道）。
    var probeForceTransformerInactive = false
    var transformerRouteActive: Bool {
        if probeForceTransformerInactive { return false }
        switch runMode {
        case .fallbackOnly: return false
        case .transformer: return true
        case .autoFallback: return mtSwitch.phase != .fallback
        }
    }

    /// 翻译真要打 llama-server 前的钩子（AppModel 接到「取消在途复核」上：翻译永远优先）。
    private var onTranslationStartHook: (() -> Void)?
    func setTranslationStartHook(_ h: (() -> Void)?) {
        onTranslationStartHook = h
        llm.onTranslationStart = h
    }

    /// 复核用：调当前翻译模型（同一个 llm 实例 / 同一个目标语言 / 同一个 llama-server）。
    /// 不走翻译缓存 / 单飞 / 并发闸门，不计延迟与 auto_fallback 统计；服务不在线直接抛错（不拉起服务）。
    func reviewTranslation(source: String, translation: String) async throws -> (raw: String, ms: Double) {
        try await llm.review(source: source, translation: translation)
    }

    /// 兜底机翻（旧通道：在线接口 / 端侧语言包）
    private func translateMachine(_ text: String) async throws -> (String, Double) {
        try await translateSingle(text)
    }

    /// Transformer 翻译（Qwen3.5，本机 llama-server）。
    /// timeout 为 nil 时不设上限（transformer 模式 / 显式调用）；有值则超时抛 RoutingError.timeout。
    private func translateTransformer(_ text: String, timeout: Double?) async throws -> (String, Double) {
        let llm = self.llm
        let t0 = Date()
        if let timeout {
            let out = try await Self.withTimeout(seconds: timeout) { try await llm.translate(text).0 }
            return (out, Date().timeIntervalSince(t0))
        }
        let (out, ms) = try await llm.translate(text)
        return (out, ms / 1000)
    }

    /// auto_fallback：优先 Transformer；单次超阈值 / 失败立刻用兜底机翻顶上（译文不中断），
    /// 连续 failStreak 次超阈值 → 进兜底；兜底满 trialIntervalSec 后下一句拿 Transformer 试切：
    /// 连续 recoverStreak 次正常 → 切回，否则继续兜底。
    private func translateAuto(_ text: String) async throws -> (String, Double) {
        if mtSwitch.phase == .fallback, mtSwitch.beginProbe() {
            trace("fallback: 翻译 兜底已满 \(Int(policy.trialIntervalSec))s，开始试切 Transformer（\(mtModel.label)）")
        }
        if mtSwitch.phase == .fallback {
            lastTried = "machine"; lastRoute = "machine"
            return try await translateMachine(text)
        }
        lastTried = "transformer"
        let t0 = Date()
        do {
            let (out, secs) = try await translateTransformer(text, timeout: policy.thresholdMs / 1000)
            let ms = secs * 1000
            transformerLatencyMs = ms
            logTransition(mtSwitch.note(ms))
            lastRoute = "transformer"
            refreshRouteText()
            return (out, secs)
        } catch {
            // 超阈值（被取消）或 Transformer 挂了：本次立刻用兜底机翻，译文不中断
            let ms = max(Date().timeIntervalSince(t0) * 1000, policy.thresholdMs + 1)
            logTransition(mtSwitch.note(ms))
            trace(String(format: "fallback: 翻译 Transformer 本次 %.0fms 未达标（%@）→ 本次改用兜底机翻", ms, "\(error)"))
            lastRoute = "machine"
            refreshRouteText()
            return try await translateMachine(text)
        }
    }

    private func logTransition(_ tr: AutoFallbackSwitch.Transition) {
        switch tr {
        case .none: break
        case .toFallback(let why), .toTransformer(let why):
            trace("fallback: " + why)
            refreshRouteText()
        }
    }

    /// 兜底机翻 + 超时（2026-12-27 P1：auto_fallback / fallback_only 下队列等译文超时后，
    /// 先拿兜底机翻顶一下再上屏，不闪原文）。成功返回（译文, 秒）；超时 / 失败返回 nil。
    func machineFallback(_ text: String, timeout: Double) async -> (String, Double)? {
        do {
            let r = try await Self.withTimeout(seconds: timeout) {
                try await self.translateMachine(text)
            }
            guard !r.0.isEmpty else { return nil }
            return r
        } catch {
            return nil
        }
    }

    /// 带超时的调用：超时抛 RoutingError.timeout，并取消还在跑的 Transformer 请求。
    private static func withTimeout<T: Sendable>(seconds: Double,
                                                 _ op: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await op() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                throw RoutingError.timeout(ms: seconds * 1000)
            }
            defer { group.cancelAll() }
            guard let r = try await group.next() else { throw EngineError.notReady }
            return r
        }
    }

    private func pump() async {
        while pumping {
            if jobs.isEmpty {
                try? await Task.sleep(nanoseconds: 15_000_000)
                continue
            }
            let job = jobs.removeFirst()
            guard let s = session else {
                job.continuation.resume(throwing: EngineError.noSession)
                continue
            }
            let t0 = Date()
            do {
                let r = try await s.translate(job.text)
                let dt = Date().timeIntervalSince(t0)
                lastLatencyMs = dt * 1000
                job.continuation.resume(returning: (r.targetText, dt))
            } catch {
                lastError = "\(error)"
                job.continuation.resume(throwing: error)
            }
        }
    }
}
