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

// MARK: - AppModel 门面转发（阶段 3：各流水线对象 / 协调器的一行式转发）
//
// AppModel.swift 只留共享单例、所有权、init 装配与配置门面；这里按对象分组转发，
// 供视图 / 探针 / VerifySnapshot 继续用 `model.xxx` 读取与原接口一致的成员。

@MainActor
extension AppModel {

    // MARK: 会话 / 识别（SessionController）

    var isRunning: Bool { get { pipeline.session.isRunning } set { pipeline.session.isRunning = newValue } }
    var isPaused: Bool { pipeline.session.isPaused }
    var echoSuppressed: Bool { pipeline.session.echoSuppressed }
    var lastMeetingFolder: URL? { pipeline.session.lastMeetingFolder }
    var captureSnapshot: CaptureStatusSnapshot { pipeline.session.capture.snapshot() }
    var status: String { get { pipeline.session.status } set { pipeline.session.status = newValue } }
    var errorText: String? { get { pipeline.session.errorText } set { pipeline.session.errorText = newValue } }
    var modelNote: String { get { pipeline.session.modelNote } set { pipeline.session.modelNote = newValue } }
    var permissionHint: Bool { get { pipeline.session.permissionHint } set { pipeline.session.permissionHint = newValue } }
    var inputSilentWarning: String? { pipeline.session.inputSilentWarning }
    var inputLevel: Float { pipeline.session.inputLevel }
    var awaitingAuthorization: Bool { pipeline.session.awaitingAuthorization }
    var asrIssue: String? { get { pipeline.session.asrIssue } set { pipeline.session.asrIssue = newValue } }
    var asrDNSBroken: Bool { get { pipeline.session.asrDNSBroken } set { pipeline.session.asrDNSBroken = newValue } }
    var preparing: Bool { get { pipeline.session.preparing } set { pipeline.session.preparing = newValue } }
    var tap: SystemAudioTap? { get { pipeline.session.tap } set { pipeline.session.tap = newValue } }
    var feedTimer: Timer? { get { pipeline.session.feedTimer } set { pipeline.session.feedTimer = newValue } }
    var feedFile: AVAudioFile? { get { pipeline.session.feedFile } set { pipeline.session.feedFile = newValue } }
    var feedConv: AVAudioConverter? { get { pipeline.session.feedConv } set { pipeline.session.feedConv = newValue } }
    var feedDst: AVAudioFormat? { get { pipeline.session.feedDst } set { pipeline.session.feedDst = newValue } }
    var transcriber: ASRBackend? { get { pipeline.session.transcriber } set { pipeline.session.transcriber = newValue } }
    var asrFeed: ASRFeed { pipeline.session.asrFeed }
    var asrRouteText: String { pipeline.session.asrRouteText }
    var asrActivePlan: ASRPlan { get { pipeline.session.asrActivePlan } set { pipeline.session.asrActivePlan = newValue } }
    var asrSwitch: AutoFallbackSwitch { get { pipeline.session.asrSwitch } set { pipeline.session.asrSwitch = newValue } }
    var asrProbeAt: Date? { get { pipeline.session.asrProbeAt } set { pipeline.session.asrProbeAt = newValue } }
    var asrProbeNotes: Int { get { pipeline.session.asrProbeNotes } set { pipeline.session.asrProbeNotes = newValue } }
    var asrGeneration: Int { get { pipeline.session.asrGeneration } set { pipeline.session.asrGeneration = newValue } }
    var clockStart: AudioClockStart { pipeline.session.clockStart }
    var audioOffset: Double { pipeline.session.audioOffset }

