import AppKit
import AVFoundation
import Combine
import Foundation
import RTCore
import RTModel
import RTASR
import RTTranslation
import RTVerify
import RTStyle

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
public final class SessionController: ObservableObject {

    public let settings: SettingsStore
    public let engine: TranslationEngine
    public let modelAsset: ModelAssetService

    // 由 PipelineCoordinator.init 装配
    public var splitter: EndpointSplitter!
    public var queue: SentenceQueue!
    public var dispatcher: TranslationDispatcher!
    public var stage: SubtitleStage!
    public var speech: SpeechController!
    weak var coordinator: PipelineCoordinator?

    /// 文件回放探针（RTCAP_FEEDWAV）的入口在 AppModel 的探针扩展里，这里只留回调。
    public var onBeginFileFeed: ((String) -> Void)?

    @Published public var isRunning = false
    @Published public var isPaused = false
    @Published public var echoSuppressed = false
    @Published public var lastMeetingFolder: URL?
    @Published public var status = "未启动"
    @Published public var errorText: String?
    @Published public var modelNote = ""
    @Published public var permissionHint = false
    /// P2-6：连续 8s 未检测到有效输入/ASR 输出时的可见提示（主窗口横幅显示）。
    @Published public var inputSilentWarning: String?
    /// P2-6：最近音频回调的归一化输入电平 0…1（可选电平条）。
    @Published public var inputLevel: Float = 0
    /// P2-6：采集启动等待系统授权/首次 mic 授权时，界面显示“等待系统授权…”。
    @Published public var awaitingAuthorization = false
    /// 语音模型缺失时的说明;非 nil 即表示识别这一关过不去
    @Published public var asrIssue: String?
    @Published public var asrDNSBroken = false

    public var tap: SystemAudioTap?
    /// 验收探针 RTCAP_FEEDWAV 用的文件回放状态（不走系统 tap，不触发 TCC 弹窗）
    public var feedTimer: Timer?
    public var feedFile: AVAudioFile?
    public var feedConv: AVAudioConverter?
    public var feedDst: AVAudioFormat?
    /// 当前识别后端（本地 Qwen3-ASR / SenseVoice / Zipformer，或 RTCore 的系统识别）
    public var transcriber: ASRBackend?
    /// tap 回调（音频线程）只认这个盒子；切后端时主线程换引用，不打断采集
    public let asrFeed = ASRFeed()
    /// 识别侧：当前在用的识别后端（界面显示）
    @Published public private(set) var asrRouteText = "未启动"
    /// 识别侧：当前在用的识别后端
    public var asrActivePlan: ASRPlan = .none {
        didSet { asrRouteText = asrActivePlan == .none ? "未启动" : asrActivePlan.label }
    }
    /// 识别侧自动兜底状态机（只 auto_fallback 用）
    public var asrSwitch = AutoFallbackSwitch(side: "识别", policy: .default)
    /// 试切开始的时刻 / 试切后收到过几条结果（超过 12s 一条都没有 → 判失败回兜底）
    public var asrProbeAt: Date?
    public var asrProbeNotes = 0
    /// 后端切换代号：准备新后端期间又切了一次，就丢掉旧的那次
    public var asrGeneration = 0
    /// 启动流程去重:prepare 期间 isRunning 还是 false,不加这个会被重复触发
    public var preparing = false
    public let clockStart = AudioClockStart()
    /// 暂停累计秒数：音频采样时钟不含暂停时段，计算 ASR 延迟时必须从 wall clock 中扣除。
    public var pausedAccumulated: Double = 0
    public var pausedAt: Double?
    public var audioOffset: Double {
        guard let first = clockStart.date else { return RuntimeClock.now() }
        let clockStartOffset = first.timeIntervalSince(RuntimeClock.startedAt)
        return LatencyClock.activeAudioOffset(clockStartOffset: clockStartOffset,
                                              pausedSeconds: pausedAccumulated)
    }

    /// 采集编排（采集源 / 混音 / 回声门 / 会议录音记录）
    public let capture: CaptureSession
    /// 会话开始时间（会议停止统计时长用）
    public var sessionStartedAt = Date()

