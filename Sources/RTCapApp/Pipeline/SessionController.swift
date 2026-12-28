import AppKit
import AVFoundation
import Combine
import Foundation
import RTCore

// MARK: - AudioClockStart（阶段 3.8 从 AppModel 嵌套类挪到顶层）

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

// MARK: - SessionController（阶段 3.8）
//
// 采集会话与识别后端：启停流程、音频 tap / 文件回放状态、识别后端构造与切换、
// 自动兜底巡检、在线探活、翻译通道准备、错误/提示状态。
// 原 AppModel 的 isRunning / status / errorText / modelNote / permissionHint / asrIssue /
// asrDNSBroken / tap / feedTimer / feedFile / feedConv / feedDst / transcriber / asrFeed /
// asrRouteText / asrActivePlan / asrSwitch / asrProbeAt / asrProbeNotes / asrGeneration /
// preparing / clockStart / audioOffset 与 start / prepareThenRun / prepareMachineChannel /
// makeTranscriber / retryASR / openNetworkSettings / retryDownload / openLanguageSettings /
// beginCapture / stop / makeBackend / switchASR / applyASRPlan / desiredASRPlan /
// noteASRLatency / tickRouting / useFallback / waitRemoteIfNeeded / probeRemote 原样搬出。

@MainActor
final class SessionController: ObservableObject {

    let settings: SettingsStore
    let engine: TranslationEngine
    let modelAsset: ModelAssetService

    // 由 PipelineCoordinator.init 装配
    var splitter: EndpointSplitter!
    var queue: SentenceQueue!
    var dispatcher: TranslationDispatcher!
    var stage: SubtitleStage!
    var speech: SpeechController!
    weak var coordinator: PipelineCoordinator?

    /// 文件回放探针（RTCAP_FEEDWAV）的入口在 AppModel 的探针扩展里，这里只留回调。
    var onBeginFileFeed: ((String) -> Void)?

    @Published var isRunning = false
    @Published var status = "未启动"
    @Published var errorText: String?
    @Published var modelNote = ""
    @Published var permissionHint = false
    /// 语音模型缺失时的说明;非 nil 即表示识别这一关过不去
    @Published var asrIssue: String?
    @Published var asrDNSBroken = false

    var tap: SystemAudioTap?
    /// 验收探针 RTCAP_FEEDWAV 用的文件回放状态（不走系统 tap，不触发 TCC 弹窗）
    var feedTimer: Timer?
    var feedFile: AVAudioFile?
    var feedConv: AVAudioConverter?
    var feedDst: AVAudioFormat?
    /// 当前识别后端（本地 Qwen3-ASR / SenseVoice / Zipformer，或 RTCore 的系统识别）
    var transcriber: ASRBackend?
    /// tap 回调（音频线程）只认这个盒子；切后端时主线程换引用，不打断采集
    let asrFeed = ASRFeed()
    /// 识别侧：当前在用的识别后端（界面显示）
    @Published private(set) var asrRouteText = "未启动"
    /// 识别侧：当前在用的识别后端
    var asrActivePlan: ASRPlan = .none {
        didSet { asrRouteText = asrActivePlan == .none ? "未启动" : asrActivePlan.label }
    }
    /// 识别侧自动兜底状态机（只 auto_fallback 用）
    var asrSwitch = AutoFallbackSwitch(side: "识别", policy: .default)
    /// 试切开始的时刻 / 试切后收到过几条结果（超过 12s 一条都没有 → 判失败回兜底）
    var asrProbeAt: Date?
    var asrProbeNotes = 0
    /// 后端切换代号：准备新后端期间又切了一次，就丢掉旧的那次
    var asrGeneration = 0
    /// 启动流程去重:prepare 期间 isRunning 还是 false,不加这个会被重复触发
    var preparing = false
    let clockStart = AudioClockStart()
    var audioOffset: Double {
        guard let first = clockStart.date else { return RuntimeClock.now() }
        return first.timeIntervalSince(RuntimeClock.startedAt)
    }

