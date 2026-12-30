import Foundation
import AppKit
import Translation
import AVFoundation
import Combine
import RTCore
import RTModel
import RTASR
import RTTranslation
import RTStyle
import RTVerify
import RTPipeline
import RTUI
import RTModels

// MARK: - 探针宿主协议（阶段 4 拆 target：RTProbes 不认识 RTCapApp/AppModel）
//
// 57 个探针原来以 `extension AppModel` 挂载；现在统一挂在 ProbeHost 协议上，
// AppModel 在装配层声明 `extension AppModel: ProbeHost {}`（所有成员早已一键式转发）。
// 需求由 AppModel.swift + AppModel+PipelineForwarding.swift + AppModel+VerifySnapshot.swift 自动抽取。

@MainActor
public protocol ProbeHost: AnyObject, VerifySnapshotProviding {
    var settings: SettingsStore { get set }
    var engine: TranslationEngine { get }
    var styleStore: StyleStore { get }
    var overlay: SubtitleOverlayController { get }
    var speechOutput: SpeechOutput { get }
    var settingsUI: SettingsUIState { get }
    var verify: VerifyCenter { get }
    var demoTick: Int { get set }
    static var asrToMTLocale: [String: String] { get }
    static var mtToASRLocale: [String: String] { get }
    var pipeline: PipelineCoordinator { get }
    var demoTimer: Timer? { get set }
    var sourceLocale: String { get set }
    var targetLocale: String { get set }
    var overlayOn: Bool { get set }
    var clickThrough: Bool { get set }
    var alwaysOnTop: Bool { get set }
    var translationMode: TranslationMode { get set }
    var runMode: RunMode { get set }
    var asrTransformerModel: ASRTransformerModel { get set }
    var asrFallbackModel: ASRFallbackModel { get set }
    var mtTransformerModel: TranslateTransformerModel { get set }
    var fallbackThresholdMs: Double { get set }
    var autoInstallModels: Bool { get set }
    static func initialTranslationMode() -> TranslationMode
    var canSwapLanguages: Bool { get }
    func currentRoutingConfig() -> ModelRoutingConfig
    func persistRoutingConfig()
    var isRunning: Bool { get set }
    var status: String { get set }
    var errorText: String? { get set }
    var modelNote: String { get set }
    var permissionHint: Bool { get set }
    var asrIssue: String? { get set }
    var asrDNSBroken: Bool { get set }
    var preparing: Bool { get set }
    var tap: SystemAudioTap? { get set }
    var feedTimer: Timer? { get set }
    var feedFile: AVAudioFile? { get set }
    var feedConv: AVAudioConverter? { get set }
    var feedDst: AVAudioFormat? { get set }
    var transcriber: ASRBackend? { get set }
    var asrFeed: ASRFeed { get }
    var asrRouteText: String { get }
    var asrActivePlan: ASRPlan { get set }
    var asrSwitch: AutoFallbackSwitch { get set }
    var asrProbeAt: Date? { get set }
    var asrProbeNotes: Int { get set }
    var asrGeneration: Int { get set }
    var clockStart: AudioClockStart { get }
    var audioOffset: Double { get }
    func start()
    func stop(reason: String)
    func retryASR()
    func retryDownload()
    func openNetworkSettings()
    func openLanguageSettings()
    func waitRemoteIfNeeded() async
    func probeRemote() async
    func makeTranscriber(locale: Locale) -> StreamTranscriber
    func makeBackend(_ plan: ASRPlan) async throws -> ASRBackend
    func switchASR(to plan: ASRPlan, reason: String)
    func applyASRPlan(reason: String)
    func desiredASRPlan() -> ASRPlan
    @discardableResult func useFallback(_ on: Bool) -> Bool
    func noteASRLatency(_ ms: Double)
    func tickRouting()
    func prepareThenRun() async
    func prepareMachineChannel() async -> Bool
    var currentSource: String { get set }
    var currentTarget: String { get set }
    var previousSource: String { get set }
    var previousTarget: String { get set }
    var targetIsProvisional: Bool { get set }
    var previousTargetIsProvisional: Bool { get set }
    var previousProvisionalForOverlay: Bool { get }
    var currentAsrMs: Double { get set }
    var currentMtMs: Double { get set }
    var previewSample: PreviewSample? { get set }
    var currentCommitted: Bool { get set }
    var fullShownAt: Double { get set }
    var holdTask: Task<Void, Never>? { get set }
    var holdGeneration: Int { get set }
    var progressiveLatencyMs: Double { get }
    var progressiveRecorded: Bool { get set }
    var cueStartedAt: Double { get set }
    var endpointWaitLogged: Bool { get set }
    var endpointLongLogged: Bool { get set }
    var backlogAlpha: Double { get }
    var displayTarget: String { get }
    var displaySource: String { get }
    var displayPreviousTarget: String { get }
    var displayPreviousSource: String { get }
    func pushOverlayContent()
    func showOverlay()
    func toggleOverlay()
    func previewOverlay(seconds: Double)
    func clearOnScreen()
    var pending: [PendingSentence] { get set }
    var nextSentenceID: Int { get set }
    var currentSentenceID: Int? { get set }
    var previousSentenceID: Int? { get set }
    var currentSourceRevision: Int { get set }
    var currentTargetRevision: Int { get set }
    var previousSourceRevision: Int { get set }
    var previousTargetRevision: Int { get set }
    var shownSentenceID: Int? { get set }
    var queueTick: Task<Void, Never>? { get set }
    var pendingCount: Int { get }
    var lastCommittedSource: String { get set }
    var lastCommittedAt: Double { get set }
    var lastSettledRangeEnd: Double { get set }
    var lastSettledText: String { get set }
    var recentCommits: [(source: String, key: String, at: Double)] { get set }
    static var backlogThreshold: Int { get }
    static var backlogAlphaValue: Double { get }
    static var queueTranslateTimeout: Double { get }
    static var queueMachineFallbackTimeout: Double { get }
    static var queueTickInterval: Double { get }
    static var duplicateWindow: Double { get }
    static var recentCommitLimit: Int { get }
    static var shortRewriteMaxChars: Int { get }
    func isRecentCommitted(_ source: String) -> Bool
    func noteCommitted(_ source: String)
    func isRepeatedSettled(_ text: String, rangeEnd: Double) -> Bool
    func enqueueSettled(_ text: String, translate: Bool , presetTarget: String? , verify: Bool)
    func completePending(id: Int, target: String, revision: Int?)
    func advanceQueue()
    func machineFallbackForQueueHead(id: Int) async
    func refreshBacklog()
    var lastFire: Double { get set }
    var lastTranslated: String { get set }
    var busy: Bool { get set }
    var finishInflight: Set<String> { get set }
    var finishSettled: Set<String> { get set }
    var previewCache: [String: String] { get set }
    var completionTries: Int { get set }
    var lastCompletionAt: Double { get set }
    var animProbeActive: Bool { get set }
    func requestTranslation(_ text: String, arrival: Double, audioEnd: Double, final: Bool,
                            sentenceID: Int? , revision: Int?)
    func finishTranslate(_ text: String, sentenceID: Int? , revision: Int?)
    func cachedTranslation(for text: String) -> String?
    func maybeCompleteOnScreen()
    var speech: SpeechOutput { get }
    var spokenText: String { get set }
    var lastSpeakAt: Double { get set }
    static var speakFirstChars: Int { get }
    static var speakChunkChars: Int { get }
    static var speakMinGap: Double { get }
    func speakIncrementally()
    func unspokenTail(of dst: String) -> String
    var cues: [Cue] { get set }
    static var maxCuesInMemory: Int { get }
    func updateCueTarget(_ idx: Int, _ target: String)
    func enqueueForRecord(text: String, target: String)
    func translateForRecord(_ text: String) async -> String?
    func recordCue(source: String, target: String)
    func backfillHistory(text: String, target: String, sentenceID: Int? , revision: Int? ,
                         replaceExisting: Bool)
    var processVerification: ProcessVerificationLog { get }
    var processReviewer: ProcessReviewer { get }
    var reviewScheduledKeys: Set<String> { get set }
    var reviewIndexCounter: Int { get set }
    func resetReviewBudgetForProbe()
    var procProgRejectLogged: Set<String> { get set }
    func applyProcessRecognition(_ text: String) -> String?
    func processSegGate(_ text: String) -> ProcSegGate
    func processProgressiveGate(source: String, draft: String, sentenceID: Int?) -> String?
    func processVerifiedFinal(source: String, translation: String, elapsed: Double,
                              countChecked: Bool ,
                              retranslate: ((String) async -> (String, Double)?)? ,
                              fallback: ((String) async -> String?)?) async -> (text: String, elapsed: Double, flagged: Bool, degraded: Bool)
    func endpointVerificationPlan(quiet: Double, ended: Bool, elapsed: Double) -> (deferNote: String?, longNote: String?)
    func installProcessReviewerWiring()
    var reviewAllowedNow: Bool { get }
    func scheduleTranslationReview(source: String, translation: String, sentenceID: Int?,
                                  revision: Int?, ruleFlagged: Bool)
    func adoptReviewedTranslation(source: String, translation: String, fixed: String,
                                  sentenceID: Int?, revision: Int?) -> (screen: Bool, history: Bool)
    var models: LocalModelManager { get }
    var offlineSummary: OfflineAssetSummary? { get }
    var offlineCheck: String { get }
    var offlineChecking: Bool { get }
    var localModelFiles: [LocalModelFile] { get }
    var translationConfig: TranslationSession.Configuration? { get set }
    func refreshTranslationConfig()
    func checkPairStatus() async
    func refreshOfflineInfo()
    func refreshLocalModelFiles()
    func checkOfflineModels() async
    @discardableResult func swapLanguages() -> Bool
    func applyTranslationMode()
    var routingPolicy: FallbackPolicy { get }
    var routingStatusText: String { get }
    func applyRoutingConfig()
    func selectModel(transformer: ASRTransformerModel? , fallback: ASRFallbackModel?)
    @discardableResult func useTranslateFallback(_ on: Bool) -> Bool
    func clearHistory()
    func startEndpoint()
    func tickEndpoint()
    var endpointSentenceSilence: Double { get }
    static var endpointSilence: Double { get }
    static var maxCueAge: Double { get }
    static func endsSentence(_ s: String) -> Bool
    func pushCurrentUp()
    func commitCurrent(final: Bool, announce: Bool , leaveOnScreen: Bool ,
                       recordHistory: Bool , performScreenTransition: Bool)
    func handle(_ event: ASREvent)
    func warmUpEngine()
    func isNearDuplicate(_ a: String, _ b: String) -> Bool
    static func normalizedForCompare(_ s: String) -> String
    static func matchesSameCue(_ requested: String, _ displayed: String) -> Bool
    static func editDistance(_ a: [Character], _ b: [Character]) -> Int
    func trace(_ s: String)
    func now() -> Double
    var latencySummary: String { get }
    var verifySnapshot: VerifySnapshot { get }
    var verifyASRPlan: ASRPlan { get }
    var verifyEndpoint: VerifyEndpointSnapshot { get }
    func verifyTranslateDemo(_ source: String) async throws -> (text: String, elapsed: Double)
}


