import Foundation
import Combine
import SwiftUI
import Translation
import RTCore
import RTModel
import RTStyle
import RTVerify
import RTPipeline
import RTTranslation
import RTModels

public extension AppFacade {
    /// 默认预览 8 秒（与原 AppModel.previewOverlay(seconds: 8) 默认值一致）
    func previewOverlay() { previewOverlay(seconds: 8) }
}

// MARK: - 视图层只读门面协议（阶段 4 拆 target：RTUI 不认识 RTCapApp/AppModel）
//
// 视图只通过这份协议读状态、调命令；AppModel 在装配层声明 `extension AppModel: AppFacade {}`。
// 全部是 AppModel 已有成员的一对一转发，不新增任何业务语义。

@MainActor
public protocol AppFacade: ObservableObject {
    // 共享对象（同 AppModel 的 let/var 成员）
    var settings: SettingsStore { get set }
    var engine: TranslationEngine { get }
    var styleStore: StyleStore { get }
    var overlay: SubtitleOverlayController { get }
    var speech: SpeechOutput { get }
    var settingsUI: SettingsUIState { get }
    var workbenchUI: WorkbenchUIState { get }
    var modelPackStore: ModelPackStore { get }
    var recommendation: ModelRecommendationCenter { get }
    var verify: VerifyCenter { get }
    var models: LocalModelManager { get }
    var processVerification: ProcessVerificationLog { get }

    // 配置（可写：视图直接改语言对 / 开关）
    var sourceLocale: String { get set }
    var targetLocale: String { get set }
    var overlayOn: Bool { get set }
    var translationMode: TranslationMode { get set }
    var runMode: RunMode { get set }
    var asrTransformerModel: ASRTransformerModel { get set }
    var asrFallbackModel: ASRFallbackModel { get set }
    var mtTransformerModel: TranslateTransformerModel { get set }
    var fallbackThresholdMs: Double { get set }
    var translationConfig: TranslationSession.Configuration? { get set }

    // 运行状态（只读）
    var isRunning: Bool { get }
    var isPaused: Bool { get }
    var echoSuppressed: Bool { get }
    var lastMeetingFolder: URL? { get }
    var captureSnapshot: CaptureStatusSnapshot { get }
    var currentOrigin: CaptureSourceTag? { get }
    var previousOrigin: CaptureSourceTag? { get }
    var laneCaptions: [CaptureSourceTag: LaneCaption] { get }
    var status: String { get }
    var errorText: String? { get }
    var asrIssue: String? { get }
    var permissionHint: Bool { get }
    var inputSilentWarning: String? { get }
    var inputLevel: Float { get }
    var awaitingAuthorization: Bool { get }
    var asrDNSBroken: Bool { get }
    var routingStatusText: String { get }
    var routingPolicy: FallbackPolicy { get }
    var offlineSummary: OfflineAssetSummary? { get }
    var localModelFiles: [LocalModelFile] { get }
    var cues: [Cue] { get }
    var currentSource: String { get }
    var currentTarget: String { get }
    var currentTargetState: TargetState { get }
    var liveCaption: OverlayContent { get }
    var displayState: StageDisplayState { get }
    var currentAsrMs: Double { get }
    var currentMtMs: Double { get }
    var lastFinalAsrMs: Double { get }
    var lastFinalMtMs: Double { get }
    var displaySource: String { get }
    var displayTarget: String { get }
    var canSwapLanguages: Bool { get }
    var latencySummary: String { get }
    var sessionStartedAt: Date { get }
    var menuBarStatusSymbol: String { get }

    // 命令
    func start()
    func stop(reason: String)
    func pause()
    func resume()
    func openMeetingFolder()
    func retryASR()
    func openNetworkSettings()
    func clearHistory()
    @discardableResult func swapLanguages() -> Bool
    func previewOverlay(seconds: Double)
    func refreshTranslationConfig()
    func applyTranslationMode()
    func checkPairStatus() async
    func refreshOfflineInfo()
    func refreshLocalModelFiles()
    func checkOfflineModels() async
    func revealModelPath(_ path: String)
    func openModelStorageFolder()
    func shouldPresentOnboarding() -> Bool
}
