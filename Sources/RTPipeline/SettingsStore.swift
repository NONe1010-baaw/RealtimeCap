import Foundation
import RTCore
import RTModel
import RTASR
import RTTranslation
import RTVerify
import RTStyle

// MARK: - SettingsStore（阶段 3.1）
//
// 所有用户配置的唯一读写口：12 个 UserDefaults 键 + 运行模式/模型选择/兜底阈值
// （ModelRoutingConfig 的 5 个键）。键名、默认值、旧键兼容读法逐字照抄原 AppModel。
// 原 AppModel 里各设置 didSet 的副作用（落盘、日志、通知引擎/浮层/重启路由）
// 改为：落盘与日志留在本类，其余经注入的回调交回装配根/协调器。

@MainActor
public final class SettingsStore: ObservableObject {

    private let defaults: UserDefaults

    // 副作用回调（由装配根注入；未注入时只落盘不通知）
    public var onTargetLocaleChange: ((String) -> Void)?
    public var onOverlayOnChange: ((Bool) -> Void)?
    public var onClickThroughChange: ((Bool) -> Void)?
    public var onAlwaysOnTopChange: ((Bool) -> Void)?
    public var onTranslationModeChange: (() -> Void)?
    public var onRoutingChange: (() -> Void)?
    /// 暂停期间修改采集/会议开关时通知会话写日志与会议记录标记（参数：控件名、新值文案）。
    public var onCaptureSettingChange: ((String, String) -> Void)?
    /// 监听中（未暂停）由 SessionController 置 true：采集条四个设置拒绝修改（UI 也禁用）。
    @Published public var captureLocked = false
    private var revertingCapture = false

    /// 语言选择持久化,下次启动沿用
    @Published public var sourceLocale: String {
        didSet { defaults.set(sourceLocale, forKey: "sourceLocale") }
    }
    @Published public var targetLocale: String {
        didSet {
            defaults.set(targetLocale, forKey: "targetLocale")
            if oldValue != targetLocale { onTargetLocaleChange?(targetLocale) }
        }
    }

    /// 浮层是否开启。默认开:这个 App 的主体就是那块字幕。
    @Published public var overlayOn: Bool {
        didSet {
            defaults.set(overlayOn, forKey: "overlayOn")
            onOverlayOnChange?(overlayOn)
        }
    }

    /// 鼠标穿透:默认开,字幕不挡播放器控件。关闭后可拖动字幕定位。
    @Published public var clickThrough: Bool {
        didSet {
            defaults.set(clickThrough, forKey: "clickThrough")
            onClickThroughChange?(clickThrough)
        }
    }
    /// 强制置顶:全屏播放器层级更高,需要抬到屏保层才压得住。
    @Published public var alwaysOnTop: Bool {
        didSet {
            defaults.set(alwaysOnTop, forKey: "alwaysOnTop")
            onAlwaysOnTopChange?(alwaysOnTop)
        }
    }

    /// 翻译方式:本地端侧 / 在线接口。
    @Published public var translationMode: TranslationMode {
        didSet {
            guard oldValue != translationMode else { return }
            defaults.set(translationMode.rawValue, forKey: "translationMode")
            Log.write("engine: 翻译方式 -> \(translationMode.rawValue)")
            onTranslationModeChange?()
        }
    }

    /// 运行模式（默认 auto_fallback）
    @Published public var runMode: RunMode {
        didSet {
            guard oldValue != runMode else { return }
            persistRoutingConfig()
            Log.write("routing: 运行模式 -> \(runMode.rawValue)")
            onRoutingChange?()
        }
    }

    /// 识别侧 Transformer 模型（transformer / auto_fallback 阶段用）
    @Published public var asrTransformerModel: ASRTransformerModel {
        didSet {
            guard oldValue != asrTransformerModel else { return }
            persistRoutingConfig()
            Log.write("routing: Transformer 识别模型 -> \(asrTransformerModel.rawValue)")
            onRoutingChange?()
        }
    }

    /// 识别侧兜底模型（fallback_only / auto_fallback 兜底阶段用）
    @Published public var asrFallbackModel: ASRFallbackModel {
        didSet {
            guard oldValue != asrFallbackModel else { return }
            persistRoutingConfig()
            Log.write("routing: 兜底识别模型 -> \(asrFallbackModel.rawValue)")
            onRoutingChange?()
        }
    }

    /// 翻译侧 Transformer 模型（Qwen3.5 0.8B / 4B）
    @Published public var mtTransformerModel: TranslateTransformerModel {
        didSet {
            guard oldValue != mtTransformerModel else { return }
            persistRoutingConfig()
            Log.write("routing: Transformer 翻译模型 -> \(mtTransformerModel.rawValue)")
            onRoutingChange?()
        }
    }