    func start() {
        // 用户开始字幕会话：未完成的模型测速立即取消并释放临时服务，不抢资源。
        recommendation.cancelBenchmark()
        // 缺模型时先拦在启动前并说明去哪里装，不静默换模型或改运行模式。
        pipeline.session.asrIssue = nil
        if let issue = preStartModelIssue() {
            pipeline.session.status = "尚未就绪"
            pipeline.session.errorText = nil
            pipeline.session.asrIssue = issue
            return
        }
        pipeline.session.start()
    }
    func stop(reason: String = "未标注") { pipeline.session.stop(reason: reason) }
    func pause() { pipeline.session.pause() }
    func resume() { pipeline.session.resume() }
    func openMeetingFolder() { pipeline.session.openMeetingFolder() }
    func retryASR() { pipeline.session.retryASR() }
    func retryDownload() { pipeline.session.retryDownload() }
    func openNetworkSettings() { pipeline.session.openNetworkSettings() }
    func openLanguageSettings() { pipeline.session.openLanguageSettings() }
    func waitRemoteIfNeeded() async { await pipeline.session.waitRemoteIfNeeded() }
    func probeRemote() async { await pipeline.session.probeRemote() }
    func makeTranscriber(locale: Locale) -> StreamTranscriber { pipeline.session.makeTranscriber(locale: locale) }
    func makeBackend(_ plan: ASRPlan) async throws -> ASRBackend { try await pipeline.session.makeBackend(plan) }
    func switchASR(to plan: ASRPlan, reason: String) { pipeline.session.switchASR(to: plan, reason: reason) }
    func applyASRPlan(reason: String) { pipeline.session.applyASRPlan(reason: reason) }
    func desiredASRPlan() -> ASRPlan { pipeline.session.desiredASRPlan() }
    @discardableResult func useFallback(_ on: Bool) -> Bool { pipeline.session.useFallback(on) }
    func noteASRLatency(_ ms: Double) { pipeline.session.noteASRLatency(ms) }
    func tickRouting() { pipeline.session.tickRouting() }
    func prepareThenRun() async { await pipeline.session.prepareThenRun() }
    func prepareMachineChannel() async -> Bool { await pipeline.session.prepareMachineChannel() }

    // MARK: 屏上字幕（SubtitleStage）

    var currentSource: String { get { pipeline.stage.currentSource } set { pipeline.stage.currentSource = newValue } }
    var currentTarget: String { get { pipeline.stage.currentTarget } set { pipeline.stage.currentTarget = newValue } }
    var currentTargetState: TargetState { pipeline.stage.currentTargetState }
    var liveCaption: OverlayContent { pipeline.stage.liveCaption }
    var displayState: StageDisplayState { pipeline.stage.displayState }
    var currentOrigin: CaptureSourceTag? { get { pipeline.stage.currentOrigin } set { pipeline.stage.currentOrigin = newValue } }
    var previousOrigin: CaptureSourceTag? { get { pipeline.stage.previousOrigin } set { pipeline.stage.previousOrigin = newValue } }
    var laneCaptions: [CaptureSourceTag: LaneCaption] { pipeline.stage.displayedLanes }
    var previousSource: String { get { pipeline.stage.previousSource } set { pipeline.stage.previousSource = newValue } }
    var previousTarget: String { get { pipeline.stage.previousTarget } set { pipeline.stage.previousTarget = newValue } }
    var targetIsProvisional: Bool { get { pipeline.stage.targetIsProvisional } set { pipeline.stage.targetIsProvisional = newValue } }
    var previousTargetIsProvisional: Bool {
        get { pipeline.stage.previousTargetIsProvisional }
        set { pipeline.stage.previousTargetIsProvisional = newValue }
    }
    var previousProvisionalForOverlay: Bool { pipeline.stage.previousProvisionalForOverlay }
    var currentAsrMs: Double { get { pipeline.stage.currentAsrMs } set { pipeline.stage.currentAsrMs = newValue } }
    var currentMtMs: Double { get { pipeline.stage.currentMtMs } set { pipeline.stage.currentMtMs = newValue } }
    var lastFinalAsrMs: Double { pipeline.stage.lastFinalAsrMs }
    var lastFinalMtMs: Double { pipeline.stage.lastFinalMtMs }
    var previewSample: PreviewSample? { get { pipeline.stage.previewSample } set { pipeline.stage.previewSample = newValue } }
    var currentCommitted: Bool { get { pipeline.stage.currentCommitted } set { pipeline.stage.currentCommitted = newValue } }
    var fullShownAt: Double { get { pipeline.stage.fullShownAt } set { pipeline.stage.fullShownAt = newValue } }
    var holdTask: Task<Void, Never>? { get { pipeline.stage.holdTask } set { pipeline.stage.holdTask = newValue } }
    var holdGeneration: Int { get { pipeline.stage.holdGeneration } set { pipeline.stage.holdGeneration = newValue } }
    var progressiveLatencyMs: Double { pipeline.stage.progressiveLatencyMs }
    var progressiveRecorded: Bool { get { pipeline.stage.progressiveRecorded } set { pipeline.stage.progressiveRecorded = newValue } }
    var cueStartedAt: Double { get { pipeline.stage.cueStartedAt } set { pipeline.stage.cueStartedAt = newValue } }
    var endpointWaitLogged: Bool { get { pipeline.stage.endpointWaitLogged } set { pipeline.stage.endpointWaitLogged = newValue } }
    var endpointLongLogged: Bool { get { pipeline.stage.endpointLongLogged } set { pipeline.stage.endpointLongLogged = newValue } }
    var backlogAlpha: Double { pipeline.stage.backlogAlpha }

