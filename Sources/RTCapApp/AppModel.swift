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
    var settings = SettingsStore()
    let engine = TranslationEngine()
    let styleStore = StyleStore()
    let overlay = SubtitleOverlayController()
    let speechOutput = SpeechOutput()
    let settingsUI = SettingsUIState()
    /// 旧「验证」页（体验验证 5 步）的状态中心 —— 保留给 RTCAP_VERIFYPROBE 探针用，界面已不再显示。
    let verify = VerifyCenter()
    let pipeline: PipelineCoordinator

    private var cancellables = Set<AnyCancellable>()

    init() {
        RuntimeClock.markStart()
        pipeline = PipelineCoordinator(settings: settings, engine: engine, styleStore: styleStore,
                                       overlay: overlay, speechOutput: speechOutput)

        // 各状态对象的 objectWillChange 接力给 AppModel（视图 / 探针用 @ObservedObject model）
        settings.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &cancellables)
        pipeline.stage.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &cancellables)
        pipeline.queue.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &cancellables)
        pipeline.recorder.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &cancellables)
        pipeline.session.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &cancellables)
        pipeline.modelAsset.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &cancellables)

        // 阶段 3.1：SettingsStore 是配置的唯一读写口；这里装配它的副作用回调。
        settings.onTargetLocaleChange = { [weak self] v in self?.engine.targetLocale = v }
        settings.onOverlayOnChange = { [weak self] on in
            guard let self else { return }
            on ? self.showOverlay() : self.overlay.hide()
        }
        settings.onClickThroughChange = { [weak self] v in self?.overlay.clickThrough = v }
        settings.onAlwaysOnTopChange = { [weak self] v in self?.overlay.alwaysOnTop = v }
        settings.onTranslationModeChange = { [weak self] in self?.pipeline.applyTranslationMode() }
        settings.onRoutingChange = { [weak self] in self?.pipeline.applyRoutingConfig() }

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
}