    // MARK: 识别存活观测（B-1.2：纯监控/告警观测器，不承担断句业务恢复）
    // 断句恢复由 B-0 状态机（reconcile）负责；这里只在“采集有人声但 >4s 无任何原始 ASR 输出”时写告警日志。
    public private(set) var asrWatchdogStage = 0       // 0=正常/未告警，1=已告警
    public private(set) var asrWatchdogAlerts = 0
    public private(set) var asrWatchdogLastAction = "" // alert / recovered
    /// 可注入时钟/活动（单测用；生产默认走真实 capture + 桥）
    public var watchdogClock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    public var watchdogActivityProvider: (() -> (buffers: Int, lastVoiceUptime: TimeInterval)?)?
    public var watchdogLevelProvider: (() -> Float)?
    /// 可注入：桥进程意外退出后的自动重启动作（单测用；生产默认走 restartRecognitionBridge）
    public var bridgeAutoRestartAction: ((CaptureSourceTag?, String) -> Void)?
    /// B2：桥端前瞻健康信号计数与最近一次信号（观测/复核压力使用）。
    public private(set) var asrHealthEventCount = 0
    public private(set) var asrHealthSlowStreak = 0
    public private(set) var lastASRHealthAt: TimeInterval = 0
    public private(set) var lastASRHealthDecodeMs: Double = 0
    public private(set) var lastASRHealthBudgetMs: Double = 0
    public private(set) var asrWatchdogRecoveries = 0
    private var lastWatchdogRecoveryAt: TimeInterval = 0
    /// B2 容量准入：16GB 级机器上 1.7B 降为 0.6B 的显式说明（设置里的 asrTransformerModel 不改）。
    public private(set) var asrCapacityAdmissionNote: String?
    /// B2：运行中前瞻健康信号触发容量降级时的测试/探针注入动作。
    public var asrCapacityDowngradeAction: ((ASRPlan, String) -> Void)?
    public private(set) var asrCapacityDowngraded = false
    private var asrOverloadEvents = 0
    private var asrOverloadWindowStart: TimeInterval = 0
    public static let capacityDowngradeEventThreshold = 2
    public static let capacityDowngradeWindowSeconds: TimeInterval = 60
    /// B2：看门狗首次 4s 告警；持续无输出达 12s 才执行有界恢复（自然句间停顿 4–8s 不误重启桥），
    /// 恢复后仍无输出每 8s 重试一次。
    public static let watchdogRecoveryStallSeconds: Double = 12.0
    public static let watchdogRecoveryInterval: Double = 8.0
    /// P2-6：麦克风授权检查/请求可注入（单测用；生产走系统 API）。
    public var micAuthorizationStatusProvider: () -> AVAuthorizationStatus = { MicrophoneCapture.authorizationStatus() }
    public var micAccessRequester: () async -> Bool = { await MicrophoneCapture.requestAccess() }
    /// P2-6：连续无有效声音/ASR 输出的阈值（秒；交接文档拍板 8s）。
    public static let inputSilentThreshold: Double = 8.0
    public static let inputSilentWarningText = "未检测到声音 · 请确认播放器未暂停/静音，或系统音频权限已开启"
    private var lastASROutputUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    private var lastAudibleUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    private var inputTrackingActive = false
    private var lastWatchdogBuffers = 0
    private var lastWatchdogBuffersAt: TimeInterval = ProcessInfo.processInfo.systemUptime
    private var bridgeAutoRestartAt: [String: TimeInterval] = [:]
    /// 每个进程首次启动时，系统音频 tap 授权可能弹窗/阻塞；首次先显示“等待系统授权…”，成功后置 true。
    private var systemAudioPermissionConfirmed = false

    public init(settings: SettingsStore, engine: TranslationEngine, modelAsset: ModelAssetService,
                speechLight: TTSActivityLight? = nil) {
        self.settings = settings
        self.engine = engine
        self.modelAsset = modelAsset
        self.capture = CaptureSession(settings: settings, speechLight: speechLight)
        let feedBox = asrFeed
        self.capture.feed = { buffer, tag in
            if tag == nil {
                feedBox.ingest(buffer)
            } else if let tag {
                self.routeLaneBuffer(buffer, origin: tag)
            }
        }
        self.capture.laneSink = { [weak self] buffer, tag in
            guard let self else { return }
            let origin = tag
            DispatchQueue.main.async {
                self.routeLaneBuffer(buffer, origin: origin)
            }
        }
        let clock = clockStart
        self.capture.clockMark = { clock.mark() }
        self.capture.onEchoSuppressed = { [weak self] on in
            DispatchQueue.main.async { self?.echoSuppressed = on }
        }
        self.capture.onWriteError = { [weak self] msg in
            DispatchQueue.main.async { self?.errorText = msg }
        }
        settings.onCaptureSettingChange = { [weak self] name, value in
            self?.handleCaptureSettingChange(name: name, value: value)
        }
        SubtitleLog.shared.onAppend = { [weak self] row, date, source, target, origin, markID in
            self?.capture.writer?.appendCue(logRow: row, at: date, source: source, target: target,
                                            origin: origin, markID: markID)
        }
        SubtitleLog.shared.onUpdateTarget = { [weak self] row, target in
            self?.capture.writer?.updateTarget(logRow: row, target: target)
        }
        SubtitleLog.shared.onReplaceRow = { [weak self] row, source, target in
            self?.capture.writer?.replaceRow(logRow: row, source: source, target: target)
        }
        let now = ProcessInfo.processInfo.systemUptime
        lastASROutputUptime = now
        lastWatchdogBuffersAt = now
    }

    // MARK: 识别存活看门狗（P0-3）

    /// 会话开始/继续/停止时重置：从当前时刻重新计 4 秒，清空阶段计数。
    public func resetASRWatchdog() {
        let now = watchdogClock()
        lastASROutputUptime = now
        lastAudibleUptime = now
        inputTrackingActive = false
        inputSilentWarning = nil
        inputLevel = 0
        asrWatchdogStage = 0
        lastWatchdogBuffers = 0
        lastWatchdogBuffersAt = now
        lastWatchdogRecoveryAt = 0
    }

    /// 收到任何原始 ASR partial/final（含 history-gate 拒收前）就刷新存活时间并结束告警态。
    public func noteASROutput() {
        let now = watchdogClock()
        lastASROutputUptime = now
        lastAudibleUptime = now
        if inputSilentWarning != nil {
            inputSilentWarning = nil
            Log.write("watchdog: 识别恢复输出 → 清除未检测到声音提示")
        }
        if asrWatchdogStage != 0 {
            Log.write("watchdog: 识别恢复输出（监控告警结束）")
            asrWatchdogStage = 0
            asrWatchdogLastAction = "recovered"
        }
    }

    /// 识别链路是否正在产出/解码（1.2s 内有原始 ASR 输出）。
    /// 复核等后台推理据此让路，避免和 ASR/翻译抢统一内存与 GPU。
    public var isSpeechActive: Bool {
        guard isRunning, !isPaused else { return false }
        return watchdogClock() - lastASROutputUptime < 1.2
    }

