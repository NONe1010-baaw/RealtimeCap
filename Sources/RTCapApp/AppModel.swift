import AppKit
import AVFoundation
import Combine
import Foundation
import RTCore
import SwiftUI
import Translation
import RTModel
import RTASR
import RTTranslation
import RTStyle
import RTVerify
import RTPipeline
import RTUI
import RTProbes
import RTModels

// MARK: - 主模型（阶段 3 起：门面）
//
// 流水线各状态对象在 Pipeline/ 下（SettingsStore / EndpointSplitter / CueRecorder /
// SentenceQueue / TranslationDispatcher / SubtitleStage / SpeechController /
// SessionController / ModelAssetService / ProcessGateAdapter），由 PipelineCoordinator 装配与编排。
// 这里只保留：共享单例、对象所有权、init 装配、以及给视图 / 探针 / 验证快照用的一行式转发。

@MainActor
final class AppModel: ObservableObject {

    @MainActor static let shared = AppModel()

    // 共享对象（所有权在 AppModel / PipelineCoordinator）
    var settings: SettingsStore
    let engine = TranslationEngine()
    let styleStore = StyleStore()
    let overlay = SubtitleOverlayController()
    let speechOutput = SpeechOutput()
    let settingsUI = SettingsUIState()
    let workbenchUI = WorkbenchUIState()
    let modelPackStore: ModelPackStore
    /// 本机模型自动推荐（2026-12-30）：测速缓存、推荐结果与后台测速状态唯一来源。
    let recommendation: ModelRecommendationCenter
    /// 旧「验证」页（体验验证 5 步）的状态中心 —— 保留给 RTCAP_VERIFYPROBE 探针用，界面已不再显示。
    let verify = VerifyCenter()
    let pipeline: PipelineCoordinator

    private var cancellables = Set<AnyCancellable>()