    init(settings: SettingsStore, engine: TranslationEngine, modelAsset: ModelAssetService) {
        self.settings = settings
        self.engine = engine
        self.modelAsset = modelAsset
    }

    // MARK: 识别侧路由

    /// 识别侧：手动切到兜底识别（true）/ 切回 Transformer 识别（false）。
    /// 只在 auto_fallback 模式有效（fallback_only / transformer 是固定模式，返回 false）。
    @discardableResult
    func useFallback(_ on: Bool) -> Bool {
        guard settings.runMode == .autoFallback else {
            RuntimeClock.trace("fallback: 识别 当前模式 \(settings.runMode.rawValue)，手动切换不生效")
            return false
        }
        let changed = on ? asrSwitch.forceFallback() : asrSwitch.forceTransformer()
        guard changed else { return false }
        RuntimeClock.trace("fallback: 识别 手动\(on ? "切到兜底" : "切回 Transformer")")
        asrProbeAt = nil
        applyASRPlan(reason: "手动切换")
        return true
    }

    /// 当前运行模式 + 兜底状态决定「识别该用哪个后端」。
    func desiredASRPlan() -> ASRPlan {
        switch settings.runMode {
        case .fallbackOnly: return .fallback(settings.asrFallbackModel)
        case .transformer: return .transformer(settings.asrTransformerModel)
        case .autoFallback:
            return asrSwitch.phase == .fallback ? .fallback(settings.asrFallbackModel) : .transformer(settings.asrTransformerModel)
        }
    }

    /// 识别侧跑起来之后：目标后端和当前不一致就切。
    func applyASRPlan(reason: String) {
        guard isRunning else { return }
        let plan = desiredASRPlan()
        guard plan != asrActivePlan else { return }
        switchASR(to: plan, reason: reason)
    }

    /// 建一个识别后端（系统 SpeechTranscriber 或本地桥 Qwen3-ASR / SenseVoice / Zipformer），prepare 完才返回。
    func makeBackend(_ plan: ASRPlan) async throws -> ASRBackend {
        if case .fallback(.system) = plan {
            // 系统识别：复用 makeTranscriber（唯一构造点，事件已在闭包里转成 ASREvent → handle）。
            // 不起 Python 子进程；RTCore.StreamTranscriber 原样使用。
            RuntimeClock.trace("asr: 系统识别 SpeechTranscriber locale=\(settings.sourceLocale)")
            let b = makeTranscriber(locale: Locale(identifier: settings.sourceLocale))
            try await b.prepare()
            return b
        }
        guard let kind = LocalASRBackend.Kind(plan) else {
            throw LocalASRBackend.LocalASRError.missingModel("未指定识别后端")
        }
        let b = LocalASRBackend(kind: kind, locale: settings.sourceLocale, clockStart: clockStart,
                                onEvent: { [weak self] ev in
                                    Task { @MainActor in self?.coordinator?.handle(ev) }
                                },
                                onLatency: { [weak self] ms in
                                    Task { @MainActor in self?.noteASRLatency(ms) }
                                })
        try await b.prepare()
        return b
    }