    /// 0.25s 巡检一次（EndpointSplitter tick 调用）：B-1.2 纯监控/告警观测器。
    /// 采集运行中、音频缓冲在增长且最近有高于人声下限的能量，但 >4s 没有任何原始 ASR 输出
    /// （含 history-gate 拒收前的 partial/final）→ 写一条 watchdog 告警日志；
    /// 不再发送 resync / 不重启识别桥 / 不重启采集（断句恢复由 B-0 reconcile 状态机负责）。
    public func tickASRWatchdog() {
        let now = watchdogClock()
        let activity: (buffers: Int, lastVoiceUptime: TimeInterval)?
        let level: Float
        if let provider = watchdogActivityProvider {
            let act = provider()
            activity = act
            if let levelProvider = watchdogLevelProvider {
                level = levelProvider()
            } else {
                let recent = (act?.lastVoiceUptime ?? 0) > 0 && now - (act?.lastVoiceUptime ?? 0) <= 3.0
                level = recent ? 0.5 : 0
            }
        } else {
            let feedActive = feedTimer != nil
            guard isRunning, !isPaused, capture.active || feedActive else {
                if inputSilentWarning != nil || inputTrackingActive || inputLevel > 0 {
                    inputSilentWarning = nil
                    inputTrackingActive = false
                    inputLevel = 0
                }
                return
            }
            if capture.active {
                let snap = capture.audioActivitySnapshot()
                activity = (snap.systemBuffers + snap.micBuffers, snap.lastVoiceUptime)
                level = snap.inputLevel
            } else {
                // RTCAP_FEEDWAV 文件回放：没有采集缓冲统计，仍按 8s 静默规则提示。
                activity = (0, -1)
                level = 0
            }
        }

        // P2-6：运行中连续 8s 无有效人声/ASR 输出 → 可见“未检测到声音”提示；恢复声音/输出后 1 个 tick 内清除。
        if isRunning && !isPaused {
            if !inputTrackingActive {
                inputTrackingActive = true
                lastAudibleUptime = now
            }
            if let activity, activity.lastVoiceUptime > 0, now - activity.lastVoiceUptime <= 3.0 {
                lastAudibleUptime = max(lastAudibleUptime, activity.lastVoiceUptime)
            }
            inputLevel = max(0, min(1, level))
            let silentFor = now - lastAudibleUptime
            if silentFor >= Self.inputSilentThreshold {
                if inputSilentWarning == nil {
                    inputSilentWarning = Self.inputSilentWarningText
                    Log.write("watchdog: 未检测到声音 8s（无有效输入/ASR 输出）→ 显示未检测到声音提示")
                }
            } else if inputSilentWarning != nil {
                inputSilentWarning = nil
                Log.write("watchdog: 检测到输入恢复 → 清除未检测到声音提示")
            }
        } else if inputSilentWarning != nil || inputTrackingActive || inputLevel > 0 {
            inputSilentWarning = nil
            inputTrackingActive = false
            inputLevel = 0
        }

        guard let activity, activity.buffers > 0 else { return }
        if activity.buffers != lastWatchdogBuffers {
            lastWatchdogBuffers = activity.buffers
            lastWatchdogBuffersAt = now
        }
        let buffersGrowing = now - lastWatchdogBuffersAt <= 1.0
        let voiceRecent = activity.lastVoiceUptime > 0 && now - activity.lastVoiceUptime <= 3.0
        guard buffersGrowing, voiceRecent else {
            // 没在持续收到音频或最近没有有效人声：不触发；从此刻重新计 4 秒，避免沉默后误报。
            asrWatchdogStage = 0
            lastASROutputUptime = now
            return
        }
        if now - lastASROutputUptime < 4.0 {
            if asrWatchdogStage != 0 {
                Log.write("watchdog: 识别恢复输出，监控告警结束")
                asrWatchdogStage = 0
            }
            return
        }
        if asrWatchdogStage == 0 {
            asrWatchdogStage = 1
            asrWatchdogAlerts += 1
            asrWatchdogLastAction = "alert"
            Log.write("watchdog: 识别无输出 4s → 监控告警（持续 ≥\(Int(Self.watchdogRecoveryStallSeconds))s 将执行有界恢复）")
        }
        // B2：有界恢复。同步 MLX decode 卡住时断句状态机没有机会运行，必须由资源监督层重启/切换；
        // 但 4–8s 自然停顿不重启（避免误伤），持续无输出 ≥12s 才恢复；仍无输出则每 8s 重试一次。
        guard now - lastASROutputUptime >= Self.watchdogRecoveryStallSeconds else { return }
        if lastWatchdogRecoveryAt == 0 || now - lastWatchdogRecoveryAt >= Self.watchdogRecoveryInterval {
            lastWatchdogRecoveryAt = now
            Log.write("watchdog: 识别持续无输出 ≥\(Int(Self.watchdogRecoveryStallSeconds))s → 执行有界恢复")
            performASRWatchdogRecovery(reason: "看门狗识别持续无输出 \(Int(Self.watchdogRecoveryStallSeconds))s")
        }
    }

