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

    /// 端侧模型的自动/手动管理。
    @Published public var autoInstallModels: Bool {
        didSet { defaults.set(autoInstallModels, forKey: "autoInstallModels") }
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

    /// 落盘（保留 defaults write 改过的 failStreak / recoverStreak / trialIntervalSec）
    public func persistRoutingConfig() {
        let c = currentRoutingConfig()
        c.save(defaults)
    }
}