    /// 切识别后端：先把新后端 prepare 好，好了再换（换的瞬间旧后端 finish）。
    func switchASR(to plan: ASRPlan, reason: String) {
        guard plan != asrActivePlan else { return }
        asrGeneration += 1
        let gen = asrGeneration
        RuntimeClock.trace("asr: 切换识别后端 \(asrActivePlan.tag) → \(plan.tag)（\(reason)）")
        Task { @MainActor in
            do {
                let b = try await makeBackend(plan)
                guard gen == self.asrGeneration else { b.finish(); return }
                let old = self.transcriber
                self.transcriber = b
                self.asrFeed.set(b)
                self.asrActivePlan = plan
                old?.finish()
                RuntimeClock.trace("asr: 已切到 \(plan.tag)")
            } catch {
                RuntimeClock.trace("asr: 切到 \(plan.tag) 失败 \(error)")
                guard gen == self.asrGeneration else { return }
                if self.settings.runMode == .autoFallback, plan.isTransformer {
                    // 试切起不来 → 判失败，回兜底
                    if self.asrSwitch.forceFallback(), self.asrSwitch.phase == .fallback {
                        RuntimeClock.trace("fallback: 识别 Transformer 不可用（\(error)）→ 回兜底")
                    }
                    self.asrProbeAt = nil
                    self.applyASRPlan(reason: "Transformer 不可用")
                }
            }
        }
    }

    /// 识别侧 Transformer 每出一条结果就喂一次实测滞后；
    /// 只有 auto_fallback 且当前确实是 Transformer 后端时才参与兜底判定。
    func noteASRLatency(_ ms: Double) {
        guard settings.runMode == .autoFallback, asrActivePlan.isTransformer else { return }
        asrProbeNotes += 1
        switch asrSwitch.note(ms) {
        case .none:
            break
        case .toFallback(let why):
            RuntimeClock.trace("fallback: " + why)
            asrProbeAt = nil
            applyASRPlan(reason: "自动兜底")
        case .toTransformer(let why):
            RuntimeClock.trace("fallback: " + why)
            asrProbeAt = nil
        }
    }

    /// 0.25s 一次的自动兜底巡检（tickEndpoint 里调）：
    /// 识别侧兜底满 trialIntervalSec → 试切 Transformer；试切 12s 一条结果都没有 → 回兜底。
    func tickRouting() {
        guard settings.runMode == .autoFallback, isRunning else { return }
        let now = Date()
        switch asrSwitch.phase {
        case .fallback:
            if asrSwitch.shouldProbe(now: now), asrSwitch.beginProbe(now: now) {
                asrProbeAt = now
                asrProbeNotes = 0
                RuntimeClock.trace("fallback: 识别 兜底已满 \(Int(asrSwitch.policy.trialIntervalSec))s，试切 Transformer（\(settings.asrTransformerModel.label)）")
                switchASR(to: .transformer(settings.asrTransformerModel), reason: "自动试切")
            }
        case .probing:
            if asrProbeNotes == 0, let t = asrProbeAt, now.timeIntervalSince(t) > 12 {
                RuntimeClock.trace("fallback: 识别 试切 12s 内无结果 → 回兜底")
                asrProbeAt = nil
                asrSwitch.forceFallback()
                applyASRPlan(reason: "试切无结果")
            }
        case .transformer:
            break
        }
    }

    // MARK: 在线探活

