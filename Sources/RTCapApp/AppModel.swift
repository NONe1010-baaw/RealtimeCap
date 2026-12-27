import AppKit
import AVFoundation
import Foundation
import RTCore
import SwiftUI
import Translation

// MARK: - 字幕条目

struct Cue: Identifiable, Equatable, Sendable {
    let id: UUID
    var source: String
    var target: String
    var isFinal: Bool
    var asrMs: Double
    var mtMs: Double
    /// 对应队列里的句号;译文迟到时靠它回填,而不是靠原文再比一遍
    var sentenceID: Int?
    /// 该句原文版本。用于丢弃较旧请求的迟到结果。
    var revision: Int
    /// 对应 SubtitleLog 落盘流水的行号（2026-12-27 P0：回填/替换时同步改磁盘同一行，磁盘不留原文占位）
    var logRow: Int?

    init(id: UUID = UUID(), source: String, target: String,
         isFinal: Bool = false, asrMs: Double = 0, mtMs: Double = 0,
         sentenceID: Int? = nil, revision: Int = 0, logRow: Int? = nil) {
        self.id = id
        self.source = source
        self.target = target
        self.isFinal = isFinal
        self.asrMs = asrMs
        self.mtMs = mtMs
        self.sentenceID = sentenceID
        self.revision = revision
        self.logRow = logRow
    }

    var latencyMs: Double { asrMs + mtMs }
}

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

// MARK: - 设置界面状态

/// 翻译走哪条路。用户可选的只有两种,不给"自动"——
/// 自动意味着有一条看不见的降级链,用户以为在用本地、实际每句都上传。
enum TranslationMode: String, CaseIterable, Identifiable {
    case local
    case online

    var id: String { rawValue }
    var label: String { self == .local ? "本地" : "在线" }
    var blurb: String {
        switch self {
        case .local: return "使用端侧模型,不联网。延迟最低,内容不离开本机;需预先下载语言包。"
        case .online: return "使用网络接口,无需下载语言包。需要联网,原文与译文会离开本机。"
        }
    }
}

/// 设置窗口顶部分段的分组(对应 HIG「settings window 的 toolbar 切换 pane」)。
/// 顺序就是分段控件的从左到右。
/// 设置窗口的 4 个页签（2026-12-27 设置精简：语音并入「通用」；页签是自绘纯文字，不用系统玻璃分段）。
enum SettingsPane: String, CaseIterable, Identifiable {
    case general
    case subtitles
    case models
    /// 「验证」= 体验验证（检查识别→断句→端点→递进翻译→定稿翻译，给正常/注意/异常 + 人话建议）
    case verify

    var id: String { rawValue }
    var label: String {
        switch self {
        case .general: return "通用"
        case .subtitles: return "字幕"
        case .models: return "模型"
        case .verify: return "验证"
        }
    }
    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .subtitles: return "captions.bubble"
        case .models: return "shippingbox"
        case .verify: return "checkmark.seal"
        }
    }
}

/// 独立于视图的状态容器。
/// 本机仅有 Command Line Tools,缺少 SwiftUIMacros 插件,`@State` 不可用,
/// 因此把界面临时状态统一放在 ObservableObject 里,用 @ObservedObject 观察。
@MainActor
final class SettingsUIState: ObservableObject {
    @Published var presetName = ""
    @Published var appearanceExpanded = false
    @Published var displayExpanded = false
    @Published var positionExpanded = false
    @Published var presetsExpanded = false
    @Published var speechExpanded = false
    @Published var modelsExpanded = false
    @Published var diagnosticsExpanded = false
    /// 通用页「高级」折叠（默认收起：翻译方式 本地/在线 等不常用项）
    @Published var advancedExpanded = false
    /// 字幕页「位置微调」折叠（格内水平 / 格内垂直；默认收起）
    @Published var offsetsExpanded = false
    @Published var installedPacksExpanded = false
    /// 设置窗口上次停留的分段(HIG: 重新打开时回到最近看过的一页)。
    @Published var settingsPane: SettingsPane = SettingsUIState.initialPane() {
        didSet {
            guard oldValue != settingsPane else { return }
            UserDefaults.standard.set(settingsPane.rawValue, forKey: "settingsPane")
        }
    }

    static func initialPane() -> SettingsPane {
        if let raw = UserDefaults.standard.string(forKey: "settingsPane"),
           let p = SettingsPane(rawValue: raw) {
            return p
        }
        return .general
    }

}

// MARK: - 主模型

@MainActor
final class AppModel: ObservableObject {

    @MainActor static let shared = AppModel()

