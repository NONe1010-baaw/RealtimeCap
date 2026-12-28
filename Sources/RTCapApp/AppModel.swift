import AppKit
import AVFoundation
import Foundation
import RTCore
import SwiftUI
import Translation

// MARK: - 主模型

@MainActor
final class AppModel: ObservableObject {

    @MainActor static let shared = AppModel()

    init() {
        // 开会话:先删旧文件再新建 —— 上次若是强杀退出,这里就是兜底清空
        SubtitleLog.shared.beginSession()
        styleStore.onStyleChange = { [weak self] in
            guard let self else { return }
            self.overlay.applyStyle(self.styleStore.style)
        }
        // 阶段 2：浮层不再反向持有 AppModel，也不直接写 styleStore；
        // 拖拽写回经这两个回调走（setOffset 触发正常落盘防抖 + 通知，松开鼠标时 flush 立即落盘）。
        overlay.onPositionEdited = { [weak self] x, y in
            self?.styleStore.setOffset(x: x, y: y)
        }
        overlay.onPositionEditEnded = { [weak self] in
            self?.styleStore.flush()
        }
        // 初始快照先推齐：浮层只吃快照，show 之前必须已有当前样式与内容。
        overlay.applyStyle(styleStore.style)
        pushOverlayContent()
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
        // 过程验证挂起判定 + 全部 RTCAP_* 探针分发：表驱动，见 Probes/ProbeRegistry.swift
        // （键名、延迟、调用与原 init() if 链逐项一致，纯搬运不改行为）
        ProbeRegistry.install(into: self)
    }


    // 演示模式状态（Probes/DemoProbe.swift 的 startDemo 使用；阶段 3 随探针收进状态对象）
    var demoTick = 0
    var demoTimer: Timer?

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
    @Published var currentSource = "" { didSet { pushOverlayContent() } }
    @Published var currentTarget = "" { didSet { pushOverlayContent() } }