    var displayTarget: String { pipeline.stage.displayTarget }
    var displaySource: String { pipeline.stage.displaySource }
    var displayPreviousTarget: String { pipeline.stage.displayPreviousTarget }
    var displayPreviousSource: String { pipeline.stage.displayPreviousSource }

    func pushOverlayContent() { pipeline.stage.pushOverlayContent() }
    func showOverlay() { pipeline.stage.showOverlay() }
    func toggleOverlay() { pipeline.stage.toggleOverlay() }
    func previewOverlay(seconds: Double = 8) { pipeline.stage.previewOverlay(seconds: seconds) }
    func clearOnScreen() { pipeline.stage.clearOnScreen() }

    // MARK: 队列（SentenceQueue）

    var pending: [PendingSentence] { get { pipeline.queue.pending } set { pipeline.queue.pending = newValue } }
    var nextSentenceID: Int { get { pipeline.queue.nextSentenceID } set { pipeline.queue.nextSentenceID = newValue } }
    var currentSentenceID: Int? { get { pipeline.queue.currentSentenceID } set { pipeline.queue.currentSentenceID = newValue } }
    var previousSentenceID: Int? { get { pipeline.queue.previousSentenceID } set { pipeline.queue.previousSentenceID = newValue } }
    var currentSourceRevision: Int { get { pipeline.queue.currentSourceRevision } set { pipeline.queue.currentSourceRevision = newValue } }
    var currentTargetRevision: Int { get { pipeline.queue.currentTargetRevision } set { pipeline.queue.currentTargetRevision = newValue } }
    var previousSourceRevision: Int { get { pipeline.queue.previousSourceRevision } set { pipeline.queue.previousSourceRevision = newValue } }
    var previousTargetRevision: Int { get { pipeline.queue.previousTargetRevision } set { pipeline.queue.previousTargetRevision = newValue } }
    var shownSentenceID: Int? { get { pipeline.queue.shownSentenceID } set { pipeline.queue.shownSentenceID = newValue } }
    var queueTick: Task<Void, Never>? { get { pipeline.queue.queueTick } set { pipeline.queue.queueTick = newValue } }
    var pendingCount: Int { pipeline.queue.pendingCount }
    var lastCommittedSource: String { get { pipeline.queue.lastCommittedSource } set { pipeline.queue.lastCommittedSource = newValue } }
    var lastCommittedAt: Double { get { pipeline.queue.lastCommittedAt } set { pipeline.queue.lastCommittedAt = newValue } }
    var lastSettledRangeEnd: Double { get { pipeline.queue.lastSettledRangeEnd } set { pipeline.queue.lastSettledRangeEnd = newValue } }
    var lastSettledText: String { get { pipeline.queue.lastSettledText } set { pipeline.queue.lastSettledText = newValue } }
    var recentCommits: [(source: String, key: String, at: Double)] {
        get { pipeline.queue.recentCommits } set { pipeline.queue.recentCommits = newValue }
    }