    /// B2 看门狗恢复动作（资源生命周期层，不碰断句状态机）：
    /// - autoFallback 且当前是 Transformer：立即用前瞻过载迁移切到兜底识别（SenseVoice 等），不等结果返回；
    /// - 固定 transformer / fallbackOnly：重启当前本地识别桥（先强制结束可能卡在 decode 的旧桥，再 prepare 新桥）。
    public func performASRWatchdogRecovery(reason: String) {
        guard isRunning, !isPaused else { return }
        if settings.runMode == .autoFallback, asrActivePlan.isTransformer {
            let tr = asrSwitch.notePredictiveOverload(reason: "\(reason)（看门狗）")
            if case .toFallback(let why) = tr {
                RuntimeClock.trace("fallback: " + why)
                asrProbeAt = nil
                asrWatchdogRecoveries += 1
                asrWatchdogLastAction = "fallback"
                Log.write("watchdog: 已触发有界恢复 → 识别切兜底（\(settings.asrFallbackModel.label)）")
                applyASRPlan(reason: "看门狗恢复")
            }
            return
        }
        let isLocalPlan: Bool
        if asrActivePlan.isTransformer {
            isLocalPlan = true
        } else if case .fallback(let m) = asrActivePlan, m != .system {
            isLocalPlan = true
        } else {
            isLocalPlan = false
        }
        guard isLocalPlan else {
            // 非本地识别桥（系统识别）没有子进程可重启，保留告警即可。
            return
        }
        asrWatchdogRecoveries += 1
        asrWatchdogLastAction = "restart"
        if let action = bridgeAutoRestartAction {
            action(nil, reason)
            return
        }
        if let local = transcriber as? LocalASRBackend {
            // 旧桥若卡在同步 decode，SIGTERM 可能无效：先强制终止（1s 后 SIGKILL），再 prepare 新桥。
            local.forceTerminate()
            restartRecognitionBridge(origin: nil, reason: reason)
        }
    }

    /// 诊断/探针用：向当前所有本地识别桥发 resync 指令（不参与自动看门狗恢复）。
    public func requestASRResync() {
        if let lanes = coordinator?.lanes, !lanes.isEmpty {
            for lane in lanes.values { lane.backend?.requestResync() }
        } else {
            transcriber?.requestResync()
        }
    }

    /// 重建识别桥（P0-3）：prepare 新进程成功后才切换 feed 并 finish 旧进程，音频不中断。
    public func restartRecognitionBridge(origin: CaptureSourceTag?, reason: String) {
        let gen = asrGeneration
        let key = origin?.rawValue ?? "main"
        if let origin {
            guard let lane = coordinator?.lanes[origin], let old = lane.backend else { return }
            guard old is LocalASRBackend else {
                Log.write("watchdog: 当前 \(key) 非本地识别桥，跳过重启")
                return
            }
            let plan = lane.plan == .none ? desiredASRPlan() : lane.plan
            Task { @MainActor in
                do {
                    let b = try await self.makeBackend(plan, origin: origin)
                    guard gen == self.asrGeneration,
                          let current = self.coordinator?.lanes[origin],
                          current.backend === old else { b.finish(); return }
                    current.replaceBackend(b, plan: plan)
                    if self.errorText?.contains("本地识别进程提前退出") == true { self.errorText = nil }
                    Log.write("watchdog: 已重启 \(key) 识别桥（\(reason)）")
                } catch {
                    Log.write("watchdog: 重启 \(key) 识别桥失败 \(error)")
                }
            }
            return
        }
        guard let old = transcriber else { return }
        guard old is LocalASRBackend else {
            Log.write("watchdog: 当前主识别非本地桥，跳过重启")
            return
        }
        let plan = asrActivePlan == .none ? desiredASRPlan() : asrActivePlan
        Task { @MainActor in
            do {
                let b = try await self.makeBackend(plan, origin: nil)
                guard gen == self.asrGeneration, self.transcriber === old else { b.finish(); return }
                self.transcriber = b
                self.asrFeed.set(b)
                self.asrActivePlan = plan
                old.finish()
                if self.errorText?.contains("本地识别进程提前退出") == true { self.errorText = nil }
                Log.write("watchdog: 已重启识别桥（\(reason)）")
            } catch {
                Log.write("watchdog: 重启识别桥失败 \(error)")
            }
        }
    }

    /// 桥进程非用户停止而退出/EOF（handleExit 发出的 failure）：自动重启并重连（2 秒内去重）。
    @discardableResult
    public func scheduleBridgeAutoRestart(origin: CaptureSourceTag?, reason: String) -> Bool {
        guard isRunning else { return false }
        let key = origin?.rawValue ?? "main"
        let now = watchdogClock()
        if let last = bridgeAutoRestartAt[key], now - last < 2.0 { return false }
        if let origin {
            guard coordinator?.lanes[origin]?.backend != nil else { return false }
        } else {
            guard transcriber != nil else { return false }
        }
        bridgeAutoRestartAt[key] = now
        Log.write("watchdog: 桥进程退出（\(reason)）→ 自动重启识别桥 [\(key)]")
        if let action = bridgeAutoRestartAction {
            action(origin, reason)
        } else {
            restartRecognitionBridge(origin: origin, reason: "桥进程退出自动重启")
        }
        return true
    }

    /// P0-3.2：识别桥事件入口——子进程非用户停止退出时先安排自动重启，再交给流水线处理。
    public func routeASREvent(_ ev: ASREvent, origin: CaptureSourceTag? = nil) {
        if case .failure(let msg) = ev, msg.contains("本地识别进程提前退出") {
            _ = scheduleBridgeAutoRestart(origin: origin, reason: msg)
        }
        coordinator?.handle(ev, origin: origin)
    }

    /// 分开识别：把某一路缓冲送到对应车道（第二步实现；未开时忽略）。
    public func routeLaneBuffer(_ buffer: AVAudioPCMBuffer, origin: CaptureSourceTag) {
        coordinator?.handleLaneBuffer(buffer, origin: origin)
    }

    // MARK: 识别侧路由