    /// 被新句「顶上去」的上一句。只保留一层 —— 再往上翻就成了历史记录,
    /// 而看剧时需要的只是「刚才那句我还能再看一眼」。
    @Published var previousSource = "" { didSet { pushOverlayContent() } }
    /// 当前译文是否为"投机"结果(尚未定稿)。
    ///
    /// 三阶字幕的第二阶:volatile 片段先给一份灰色译文,定稿后再换成实色。
    /// 只标记状态,不改文本 —— 视图据此决定用灰还是用实色。
    @Published var targetIsProvisional = false {
        didSet {
            pushOverlayContent()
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
    var previewCache: [String: String] = [:]
    /// 屏上这句已经补翻过几次(每句最多 3 次,避免刷接口)
    var completionTries = 0
    var lastCompletionAt: Double = 0

    /// 待落库的句子(串行处理,保证顺序)。
    struct PendingRecord {
        let text: String
        var target: String
    }
    var recordQueue: [PendingRecord] = []
    var drainingRecords = false

    @Published var previousTarget = "" { didSet { pushOverlayContent() } }
    var previousTargetIsProvisional = false
    /// 浮层读上一句（老块）的灰色状态：老句上移后补翻回来变白 → 原地换色（syncOldWithModel）。
    var previousProvisionalForOverlay: Bool { previousTargetIsProvisional }
    @Published var currentAsrMs: Double = 0
    @Published var currentMtMs: Double = 0

    /// 浮层是否开启。默认开:这个 App 的主体就是那块字幕。
    @Published var overlayOn: Bool = (UserDefaults.standard.object(forKey: "overlayOn") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(overlayOn, forKey: "overlayOn")
            overlayOn ? showOverlay() : overlay.hide()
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
    func currentRoutingConfig() -> ModelRoutingConfig {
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
    func persistRoutingConfig() {
        let c = currentRoutingConfig()
        c.save()
    }

    /// 设置变更：下发给翻译引擎；正在运行时识别侧也按新配置重建后端。
    func applyRoutingConfig() {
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
    func desiredASRPlan() -> ASRPlan {
        switch runMode {
        case .fallbackOnly: return .fallback(asrFallbackModel)
        case .transformer: return .transformer(asrTransformerModel)
        case .autoFallback:
            return asrSwitch.phase == .fallback ? .fallback(asrFallbackModel) : .transformer(asrTransformerModel)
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
    func switchASR(to plan: ASRPlan, reason: String) {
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
    func noteASRLatency(_ ms: Double) {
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
    func tickRouting() {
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
    func waitRemoteIfNeeded() async {
        guard translationMode == .online else { return }
        var waited = 0.0
        while !engine.hasRemote && waited < 6 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            waited += 0.2
        }
    }

    /// 探测在线通道。失败时把原因留在界面上,不静默降级到本地 ——
    /// 用户选了在线却拿到本地结果,是比报错更难排查的状态。
    func probeRemote() async {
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

    // MARK: 浮层快照推送（阶段 2：浮层不再反向读 AppModel，改由这里显式推）

    /// 把浮层要显示的内容（文本 / 临时态 / 积压透明度）推给浮层。
    /// 旧实现是这些属性的 didSet 里调 `overlay.contentDidChange()`、浮层在 reconcile 时自己回来读；
    /// 现在统一拼成 `OverlayContent` 推过去（浮层侧按 Equatable 去重）。
    func pushOverlayContent() {
        overlay.apply(OverlayContent(target: displayTarget,
                                     source: displaySource,
                                     targetIsProvisional: targetIsProvisional,
                                     backlogAlpha: backlogAlpha))
    }

    /// 显示浮层：先把当前内容与样式推齐再显示（等价旧 `overlay.show(model: self)` 里浮层自己读模型）。
    func showOverlay() {
        pushOverlayContent()
        overlay.applyStyle(styleStore.style)
        overlay.show()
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
    var reviewScheduledKeys: Set<String> = []
    /// 复核抽样计数（从 1 起；每 5 句抽 1 句）。
    var reviewIndexCounter = 0
    /// 本地模型的手动管理(查状态 / 主动下载)。
    /// 与 engine 分开放:一个管「用哪条通道」,一个管「通道背后的模型在不在」。
    let models = LocalModelManager()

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
    var lastFire = -1.0
    var lastTranslated = ""
    var busy = false
    /// finishTranslate 去重：key = "sentenceID#revision"
    /// （tickEndpoint 每 0.25s 都会对屏上这句调一次补翻；不去重同一句会被重复翻译十几次，
    ///  把 llama 队列挤爆 → 单次延迟超阈值 → 把 auto_fallback 的判定拖成误报）
    var finishInflight: Set<String> = []
    var finishSettled: Set<String> = []
    var lastResultAt: Double = 0
    var cueStartedAt: Double = 0
    /// 本句译文里**已经交给 TTS 念过**的前缀。定稿时只补念它之后的部分,
    /// 否则同一句会被从头念一遍。
    var spokenText = ""
    var lastSpeakAt = -1.0
    var endpointTimer: Timer?
    /// 当前这句是否已经记进历史(定稿)。定稿后它还会在屏幕上停留,
    /// 此时再来识别结果就说明是下一句 —— 这是「把旧句顶上去」的判据。
    var currentCommitted = false
    /// 「这一句的完整文字上屏」的时刻（now() 基准，0 = 还没有）。
    /// 2026-12-27 第二版（老句上移）：换句时浮层要算「这一句已经完整显示了多久」——
    /// 老句上移后保持「读完所需时间 − 已显示多久」再淡出。灰色占位不算完整文字：
    /// 占位期间为 0；变成完整译文（targetIsProvisional true→false）或完整译文原地改写时刷新为 now()。
    var fullShownAt: Double = 0
    /// 动效探针（RTCAP_ANIMPROBE）运行中：屏蔽 pushCurrentUp 触发的补翻，避免帧采样期间老句文字被改写。
    var animProbeActive = false
    /// 体验验证「递进翻译」用：最近一次「从这句开口 → 第一份灰色渐进译文上屏」的延迟（毫秒；0 = 还没观测到）。
    @Published private(set) var progressiveLatencyMs: Double = 0
    /// 本句是否已经记过一次递进延迟（每句只记第一份灰色预览）
    var progressiveRecorded = false
    /// 过程验证（端点）：本句是否已经记过「多等一小段」/「超长强切标记」（每句只记一次）
    var endpointWaitLogged = false
    var endpointLongLogged = false
    /// 过程验证（递进翻译）：同一句同一原因只记一条「最近修正」
    var procProgRejectLogged: Set<String> = []
    /// 当前句的停留计时(到期清屏)
    var holdTask: Task<Void, Never>?
    /// 计时令牌:新句一到就作废旧计时,否则旧 timer 会把新句清掉。
    var holdGeneration = 0

    // MARK: 句子队列(保序)

    /// 一条已定稿、等待上屏的句子。
    ///
    /// 为什么需要它:A 定稿后译文还没回来,B 就已经到了。原来的实现把 A 放在
    /// `currentSource` 这一个槽里,B 一到就把 A 覆盖掉 —— A 从此不存在,
    /// A 的译文回来又落到 B 头上。队列让"谁先说的谁先上",译文按 id 回填。
    /// 队首等译文超时后「先走兜底机翻」的小状态（2026-12-27 P1：超时不闪原文）
    enum QueueMachineFallback { case none, running, failed }

    struct PendingSentence {
        let id: Int
        var source: String
        var target: String?
        var settledAt: Double
        var sourceRevision: Int
        var targetRevision: Int?
        /// 兜底机翻占位：none=没试过 / running=正在等结果 / failed=兜底也没拿到（可以退回原文占位）
        var machineFallback: QueueMachineFallback = .none
    }

    var pending: [PendingSentence] = []
    var nextSentenceID = 1
    /// 当前/上一句的稳定 ID。ASR、翻译和界面状态都沿用它,不再只靠文本猜归属。
    var currentSentenceID: Int?
    var previousSentenceID: Int?
    /// 同一句不断增长时递增。晚回的旧译文不能覆盖较新的译文版本。
    var currentSourceRevision = 0
    var currentTargetRevision = 0
    var previousSourceRevision = 0
    var previousTargetRevision = 0
    /// 当前已定稿字幕的 id(用于判断"同一句的重复定稿")
    var shownSentenceID: Int?
    var queueTick: Task<Void, Never>?

    /// 队列里还有多少句没上屏(不含屏上那句)
    @Published private(set) var pendingCount = 0
    /// 积压超过阈值时整体降低不透明度,提示"字幕在追赶"
    @Published private(set) var backlogAlpha: Double = 1 { didSet { pushOverlayContent() } }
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
    var lastCommittedSource = ""
    var lastCommittedAt: Double = 0

    /// 上一次定稿对应的音频结束时间与文本。
    ///
    /// 无新音频时(视频暂停、切桌面、直播卡住),识别器会把同一段结果反复定稿 ——
    /// 实测 `asr` 延迟完全不变、`rangeEnd` 也不变,只是墙钟在走。
    /// 按墙钟判重(3 秒)挡不住间隔更长的重复,必须用"音频有没有前进"来判断。
    var lastSettledRangeEnd: Double = .infinity
    var lastSettledText = ""
    /// 判重时间窗。同一句在同一段对话里连续两次出现,间隔不会这么短;
    /// 而重复定稿是几十毫秒一条,窗口给 3 秒:重复定稿通常是几十毫秒一条,而真正的重复台词间隔更长。
    /// 同句判重窗口。
    ///
    /// 3 秒只够挡"几十毫秒连发";实测暂停播放时识别器每 3–4 秒重吐一次,
    /// 3 秒窗口刚好过期。放到 12 秒能覆盖暂停场景,而真正的重复台词(角色连说两遍)
    /// 通常也不会在 12 秒内一字不差地重来。
    static let duplicateWindow: Double = 12

    /// 最近真正写进历史的原文（最多 3 条）+ 时刻（2026-12-27 P0）。
    /// 以前判重只比对 `lastCommittedSource` 一条：ASR 0.5s 块把句子改写 A→B→A 时，
    /// B 夹在中间，「Hello everyone.」就又能落一条。现在时间窗内最近 3 条都算判重范围。
    var recentCommits: [(source: String, key: String, at: Double)] = []
    static let recentCommitLimit = 3
    /// 「短句被改写」合并的上限：上一条不超过这么多字才认为是同一句的碎片（如「Welcome.」）
    static let shortRewriteMaxChars = 24

    /// 这句是不是最近 duplicateWindow 秒内已经落过库的句子（最近 3 条里任意一条）。
    func isRecentCommitted(_ source: String) -> Bool {
        let key = Self.normalizedForCompare(source)
        let t = now()
        for r in recentCommits.reversed() where r.key == key {
            if t - r.at < Self.duplicateWindow { return true }
        }
        return false
    }

    /// 记下一条真正写进历史的原文（判重基准）。
    func noteCommitted(_ source: String) {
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
    func isShortPrefixRewrite(previous: String, incoming: String) -> Bool {
        let p = Self.normalizedForCompare(previous)
        let n = Self.normalizedForCompare(incoming)
        guard p.count >= 2, p.count <= Self.shortRewriteMaxChars, n.count >= p.count + 4 else { return false }
        return n.hasPrefix(p) || ASRSentenceFusion.continues(current: previous, incoming: incoming)
    }

    /// 改内存里某条 cue 的译文，并同步改磁盘流水的同一行（P0：落盘与内存一致，磁盘不留原文占位）。
    func updateCueTarget(_ idx: Int, _ target: String) {
        guard cues.indices.contains(idx), cues[idx].target != target else { return }
        cues[idx].target = target
        if let row = cues[idx].logRow {
            SubtitleLog.shared.updateTarget(row: row, target: target)
        }
    }
    /// 启动流程去重:prepare 期间 isRunning 还是 false,不加这个会被重复触发
    var preparing = false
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
    let clockStart = AudioClockStart()
    var audioOffset: Double {
        guard let first = clockStart.date else { return now() }
        return first.timeIntervalSince(startedAt)
    }
    let startedAt = Date()

    /// 运行日志。语言包下载是否真的被系统受理,只能靠这条线索判断。
    func trace(_ s: String) {
        TranslationEngine.writeLog(s)
    }

    func now() -> Double { Date().timeIntervalSince(startedAt) }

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
    func prepareThenRun() async {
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
    func prepareMachineChannel() async -> Bool {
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
    func makeTranscriber(locale: Locale) -> StreamTranscriber {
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

    func beginCapture() {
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
            if overlayOn { showOverlay() }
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
    func startEndpoint() {
        endpointTimer?.invalidate()
        lastResultAt = now()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tickEndpoint() }
        }
        RunLoop.main.add(timer, forMode: .common)
        endpointTimer = timer
    }

    func tickEndpoint() {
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
    static let endpointSilence = 2.2

    /// 译文已经落在句末标点上时用更短的阈值 —— 语义已闭合,没什么可等的。
    /// 仍然要大于 partial 间隔,否则同一句的中间标点(逗号不会命中,但
    /// 识别器偶尔提前补句号)会把句子切断。
    ///
    /// 2026-12-27：Qwen3 流式块长改 0.5s(见 ASRStreamingPolicy.chunkSec)后,
    /// partial 间隔实测 0.72–0.9s;原 0.7s 阈值会在块与块之间触发「静音断句」,
    /// 把整句切成碎片(Today is twelve. / Today is December 2. / Today is December 27th…)。
    /// 现在按当前激活的 Transformer 模型块长动态取:`max(1.2, chunkSec + 0.6)`
    /// (0.6B@0.5s → 1.2s;1.7B@1.0s → 1.6s);系统识别 / 兜底识别 / 未启动保持 1.2s 基线。
    var endpointSentenceSilence: Double {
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
    static let maxCueAge = 14.0

    static func endsSentence(_ s: String) -> Bool {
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
        pushOverlayContent()
        if !overlay.isVisible { showOverlay() }
        overlay.applyStyle(styleStore.style)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let self else { return }
            self.previewSample = nil
            self.pushOverlayContent()
            self.overlay.applyStyle(self.styleStore.style)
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
    func warmUpEngine() {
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
    func isNearDuplicate(_ a: String, _ b: String) -> Bool {
        let x = Self.normalizedForCompare(a)
        let y = Self.normalizedForCompare(b)
        guard !x.isEmpty, !y.isEmpty else { return false }
        if x == y { return true }
        let short = min(x.count, y.count), long = max(x.count, y.count)
        guard Double(short) / Double(long) >= 0.85 else { return false }
        return Self.editDistance(Array(x), Array(y)) <= 3
    }

    static func normalizedForCompare(_ s: String) -> String {
        s.unicodeScalars.filter { !CharacterSet.punctuationCharacters.contains($0)
            && !CharacterSet.whitespacesAndNewlines.contains($0) }
            .map(String.init).joined()
    }

    /// 判断异步补翻请求和屏幕字幕是否仍属于同一句。
    /// ASR 可能在请求返回前补上少量词或标点;仅要求字符串完全相等会漏掉这类更新。
    static func matchesSameCue(_ requested: String, _ displayed: String) -> Bool {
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
    static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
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
    func enqueueForRecord(text: String, target: String) {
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
    func translateForRecord(_ text: String) async -> String? {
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
    func recordCue(source: String, target: String) {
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
    func maybeCompleteOnScreen() {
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
    func finishTranslate(_ text: String, sentenceID: Int? = nil,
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
    func cachedTranslation(for text: String) -> String? {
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
    func backfillHistory(text: String, target: String, sentenceID: Int? = nil,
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
    func isRepeatedSettled(_ text: String, rangeEnd: Double) -> Bool {
        guard !lastSettledText.isEmpty else { return false }
        let sameText = text == lastSettledText
        let audioStuck = abs(rangeEnd - lastSettledRangeEnd) < 0.05
        return sameText && audioStuck
    }

    // MARK: 队列推进

    /// 定稿入队。
    ///
    /// 同一句被识别器连吐两次(打断时常见),在这里挡掉;与"屏上已经是这句"也算重复。
    func enqueueSettled(_ text: String, translate: Bool = true, presetTarget: String? = nil,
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
    func completePending(id: Int, target: String, revision: Int? = nil) {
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
    func advanceQueue() {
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
    func machineFallbackForQueueHead(id: Int) async {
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
    func refreshBacklog() {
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
    func pushCurrentUp() {
        // 2026-12-27 第三版（原地交叉淡化）：告诉浮层「屏上这一块要被新句替换了」——
        // 浮层冻结当前块为老块快照，等新句出现时：新块原地 0→1 淡入、老块原地 1→0 淡出，同时同长。
        // shownFor 仍按原样传（交叉淡化只拿它记探针日志）。不改变原有状态机。
        let shownFor = fullShownAt > 0 ? max(0, now() - fullShownAt) : 0
        overlay.beginReplaceBlock(shownFor: shownFor)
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
    func scheduleHold() {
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
    func clearOnScreen() {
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

    // MARK: 事件处理

    func handle(_ event: ASREvent) {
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

    func requestTranslation(_ text: String, arrival: Double, audioEnd: Double,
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

    func commitCurrent(final: Bool, announce: Bool = true, leaveOnScreen: Bool = false,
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
    static let speakFirstChars = 6
    /// 后续追加片段的最小长度。太小会把一句话念成一顿一顿的碎词。
    static let speakChunkChars = 6
    /// 两次追加之间的最小间隔,避免 partial 密集时把队列塞成碎片。
    static let speakMinGap = 0.45

    /// 译文每往前推一段,就把新增部分接进朗读队列。
    ///
    /// 这是「停顿太久」的根因修复:朗读时机不再由断句判据决定,
    /// 而是由字幕本身决定 —— 字幕显示到哪,声音就念到哪。
    func speakIncrementally() {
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
    func unspokenTail(of dst: String) -> String {
        guard !spokenText.isEmpty else { return dst }
        if dst.hasPrefix(spokenText) {
            return String(dst.dropFirst(spokenText.count))
        }
        // 中段被改写过:重念只会让观众听到重复,从已念长度接着念。
        guard dst.count > spokenText.count else { return "" }
        return String(dst.dropFirst(spokenText.count))
    }
}