    static var backlogThreshold: Int { SentenceQueue.backlogThreshold }
    static var backlogAlphaValue: Double { SentenceQueue.backlogAlphaValue }
    static var queueTranslateTimeout: Double { SentenceQueue.queueTranslateTimeout }
    static var queueMachineFallbackTimeout: Double { SentenceQueue.queueMachineFallbackTimeout }
    static var queueTickInterval: Double { SentenceQueue.queueTickInterval }
    static var duplicateWindow: Double { SentenceQueue.duplicateWindow }
    static var recentCommitLimit: Int { SentenceQueue.recentCommitLimit }
    static var shortRewriteMaxChars: Int { SentenceQueue.shortRewriteMaxChars }

    func isRecentCommitted(_ source: String) -> Bool { pipeline.queue.isRecentCommitted(source) }
    func noteCommitted(_ source: String) { pipeline.queue.noteCommitted(source) }
    func isRepeatedSettled(_ text: String, rangeEnd: Double) -> Bool {
        pipeline.queue.isRepeatedSettled(text, rangeEnd: rangeEnd)
    }
    func enqueueSettled(_ text: String, translate: Bool = true, presetTarget: String? = nil, verify: Bool = true) {
        pipeline.queue.enqueueSettled(text, translate: translate, presetTarget: presetTarget, verify: verify)
    }
    func completePending(id: Int, target: String, revision: Int? = nil) {
        pipeline.queue.completePending(id: id, target: target, revision: revision)
    }
    func advanceQueue() { pipeline.queue.advanceQueue() }
    func machineFallbackForQueueHead(id: Int) async { await pipeline.queue.machineFallbackForQueueHead(id: id) }
    func refreshBacklog() { pipeline.queue.refreshBacklog() }

    // MARK: 翻译请求与补翻（TranslationDispatcher）

    var lastFire: Double { get { pipeline.dispatcher.lastFire } set { pipeline.dispatcher.lastFire = newValue } }
    var lastTranslated: String { get { pipeline.dispatcher.lastTranslated } set { pipeline.dispatcher.lastTranslated = newValue } }
    var busy: Bool { get { pipeline.dispatcher.busy } set { pipeline.dispatcher.busy = newValue } }
    var finishInflight: Set<String> { get { pipeline.dispatcher.finishInflight } set { pipeline.dispatcher.finishInflight = newValue } }
    var finishSettled: Set<String> { get { pipeline.dispatcher.finishSettled } set { pipeline.dispatcher.finishSettled = newValue } }
    var previewCache: [String: String] { get { pipeline.dispatcher.previewCache } set { pipeline.dispatcher.previewCache = newValue } }
    var completionTries: Int { get { pipeline.dispatcher.completionTries } set { pipeline.dispatcher.completionTries = newValue } }
    var lastCompletionAt: Double { get { pipeline.dispatcher.lastCompletionAt } set { pipeline.dispatcher.lastCompletionAt = newValue } }
    var animProbeActive: Bool { get { pipeline.dispatcher.animProbeActive } set { pipeline.dispatcher.animProbeActive = newValue } }

    func requestTranslation(_ text: String, arrival: Double, audioEnd: Double, final: Bool,
                            sentenceID: Int? = nil, revision: Int? = nil) {
        pipeline.requestTranslation(text, arrival: arrival, audioEnd: audioEnd, final: final,
                                    sentenceID: sentenceID, revision: revision)
    }
    func finishTranslate(_ text: String, sentenceID: Int? = nil, revision: Int? = nil) {
        pipeline.dispatcher.finishTranslate(text, sentenceID: sentenceID, revision: revision)
    }
    func cachedTranslation(for text: String) -> String? { pipeline.dispatcher.cachedTranslation(for: text) }
    func maybeCompleteOnScreen() { pipeline.dispatcher.maybeCompleteOnScreen() }

    // MARK: 朗读（SpeechController）

    var speech: SpeechOutput { speechOutput }
    var spokenText: String { get { pipeline.speech.spokenText } set { pipeline.speech.spokenText = newValue } }
    var lastSpeakAt: Double { get { pipeline.speech.lastSpeakAt } set { pipeline.speech.lastSpeakAt = newValue } }
    static var speakFirstChars: Int { SpeechController.speakFirstChars }
    static var speakChunkChars: Int { SpeechController.speakChunkChars }
    static var speakMinGap: Double { SpeechController.speakMinGap }
    func speakIncrementally() { pipeline.speech.speakIncrementally() }
    func unspokenTail(of dst: String) -> String { pipeline.speech.unspokenTail(of: dst) }