    /// auto_fallback 的延迟阈值（毫秒）：连续 fallbackFailStreak 次超过它 → 切兜底
    @Published public var fallbackThresholdMs: Double {
        didSet {
            guard oldValue != fallbackThresholdMs else { return }
            persistRoutingConfig()
            Log.write("routing: 延迟阈值 -> \(Int(fallbackThresholdMs))ms")
            onRoutingChange?()
        }
    }


    // MARK: 采集来源与会议模式（2026-12-28）

    /// 电脑内部采集（默认开，保持老用户行为不变）
    @Published public var captureSystemOn: Bool {
        didSet {
            if captureLocked {
                if !revertingCapture {
                    revertingCapture = true; captureSystemOn = oldValue; revertingCapture = false
                }
                return
            }
            guard oldValue != captureSystemOn else { return }
            defaults.set(captureSystemOn, forKey: "captureSystemOn")
            Log.write("capture: 电脑内部 → \(captureSystemOn ? "开" : "关")")
            onCaptureSettingChange?("电脑内部", captureSystemOn ? "开" : "关")
        }
    }

    /// 外部采集（麦克风，默认关）
    @Published public var captureMicOn: Bool {
        didSet {
            if captureLocked {
                if !revertingCapture {
                    revertingCapture = true; captureMicOn = oldValue; revertingCapture = false
                }
                return
            }
            guard oldValue != captureMicOn else { return }
            defaults.set(captureMicOn, forKey: "captureMicOn")
            Log.write("capture: 外部 → \(captureMicOn ? "开" : "关")")
            onCaptureSettingChange?("外部", captureMicOn ? "开" : "关")
        }
    }

    /// 会议模式（保留录音与记录，默认关）
    @Published public var meetingModeOn: Bool {
        didSet {
            if captureLocked {
                if !revertingCapture {
                    revertingCapture = true; meetingModeOn = oldValue; revertingCapture = false
                }
                return
            }
            guard oldValue != meetingModeOn else { return }
            defaults.set(meetingModeOn, forKey: "meetingModeOn")
            Log.write("capture: 会议模式 → \(meetingModeOn ? "开" : "关")")
            onCaptureSettingChange?("会议模式", meetingModeOn ? "开" : "关")
        }
    }

    /// 双源识别方式（两路同时开时有意义）
    @Published public var dualCaptureMode: DualCaptureMode {
        didSet {
            if captureLocked {
                if !revertingCapture {
                    revertingCapture = true; dualCaptureMode = oldValue; revertingCapture = false
                }
                return
            }
            guard oldValue != dualCaptureMode else { return }
            defaults.set(dualCaptureMode.rawValue, forKey: "dualCaptureMode")
            Log.write("capture: 双源识别 → \(dualCaptureMode.label)")
            onCaptureSettingChange?("双源识别", dualCaptureMode.label)
        }
    }

    /// 抗干扰（回声门 + 文本去重 + 朗读窗口保护；默认开）
    @Published public var echoGuardOn: Bool {
        didSet {
            guard oldValue != echoGuardOn else { return }
            defaults.set(echoGuardOn, forKey: "echoGuardOn")
            Log.write("capture: 抗干扰 → \(echoGuardOn ? "开" : "关")")
        }
    }

    /// macOS AVAudioEngine 语音处理（AEC/降噪/AGC）。A-P0-1.7：本机 5ch/7ch 格式可能不稳定，
    /// 默认关闭、稳定优先；手动打开后若 10 秒内反复失败会自动降级为软件抗干扰并写日志。
    @Published public var voiceProcessingOn: Bool {
        didSet {
            guard oldValue != voiceProcessingOn else { return }
            defaults.set(voiceProcessingOn, forKey: "voiceProcessingOn")
            Log.write("capture: macOS 语音处理 → \(voiceProcessingOn ? "开" : "关")")
        }
    }

    /// 端侧模型的自动/手动管理。
    @Published public var autoInstallModels: Bool {
        didSet { defaults.set(autoInstallModels, forKey: "autoInstallModels") }
    }