    /// 识别侧：手动切到兜底识别（true）/ 切回 Transformer 识别（false）。
    /// 只在 auto_fallback 模式有效（fallback_only / transformer 是固定模式，返回 false）。
    @discardableResult
    public func useFallback(_ on: Bool) -> Bool {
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
    public func desiredASRPlan() -> ASRPlan {
        switch settings.runMode {
        case .fallbackOnly: return .fallback(settings.asrFallbackModel)
        case .transformer: return .transformer(settings.asrTransformerModel)
        case .autoFallback:
            return asrSwitch.phase == .fallback ? .fallback(settings.asrFallbackModel) : .transformer(settings.asrTransformerModel)
        }
    }

    /// 识别侧跑起来之后：目标后端和当前不一致就切。
    public func applyASRPlan(reason: String) {
        guard isRunning else { return }
        let plan = desiredASRPlan()
        guard plan != asrActivePlan else { return }
        switchASR(to: plan, reason: reason)
    }

    /// 建一个识别后端（系统 SpeechTranscriber 或本地桥 Qwen3-ASR / SenseVoice / Zipformer），prepare 完才返回。
    public func makeBackend(_ plan: ASRPlan, origin: CaptureSourceTag? = nil) async throws -> ASRBackend {
        if case .fallback(.system) = plan {
            // 系统识别：复用 makeTranscriber（唯一构造点，事件已在闭包里转成 ASREvent → handle）。
            // 不起 Python 子进程；RTCore.StreamTranscriber 原样使用。
            RuntimeClock.trace("asr: 系统识别 SpeechTranscriber locale=\(settings.sourceLocale) origin=\(origin?.rawValue ?? "main")")
            let b = makeTranscriber(locale: Locale(identifier: settings.sourceLocale), origin: origin)
            try await b.prepare()
            return b
        }
        guard let kind = LocalASRBackend.Kind(plan) else {
            throw LocalASRBackend.LocalASRError.missingModel("未指定识别后端")
        }
        weak var reportingBackend: LocalASRBackend?
        let b = LocalASRBackend(kind: kind, locale: settings.sourceLocale, clockStart: clockStart,
                                onEvent: { [weak self] ev in
                                    Task { @MainActor in self?.routeASREvent(ev, origin: origin) }
                                },
                                onLatency: { [weak self] ms in
                                    Task { @MainActor in
                                        guard let self, let reportingBackend,
                                              self.isActiveBackend(reportingBackend, origin: origin) else { return }
                                        self.noteASRLatency(ms, origin: origin)
                                    }
                                },
                                onHealth: { [weak self] health in
                                    Task { @MainActor in
                                        guard let self, let reportingBackend,
                                              self.isActiveBackend(reportingBackend, origin: origin) else { return }
                                        self.noteASRHealth(health)
                                    }
                                })
        reportingBackend = b
        try await b.prepare()
        return b
    }

    private func isActiveBackend(_ backend: LocalASRBackend, origin: CaptureSourceTag?) -> Bool {
        if let origin { return coordinator?.lanes[origin]?.backend === backend }
        return transcriber === backend
    }

    /// 分开识别启动后释放单路主后端，避免多跑一套。
    public func finishMainBackendForSeparate() {
        asrFeed.set(nil)
        transcriber?.finish()
        transcriber = nil
    }

    /// 从分开识别切回合并/单源时确保单路主后端在（暂停继续时用）。返回 false = 准备失败。
    @discardableResult
    public func ensureMainBackend() async -> Bool {
        guard transcriber == nil else { asrFeed.set(transcriber); return true }
        let plan = asrActivePlan == .none ? desiredASRPlan() : asrActivePlan
        do {
            let b = try await makeBackend(plan, origin: nil)
            transcriber = b
            asrFeed.set(b)
            asrActivePlan = plan
            RuntimeClock.trace("asr: 主识别后端已就绪 plan=\(plan.tag)")
            return true
        } catch {
            RuntimeClock.trace("asr: 主识别后端准备失败 \(error)")
            asrIssue = "识别模型准备失败:\(error)"
            return false
        }
    }

    /// 切识别后端：先把新后端 prepare 好，好了再换（换的瞬间旧后端 finish）。
    public func switchASR(to plan: ASRPlan, reason: String) {
        guard plan != asrActivePlan else { return }
        asrGeneration += 1
        let gen = asrGeneration
        RuntimeClock.trace("asr: 切换识别后端 \(asrActivePlan.tag) → \(plan.tag)（\(reason)）")
        Task { @MainActor in
            do {
                // 分开识别：两条车道一起切新后端，旧后端 finish
                if self.coordinator?.lanes.isEmpty == false {
                    try await self.coordinator?.switchLaneBackends(to: plan)
                    guard gen == self.asrGeneration else { return }
                    self.asrActivePlan = plan
                    RuntimeClock.trace("asr: 两条车道已切到 \(plan.tag)")
                    return
                }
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

    /// B2：桥端前瞻健康信号入口。
    /// - decode_slow（连续 ≥2 次 decode 超块预算）：autoFallback 立即切兜底（不等结果返回后的 lag）；
    ///   transformer 固定模式只记录告警（不偷换用户选择的模型），卡死时由看门狗重启本地桥恢复。
    /// - queue_drop（≥0.5s 音频被丢）：作为过载证据同样触发 autoFallback 前瞻切换。
    public func noteASRHealth(_ h: ASRHealthEvent) {
        guard isRunning, !isPaused else { return }
        asrHealthEventCount += 1
        lastASRHealthAt = watchdogClock()
        switch h.kind {
        case .decodeSlow:
            asrHealthSlowStreak = h.consecutive
            lastASRHealthDecodeMs = h.decodeMs
            lastASRHealthBudgetMs = h.budgetMs
            guard h.consecutive >= 2 else { return }
            let reason = String(format: "识别 decode %.0fms 超过块预算 %.0fms（连续 %d 次）",
                                h.decodeMs, h.budgetMs, h.consecutive)
            if settings.runMode == .autoFallback, asrActivePlan.isTransformer {
                let tr = asrSwitch.notePredictiveOverload(reason: reason)
                if case .toFallback(let why) = tr {
                    RuntimeClock.trace("fallback: " + why)
                    asrProbeAt = nil
                    RuntimeClock.trace("asr: 前瞻健康信号触发自动兜底（无需等待结果返回）")
                    applyASRPlan(reason: "前瞻健康信号")
                }
            } else if settings.runMode == .transformer {
                RuntimeClock.trace("asr: 前瞻健康信号 \(reason)（transformer 固定模式不切换兜底；容量不足时在同一 Transformer 家族降为 0.6B）")
                if case .transformer(let m) = asrActivePlan, m == .qwen3_1_7b {
                    noteASROverloadEventAndMaybeDowngrade(reason: reason)
                }
            }
        case .queueDrop:
            guard h.droppedMs >= 500 else { return }
            let reason = "识别队列丢块 \(h.droppedMs)ms（来源 \(h.source)）"
            RuntimeClock.trace("asr: 前瞻健康信号 \(reason)")
            if settings.runMode == .autoFallback, asrActivePlan.isTransformer {
                let tr = asrSwitch.notePredictiveOverload(reason: reason)
                if case .toFallback(let why) = tr {
                    RuntimeClock.trace("fallback: " + why)
                    asrProbeAt = nil
                    applyASRPlan(reason: "前瞻健康信号")
                }
            } else if settings.runMode == .transformer,
                      case .transformer(let m) = asrActivePlan, m == .qwen3_1_7b {
                noteASROverloadEventAndMaybeDowngrade(reason: reason)
            }
        }
    }

    /// B2 连续过载判定：一次瞬时抖动（如系统截图/切应用）不降级；60s 内累计 2 次前瞻过载事件才确认
    /// 1.7B 在当前设备/负载下无实时余量并降到 0.6B（仍是 Transformer 家族，不偷换机翻）。
    private func noteASROverloadEventAndMaybeDowngrade(reason: String) {
        let now = watchdogClock()
        if asrOverloadEvents == 0 || now - asrOverloadWindowStart > Self.capacityDowngradeWindowSeconds {
            asrOverloadWindowStart = now
            asrOverloadEvents = 0
        }
        asrOverloadEvents += 1
        RuntimeClock.trace("asr: 运行容量压力计数 \(asrOverloadEvents)/\(Self.capacityDowngradeEventThreshold)（\(reason)）")
        guard asrOverloadEvents >= Self.capacityDowngradeEventThreshold else { return }
        applyASRCapacityDowngrade(reason: reason)
    }

    /// B2：运行中确认 1.7B 在当前设备/并发负载下无实时余量 → 在同一 Transformer 家族降为 0.6B（显式日志+界面说明）。
    /// 不是偷换到机翻兜底，也不改设置里的原选择；下次开始会话重新按容量准入判断。
    private func applyASRCapacityDowngrade(reason: String) {
        guard !asrCapacityDowngraded else { return }
        asrCapacityDowngraded = true
        let plan = ASRPlan.transformer(.qwen3_0_6b)
        let note = "识别运行容量降级：\(reason) → 改用 Qwen3-ASR 0.6B 保证实时字幕（设置原选择不变）"
        asrCapacityAdmissionNote = note
        modelNote = note
        RuntimeClock.trace("asr: \(note)")
        if let action = asrCapacityDowngradeAction {
            action(plan, reason)
            return
        }
        switchASR(to: plan, reason: "前瞻容量降级")
    }

    /// 识别侧 Transformer 按解码进度采样，分句数不计入连续超限次数；
    /// 只有 auto_fallback 且当前确实是 Transformer 后端时才参与兜底判定。
    public func noteASRLatency(_ ms: Double, origin: CaptureSourceTag? = nil) {
        guard settings.runMode == .autoFallback, asrActivePlan.isTransformer else { return }
        asrProbeNotes += 1
        switch asrSwitch.note(ms, origin: origin) {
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
    public func tickRouting() {
        guard settings.runMode == .autoFallback, isRunning, !isPaused else { return }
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
    public func waitRemoteIfNeeded() async {
        guard settings.translationMode == .online else { return }
        var waited = 0.0
        while !engine.hasRemote && waited < 6 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            waited += 0.2
        }
    }

    /// 探测在线通道。失败时把原因留在界面上,不静默降级到本地 ——
    /// 用户选了在线却拿到本地结果,是比报错更难排查的状态。
    public func probeRemote() async {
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

    public func start() {
        guard !isRunning, !preparing else { return }
        // 两个采集源都关：开始置灰不可交互；即使被直接调用也直接返回，不设 errorText。
        guard settings.captureSystemOn || settings.captureMicOn else { return }
        preparing = true
        asrCapacityDowngraded = false
        asrOverloadEvents = 0
        asrOverloadWindowStart = 0
        if modelNote.hasPrefix("识别运行容量降级") {
            modelNote = ""
        }
        errorText = nil
        permissionHint = false
        awaitingAuthorization = false
        inputSilentWarning = nil
        inputLevel = 0
        status = "正在准备…"
        // P0-1：每次开始监听都是一次新的话语会话（识别桥 epoch/seq/音频区间会从头计数）。
        coordinator?.beginNewListeningSession()
        stage.clearOnScreen()
        stage.resetLatencyMetrics()
        dispatcher.resetForStart()
        speech.spokenText = ""
        stage.cueStartedAt = RuntimeClock.now()
        speech.output.stop()

        Task {
            if let msg = await preflightCapturePermissions() {
                self.errorText = msg
                self.permissionHint = true
                self.status = "采集失败"
                self.preparing = false
                return
            }
            await prepareThenRun()
            preparing = false
        }
    }

    /// 启动前检查外部采集权限：拒绝/受限时在加载模型前就停住，不静默只用内部。
    private func preflightCapturePermissions() async -> String? {
        guard settings.captureMicOn else { return nil }
        switch micAuthorizationStatusProvider() {
        case .authorized:
            return nil
        case .notDetermined:
            awaitingAuthorization = true
            status = "等待系统授权…"
            let ok = await micAccessRequester()
            awaitingAuthorization = false
            return ok ? nil : MicrophoneCapture.MicError.permissionDenied.description
        case .denied, .restricted:
            return MicrophoneCapture.MicError.permissionDenied.description
        @unknown default:
            return MicrophoneCapture.MicError.permissionDenied.description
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
    public func prepareThenRun() async {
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
            await self.beginCapture()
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
                    await self.beginCapture()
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
    public func prepareMachineChannel() async -> Bool {
        let sourceLocale = settings.sourceLocale
        let targetLocale = settings.targetLocale
        // B-5：会议模式默认本地端侧翻译（不发送到在线服务）；本地语言包不可用时明确提示。
        let meetingForcesLocal = settings.meetingModeOn
        if meetingForcesLocal, settings.translationMode == .online {
            RuntimeClock.trace("meeting: 会议模式默认本地端侧翻译，忽略在线兜底设置")
        }
        switch meetingForcesLocal ? .local : settings.translationMode {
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
    public func makeTranscriber(locale: Locale, origin: CaptureSourceTag? = nil) -> StreamTranscriber {
        StreamTranscriber(
            locale: locale,
            manualInstall: !settings.autoInstallModels
        ) { [weak self] event in
            let converted = ASREvent(event)
            Task { @MainActor in self?.coordinator?.handle(converted, origin: origin) }
        }
    }

    /// 让用户手动重试识别模型准备(改完 DNS 或换网络后)。
    public func retryASR() {
        asrIssue = nil
        errorText = nil
        Task { await prepareThenRun() }
    }

    /// 打开网络设置改 DNS。当前内网 DNS 无法解析 Apple 资产 CDN,
    /// 这是语音模型下载卡住的唯一原因,不是"网速慢"。
    public func openNetworkSettings() {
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
    public func retryDownload() {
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
    public func openLanguageSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Localization-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    public func beginCapture() async {
        // 验收探针：RTCAP_FEEDWAV 指定 WAV 文件时不走采集源（绕开 TCC 权限弹窗），
        // 不触发会议模式 / 抗干扰 / 暂停，按真实时间节奏喂进当前识别后端。
        if let wav = UserDefaults.standard.string(forKey: "RTCAP_FEEDWAV"), !wav.isEmpty {
            onBeginFileFeed?(wav)
            return
        }
        // 双源 + 分开识别：先准备两条识别车道（各自后端），再开采集源，避免开头丢音频
        let wantSeparate = settings.captureSystemOn && settings.captureMicOn
            && settings.dualCaptureMode == .separate
        if wantSeparate, coordinator?.lanes.isEmpty ?? true {
            let plan = asrActivePlan == .none ? desiredASRPlan() : asrActivePlan
            let ok = await coordinator?.startSeparateLanes(plan: plan) ?? false
            if !ok {
                if errorText == nil { errorText = "分开识别启动失败" }
                status = "准备失败"
                return
            }
        }
        // P2-6：首次启动系统音频采集时，macOS 的 tap 授权/弹窗可能让启动等待；
        // 先让界面显示“等待系统授权…”，避免看起来像卡死。
        let needsSystemAuthHint = settings.captureSystemOn && !systemAudioPermissionConfirmed
        if needsSystemAuthHint {
            awaitingAuthorization = true
            status = "等待系统授权…"
            // 让 SwiftUI 先把状态渲染出来，再进入可能阻塞的 tap.start()。
            await Task.yield()
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        defer { awaitingAuthorization = false }
        clockStart.reset()
        pausedAccumulated = 0
        pausedAt = nil
        do {
            let started = try await capture.start(at: Date())
            guard started else {
                status = "准备失败"
                coordinator?.finishSeparateLanes()
                return
            }
            if settings.captureSystemOn { systemAudioPermissionConfirmed = true }
            sessionStartedAt = Date()
            lastMeetingFolder = capture.lastMeetingFolder
            isRunning = true
            isPaused = false
            stage.displayState = .live
            resetASRWatchdog()
            settings.captureLocked = true
            status = "监听中 · \(capture.collectionLabel)"
            Log.write("capture: 会话开始 采集=\(capture.collectionLabel) 识别=\(capture.recognitionLabel) 会议=\(settings.meetingModeOn ? "开" : "关") profile=\(capture.snapshot().dualMode.rawValue)")
            coordinator?.startEndpoint()
            // 字幕浮层跟着采集一起出现,用户不需要再去设置里点一次
            if settings.overlayOn { stage.showOverlay() }
        } catch {
            // 采集启动失败：回收已创建的识别车道，避免空跑后端进程
            coordinator?.finishSeparateLanes()
            let msg = friendlyCaptureError(error)
            errorText = msg
            if settings.captureSystemOn { systemAudioPermissionConfirmed = false }
            if case MicrophoneCapture.MicError.permissionDenied = error { permissionHint = true }
            if case MicrophoneCapture.MicError.noInputDevice = error { permissionHint = true }
            status = "采集失败"
            Log.write("capture: 启动失败 \(msg)")
        }
    }

    private func friendlyCaptureError(_ error: Error) -> String {
        if let e = error as? MicrophoneCapture.MicError { return e.description }
        if let e = error as? CaptureSession.CaptureError { return e.description }
        return "系统音频采集失败:\(error)"
    }

    // MARK: 暂停 / 继续

    /// 暂停：停采集源与混音/录音写盘；识别后端保留；当前句按最终定稿提交但保留屏幕。
    public func pause() {
        guard isRunning, !isPaused, capture.active else { return }
        isPaused = true
        stage.displayState = .paused
        settings.captureLocked = false
        coordinator?.commitCurrent(final: true, announce: false,
                                   leaveOnScreen: false, performScreenTransition: false)
        // 暂停期间屏幕保留当前内容：取消停留自动清屏
        stage.holdTask?.cancel()
        stage.holdTask = nil
        stage.holdGeneration += 1
        stage.cueStartedAt = RuntimeClock.now()
        coordinator?.commitAllLanes(final: true, keepDisplay: true)
        capture.pause(at: Date())
        if pausedAt == nil { pausedAt = RuntimeClock.now() }
        status = "已暂停"
        inputSilentWarning = nil
        inputLevel = 0
        inputTrackingActive = false
        Log.write("pause: 暂停（原因：主窗口按钮）")
    }

    /// 继续：按当前设置重建采集源；两源都关时保持暂停（调用方置灰按钮）。
    public func resume() {
        guard isRunning, isPaused else { return }
        guard settings.captureSystemOn || settings.captureMicOn else { return }
        status = "正在继续…"
        let willSeparate = settings.captureSystemOn && settings.captureMicOn
            && settings.dualCaptureMode == .separate
        Task { @MainActor in
            do {
                let recognitionReady = await self.coordinator?.syncRecognitionMode(separate: willSeparate) ?? false
                guard recognitionReady else {
                    self.errorText = self.errorText ?? "识别准备失败，仍保持暂停"
                    self.status = "已暂停"
                    Log.write("pause: 继续失败 识别准备失败")
                    return
                }
                let ok = try await capture.resume(at: Date(), startedAt: self.sessionStartedAt)
                guard ok else { self.status = "已暂停"; return }
                if let pausedAt = self.pausedAt {
                    self.pausedAccumulated += max(0, RuntimeClock.now() - pausedAt)
                    self.pausedAt = nil
                }
                self.isPaused = false
                self.stage.displayState = .live
                self.resetASRWatchdog()
                self.settings.captureLocked = true
                self.lastMeetingFolder = self.capture.lastMeetingFolder
                self.status = "监听中 · \(self.capture.collectionLabel)"
                self.coordinator?.startEndpoint()
                let meetingLabel = self.settings.meetingModeOn ? "开" : "关"
                Log.write("pause: 继续（采集：\(self.capture.collectionLabel)；识别：\(willSeparate ? "分开" : "合并")；会议：\(meetingLabel)）")
                if self.settings.overlayOn, !self.stage.overlay.isVisible { self.stage.showOverlay() }
            } catch {
                let msg = self.friendlyCaptureError(error)
                self.errorText = msg
                if case MicrophoneCapture.MicError.permissionDenied = error { self.permissionHint = true }
                if case MicrophoneCapture.MicError.noInputDevice = error { self.permissionHint = true }
                self.status = "已暂停"
                Log.write("pause: 继续失败 \(error)")
            }
        }
    }

    /// 暂停期间改采集/会议开关：写日志与会议记录修改行；会议模式关掉时收尾当前会议文件。
    private func handleCaptureSettingChange(name: String, value: String) {
        guard isPaused else { return }
        let change: String
        switch name {
        case "电脑内部", "外部":
            change = "\(value == "开" ? "打开" : "关闭") \(name)"
        default:
            change = "\(name) → \(value)"
        }
        let logChange: String
        switch name {
        case "电脑内部", "外部":
            logChange = "\(name) → \(value == "开" ? "开" : "关")"
        default:
            logChange = "\(name) → \(value)"
        }
        Log.write("pause: 修改 \(logChange)")
        if name == "会议模式" && value == "关" {
            capture.closeMeetingDuringPause(at: Date(), startedAt: sessionStartedAt)
        } else {
            capture.notePauseModify(change, at: Date())
        }
    }

    /// 在访达中显示最近一次会议目录（没有时不动作）。
    public func openMeetingFolder() {
        guard let folder = lastMeetingFolder ?? capture.lastMeetingFolder else { return }
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }

    /// 停止时一定要留下原因。之前这里不打日志,试运行时出现过
    /// 「界面变成已停止、日志里却什么都没有」—— 无法判断是用户点的、
    /// 还是采集被系统掐了,只能靠猜。
    public func stop(reason: String = "未标注") {
        RuntimeClock.trace("stop: 停止采集(原因:\(reason))")
        // 先提交最后一句（会议记录镜像仍打开），再收尾会议文件并停采集源
        coordinator?.commitCurrent(final: true, announce: false)
        coordinator?.commitAllLanes(final: true)
        coordinator?.finishSeparateLanes()
        if capture.active {
            capture.shutdown(at: Date(), startedAt: sessionStartedAt, cueCount: 0)
            lastMeetingFolder = capture.lastMeetingFolder
        }
        settings.captureLocked = false
        isPaused = false
        echoSuppressed = false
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
        queue.queueTick?.cancel()
        queue.queueTick = nil
        queue.pending.removeAll()
        queue.refreshBacklog()
        // 停止后不该还留着一句「上一句」—— 下次启动时它会以为刚说过话。
        stage.clearOnScreen()
        stage.resetLatencyMetrics()
        speech.output.stop()
        speech.spokenText = ""
        isRunning = false
        resetASRWatchdog()
        status = "已停止"
        stage.overlay.hide()
    }
}