    init() {
        // 开会话:先删旧文件再新建 —— 上次若是强杀退出,这里就是兜底清空
        SubtitleLog.shared.beginSession()
        styleStore.onStyleChange = { [weak self] in
            self?.overlay.styleDidChange()
        }
        // 预热翻译通道:首次翻译要付连接握手(实测 771ms),提前付掉,
        // 免得第一句字幕比后面慢半秒。结果丢弃,失败只记日志。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.warmUpEngine()
        }
        trace("app launched")
        overlay.clickThrough = clickThrough
        overlay.alwaysOnTop = alwaysOnTop
        // 启动就算一次占用,设置页一打开就能看到数字,不必等用户点「刷新」
        refreshOfflineInfo()
        if translationMode == .local {
            engine.dropRemote()
        } else {
            // 不在启动时探测:选了在线不代表现在就要发请求,等用户点「开始」
            // 或主动切换时再测。但通道文案得先对上,别停在「未就绪」。
            engine.noteBackend("在线 · 待探测")
        }
        // 模型路由：把启动时读到的运行模式 / 翻译模型 / 阈值下发给引擎（默认 auto_fallback）
        do {
            let c = currentRoutingConfig()
            asrSwitch.policy = c.policy
            engine.configure(runMode: c.runMode, model: c.mtTransformer, policy: c.policy)
            engine.targetLocale = targetLocale
        }
        // 过程验证第二层：Transformer 复核的依赖闭包 + 翻译开始钩子（默认开，见 reviewAllowedNow 门禁）
        installProcessReviewerWiring()
        // 过程验证（默认开）会修识别 / 断句 / 翻译里的瑕疵；旧探针断言的是「原流程逐字一致」的输出，
        // 所以除专门的过程验证探针（RTCAP_PROCPROBE）外，带任何旧探针键启动的实例一律临时挂起
        // （不改 enabled、不落盘，动完即弃）。正常使用不受影响。
        // RTCAP_REVIEWLIVE：只给「实机复核冒烟」用（RTCAP_AUTOSTART + RTCAP_FEEDWAV + 过程验证/复核都开），
        // 不跑探针、不改别的行为；没有这个键时与改造前逐字一致。
        if !UserDefaults.standard.bool(forKey: "RTCAP_PROCPROBE"),
           !UserDefaults.standard.bool(forKey: "RTCAP_REVIEWPROBE"),
           !UserDefaults.standard.bool(forKey: "RTCAP_REVIEWLIVE") {
            let probeKeys = ["RTCAP_ANIMPROBE", "RTCAP_DUPPROBE", "RTCAP_QUEUEPROBE", "RTCAP_CUEPROBE", "RTCAP_LLMPROBE",
                             "RTCAP_SCREENPROBE", "RTCAP_LONGPROBE", "RTCAP_LONGPROBE_BILINGUAL", "RTCAP_FLOODPROBE",
                             "RTCAP_RACEPROBE", "RTCAP_GAPPROBE", "RTCAP_TTSPROBE", "RTCAP_ECHOTEST", "RTCAP_MOUSEPROBE",
                             "RTCAP_POSPROBE", "RTCAP_MODELPROBE", "RTCAP_MODEPROBE", "RTCAP_DISPLAYPROBE", "RTCAP_HOLDPROBE",
                             "RTCAP_BACKLOGPROBE", "RTCAP_ENDPROBE", "RTCAP_LINEPROBE", "RTCAP_LATPROBE", "RTCAP_QPROBE",
                             "RTCAP_NEARPROBE", "RTCAP_RANGEPROBE", "RTCAP_LOOPPROBE", "RTCAP_REPEATPROBE", "RTCAP_DUPUXPROBE",
                             "RTCAP_FEEDWAV", "RTCAP_VERIFYPROBE", "RTCAP_AUTOSTART", "RTCAP_SETTINGSWRITE", "RTCAP_SETTINGSDUMP"]
            if probeKeys.contains(where: { UserDefaults.standard.bool(forKey: $0) }) {
                processVerification.suspendedForProbe = true
            }
        }
        // 自动化验证用:defaults write com.realtimecap.desktop RTCAP_AUTOSTART -bool YES
        // 后启动即自动开始,无需手动点按钮。正常使用不受影响。
        if UserDefaults.standard.bool(forKey: "RTCAP_AUTOSTART") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.start()
            }
        }
        // 浮层视觉效果验证用:不接音频,直接喂几段长短不一的字幕
        if UserDefaults.standard.bool(forKey: "RTCAP_DEMO") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.startDemo()
            }
        }
        // 语音自激验证用:对照三组排除策略,看采集会不会拾取自己的朗读
        if UserDefaults.standard.bool(forKey: "RTCAP_ECHOTEST") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.runEchoTest()
            }
        }
        // 朗读链路验证用:走真实的「定稿 → 朗读」路径
        if UserDefaults.standard.bool(forKey: "RTCAP_TTSPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.runTTSProbe()
            }
        }
        // 朗读停顿验收:同一段模拟对白,对照「定稿才念」与「边说边念」
        if UserDefaults.standard.bool(forKey: "RTCAP_GAPPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.runGapProbe()
            }
        }
        // 设置链路验证用:改样式 → 预览/浮层跟着变 → 防抖落盘
        if UserDefaults.standard.bool(forKey: "RTCAP_SETTINGSTEST") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                self?.runSettingsProbe()
            }
        }
        // 持久化验收 1:把内存里的**当前生效设置**打成一行 JSON,用于重启后比对
        if UserDefaults.standard.bool(forKey: "RTCAP_SETTINGSDUMP") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.dumpEffectiveSettings(reason: "restart")
            }
        }
        // 持久化验收 2:模拟用户改设置(不打开设置窗口),再回读 style.json
        if UserDefaults.standard.bool(forKey: "RTCAP_SETTINGSWRITE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.runSettingsWriteProbe()
            }
        }
        // 本地模型管理验收:查状态 + 对已装语言点一次「下载」(应是幂等,不重下)
        if UserDefaults.standard.bool(forKey: "RTCAP_MODELPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.runModelProbe()
            }
        }
        // 「手动管理」验收:用一个一定没装的语言走一遍真实构造 + prepare 决策,
        // 证明手动模式下**不下载**。自动模式不去试 —— 那会真的往机器上装包。
        if UserDefaults.standard.bool(forKey: "RTCAP_MODELPOLICY") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.runModelPolicyProbe()
            }
        }
        // 「显示译文 / 显示原文」四种组合验收:打印每种组合解析出的行与浮层尺寸
        if UserDefaults.standard.bool(forKey: "RTCAP_DISPLAYPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.runDisplayProbe()
            }
        }
        // 「字幕停留 / 保留上一句」验收:定稿留屏、到期清屏、旧句上移、计时不误伤新句
        if UserDefaults.standard.bool(forKey: "RTCAP_HOLDPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.runHoldProbe()
            }
        }
        // 浮层过渡（字幕块交叉淡化）验收：分阶段驱动 + 逐帧几何/透明度日志（RTCAP_ANIMPROBE）
        if UserDefaults.standard.bool(forKey: "RTCAP_ANIMPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                self?.runAnimProbe()
            }
        }
        // 「九宫格定位」验收:九个锚点 × 三个格内位置,打印格、中心与两种可用范围
        if UserDefaults.standard.bool(forKey: "RTCAP_POSPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.runPositionProbe()
            }
        }
        // 「打断循环」探针:每 3.5 秒重复提交同一句,必须只留一条
        if UserDefaults.standard.bool(forKey: "RTCAP_LOOPPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.runLoopProbe()
            }
        }
        // 「近似重复」探针:同一句被识别两次(差一个字)应合并
        if UserDefaults.standard.bool(forKey: "RTCAP_NEARPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.runNearProbe()
            }
        }
        // 「音频区间判重」探针:同段音频反复定稿必须被挡,新音频必须放行
        if UserDefaults.standard.bool(forKey: "RTCAP_RANGEPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.runRangeProbe()
            }
        }
        // 「历史快照」探针:跑一段后把 cues 的原文/译文打出来,用于自证有没有截断
        if UserDefaults.standard.bool(forKey: "RTCAP_CUESDUMP") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 31) { [weak self] in
                guard let self else { return }
                for c in self.cues.suffix(12) {
                    self.trace("cuedump: [\(c.source)] => [\(c.target.isEmpty ? "无译文" : c.target)]")
                }
                self.trace("cuedump: done")
            }
        }
        // 「排空速度」探针:五句全部就绪后,量队列多久排空
        if UserDefaults.standard.bool(forKey: "RTCAP_BACKLOGPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.runBacklogProbe()
            }
        }
        // 「端到端」探针:走真实入队+真实翻译,量"定稿→上屏"
        if UserDefaults.standard.bool(forKey: "RTCAP_ENDPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.runEndToEndProbe()
            }
        }
        // 「延迟」探针:实测翻译往返耗时(不需要音频)
        if UserDefaults.standard.bool(forKey: "RTCAP_LATPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.runLatencyProbe()
            }
        }
        // 「行组合」探针:双语/单语/译文缺失时各画哪几行
        if UserDefaults.standard.bool(forKey: "RTCAP_LINEPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.runLineProbe()
            }
        }
        // 「保序队列」探针:五句快语速 + 译文乱序返回
        if UserDefaults.standard.bool(forKey: "RTCAP_QUEUEPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.runQueueProbe()
            }
        }
        // 「记录上限」探针:快速灌 150 条,看内存是否被截到上限、磁盘是否全量
        if UserDefaults.standard.bool(forKey: "RTCAP_FLOODPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.runFloodProbe()
            }
        }
        // 「快语速抢占」探针:A 的译文还没回来,B 已经到,模拟错配
        if UserDefaults.standard.bool(forKey: "RTCAP_RACEPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.runRaceProbe()
            }
        }
        // 「重复定稿」探针:同一句连续定稿 10 次,看历史记录会不会跟着涨
        if UserDefaults.standard.bool(forKey: "RTCAP_DUPPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.runDuplicateProbe()
            }
        }
        // 「连续长句」体验探针:12 句长句按真实节奏推进,60ms 采样面板几何
        if UserDefaults.standard.bool(forKey: "RTCAP_LONGPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.runLongSentenceProbe()
            }
        }
        // 队列「等译文超时 → 先走兜底机翻再上屏」验收探针（RTCAP_QPROBE=YES，2026-12-27 新增；auto_fallback / fallback_only 用）
        if UserDefaults.standard.bool(forKey: "RTCAP_QPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.runQProbe()
            }
        }
        // 「历史与落盘」判重 / 短句合并 / 同步落盘 验收探针（RTCAP_CUEPROBE=YES，2026-12-27 新增）
        if UserDefaults.standard.bool(forKey: "RTCAP_CUEPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.runCueProbe()
            }
        }
        // Transformer 客户端并发合并 / 缓存 / 闸门 / 模拟延迟 验收探针（RTCAP_LLMPROBE=YES，2026-12-27 新增）
        if UserDefaults.standard.bool(forKey: "RTCAP_LLMPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.runLLMProbe()
            }
        }
        // 旧「验证」页（体验验证 5 步）探针（2026-12-27 新增；页面已改为过程验证，探针保留）
        if UserDefaults.standard.bool(forKey: "RTCAP_VERIFYPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.runVerifyProbe()
            }
        }
        // 过程验证探针（RTCAP_PROCPROBE=YES）：4 种瑕疵都被修好 + 关掉开关回原样
        if UserDefaults.standard.bool(forKey: "RTCAP_PROCPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.runProcProbe()
            }
        }
        // Transformer 复核探针（RTCAP_REVIEWPROBE=YES）：过程验证第二层 8 步断言（verify-review.sh）
        if UserDefaults.standard.bool(forKey: "RTCAP_REVIEWPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.runReviewProbe()
            }
        }
        // 「点击穿透命中区」验收探针（RTCAP_MOUSEPROBE=YES，2026-12-27 新增）
        if UserDefaults.standard.bool(forKey: "RTCAP_MOUSEPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.runMouseProbe()
            }
        }
        // 「模型模式」验收探针:三种运行模式下的翻译路由 / 自动兜底切换（可配合 RTCAP_SIM_TRANSFORMER_MS）
        if UserDefaults.standard.bool(forKey: "RTCAP_MODEPROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.runModeProbe()
            }
        }
    }

    /// 「模型模式」验收探针（RTCAP_MODEPROBE=YES）。
    ///
    /// 不开采集、不碰音频：直接走 `engine.translate` 打几枪，看路由落点与切换日志。
    ///   fallback_only → 应全部 route=machine，无 Transformer 调用
    ///   transformer   → 应全部 route=transformer
    ///   auto_fallback → 先把 Transformer 模拟成 2000ms（> 阈值）打 3 次：前 2 次尝试 transformer
    ///                   但落点 machine（译文不断），第 3 次直接 machine；随后恢复 0ms、过试切间隔
    ///                   再打 3 次 → 全部 transformer（切回）
    /// 最后用独立状态机实例验一遍识别侧的阈值 / 判定窗口 / 切回逻辑。
    private func runModeProbe() {
        Task { @MainActor in
            let c = self.currentRoutingConfig()
            self.trace("modeprobe: start runMode=\(c.runMode.rawValue) mt=\(c.mtTransformer.rawValue) threshold=\(Int(c.policy.thresholdMs))ms fail=\(c.policy.failStreak) recover=\(c.policy.recoverStreak) trial=\(Int(c.policy.trialIntervalSec))s asrPlan=\(self.desiredASRPlan().tag)")

            func hit(_ i: Int) async {
                await self.modeProbeHit(i)
            }

            switch c.runMode {
            case .fallbackOnly, .transformer:
                for i in 1...3 {
                    await hit(i)
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
            case .autoFallback:
                LocalLLMTranslator.simulatedLatencyMs = 2000
                self.trace("modeprobe: 阶段1 模拟 Transformer 延迟 2000ms（> \(Int(c.policy.thresholdMs))ms）")
                for i in 1...3 {
                    await hit(i)
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
                self.trace("modeprobe: 阶段1 结束 phase=\(self.engine.mtPhase.rawValue) route=\(self.engine.routeText)")

                // 2026-12-27：恢复阶段改用模拟延迟 100ms（模拟路径只睡不打真实服务）——
                // 以前设回 0ms 依赖真实 llama-server 回得比阈值快，高负载下实测 1506ms > 1500ms 误判失败。
                LocalLLMTranslator.simulatedLatencyMs = 100
                let wait = c.policy.trialIntervalSec + 0.4
                self.trace(String(format: "modeprobe: 阶段2 恢复 100ms（模拟延迟，不打真实服务），等 %.1fs 过试切间隔", wait))
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                for i in 4...6 {
                    await hit(i)
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
                self.trace("modeprobe: 阶段2 结束 phase=\(self.engine.mtPhase.rawValue) route=\(self.engine.routeText)")
                LocalLLMTranslator.simulatedLatencyMs = 0
            }

            // 识别侧状态机（独立实例，不碰正在用的状态）：阈值 → 连续 N 次切兜底 → 到点试切 → 连续 M 次正常切回
            let p = c.policy
            let sw = AutoFallbackSwitch(side: "识别", policy: p)
            var transitionedToFallback = false
            for _ in 0..<p.failStreak {
                if case .toFallback = sw.note(p.thresholdMs + 200) { transitionedToFallback = true }
            }
            let phaseAfterFail = sw.phase.rawValue
            let later = Date().addingTimeInterval(p.trialIntervalSec + 0.01)
            let canProbe = sw.shouldProbe(now: later)
            let probed = sw.beginProbe(now: later)
            var transitionedBack = false
            for _ in 0..<p.recoverStreak {
                if case .toTransformer = sw.note(p.thresholdMs - 200) { transitionedBack = true }
            }
            self.trace("modeprobe: asrmachine threshold=\(Int(p.thresholdMs)) failStreak=\(p.failStreak) recoverStreak=\(p.recoverStreak) toFallback=\(transitionedToFallback) afterFail=\(phaseAfterFail) canProbe=\(canProbe) began=\(probed) toTransformer=\(transitionedBack) final=\(sw.phase.rawValue)")
            self.trace("modeprobe: done")
        }
    }

    /// modeprobe 的一枪：走 engine.translate 并打印 尝试→落点→耗时→译文
    private func modeProbeHit(_ i: Int) async {
        do {
            let (out, elapsed) = try await engine.translate("Hello everyone, welcome to today's technology news.")
            trace(String(format: "modeprobe: #%d tried=%@ route=%@ ms=%.0f out=%@ state=%@",
                         i, engine.lastTried, engine.lastRoute, elapsed * 1000,
                         String(out.prefix(28)), engine.mtDebugState))
        } catch {
            trace("modeprobe: #\(i) 失败 \(error)")
        }
    }

    /// 队列「等译文超时 → 先走兜底机翻」验收探针（RTCAP_QPROBE=YES，2026-12-27 新增）。
    /// 造一个已超时、还没译文的队首（#900），走真实的 advanceQueue：
    ///   auto_fallback / fallback_only → 不直接上原文，先 machineFallback（≤0.8s）拿到译文再上屏；
    ///   transformer → 保持原行为（原文占位）。
    private func runQProbe() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.clearHistory()
            self.pending.removeAll()
            self.pending.append(PendingSentence(
                id: 900, source: "Hello everyone, welcome to today's technology news.",
                target: nil, settledAt: self.now() - 2.0, sourceRevision: 1, targetRevision: nil))
            self.advanceQueue()
            let deadline = Date().addingTimeInterval(3)
            while self.pending.contains(where: { $0.id == 900 }) && Date() < deadline {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            let same = Self.normalizedForCompare(self.currentTarget) == Self.normalizedForCompare(self.currentSource)
            self.trace("qprobe: mode=\(self.runMode.rawValue) source=[\(self.currentSource.prefix(20))] target=[\(self.currentTarget.prefix(28))] sameAsSource=\(same) committed=\(self.currentCommitted)")
            self.clearHistory()
            self.trace("qprobe: done")
        }
    }

    /// 「历史与落盘」验收探针（RTCAP_CUEPROBE=YES，2026-12-27 新增）。
    /// 直接走 commitCurrent / updateCueTarget 同一套路径，覆盖：
    ///   s1 基本写入（内存 cues 与磁盘流水逐行一致）
    ///   s2 A→B→A（最近 3 条判重：同一句不再落第二条）
    ///   s3 短句改写合并（「Welcome.」→「Welcome to today's…」替换上一条，不新开）
    ///   s4 同一句号变长（仍替换同一行）
    ///   s5 原文占位提交 → 迟到译文回填（内存 + 磁盘同步改，磁盘不留原文占位）
    ///   final 全场一致 + 无重复
    private func runCueProbe() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            // 注意：局部函数在 Swift 5 里不继承 @MainActor 隔离 —— 这里用闭包（继承 MainActor 隔离）
            let disk: () -> [String] = { SubtitleLog.shared.snapshot().map { "\($0.source)||\($0.target)" } }
            let mem: () -> [String] = { self.cues.map { "\($0.source)||\($0.target)" } }
            let commit: (String, String, Int?) -> Void = { src, dst, sid in
                self.currentSource = src
                self.currentTarget = dst
                self.currentSentenceID = sid
                self.shownSentenceID = sid
                self.currentSourceRevision = 1
                self.currentTargetRevision = 1
                self.targetIsProvisional = false
                self.commitCurrent(final: true, announce: false, leaveOnScreen: true)
            }
            self.clearHistory()
            commit("Hello everyone.", "大家好。", 1)
            commit("Welcome.", "欢迎。", 2)
            self.trace("cueprobe: s1 cues=\(self.cues.count) rows=\(disk().count) sync=\(mem() == disk())")
            commit("Hello everyone.", "大家好。", 3)   // A→B→A
            self.trace("cueprobe: s2-aba cues=\(self.cues.count) rows=\(disk().count) last=\(disk().last ?? "-")")
            commit("Welcome to today's technology news.", "欢迎收听今天的科技新闻。", 4)
            self.trace("cueprobe: s3-merge cues=\(self.cues.count) rows=\(disk().count) last=\(disk().last ?? "-") sync=\(mem() == disk())")
            commit("Welcome to today's technology news. More details later.", "欢迎收听今天的科技新闻。稍后有更多报道。", 4)
            self.trace("cueprobe: s4-grow cues=\(self.cues.count) rows=\(disk().count) last=\(disk().last ?? "-") sync=\(mem() == disk())")
            commit("Please subscribe to our channel.", "Please subscribe to our channel.", 5)
            let before = disk().last ?? "-"
            if let idx = self.cues.lastIndex(where: { $0.sentenceID == 5 }) {
                self.updateCueTarget(idx, "请订阅我们的频道。")
            }
            self.trace("cueprobe: s5-backfill sync=\(mem() == disk()) before=\(before) after=\(disk().last ?? "-")")
            let keys = self.cues.map { Self.normalizedForCompare($0.source) }
            self.trace("cueprobe: final cues=\(self.cues.count) rows=\(disk().count) sync=\(mem() == disk()) dup=\(keys.count != Set(keys).count)")
            self.clearHistory()
            self.trace("cueprobe: done")
        }
    }

    /// Transformer 客户端验收探针（RTCAP_LLMPROBE=YES，2026-12-27 新增）：
    ///   same x6 —— 同一文本 6 路并发 → 只发 1 个请求（in-flight 合并）
    ///   cache-hit —— 第二次同一文本 → 0 个请求
    ///   sim 200ms —— 模拟延迟只睡不打服务、不读写缓存
    ///   two-different —— 两个不同文本并发 → 闸门默认 1：2 个请求串行
    private func runLLMProbe() {
        Task.detached {
            let llm = LocalLLMTranslator(model: .qwen3_0_8b)
            let stamp = Int(Date().timeIntervalSince1970)
            let text = "Probe sentence \(stamp): the meeting starts at 3:30 tomorrow afternoon."
            let before = LocalLLMTranslator.requestCount
            let t0 = Date()
            let outs: [String] = await withTaskGroup(of: String?.self) { g in
                for _ in 0..<6 { g.addTask { try? await llm.translate(text).0 } }
                var r: [String] = []
                for await o in g { if let o { r.append(o) } }
                return r
            }
            let wall = Date().timeIntervalSince(t0) * 1000
            let req = LocalLLMTranslator.requestCount - before
            TranslationEngine.writeLog(String(format: "llmprobe: same x6 wall=%.0fms requests=%d ok=%d unique=%d out=%@",
                                             wall, req, outs.count, Set(outs).count, String(outs.first?.prefix(40) ?? "-")))
            let b2 = LocalLLMTranslator.requestCount
            _ = try? await llm.translate(text)
            TranslationEngine.writeLog("llmprobe: cache-hit requests=\(LocalLLMTranslator.requestCount - b2)")
            let b3 = LocalLLMTranslator.requestCount
            LocalLLMTranslator.simulatedLatencyMs = 200
            let s0 = Date()
            let simOut = try? await llm.translate("sim probe \(stamp)")
            let simMs = Date().timeIntervalSince(s0) * 1000
            LocalLLMTranslator.simulatedLatencyMs = 0
            TranslationEngine.writeLog(String(format: "llmprobe: sim 200ms → %.0fms requests=%d out=%@",
                                             simMs, LocalLLMTranslator.requestCount - b3, String(simOut?.0.prefix(24) ?? "-")))
            let b4 = LocalLLMTranslator.requestCount
            let t1 = Date()
            await withTaskGroup(of: String?.self) { g in
                g.addTask { try? await llm.translate("Second probe sentence \(stamp) about the weather.").0 }
                g.addTask { try? await llm.translate("Third probe sentence \(stamp) about sports news.").0 }
                for await _ in g {}
            }
            TranslationEngine.writeLog(String(format: "llmprobe: two-different wall=%.0fms requests=%d",
                                             Date().timeIntervalSince(t1) * 1000, LocalLLMTranslator.requestCount - b4))
            TranslationEngine.writeLog("llmprobe: done")
        }
    }

    /// 验收用:「显示译文 / 显示原文」两个开关的四种组合各走一遍。
    ///
    /// 只测「浮层看起来对不对」是不够的 —— 错法是**面板高度按两行算、实际只画一行**,
    /// 肉眼看着正常,换句长点的话就开始裁字。所以这里从渲染前的测量口取值:
    /// 每种组合打印「解析出的两行」和「量出来的浮层宽高」,由外部脚本断言相对关系。
    private func runDisplayProbe() {
        let target = "我们得谈谈昨晚发生的事,它的影响比我们想的大得多。"
        let source = "We need to talk about what happened last night, because it changes more than we thought."
        let maxWidth = CGFloat(900)
        let original = styleStore.style

        for (t, s) in [(true, true), (true, false), (false, true), (false, false)] {
            var st = original
            st.showTarget = t
            st.showSource = s
            let lines = st.lines(target: target, source: source)
            let size = lines.isEmpty
                ? .zero
                : SubtitleMetrics.size(style: st, lines: lines, maxWidth: maxWidth)
            trace("displayprobe: 译文=\(t ? 1 : 0) 原文=\(s ? 1 : 0)"
                  + " 行=\(lines.target.isEmpty ? 0 : 1)/\(lines.source.isEmpty ? 0 : 1)"
                  + " 原文行数=\(lines.sourceMaxLines) 空=\(lines.isEmpty)"
                  + " w=\(Int(size.width)) h=\(Int(size.height))")
        }

        styleStore.style = original
        trace("displayprobe: 已还原译文=\(original.showTarget ? 1 : 0) 原文=\(original.showSource ? 1 : 0)")
    }

    // MARK: 浮层过渡验收探针（RTCAP_ANIMPROBE，2026-12-27 第三版：原地交叉淡化）

    private func emitAnimPhase(_ name: String) {
        let ms = Int(Date().timeIntervalSince1970 * 1000)
        trace("animprobe: phase=\(name) t=\(ms) window=\(overlay.windowNumber)")
    }

    /// 2026-12-27 第三版「原地交叉淡化」过渡验收探针（RTCAP_ANIMPROBE=YES）。
    ///
    /// 分阶段驱动：旧配置兼容 → 首次显示（只淡入）→ 同句增长 / 变灰（原地换字、无过渡）
    /// → 换句（新块原地 0→1，老块原地 1→0，同时同长 0.30s）→ 快速连续换句（0.1s × 3，最多两块）
    /// → 清屏（当前块 + 正在淡出的老块一起淡出）→ 直接切换（无过渡、不保留老块）
    /// → 预览浮层（只淡入 / 只淡出）。
    /// 每阶段打 `animprobe: phase=<名> t=<毫秒> window=<窗口号>`；浮层逐帧打
    /// `animprobe: f= t= kind= blocks= cur{a= r= tb= ov= n=} old{...} oldphase= rem=`；
    /// 另有 `oldconf` / `old-remove` / `ev blockWillBeReplaced` / `ev reconcile` 事件行。
    /// 外部脚本用 `screencapture -l <窗口号>` 以 ≥10 帧/秒抓帧，配合日志逐帧核对。
    ///
    /// 走的是正式路径（直接改 currentSource/currentTarget、pushCurrentUp、clearOnScreen、previewOverlay），
    /// 不另写一套假布局。
    private func runAnimProbe() {
        Task { @MainActor in
            animProbeActive = true
            defer { animProbeActive = false }
            let orig = styleStore.style
            var st = orig
            st.transition.mode = .fade
            st.transition.duration = 0.30
            st.hold.mode = .fixed
            st.hold.seconds = 1.6
            st.showTarget = true
            st.showSource = true
            st.size.dynamicLines = true
            st.size.maxLines = 2
            st.position.autoWidth = false
            st.position.maxWidthRatio = 0.62
            st.position.includeSystemBars = false
            st.position.anchor = .bottomCenter
            st.position.offsetX = 0.5
            st.position.offsetY = 0.4
            styleStore.style = st
            if !overlayOn { overlayOn = true }
            if !overlay.isVisible { overlay.show(model: self) }
            overlay.styleDidChange()
            try? await Task.sleep(nanoseconds: 300_000_000)

            // 0) 旧配置兼容：缺 oldFadeDuration → 默认 0.80；越界 → 夹到 2.00；label=交叉淡化
            do {
                let oldJSON = #"{"mode":"fade","schemaVersion":2,"duration":0.30}"#.data(using: .utf8)!
                let dec = try JSONDecoder().decode(TransitionStyle.self, from: oldJSON)
                let clampJSON = #"{"mode":"fade","oldFadeDuration":9}"#.data(using: .utf8)!
                let clamped = try JSONDecoder().decode(TransitionStyle.self, from: clampJSON)
                trace(String(format: "animprobe: oldconf missing=%.2f clamped=%.2f label=%@",
                             dec.oldFadeDuration, clamped.oldFadeDuration, TransitionStyle.Mode.fade.label))
            } catch {
                trace("animprobe: oldconf error=\(error)")
            }

            // 1) 首句：屏上空的 → 只做淡入（原地、最终位置与尺寸），无老块
            clearOnScreen()
            try? await Task.sleep(nanoseconds: 400_000_000)
            fullShownAt = 0
            emitAnimPhase("firstShow")
            currentSource = "First line appears at its final position."
            currentTarget = "第一句：只做淡入，不做位移或尺寸动画。"
            try? await Task.sleep(nanoseconds: 1_100_000_000)

            // 2) 同句内增长：原地换字，框向上长（不动透明度、不产生淡入淡出）
            emitAnimPhase("sameGrow")
            currentSource = "First line appears at its final position, and then the same sentence grows much longer to wrap into two lines."
            currentTarget = "第一句：同句内文字变长、换行时，框直接换成新尺寸——底部锚点边固定不动，向上长，已有文字不跳动，不做淡入淡出。"
            try? await Task.sleep(nanoseconds: 1_100_000_000)

            // 3) 同句内译文变灰（投机译文）→ 原地换色，不做过渡
            emitAnimPhase("sameProvisional")
            targetIsProvisional = true
            try? await Task.sleep(nanoseconds: 400_000_000)
            targetIsProvisional = false
            try? await Task.sleep(nanoseconds: 500_000_000)

            // 4) 换句（交叉淡化）：新块原地 0→1、老块原地 1→0，同时进行 0.30s，块不移动
            emitAnimPhase("nextSentence")
            pushCurrentUp()
            currentSource = "The second sentence appears in place while the first one fades out."
            currentTarget = "第二句：新块原地淡入、老块原地淡出，只变透明度，块不移动。"
            try? await Task.sleep(nanoseconds: 1_200_000_000)

            // 5) 快速连续换句（0.1s 间隔）：始终最多两块；新句一来立刻丢弃正在淡出的老块，用当前块当新老块
            emitAnimPhase("rapid")
            pushCurrentUp()
            currentSource = "Rapid A replaces the previous block."
            currentTarget = "快速连换 A：第一下。"
            try? await Task.sleep(nanoseconds: 100_000_000)
            pushCurrentUp()
            currentSource = "Rapid B arrives before the fade finishes."
            currentTarget = "快速连换 B：第二下，上一块立刻被替换成老块。"
            try? await Task.sleep(nanoseconds: 100_000_000)
            pushCurrentUp()
            currentSource = "Rapid C is the final one."
            currentTarget = "快速连换 C：第三下，最后停在第二块与第三块。"
            try? await Task.sleep(nanoseconds: 1_100_000_000)

            // 6) 清屏：新句上来 0.10s（两块都还在淡入/淡出中）就清屏 → 当前块 + 老块一起淡出
            emitAnimPhase("clear")
            pushCurrentUp()
            currentSource = "Clear test: a new sentence arrives, then the whole overlay is cleared mid-fade."
            currentTarget = "清屏测试：新句上来后还没淡完就清屏，两块一起淡出。"
            // 等新块真的开始淡入并走到 ≥0.15 再清屏（原先固定 sleep 100ms：机器负载高时 reconcile 还没跑
            // 就清了，清屏瞬间当前块 alpha=0，测不到「当前块 + 老块一起淡出」；纯探针时机，不改浮层行为）。
            let clearWaitStart = Date()
            var sawFadeIn = false
            while Date().timeIntervalSince(clearWaitStart) < 0.30 {
                let a = overlay.probeCurrentAlpha
                if !sawFadeIn, a < 0.95 { sawFadeIn = true }
                if sawFadeIn, a >= 0.15 { break }
                try? await Task.sleep(nanoseconds: 12_000_000)
            }
            clearOnScreen()
            try? await Task.sleep(nanoseconds: 1_100_000_000)

            // 7) 直接切换：没有任何淡入淡出，也不保留老块
            var cutStyle = st
            cutStyle.transition.mode = .cut
            styleStore.style = cutStyle
            emitAnimPhase("cut")
            currentSource = "Cut mode: sentence one."
            currentTarget = "直接切换：第一句。"
            try? await Task.sleep(nanoseconds: 600_000_000)
            pushCurrentUp()
            currentSource = "Cut mode: sentence two replaces it in one frame."
            currentTarget = "直接切换：第二句，同帧替换。"
            try? await Task.sleep(nanoseconds: 600_000_000)

            // 8) 切回 fade 后清屏（单块淡出）
            emitAnimPhase("restore")
            clearOnScreen()
            styleStore.style = st
            try? await Task.sleep(nanoseconds: 900_000_000)

            // 9) 预览浮层：空屏→只淡入；预览结束只淡出
            emitAnimPhase("preview")
            previewOverlay(seconds: 1.2)
            try? await Task.sleep(nanoseconds: 2_600_000_000)

            clearOnScreen()
            styleStore.style = orig
            styleStore.flush()
            try? await Task.sleep(nanoseconds: 80_000_000)
            emitAnimPhase("done")
        }
    }

    /// 「点击穿透命中区」验收探针（RTCAP_MOUSEPROBE=YES，2026-12-27）。
    ///
    /// 复现用户设置（鼠标穿透=关，要拖字幕）：画布是整块透明大窗口，只有落在字幕块上的鼠标才算命中。
    /// 这里不走合成点击（会点到用户正在用的浮层），只做两件真实的事：
    ///   1) 用浮层同一套几何问「画布空白点 / 字幕块中心点」算不算命中 → hitBlank 应为 0、hitBlock 应为 1；
    ///   2) 等 30Hz 轮询跑起来后，核对面板真实的 ignoresMouseEvents == !命中(当前鼠标位置)。
    private func runMouseProbe() {
        Task { @MainActor in
            let orig = styleStore.style
            let wasCT = clickThrough
            var st = orig
            st.position.autoWidth = false
            st.position.maxWidthRatio = 0.5
            st.position.includeSystemBars = false
            st.position.anchor = .bottomCenter
            st.position.offsetX = 0.5
            st.position.offsetY = 0.3
            styleStore.style = st
            if !overlayOn { overlayOn = true }
            if !overlay.isVisible { overlay.show(model: self) }
            clickThrough = false          // 用户的设置：要拖字幕 → 鼠标穿透关
            currentSource = "Mouse probe: click on the block to drag it."
            currentTarget = "鼠标探针：只有字幕块接收鼠标，画布空白处照常穿透。"
            targetIsProvisional = false
            try? await Task.sleep(nanoseconds: 600_000_000)

            let canvas = overlay.canvasRectForProbe
            let block = overlay.currentBlockRectForProbe ?? .zero
            let blockPt = NSPoint(x: block.midX, y: block.midY)
            // 画布左下角往里 12pt：在画布内、又离字幕块很远 → 应算空白（穿透）
            let blankPt = NSPoint(x: canvas.minX + 12, y: canvas.minY + 12)
            let hitBlock = overlay.probeMouseHits(blockPt)
            let hitBlank = overlay.probeMouseHits(blankPt)

            // 等轮询按当前鼠标位置接管一次，再核对面板真实状态
            try? await Task.sleep(nanoseconds: 250_000_000)
            let mouse = NSEvent.mouseLocation
            let mouseHit = overlay.probeMouseHits(mouse)
            let ignores = overlay.ignoresMouseEventsForProbe
            let expected = !mouseHit
            trace("mouseprobe: hitBlock=\(hitBlock ? 1 : 0) hitBlank=\(hitBlank ? 1 : 0) canvas=\(Int(canvas.width))x\(Int(canvas.height)) block=\(Int(block.width))x\(Int(block.height))")
            trace("mouseprobe: tick mouseHit=\(mouseHit ? 1 : 0) ignores=\(ignores ? 1 : 0) expected=\(expected ? 1 : 0) match=\(ignores == expected ? 1 : 0)")
            trace("mouseprobe: ct=\(clickThrough ? 1 : 0) done")

            clickThrough = wasCT
            styleStore.style = orig
            clearOnScreen()
        }
    }

    /// 「九宫格定位」验收。
    ///
    /// 位置算法是纯几何,不需要真采集;这里把 9 个锚点 × 3 个格内位置全算一遍,
    /// 由外部脚本断言:格不重叠且拼满、边列/边排能贴到边界、中心始终落在本格内。
    /// 用固定尺寸,避免断言依赖当前字号。
    private func runPositionProbe() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        let full = screen.frame
        let size = CGSize(width: 800, height: 120)

        for bars in [false, true] {
            let area = bars ? full : visible
            var base = PositionStyle()
            base.includeSystemBars = bars
            for anchor in PositionStyle.Anchor.allCases {
                base.anchor = anchor
                let cell = base.cell(in: area)
                for (ox, oy) in [(0.0, 0.0), (0.5, 0.5), (1.0, 1.0)] {
                    var p = base
                    p.offsetX = ox
                    p.offsetY = oy
                    let c = p.center(for: size, in: area)
                    trace(String(format:
                        "posprobe: bars=%d anchor=%@ ox=%.2f oy=%.2f "
                        + "area=(%.1f,%.1f,%.1f,%.1f) cell=(%.1f,%.1f,%.1f,%.1f) "
                        + "center=(%.1f,%.1f) size=(%.0f,%.0f) "
                        + "visible=(%.1f,%.1f,%.1f,%.1f) full=(%.1f,%.1f,%.1f,%.1f)",
                        bars ? 1 : 0, anchor.rawValue, ox, oy,
                        area.minX, area.minY, area.width, area.height,
                        cell.minX, cell.minY, cell.width, cell.height,
                        c.x, c.y, size.width, size.height,
                        visible.minX, visible.minY, visible.width, visible.height,
                        full.minX, full.minY, full.width, full.height))
                }
            }
        }
        for bars in [false, true] {
            let area = bars ? full : visible
            var p = PositionStyle()
            p.includeSystemBars = bars
            let auto = p.maxWidth(forAreaWidth: area.width)
            p.autoWidth = false
            p.maxWidthRatio = 0.7
            let manual = p.maxWidth(forAreaWidth: area.width)
            trace(String(format: "posprobe: width bars=%d auto=%.1f manual=%.1f area=%.1f",
                        bars ? 1 : 0, auto, manual, area.width))
        }
        trace("posprobe: done")
    }

    /// 「打断循环」探针。
    ///
    /// 真实故障:暂停/切桌面后识别器每 3–4 秒重吐同一句。3 秒墙钟窗口刚好过期,
    /// 每次都放行一条 —— 日志里 1207 次"跳过重复定稿"都发生在窗口内,
    /// 窗口一过期就漏。这里按 3.5 秒间隔重复提交,断言历史只留一条。
    private func runLoopProbe() {
        Task { @MainActor in
            let text = "我活下来了，这句话会每隔三秒半被重复提交一次，用来验证打断后不会循环输出。"
            for round in 1...4 {
                self.currentSource = text
                self.currentTarget = "我活下来了"
                self.commitCurrent(final: false)
                self.trace("loopprobe: round \(round) cues=\(self.cues.count)")
                try? await Task.sleep(nanoseconds: 3_500_000_000)
            }
            self.trace("loopprobe: done cues=\(self.cues.count)")
        }
    }

    /// 「近似重复」探针。
    ///
    /// 用户实测:同一句在播放中被识别两次,两条只差一个字(水缸/龟缸),
    /// 文本相等与音频区间两道闸都挡不住。这里验判据,并验合并后历史只留一条。
    private func runNearProbe() {
        let a = "你知道吗？你真的可以看到老龙虾夫妇在他们的水缸里走来走去，你知道，拿着爪子，就像"
        let b = "你知道吗？你真的可以看到老龙虾夫妇在他们的龟缸里走来走去，你知道，拿着爪子，就像..."
        let c = "这是一句完全不同的话，和上面没有任何关系，用来确认不会误判。"
        let d = "你知道吗？"
        trace("nearprobe: 差一字 repeated=\(isNearDuplicate(a, b))")
        trace("nearprobe: 完全不同 repeated=\(isNearDuplicate(a, c))")
        trace("nearprobe: 长短悬殊 repeated=\(isNearDuplicate(a, d))")

        Task { @MainActor in
            self.enqueueSettled(a, translate: false)
            let firstID = self.pending.last?.id ?? -1
            self.completePending(id: firstID, target: "译文A")
            try? await Task.sleep(nanoseconds: 300_000_000)
            self.enqueueSettled(b, translate: false)
            try? await Task.sleep(nanoseconds: 600_000_000)
            self.trace("nearprobe: cues=\(self.cues.count) 末条字数=\(self.cues.last?.source.count ?? 0) pending=\(self.pending.count)")
            self.trace("nearprobe: done")
        }
    }

    /// 「音频区间判重」探针:只验判据本身。
    ///
    /// 真实故障:视频暂停后识别器每几秒重吐一次同样的结果,`rangeEnd` 不动,
    /// 墙钟判重挡不住;按"音频有没有前进"判断才可靠。
    private func runRangeProbe() {
        lastSettledText = ""
        lastSettledRangeEnd = .infinity
        trace("rangeprobe: 首次 repeated=\(isRepeatedSettled("同一句", rangeEnd: 10.0))")

        lastSettledText = "同一句"
        lastSettledRangeEnd = 10.0
        trace("rangeprobe: 同文本同区间 repeated=\(isRepeatedSettled("同一句", rangeEnd: 10.0))")
        trace("rangeprobe: 同文本微漂 repeated=\(isRepeatedSettled("同一句", rangeEnd: 10.02))")
        trace("rangeprobe: 同文本新音频 repeated=\(isRepeatedSettled("同一句", rangeEnd: 10.5))")
        trace("rangeprobe: 新文本同区间 repeated=\(isRepeatedSettled("另一句", rangeEnd: 10.0))")
        trace("rangeprobe: done")
    }

    /// 「排空速度」探针:五句一起就绪,看队列多久把它们放完。
    ///
    /// 这直接量的是"积压时每句要多等多久" —— 由 `queueTickInterval` 决定。
    private func runBacklogProbe() {
        Task { @MainActor in
            for i in 1...5 {
                self.enqueueSettled("积压第 \(i) 句,用于测量队列排空速度。", translate: false)
            }
            // 一次性把所有译文补齐,排除翻译耗时,只看队列本身
            let ids = Array(self.pending.map(\.id))
            for id in ids {
                self.completePending(id: id, target: "译\(id)")
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            self.trace("backlogprobe: done pending=\(self.pending.count)")
        }
    }

    /// 「端到端」探针:真实入队 + 真实翻译,量「定稿 → 上屏」。
    ///
    /// 这是 App 能负责的那一段(ASR 定稿之后);`lat:` 行由 advanceQueue 打印。
    private func runEndToEndProbe() {
        let texts = [
            "第一句,用来量端到端延迟的短句。",
            "第二句稍长一些,因为我们想看在真实翻译往返下,上屏要等多久,以及队列会不会额外增加等待。",
            "第三句,继续观察。",
        ]
        Task { @MainActor in
            await self.waitRemoteIfNeeded()
            for t in texts {
                self.enqueueSettled(t)
                try? await Task.sleep(nanoseconds: 1_200_000_000)
            }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            self.trace("endprobe: done")
        }
    }

    /// 「延迟」探针:实测翻译往返,并按长度分三档,看耗时是否随句子变长。
    ///
    /// ASR 那一段(音频结束 → 定稿)由识别框架决定,App 改不了;能改的是
    /// 「定稿 → 上屏」这一段的排队与渲染,以及翻译通道的往返。
    private func runLatencyProbe() {
        let samples = [
            "I want you to understand something very clearly before we go any further, because what happened last night was not an accident and it was not something that anybody could have predicted, and if we are going to move forward together then you need to know exactly what you are agreeing to.",
        ]
        Task { @MainActor in
            await self.waitRemoteIfNeeded()
            for (i, text) in samples.enumerated() {
                let t0 = now()
                do {
                    let (out, elapsed) = try await self.engine.translate(text)
                    self.trace(String(format: "latprobe: #%d len=%d mt=%.0fms out(%d字)=%@",
                                      i + 1, text.count, elapsed * 1000, out.count, String(out.suffix(40))))
                } catch {
                    self.trace("latprobe: #\(i + 1) 失败 \(error)")
                }
                self.trace(String(format: "latprobe: #%d 端到端 %.0fms", i + 1, (now() - t0) * 1000))
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            self.trace("latprobe: done")
        }
    }

    /// 「行组合」探针:只调 `lines()` 这个纯函数,不碰界面。
    ///
    /// 规则:先行句(上一句)只画主行;当前句按显示开关画译文/原文;
    /// 译文缺失(target 退回原文)时不能把同一句画两遍。
    private func runLineProbe() {
        func dump(_ name: String, _ style: SubtitleStyle) {
            let l = style.lines(target: "当前译文", source: "当前原文",
                                previousTarget: "上一句译文", previousSource: "上一句原文")
            trace("lineprobe: \(name) t=\(l.target) s=\(l.source) prev=\(l.previous) sMax=\(l.sourceMaxLines)")
        }
        var bilingual = SubtitleStyle()
        bilingual.showTarget = true
        bilingual.showSource = true
        dump("双语", bilingual)

        let same = bilingual.lines(target: "同一句", source: "同一句",
                                   previousTarget: "上一句译文", previousSource: "上一句原文")
        trace("lineprobe: 译文缺失 t=\(same.target) s=[\(same.source)]")

        var targetOnly = SubtitleStyle()
        targetOnly.showTarget = true
        targetOnly.showSource = false
        dump("只看译文", targetOnly)

        var sourceOnly = SubtitleStyle()
        sourceOnly.showTarget = false
        sourceOnly.showSource = true
        dump("只看原文", sourceOnly)

        var noPrev = bilingual
        noPrev.hold.keepPrevious = false
        dump("双语不留上一句", noPrev)
        trace("lineprobe: done")
    }

    /// 「保序队列」探针。
    ///
    /// 复现:五句连着定稿(200ms 一句),译文按乱序返回(B 最早、A 最晚)。
    /// 断言:上屏顺序与说话顺序一致;每条译文落在自己那句上;积压 >3 时降不透明度。
    private func runQueueProbe() {
        Task { @MainActor in
            let texts = ["甲句:第一句内容,用来验证队列顺序是否正确。",
                         "乙句:第二句内容,它的译文最早返回。",
                         "丙句:第三句内容。",
                         "丁句:第四句内容。",
                         "戊句:第五句内容。"]
            for t in texts {
                self.enqueueSettled(t, translate: false)
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            self.trace("queueprobe: 入队完毕 pending=\(self.pending.count) alpha=\(self.backlogAlpha)")

            // 乱序回填:2→3→4→5→1
            for (id, tr) in [(2, "乙译"), (3, "丙译"), (4, "丁译"), (5, "戊译"), (1, "甲译")] {
                try? await Task.sleep(nanoseconds: 120_000_000)
                self.completePending(id: id, target: tr)
            }
            try? await Task.sleep(nanoseconds: 2_500_000_000)

            let order = self.cues.suffix(5).map { String($0.source.prefix(1)) }.joined()
            let pairs = self.cues.suffix(5).map { "\($0.source.prefix(1))→\($0.target)" }.joined(separator: " ")
            self.trace("queueprobe: 顺序=\(order) 配对=\(pairs)")
            self.trace("queueprobe: 结束 pending=\(self.pending.count) alpha=\(self.backlogAlpha) cues=\(self.cues.count)")
            self.trace("queueprobe: done")
        }
    }

    /// 「记录上限」探针:灌 150 条互不相同的字幕。
    ///
    /// 断言两件事:内存只留 `maxCuesInMemory` 条;磁盘流水是全量。
    /// 少了任何一条都说明"降内存"是以丢记录为代价换来的 —— 那不是需求。
    private func runFloodProbe() {
        Task { @MainActor in
            let total = 150
            for i in 1...total {
                self.currentSource = "第 \(i) 条测试字幕,用于验证内存上限与磁盘流水是否对得上。"
                self.currentTarget = "第 \(i) 条译文"
                self.commitCurrent(final: true, leaveOnScreen: true)
            }
            let mem = self.cues.count
            let disk = SubtitleLog.shared.lineCountOnDisk()
            self.trace("floodprobe: 写入 \(total) 条,内存 \(mem),磁盘 \(disk),上限 \(Self.maxCuesInMemory)")
            self.trace("floodprobe: done")
        }
    }

    /// 「快语速抢占」探针。
    ///
    /// 真实时序:A 定稿 → 发出翻译(异步)→ B 的识别结果先到,把 `currentSource` 覆盖成 B
    /// → A 的译文迟到,写进 `currentTarget` → `commitCurrent` 用「B 的原文 + A 的译文」提交。
    /// 这里按同一顺序驱动状态,复现"前句被覆盖 + 后句拿到前句译文"。
    private func runRaceProbe() {
        let a = "第一句:我们原本以为这件事已经彻底过去了,直到那天晚上她把旧文件放回桌上。"
        let b = "第二句:她什么也没说,只是把杯子推到一边,然后起身走向门口。"

        trace("race: 开始 cues=\(cues.count)")
        currentSource = a
        currentTarget = ""
        trace("race: A 定稿待译 cur=\(currentSource.prefix(6)) target空=\(currentTarget.isEmpty ? 1 : 0)")

        // B 抢进来(A 的译文尚未返回)
        currentSource = b
        currentTarget = ""
        trace("race: B 到达 cur=\(currentSource.prefix(6)) A是否还在=\(currentSource == a ? 1 : 0)")

        // A 的译文迟到,直接写进全局 currentTarget
        currentTarget = "A的译文(迟到)"
        commitCurrent(final: true, leaveOnScreen: true)
        if let last = cues.last {
            trace("race: 迟到提交 cues=\(cues.count) 记录=\(last.source.prefix(6))→\(last.target.prefix(10))")
        }

        // B 自己的译文随后到达
        currentTarget = "B的译文"
        commitCurrent(final: true, leaveOnScreen: true)
        if let last = cues.last {
            trace("race: B译文提交 cues=\(cues.count) 记录=\(last.source.prefix(6))→\(last.target.prefix(10))")
        }
        trace("race: done cues=\(cues.count)")
    }

    /// 「重复定稿」探针。
    ///
    /// 复现方式:切到桌面、视频被打断后,识别器会把"最后一句"反复定稿。
    /// 这里直接按最坏情况喂 10 次同一句的定稿,观察 `cues` 是否每条都记一次 ——
    /// 记一次就说明 App 侧没有"同一句只提交一次"的保护,靠识别器自觉。
    private func runDuplicateProbe() {
        let sentence = "我们原本以为这件事已经彻底过去了,直到那天晚上她把那份旧文件重新放回桌上。"
        trace("dupprobe: 开始 cues=\(cues.count)")
        Task { @MainActor in
            for round in 1...10 {
                self.currentSource = sentence
                self.currentTarget = sentence
                self.commitCurrent(final: true, leaveOnScreen: true)
                self.trace("dupprobe: round \(round) cues=\(self.cues.count) "
                           + "prev=\(self.previousTarget.isEmpty ? 0 : 1) cur=\(self.currentTarget.isEmpty ? 0 : 1)")
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            // 判重不能误杀真正的下一句:紧接着提交一句不同的,必须能落地
            self.currentSource = "这是完全不同的一句,用来确认判重没有把正常换句也挡掉。"
            self.currentTarget = self.currentSource
            self.commitCurrent(final: true, leaveOnScreen: true)
            self.trace("dupprobe: 换句后 cues=\(self.cues.count)")
            self.trace("dupprobe: done cues=\(self.cues.count)")
        }
    }

    /// 「连续长句」体验探针。
    ///
    /// 复现真实节奏:每句 3 个 partial(各 0.5s 递增)→ 定稿 → 0.7s 后下一句把它顶上去。
    /// 全程每 60ms 采样一次面板 frame 与两侧字数,写 CSV 交给外部脚本统计抖动。
    /// 走的是正式路径(`commitCurrent` / `pushCurrentUp` / `relayout`),不另写一套布局 ——
    /// 否则测出来的不是用户看到的东西。
    private func runLongSentenceProbe() {
        // 探针要单独把浮层叫起来:正常流程里浮层由「开始翻译」或预览触发,
        // 只跑探针时它不会自己出现,采样就会全是 nil(第一次跑就踩了这个)。
        if !overlayOn { overlayOn = true }
        if !overlay.isVisible { overlay.show(model: self) }
        overlay.styleDidChange()

        let path = "/tmp/rtcap-long.csv"
        try? "t,x,y,w,h,cur,prev\n".write(toFile: path, atomically: true, encoding: .utf8)
        guard let fh = FileHandle(forWritingAtPath: path) else { return }
        let start = Date()

        let sampler = Task { @MainActor in
            while !Task.isCancelled {
                if let s = self.overlay.debugSnapshot {
                    let t = Date().timeIntervalSince(start)
                    let line = String(format: "%.2f,%.1f,%.1f,%.1f,%.1f,%d,%d\n",
                                      t, s.frame.minX, s.frame.minY, s.frame.width, s.frame.height,
                                      s.curChars, s.prevChars)
                    fh.write(line.data(using: .utf8) ?? Data())
                }
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
        }

        Task { @MainActor in
            for (i, sentence) in Self.longSentences.enumerated() {
                if self.currentCommitted { self.pushCurrentUp() }
                for frac in [0.35, 0.7, 1.0] {
                    let n = max(6, Int(Double(sentence.count) * frac))
                    let text = String(sentence.prefix(n))
                    // 双语模式下原文行用英文占位:真实场景里原文往往比译文长,
                    // 拿中文当原文会低估行数与高度。
                    let bilingual = UserDefaults.standard.bool(forKey: "RTCAP_LONGPROBE_BILINGUAL")
                    self.currentTarget = text
                    self.currentSource = bilingual
                        ? String(Self.longEnglishPlaceholder.prefix(max(20, Int(Double(Self.longEnglishPlaceholder.count) * frac))))
                        : text
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                self.commitCurrent(final: true, leaveOnScreen: true)
                self.trace("longprobe: sentence \(i + 1) len=\(sentence.count)")
                try? await Task.sleep(nanoseconds: 700_000_000)
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            sampler.cancel()
            self.trace("longprobe: done")
        }
    }

    /// 双语测试用的英文原文占位(≈100 字符,一行放不下,会折成两行)。
    private static let longEnglishPlaceholder =
        "We thought all of this had been over long ago, until she put that old file back on the table that night."

    /// 测试语料:长度集中在 36–52 字,模拟翻译字幕的典型长句。
    private static let longSentences: [String] = [
        "我们原本以为这件事已经彻底过去了,直到那天晚上她把那份旧文件重新放回桌上。",
        "如果你现在就走,我们之前商量好的所有安排都会作废,到时候没人能替你收拾这个局面。",
        "他说这话的时候语气很平静,但手指一直在桌面上敲,那是我第一次觉得他在说谎。",
        "整个房间安静了大概十秒钟,然后她轻声问我,是不是从一开始就知道结果会变成这样。",
        "我知道你不想听这些,可我必须在你做决定之前把那天发生的事原原本本地讲一遍。",
        "外面下着雨,车停在路边一直没有熄火,我们就那样坐着谁也不说话,等了将近半个小时。",
        "那份清单上写着十二个名字,其中三个已经被划掉,而划掉它们的人此刻正坐在我对面。",
        "你也许会觉得我反应过度,但换成任何一个人,在看到那封信的第二页时都会做出同样的选择。",
        "后来我花了很长时间才明白,他那天之所以没有回头,并不是因为他不在乎,而是因为他不敢。",
        "我们把所有的证据按时间顺序摆在桌上,才发现真正的问题从来不是谁撒了谎这么简单。",
        "如果这段对话被第三个人听到,他大概会以为我们在争吵,其实我们只是在确认同一件事。",
        "灯熄掉之后,走廊尽头那扇门开了一条缝,有人站在那里听了很久,然后又悄悄把门关上了。",
    ]

    /// 「字幕停留 / 保留上一句」验收。
    ///
    /// 这类逻辑有两种典型错法,都不是"看起来不对"能发现的:
    /// a) 定稿即撤屏 —— 用户根本来不及看第二眼;
    /// b) 计时器把**下一句**清掉 —— 表现为字幕偶发一闪就没了。
    /// 所以除了停多久,还要走一遍换句:旧句上移、新句留下、旧计时不许误伤新句。
    private func runHoldProbe() {
        Task {
            let original = styleStore.style
            var st = original

            // A 固定 2 秒:定稿后留在屏幕上,到点由计时器清掉
            st.hold.mode = .fixed
            st.hold.seconds = 2.0
            st.hold.keepPrevious = true
            styleStore.style = st
            currentSource = "Hold probe A: fixed hold."
            currentTarget = "停留探针 A:固定两秒,到点自动清屏。"
            trace("holdprobe: A commit")
            commitCurrent(final: true, announce: false, leaveOnScreen: true)
            try? await Task.sleep(nanoseconds: 3_400_000_000)
            trace("holdprobe: A after3.4s target=\(currentTarget.isEmpty ? 0 : 1)")

            // B 自动:长句按字数估算,应当明显长于 A 的两秒
            st.hold.mode = .auto
            styleStore.style = st
            currentSource = "Hold probe B: auto hold with a long sentence."
            currentTarget = "停留探针 B:这一句故意写得很长,自动模式按字数估算阅读时间,字数越多停留越久,所以它应当明显长于 A 的两秒。"
            trace("holdprobe: B commit chars=\(currentTarget.count)")
            commitCurrent(final: true, announce: false, leaveOnScreen: true)

            // B2 停留期内来新句:旧句上移,且旧计时不能把新句清掉
            try? await Task.sleep(nanoseconds: 900_000_000)
            pushCurrentUp()
            currentSource = "Hold probe B2: next sentence."
            currentTarget = "停留探针 B2:新句顶上来。"
            trace("holdprobe: B2 prev=\(previousTarget.isEmpty ? 0 : 1) cur=\(currentTarget.isEmpty ? 0 : 1)")
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            trace("holdprobe: B2 after2.6s cur=\(currentTarget.isEmpty ? 0 : 1) prev=\(previousTarget.isEmpty ? 0 : 1)")

            // C 关掉「保留上一句」:同一个动作不应再留上一句
            var off = original
            off.hold.keepPrevious = false
            off.hold.mode = .fixed
            off.hold.seconds = 6
            styleStore.style = off
            currentSource = "Hold probe C."
            currentTarget = "停留探针 C:关掉保留上一句。"
            pushCurrentUp()
            trace("holdprobe: C keepPrev=0 prev=\(previousTarget.isEmpty ? 0 : 1) cur=\(currentTarget.isEmpty ? 0 : 1)")

            // D 打开:应留下
            var on = off
            on.hold.keepPrevious = true
            styleStore.style = on
            currentSource = "Hold probe D."
            currentTarget = "停留探针 D:打开保留上一句。"
            pushCurrentUp()
            trace("holdprobe: D keepPrev=1 prev=\(previousTarget.isEmpty ? 0 : 1)")

            // E 落盘:改成一个可辨认的值并立刻刷盘,由外部脚本读 style.json 取证
            var persisted = original
            persisted.hold.mode = .fixed
            persisted.hold.seconds = 6
            styleStore.style = persisted
            styleStore.flush()
            trace("holdprobe: E persisted fixed=6.0")
            // 留出窗口给外部脚本读 style.json(它在 App 之外看文件,不采信这行日志)
            try? await Task.sleep(nanoseconds: 2_600_000_000)

            clearOnScreen()
            styleStore.style = original
            styleStore.flush()
            trace("holdprobe: done restored")
        }
    }

    /// 模型管理的两条分支都要走一遍:
    /// 已装 → `assetInstallationRequest` 返回 nil,必须报「本来就在本机」而不是「下载失败」;
    /// 未装 → 才真去装。这里只跑前者(后者会真的往用户机器上装包)。
    private func runModelProbe() {
        Task {
            await models.refresh(source: sourceLocale, target: targetLocale)
            trace("modelprobe: refresh asr=\(models.asr.label) mt=\(models.mt.label)")

            await models.downloadASR(source: sourceLocale)
            trace("modelprobe: asr-download asr=\(models.asr.label) note=\(models.note)")

            await models.downloadTranslation(source: sourceLocale, target: targetLocale)
            trace("modelprobe: mt-download mt=\(models.mt.label) note=\(models.note)")
            trace("modelprobe: done 翻译方式=\(translationMode.rawValue) 通道=\(engine.activeBackend)")
        }
    }

    /// 「手动管理」是否真的拦住了下载 —— 用一个**一定没装**的语言跑到模型检查那一步。
    ///
    /// 为什么不直接看界面文案:文案只能证明"写了这句话",证明不了
    /// `prepare()` 真的在下载前就返回。这里走 `makeTranscriber`(和正式启动同一个构造点),
    /// 抛出的 `ModelUnavailable.manual` 就是"没装、按手动停下"的硬证据。
    /// 自动模式只打印一行状态,不去试装:那会真往用户机器上下几十上百 MB。
    private func runModelPolicyProbe() {
        Task {
            trace("modelpolicy: autoInstallModels=\(autoInstallModels ? 1 : 0)")
            guard !autoInstallModels else {
                trace("modelpolicy: auto=skipped(不试装)")
                return
            }
            let probeLocale = Locale(identifier: "ja-JP")
            let tr = makeTranscriber(locale: probeLocale)
            do {
                try await tr.prepare()
                trace("modelpolicy: manual=prepared(意外:ja 竟然已装或自动下载了)")
            } catch let e as StreamTranscriber.ModelUnavailable {
                trace("modelpolicy: manual=stopped manual_flag=\(e.manual ? 1 : 0)")
            } catch {
                trace("modelpolicy: manual=other \(error)")
            }
        }
    }

    /// 把当前生效的设置在日志里打一行(sortedKeys,便于外部脚本逐项断言)。
    private func dumpEffectiveSettings(reason: String) {
        let s = styleStore.style
        let dict: [String: Any] = [
            "reason": reason,
            "opacity": s.opacity,
            "bgKind": s.background.kind.rawValue,
            "cornerRadius": s.background.cornerRadius,
            "fontFamily": s.font.family,
            "fontWeight": s.font.weight,
            "sourceScale": s.font.sourceScale,
            "fontSize": s.size.fontSize,
            "lineSpacing": s.size.lineSpacing,
            "maxLines": s.size.maxLines,
            "showTarget": s.showTarget,
            "showSource": s.showSource,
            "keepPrevious": s.hold.keepPrevious,
            "holdMode": s.hold.mode.rawValue,
            "holdSeconds": s.hold.seconds,
            "anchor": s.position.anchor.rawValue,
            "offsetX": s.position.offsetX,
            "offsetY": s.position.offsetY,
            "maxWidthRatio": s.position.maxWidthRatio,
            "autoWidth": s.position.autoWidth,
            "cuesCount": cues.count,
            "maxCuesInMemory": Self.maxCuesInMemory,
            "logLines": SubtitleLog.shared.lineCountOnDisk(),
            "pendingCount": pendingCount,
            "backlogAlpha": backlogAlpha,
            "provisional": targetIsProvisional,
            "cues": cues.map { ["s": String($0.source.prefix(40)), "t": String($0.target.prefix(40))] },
            "transitionMode": s.transition.mode.rawValue,
            "transitionDuration": s.transition.duration,
            "overlayOn": overlayOn,
            "clickThrough": clickThrough,
            "alwaysOnTop": alwaysOnTop,
            "translationMode": translationMode.rawValue,
            "autoInstallModels": autoInstallModels,
            "runMode": runMode.rawValue,
            "asrTransformerModel": asrTransformerModel.rawValue,
            "asrFallbackModel": asrFallbackModel.rawValue,
            "mtTransformerModel": mtTransformerModel.rawValue,
            "fallbackThresholdMs": fallbackThresholdMs,
            "fallbackFailStreak": currentRoutingConfig().policy.failStreak,
            "fallbackRecoverStreak": currentRoutingConfig().policy.recoverStreak,
            "fallbackTrialIntervalSec": currentRoutingConfig().policy.trialIntervalSec,
            "mtRoute": engine.routeText,
            "asrActivePlan": asrActivePlan.tag,
            "sourceLocale": sourceLocale,
            "targetLocale": targetLocale,
            "speechEnabled": speech.enabled,
            "speechRate": speech.rate,
            "speechVolume": speech.volume,
            "speechVoice": speech.voiceID,
            "presets": styleStore.presets.map { $0.name },
            "presetIsCurrent": styleStore.presets.last.map { $0.style == styleStore.style } ?? false
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return }
        TranslationEngine.writeLog("settingsdump: \(json)")
    }
    /// 验收用:改一批设置(等价于用户拖滑块/点开关),不打开设置窗口,
    /// 然后回读 style.json —— 证明落盘不依赖设置窗口是否活着。
    private func runSettingsWriteProbe() {
        var s = styleStore.style
        s.opacity = 0.47
        s.background.kind = .liquidGlass
        s.background.cornerRadius = 21
        s.font.family = "STKaiti"
        s.font.weight = 7
        s.font.sourceScale = 0.62
        s.size.fontSize = 41
        s.size.lineSpacing = 9
        s.size.maxLines = 4
        // 两个显示开关各自独立落盘:一个关、一个开,才验得出"独立"
        s.showTarget = false
        s.showSource = true
        s.position.anchor = .topLeft
        s.position.offsetX = 0.38
        s.position.offsetY = 0.62
        s.position.maxWidthRatio = 0.66
        styleStore.style = s

        // 预设也是用户数据:存一份当前样式,重启后应该还在
        styleStore.presets.removeAll()
        styleStore.addPreset(named: "验收预设A")

        clickThrough = false
        alwaysOnTop = false
        speech.enabled = false
        speech.rate = 0.61
        speech.volume = 0.42
        speech.voiceID = ""
        trace("settingswrite: 已改样式与开关,等待防抖落盘")

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self else { return }
            let url = self.styleStore.fileURL
            let data = (try? Data(contentsOf: url)) ?? Data()
            let text = String(data: data, encoding: .utf8) ?? ""
            let ok = text.contains("\"fontSize\":41") && text.contains("\"STKaiti\"")
            self.trace("settingswrite: style.json 落盘=\(ok) bytes=\(data.count) path=\(url.path)")
        }
    }

    /// 验收用:模拟用户在设置页拖滑块,确认样式链路(预览刷新 + 面板重排 + 存盘)通着。
    private func runSettingsProbe() {
        if !overlayOn { overlayOn = true }
        previewOverlay(seconds: 120)

        // 切到设置标签并把主窗口提到最前,验证预览时浮层会让位。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            UserDefaults.standard.set("settings", forKey: "rootTab")
            self.overlay.setSettingsVisible(true)
            NSApp.windows.first { $0.title == "实时翻译" }?.makeKeyAndOrderFront(nil)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self else { return }
            var s = self.styleStore.style
            s.size.fontSize = 38
            s.opacity = 0.55
            s.background.color = RGBA(r: 0.12, g: 0.16, b: 0.30, a: 1)
            s.position.anchor = .topCenter
            s.position.offsetY = 0.4
            self.styleStore.style = s
            self.overlay.styleDidChange()
            self.trace("settingstest: 样式已改 fontSize=38 opacity=0.55 anchor=topCenter")
        }
    }

    // MARK: 回声自激对照实验

    private final class Meter: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var peak: Float = 0
        private(set) var callbacks = 0

        func feed(_ buffer: AVAudioPCMBuffer) {
            var m: Float = 0
            if let data = buffer.floatChannelData {
                let ch = Int(buffer.format.channelCount)
                let frames = Int(buffer.frameLength)
                if buffer.format.isInterleaved {
                    let p = data[0]
                    for i in 0..<(frames * ch) { m = max(m, abs(p[i])) }
                } else {
                    for c in 0..<ch {
                        let p = data[c]
                        for i in 0..<frames { m = max(m, abs(p[i])) }
                    }
                }
            }
            lock.lock()
            peak = max(peak, m)
            callbacks += 1
            lock.unlock()
        }
    }

    private func runEchoTest() {
        Task {
            TranslationEngine.writeLog("echotest: 进程清单 \(AudioProcesses.describeAll())")

            struct Case {
                let name: String
                let excluded: [AudioObjectID]
                let external: Bool     // true = 由另一个进程发声,验证排除是否「只排自己」
            }

            let me = AudioProcesses.objectID(forPID: getpid())
            var cases: [Case] = [Case(name: "不排除任何进程", excluded: [], external: false)]
            if let me {
                cases.append(Case(name: "只排除自己", excluded: [me], external: false))
                // 关键对照:排掉自己之后,别的进程的声音必须还能采到,
                // 否则「排除」可能把整个 tap 弄哑了,结论会被误读成成功。
                cases.append(Case(name: "排除自己 + 外部进程 say", excluded: [me], external: true))
            }
            cases.append(Case(name: "排除自己 + 语音合成守护", excluded: AudioProcesses.selfAndSpeechSynthesisIDs(), external: false))

            for c in cases {
                let meter = Meter()
                let tap = SystemAudioTap(excludedProcessIDs: c.excluded) { meter.feed($0) }
                do { try tap.start() } catch {
                    TranslationEngine.writeLog("echotest: \(c.name) 启动失败 \(error)")
                    continue
                }

                var external: Process?
                if c.external {
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
                    p.arguments = ["外部进程的声音也应该被采集到"]
                    try? p.run()
                    external = p
                } else {
                    speech.speak("这是一段回声测试语音,用来验证采集会不会拾取应用自身的声音。",
                                 targetLocale: "zh-Hans", force: true)
                }

                try? await Task.sleep(nanoseconds: 6_000_000_000)
                tap.stop()
                external?.terminate()
                TranslationEngine.writeLog(String(
                    format: "echotest: %@ | excluded=%d peak=%.4f callbacks=%d",
                    c.name, c.excluded.count, meter.peak, meter.callbacks))
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            TranslationEngine.writeLog("echotest: done")
        }
    }

    /// 验证「字幕定稿 → 朗读」这条真实链路,包括新句打断旧句。
    private func runTTSProbe() {
        Task {
            TranslationEngine.writeLog("ttsprobe: 开始, enabled=\(speech.enabled) rate=\(speech.rate) speaking=\(speech.speaking)")

            currentSource = "First line from the recognizer."
            currentTarget = "第一句:这是一段相当长的译文,用来占住朗读通道,好观察下一句是否会把它打断。"
            currentAsrMs = 500
            currentMtMs = 300
            commitCurrent(final: true)
            try? await Task.sleep(nanoseconds: 1_200_000_000)

            TranslationEngine.writeLog(String(
                format: "ttsprobe: 第 1 句 speaking=%@ latency=%.0fms count=%d",
                speech.speaking ? "yes" : "no", speech.startLatencyMs, speech.spokenCount))

            currentSource = "Second line arrives before the first finishes."
            currentTarget = "第二句来得比第一句念完更早,应该直接把第一句掐掉。"
            commitCurrent(final: true)
            try? await Task.sleep(nanoseconds: 2_500_000_000)

            TranslationEngine.writeLog(String(
                format: "ttsprobe: 第 2 句 speaking=%@ latency=%.0fms count=%d",
                speech.speaking ? "yes" : "no", speech.startLatencyMs, speech.spokenCount))
            TranslationEngine.writeLog("ttsprobe: done")
        }
    }

    // MARK: 朗读停顿验收

    /// 量「字幕出现 → 第一次出声」这段等待。
    ///
    /// 同一段模拟对白(partial 每 0.25 秒往前推一段,总长约 3 秒)跑两遍:
    /// - 对照组 A:旧的「定稿才念」,partial 一律不念,等静音判据到了再一次性开口
    /// - 实验组 B:新的「边说边念」,译文每推进一段就接念
    ///
    /// 只比这一件事,不掺 ASR/MT 的耗时 —— 停顿是朗读调度造成的,
    /// 不是识别或翻译慢造成的,分开量才说得清。
    private func runGapProbe() {
        Task {
            let wasEnabled = speech.enabled
            speech.enabled = true
            defer { speech.enabled = wasEnabled }

            let partials = [
                "我们需要",
                "我们需要谈谈",
                "我们需要谈谈昨晚",
                "我们需要谈谈昨晚发生的事",
                "我们需要谈谈昨晚发生的事,因为",
                "我们需要谈谈昨晚发生的事,因为它改变",
                "我们需要谈谈昨晚发生的事,因为它改变了我们所",
                "我们需要谈谈昨晚发生的事,因为它改变了我们所以为"
            ]
            let step = 0.25

            // A:定稿才念
            speech.stop()
            spokenText = ""
            lastSpeakAt = -1
            let a0 = Date()
            for p in partials {
                currentTarget = p
                try? await Task.sleep(nanoseconds: UInt64(step * 1_000_000_000))
            }
            // 旧逻辑的开口条件就是这句静音判据
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            speech.speak(partials.last!, targetLocale: targetLocale)
            let aSound = await firstSound(from: a0, timeout: 5)
            let aGap = aSound.map { $0.timeIntervalSince(a0) * 1000 } ?? -1
            TranslationEngine.writeLog(String(
                format: "gapprobe: A 定稿才念 | 开口 %.0fms count=%d", aGap, speech.spokenCount))
            speech.stop()
            try? await Task.sleep(nanoseconds: 1_500_000_000)

            // B:边说边念
            speech.stop()
            spokenText = ""
            lastSpeakAt = -1
            let b0 = Date()
            var bSound: Date?
            for p in partials {
                currentTarget = p
                speakIncrementally()
                let until = Date().addingTimeInterval(step)
                while Date() < until {
                    if bSound == nil, speech.speaking { bSound = Date() }
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
            }
            if bSound == nil, speech.speaking { bSound = Date() }
            let bGap = bSound.map { $0.timeIntervalSince(b0) * 1000 } ?? -1
            TranslationEngine.writeLog(String(
                format: "gapprobe: B 边说边念 | 开口 %.0fms count=%d backlog=%d",
                bGap, speech.spokenCount, speech.backlogChars))

            // 句子定稿时补齐尾巴,不该重复念已念部分
            let dst = partials.last! + "的一切。"
            let tail = unspokenTail(of: dst)
            TranslationEngine.writeLog(String(
                format: "gapprobe: 定稿尾部 %d 字(整句 %d 字,已念 %d 字)",
                tail.count, dst.count, spokenText.count))
            speech.append(tail, targetLocale: targetLocale)
            spokenText = ""
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            speech.stop()
            TranslationEngine.writeLog("gapprobe: done")
        }
    }

    /// 等第一次真的出声,返回出声时刻。
    private func firstSound(from t0: Date, timeout: Double) async -> Date? {
        while Date().timeIntervalSince(t0) < timeout {
            if speech.speaking { return Date() }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return nil
    }

    private var demoTick = 0
    private var demoTimer: Timer?
    private func startDemo() {
        // 和正式采集同一条规则:关着「字幕」就不该冒出浮层。
        // 原先这里无条件 show,于是「字幕关着、Demo 一跑浮层又出现」——
        // 验收时表现为开关像没生效(调试通道也不该有自己的规矩)。
        if overlayOn { overlay.show(model: self) }
        let samples: [(String, String)] = [
            ("I'll be there in five minutes.", "我五分钟后到。"),
            ("The thing about this plan is that nobody actually read it before they signed it.",
             "这个计划的问题在于,签字之前根本没有人真正读过它。"),
            ("Look at that.", "你看那个。"),
            ("We need to talk about what happened last night, because it changes everything we thought we knew.",
             "我们得谈谈昨晚发生的事,因为它推翻了我们原本以为知道的一切。"),
            ("And then, when everything had finally settled down, she turned to me and asked the one question I had been dreading all along.",
             "然后,当一切终于尘埃落定的时候,她转过身来问了我那个我一直害怕被问到的问题,而我根本不知道该怎么回答她。")
        ]
        demoTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let s = samples[self.demoTick % samples.count]
                self.demoTick += 1
                // 演示通道也走「顶上去」:调试路径和正式路径必须是同一条规矩,
                // 否则又是「Demo 里看着好好的,真跑起来两码事」。
                self.pushCurrentUp()
                self.currentSource = s.0
                self.currentTarget = s.1
                TranslationEngine.writeLog("demo: \(self.demoTick) \(s.1.prefix(12))")
            }
        }
        if let t = demoTimer { RunLoop.main.add(t, forMode: .common) }
    }

    @Published var isRunning = false
    @Published var status = "未启动"
    /// 语言选择持久化,下次启动沿用
    @Published var sourceLocale: String = UserDefaults.standard.string(forKey: "sourceLocale") ?? "en-US" {
        didSet { UserDefaults.standard.set(sourceLocale, forKey: "sourceLocale") }
    }
    @Published var targetLocale: String = UserDefaults.standard.string(forKey: "targetLocale") ?? "zh-Hans" {
        didSet {
            UserDefaults.standard.set(targetLocale, forKey: "targetLocale")
            if oldValue != targetLocale { engine.targetLocale = targetLocale }
        }
    }

    // MARK: 语言对（识别语言 ⇄ 翻译语言）

    /// 识别侧 locale(asrLocales) → 翻译侧 locale(mtLanguages) 的互换映射。
    /// 识别侧没有对应项的语言（ru/nl/pl/tr/uk/vi/th/id/ar，或来源是粤语）不支持互换。
    static let asrToMTLocale: [String: String] = [
        "en-US": "en", "en-GB": "en", "en-AU": "en",
        "ja-JP": "ja", "ko-KR": "ko",
        "zh-CN": "zh-Hans", "zh-TW": "zh-Hant",
        "es-ES": "es", "fr-FR": "fr", "de-DE": "de", "it-IT": "it",
        "pt-BR": "pt", "hi-IN": "hi"
    ]
    static let mtToASRLocale: [String: String] = [
        "en": "en-US", "ja": "ja-JP", "ko": "ko-KR",
        "zh-Hans": "zh-CN", "zh-Hant": "zh-TW",
        "es": "es-ES", "fr": "fr-FR", "de": "de-DE", "it": "it-IT",
        "pt": "pt-BR", "hi": "hi-IN"
    ]

    /// 当前语言对能不能互换（两头都要在映射表里）。
    var canSwapLanguages: Bool {
        Self.mtToASRLocale[targetLocale] != nil && Self.asrToMTLocale[sourceLocale] != nil
    }

    /// 对调「识别语言 ⇄ 翻译语言」：两边的选择连同识别/翻译配置一起换过来。
    @discardableResult
    func swapLanguages() -> Bool {
        guard !isRunning,
              let newSource = Self.mtToASRLocale[targetLocale],
              let newTarget = Self.asrToMTLocale[sourceLocale] else { return false }
        sourceLocale = newSource
        targetLocale = newTarget
        refreshTranslationConfig()
        Task { await checkPairStatus() }
        trace("language: swap -> 识别 \(sourceLocale) → 翻译 \(targetLocale)")
        return true
    }

    /// 当前正在滚动的这一行
    @Published var currentSource = "" { didSet { overlay.contentDidChange() } }
    @Published var currentTarget = "" { didSet { overlay.contentDidChange() } }

    /// 被新句「顶上去」的上一句。只保留一层 —— 再往上翻就成了历史记录,
    /// 而看剧时需要的只是「刚才那句我还能再看一眼」。
    @Published var previousSource = "" { didSet { overlay.contentDidChange() } }
    /// 当前译文是否为"投机"结果(尚未定稿)。
    ///
    /// 三阶字幕的第二阶:volatile 片段先给一份灰色译文,定稿后再换成实色。
    /// 只标记状态,不改文本 —— 视图据此决定用灰还是用实色。
    @Published var targetIsProvisional = false {
        didSet {
            overlay.contentDidChange()
            // 2026-12-27 第二版（老句上移）：「完整文字上屏」的时刻。老句上移后要在正上方保持到
            // 「读完所需时间 − 已完整显示多久」满足再淡出；灰色占位不算完整文字（占位期间为 0）。
            if targetIsProvisional {
                fullShownAt = 0
            } else if oldValue {
                fullShownAt = now()
            }
        }
    }
    /// 实时行换得快时,译文可能为已过期的文本返回;缓存起来,等这句再成为当前行时用,
    /// 既不错配也不浪费一次翻译。
    private var previewCache: [String: String] = [:]
    /// 屏上这句已经补翻过几次(每句最多 3 次,避免刷接口)
    private var completionTries = 0
    private var lastCompletionAt: Double = 0

    /// 待落库的句子(串行处理,保证顺序)。
    private struct PendingRecord {
        let text: String
        var target: String
    }
    private var recordQueue: [PendingRecord] = []
    private var drainingRecords = false

    @Published var previousTarget = "" { didSet { overlay.contentDidChange() } }
    private var previousTargetIsProvisional = false
    /// 浮层读上一句（老块）的灰色状态：老句上移后补翻回来变白 → 原地换色（syncOldWithModel）。
    var previousProvisionalForOverlay: Bool { previousTargetIsProvisional }
    @Published var currentAsrMs: Double = 0
    @Published var currentMtMs: Double = 0

    /// 浮层是否开启。默认开:这个 App 的主体就是那块字幕。
    @Published var overlayOn: Bool = (UserDefaults.standard.object(forKey: "overlayOn") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(overlayOn, forKey: "overlayOn")
            overlayOn ? overlay.show(model: self) : overlay.hide()
        }
    }

    /// 预览用的假字幕。调样式时不该强迫用户去放一段视频。
    /// 两句固定文案:第二句是当前句,第一句演示「保留上一句」时被顶上去的效果。
    struct PreviewSample {
        let source: String
        let target: String
        var previousSource: String = ""
        var previousTarget: String = ""
    }
    @Published var previewSample: PreviewSample?

    /// 鼠标穿透:默认开,字幕不挡播放器控件。关闭后可拖动字幕定位。
    @Published var clickThrough: Bool = (UserDefaults.standard.object(forKey: "clickThrough") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(clickThrough, forKey: "clickThrough")
            overlay.clickThrough = clickThrough
        }
    }
    /// 强制置顶:全屏播放器层级更高,需要抬到屏保层才压得住。
    @Published var alwaysOnTop: Bool = (UserDefaults.standard.object(forKey: "alwaysOnTop") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(alwaysOnTop, forKey: "alwaysOnTop")
            overlay.alwaysOnTop = alwaysOnTop
        }
    }

    /// 翻译方式:本地端侧 / 在线接口。
    ///
    /// 从「离线模式」布尔升级而来:一个布尔只能表达"要不要联网",表达不了
    /// "用户主动要哪一种",而这两者在界面上是并列的两个选项。
    /// 旧值仍然读得懂:没有 `translationMode` 但 `offlineOnly` 为真 → 本地。
    @Published var translationMode: TranslationMode = AppModel.initialTranslationMode() {
        didSet {
            guard oldValue != translationMode else { return }
            UserDefaults.standard.set(translationMode.rawValue, forKey: "translationMode")
            trace("engine: 翻译方式 -> \(translationMode.rawValue)")
            applyTranslationMode()
        }
    }

    static func initialTranslationMode() -> TranslationMode {
        let d = UserDefaults.standard
        if let raw = d.string(forKey: "translationMode"),
           let m = TranslationMode(rawValue: raw) {
            return m
        }
        return d.bool(forKey: "offlineOnly") ? .local : .online
    }

    // MARK: 识别与翻译模型（运行模式 / 模型选择 / 自动兜底阈值）— 2026-12-27
    //
    // 三种运行模式是显式的一等配置（见 ModelRouting.swift），不是两个布尔开关拼出来的：
    //   fallback_only  本地老式识别 + 兜底机翻，不加载、不调用 Transformer
    //   transformer    识别 / 翻译都用多模态 Transformer，不自动兜底
    //   auto_fallback  优先 Transformer；延迟连续超阈值自动切到兜底，恢复后自动切回
    // 默认值全部来自 ModelRoutingConfig.load()（UserDefaults，可用 defaults write 改）。
    // 旧配置照旧生效：translationMode 决定「兜底机翻」走端侧（本地）还是在线接口。

    /// 运行模式（默认 auto_fallback）
    @Published var runMode: RunMode = ModelRoutingConfig.load().runMode {
        didSet {
            guard oldValue != runMode else { return }
            persistRoutingConfig()
            trace("routing: 运行模式 -> \(runMode.rawValue)")
            applyRoutingConfig()
        }
    }

    /// 识别侧 Transformer 模型（transformer / auto_fallback 阶段用）
    @Published var asrTransformerModel: ASRTransformerModel = ModelRoutingConfig.load().asrTransformer {
        didSet {
            guard oldValue != asrTransformerModel else { return }
            persistRoutingConfig()
            trace("routing: Transformer 识别模型 -> \(asrTransformerModel.rawValue)")
            applyRoutingConfig()
        }
    }

    /// 识别侧兜底模型（fallback_only / auto_fallback 兜底阶段用）
    @Published var asrFallbackModel: ASRFallbackModel = ModelRoutingConfig.load().asrFallback {
        didSet {
            guard oldValue != asrFallbackModel else { return }
            persistRoutingConfig()
            trace("routing: 兜底识别模型 -> \(asrFallbackModel.rawValue)")
            applyRoutingConfig()
        }
    }

    /// 翻译侧 Transformer 模型（Qwen3.5 0.8B / 4B）
    @Published var mtTransformerModel: TranslateTransformerModel = ModelRoutingConfig.load().mtTransformer {
        didSet {
            guard oldValue != mtTransformerModel else { return }
            persistRoutingConfig()
            trace("routing: Transformer 翻译模型 -> \(mtTransformerModel.rawValue)")
            applyRoutingConfig()
        }
    }

    /// auto_fallback 的延迟阈值（毫秒）：连续 fallbackFailStreak 次超过它 → 切兜底
    @Published var fallbackThresholdMs: Double = ModelRoutingConfig.load().policy.thresholdMs {
        didSet {
            guard oldValue != fallbackThresholdMs else { return }
            persistRoutingConfig()
            trace("routing: 延迟阈值 -> \(Int(fallbackThresholdMs))ms")
            applyRoutingConfig()
        }
    }

    /// 端侧模型的自动/手动管理。
    ///
    /// 开(默认):启动时识别模型不在就直接向系统申请安装 —— 原来的行为。
    /// 关:启动只检查、不联网安装,缺模型就停下并指到 设置 › 模型 的下载按钮（系统语音资产行）。
    /// 为什么值得给它一个开关:那次安装是不可见的(系统弹框之前会有几十秒没反应),
    /// 在计量网络下等于替用户做主花掉几百 MB。翻译语言包本来就只在点「下载」时才下,
    /// 所以这个开关只管识别那一半 —— 文案里必须写清,否则用户会以为它也管翻译。
    @Published var autoInstallModels: Bool =
        (UserDefaults.standard.object(forKey: "autoInstallModels") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(autoInstallModels, forKey: "autoInstallModels") }
    }

    /// 让引擎的通道与当前选择对齐。
    /// 运行中也能切:引擎按「有没有 remote」分派,所以这里只需要接上或断开。
    func applyTranslationMode() {
        switch translationMode {
        case .local:
            engine.dropRemote()
            refreshOfflineInfo()
        case .online:
            engine.noteBackend("在线 · 待探测")
            if !engine.hasRemote {
                Task { await probeRemote() }
            }
        }
    }

    // MARK: 识别与翻译模型路由（运行模式 / 模型选择 / 自动兜底）— 2026-12-27

    /// 把界面上的选择拼成配置结构（不可编辑的 failStreak / recoverStreak / trialIntervalSec
    /// 从 UserDefaults 读回来，见 ModelRoutingConfig.Keys）
    private func currentRoutingConfig() -> ModelRoutingConfig {
        var c = ModelRoutingConfig.load()
        c.runMode = runMode
        c.asrTransformer = asrTransformerModel
        c.asrFallback = asrFallbackModel
        c.mtTransformer = mtTransformerModel
        c.policy.thresholdMs = fallbackThresholdMs
        return c
    }

    /// 当前生效的兜底策略（界面展示 failStreak / recoverStreak / trialIntervalSec 用）
    var routingPolicy: FallbackPolicy { currentRoutingConfig().policy }

    /// 模型页「当前」一行的文案（2026-12-27 模型页改动：原「当前识别 / 当前翻译」两行合并）。
    /// 未启动 → 显示配置：「<识别> → <翻译> · 未启动」
    /// 运行中 → 显示实时后端：「识别 <asrRouteText> · 翻译 <engine.routeText>」
    var routingStatusText: String {
        if isRunning {
            return "识别 \(asrRouteText) · 翻译 \(engine.routeText)"
        }
        let asr = runMode == .fallbackOnly ? asrFallbackModel.label : asrTransformerModel.label
        let mt = runMode == .fallbackOnly ? "兜底机翻" : mtTransformerModel.label
        return "\(asr) → \(mt) · 未启动"
    }

    /// 落盘（保留 defaults write 改过的 failStreak / recoverStreak / trialIntervalSec）
    private func persistRoutingConfig() {
        let c = currentRoutingConfig()
        c.save()
    }

    /// 设置变更：下发给翻译引擎；正在运行时识别侧也按新配置重建后端。
    private func applyRoutingConfig() {
        let c = currentRoutingConfig()
        asrSwitch.policy = c.policy
        engine.configure(runMode: c.runMode, model: c.mtTransformer, policy: c.policy)
        engine.targetLocale = targetLocale
        if isRunning { applyASRPlan(reason: "设置变更") }
    }

    /// 识别侧：选择识别模型（Transformer 侧 / 兜底侧）。
    /// 运行中立刻按新模式重建识别后端；未运行只落配置，下次启动生效。
    func selectModel(transformer: ASRTransformerModel? = nil, fallback: ASRFallbackModel? = nil) {
        if let transformer, transformer != asrTransformerModel { asrTransformerModel = transformer }
        if let fallback, fallback != asrFallbackModel { asrFallbackModel = fallback }
        trace("model: select_model asrTransformer=\(asrTransformerModel.rawValue) asrFallback=\(asrFallbackModel.rawValue)")
    }

    /// 识别侧：手动切到兜底识别（true）/ 切回 Transformer 识别（false）。
    /// 只在 auto_fallback 模式有效（fallback_only / transformer 是固定模式，返回 false）。
    @discardableResult
    func useFallback(_ on: Bool) -> Bool {
        guard runMode == .autoFallback else {
            trace("fallback: 识别 当前模式 \(runMode.rawValue)，手动切换不生效")
            return false
        }
        let changed = on ? asrSwitch.forceFallback() : asrSwitch.forceTransformer()
        guard changed else { return false }
        trace("fallback: 识别 手动\(on ? "切到兜底" : "切回 Transformer")")
        asrProbeAt = nil
        applyASRPlan(reason: "手动切换")
        return true
    }

    /// 翻译侧：手动切到兜底机翻（true）/ 切回 Transformer（false）。仅 auto_fallback 有效。
    @discardableResult
    func useTranslateFallback(_ on: Bool) -> Bool {
        guard runMode == .autoFallback else { return false }
        return engine.useFallback(on)
    }

    /// 当前运行模式 + 兜底状态决定「识别该用哪个后端」。
    private func desiredASRPlan() -> ASRPlan {
        switch runMode {
        case .fallbackOnly: return .fallback(asrFallbackModel)
        case .transformer: return .transformer(asrTransformerModel)
        case .autoFallback:
            return asrSwitch.phase == .fallback ? .fallback(asrFallbackModel) : .transformer(asrTransformerModel)
        }
    }

    /// 识别侧跑起来之后：目标后端和当前不一致就切。
    private func applyASRPlan(reason: String) {
        guard isRunning else { return }
        let plan = desiredASRPlan()
        guard plan != asrActivePlan else { return }
        switchASR(to: plan, reason: reason)
    }

    /// 建一个识别后端（系统 SpeechTranscriber 或本地桥 Qwen3-ASR / SenseVoice / Zipformer），prepare 完才返回。
    private func makeBackend(_ plan: ASRPlan) async throws -> ASRBackend {
        if case .fallback(.system) = plan {
            // 系统识别：复用 makeTranscriber（唯一构造点，事件已在闭包里转成 ASREvent → handle）。
            // 不起 Python 子进程；RTCore.StreamTranscriber 原样使用。
            trace("asr: 系统识别 SpeechTranscriber locale=\(sourceLocale)")
            let b = makeTranscriber(locale: Locale(identifier: sourceLocale))
            try await b.prepare()
            return b
        }
        guard let kind = LocalASRBackend.Kind(plan) else {
            throw LocalASRBackend.LocalASRError.missingModel("未指定识别后端")
        }
        let b = LocalASRBackend(kind: kind, locale: sourceLocale, clockStart: clockStart,
                                onEvent: { [weak self] ev in
                                    Task { @MainActor in self?.handle(ev) }
                                },
                                onLatency: { [weak self] ms in
                                    Task { @MainActor in self?.noteASRLatency(ms) }
                                })
        try await b.prepare()
        return b
    }

    /// 切识别后端：先把新后端 prepare 好，好了再换（换的瞬间旧后端 finish）。
    private func switchASR(to plan: ASRPlan, reason: String) {
        guard plan != asrActivePlan else { return }
        asrGeneration += 1
        let gen = asrGeneration
        trace("asr: 切换识别后端 \(asrActivePlan.tag) → \(plan.tag)（\(reason)）")
        Task { @MainActor in
            do {
                let b = try await makeBackend(plan)
                guard gen == self.asrGeneration else { b.finish(); return }
                let old = self.transcriber
                self.transcriber = b
                self.asrFeed.set(b)
                self.asrActivePlan = plan
                old?.finish()
                self.trace("asr: 已切到 \(plan.tag)")
            } catch {
                self.trace("asr: 切到 \(plan.tag) 失败 \(error)")
                guard gen == self.asrGeneration else { return }
                if self.runMode == .autoFallback, plan.isTransformer {
                    // 试切起不来 → 判失败，回兜底
                    if self.asrSwitch.forceFallback(), self.asrSwitch.phase == .fallback {
                        self.trace("fallback: 识别 Transformer 不可用（\(error)）→ 回兜底")
                    }
                    self.asrProbeAt = nil
                    self.applyASRPlan(reason: "Transformer 不可用")
                }
            }
        }
    }

    /// 识别侧 Transformer 每出一条结果就喂一次实测滞后；
    /// 只有 auto_fallback 且当前确实是 Transformer 后端时才参与兜底判定。
    private func noteASRLatency(_ ms: Double) {
        guard runMode == .autoFallback, asrActivePlan.isTransformer else { return }
        asrProbeNotes += 1
        switch asrSwitch.note(ms) {
        case .none:
            break
        case .toFallback(let why):
            trace("fallback: " + why)
            asrProbeAt = nil
            applyASRPlan(reason: "自动兜底")
        case .toTransformer(let why):
            trace("fallback: " + why)
            asrProbeAt = nil
        }
    }

    /// 0.25s 一次的自动兜底巡检（tickEndpoint 里调）：
    /// 识别侧兜底满 trialIntervalSec → 试切 Transformer；试切 12s 一条结果都没有 → 回兜底。
    private func tickRouting() {
        guard runMode == .autoFallback, isRunning else { return }
        let now = Date()
        switch asrSwitch.phase {
        case .fallback:
            if asrSwitch.shouldProbe(now: now), asrSwitch.beginProbe(now: now) {
                asrProbeAt = now
                asrProbeNotes = 0
                trace("fallback: 识别 兜底已满 \(Int(asrSwitch.policy.trialIntervalSec))s，试切 Transformer（\(asrTransformerModel.label)）")
                switchASR(to: .transformer(asrTransformerModel), reason: "自动试切")
            }
        case .probing:
            if asrProbeNotes == 0, let t = asrProbeAt, now.timeIntervalSince(t) > 12 {
                trace("fallback: 识别 试切 12s 内无结果 → 回兜底")
                asrProbeAt = nil
                asrSwitch.forceFallback()
                applyASRPlan(reason: "试切无结果")
            }
        case .transformer:
            break
        }
    }

    /// 在线模式下等探活接上(首次冷连接最长 ~3.5s),避免探针错测到「会话未建立」。
    private func waitRemoteIfNeeded() async {
        guard translationMode == .online else { return }
        var waited = 0.0
        while !engine.hasRemote && waited < 6 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            waited += 0.2
        }
    }

    /// 探测在线通道。失败时把原因留在界面上,不静默降级到本地 ——
    /// 用户选了在线却拿到本地结果,是比报错更难排查的状态。
    private func probeRemote() async {
        let remote = RemoteTranslator(sourceLocale: sourceLocale, targetLocale: targetLocale)
        do {
            let r = try await remote.probe()
            engine.attachRemote(remote, latencyMs: r.latencyMs, backend: r.backend.rawValue)
            trace(String(format: "remote: probe ok %@ %.0fms", r.backend.rawValue, r.latencyMs))
        } catch {
            trace("remote: probe failed \(error)")
            engine.noteRemoteFailure("在线翻译不可用:\(error)")
        }
    }

    /// 端侧模型的磁盘占用。扫描在后台线程做,不卡界面。
    @Published private(set) var offlineSummary: OfflineAssetSummary?
    /// 本地模型体检结论(识别语言是否真的可用 + 翻译语言对是否就绪)
    @Published private(set) var offlineCheck = ""
    @Published private(set) var offlineChecking = false

    /// 浮层实际显示的内容:预览只在没有实时文本时接管。
    var displayTarget: String {
        currentTarget.isEmpty ? (previewSample?.target ?? "") : currentTarget
    }
    var displaySource: String {
        currentSource.isEmpty ? (previewSample?.source ?? "") : currentSource
    }
    /// 上一句只在没有预览样本时显示:调样式时不该混进一句真实的旧台词。
    /// 预览样本自带上一句(用于演示「保留上一句」),有就优先用它。
    var displayPreviousTarget: String {
        previewSample.map { $0.previousTarget } ?? previousTarget
    }
    var displayPreviousSource: String {
        previewSample.map { $0.previousSource } ?? previousSource
    }

    /// 已提交的历史
    /// 界面用的最近记录。
    ///
    /// 全量流水写在磁盘(`SubtitleLog`),这里只留最近若干条供主窗口滚动查看 ——
    /// 目的是把常驻内存压到常数级,不再随播放时长增长。
    @Published var cues: [Cue] = []
    /// 内存里保留的条数。够回看一小段即可,再多对用户没有增量价值。
    static let maxCuesInMemory = 100

    @Published var errorText: String?
    @Published var modelNote = ""
    @Published var permissionHint = false
    /// 语音模型缺失时的说明;非 nil 即表示识别这一关过不去
    @Published var asrIssue: String?
    @Published var asrDNSBroken = false
    @Published var translationConfig: TranslationSession.Configuration?

    let styleStore = StyleStore()
    let engine = TranslationEngine()
    let overlay = SubtitleOverlayController()
    let speech = SpeechOutput()
    let settingsUI = SettingsUIState()
    /// 旧「验证」页（体验验证 5 步）的状态中心 —— 保留给 RTCAP_VERIFYPROBE 探针用，界面已不再显示。
    let verify = VerifyCenter()
    /// 过程验证（设置「验证」页 = 过程验证）：总开关 + 已校验 / 自动修正统计 + 最近修正（默认开）。
    let processVerification = ProcessVerificationLog()
    /// 过程验证第二层：Transformer 复核（2026-12-28；见 docs/program.md §18）。
    let processReviewer = ProcessReviewer()
    /// 已排过复核的 "句号#版本" 去重键（无句号不去重）；超过 256 清空。
    private var reviewScheduledKeys: Set<String> = []
    /// 复核抽样计数（从 1 起；每 5 句抽 1 句）。
    private var reviewIndexCounter = 0
    /// 本地模型的手动管理(查状态 / 主动下载)。
    /// 与 engine 分开放:一个管「用哪条通道」,一个管「通道背后的模型在不在」。
    let models = LocalModelManager()

    private var tap: SystemAudioTap?
    /// 验收探针 RTCAP_FEEDWAV 用的文件回放状态（不走系统 tap，不触发 TCC 弹窗）
    private var feedTimer: Timer?
    private var feedFile: AVAudioFile?
    private var feedConv: AVAudioConverter?
    private var feedDst: AVAudioFormat?
    /// 当前识别后端（本地 Qwen3-ASR / SenseVoice / Zipformer，或 RTCore 的系统识别）
    private var transcriber: ASRBackend?
    /// tap 回调（音频线程）只认这个盒子；切后端时主线程换引用，不打断采集
    private let asrFeed = ASRFeed()
    /// 识别侧：当前在用的识别后端（界面显示）
    @Published private(set) var asrRouteText = "未启动"
    /// 识别侧：当前在用的识别后端
    private var asrActivePlan: ASRPlan = .none {
        didSet { asrRouteText = asrActivePlan == .none ? "未启动" : asrActivePlan.label }
    }
    /// 识别侧自动兜底状态机（只 auto_fallback 用）
    private var asrSwitch = AutoFallbackSwitch(side: "识别", policy: .default)
    /// 试切开始的时刻 / 试切后收到过几条结果（超过 12s 一条都没有 → 判失败回兜底）
    private var asrProbeAt: Date?
    private var asrProbeNotes = 0
    /// 后端切换代号：准备新后端期间又切了一次，就丢掉旧的那次
    private var asrGeneration = 0
    private var lastFire = -1.0
    private var lastTranslated = ""
    private var busy = false
    /// finishTranslate 去重：key = "sentenceID#revision"
    /// （tickEndpoint 每 0.25s 都会对屏上这句调一次补翻；不去重同一句会被重复翻译十几次，
    ///  把 llama 队列挤爆 → 单次延迟超阈值 → 把 auto_fallback 的判定拖成误报）
    private var finishInflight: Set<String> = []
    private var finishSettled: Set<String> = []
    private var lastResultAt: Double = 0
    private var cueStartedAt: Double = 0
    /// 本句译文里**已经交给 TTS 念过**的前缀。定稿时只补念它之后的部分,
    /// 否则同一句会被从头念一遍。
    private var spokenText = ""
    private var lastSpeakAt = -1.0
    private var endpointTimer: Timer?
    /// 当前这句是否已经记进历史(定稿)。定稿后它还会在屏幕上停留,
    /// 此时再来识别结果就说明是下一句 —— 这是「把旧句顶上去」的判据。
    private var currentCommitted = false
    /// 「这一句的完整文字上屏」的时刻（now() 基准，0 = 还没有）。
    /// 2026-12-27 第二版（老句上移）：换句时浮层要算「这一句已经完整显示了多久」——
    /// 老句上移后保持「读完所需时间 − 已显示多久」再淡出。灰色占位不算完整文字：
    /// 占位期间为 0；变成完整译文（targetIsProvisional true→false）或完整译文原地改写时刷新为 now()。
    private var fullShownAt: Double = 0
    /// 动效探针（RTCAP_ANIMPROBE）运行中：屏蔽 pushCurrentUp 触发的补翻，避免帧采样期间老句文字被改写。
    private var animProbeActive = false
    /// 体验验证「递进翻译」用：最近一次「从这句开口 → 第一份灰色渐进译文上屏」的延迟（毫秒；0 = 还没观测到）。
    @Published private(set) var progressiveLatencyMs: Double = 0
    /// 本句是否已经记过一次递进延迟（每句只记第一份灰色预览）
    private var progressiveRecorded = false
    /// 过程验证（端点）：本句是否已经记过「多等一小段」/「超长强切标记」（每句只记一次）
    private var endpointWaitLogged = false
    private var endpointLongLogged = false
    /// 过程验证（递进翻译）：同一句同一原因只记一条「最近修正」
    private var procProgRejectLogged: Set<String> = []
    /// 当前句的停留计时(到期清屏)
    private var holdTask: Task<Void, Never>?
    /// 计时令牌:新句一到就作废旧计时,否则旧 timer 会把新句清掉。
    private var holdGeneration = 0

    // MARK: 句子队列(保序)

    /// 一条已定稿、等待上屏的句子。
    ///
    /// 为什么需要它:A 定稿后译文还没回来,B 就已经到了。原来的实现把 A 放在
    /// `currentSource` 这一个槽里,B 一到就把 A 覆盖掉 —— A 从此不存在,
    /// A 的译文回来又落到 B 头上。队列让"谁先说的谁先上",译文按 id 回填。
    /// 队首等译文超时后「先走兜底机翻」的小状态（2026-12-27 P1：超时不闪原文）
    private enum QueueMachineFallback { case none, running, failed }

    private struct PendingSentence {
        let id: Int
        var source: String
        var target: String?
        var settledAt: Double
        var sourceRevision: Int
        var targetRevision: Int?
        /// 兜底机翻占位：none=没试过 / running=正在等结果 / failed=兜底也没拿到（可以退回原文占位）
        var machineFallback: QueueMachineFallback = .none
    }

    private var pending: [PendingSentence] = []
    private var nextSentenceID = 1
    /// 当前/上一句的稳定 ID。ASR、翻译和界面状态都沿用它,不再只靠文本猜归属。
    private var currentSentenceID: Int?
    private var previousSentenceID: Int?
    /// 同一句不断增长时递增。晚回的旧译文不能覆盖较新的译文版本。
    private var currentSourceRevision = 0
    private var currentTargetRevision = 0
    private var previousSourceRevision = 0
    private var previousTargetRevision = 0
    /// 当前已定稿字幕的 id(用于判断"同一句的重复定稿")
    private var shownSentenceID: Int?
    private var queueTick: Task<Void, Never>?

    /// 队列里还有多少句没上屏(不含屏上那句)
    @Published private(set) var pendingCount = 0
    /// 积压超过阈值时整体降低不透明度,提示"字幕在追赶"
    @Published private(set) var backlogAlpha: Double = 1 { didSet { overlay.contentDidChange() } }
    static let backlogThreshold = 3
    static let backlogAlphaValue = 0.75
    /// 队首译文等多久就先用原文顶上,避免为了保序把画面憋住。
    /// 与在线翻译的单句预算(1.5s)对齐:到点就上屏,不再干等。
    static let queueTranslateTimeout: Double = 1.5
    /// 队列等 Transformer 译文超时后，先走兜底机翻最多等这么久（本地约 70ms，在线约 650ms）
    static let queueMachineFallbackTimeout: Double = 0.8
    /// 队列推进的检查间隔。200ms 时积压每句要多等两三个 tick,
    /// 80ms 既能让字幕追上,又不至于一句接一句地闪。
    static let queueTickInterval: Double = 0.08

    /// 最近一次真正提交的原文,以及提交时刻。
    ///
    /// 用来挡住"同一句被反复定稿" —— 切到桌面、视频被打断时,识别器会把最后一段
    /// 反复吐出 final 结果;没有这道闸,每一条都会变成一条历史记录、一次朗读、一次翻译。
    private var lastCommittedSource = ""
    private var lastCommittedAt: Double = 0

    /// 上一次定稿对应的音频结束时间与文本。
    ///
    /// 无新音频时(视频暂停、切桌面、直播卡住),识别器会把同一段结果反复定稿 ——
    /// 实测 `asr` 延迟完全不变、`rangeEnd` 也不变,只是墙钟在走。
    /// 按墙钟判重(3 秒)挡不住间隔更长的重复,必须用"音频有没有前进"来判断。
    private var lastSettledRangeEnd: Double = .infinity
    private var lastSettledText = ""
    /// 判重时间窗。同一句在同一段对话里连续两次出现,间隔不会这么短;
    /// 而重复定稿是几十毫秒一条,窗口给 3 秒:重复定稿通常是几十毫秒一条,而真正的重复台词间隔更长。
    /// 同句判重窗口。
    ///
    /// 3 秒只够挡"几十毫秒连发";实测暂停播放时识别器每 3–4 秒重吐一次,
    /// 3 秒窗口刚好过期。放到 12 秒能覆盖暂停场景,而真正的重复台词(角色连说两遍)
    /// 通常也不会在 12 秒内一字不差地重来。
    private static let duplicateWindow: Double = 12

    /// 最近真正写进历史的原文（最多 3 条）+ 时刻（2026-12-27 P0）。
    /// 以前判重只比对 `lastCommittedSource` 一条：ASR 0.5s 块把句子改写 A→B→A 时，
    /// B 夹在中间，「Hello everyone.」就又能落一条。现在时间窗内最近 3 条都算判重范围。
    private var recentCommits: [(source: String, key: String, at: Double)] = []
    private static let recentCommitLimit = 3
    /// 「短句被改写」合并的上限：上一条不超过这么多字才认为是同一句的碎片（如「Welcome.」）
    private static let shortRewriteMaxChars = 24

    /// 这句是不是最近 duplicateWindow 秒内已经落过库的句子（最近 3 条里任意一条）。
    private func isRecentCommitted(_ source: String) -> Bool {
        let key = Self.normalizedForCompare(source)
        let t = now()
        for r in recentCommits.reversed() where r.key == key {
            if t - r.at < Self.duplicateWindow { return true }
        }
        return false
    }

    /// 记下一条真正写进历史的原文（判重基准）。
    private func noteCommitted(_ source: String) {
        let key = Self.normalizedForCompare(source)
        recentCommits.removeAll { $0.key == key }
        recentCommits.append((source: source, key: key, at: now()))
        if recentCommits.count > Self.recentCommitLimit {
            recentCommits.removeFirst(recentCommits.count - Self.recentCommitLimit)
        }
        lastCommittedSource = source
        lastCommittedAt = now()
    }

    /// 上一条落库的句子是不是「这句的短片段」（0.5s 块把一句话切碎后再改写，
    /// 例如先落「Welcome.」又来了「Welcome to today's technology news.」）。
    /// 判据：上一条 ≤ 24 字、新句至少长 4 个字符、且新句以前一条开头（或 sentence fusion 认为是同一句续写）。
    private func isShortPrefixRewrite(previous: String, incoming: String) -> Bool {
        let p = Self.normalizedForCompare(previous)
        let n = Self.normalizedForCompare(incoming)
        guard p.count >= 2, p.count <= Self.shortRewriteMaxChars, n.count >= p.count + 4 else { return false }
        return n.hasPrefix(p) || ASRSentenceFusion.continues(current: previous, incoming: incoming)
    }

    /// 改内存里某条 cue 的译文，并同步改磁盘流水的同一行（P0：落盘与内存一致，磁盘不留原文占位）。
    private func updateCueTarget(_ idx: Int, _ target: String) {
        guard cues.indices.contains(idx), cues[idx].target != target else { return }
        cues[idx].target = target
        if let row = cues[idx].logRow {
            SubtitleLog.shared.updateTarget(row: row, target: target)
        }
    }
    /// 启动流程去重:prepare 期间 isRunning 还是 false,不加这个会被重复触发
    private var preparing = false
    /// 第一个音频缓冲到达的时刻。音频时间轴(识别结果里的 range)从这一刻开始算。
    final class AudioClockStart: @unchecked Sendable {
        private let lock = NSLock()
        private var first: Date?

        func reset() { lock.lock(); first = nil; lock.unlock() }

        func mark() {
            lock.lock()
            if first == nil { first = Date() }
            lock.unlock()
        }

        var date: Date? {
            lock.lock(); defer { lock.unlock() }
            return first
        }
    }

    /// 音频时间轴 0 点对应的墙钟时刻。
    ///
    /// 必须在**第一个缓冲到达时**取,不能在 tap.start() 之后取:
    /// 识别器的音频时间轴从它收到的第一个缓冲开始算,中间隔着模型加载与
    /// 线程调度,两者错开多少,算出来的识别延迟就偏多少(实测能差 6 秒)。
    private let clockStart = AudioClockStart()
    private var audioOffset: Double {
        guard let first = clockStart.date else { return now() }
        return first.timeIntervalSince(startedAt)
    }
    private let startedAt = Date()

    /// 运行日志。语言包下载是否真的被系统受理,只能靠这条线索判断。
    private func trace(_ s: String) {
        TranslationEngine.writeLog(s)
    }

    private func now() -> Double { Date().timeIntervalSince(startedAt) }

    var latencySummary: String {
        String(format: "识别 %.0fms · 翻译 %.0fms", currentAsrMs, currentMtMs)
    }

    // MARK: 翻译配置

    func refreshTranslationConfig() {
        guard #available(macOS 26.4, *) else { return }
        let src = Locale.Language(identifier: sourceLocale)
        let dst = Locale.Language(identifier: targetLocale)
        // 用默认(高保真)策略。
        // 之前强制 .lowLatency 时 prepareTranslation() 会立即返回成功却什么也不做、
        // isReady 永远为 false——低延迟语言包在 macOS 27.2 上似乎并不存在,
        // 导致"无需下载"但实际不可用。默认策略才会走正常的下载流程。
        translationConfig = TranslationSession.Configuration(
            source: src, target: dst)
    }

    func checkPairStatus() async {
        let src = Locale.Language(identifier: sourceLocale)
        let dst = Locale.Language(identifier: targetLocale)
        let st = await LanguageTranslator.status(source: src, target: dst)
        engine.setPairStatus("\(st)")
    }

    // MARK: 离线模型

    /// 扫描端侧模型的磁盘占用。遍历一千多个文件,必须离开主线程。
    func refreshOfflineInfo() {
        Task.detached(priority: .utility) {
            var summary = OfflineModels.scan()
            let locales = await OfflineModels.installedSpeechLocales()
            summary.installedLocales = locales
            let finalSummary = summary
            await MainActor.run {
                self.offlineSummary = finalSummary
                let token = OfflineModels.token(for: self.sourceLocale)
                self.trace(String(format: "offline space: asr=%dMB mt=%dMB shared=%dMB active=%dMB total=%dMB",
                    Int(finalSummary.speechBytes(sourceToken: token) / 1_048_576),
                    Int(finalSummary.translationBytes / 1_048_576),
                    Int(finalSummary.sharedBytes / 1_048_576),
                    Int(finalSummary.activeBytes(sourceToken: token) / 1_048_576),
                    Int(finalSummary.totalBytes / 1_048_576)))
            }
        }
    }

    /// 本机模型文件清单（`识别模型/`、`翻译模型/` 两个目录只读扫描）——模型页「模型文件」区用。
    /// 这是「磁盘上有没有、多大」，和上面的 Apple 系统资产（offlineSummary）是两回事。
    @Published private(set) var localModelFiles: [LocalModelFile] = []

    /// 重扫本机模型文件（只读，不删不动权重）。设置页打开 / 点「重新检查」时调。
    func refreshLocalModelFiles() {
        Task.detached(priority: .utility) {
            let files = LocalModelFiles.scan()
            await MainActor.run {
                self.localModelFiles = files
                let ready = files.filter { $0.exists }.count
                self.trace("modelfiles: 扫描完成 \(ready)/\(files.count) 存在")
            }
        }
    }

    /// 体检:识别语言是否真的装了、翻译语言对是否真的就绪。
    /// 这两个判断必须分开问框架,不能只看磁盘——文件在但框架未登记的情况真实存在。
    func checkOfflineModels() async {
        offlineChecking = true
        defer { offlineChecking = false }

        refreshOfflineInfo()

        let locales = await OfflineModels.installedSpeechLocales()
        let asrOK = OfflineModels.speechInstalled(sourceLocale, in: locales)

        let src = Locale.Language(identifier: sourceLocale)
        let dst = Locale.Language(identifier: targetLocale)
        let st = await LanguageTranslator.status(source: src, target: dst)
        // `.installed` 才是真的能离线用;`.supported` 只是「支持,但没下」
        let mtOK = (st == .installed)

        var parts: [String] = []
        parts.append("\(asrOK ? "✅" : "❌") 语音识别 \(sourceLocale)")
        parts.append("\(mtOK ? "✅" : "❌") 翻译 \(sourceLocale)→\(targetLocale)（\(st)）")
        if !asrOK || !mtOK {
            // 以前这里只能让用户自己去系统设置里翻，现在上面就有按钮。
            parts.append("缺的包到 设置 › 模型 里点「下载」即可。")
        }
        offlineCheck = parts.joined(separator: "\n")
        trace("offline check: asr=\(asrOK) mt=\(st)")
    }

    // MARK: 启停

    func start() {
        guard !isRunning, !preparing else { return }
        preparing = true
        errorText = nil
        permissionHint = false
        status = "正在准备…"
        clearOnScreen()
        lastTranslated = ""
        spokenText = ""
        cueStartedAt = now()
        speech.stop()
        previewCache.removeAll()

        Task {
            await prepareThenRun()
            preparing = false
        }
    }

    /// 启动前的前置:翻译通道 -> 语音模型。
    ///
    /// 原设计把「下载端侧语言包」当第一关,但实测 App 内触发下载在 macOS 27.2 上是死路:
    /// `prepareTranslation()` 返回成功却零下载、`isReady` 永远 false。
    /// （2026-12-27 更正：语言包已装好的机器上端侧 TranslationSession 实测可用、机翻 68–75ms；
    /// 过时的是「App 内触发下载」这条路径，不是端侧机翻本身。）
    /// 继续等它只会让用户看到永远转圈,所以改为先确认翻译通道,再加载语音模型。
    ///
    /// 2026-12-27：按运行模式准备 ——
    ///   fallback_only  只备兜底机翻（旧 translationMode 本地/在线）+ 兜底识别（SenseVoice/Zipformer）
    ///   transformer    只备 Transformer 翻译（Qwen3.5）+ Transformer 识别（Qwen3-ASR）
    ///   auto_fallback  两边都备；Transformer 起不来就启动即走兜底，并记日志
    private func prepareThenRun() async {
        status = "检测翻译通道…"
        // 每次启动都从 Transformer 重新试起（自动兜底的切换状态不跨会话）
        engine.resetSwitch()
        asrSwitch.reset(phase: .transformer)
        asrProbeAt = nil
        asrProbeNotes = 0

        // ① 兜底机翻通道（沿用旧「翻译方式」的本地/在线逻辑）
        if runMode != .transformer {
            let ok = await prepareMachineChannel()
            if !ok {
                if runMode == .fallbackOnly { return }
                // auto_fallback：兜底通道没备好也继续（Transformer 优先），但记一笔
                trace("fallback: 兜底机翻通道未就绪（继续用 Transformer；触发兜底时译文会失败并报错）")
                errorText = nil
            }
        }

        // ② Transformer 翻译通道（Qwen3.5）
        if runMode != .fallbackOnly {
            status = "检测 Transformer 翻译模型…"
            do {
                let ms = try await engine.probeTransformer()
                trace(String(format: "mt: probe ok %@ %.0fms", mtTransformerModel.rawValue, ms))
            } catch {
                trace("mt: Transformer 翻译不可用 \(error)")
                if runMode == .transformer {
                    status = "Transformer 翻译不可用"
                    errorText = "Transformer 翻译模型（\(mtTransformerModel.label)）不可用：\(error)"
                    return
                }
                // auto_fallback：启动即进兜底（并记日志）
                if engine.useFallback(true) {
                    trace("fallback: 翻译 Transformer 启动探活失败（\(error)）→ 启动即走兜底机翻")
                }
            }
        }

        // ③ 识别后端
        status = "正在加载语音模型…"
        let plan = desiredASRPlan()
        trace("asr: prepare begin plan=\(plan.tag) locale=\(sourceLocale)")
        do {
            let b = try await makeBackend(plan)
            self.transcriber = b
            self.asrFeed.set(b)
            self.asrActivePlan = plan
            self.modelNote = ""
            self.asrIssue = nil
            self.beginCapture()
        } catch {
            trace("asr: 启动 \(plan.tag) 失败 \(error)")
            if runMode == .autoFallback, plan.isTransformer {
                // Transformer 识别起不来 → 启动即走兜底识别
                asrSwitch.forceFallback()
                trace("fallback: 识别 Transformer 启动失败（\(error)）→ 启动即走兜底识别 \(asrFallbackModel.label)")
                let fbPlan = ASRPlan.fallback(asrFallbackModel)
                do {
                    let b = try await makeBackend(fbPlan)
                    self.transcriber = b
                    self.asrFeed.set(b)
                    self.asrActivePlan = fbPlan
                    self.modelNote = ""
                    self.asrIssue = nil
                    self.beginCapture()
                } catch {
                    trace("asr: 兜底识别也失败 \(error)")
                    self.asrIssue = "识别模型准备失败:\(error)"
                    self.status = "准备失败"
                }
            } else {
                self.asrIssue = "识别模型准备失败:\(error)"
                self.status = "准备失败"
            }
        }
    }

    /// 兜底机翻通道（沿用旧「翻译方式」：本地端侧 / 在线接口）。返回是否就绪。
    /// 失败时按旧行为设置 status / errorText。
    private func prepareMachineChannel() async -> Bool {
        switch translationMode {
        case .local:
            // 本地模式：不探测、不联网。语言包不在就明确失败，
            // 悄悄降级到在线是最糟的处理——用户以为没联网，实际每句都在上传。
            status = "检查本地翻译模型…"
            engine.dropRemote()
            refreshOfflineInfo()

            let src = Locale.Language(identifier: sourceLocale)
            let dst = Locale.Language(identifier: targetLocale)
            let st = await LanguageTranslator.status(source: src, target: dst)
            trace("local: 语言对状态 \(st)")
            guard st == .installed else {
                status = "本地语言包未就绪"
                errorText = "本地翻译需要语言包（\(sourceLocale) → \(targetLocale)），当前状态是 \(st)。"
                    + "到 设置 › 模型 › 兜底机翻语言包 点「下载」，或把翻译方式切成「在线」。"
                // 顺手替用户查一次状态，设置页一打开就能看到该点哪个按钮
                await models.refresh(source: sourceLocale, target: targetLocale)
                return false
            }
            engine.noteBackend("本地 · 端侧")
            return true

        case .online:
            if !engine.hasRemote {
                let remote = RemoteTranslator(sourceLocale: sourceLocale, targetLocale: targetLocale)
                do {
                    let r = try await remote.probe()
                    engine.attachRemote(remote, latencyMs: r.latencyMs, backend: r.backend.rawValue)
                    trace(String(format: "remote: probe ok %@ %.0fms", r.backend.rawValue, r.latencyMs))
                } catch {
                    trace("remote: probe failed \(error)")
                    status = "翻译通道不可用"
                    errorText = "在线翻译不可用:\(error)"
                    return false
                }
            }
            return true
        }
    }

    /// 识别器的唯一构造点。「手动管理」开关就是在这里落到 `manualInstall` 上的 ——
    /// 只在这一处映射,验收探针也走同一个函数,才不会出现"探针测的是另一条路径"。
    private func makeTranscriber(locale: Locale) -> StreamTranscriber {
        StreamTranscriber(
            locale: locale,
            manualInstall: !autoInstallModels
        ) { [weak self] event in
            let converted = ASREvent(event)
            Task { @MainActor in self?.handle(converted) }
        }
    }

    /// 让用户手动重试识别模型准备(改完 DNS 或换网络后)。
    func retryASR() {
        asrIssue = nil
        errorText = nil
        Task { await prepareThenRun() }
    }

    /// 打开网络设置改 DNS。当前内网 DNS 无法解析 Apple 资产 CDN,
    /// 这是语音模型下载卡住的唯一原因,不是"网速慢"。
    func openNetworkSettings() {
        for id in ["com.apple.Network-Settings.extension",
                   "com.apple.wifi-settings-extension"] {
            if let url = URL(string: "x-apple.systempreferences:\(id)") {
                NSWorkspace.shared.open(url)
                return
            }
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
    }

    /// 供「重试下载」按钮调用。
    func retryDownload() {
        errorText = nil
        status = "正在重试下载…"
        Task {
            await engine.prepare()
            if engine.prep.isReady {
                status = "语言包就绪"
                await prepareThenRun()
            } else {
                status = "仍未完成"
                errorText = "下载请求仍无响应。可尝试重启 App 后再试。"
            }
        }
    }

    /// 直接跳到系统设置的「语言与地区」——那里有「翻译语言」下载入口。
    /// App 内触发下载在 macOS 27.2 上无效(系统已知问题),这是目前唯一可靠的路。
    func openLanguageSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Localization-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    private func beginCapture() {
        // 验收探针：RTCAP_FEEDWAV 指定 WAV 文件时不走系统 tap（绕开 TCC 权限弹窗），
        // 按真实时间节奏把音频喂进当前识别后端，验证「本地识别 → 翻译 → 字幕」整条链路。
        if let wav = UserDefaults.standard.string(forKey: "RTCAP_FEEDWAV"), !wav.isEmpty {
            beginFileFeed(wav)
            return
        }
        // 无条件排除自己:朗读开关可能在中途被打开,
        // 而 tap 是启动时建好的——若按「朗读开着才排除」来判断,
        // 中途打开朗读的那次会话就会把自己的声音重新识别一遍。
        // 我们从不输出值得采集的音频,排除自己没有副作用。
        let excluded = AudioProcesses.selfAndSpeechSynthesisIDs()
        trace("tap: 排除 \(excluded.count) 个进程 \(excluded)")
        clockStart.reset()
        // 时钟盒按值捕获:音频回调在实时线程上,不该再去碰 @MainActor 的实例
        let clock = clockStart
        // 后端引用盒同样按值捕获：切后端时主线程只换盒子里的引用，音频回调不用碰 @MainActor
        let feed = asrFeed
        let tap = SystemAudioTap(excludedProcessIDs: excluded) { buffer in
            clock.mark()
            feed.ingest(buffer)
        }
        do {
            try tap.start()
            self.tap = tap
            isRunning = true
            status = "监听中 · \(tap.format?.description ?? "")"
            startEndpoint()
            // 字幕浮层跟着采集一起出现,用户不需要再去设置里点一次
            if overlayOn { overlay.show(model: self) }
        } catch {
            errorText = "系统音频采集失败:\(error)"
            permissionHint = true
            status = "采集失败"
        }
    }

    // MARK: 文件回放探针（RTCAP_FEEDWAV）

    private func beginFileFeed(_ path: String) {
        guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else {
            trace("feedwav: 打不开 \(path)")
            errorText = "打不开音频文件 \(path)"
            return
        }
        let src = file.processingFormat
        guard let dst = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000,
                                      channels: 2, interleaved: true),
              let conv = AVAudioConverter(from: src, to: dst) else {
            trace("feedwav: 转换器创建失败 \(src)")
            return
        }
        feedFile = file
        feedConv = conv
        feedDst = dst
        clockStart.reset()
        clockStart.mark()
        trace("feedwav: 开始喂 \(path) [\(src.sampleRate)Hz \(src.channelCount)ch → 48k 2ch 交错]")
        isRunning = true
        status = "监听中 · 文件回放"
        startEndpoint()
        if overlayOn { overlay.show(model: self) }
        let t = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.feedTick() }
        }
        RunLoop.main.add(t, forMode: .common)
        feedTimer = t
    }

    private func feedTick() {
        guard let file = feedFile, let conv = feedConv, let dst = feedDst else { return }
        let srcFmt = file.processingFormat
        let n = AVAudioFrameCount(srcFmt.sampleRate * 0.1)
        guard let buf = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: n) else { return }
        do {
            try file.read(into: buf, frameCount: n)
        } catch {
            if (error as NSError).code == -39 {   // eofErr：正常读完
                feedTimer?.invalidate(); feedTimer = nil
                trace("feedwav: 读完")
            } else {
                trace("feedwav: 读失败 \(error)")
                feedTimer?.invalidate(); feedTimer = nil
            }
            return
        }
        if buf.frameLength == 0 {
            feedTimer?.invalidate(); feedTimer = nil
            trace("feedwav: 读完")
            return
        }
        let cap = AVAudioFrameCount(Double(buf.frameLength) * 48000 / srcFmt.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: dst, frameCapacity: cap) else { return }
        var err: NSError?
        var fed = false
        conv.convert(to: out, error: &err) { _, st in
            if fed { st.pointee = .noDataNow; return nil }   // 流式：不能给 .endOfStream，否则转换器认为输入结束
            fed = true
            st.pointee = .haveData
            return buf
        }
        if out.frameLength > 0 { asrFeed.ingest(out) }
    }

    /// 停止时一定要留下原因。之前这里不打日志,试运行时出现过
    /// 「界面变成已停止、日志里却什么都没有」—— 无法判断是用户点的、
    /// 还是采集被系统掐了,只能靠猜。
    func stop(reason: String = "未标注") {
        trace("stop: 停止采集(原因:\(reason))")
        tap?.stop()
        tap = nil
        feedTimer?.invalidate()
        feedTimer = nil
        feedFile = nil
        feedConv = nil
        feedDst = nil
        endpointTimer?.invalidate()
        endpointTimer = nil
        // 取消在途的识别后端切换，并清掉识别侧兜底状态（下次启动从 Transformer 重新试起）
        asrGeneration += 1
        asrFeed.set(nil)
        transcriber?.finish()
        transcriber = nil
        asrActivePlan = .none
        asrSwitch.reset(phase: .transformer)
        asrProbeAt = nil
        asrProbeNotes = 0
        finishInflight.removeAll()
        finishSettled.removeAll()
        commitCurrent(final: true, announce: false)
        queueTick?.cancel()
        queueTick = nil
        pending.removeAll()
        refreshBacklog()
        // 停止后不该还留着一句「上一句」—— 下次启动时它会以为刚说过话。
        clearOnScreen()
        speech.stop()
        spokenText = ""
        isRunning = false
        status = "已停止"
        overlay.hide()
    }

    // MARK: 断句

    /// 识别器对连续语音几乎不给 final,只能靠「停顿」判断一句话说完。
    /// 没有这个兜底,字幕和朗读都要等下一句开头才刷新,整整慢一拍。
    private func startEndpoint() {
        endpointTimer?.invalidate()
        lastResultAt = now()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tickEndpoint() }
        }
        RunLoop.main.add(timer, forMode: .common)
        endpointTimer = timer
    }

    private func tickEndpoint() {
        tickRouting()   // 自动兜底巡检：识别侧到点试切 / 试切超时回兜底
        guard isRunning, !busy,
              !currentSource.isEmpty, !currentTarget.isEmpty else { return }
        // 已经定稿、正在等「字幕停留」到期清屏:同一句不要再每 0.25s 断一次。
        // 实测(2026-12-27):定稿后 currentSource/currentTarget 仍留在屏上,静音只会越来越大,
        // 0.25s tick 每次都命中 → 「endpoint: 静音 … 断句」+「cue: 跳过重复定稿」无限刷屏。
        // 若定稿后识别器又把这一句改长了(内容与上次提交不同),仍允许再提交一次(走下面的正常路径)。
        if currentCommitted,
           Self.normalizedForCompare(currentSource) == Self.normalizedForCompare(lastCommittedSource) {
            return
        }
        let quiet = now() - lastResultAt
        // 译文已经落在句末标点上,说明这句在语义上就结束了,
        // 不必再等满一个普通停顿 —— 这是「朗读别等太久」的主要一环。
        let ended = Self.endsSentence(currentTarget)
        let threshold = ended ? endpointSentenceSilence : Self.endpointSilence
        let silent = quiet > threshold
        // 一整段没有停顿的独白(旁白、长对白)不会触发静音断句,
        // 再等下去字幕会一直停在同一句,所以给一个最大句长上限。
        let tooLong = now() - cueStartedAt > Self.maxCueAge
        // 过程验证（端点）：没标点刚过静音阈值 → 多等一小段再判停（只拦一次/句）；超长强切 → 照旧只标记
        if processVerification.isActive {
            let elapsed = now() - cueStartedAt
            let epv = ProcessVerifier.verifyEndpoint(tailSilence: quiet, hasTerminalPunct: ended, duration: elapsed)
            switch epv.action {
            case .deferUntilNextBlock(let why):
                if !endpointWaitLogged {
                    endpointWaitLogged = true
                    let extra = String(format: "%.1f", ProcessVerifier.endpointWaitExtra)
                    trace("procverify: 端点 · \(why) → 已多等 \(extra)s 再判停")
                    processVerification.record(stage: "端点", text: "\(why) → 已多等 \(extra)s 再判停")
                }
                return
            case .fixed(let why):
                if tooLong, !endpointLongLogged {
                    endpointLongLogged = true
                    trace("procverify: 端点 · \(why) → 强切照旧，已标记")
                    processVerification.record(stage: "端点", text: "\(why)（已标记）", fixed: false)
                }
            default:
                break
            }
        }
        guard silent || tooLong else { return }
        trace(String(format: "endpoint: %@ %.2fs 断句%@",
                     silent ? "静音" : "超时",
                     silent ? quiet : now() - cueStartedAt,
                     ended ? "(句末标点)" : ""))
        let finished = currentSource.trimmingCharacters(in: .whitespacesAndNewlines)
        let finishedID = currentSentenceID
        let finishedRevision = currentSourceRevision
        commitCurrent(final: true, leaveOnScreen: true)
        // 静音断句是真实场景的主路径,以前它**不做补翻** —— 渐进只翻了片段,
        // 这句就带着英文原文进了历史。补翻回来由 backfillHistory 换成完整中文。
        if !finished.isEmpty {
            finishTranslate(finished, sentenceID: finishedID, revision: finishedRevision)
        }
    }

    /// 判定「说完了」的静音阈值。
    ///
    /// 踩过的坑:这里降到 0.6s 试过,结果一句话被切成三段 ——
    /// 识别器自身的 partial 间隔就有 0.5~1.0 秒,短于它的阈值分不清
    /// 「这句话说完了」和「识别器还没吐下一个字」。字幕因此反复清空重来。
    /// 所以阈值维持 1.2s,「别等太久」交给边说边念去做,不靠抢断句。
    /// 静音多久算一句说完。
    ///
    /// 1.2 秒太短:电影对白里句中换气常超过 1.2 秒,长句会被切成两段,
    /// 每段单独翻译 → 屏幕上永远是"半句译文"(用户反馈的"长句没有翻译")。
    /// 放宽到 2.2 秒,句子更完整,代价是断句判断晚 1 秒(不影响流式显示)。
    private static let endpointSilence = 2.2

    /// 译文已经落在句末标点上时用更短的阈值 —— 语义已闭合,没什么可等的。
    /// 仍然要大于 partial 间隔,否则同一句的中间标点(逗号不会命中,但
    /// 识别器偶尔提前补句号)会把句子切断。
    ///
    /// 2026-12-27：Qwen3 流式块长改 0.5s(见 ASRStreamingPolicy.chunkSec)后,
    /// partial 间隔实测 0.72–0.9s;原 0.7s 阈值会在块与块之间触发「静音断句」,
    /// 把整句切成碎片(Today is twelve. / Today is December 2. / Today is December 27th…)。
    /// 现在按当前激活的 Transformer 模型块长动态取:`max(1.2, chunkSec + 0.6)`
    /// (0.6B@0.5s → 1.2s;1.7B@1.0s → 1.6s);系统识别 / 兜底识别 / 未启动保持 1.2s 基线。
    private var endpointSentenceSilence: Double {
        if case .transformer(let m) = asrActivePlan {
            return max(1.2, m.chunkSec + 0.6)
        }
        return 1.2
    }

    /// 单句最长停留时间。
    ///
    /// 它只是防止「一口气念了三分钟旁白」这种极端情况一直不落条;
    /// 字幕本身是 partial 实时刷新的,不靠这个推动,所以不必设得太短 ——
    /// 设短了会把正常的长对白从中间切断,朗读进度也跟着重置,同一句被念两遍。
    /// 单句最长时长。7 秒会强行切断长句(一段 20 秒的独白被切三段),
    /// 每段各自翻译,拼起来不是人话。放宽到 14 秒。
    private static let maxCueAge = 14.0

    private static func endsSentence(_ s: String) -> Bool {
        guard let c = s.trimmingCharacters(in: .whitespacesAndNewlines).last else { return false }
        return "。！？!?…".contains(c)
    }

    // MARK: 浮层

    func toggleOverlay() {
        overlayOn.toggle()
    }

    /// 调样式时即时看到效果:铺两句示例字幕,8 秒后自动收起。
    /// 若此时正在翻译,预览不生效(实时文本优先)。
    ///
    /// 文案按语言选择:目标语言为中文时显示中文,否则显示英文。
    /// 原文行跟随识别语言 —— 这样「显示原文」开着时看到的是真实的两行结构。
    func previewOverlay(seconds: Double = 8) {
        if !overlayOn { overlayOn = true }
        let zhTarget = targetLocale.hasPrefix("zh")
        let zhSource = sourceLocale.hasPrefix("zh")
        previewSample = PreviewSample(
            source: zhSource ? "这是第二句。" : "This is the second sentence.",
            target: zhTarget ? "这是第二句。" : "This is the second sentence.",
            previousSource: zhSource ? "这是第一句。" : "This is the first sentence.",
            previousTarget: zhTarget ? "这是第一句。" : "This is the first sentence.")
        if !overlay.isVisible { overlay.show(model: self) }
        overlay.styleDidChange()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            self?.previewSample = nil
            self?.overlay.styleDidChange()
        }
    }

    func clearHistory() {
        cues.removeAll()
        clearOnScreen()
        recentCommits.removeAll()
        lastCommittedSource = ""
        lastCommittedAt = 0
        spokenText = ""
        lastTranslated = ""
    }

    // MARK: 停留与上移

    /// 预热翻译通道。
    ///
    /// 只发一句极短的文本,不写任何状态、不影响队列 —— 目的是把 TCP/TLS 握手
    /// 与端上模型的首次加载挪到用户开口之前。
    private func warmUpEngine() {
        Task { @MainActor in
            // 按运行模式预热：fallback_only 只热兜底机翻；transformer 只热 Transformer；
            // auto_fallback 热兜底机翻（「engine: 预热完成 …ms」沿用旧口径）并在后台热 Transformer
            if let (out, elapsed) = await engine.warmUp() {
                trace(String(format: "engine: 预热完成 %.0fms(out=%@)", elapsed * 1000, out))
            } else {
                trace("engine: 预热失败")
            }
        }
    }

    /// 两条文本是否"几乎同一句"。
    ///
    /// 真实场景:同一句话被识别两次,第二次只差一个字(水缸 / 龟缸),或末尾多了省略号。
    /// 这种文本不相等、音频区间也可能前进,前两道闸都拦不住。
    /// 判据:去掉标点空白后,长度比 ≥ 0.85 且编辑距离 ≤ 3。
    private func isNearDuplicate(_ a: String, _ b: String) -> Bool {
        let x = Self.normalizedForCompare(a)
        let y = Self.normalizedForCompare(b)
        guard !x.isEmpty, !y.isEmpty else { return false }
        if x == y { return true }
        let short = min(x.count, y.count), long = max(x.count, y.count)
        guard Double(short) / Double(long) >= 0.85 else { return false }
        return Self.editDistance(Array(x), Array(y)) <= 3
    }

    private static func normalizedForCompare(_ s: String) -> String {
        s.unicodeScalars.filter { !CharacterSet.punctuationCharacters.contains($0)
            && !CharacterSet.whitespacesAndNewlines.contains($0) }
            .map(String.init).joined()
    }

    /// 判断异步补翻请求和屏幕字幕是否仍属于同一句。
    /// ASR 可能在请求返回前补上少量词或标点;仅要求字符串完全相等会漏掉这类更新。
    private static func matchesSameCue(_ requested: String, _ displayed: String) -> Bool {
        let a = normalizedForCompare(requested)
        let b = normalizedForCompare(displayed)
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        let shorter = min(a.count, b.count)
        let longer = max(a.count, b.count)
        // 防止短前缀误撞到紧接着的另一句。
        return shorter >= 8 && Double(shorter) / Double(longer) >= 0.8
            && (a.hasPrefix(b) || b.hasPrefix(a))
    }

    /// 编辑距离(带提前退出):句子几十个字,朴素实现足够。
    private static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var cur = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                let cost = a[i-1] == b[j-1] ? 0 : 1
                cur[j] = min(prev[j] + 1, cur[j-1] + 1, prev[j-1] + cost)
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }

    /// 把一句放进落库队列。
    ///
    /// 有完整译文 → 立即落库;译文缺失或疑似截断 → 先补翻,拿到再落库(最多等 1.5 秒)。
    /// 队列串行,保证历史顺序与说话顺序一致。
    private func enqueueForRecord(text: String, target: String) {
        recordQueue.append(PendingRecord(text: text, target: target))
        guard !drainingRecords else { return }
        drainingRecords = true
        Task { @MainActor in
            while !recordQueue.isEmpty {
                var item = recordQueue[0]
                let t = item.target.trimmingCharacters(in: .whitespacesAndNewlines)
                let truncated = !t.isEmpty && item.text.count >= 12
                    && Double(t.count) < Double(item.text.count) * 0.25
                if t.isEmpty || truncated {
                    if let translated = await translateForRecord(item.text) {
                        item.target = translated
                    }
                }
                let finalTarget = item.target.trimmingCharacters(in: .whitespacesAndNewlines)
                recordCue(source: item.text, target: finalTarget.isEmpty ? item.text : finalTarget)
                recordQueue.removeFirst()
            }
            drainingRecords = false
        }
    }

    /// 落库专用翻译:一次完整句翻译,带 1.5 秒超时(超时返回 nil,由调用方退回原文)。
    private func translateForRecord(_ text: String) async -> String? {
        await withTaskGroup(of: String?.self) { group in
            group.addTask { @MainActor in
                do {
                    let (out, _) = try await self.engine.translate(text)
                    let o = out.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !o.isEmpty,
                          Self.normalizedForCompare(o) != Self.normalizedForCompare(text) else { return nil }
                    return o
                } catch { return nil }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// 只负责"写一条历史":判重 + 追加 + 落盘。不碰屏幕、不朗读。
    private func recordCue(source: String, target: String) {
        guard !source.isEmpty else { return }
        // 判重范围：最近 3 条 + duplicateWindow 时间窗（2026-12-27 P0）
        if isRecentCommitted(source) {
            trace("record: 跳过重复(\(source.count) 字)")
            return
        }
        noteCommitted(source)
        let row = SubtitleLog.shared.append(source: source, target: target)
        cues.append(Cue(source: source, target: target, isFinal: true,
                        asrMs: currentAsrMs, mtMs: currentMtMs, sentenceID: nil, logRow: row))
        trace("record: [\(String(source.prefix(16)))] => [\(String(target.prefix(16)))]")
    }

    /// 屏上这句的译文是否明显不完整(中文通常 ≥ 原文的 1/3)。
    /// 是就再补翻一次 —— 渐进翻译可能停在半句,不能只靠"句子结束"那一次。
    private func maybeCompleteOnScreen() {
        // 2026-12-27 P1：已有完整译文（非临时）就不再补翻；同一句最多补 1 次。
        // 以前按长度猜「偏短」反复补（每句第 1/2 次），和预览 / 定稿并发打同一个单槽 llama-server，延迟被放大。
        guard targetIsProvisional else { return }
        let src = currentSource.trimmingCharacters(in: .whitespacesAndNewlines)
        let dst = currentTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard src.count >= 12 else { return }
        guard completionTries < 1, now() - lastCompletionAt > 0.8 else { return }
        let isSourceFallback = !dst.isEmpty
            && Self.normalizedForCompare(dst) == Self.normalizedForCompare(src)
        let tooShort = dst.isEmpty || isSourceFallback
            || Double(dst.count) < Double(src.count) * 0.35
        guard tooShort else { return }
        completionTries += 1
        lastCompletionAt = now()
        trace("补翻: 屏上译文偏短(\(dst.count)/\(src.count)),第 \(completionTries) 次补")
        finishTranslate(src, sentenceID: currentSentenceID, revision: currentSourceRevision)
    }

    /// 句子结束时补翻完整文本。
    ///
    /// 渐进翻译(4 字/0.55 秒)保证"跟得上",但记进历史的那一刻往往是半句;
    /// 这里对完整句再要一次译文,把历史里那条补成通顺的整句。
    private func finishTranslate(_ text: String, sentenceID: Int? = nil,
                                 revision: Int? = nil) {
        let dedupeKey: String? = sentenceID.map { "\($0)#\(revision ?? -1)" }
        if let k = dedupeKey, finishInflight.contains(k) || finishSettled.contains(k) { return }
        // 动效探针期间不补翻：探针直接改 currentSource/currentTarget，补翻回来会中途改写老句文字、打乱帧采样。
        if animProbeActive { return }
        if let k = dedupeKey {
            if finishSettled.count > 256 { finishSettled.removeAll() }
            finishInflight.insert(k)
        }
        Task { @MainActor in
            defer { if let k = dedupeKey { finishInflight.remove(k) } }
            do {
                var (out, elapsed) = try await engine.translate(text)
                // 在线通道对口语短句偶发原样返回(同一句有时翻、有时不翻)。
                // 结果等于原文时换端上通道再试一次 —— 对任何影视作品的口语对白都适用。
                if Self.normalizedForCompare(out) == Self.normalizedForCompare(text),
                   let offline = try? await engine.translateOffline(text),
                   Self.normalizedForCompare(offline.0) != Self.normalizedForCompare(text) {
                    trace("补翻: 在线未翻译,端上兜底成功")
                    out = offline.0
                    elapsed = offline.1
                }
                // 过程验证（定稿翻译）：补翻回来的完整译文也走同一套校验+修正（不重复计入「已校验句」）
                var reviewFlagged = false
                if processVerification.isActive {
                    let verified = await processVerifiedFinal(source: text, translation: out, elapsed: elapsed,
                                                              countChecked: false)
                    out = verified.text
                    reviewFlagged = verified.flagged
                }
                // 归一化比较:引擎常把半角标点换成全角("甲句:…" → "甲句：…"),
                // 若只差标点,那仍是原文,不是译文 —— 用它覆盖会把正确译文写坏。
                guard !out.isEmpty,
                      Self.normalizedForCompare(out) != Self.normalizedForCompare(text) else {
                    trace("补翻: 两条通道都未翻译,放弃(\(text.count) 字)")
                    if let k = dedupeKey { finishSettled.insert(k) }
                    return
                }
                if let k = dedupeKey { finishSettled.insert(k) }
                if let sentenceID, let revision,
                   (currentSentenceID == sentenceID && revision < currentTargetRevision
                    || previousSentenceID == sentenceID && revision < previousTargetRevision) {
                    trace("补翻: 丢弃屏幕旧版本 #\(sentenceID) rev=\(revision)")
                    return
                }
                // 过程验证第二层：Transformer 复核（旁路异步，只排程、不阻塞）
                scheduleTranslationReview(source: text, translation: out, sentenceID: sentenceID,
                                          revision: revision, ruleFlagged: reviewFlagged)
                backfillHistory(text: text, target: out, sentenceID: sentenceID,
                                revision: revision, replaceExisting: true)
                // 屏幕上的那句也要换:补翻回来时 currentSource 可能只差标点,
                // 用等号比较会错过 → 历史是完整中文、字幕却停在半句(用户看到的就是这个)。
                let sameOnScreen = sentenceID.map { $0 == currentSentenceID }
                    ?? Self.matchesSameCue(text, currentSource)
                if sameOnScreen {
                    let isLatestRevision = revision.map {
                        $0 >= currentTargetRevision && $0 >= currentSourceRevision
                    } ?? true
                    // 2026-12-27（字更新闪烁修复）：补翻与预览两通道写同一个 currentTarget，
                    // 写入前统一以 (revision ?? currentSourceRevision) >= currentTargetRevision 为准，旧版本一律不写。
                    let writeRev = revision ?? currentSourceRevision
                    let canReplace = isLatestRevision && writeRev >= currentTargetRevision
                        && (targetIsProvisional || currentTarget.isEmpty
                        || Self.normalizedForCompare(currentTarget)
                            == Self.normalizedForCompare(currentSource)
                        || out.count >= currentTarget.count)
                    if canReplace {
                        currentTarget = out
                        currentTargetRevision = writeRev
                        targetIsProvisional = false
                        fullShownAt = now()
                        trace("补翻: 同步更新屏幕译文")
                    } else {
                        trace("补翻: 屏幕已有更完整译文,忽略较短结果")
                    }
                } else {
                    // 完整译文有时在下一句开始后才回来。pushCurrentUp 已把这句
                    // 移到上一句槽位,此时只补历史会让屏幕一直留着英文原文。
                    let sameAsPrevious = sentenceID.map { $0 == previousSentenceID }
                        ?? Self.matchesSameCue(text, previousSource)
                    if sameAsPrevious {
                        let isLatestRevision = revision.map {
                            $0 >= previousTargetRevision && $0 >= previousSourceRevision
                        } ?? true
                        let canReplace = isLatestRevision
                            && (previousTargetIsProvisional || previousTarget.isEmpty
                            || Self.normalizedForCompare(previousTarget)
                                == Self.normalizedForCompare(previousSource)
                            || out.count >= previousTarget.count)
                        if canReplace {
                            previousTarget = out
                            previousTargetRevision = revision ?? previousSourceRevision
                            previousTargetIsProvisional = false
                            trace("补翻: 同步更新上一句译文")
                        } else {
                            trace("补翻: 上一句已有更完整译文,忽略较短结果")
                        }
                    }
                }
                trace(String(format: "补翻: %.0fms %d 字 → %d 字", elapsed * 1000, text.count, out.count))
            } catch {
                trace("补翻失败 \(error)")
            }
        }
    }

    /// 取"这句已有译文的最近一次结果"。
    ///
    /// ASR 的文本是逐步变长的,缓存里存的是它各个前缀的译文。
    /// 换行时若只认精确匹配,新片段一开始永远找不到译文 —— 屏幕上只剩原文,
    /// 看起来就是"没有翻译"。这里取最长前缀,先把上一段译文顶上去,后续再刷新。
    private func cachedTranslation(for text: String) -> String? {
        if let exact = previewCache[text], !exact.isEmpty { return exact }
        var bestKey = ""
        var bestValue: String?
        for (key, value) in previewCache where !value.isEmpty && text.hasPrefix(key) {
            if key.count > bestKey.count {
                bestKey = key
                bestValue = value
            }
        }
        return bestValue
    }

    /// 译文到达时回填历史。
    ///
    /// 上移那一刻译文常常还没回来(记进去的是英文原文)。等它到了就把那条补成中文,
    /// 否则历史列表会留下一串"英文原文当译文"的记录。
    private func backfillHistory(text: String, target: String, sentenceID: Int? = nil,
                                 revision: Int? = nil,
                                 replaceExisting: Bool = false) {
        guard !target.isEmpty else { return }
        // 引擎对某些短句/口语片段会原样返回原文。那不是"译文",写进去只会让
        // 历史里出现两行一模一样的字(用户看到的就是这个)。
        guard Self.normalizedForCompare(target) != Self.normalizedForCompare(text) else {
            trace("回填: 译文与原文相同(或仅标点差异),跳过")
            return
        }
        if let sentenceID {
            if let idx = cues.lastIndex(where: { $0.sentenceID == sentenceID }) {
                if let revision, revision < cues[idx].revision {
                    trace("回填: 丢弃旧版本 #\(sentenceID) rev=\(revision) 当前=\(cues[idx].revision)")
                    return
                }
                if let revision { cues[idx].revision = revision }
                let looksTruncated = cues[idx].target.count * 13 < Int(Double(target.count) * 10)
                if replaceExisting || cues[idx].target == cues[idx].source
                    || cues[idx].target.isEmpty || looksTruncated {
                    updateCueTarget(idx, target)
                    trace("cue: 按句号 #\(sentenceID) 回填历史 → \(String(target.prefix(24)))")
                }
            } else {
                trace("回填: 句号 #\(sentenceID) 尚无历史记录,暂不按文本猜测")
            }
            return
        }
        if let idx = cues.lastIndex(where: { $0.source == text }) {
            // 除了"退回原文/空",截断的译文也要修:中文常只有原文的 1/2~1/3,
            // 若新译文明显更长(多出 30% 以上),说明旧的是半句,覆盖它。
            let looksTruncated = cues[idx].target.count * 13 < Int(Double(target.count) * 10)
            if cues[idx].target == cues[idx].source || cues[idx].target.isEmpty || looksTruncated {
                let oldT = cues[idx].target
                updateCueTarget(idx, target)
                trace("cue: 回填 [\(String(oldT.prefix(10)))] → [\(String(target.prefix(10)))] 源=[\(String(text.prefix(8)))]")
                _ = oldT; _ = (0)
                trace("cue: 回填历史 → \(String(cues[idx].target.prefix(24)))(\(cues[idx].target.count) 字)")
            }
            return
        }
        if let idx = cues.lastIndex(where: {
            $0.source.hasPrefix(text) || text.hasPrefix($0.source) || isNearDuplicate($0.source, text)
        }) {
            if cues[idx].target == cues[idx].source || cues[idx].target.isEmpty {
                updateCueTarget(idx, target)
                trace("cue: 回填历史(近似) → \(String(target.prefix(20)))")
            }
            return
        }
        trace("回填: 没找到 text=[\(String(text.prefix(16)))] last=[\(String(cues.last?.source.prefix(16) ?? "-"))] n=\(cues.count)")
    }

    /// 是否是"同一段音频被重复定稿"。
    ///
    /// 判据用音频区间而不是墙钟:重复定稿的 `rangeEnd` 不动(或只漂移几毫秒),
    /// 而真正的新句子 rangeEnd 一定前进。
    private func isRepeatedSettled(_ text: String, rangeEnd: Double) -> Bool {
        guard !lastSettledText.isEmpty else { return false }
        let sameText = text == lastSettledText
        let audioStuck = abs(rangeEnd - lastSettledRangeEnd) < 0.05
        return sameText && audioStuck
    }

    // MARK: 队列推进

    /// 定稿入队。
    ///
    /// 同一句被识别器连吐两次(打断时常见),在这里挡掉;与"屏上已经是这句"也算重复。
    private func enqueueSettled(_ text: String, translate: Bool = true, presetTarget: String? = nil,
                                verify: Bool = true) {
        // 过程验证（断句）：碎句（<4 字无标点）暂不定稿、并到下一块；两句粘连按标点拆开
        if verify, processVerification.isActive {
            switch processSegGate(text) {
            case .deferred:
                return
            case .split(let pieces):
                for piece in pieces {
                    enqueueSettled(piece, translate: translate, presetTarget: presetTarget, verify: false)
                }
                return
            case .pass:
                break
            }
        }
        if currentCommitted, currentSource == text {
            trace("queue: 跳过(屏上同句)")
            return
        }
        if isRecentCommitted(text) {
            trace("queue: 跳过(最近已提交过同句)")
            return
        }
        if let last = pending.last, last.source == text {
            trace("queue: 跳过(队尾同句)")
            return
        }
        let reusesCurrentID = currentSentenceID != nil
            && Self.matchesSameCue(text, currentSource)
        let id = reusesCurrentID ? currentSentenceID! : nextSentenceID
        let sourceRevision = reusesCurrentID ? currentSourceRevision : 1
        if !reusesCurrentID { nextSentenceID += 1 }
        pending.append(PendingSentence(id: id, source: text,
                                       target: presetTarget?.isEmpty == false ? presetTarget : nil,
                                       settledAt: now(), sourceRevision: sourceRevision,
                                       targetRevision: nil))
        trace("queue: 入队 #\(id) len=\(text.count) pending=\(pending.count)")
        if translate, presetTarget?.isEmpty != false {
            requestTranslation(text, arrival: now(), audioEnd: 0, final: true,
                               sentenceID: id, revision: sourceRevision)
        }
        refreshBacklog()
        advanceQueue()
    }

    /// 某句的译文回来了:按 id 回填,然后尝试推进队首。
    private func completePending(id: Int, target: String, revision: Int? = nil) {
        guard let idx = pending.firstIndex(where: { $0.id == id }) else {
            // 已经因为超时用原文上屏了 —— 这句还在屏上就原地补上译文,
            // 不新增历史记录,也不改动别的句子。
            let resultRevision = revision ?? currentSourceRevision
            if (shownSentenceID == id || currentSentenceID == id)
                && resultRevision >= currentTargetRevision
                && resultRevision >= currentSourceRevision {
                if !target.isEmpty {
                    currentTarget = target
                    currentTargetRevision = resultRevision
                    targetIsProvisional = false
                    fullShownAt = now()
                    trace("queue: #\(id) 译文迟到,原地补上")
                }
            }
            if previousSentenceID == id && resultRevision >= previousTargetRevision
                && resultRevision >= previousSourceRevision {
                if !target.isEmpty {
                    previousTarget = target
                    previousTargetRevision = resultRevision
                    previousTargetIsProvisional = false
                    trace("queue: #\(id) 译文迟到,补到上一句")
                }
            }
            // 已经进了历史记录的那条也要补上译文,否则用户回看时永远是原文。
            if !target.isEmpty,
               let idx = cues.lastIndex(where: { $0.sentenceID == id }),
               (revision ?? cues[idx].revision) >= cues[idx].revision {
                updateCueTarget(idx, target)        // 内存 + 磁盘同步改（P0）
                if let revision { cues[idx].revision = revision }
                trace("queue: #\(id) 译文迟到,回填历史记录")
            } else {
                trace("queue: 译文迟到且无处可放(#\(id)),丢弃")
            }
            return
        }
        let targetRevision = revision ?? pending[idx].sourceRevision
        guard targetRevision >= pending[idx].sourceRevision,
              pending[idx].targetRevision.map({ targetRevision >= $0 }) ?? true else {
            trace("queue: #\(id) 丢弃旧版本译文 rev=\(targetRevision)")
            return
        }
        pending[idx].target = target
        pending[idx].targetRevision = targetRevision
        trace("queue: #\(id) 译文就绪 pending=\(pending.count)")
        advanceQueue()
    }

    /// 推进队首:译文就绪,或等待超过阈值(用原文先顶上)。
    ///
    /// 一次只上一句 —— 积压时连着刷屏,观众只会看到最后一句。
    private func advanceQueue() {
        guard let first = pending.first else { refreshBacklog(); return }
        let ready = first.target != nil
            || now() - first.settledAt >= Self.queueTranslateTimeout
        guard ready else { refreshBacklog(); return }

        // 这句可能已经通过「实时行被顶上去」或静音断句提交过了(已写进历史并走了补翻):
        // 0.5s 块下 final 一到就入队,等译文超时的 1.2s 里下一句的 partial 已经把实时行顶走;
        // 若此刻再「先用原文上屏」,上一句会凭空复活闪一下(实测 2026-12-27)。
        // 已提交过的句子直接从队里丢掉,不再重新上屏。
        if isRecentCommitted(first.source) {
            trace("queue: #\(first.id) 已定稿提交过,跳过重复上屏")
            pending.removeFirst()
            refreshBacklog()
            advanceQueue()
            return
        }

        // 2026-12-27 P1：auto_fallback / fallback_only 下队列等到超时，不直接把原文顶上屏 ——
        // 先走兜底机翻（本地几十 ms，在线约 650ms，最多等 800ms），拿到译文再上屏；
        // 只有兜底机翻也失败才用原文占位并打日志。transformer 模式保持原样。
        if first.target == nil, runMode != .transformer {
            switch first.machineFallback {
            case .none:
                pending[0].machineFallback = .running
                trace("queue: #\(first.id) 队列等译文超时,先走兜底机翻(最多等 \(Int(Self.queueMachineFallbackTimeout * 1000))ms)")
                Task { @MainActor [weak self] in await self?.machineFallbackForQueueHead(id: first.id) }
                return
            case .running:
                refreshBacklog()
                return
            case .failed:
                break   // 兜底也没拿到译文 → 落到下面用原文占位
            }
        }

        let translated = first.target ?? ""
        let hasTranslation = !translated.isEmpty
            && Self.normalizedForCompare(translated) != Self.normalizedForCompare(first.source)
        if !hasTranslation {
            trace("queue: #\(first.id) 译文未回,先用原文上屏")
        }

        // 屏上是另一句已定稿的内容 → 顶上去;若只是未定稿的实时行,直接覆盖
        // (实时行属于正在说的那一句,等它自己定稿上屏)。
        if currentCommitted && currentSource != first.source {
            pushCurrentUp()
        }
        let waitedMs = (now() - first.settledAt) * 1000
        let degraded = !hasTranslation
        trace(String(format: "lat: #%d 定稿→上屏 %.0fms translated=%d pending=%d",
                     first.id, waitedMs, degraded ? 0 : 1, pending.count - 1))
        currentSource = first.source
        // 超时先上屏时用原文占位,双语模式会自动去重;目标语单行模式也不会空白。
        currentTarget = hasTranslation ? translated : first.source
        currentSentenceID = first.id
        currentSourceRevision = first.sourceRevision
        currentTargetRevision = hasTranslation ? (first.targetRevision ?? first.sourceRevision) : 0
        targetIsProvisional = !hasTranslation
        currentCommitted = false
        pending.removeFirst()
        shownSentenceID = first.id
        commitCurrent(final: true, leaveOnScreen: true)
        // 队首是"超时降级"上屏时译文为空,这条会带着原文进历史 —— 补翻一次。
        if !hasTranslation {
            finishTranslate(first.source, sentenceID: first.id, revision: first.sourceRevision)
        }
        refreshBacklog()
    }

    /// auto_fallback / fallback_only 下队首等 Transformer 译文超时后：先走兜底机翻顶一下（最多等 800ms），
    /// 拿到译文再上屏；只有兜底也失败才退回「原文占位」。
    /// （2026-12-27 P1：以前超时直接把原文顶上屏，70ms 后译文才回来，首句闪一下英文。）
    private func machineFallbackForQueueHead(id: Int) async {
        guard let idx = pending.firstIndex(where: { $0.id == id }), pending[idx].target == nil else {
            advanceQueue()
            return
        }
        let src = pending[idx].source
        let t0 = now()
        let r = await engine.machineFallback(src, timeout: Self.queueMachineFallbackTimeout)
        let ms = (now() - t0) * 1000
        guard let idx2 = pending.firstIndex(where: { $0.id == id }), pending[idx2].target == nil else {
            advanceQueue()
            return
        }
        if let r, !r.0.isEmpty,
           Self.normalizedForCompare(r.0) != Self.normalizedForCompare(src) {
            pending[idx2].target = r.0
            pending[idx2].targetRevision = pending[idx2].sourceRevision
            trace(String(format: "queue: #%d 兜底机翻上屏 %.0fms(等 Transformer 译文超时后,不再闪原文)", id, ms))
        } else {
            pending[idx2].machineFallback = .failed
            trace(String(format: "queue: #%d 兜底机翻也失败(%.0fms) → 先用原文占位上屏", id, ms))
        }
        advanceQueue()
    }

    /// 更新积压计数与不透明度,并安排下一次定时检查。
    private func refreshBacklog() {
        pendingCount = pending.count
        let target = pending.count > Self.backlogThreshold ? Self.backlogAlphaValue : 1.0
        if abs(target - backlogAlpha) > 0.001 {
            withAnimation(.easeInOut(duration: 0.2)) { backlogAlpha = target }
            trace("queue: 积压 \(pending.count) 句 → 不透明度 \(target)")
        }
        // 队首可能在等超时,没有新事件时也要能自己往前走
        if !pending.isEmpty {
            queueTick?.cancel()
            queueTick = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.queueTickInterval * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                self.advanceQueue()
            }
        }
    }

    /// 把正在显示的这句推到上一行。
    ///
    /// 这是「还没看清就被下一句替换」的直接对策:新句不抹掉旧句,而是把它顶上去。
    /// 关掉「保留上一句」时退化成老行为(直接清屏)。
    private func pushCurrentUp() {
        // 2026-12-27 第三版（原地交叉淡化）：告诉浮层「屏上这一块要被新句替换了」——
        // 浮层冻结当前块为老块快照，等新句出现时：新块原地 0→1 淡入、老块原地 1→0 淡出，同时同长。
        // shownFor 仍按原样传（交叉淡化只拿它记探针日志）。不改变原有状态机。
        let shownFor = fullShownAt > 0 ? max(0, now() - fullShownAt) : 0
        overlay.blockWillBeReplaced(shownFor: shownFor)
        // 上一句要离开屏幕了:先把它记进历史。
        //
        // 真实音频下 `isSettled` 极少,定稿提交几乎不发生 —— 如果只在上移时换屏而不记账,
        // 历史列表就会一直是空的(用户看到的"没有留下记录")。上移本身就是"这句说完了"的证据。
        let finished = currentSource.trimmingCharacters(in: .whitespacesAndNewlines)
        let finishedID = currentSentenceID
        let finishedSourceRevision = currentSourceRevision
        let finishedTargetRevision = currentTargetRevision
        let finishedWasProvisional = targetIsProvisional
        if !finished.isEmpty {
            // 屏幕行为不变(计时/朗读),但**历史不走这里** —— 历史统一由落库队列写,
            // 队列会保证"拿到完整译文之后才落库",从根上消除"译文晚到 → 永远英文"。
            commitCurrent(final: false, performScreenTransition: false)
            finishTranslate(finished, sentenceID: finishedID, revision: finishedSourceRevision)
        }

        holdTask?.cancel()
        holdTask = nil
        holdGeneration += 1

        let t = currentTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        let s = currentSource.trimmingCharacters(in: .whitespacesAndNewlines)

        currentSource = ""
        currentTarget = ""
        targetIsProvisional = false
        fullShownAt = 0
        currentCommitted = false
        currentSentenceID = nil
        shownSentenceID = nil
        currentSourceRevision = 0
        currentTargetRevision = 0

        guard !t.isEmpty || !s.isEmpty else { return }
        guard styleStore.style.hold.keepPrevious else {
            previousSource = ""
            previousTarget = ""
            previousTargetIsProvisional = false
            previousSentenceID = nil
            previousSourceRevision = 0
            previousTargetRevision = 0
            return
        }
        previousSource = s
        previousTarget = t
        previousTargetIsProvisional = finishedWasProvisional
        previousSentenceID = finishedID
        previousSourceRevision = finishedSourceRevision
        previousTargetRevision = finishedTargetRevision
        trace("hold: 顶上去 prev=\(t.prefix(20))")
        // 上一句在浮层里的可见时长由「老句上移」状态机决定（保持到读完所需时间 → oldFadeDuration 淡出），
        // 不再用 previousHoldSeconds 叠放停留；previous* 字段继续作为老块补翻回填的来源。
    }

    /// 定稿后按「字幕停留」的设定把这一句留在屏幕上,到期才清。
    private func scheduleHold() {
        holdTask?.cancel()
        holdGeneration += 1
        let gen = holdGeneration
        let style = styleStore.style
        let secs = style.holdSeconds(target: currentTarget, source: currentSource)
        let main = style.showTarget ? currentTarget : currentSource
        trace(String(format: "hold: 停留 %.2fs mode=%@ chars=%d",
                     secs, style.hold.mode.rawValue, main.count))
        holdTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
            guard let self, !Task.isCancelled, gen == self.holdGeneration else { return }
            self.trace("hold: 到期,清掉当前句")
            self.currentSource = ""
            self.currentTarget = ""
            self.previousSource = ""
            self.previousTarget = ""
            self.previousTargetIsProvisional = false
            self.currentSentenceID = nil
            self.previousSentenceID = nil
            self.shownSentenceID = nil
            self.currentSourceRevision = 0
            self.currentTargetRevision = 0
            self.previousSourceRevision = 0
            self.previousTargetRevision = 0
            self.targetIsProvisional = false
            self.currentCommitted = false
            self.fullShownAt = 0
        }
    }

    /// 停掉停留计时并清空屏幕。
    private func clearOnScreen() {
        holdTask?.cancel(); holdTask = nil
        holdGeneration += 1
        currentSource = ""
        currentTarget = ""
        previousSource = ""
        previousTarget = ""
        previousTargetIsProvisional = false
        currentSentenceID = nil
        previousSentenceID = nil
        shownSentenceID = nil
        currentSourceRevision = 0
        currentTargetRevision = 0
        previousSourceRevision = 0
        previousTargetRevision = 0
        targetIsProvisional = false
        fullShownAt = 0
        currentCommitted = false
        completionTries = 0
        lastCompletionAt = 0
    }

    // MARK: 过程验证（ProcessVerifier 接入；只在现有链路输出处加调用，不改原逻辑）

    enum ProcSegGate {
        case pass
        /// 碎句：暂不定稿、并到下一块再出
        case deferred
        /// 两句粘连：按标点拆开成多句分别入队
        case split([String])
    }

    /// 过程验证（识别）：返回修正后的文本；被丢弃返回 nil。`handle(.result)` 与探针共用。
    /// 关掉总开关（或探针挂起）时原样返回。
    func applyProcessRecognition(_ text: String) -> String? {
        guard processVerification.isActive else { return text }
        let verdict = ProcessVerifier.verifyRecognition(text, locale: sourceLocale)
        switch verdict.action {
        case .fixed(let why):
            if let out = verdict.output, !out.isEmpty, out != text {
                processVerification.record(stage: "识别", text: "\(why) → 已去掉重复尾段")
                trace("procverify: 识别 · \(why) → 已修正为「\(out.prefix(24))」")
                return out
            }
            return text
        case .reject(let why):
            processVerification.record(stage: "识别", text: "\(why) → 已丢弃这段")
            trace("procverify: 识别 · \(why) → 丢弃这段")
            return nil
        case .deferUntilNextBlock(let why):
            trace("procverify: 识别 · \(why)")
            return text
        case .ok:
            return text
        }
    }

    /// 过程验证（断句）闸门：`enqueueSettled` 与探针共用。关掉总开关（或探针挂起）时直接放行。
    func processSegGate(_ text: String) -> ProcSegGate {
        guard processVerification.isActive else { return .pass }
        let verdict = ProcessVerifier.verifySegmentation(text, hasTerminalPunct: ProcessVerifier.hasTerminalPunct(text))
        switch verdict.action {
        case .deferUntilNextBlock(let why):
            trace("procverify: 断句 · \(why) → 已并到下一句（暂不定稿）")
            processVerification.record(stage: "断句", text: "\(why) → 已并到下一句")
            return .deferred
        case .fixed(let why):
            if let out = verdict.output {
                let pieces = out.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
                if pieces.count >= 2 {
                    trace("procverify: 断句 · \(why) → 已按标点拆开成 \(pieces.count) 句")
                    processVerification.record(stage: "断句", text: "\(why) → 已按标点拆开成 \(pieces.count) 句")
                    return .split(pieces)
                }
            }
            return .pass
        case .ok, .reject:
            return .pass
        }
    }

    /// 过程验证（递进翻译）闸门：返回 nil = 草稿合格；否则返回拦截原因（该帧不上屏，保留上一帧 / 原文占位）。
    func processProgressiveGate(source: String, draft: String, sentenceID: Int?) -> String? {
        guard processVerification.isActive else { return nil }
        let verdict = ProcessVerifier.verifyProgressive(source: source, draft: draft, targetLocale: targetLocale)
        guard case .reject(let why) = verdict.action else { return nil }
        // 同一句同一原因只记一条「最近修正」
        let key = "\(sentenceID ?? currentSentenceID ?? -1)#\(why)"
        if procProgRejectLogged.count > 200 { procProgRejectLogged.removeAll() }
        if procProgRejectLogged.insert(key).inserted {
            trace("procverify: 递进翻译 · \(why) → 已压回、等定稿")
            processVerification.record(stage: "递进翻译", text: "\(why) → 已压回、等定稿")
        }
        return why
    }

    /// 过程验证（定稿翻译）：校验 → ① 重试一次（严格重译）→ ② 兜底机翻 → ③ 取最好的结果上屏 / 都不行保留原文并标「降级」。
    /// 调用方（`requestTranslation(final:)` / `finishTranslate`）在写 cues 与上屏前调用；关掉总开关时原样返回。
    /// `retranslate` / `fallback` 只给探针注入桩用，正常链路走 `engine.translate` / `engine.machineFallback`。
    /// 返回 `flagged`：第一层规则是否曾不通过 / 被修过（给第二层 Transformer 复核做触发依据，2026-12-28）。
    func processVerifiedFinal(source: String, translation: String, elapsed: Double,
                              countChecked: Bool = true,
                              retranslate: ((String) async -> (String, Double)?)? = nil,
                              fallback: ((String) async -> String?)? = nil) async -> (text: String, elapsed: Double, flagged: Bool) {
        guard processVerification.isActive else { return (translation, elapsed, false) }
        if countChecked { processVerification.countChecked() }
        let src = source.trimmingCharacters(in: .whitespacesAndNewlines)
        var best = translation
        let verdict = ProcessVerifier.verifyFinalTranslation(source: src, translation: translation, targetLocale: targetLocale)
        let problem: String
        switch verdict.action {
        case .ok:
            return (translation, elapsed, false)
        case .fixed(let s), .reject(let s), .deferUntilNextBlock(let s):
            problem = s
        }
        // 只有「重复」这类能原样改好的（带 output）直接采用
        if case .fixed = verdict.action, let out = verdict.output, !out.isEmpty {
            processVerification.record(stage: "定稿翻译", text: "\(problem) → 已当场修正")
            trace("procverify: 定稿翻译 · \(problem) → 已当场修正")
            return (out, elapsed, true)
        }
        trace("procverify: 定稿翻译 · \(problem) → 开始修正")
        var spent = elapsed

        // ① 重试（严格重译）
        let retry: (String, Double)?
        if let retranslate {
            retry = await retranslate(src)
        } else {
            retry = try? await engine.translate(src)
        }
        if let (r, e) = retry, !r.isEmpty, Self.normalizedForCompare(r) != Self.normalizedForCompare(src) {
            spent += e
            if ProcessVerifier.verifyFinalTranslation(source: src, translation: r, targetLocale: targetLocale).isOK {
                processVerification.record(stage: "定稿翻译", text: "\(problem) → 已重译补全")
                trace("procverify: 定稿翻译 · \(problem) → 已重译补全")
                return (r, spent, true)
            }
            best = r
        }

        // ② 兜底机翻（不经过 Transformer / 校验重试链）
        let fb: String?
        if let fallback {
            fb = await fallback(src)
        } else {
            fb = await engine.machineFallback(src, timeout: 0.9).map { $0.0 }
        }
        if let f = fb, !f.isEmpty, Self.normalizedForCompare(f) != Self.normalizedForCompare(src) {
            if ProcessVerifier.verifyFinalTranslation(source: src, translation: f, targetLocale: targetLocale).isOK {
                processVerification.record(stage: "定稿翻译", text: "\(problem) → 已用兜底机翻补全")
                trace("procverify: 定稿翻译 · \(problem) → 已用兜底机翻补全")
                return (f, spent, true)
            }
            if best.isEmpty || Self.normalizedForCompare(best) == Self.normalizedForCompare(src) { best = f }
        }

        // ③ 取校验后最好的结果；都不行保留原文并标「降级」（绝不空白 / 静默失败）
        if !best.isEmpty, Self.normalizedForCompare(best) != Self.normalizedForCompare(src) {
            processVerification.record(stage: "定稿翻译", text: "\(problem) → 仍不达标，取当前最好结果上屏")
            trace("procverify: 定稿翻译 · \(problem) → 取当前最好结果上屏")
            return (best, spent, true)
        }
        processVerification.record(stage: "定稿翻译", text: "\(problem) → 无法修正，保留原文并标「降级」")
        trace("procverify: 定稿翻译 · \(problem) → 无法修正，保留原文并标「降级」")
        // 返回原文（调用方据此判为不可用 → 队列走「原文上屏 + 降级」路径，绝不空白）
        return (translation.isEmpty ? src : translation, spent, true)
    }

    // MARK: 过程验证第二层：Transformer 复核（2026-12-28）

    /// 装配复核器依赖闭包：全部弱引用 self、只读现有状态，不改原状态机 / 默认值。
    func installProcessReviewerWiring() {
        processReviewer.canRun = { [weak self] in self?.reviewAllowedNow ?? false }
        processReviewer.isTranslatorBusy = { [weak self] in self?.engine.isTranslating ?? false }
        processReviewer.modelIsSmall = { [weak self] in (self?.mtTransformerModel ?? .qwen3_0_8b) == .qwen3_0_8b }
        processReviewer.currentTargetLocale = { [weak self] in self?.targetLocale ?? "zh-Hans" }
        processReviewer.invoke = { [weak self] source, translation in
            guard let self else { throw LocalLLMTranslator.ReviewError.notReady("engine 已释放") }
            return try await self.engine.reviewTranslation(source: source, translation: translation)
        }
        processReviewer.onPass = { [weak self] req, ms in
            guard let self else { return }
            self.processVerification.countReviewed()
            let id = req.sentenceID.map { String($0) } ?? "-"
            self.trace("procverify: Transformer 复核 · 通过 #\(id)（\(Int(ms.rounded()))ms）")
        }
        processReviewer.onAdopt = { [weak self] req, fixed, ms in
            guard let self else { return }
            self.processVerification.countReviewed()
            self.processVerification.countAdopted()
            let res = self.adoptReviewedTranslation(source: req.source, translation: req.translation,
                                                    fixed: fixed, sentenceID: req.sentenceID, revision: req.revision)
            let id = req.sentenceID.map { String($0) } ?? "-"
            let note = "定稿译文经复核已修正（\(req.translation.count)→\(fixed.count) 字）→ 已原位换字"
            self.processVerification.record(stage: "Transformer 复核", text: note)
            var line = "procverify: Transformer 复核 · 已采纳修正 #\(id)（\(req.translation.count)→\(fixed.count) 字，\(Int(ms.rounded()))ms）"
            if !res.screen && !res.history { line += "（该句已不在屏幕 / 历史）" }
            self.trace(line)
        }
        processReviewer.onReject = { [weak self] req, reason in
            guard let self else { return }
            self.processVerification.countReviewed()
            let note = "复核给出的修改未通过校验（\(reason)）→ 已忽略，不改屏"
            self.processVerification.record(stage: "Transformer 复核", text: note)
            let id = req.sentenceID.map { String($0) } ?? "-"
            self.trace("procverify: Transformer 复核 · 修正未采纳 #\(id)（\(reason)）")
        }
        processReviewer.onGiveUp = { [weak self] _, reason in
            self?.trace("procverify: Transformer 复核 · 跳过（\(reason)）")
        }
        // 翻译永远优先：翻译真要打 llama-server 前触发钩子 → 取消在途复核（让出单槽）
        engine.setTranslationStartHook { [weak self] in
            Task { @MainActor in self?.processReviewer.cancelActive(reason: "翻译请求开始") }
        }
    }

    /// 第二层「Transformer 复核」当前是否放行：
    /// 总开关 + 二级开关（processReviewEnabled）+ 非模拟延迟 + 当前翻译走 Transformer 通道。
    var reviewAllowedNow: Bool {
        processVerification.isActive
            && processVerification.isReviewActive
            && LocalLLMTranslator.simulatedLatencyMs <= 0
            && engine.transformerRouteActive
    }

    /// 定稿译文出来后按触发规则排一次旁路复核（只排队，不阻塞、不改本次返回；2026-12-28）。
    /// 触发规则见 `ProcessReviewer.shouldReview`；去重键 "句号#版本"（无句号不去重）。
    func scheduleTranslationReview(source: String, translation: String, sentenceID: Int?,
                                  revision: Int?, ruleFlagged: Bool) {
        guard reviewAllowedNow else { return }
        let src = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let tgt = translation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !src.isEmpty, !tgt.isEmpty,
              Self.normalizedForCompare(src) != Self.normalizedForCompare(tgt) else { return }
        if let sid = sentenceID {
            let key = "\(sid)#\(revision ?? -1)"
            if reviewScheduledKeys.contains(key) { return }
            if reviewScheduledKeys.count > 256 { reviewScheduledKeys.removeAll() }
            reviewScheduledKeys.insert(key)
        }
        reviewIndexCounter += 1
        let req = ProcessReviewer.Request(source: src, translation: tgt, sentenceID: sentenceID,
                                          revision: revision, ruleFlagged: ruleFlagged,
                                          index: reviewIndexCounter)
        processReviewer.consider(req)
    }

    /// 采纳复核修正：把修正译文原位换到「当前句 / 上一句 / 历史」里的同一句（2026-12-28）。
    /// 不改 hold / 停留 / 淡入淡出等任何计时，不弹提示；返回是否命中屏幕句 / 历史列表。
    @discardableResult
    func adoptReviewedTranslation(source: String, translation: String, fixed: String,
                                  sentenceID: Int?, revision: Int?) -> (screen: Bool, history: Bool) {
        let rev = revision ?? 0
        var screen = false
        let sameAsCurrent = sentenceID.map { $0 == currentSentenceID }
            ?? Self.matchesSameCue(source, currentSource)
        if sameAsCurrent, rev >= currentSourceRevision {
            currentTarget = fixed
            targetIsProvisional = false
            currentTargetRevision = max(currentTargetRevision, rev)
            screen = true
        } else {
            let sameAsPrevious = sentenceID.map { $0 == previousSentenceID }
                ?? Self.matchesSameCue(source, previousSource)
            if sameAsPrevious, rev >= previousSourceRevision {
                previousTarget = fixed
                previousTargetIsProvisional = false
                previousTargetRevision = max(previousTargetRevision, rev)
                screen = true
            }
        }
        var history = false
        if let sid = sentenceID {
            for idx in cues.indices where cues[idx].sentenceID == sid {
                if cues[idx].target != fixed {
                    updateCueTarget(idx, fixed)
                    cues[idx].revision = max(cues[idx].revision, rev)
                }
                history = true
            }
        } else if let idx = cues.lastIndex(where: { Self.matchesSameCue(source, $0.source) }) {
            if cues[idx].target != fixed { updateCueTarget(idx, fixed) }
            history = true
        }
        return (screen, history)
    }

    // MARK: Transformer 复核探针辅助（RTCAP_REVIEWPROBE 专用；不影响正常流程）

    func reviewProbeResetIndex() { reviewIndexCounter = 0 }

    func reviewProbeSetCurrent(source: String, translation: String, sentenceID: Int, revision: Int) {
        currentSource = source
        currentTarget = translation
        currentSentenceID = sentenceID
        currentSourceRevision = revision
        currentTargetRevision = revision
        targetIsProvisional = false
    }

    func reviewProbeClear() {
        currentSource = ""
        currentTarget = ""
        currentSentenceID = nil
        currentSourceRevision = 0
        currentTargetRevision = 0
        targetIsProvisional = false
        previousSource = ""
        previousTarget = ""
        previousSentenceID = nil
        previousSourceRevision = 0
        previousTargetRevision = 0
        previousTargetIsProvisional = false
        cues = []
        reviewScheduledKeys = []
    }

    func reviewProbeAppendCue(source: String, target: String, sentenceID: Int, revision: Int) {
        cues.append(Cue(source: source, target: target, isFinal: true, sentenceID: sentenceID, revision: revision))
    }

    func reviewProbeCueTarget(sentenceID: Int) -> String? {
        cues.first(where: { $0.sentenceID == sentenceID })?.target
    }

    func reviewProbeDropCue(sentenceID: Int) {
        cues.removeAll { $0.sentenceID == sentenceID }
    }

    // MARK: 事件处理

    private func handle(_ event: ASREvent) {
        switch event {
        case .log(let msg):
            modelNote = msg
            trace("asr: \(msg)")
            if msg.contains("下载") { status = "正在下载语音模型…" }

        case .failure(let msg):
            // 以前只写界面不写日志,采集起不来时日志里完全看不到原因
            trace("asr: 失败 \(msg)")
            errorText = msg

        case .result(let t):
            let rawText = t.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawText.isEmpty else { return }
            lastResultAt = now()
            // 过程验证（识别）：去重复尾段 / 丢弃空乱码与语言不符的段（关掉开关直接原样放行）
            guard let verifiedRecognition = applyProcessRecognition(rawText) else { return }
            var text = verifiedRecognition

            // 定稿后这一句还留在屏幕上;此时再来结果,说明是下一句 —— 先把它顶上去。
            // 用前缀判断排除「同一句继续增长」:定稿后偶尔还会补一小段尾音。
            // 2026-12-27：0.5s 小块下识别器会改写当前句（不只是前缀延续）→ 用独立模块的融合判据
            let sameSentence = currentSource.count > 6
                && ASRSentenceFusion.continues(current: currentSource, incoming: text)
            // 换行就顶上去 —— 判据不能挂 `currentCommitted`:真实音频几乎不给 isSettled,
            // 那个标志长期是 false,于是"上一句"永远不出现(用户看到的"不排行")。
            // 现在的判据是"上一行有内容、且新行不是它的延长、也不是近似重复"。
            let startsNewLine = !currentSource.isEmpty && !sameSentence
                && !isNearDuplicate(text, currentSource)
            if startsNewLine, currentCommitted || currentSource.count > 6 {
                pushCurrentUp()
            } else if !currentCommitted && currentSource.count > 6
                        && text.count < currentSource.count - 2 {
                // 文本明显变短 = 识别器换到了下一句。
                // 若是同一句的另一次识别,不入队;否则把上一句交给队列(定稿 + 完整译文)。
                if isNearDuplicate(text, currentSource)
                    || ASRSentenceFusion.continues(current: currentSource, incoming: text) {
                    trace("asr: 变短但仍是同一句,不提交")
                } else {
                    // 换句路径同样要补翻:真实美剧里绝大多数句子是"文本变短"结束的,
                    // 不走静音断句。之前这条路径没有补翻 → 历史里全是英文原文
                    // (实测 4 分钟 41 条,34 条英文)。
                    let finished = currentSource.trimmingCharacters(in: .whitespacesAndNewlines)
                    let finishedID = currentSentenceID
                    let finishedRevision = currentSourceRevision
                    commitCurrent(final: false)
                    if !finished.isEmpty {
                        finishTranslate(finished, sentenceID: finishedID,
                                        revision: finishedRevision)
                    }
                }
            }

            if currentSource.isEmpty {
                cueStartedAt = now()
                fullShownAt = 0   // 新句开始：还没有「完整文字上屏」
                progressiveRecorded = false
                endpointWaitLogged = false
                endpointLongLogged = false
            }
            if currentSentenceID == nil {
                currentSentenceID = nextSentenceID
                nextSentenceID += 1
                currentSourceRevision = 0
                currentTargetRevision = 0
                completionTries = 0   // 每句最多补翻 1 次（2026-12-27 P1）
            }
            if text != currentSource {
                currentSourceRevision += 1
                // 2026-12-27：不再用「文本不是前缀延续」当换句信号来重置 completionTries ——
                // 0.5s 块会把同一句改写（Welcome. → Welcome to today's…）成非前缀延续，一重置就会对同一句再补翻一次。
                // 现在「每句最多补翻 1 次」只在换句点重置：新句号分配（上面 currentSentenceID == nil 分支）与 clearOnScreen。
                // 同一句在变长(ASR 逐步吐字):**不要清空译文**。
                // 之前的做法是每次都清空再等新译文,观感就是"中文字闪一下消失、再冒出来"。
                // 保留旧译文,等新译文回来直接覆盖,视觉上是连续生长。
                // 2026-12-27（字更新闪烁修复）：0.5s 流式块会把同一句改写（Today is December 2. → twenty-seventh.），
                // 不是前缀延续但仍是同一句 —— 用与开头 sameSentence 同一个融合判据，避免误走「新句占位」分支
                // 把已有译文退回成原文灰字（闪一下）。
                let sameLine = text.hasPrefix(currentSource) || currentSource.hasPrefix(text)
                    || ASRSentenceFusion.continues(current: currentSource, incoming: text)
                if sameLine, !currentTarget.isEmpty {
                    if targetIsProvisional,
                       Self.normalizedForCompare(currentTarget)
                            == Self.normalizedForCompare(currentSource) {
                        currentTarget = text
                        trace("渐进: 更新翻译等待占位原文")
                    } else {
                        trace("渐进: 同句增长,保留已有译文(不清空)")
                    }
                } else if let cached = cachedTranslation(for: text) {
                    currentTarget = cached
                    targetIsProvisional = true
                    if !progressiveRecorded {
                        progressiveRecorded = true
                        progressiveLatencyMs = max(0, now() - cueStartedAt) * 1000
                    }
                    // 这句可能已经因为上移进了历史(记的是英文原文),顺手补上译文。
                backfillHistory(text: text, target: cached, sentenceID: currentSentenceID,
                                revision: currentSourceRevision)
                } else {
                    // 目标语单行模式也不能在翻译等待期间空白。
                    // 用淡化原文占位;双语模式会归一化去重,避免重复显示两行原文。
                    currentTarget = text
                    targetIsProvisional = true
                }
            }
            currentSource = text
            currentAsrMs = max(0, now() - audioOffset - t.rangeEnd) * 1000

            if t.isSettled {
                if isRepeatedSettled(text, rangeEnd: t.rangeEnd) {
                    trace("asr: 同一段音频重复定稿,忽略(rangeEnd=\(String(format: "%.2f", t.rangeEnd)))")
                    return
                }
                // 同一段音频的两种识别(差一两个字):也在这里挡。
                // 关键是"音频没前进"这个前提 —— 相邻两句即使很像,rangeEnd 一定不同,
                // 不会被误并。之前按 8 秒墙钟合并,把真句子也并掉了(记录变少)。
                if abs(t.rangeEnd - lastSettledRangeEnd) < 0.05,
                   isNearDuplicate(text, lastSettledText) {
                    trace("asr: 同段音频近似重复,忽略")
                    return
                }
                lastSettledText = text
                lastSettledRangeEnd = t.rangeEnd
                // 定稿不再直接发翻译:先入队,由队列决定何时上屏。
                enqueueSettled(text)
            } else {
                let arrival = now()
                // 渐进翻译:片段一长就翻,不等整句。
                // 8 字/0.9 秒太稀,长句看上去是"半句才出一次译";4 字/0.55 秒更贴脸,
                // 代价是请求变多(端上翻译 ~100ms,可接受)。
                let grew = text.count - lastTranslated.count >= 4
                let waited = now() - lastFire >= 0.55
                // 短句(不到 24 字)往往在节流生效前就说完了 —— 屏幕上只来得及显示原文。
                // 对它们不走节流,一出现就翻,任何题材的短对白都受益。
                let isShort = text.count <= 24
                if !busy && text != lastTranslated && (grew || waited || isShort) {
                    requestTranslation(text, arrival: arrival, audioEnd: t.rangeEnd,
                                       final: false, sentenceID: currentSentenceID,
                                       revision: currentSourceRevision)
                }
                maybeCompleteOnScreen()
            }
        }
    }

    private func requestTranslation(_ text: String, arrival: Double, audioEnd: Double,
                                    final: Bool, sentenceID: Int? = nil,
                                    revision: Int? = nil) {
        if !final { busy = true }
        lastFire = now()
        lastTranslated = text

        Task {
            defer { if !final { busy = false } }
            do {
                var (translated, elapsed) = try await engine.translate(text)
                var reviewFlagged = false
                // 过程验证：定稿 → 校验+修正（重试/兜底/降级）；递进 → 不合格草稿压回等定稿
                if final {
                    let v = await processVerifiedFinal(source: text, translation: translated, elapsed: elapsed)
                    translated = v.text; elapsed = v.elapsed; reviewFlagged = v.flagged
                } else if let _ = processProgressiveGate(source: text, draft: translated, sentenceID: sentenceID) {
                    translated = ""
                }
                currentMtMs = elapsed * 1000
                // 定稿的译文按 id 回填到队列,不再直接写全局 currentTarget ——
                // 迟到的译文一旦写全局,就会落到"当前是别的句子"的身上。
                if final, let id = sentenceID {
                    let usable = !translated.isEmpty
                        && Self.normalizedForCompare(translated) != Self.normalizedForCompare(text)
                    // 过程验证第二层：Transformer 复核（旁路异步，只排程、不改本次返回）
                    if usable {
                        scheduleTranslationReview(source: text, translation: translated, sentenceID: id,
                                                  revision: revision, ruleFlagged: reviewFlagged)
                    }
                    completePending(id: id, target: usable ? translated : "",
                                    revision: revision)
                    return
                }
                // 实时行的译文:返回时 currentSource 可能已经换成下一句了。
                // 无条件写 currentTarget 就会"上一句的译文配这一句的原文"(实测错位一句)。
                // 宁可丢弃这次的预览,也不要错配 —— 定稿走队列,一定有完整译文。
                // 渐进翻译的关键:译文对应的是"当前行的一个前缀"也算命中 ——
                // ASR 还在长,等它完全相等就永远等不到,字幕就会卡在半句。
                let belongsToLiveLine = sentenceID.map { $0 == currentSentenceID }
                    ?? (!currentSource.isEmpty && (text == currentSource
                        || currentSource.hasPrefix(text)
                        || text.hasPrefix(currentSource)))
                let belongsToPreviousLine = sentenceID.map { $0 == previousSentenceID }
                    ?? (!previousSource.isEmpty && (text == previousSource
                        || previousSource.hasPrefix(text)
                        || text.hasPrefix(previousSource)))
                // 不管这份译文属于当前行还是已经被顶掉的旧句,都先试着回填历史:
                // backfillHistory 内部按"精确 → 前缀 → 近似"匹配,不会误伤别的句子。
                // 只在 belongsToLiveLine 里回填,会让旧句永远停留在英文原文。
                backfillHistory(text: text, target: translated, sentenceID: sentenceID,
                                revision: revision)

                let isUsableTranslation = !translated.isEmpty
                    && Self.normalizedForCompare(translated) != Self.normalizedForCompare(text)

                if belongsToLiveLine {
                    // 片段还没说完时,本地引擎常常原样返回英文。那不是译文,
                    // 画出来会让浮层出现"两行英文 + 灰色"(看起来就是没翻译)。
                    // 这种情况保持原样,等完整句的译文到了再上中文。
                    //
                    // 另外:一旦这句已经有"完整译文"(补翻/定稿,provisional=false),
                    // 更短的渐进结果不许覆盖它 —— 否则屏幕会被打回半句,再触发补翻,
                    // 形成"补翻→被覆盖→再补翻"的循环(实测 20+ 次)。
                    let isNewerRevision = revision.map { $0 > currentTargetRevision } ?? true
                    // 2026-12-27（字更新闪烁修复）：
                    // ① 只有「屏上还是占位」（空 / 等于原文）时，预览译文才标成灰色（targetIsProvisional = true）。
                    //    已经补翻/定稿成完整白字后，后到的预览不许把它打回灰色（实测白→灰→白闪一下）。
                    // ② 「不许变短」只对真正的译文生效（占位可以随时被替换）——去掉按 provisional 的判断。
                    let wasPlaceholder = currentTarget.isEmpty
                        || Self.normalizedForCompare(currentTarget) == Self.normalizedForCompare(currentSource)
                    let wouldShrink = !currentTarget.isEmpty && !wasPlaceholder
                        && translated.count < currentTarget.count
                    if isUsableTranslation, isNewerRevision, !wouldShrink {
                        currentTarget = translated
                        currentTargetRevision = revision ?? currentSourceRevision
                        if wasPlaceholder {
                            targetIsProvisional = true
                            if !progressiveRecorded {
                                progressiveRecorded = true
                                progressiveLatencyMs = max(0, now() - cueStartedAt) * 1000
                            }
                        }
                        if !targetIsProvisional { fullShownAt = now() }
                    } else if isUsableTranslation, !isNewerRevision {
                        trace("渐进: 丢弃旧版本译文 rev=\(revision ?? -1) 当前=\(currentTargetRevision)")
                    }
                    trace("渐进: 应用预览译文(\(translated.count) 字, 行 \(currentSource.count) 字)")
                } else if belongsToPreviousLine {
                    // 译文返回时原句可能刚被新句顶到上一行。
                    // 直接只写缓存会造成「记录已翻译、屏幕仍是原文」；此处更新上一行，
                    // 并避免较短的渐进译文覆盖已经到达的完整译文。
                    let isNewerRevision = revision.map { $0 > previousTargetRevision } ?? true
                    let wouldShrink = !previousTarget.isEmpty
                        && previousTarget != previousSource
                        && translated.count < previousTarget.count
                    if isUsableTranslation, isNewerRevision, !wouldShrink {
                        previousTarget = translated
                        previousTargetRevision = revision ?? previousSourceRevision
                        previousTargetIsProvisional = true
                        trace("渐进: 迟到译文补到上一句(\(translated.count) 字)")
                    } else if isUsableTranslation, !isNewerRevision {
                        trace("渐进: 丢弃上一句旧版本译文 rev=\(revision ?? -1) 当前=\(previousTargetRevision)")
                    }
                    if isUsableTranslation {
                        previewCache[text] = translated
                        if previewCache.count > 8 {
                            previewCache.removeValue(forKey: previewCache.keys.first!)
                        }
                    }
                } else if isUsableTranslation {
                    // 这句已经被下一行顶掉了:缓存起来,它再回来时直接命中。
                    // 以前这里是丢弃 —— 三阶字幕的第二阶因此断掉(永远只有原文和定稿)。
                    previewCache[text] = translated
                    if previewCache.count > 8 { previewCache.removeValue(forKey: previewCache.keys.first!) }
                    trace("translate: 预览译文先缓存(\(text.count) 字)")
                    return
                }
                if final {
                    // 定稿不撤屏:留在原处等「字幕停留」到期,或等下一句把它顶上去。
                    commitCurrent(final: true, leaveOnScreen: true)
                } else {
                    // 字幕已经往前推了一段,声音就跟到这一段。
                    // 不能等定稿 —— 定稿要等静音判据,那正是停顿的来源。
                    speakIncrementally()
                }
            } catch {
                // 不再静默。网络抖动很常见,记一次日志即可,不要把每句都弹成错误。
                let desc = "\(error)"
                trace("translate error: \(desc)")
                engine.noteBackend("重试中")
                if errorText == nil {
                    errorText = "翻译失败:\(desc)"
                }
            }
        }
    }

    private func commitCurrent(final: Bool, announce: Bool = true, leaveOnScreen: Bool = false,
                               recordHistory: Bool = true,
                               performScreenTransition: Bool = true) {
        let showIDSnapshot = currentSentenceID ?? shownSentenceID
        let targetWasProvisional = targetIsProvisional
        let src = currentSource.trimmingCharacters(in: .whitespacesAndNewlines)
        var raw = currentTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        // 投机译文只覆盖句子的前半段("Makes me want to pee." → "让我")。
        // 它留在屏幕上是"渐进",写进历史就是"截断"。历史只收完整句译文:
        // 交给句子结束时的补翻,回来再回填(backfillHistory 会把空 target 补上)。
        var translatedSuppressed = false
        // 只有"明显截断"才丢:中文通常是原文的 1/2~1/3,低于 1/4 才可能是半句。
        // 之前按"是不是投机译文"一刀切,补翻没回来时历史会一片空白 —— 那比截断更糟。
        let looksTruncated = !raw.isEmpty && src.count >= 12
            && Double(raw.count) < Double(src.count) * 0.25
        var keptScreenTranslation = false
        if looksTruncated {
            raw = ""
            translatedSuppressed = true
            // 2026-12-27（占位回退修复，E2E 实测抓到）：屏上已经是完整白字译文时（targetIsProvisional=false），
            // 不能因为「历史只收完整句译文」就把屏幕退回原文占位 —— 那就是「tgt=源文字数 且 src=0」
            // 的一行英文闪回帧（实测 9 字中文译文 → 47 字英文占位 1 帧，再跳下一句）。
            // 历史照旧不收截断译文（dst 为空 → 等补翻回填），只是屏幕保留原来那句译文。
            if targetWasProvisional || currentTarget.isEmpty {
                currentTarget = src
            } else {
                keptScreenTranslation = true
            }
            trace("cue: 译文疑似截断(\(raw.count)/\(currentTarget.count)),等补翻")
        }
        // 端侧翻译对「Cool.」「Hey, pal.」这种碎片会给出空串或纯标点。
        // 一条只有「。」的字幕比显示原文还糟 —— 空译文一律退回原文,
        // 同时也不送去朗读(念一个句号没有任何信息)。
        var dst = raw.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) ? raw : ""
        // 译文与原文一模一样 = 这次翻译没生效(本地模型偶发直接回原文)。
        // 此时不要把英文原文当译文画第二行 —— 双语下会变成两行相同的英文,
        // 看起来像"翻译坏了",实际是"没翻译"。留空,只显示原文那一行。
        if !dst.isEmpty,
           Self.normalizedForCompare(dst) == Self.normalizedForCompare(src) {
            dst = ""
        }
        guard !src.isEmpty else { return }
        // 同一句在时间窗内重复定稿（最近 3 条里任意一条都算，2026-12-27 P0）:直接丢弃。
        // 这不是"去重优化",而是打断/改写场景下的正确性 —— 不挡的话历史记录会无限增长
        // (A→B→A 时 B 夹在中间,只比对上一条就会把 A 再落一遍),
        // 朗读也会跟着重复念,而用户其实只听到了一句。
        if isRecentCommitted(src) {
            // 同一句又提交一次。别急着丢:partial 阶段的译文往往被截断
            // ("You used my toothbrush." → "你用了我的"),定稿时才是完整译文。
            // 译文更完整就更新那条,否则丢弃。
            if let idx = cues.lastIndex(where: { $0.source == src }), !dst.isEmpty,
               cues[idx].target == cues[idx].source || dst.count > cues[idx].target.count {
                // 上一条若退回成了原文(target == source),任何译文都比它好 ——
                // 不能用"更长"判断:中文通常比英文短,永远换不上去。
                updateCueTarget(idx, dst)   // 内存 + 磁盘同步改，磁盘不留原文占位
                if currentSource == src { currentTarget = dst }
                trace("cue: 重复定稿但有了译文(\(dst.count) 字),更新上一条")
            } else {
                trace("cue: 跳过重复定稿(\(src.count) 字,距上次 \(Int((now() - lastCommittedAt) * 1000))ms)")
            }
            return
        }
        targetIsProvisional = dst.isEmpty || targetWasProvisional || !final
        // 屏上保留了完整白字译文（截断分支没把屏幕打回原文占位）→ 保持白字，不闪回灰/原文
        if keptScreenTranslation && final { targetIsProvisional = false }
        if !targetIsProvisional { fullShownAt = now() }
        trace("cue: 提交 src=[\(String(src.prefix(8)))] raw=[\(String(raw.prefix(8)))] dst=[\(String(dst.prefix(8)))] suppressed=\(translatedSuppressed) prov=\(targetIsProvisional)")
        // 投机被压制的条目不要退回原文:那会把英文当译文写进历史。
        // 截断被压制时退回原文(完整),不要留空 —— 空白条目比英文更难看。
        // 补翻回来后 backfillHistory 会把这条换成中文。
        let shown = dst.isEmpty ? src : dst
        if dst.isEmpty && !raw.isEmpty { trace("cue: 译文无内容(\(raw)),退回原文") }
        trace("cue: \(src.prefix(28)) => \(shown.prefix(28)) | asr=\(Int(currentAsrMs))ms mt=\(Int(currentMtMs))ms")
        // P2 #6（2026-12-27）：0.5s 块会把一句话切成「短句 + 它的续写」两条
        // （Hello everyone. → Welcome. → Welcome to today's technology news.）。
        // 上一条是同一句的短片段（同一句号，或上一条是这句的前缀/续写，且都在判重时间窗内）→
        // 用这句把上一条整行替换掉，不新开一条。
        var mergedIntoPrevious = false
        if recordHistory, let lastIdx = cues.indices.last,
           let lastRec = recentCommits.last,
           now() - lastRec.at < Self.duplicateWindow {
            let sameSentenceID = showIDSnapshot != nil && cues[lastIdx].sentenceID == showIDSnapshot
            if sameSentenceID || isShortPrefixRewrite(previous: lastRec.source, incoming: src) {
                let old = cues[lastIdx]
                cues[lastIdx].source = src
                cues[lastIdx].target = shown
                cues[lastIdx].isFinal = final
                cues[lastIdx].asrMs = currentAsrMs
                cues[lastIdx].mtMs = currentMtMs
                cues[lastIdx].sentenceID = showIDSnapshot ?? old.sentenceID
                cues[lastIdx].revision = currentSourceRevision
                if let row = old.logRow {
                    SubtitleLog.shared.replaceRow(row: row, source: src, target: shown)
                }
                mergedIntoPrevious = true
                trace("cue: 短句改写合并,替换上一条 [\(String(old.source.prefix(12)))] → [\(String(src.prefix(16)))]")
            }
        }
        if recordHistory && !mergedIntoPrevious {
            // 历史只由"定稿"写入。partial 只是预览,写进去会有两个后果:
            // ① 那时译文往往还没回,提交的是退回的英文原文;
            // ② 它带着上一句的 id,定稿译文回来时按 id 找不到它,只能丢弃。
            // 全量流水实时落盘（append 返回行号，Cue 记住它，P0）；内存只留最近 maxCuesInMemory 条。
            let row = SubtitleLog.shared.append(source: src, target: shown)
            cues.append(Cue(
                source: src,
                target: shown,
                isFinal: final,
                asrMs: currentAsrMs,
                mtMs: currentMtMs,
                sentenceID: showIDSnapshot,
                revision: currentSourceRevision,
                logRow: row))
        }
        // 只有真正写历史时才更新判重基准（noteCommitted 同时写 lastCommittedSource / lastCommittedAt 与最近 3 条）。
        // 否则 commitCurrent(recordHistory:false) 会把基准推到当前句,
        // 随后异步落库的同一条就被当成"重复"丢掉 —— 实测 25 次落库全被挡。
        noteCommitted(src)
        if cues.count > Self.maxCuesInMemory { cues.removeFirst(cues.count - Self.maxCuesInMemory) }
        // 定稿时只补念「还没念过的尾巴」。
        // 这一句的大半在 partial 阶段已经跟着字幕念出去了,
        // 再从头念一遍会让观众听两遍同一句话。
        if announce, !dst.isEmpty {
            let tail = unspokenTail(of: dst)
            if !tail.isEmpty {
                speech.append(tail, targetLocale: targetLocale)
                lastSpeakAt = now()
            }
            trace("speech=: 定稿补念 \(tail.count) 字(整句 \(dst.count),已念 \(spokenText.count))")
        }
        spokenText = ""
        lastTranslated = ""
        // 计时起点必须跟着换句一起重置。「文本变短 = 换到下一句」那条路径
        // 会在同一个函数里紧接着填入新句,不会走 currentSource.isEmpty 分支,
        // 于是新句继承了旧句的计时 —— 刚开口就被判「超时」切断。
        cueStartedAt = now()

        if leaveOnScreen {
            // 定稿了,但先别撤:用户还没看完这一句。
            // 撤的时机交给「字幕停留」—— 固定秒数或按句长自动算。
            currentCommitted = true
            scheduleHold()
        } else if performScreenTransition {
            // 换句或停止:这句已经结束。只有「保留上一句」开着才让它留在上面一行,
            // 关掉时 pushCurrentUp 会直接清屏(老行为)。
            pushCurrentUp()
        }
    }

    // MARK: 边说边念

    /// 首个片段要够长才开口,否则会把「我们」这样的半截词单独念一句。
    private static let speakFirstChars = 6
    /// 后续追加片段的最小长度。太小会把一句话念成一顿一顿的碎词。
    private static let speakChunkChars = 6
    /// 两次追加之间的最小间隔,避免 partial 密集时把队列塞成碎片。
    private static let speakMinGap = 0.45

    /// 译文每往前推一段,就把新增部分接进朗读队列。
    ///
    /// 这是「停顿太久」的根因修复:朗读时机不再由断句判据决定,
    /// 而是由字幕本身决定 —— 字幕显示到哪,声音就念到哪。
    private func speakIncrementally() {
        guard speech.enabled else { return }
        let t = currentTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }

        if !spokenText.isEmpty && !t.hasPrefix(spokenText) {
            // 译文被改写:前面已经念出去的话收不回来。
            // 按公共前缀回退等于把中间一段重念一遍,观众会听到明显的重复,
            // 所以一律不回退 —— 直接从已念长度往后接,宁可漏掉被改写的几个字。
            if t.count <= spokenText.count {
                // 新文本比已念的还短,没法接。给两秒等它长回来;
                // 超时说明这句确实缩了,以新文本为准重新开始。
                guard now() - lastSpeakAt > 2.0 else { return }
                trace("speech: 译文缩短到 \(t.count) 字(已念 \(spokenText.count)),重开")
                spokenText = t
                return
            }
            trace("speech: 译文改写,从已念的 \(spokenText.count) 字处直接续读")
        }

        let rest = String(t.dropFirst(spokenText.count))
        let need = spokenText.isEmpty ? Self.speakFirstChars : Self.speakChunkChars
        guard rest.count >= need else { return }
        guard now() - lastSpeakAt >= Self.speakMinGap else { return }

        speech.append(rest, targetLocale: targetLocale)
        spokenText = t
        lastSpeakAt = now()
        trace("speech+: 接念 \(rest.count) 字,已念 \(spokenText.count)/\(t.count)")
    }

    /// 这句里还没念过的部分。
    private func unspokenTail(of dst: String) -> String {
        guard !spokenText.isEmpty else { return dst }
        if dst.hasPrefix(spokenText) {
            return String(dst.dropFirst(spokenText.count))
        }
        // 中段被改写过:重念只会让观众听到重复,从已念长度接着念。
        guard dst.count > spokenText.count else { return "" }
        return String(dst.dropFirst(spokenText.count))
    }
}