// MARK: - 协议默认参数补齐（阶段 4）
// 协议方法本身不能带默认参数；原 AppModel 方法带默认值的调用点，由这里的便捷重载补齐，
// 转发到协议要求的完整签名，语义与原默认值一致。

public extension ProbeHost {
    func commitCurrent(final: Bool) {
        commitCurrent(final: final, announce: true, leaveOnScreen: false, recordHistory: true, performScreenTransition: true)
    }
    func commitCurrent(final: Bool, leaveOnScreen: Bool) {
        commitCurrent(final: final, announce: true, leaveOnScreen: leaveOnScreen, recordHistory: true, performScreenTransition: true)
    }
    func commitCurrent(final: Bool, announce: Bool, leaveOnScreen: Bool) {
        commitCurrent(final: final, announce: announce, leaveOnScreen: leaveOnScreen, recordHistory: true, performScreenTransition: true)
    }
    func enqueueSettled(_ text: String) {
        enqueueSettled(text, translate: true, presetTarget: nil, verify: true)
    }
    func enqueueSettled(_ text: String, translate: Bool) {
        enqueueSettled(text, translate: translate, presetTarget: nil, verify: true)
    }
    func completePending(id: Int, target: String) {
        completePending(id: id, target: target, revision: nil)
    }
    func processVerifiedFinal(source: String, translation: String, elapsed: Double,
                              retranslate: ((String) async -> (String, Double)?)?,
                              fallback: ((String) async -> String?)?) async -> (text: String, elapsed: Double, flagged: Bool, degraded: Bool) {
        await processVerifiedFinal(source: source, translation: translation, elapsed: elapsed,
                                   countChecked: true, retranslate: retranslate, fallback: fallback)
    }
}