    // MARK: 历史记录（CueRecorder）

    var cues: [Cue] { get { pipeline.recorder.cues } set { pipeline.recorder.cues = newValue } }
    static var maxCuesInMemory: Int { CueRecorder.maxCuesInMemory }
    func updateCueTarget(_ idx: Int, _ target: String) { pipeline.recorder.updateCueTarget(idx, target) }
    func enqueueForRecord(text: String, target: String) { pipeline.recorder.enqueueForRecord(text: text, target: target) }
    func translateForRecord(_ text: String) async -> String? { await pipeline.recorder.translateForRecord(text) }
    func recordCue(source: String, target: String) { pipeline.recorder.recordCue(source: source, target: target) }
    func backfillHistory(text: String, target: String, sentenceID: Int? = nil, revision: Int? = nil,
                         replaceExisting: Bool = false) {
        pipeline.recorder.backfillHistory(text: text, target: target, sentenceID: sentenceID,
                                          revision: revision, replaceExisting: replaceExisting)
    }

    // MARK: 过程验证（ProcessGateAdapter）

    var processVerification: ProcessVerificationLog { pipeline.gate.processVerification }
    var processReviewer: ProcessReviewer { pipeline.gate.processReviewer }
    var reviewScheduledKeys: Set<String> { get { pipeline.gate.reviewScheduledKeys } set { pipeline.gate.reviewScheduledKeys = newValue } }
    var reviewIndexCounter: Int { get { pipeline.gate.reviewIndexCounter } set { pipeline.gate.reviewIndexCounter = newValue } }
    func resetReviewBudgetForProbe() { pipeline.gate.reviewBudget.reset() }
    var procProgRejectLogged: Set<String> { get { pipeline.gate.procProgRejectLogged } set { pipeline.gate.procProgRejectLogged = newValue } }

    func applyProcessRecognition(_ text: String) -> String? { pipeline.gate.applyProcessRecognition(text) }
    func processSegGate(_ text: String) -> ProcSegGate { pipeline.gate.processSegGate(text) }
    func processProgressiveGate(source: String, draft: String, sentenceID: Int?) -> String? {
        pipeline.gate.processProgressiveGate(source: source, draft: draft, sentenceID: sentenceID)
    }
    func processVerifiedFinal(source: String, translation: String, elapsed: Double,
                              countChecked: Bool = true,
                              retranslate: ((String) async -> (String, Double)?)? = nil,
                              fallback: ((String) async -> String?)? = nil) async -> (text: String, elapsed: Double, flagged: Bool, degraded: Bool) {
        await pipeline.gate.processVerifiedFinal(source: source, translation: translation, elapsed: elapsed,
                                                 countChecked: countChecked, retranslate: retranslate, fallback: fallback)
    }
    func endpointVerificationPlan(quiet: Double, ended: Bool, elapsed: Double) -> (deferNote: String?, longNote: String?) {
        pipeline.endpointVerificationPlan(quiet: quiet, ended: ended, elapsed: elapsed)
    }
    func installProcessReviewerWiring() { pipeline.installProcessReviewerWiring() }
    var reviewAllowedNow: Bool { pipeline.gate.reviewAllowedNow }
    func scheduleTranslationReview(source: String, translation: String, sentenceID: Int?,
                                  revision: Int?, ruleFlagged: Bool) {
        pipeline.gate.scheduleTranslationReview(source: source, translation: translation, sentenceID: sentenceID,
                                                revision: revision, ruleFlagged: ruleFlagged)
    }
    @discardableResult
    func adoptReviewedTranslation(source: String, translation: String, fixed: String,
                                  sentenceID: Int?, revision: Int?) -> (screen: Bool, history: Bool) {
        pipeline.gate.adoptReviewedTranslation(source: source, translation: translation, fixed: fixed,
                                               sentenceID: sentenceID, revision: revision)
    }