    init() {
        RuntimeClock.markStart()
        let ignoreLegacy = ProcessInfo.processInfo.environment["RTCAP_IGNORE_LEGACY_MODELS"] == "1"
        let initialSettings = SettingsStore()
        settings = initialSettings
        modelPackStore = ModelPackStore(includeLegacy: !ignoreLegacy, deferInitialScan: true)
        recommendation = ModelRecommendationCenter(settings: initialSettings)
        pipeline = PipelineCoordinator(settings: initialSettings, engine: engine, styleStore: styleStore,
                                       overlay: overlay, speechOutput: speechOutput)

        // 各状态对象的 objectWillChange 接力给 AppModel（视图 / 探针用 @ObservedObject model）
        settings.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &cancellables)
        pipeline.stage.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &cancellables)
        pipeline.queue.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &cancellables)
        pipeline.recorder.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &cancellables)
        pipeline.session.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &cancellables)
        pipeline.modelAsset.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &cancellables)
        modelPackStore.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &cancellables)
        recommendation.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &cancellables)

        // 阶段 3.1：SettingsStore 是配置的唯一读写口；这里装配它的副作用回调。
        settings.onTargetLocaleChange = { [weak self] v in self?.pipeline.applyTargetLocaleChange(v) }
        settings.onOverlayOnChange = { [weak self] on in
            guard let self else { return }
            on ? self.showOverlay() : self.overlay.hide()
        }
        settings.onClickThroughChange = { [weak self] v in self?.overlay.clickThrough = v }
        settings.onAlwaysOnTopChange = { [weak self] v in self?.overlay.alwaysOnTop = v }
        settings.onTranslationModeChange = { [weak self] in self?.pipeline.applyTranslationMode() }
        settings.onRoutingChange = { [weak self] in
            guard let self else { return }
            self.pipeline.applyRoutingConfig()
            self.modelPackStore.updateDefaults(self.currentModelDefaults())
            self.recommendation.refresh(runMode: self.settings.runMode)
        }
        modelPackStore.isRunningProvider = { [weak self] in self?.isRunning ?? false }
        modelPackStore.applyDefaultHandler = { [weak self] row in self?.applyDefaultModel(row) }
        modelPackStore.applyScenePresetHandler = { [weak self] preset in self?.applyScenePresetOnPackInstall(preset) }
        modelPackStore.exportRequestProvider = { [weak self] in self?.makeModelPackExportRequest() }
        modelPackStore.activateFallbackHandler = { [weak self] in self?.activateFallbackMode() }
        pipeline.gate.processVerification.onReviewPreferenceChange = { [weak self] in
            guard let self else { return }
            self.pipeline.applyRoutingConfig()
            self.modelPackStore.updateDefaults(self.currentModelDefaults())
            self.recommendation.refresh(runMode: self.settings.runMode)
        }
        modelPackStore.updateDefaults(currentModelDefaults())
        recommendation.isRunningProvider = { [weak self] in self?.isRunning ?? false }
        modelPackStore.onModelsChanged = { [weak self] in
            guard let self else { return }
            self.recommendation.refresh(runMode: self.settings.runMode)
            self.recommendation.autoBenchmarkIfNeeded(runMode: self.settings.runMode)
        }
        recommendation.refresh(runMode: settings.runMode)
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.modelPackStore.waitForInitialScan()
            self.recommendation.refresh(runMode: self.settings.runMode)
            self.recommendation.autoBenchmarkIfNeeded(runMode: self.settings.runMode)
        }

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
        pipeline.stage.pushOverlayContent()
        // 预热翻译通道:首次翻译要付连接握手(实测 771ms),提前付掉,
        // 免得第一句字幕比后面慢半秒。结果丢弃,失败只记日志。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.pipeline.warmUpEngine()
        }
        trace("app launched")
        overlay.clickThrough = clickThrough
        overlay.alwaysOnTop = alwaysOnTop
        // 启动就算一次占用,设置页一打开就能看到数字,不必等用户点「刷新」
        pipeline.modelAsset.refreshOfflineInfo()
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
            pipeline.session.asrSwitch.policy = c.policy
            engine.configure(runMode: c.runMode, model: c.mtTransformer, policy: c.policy)
            engine.targetLocale = targetLocale
        }
        // 过程验证第二层：Transformer 复核的依赖闭包 + 翻译开始钩子（默认开，见 reviewAllowedNow 门禁）
        pipeline.installProcessReviewerWiring()
        // 文件回放探针（RTCAP_FEEDWAV）的入口在探针扩展里
        pipeline.session.onBeginFileFeed = { [weak self] wav in self?.beginFileFeed(wav) }
        // 过程验证挂起判定 + 全部 RTCAP_* 探针分发：表驱动，见 Probes/ProbeRegistry.swift
        ProbeRegistry.install(into: self)
    }

    // 演示模式状态（Probes/DemoProbe.swift 的 startDemo 使用）
    var demoTick = 0
    var demoTimer: Timer?

    // MARK: 设置门面（阶段 3.1：12 项配置已收口到 SettingsStore，这里只做转发）

    var sourceLocale: String { get { settings.sourceLocale } set { settings.sourceLocale = newValue } }
    var targetLocale: String { get { settings.targetLocale } set { settings.targetLocale = newValue } }
    var overlayOn: Bool { get { settings.overlayOn } set { settings.overlayOn = newValue } }
    var clickThrough: Bool { get { settings.clickThrough } set { settings.clickThrough = newValue } }
    var alwaysOnTop: Bool { get { settings.alwaysOnTop } set { settings.alwaysOnTop = newValue } }
    var translationMode: TranslationMode { get { settings.translationMode } set { settings.translationMode = newValue } }
    var runMode: RunMode { get { settings.runMode } set { settings.runMode = newValue } }
    var asrTransformerModel: ASRTransformerModel { get { settings.asrTransformerModel } set { settings.asrTransformerModel = newValue } }
    var asrFallbackModel: ASRFallbackModel { get { settings.asrFallbackModel } set { settings.asrFallbackModel = newValue } }
    var mtTransformerModel: TranslateTransformerModel { get { settings.mtTransformerModel } set { settings.mtTransformerModel = newValue } }
    var fallbackThresholdMs: Double { get { settings.fallbackThresholdMs } set { settings.fallbackThresholdMs = newValue } }
    var autoInstallModels: Bool { get { settings.autoInstallModels } set { settings.autoInstallModels = newValue } }

    // MARK: 语言对（识别语言 ⇄ 翻译语言）

    static let asrToMTLocale = SettingsStore.asrToMTLocale
    static let mtToASRLocale = SettingsStore.mtToASRLocale
    static func initialTranslationMode() -> TranslationMode { SettingsStore.initialTranslationMode() }
    var canSwapLanguages: Bool { settings.canSwapLanguages }
    func currentRoutingConfig() -> ModelRoutingConfig { settings.currentRoutingConfig() }
    func persistRoutingConfig() { settings.persistRoutingConfig() }

    // MARK: 模型策略 / 模型包门面（2026-12-29）

    func currentModelDefaults() -> ModelDefaults {
        ModelDefaults(runMode: settings.runMode, asrTransformer: settings.asrTransformerModel,
                      asrFallback: settings.asrFallbackModel, mtTransformer: settings.mtTransformerModel,
                      reviewPreference: pipeline.gate.processVerification.reviewPreference)
    }

    /// 应用场景预设：同步翻译/识别选择、复核偏好与复核预算；运行中不改（模型包安装只在停止状态发生）。
    func applyScenePreset(_ preset: ModelScenePreset) {
        guard !isRunning else { return }
        settings.applyScenePreset(preset)
        pipeline.gate.processVerification.reviewPreference = preset.reviewPreference
        pipeline.gate.reviewBudgetRatio = preset.reviewBudgetRatio
        modelPackStore.updateDefaults(currentModelDefaults())
    }

    /// 安装官方模型包后的默认应用：
    /// - 高精度包：若当前翻译仍是默认官方 0.8B，则切到高保真默认 4B 官方（用户已手选自由版/其他模型不覆盖）；
    /// - 标准包：仅当用户从未手动保存过翻译模型选择时应用轻量默认（0.8B）。
    func applyScenePresetOnPackInstall(_ preset: ModelScenePreset) {
        guard !isRunning else { return }
        let hasSavedMT = UserDefaults.standard.object(forKey: ModelRoutingConfig.Keys.mtTransformer) != nil
        switch preset {
        case .highFidelity:
            if !hasSavedMT || settings.mtTransformerModel == .qwen3_0_8b {
                applyScenePreset(preset)
            }
        case .lightweight:
            if !hasSavedMT {
                applyScenePreset(preset)
            }
        }
    }

    /// 「设为默认」：只改对应阶段的选择项，翻译与复核互不绑定；不静默替换缺失模型。
    func applyDefaultModel(_ row: ModelAssetRow) {
        guard row.isInstalled else { return }
        switch row.role {
        case .asrTransformer:
            if let m = ASRTransformerModel(rawValue: row.modelID) { settings.asrTransformerModel = m }
        case .asrFallback:
            if let m = ASRFallbackModel(rawValue: row.modelID) { settings.asrFallbackModel = m }
        case .translation:
            if let m = TranslateTransformerModel(rawValue: row.modelID) { settings.mtTransformerModel = m }
        case .review:
            if let pref = ReviewModelPreference.allCases.first(where: {
                guard let m = $0.fixedModel else { return false }
                return m.rawValue == row.modelID
            }) {
                pipeline.gate.processVerification.reviewPreference = pref
            }
        default:
            break
        }
    }

    /// 当前模型组合（含可选运行时/应用本体）打成离线包；不包含已有模型包本体。
    func makeModelPackExportRequest() -> ModelPackExportRequest? {
        let fm = FileManager.default
        var sources: [ModelPackExportRequest.Source] = []
        var added = Set<String>()
        var languages = Set<String>()
        var minMem = 2.0
        let tags: [ModelPackTag] = [.standard]

        func addDir(_ dir: URL, rel: String, component: ModelPackComponent) {
            let key = dir.standardizedFileURL.path
            guard added.insert(key).inserted, fm.fileExists(atPath: dir.path) else { return }
            var c = component
            c.relativePath = rel
            sources.append(.init(localURL: dir, relativePath: rel, component: c))
            languages.formUnion(c.supportedLanguages)
            minMem = max(minMem, c.minMemoryGB ?? 0)
        }

        if settings.runMode != .fallbackOnly {
            if let asrDir = RuntimePaths.speechModelDirectory(named: settings.asrTransformerModel.dirName) {
                let m = settings.asrTransformerModel
                addDir(asrDir, rel: "models/asr/\(m.dirName)",
                       component: ModelPackComponent(id: "asr-\(m.rawValue)", role: .asrTransformer, modelID: m.rawValue,
                                                     name: m.label, variant: .official, sizeBytes: 0,
                                                     supportedLanguages: ["zh", "en", "ja", "ko", "yue", "multi"],
                                                     tags: [.standard], relativePath: nil, minMemoryGB: m == .qwen3_1_7b ? 16 : 8))
            }
            let mt = settings.mtTransformerModel
            if let gguf = RuntimePaths.translateModelFileURL(relativePath: LocalLLMTranslator.modelFile(for: mt)) {
                let dir = gguf.deletingLastPathComponent()
                addDir(dir, rel: "models/mt/\(dir.lastPathComponent)",
                       component: ModelPackComponent(id: "mt-\(mt.rawValue)", role: .translation, modelID: mt.rawValue,
                                                     name: mt.label, variant: mt.variant, sizeBytes: 0,
                                                     supportedLanguages: ["zh", "en", "ja", "ko", "multi"],
                                                     tags: mt.variant == .uncensored ? [.standard, .uncensored] : [.standard],
                                                     relativePath: nil, minMemoryGB: mt == .qwen3_0_8b || mt == .qwen3_0_8b_uncensored ? 4 : 8))
            }
            // 复核模型独立选择且与翻译不同 → 也打进离线包
            let target = pipeline.gate.processVerification.reviewTarget(translationModel: mt)
            if target.preference != .sameAsTranslation, target.isInstalled,
               let gguf = RuntimePaths.translateModelFileURL(relativePath: LocalLLMTranslator.modelFile(for: target.model)) {
                let dir = gguf.deletingLastPathComponent()
                let rm = target.model
                addDir(dir, rel: "models/mt/\(dir.lastPathComponent)",
                       component: ModelPackComponent(id: "review-\(rm.rawValue)", role: .review, modelID: rm.rawValue,
                                                     name: "\(rm.label)（复核）", variant: rm.variant, sizeBytes: 0,
                                                     supportedLanguages: ["zh", "en", "ja", "ko", "multi"],
                                                     tags: [.review] + (rm.variant == .uncensored ? [.uncensored] : []),
                                                     relativePath: nil, minMemoryGB: rm == .qwen3_0_8b ? 4 : 8))
            }
        }
        if settings.runMode != .transformer {
            let fb = settings.asrFallbackModel
            if fb != .system, let dir = RuntimePaths.speechModelDirectory(named: fb.dirName) {
                addDir(dir, rel: "models/asr/\(fb.dirName)",
                       component: ModelPackComponent(id: "fallback-\(fb.rawValue)", role: .asrFallback, modelID: fb.rawValue,
                                                     name: fb.label, variant: .official, sizeBytes: 0,
                                                     supportedLanguages: ["zh", "en", "ja", "ko", "yue"], tags: [.fast],
                                                     relativePath: nil, minMemoryGB: 4))
            }
        }
        if modelPackStore.exportIncludeRuntime {
            if let py = RuntimePaths.pythonURL {
                var root = py.deletingLastPathComponent().deletingLastPathComponent()
                if root.lastPathComponent == "bin" { root = root.deletingLastPathComponent() }
                addDir(root, rel: "runtime/python",
                       component: ModelPackComponent(id: "runtime-python", role: .runtime, modelID: "python",
                                                     name: "Python 运行时", variant: .official, sizeBytes: 0,
                                                     supportedLanguages: [], tags: [], license: "各自原许可证",
                                                     relativePath: nil, minMemoryGB: nil))
            }
            if let ll = RuntimePaths.llamaServerBinary {
                addDir(ll.deletingLastPathComponent(), rel: "runtime/llama.cpp",
                       component: ModelPackComponent(id: "runtime-llama", role: .runtime, modelID: "llama.cpp",
                                                     name: "llama.cpp 运行时", variant: .official, sizeBytes: 0,
                                                     supportedLanguages: [], tags: [], license: "MIT",
                                                     relativePath: nil, minMemoryGB: nil))
            }
        }
        if modelPackStore.exportIncludeApp {
            let app = Bundle.main.bundleURL
            if app.pathExtension == "app" {
                addDir(app, rel: "runtime/RealtimeCap.app",
                       component: ModelPackComponent(id: "runtime-app", role: .runtime, modelID: "app",
                                                     name: "实时翻译应用本体", variant: .official, sizeBytes: 0,
                                                     supportedLanguages: [], tags: [], license: "LicenseRef-MITNC-1.0",
                                                     relativePath: nil, minMemoryGB: nil))
            }
        }
        guard !sources.isEmpty else { return nil }
        let comps = sources.map(\.component)
        let hasUncensored = comps.contains(where: { $0.variant == .uncensored })
        let fmt = DateFormatter(); fmt.dateFormat = "yyyyMMdd"; fmt.locale = Locale(identifier: "en_US_POSIX")
        let hasReview = comps.contains(where: { $0.role == .review })
        return ModelPackExportRequest(packID: "realtimecap-custom-\(fmt.string(from: Date()))",
                                      version: "1.0.0", displayName: "实时翻译离线模型包",
                                      summary: "当前模型配置的完整离线包（识别 \(settings.asrTransformerModel.label) / 翻译 \(settings.mtTransformerModel.label)）",
                                      minMemoryGB: minMem, supportedLanguages: Array(languages).sorted(),
                                      variant: hasUncensored ? .uncensored : .official,
                                      tags: hasUncensored ? [.standard, .uncensored] : (hasReview ? [.standard, .review] : tags),
                                      sources: sources)
    }

    func revealModelPath(_ path: String) {
        let url = URL(fileURLWithPath: path)
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([url.deletingLastPathComponent()])
        }
    }

    func openModelStorageFolder() {
        let fm = FileManager.default
        let root = modelPackStore.modelsRoot
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([root])
    }

    /// 首次启动检查（由 AppModel 决定）：没有可用模型包/旧模型且用户没选「稍后再说」时才弹首次启动页。
    func shouldPresentOnboarding() -> Bool {
        !modelPackStore.hasAnyInstalledModel && !modelPackStore.dismissedOnboarding
    }


    /// 启动监听前的模型完整性检查：缺模型时明确提示并引导到模型管理，不静默换模型/改运行模式。
    func preStartModelIssue() -> String? {
        let s = settings
        if s.runMode != .fallbackOnly {
            if !LocalLLMTranslator.modelInstalled(s.mtTransformerModel) {
                return "所选翻译模型未安装：\(s.mtTransformerModel.label)。请到主工作台 › 模型管理安装模型包或改选翻译模型（不会静默换模型）。"
            }
            if RuntimePaths.speechModelDirectory(named: s.asrTransformerModel.dirName) == nil {
                return "所选识别模型未安装：\(s.asrTransformerModel.label)。请到主工作台 › 模型管理安装模型包或改选识别模型（不会静默换模型）。"
            }
        }
        if s.runMode != .transformer, s.asrFallbackModel != .system,
           RuntimePaths.speechModelDirectory(named: s.asrFallbackModel.dirName) == nil {
            return "所选兜底识别模型未安装：\(s.asrFallbackModel.label)。请到主工作台 › 模型管理安装模型包或改选兜底识别模型（不会静默换模型）。"
        }
        return nil
    }

    /// 仅兜底模式：系统语音资产 + 本机机翻语言包，不加载任何 Transformer 权重。
    func activateFallbackMode() {
        guard !isRunning else { return }
        settings.runMode = .fallbackOnly
        settings.asrFallbackModel = .system
        settings.translationMode = .local
        pipeline.applyRoutingConfig()
        modelPackStore.updateDefaults(currentModelDefaults())
    }
}