    /// 渐进式翻译（partial 预览翻译，默认开）。关闭后只翻译 final 定稿，不再对 partial 发预览翻译请求。
    @Published public var progressiveTranslationOn: Bool {
        didSet { defaults.set(progressiveTranslationOn, forKey: "progressiveTranslationOn") }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.sourceLocale = defaults.string(forKey: "sourceLocale") ?? "en-US"
        self.targetLocale = defaults.string(forKey: "targetLocale") ?? "zh-Hans"
        self.overlayOn = (defaults.object(forKey: "overlayOn") as? Bool) ?? true
        self.clickThrough = (defaults.object(forKey: "clickThrough") as? Bool) ?? true
        self.alwaysOnTop = (defaults.object(forKey: "alwaysOnTop") as? Bool) ?? true
        self.translationMode = Self.initialTranslationMode(defaults)
        let c = ModelRoutingConfig.load(defaults)
        self.runMode = c.runMode
        self.asrTransformerModel = c.asrTransformer
        self.asrFallbackModel = c.asrFallback
        self.mtTransformerModel = c.mtTransformer
        self.fallbackThresholdMs = c.policy.thresholdMs
        self.autoInstallModels = (defaults.object(forKey: "autoInstallModels") as? Bool) ?? true
        self.progressiveTranslationOn = (defaults.object(forKey: "progressiveTranslationOn") as? Bool) ?? true
        self.captureSystemOn = (defaults.object(forKey: "captureSystemOn") as? Bool) ?? true
        self.captureMicOn = (defaults.object(forKey: "captureMicOn") as? Bool) ?? false
        self.meetingModeOn = (defaults.object(forKey: "meetingModeOn") as? Bool) ?? false
        let dualRaw = defaults.string(forKey: "dualCaptureMode") ?? ""
        self.dualCaptureMode = DualCaptureMode(rawValue: dualRaw) ?? .mix
        self.echoGuardOn = (defaults.object(forKey: "echoGuardOn") as? Bool) ?? true
        self.voiceProcessingOn = (defaults.object(forKey: "voiceProcessingOn") as? Bool) ?? false
    }

    public static func initialTranslationMode(_ d: UserDefaults = .standard) -> TranslationMode {
        if let raw = d.string(forKey: "translationMode"),
           let m = TranslationMode(rawValue: raw) {
            return m
        }
        return d.bool(forKey: "offlineOnly") ? .local : .online
    }

    // MARK: 语言对映射（识别语言 ⇄ 翻译语言）

    /// 识别侧 locale(asrLocales) → 翻译侧 locale(mtLanguages) 的互换映射。
    /// 识别侧没有对应项的语言（ru/nl/pl/tr/uk/vi/th/id/ar，或来源是粤语）不支持互换。
    public static let asrToMTLocale: [String: String] = [
        "en-US": "en", "en-GB": "en", "en-AU": "en",
        "ja-JP": "ja", "ko-KR": "ko",
        "zh-CN": "zh-Hans", "zh-TW": "zh-Hant",
        "es-ES": "es", "fr-FR": "fr", "de-DE": "de", "it-IT": "it",
        "pt-BR": "pt", "hi-IN": "hi"
    ]
    public static let mtToASRLocale: [String: String] = [
        "en": "en-US", "ja": "ja-JP", "ko": "ko-KR",
        "zh-Hans": "zh-CN", "zh-Hant": "zh-TW",
        "es": "es-ES", "fr": "fr-FR", "de": "de-DE", "it": "it-IT",
        "pt": "pt-BR", "hi": "hi-IN"
    ]

    /// 当前语言对能不能互换（两头都要在映射表里）。
    public var canSwapLanguages: Bool {
        Self.mtToASRLocale[targetLocale] != nil && Self.asrToMTLocale[sourceLocale] != nil
    }

    // MARK: 路由配置

    /// 把界面上的选择拼成配置结构（不可编辑的 failStreak / recoverStreak / trialIntervalSec
    /// 从 UserDefaults 读回来，见 ModelRoutingConfig.Keys）
    public func currentRoutingConfig() -> ModelRoutingConfig {
        var c = ModelRoutingConfig.load(defaults)
        c.runMode = runMode
        c.asrTransformer = asrTransformerModel
        c.asrFallback = asrFallbackModel
        c.mtTransformer = mtTransformerModel
        c.policy.thresholdMs = fallbackThresholdMs
        return c
    }

    /// 应用场景预设：只改识别/翻译模型选择（复核偏好与预算由 AppModel 同步）。
    /// 不静默安装模型；预设对应模型缺失时界面仍按现有缺失提示。
    public func applyScenePreset(_ preset: ModelScenePreset) {
        asrTransformerModel = preset.asrTransformer
        mtTransformerModel = preset.mtTransformer
    }

    /// 落盘（保留 defaults write 改过的 failStreak / recoverStreak / trialIntervalSec）
    public func persistRoutingConfig() {
        let c = currentRoutingConfig()
        c.save(defaults)
    }
}