    // MARK: 模型资产（ModelAssetService）

    var models: LocalModelManager { pipeline.modelAsset.models }
    var offlineSummary: OfflineAssetSummary? { pipeline.modelAsset.offlineSummary }
    var offlineCheck: String { pipeline.modelAsset.offlineCheck }
    var offlineChecking: Bool { pipeline.modelAsset.offlineChecking }
    var localModelFiles: [LocalModelFile] { pipeline.modelAsset.localModelFiles }
    var translationConfig: TranslationSession.Configuration? {
        get { pipeline.modelAsset.translationConfig } set { pipeline.modelAsset.translationConfig = newValue }
    }
    func refreshTranslationConfig() { pipeline.modelAsset.refreshTranslationConfig() }
    func checkPairStatus() async { await pipeline.modelAsset.checkPairStatus() }
    func refreshOfflineInfo() { pipeline.modelAsset.refreshOfflineInfo() }
    func refreshLocalModelFiles() { pipeline.modelAsset.refreshLocalModelFiles() }
    func checkOfflineModels() async { await pipeline.modelAsset.checkOfflineModels() }

    // MARK: 编排（PipelineCoordinator）

    @discardableResult func swapLanguages() -> Bool { pipeline.swapLanguages() }
    func applyTranslationMode() { pipeline.applyTranslationMode() }
    var routingPolicy: FallbackPolicy { pipeline.routingPolicy }
    var routingStatusText: String { pipeline.routingStatusText }
    func applyRoutingConfig() { pipeline.applyRoutingConfig() }
    func selectModel(transformer: ASRTransformerModel? = nil, fallback: ASRFallbackModel? = nil) {
        pipeline.selectModel(transformer: transformer, fallback: fallback)
    }
    @discardableResult func useTranslateFallback(_ on: Bool) -> Bool { pipeline.useTranslateFallback(on) }
    func clearHistory() { pipeline.clearHistory() }
    func startEndpoint() { pipeline.startEndpoint() }
    func tickEndpoint() { pipeline.tickEndpoint() }
    var endpointSentenceSilence: Double { pipeline.endpointSentenceSilence }
    static var endpointSilence: Double { EndpointSplitter.endpointSilence }
    static var maxCueAge: Double { EndpointSplitter.maxCueAge }
    static func endsSentence(_ s: String) -> Bool { EndpointSplitter.endsSentence(s) }
    func pushCurrentUp() { pipeline.pushCurrentUp() }
    func commitCurrent(final: Bool, announce: Bool = true, leaveOnScreen: Bool = false,
                       recordHistory: Bool = true, performScreenTransition: Bool = true) {
        pipeline.commitCurrent(final: final, announce: announce, leaveOnScreen: leaveOnScreen,
                               recordHistory: recordHistory, performScreenTransition: performScreenTransition)
    }
    func handle(_ event: ASREvent) { pipeline.handle(event) }
    func warmUpEngine() { pipeline.warmUpEngine() }

    // MARK: 文本比较 / 日志

    func isNearDuplicate(_ a: String, _ b: String) -> Bool { CueText.isNearDuplicate(a, b) }
    static func normalizedForCompare(_ s: String) -> String { CueText.normalizedForCompare(s) }
    static func matchesSameCue(_ requested: String, _ displayed: String) -> Bool {
        CueText.matchesSameCue(requested, displayed)
    }
    static func editDistance(_ a: [Character], _ b: [Character]) -> Int { CueText.editDistance(a, b) }

    func trace(_ s: String) { RuntimeClock.trace(s) }
    func now() -> Double { RuntimeClock.now() }
    var latencySummary: String { pipeline.stage.latencySummaryText }
}


@MainActor
extension AppModel {
    var sessionStartedAt: Date { pipeline.session.sessionStartedAt }
    var menuBarStatusSymbol: String {
        if errorText != nil { return "exclamationmark.triangle.fill" }
        // 运行中一律实心气泡；暂停用 pause.circle；错误优先警示三角（文档：菜单栏图标跟随状态）。
        if isRunning {
            if isPaused { return "pause.circle" }
            return "captions.bubble.fill"
        }
        return "captions.bubble"
    }
}