// MARK: - 验证页用的只读快照（2026-12-27 新增，不改原有逻辑）

/// 「断句与端点」那一步要核对的判据与阈值（只读快照）。
struct VerifyEndpointSnapshot {
    let punctuationSplits: Bool        // 句号/感叹号结尾 → 算句末
    let plainTextNotEnded: Bool        // 普通文本 → 不算句末
    let fusionContinues: Bool          // 同一句的续写 → 判为同一句
    let fusionSeparate: Bool           // 另一句 → 判为不同句
    let endpointSilence: Double        // 普通停顿多少秒断句
    let endpointSentenceSilence: Double // 句末阈值（按当前识别块长动态算）
    let maxCueAge: Double              // 单句最长寿命（秒）
}

extension AppModel {
    /// 验证页用：当前运行模式 / 配置下「识别」这一步该用的后端计划（只算计划，不启动采集）。
    var verifyASRPlan: ASRPlan { desiredASRPlan() }

    /// 验证页用：断句 / 端点判据与阈值的只读快照（直接调 AppModel 自己的判据函数，不另写一份）。
    var verifyEndpointSnapshot: VerifyEndpointSnapshot {
        VerifyEndpointSnapshot(
            punctuationSplits: Self.endsSentence("今天天气不错。"),
            plainTextNotEnded: !Self.endsSentence("hello everyone"),
            fusionContinues: ASRSentenceFusion.continues(current: "Hello everyone.",
                                                         incoming: "Hello everyone, welcome to today's technology news."),
            fusionSeparate: !ASRSentenceFusion.continues(current: "Hello everyone.",
                                                         incoming: "Please subscribe to our channel."),
            endpointSilence: Self.endpointSilence,
            endpointSentenceSilence: endpointSentenceSilence,
            maxCueAge: Self.maxCueAge)
    }
}