    /// 在线模式下等探活接上(首次冷连接最长 ~3.5s),避免探针错测到「会话未建立」。
    func waitRemoteIfNeeded() async {
        guard settings.translationMode == .online else { return }
        var waited = 0.0
        while !engine.hasRemote && waited < 6 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            waited += 0.2
        }
    }

    /// 探测在线通道。失败时把原因留在界面上,不静默降级到本地 ——
    /// 用户选了在线却拿到本地结果,是比报错更难排查的状态。
    func probeRemote() async {
        let remote = RemoteTranslator(sourceLocale: settings.sourceLocale, targetLocale: settings.targetLocale)
        do {
            let r = try await remote.probe()
            engine.attachRemote(remote, latencyMs: r.latencyMs, backend: r.backend.rawValue)
            RuntimeClock.trace(String(format: "remote: probe ok %@ %.0fms", r.backend.rawValue, r.latencyMs))
        } catch {
            RuntimeClock.trace("remote: probe failed \(error)")
            engine.noteRemoteFailure("在线翻译不可用:\(error)")
        }
    }

    // MARK: 启停

    func start() {
        guard !isRunning, !preparing else { return }
        preparing = true
        errorText = nil
        permissionHint = false
        status = "正在准备…"
        stage.clearOnScreen()
        dispatcher.lastTranslated = ""
        speech.spokenText = ""
        stage.cueStartedAt = RuntimeClock.now()
        speech.output.stop()
        dispatcher.previewCache.removeAll()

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
    func prepareThenRun() async {
        status = "检测翻译通道…"
        // 每次启动都从 Transformer 重新试起（自动兜底的切换状态不跨会话）
        engine.resetSwitch()
        asrSwitch.reset(phase: .transformer)
        asrProbeAt = nil
        asrProbeNotes = 0

        // ① 兜底机翻通道（沿用旧「翻译方式」的本地/在线逻辑）
        if settings.runMode != .transformer {
            let ok = await prepareMachineChannel()
            if !ok {
                if settings.runMode == .fallbackOnly { return }
                // auto_fallback：兜底通道没备好也继续（Transformer 优先），但记一笔
                RuntimeClock.trace("fallback: 兜底机翻通道未就绪（继续用 Transformer；触发兜底时译文会失败并报错）")
                errorText = nil
            }
        }

        // ② Transformer 翻译通道（Qwen3.5）
        if settings.runMode != .fallbackOnly {
            status = "检测 Transformer 翻译模型…"
            do {
                let ms = try await engine.probeTransformer()
                RuntimeClock.trace(String(format: "mt: probe ok %@ %.0fms", settings.mtTransformerModel.rawValue, ms))
            } catch {
                RuntimeClock.trace("mt: Transformer 翻译不可用 \(error)")
                if settings.runMode == .transformer {
                    status = "Transformer 翻译不可用"
                    errorText = "Transformer 翻译模型（\(settings.mtTransformerModel.label)）不可用：\(error)"
                    return
                }
                // auto_fallback：启动即进兜底（并记日志）
                if engine.useFallback(true) {
                    RuntimeClock.trace("fallback: 翻译 Transformer 启动探活失败（\(error)）→ 启动即走兜底机翻")
                }
            }
        }

        // ③ 识别后端
        status = "正在加载语音模型…"
        let plan = desiredASRPlan()
        RuntimeClock.trace("asr: prepare begin plan=\(plan.tag) locale=\(settings.sourceLocale)")
        do {
            let b = try await makeBackend(plan)
            self.transcriber = b
            self.asrFeed.set(b)
            self.asrActivePlan = plan
            self.modelNote = ""
            self.asrIssue = nil
            self.beginCapture()
        } catch {
            RuntimeClock.trace("asr: 启动 \(plan.tag) 失败 \(error)")
            if settings.runMode == .autoFallback, plan.isTransformer {
                // Transformer 识别起不来 → 启动即走兜底识别
                asrSwitch.forceFallback()
                RuntimeClock.trace("fallback: 识别 Transformer 启动失败（\(error)）→ 启动即走兜底识别 \(settings.asrFallbackModel.label)")
                let fbPlan = ASRPlan.fallback(settings.asrFallbackModel)
                do {
                    let b = try await makeBackend(fbPlan)
                    self.transcriber = b
                    self.asrFeed.set(b)
                    self.asrActivePlan = fbPlan
                    self.modelNote = ""
                    self.asrIssue = nil
                    self.beginCapture()
                } catch {
                    RuntimeClock.trace("asr: 兜底识别也失败 \(error)")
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
    func prepareMachineChannel() async -> Bool {
        let sourceLocale = settings.sourceLocale
        let targetLocale = settings.targetLocale
        switch settings.translationMode {
        case .local:
            // 本地模式：不探测、不联网。语言包不在就明确失败，
            // 悄悄降级到在线是最糟的处理——用户以为没联网，实际每句都在上传。
            status = "检查本地翻译模型…"
            engine.dropRemote()
            modelAsset.refreshOfflineInfo()

            let src = Locale.Language(identifier: sourceLocale)
            let dst = Locale.Language(identifier: targetLocale)
            let st = await LanguageTranslator.status(source: src, target: dst)
            RuntimeClock.trace("local: 语言对状态 \(st)")
            guard st == .installed else {
                status = "本地语言包未就绪"
                errorText = "本地翻译需要语言包（\(sourceLocale) → \(targetLocale)），当前状态是 \(st)。"
                    + "到 设置 › 模型 › 兜底机翻语言包 点「下载」，或把翻译方式切成「在线」。"
                // 顺手替用户查一次状态，设置页一打开就能看到该点哪个按钮
                await modelAsset.models.refresh(source: sourceLocale, target: targetLocale)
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
                    RuntimeClock.trace(String(format: "remote: probe ok %@ %.0fms", r.backend.rawValue, r.latencyMs))
                } catch {
                    RuntimeClock.trace("remote: probe failed \(error)")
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
    func makeTranscriber(locale: Locale) -> StreamTranscriber {
        StreamTranscriber(
            locale: locale,
            manualInstall: !settings.autoInstallModels
        ) { [weak self] event in
            let converted = ASREvent(event)
            Task { @MainActor in self?.coordinator?.handle(converted) }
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

    func beginCapture() {
        // 验收探针：RTCAP_FEEDWAV 指定 WAV 文件时不走系统 tap（绕开 TCC 权限弹窗），
        // 按真实时间节奏把音频喂进当前识别后端，验证「本地识别 → 翻译 → 字幕」整条链路。
        if let wav = UserDefaults.standard.string(forKey: "RTCAP_FEEDWAV"), !wav.isEmpty {
            onBeginFileFeed?(wav)
            return
        }
        // 无条件排除自己:朗读开关可能在中途被打开,
        // 而 tap 是启动时建好的——若按「朗读开着才排除」来判断,
        // 中途打开朗读的那次会话就会把自己的声音重新识别一遍。
        // 我们从不输出值得采集的音频,排除自己没有副作用。
        let excluded = AudioProcesses.selfAndSpeechSynthesisIDs()
        RuntimeClock.trace("tap: 排除 \(excluded.count) 个进程 \(excluded)")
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
            coordinator?.startEndpoint()
            // 字幕浮层跟着采集一起出现,用户不需要再去设置里点一次
            if settings.overlayOn { stage.showOverlay() }
        } catch {
            errorText = "系统音频采集失败:\(error)"
            permissionHint = true
            status = "采集失败"
        }
    }

    /// 停止时一定要留下原因。之前这里不打日志,试运行时出现过
    /// 「界面变成已停止、日志里却什么都没有」—— 无法判断是用户点的、
    /// 还是采集被系统掐了,只能靠猜。
    func stop(reason: String = "未标注") {
        RuntimeClock.trace("stop: 停止采集(原因:\(reason))")
        tap?.stop()
        tap = nil
        feedTimer?.invalidate()
        feedTimer = nil
        feedFile = nil
        feedConv = nil
        feedDst = nil
        splitter.stopTimer()
        // 取消在途的识别后端切换，并清掉识别侧兜底状态（下次启动从 Transformer 重新试起）
        asrGeneration += 1
        asrFeed.set(nil)
        transcriber?.finish()
        transcriber = nil
        asrActivePlan = .none
        asrSwitch.reset(phase: .transformer)
        asrProbeAt = nil
        asrProbeNotes = 0
        dispatcher.resetInflight()
        coordinator?.commitCurrent(final: true, announce: false)
        queue.queueTick?.cancel()
        queue.queueTick = nil
        queue.pending.removeAll()
        queue.refreshBacklog()
        // 停止后不该还留着一句「上一句」—— 下次启动时它会以为刚说过话。
        stage.clearOnScreen()
        speech.output.stop()
        speech.spokenText = ""
        isRunning = false
        status = "已停止"
        stage.overlay.hide()
    }
}