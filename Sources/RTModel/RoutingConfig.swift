import Foundation

// MARK: - 运行模式（2026-12-27 新增）
//
// 识别 + 翻译整条链路的运行模式。三种模式是显式的一等配置，不是两个布尔开关拼出来的。
//
//   fallback_only  只用非 Transformer 识别（兜底识别所选项：系统 SpeechTranscriber / SenseVoice / Zipformer）
//                  + 兜底机翻（沿用「翻译方式」的本地/在线），不加载、不调用任何 Transformer 模型。
//   transformer    识别和翻译都用多模态 Transformer（Qwen3-ASR / Qwen3.5）；不做自动延迟兜底。
//   auto_fallback  优先 Transformer；延迟超过阈值连续 failStreak 次 → 自动切到兜底；
//                  兜底后每隔 trialIntervalSec 秒试切一次 Transformer，连续 recoverStreak 次正常 → 切回。
//
// 默认值（2026-12-27 经用户确认，全部存 UserDefaults，不是写死的常量）：
//   运行模式 auto_fallback；阈值 1500ms；连续 2 次超阈值切兜底；连续 3 次正常切回；
//   翻译侧 Transformer 默认 Qwen3.5-0.8B；识别侧 Transformer 默认 Qwen3-ASR 0.6B；
//   兜底识别默认 SenseVoice（可选 Zipformer、系统 SpeechTranscriber）。
//
// 旧配置（translationMode / offlineOnly / autoInstallModels）照旧读取、照旧生效：
//   translationMode 决定「兜底机翻」走端侧还是在线。

public enum RunMode: String, CaseIterable, Identifiable {
    case fallbackOnly = "fallback_only"
    case transformer = "transformer"
    case autoFallback = "auto_fallback"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .fallbackOnly: return "仅兜底"
        case .transformer: return "Transformer"
        case .autoFallback: return "自动兜底"
        }
    }

    public var blurb: String {
        switch self {
        case .fallbackOnly:
            return "只用兜底识别（系统 SpeechTranscriber / SenseVoice / Zipformer）+ 兜底机翻，不加载 Transformer。"
        case .transformer:
            return "识别和翻译都用多模态 Transformer，延迟再高也不自动兜底。"
        case .autoFallback:
            return "优先 Transformer；延迟超阈值自动切到兜底识别 + 兜底机翻，恢复后切回。"
        }
    }
}

// MARK: - 识别模型（Transformer 侧）

public enum ASRTransformerModel: String, CaseIterable, Identifiable {
    case qwen3_0_6b = "qwen3-asr-0.6b"
    case qwen3_1_7b = "qwen3-asr-1.7b"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .qwen3_0_6b: return "Qwen3-ASR 0.6B"
        case .qwen3_1_7b: return "Qwen3-ASR 1.7B"
        }
    }

    /// 模型目录名：仓库 models/asr/<dirName>
    public var dirName: String {
        switch self {
        case .qwen3_0_6b: return "qwen3-asr-mlx-8bit"
        case .qwen3_1_7b: return "qwen3-asr-mlx-8bit-1.7b"
        }
    }

    /// ASR 只用官方原版（模型策略：不对 ASR 做 abliteration）。
    public var variant: ModelVariant { .official }
    public var isOfficial: Bool { true }
    public var modelID: String { rawValue }
}

// MARK: - 识别模型（本地老式兜底侧）

public enum ASRFallbackModel: String, CaseIterable, Identifiable {
    case senseVoice = "sense-voice"
    case zipformer = "zipformer"
    case system = "system"          // 系统 SpeechTranscriber（不走本地桥，不读模型目录）

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .senseVoice: return "SenseVoice"
        case .zipformer: return "Zipformer"
        case .system: return "系统 SpeechTranscriber"
        }
    }

    /// 模型目录名：仓库 models/asr/<dirName>（系统识别不读目录，返回空串）
    public var dirName: String {
        switch self {
        case .senseVoice: return "sense-voice"
        case .zipformer: return "zipformer-zh-en"
        case .system: return ""
        }
    }

    public var modelID: String { rawValue }
}

// MARK: - 翻译模型（Transformer 侧）

/// 本机两个翻译服务都是 llama-server（OpenAI 兼容 /v1/chat/completions）。
/// 0.8B 是常驻的 8088；4B 由 App 按需在 8089 拉起（仓库 models/mt/qwen3.5-4b-abliterated 的 GGUF）。
public enum LLMService: String {
    case llamaServer8088 = "llama-8088"
    case llamaServer8089 = "llama-8089"
    case llamaServer8090 = "llama-8090"
    case llamaServer8091 = "llama-8091"
}

/// 官方版 / 自由版 / 翻译专用微调版：模型包与阶段选择器共用同一套标签，
/// 不把「自由版」当作唯一推荐，官方版始终是默认主干。
public enum ModelVariant: String, Codable, CaseIterable, Sendable {
    case official
    case uncensored
    case translationTuned = "translation-tuned"

    public var label: String {
        switch self {
        case .official: return "官方"
        case .uncensored: return "自由版"
        case .translationTuned: return "翻译微调"
        }
    }
}

public enum TranslateTransformerModel: String, CaseIterable, Identifiable {
    // 顺序即设置页展示顺序：官方版在前，自由版在后（模型策略 2026-12-29）。
    case qwen3_0_8b = "qwen3.5-0.8b"
    case qwen3_4b_official = "qwen3.5-4b-official"
    case qwen3_4b = "qwen3.5-4b"
    case qwen3_0_8b_uncensored = "qwen3.5-0.8b-uncensored"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .qwen3_0_8b: return "Qwen3.5 0.8B（官方）"
        case .qwen3_4b: return "Qwen3.5 4B（自由版）"
        case .qwen3_4b_official: return "Qwen3.5 4B（官方）"
        case .qwen3_0_8b_uncensored: return "Qwen3.5 0.8B（自由版）"
        }
    }

    /// 阶段选择器 / 模型管理展示用的紧凑名称。
    public var shortLabel: String {
        switch self {
        case .qwen3_0_8b: return "Qwen3.5 0.8B"
        case .qwen3_4b: return "Qwen3.5 4B 自由版"
        case .qwen3_4b_official: return "Qwen3.5 4B 官方"
        case .qwen3_0_8b_uncensored: return "Qwen3.5 0.8B 自由版"
        }
    }

    public var variant: ModelVariant {
        switch self {
        case .qwen3_0_8b, .qwen3_4b_official: return .official
        case .qwen3_4b, .qwen3_0_8b_uncensored: return .uncensored
        }
    }

    public var isOfficial: Bool { variant == .official }

    /// 模型包 manifest 的组件 modelID。
    public var modelID: String { rawValue }

    /// llama-server 的 --alias（请求体里的 model）
    public var serverModelID: String {
        switch self {
        case .qwen3_0_8b: return "qwen3.5-0.8b"
        case .qwen3_4b: return "qwen3.5-4b"
        case .qwen3_4b_official: return "qwen3.5-4b-official"
        case .qwen3_0_8b_uncensored: return "qwen3.5-0.8b-uncensored"
        }
    }

    public var service: LLMService {
        switch self {
        case .qwen3_0_8b: return .llamaServer8088
        case .qwen3_4b: return .llamaServer8089
        case .qwen3_4b_official: return .llamaServer8090
        case .qwen3_0_8b_uncensored: return .llamaServer8091
        }
    }
}

// MARK: - 验证/复核模型选择（设置 › 验证 › Transformer 复核）

/// 复核独立选模型：默认自动（有 4B 文件用 4B，否则当前翻译模型）；可显式选 4B 或与当前翻译模型相同。
/// UserDefaults 键 `processReviewModel`（rawValue: auto / qwen3.5-4b / same-as-translation）。
public enum ProcessReviewModelChoice: String, CaseIterable, Identifiable, Sendable {
    case auto = "auto"
    case qwen3_4b = "qwen3.5-4b"
    case sameAsTranslation = "same-as-translation"

    public static let defaultsKey = "processReviewModel"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .auto: return "自动（优先 4B，没有则用当前翻译模型）"
        case .qwen3_4b: return "Qwen3.5 4B"
        case .sameAsTranslation: return "与当前翻译模型相同"
        }
    }

    public var shortLabel: String {
        switch self {
        case .auto: return "自动"
        case .qwen3_4b: return "Qwen3.5 4B"
        case .sameAsTranslation: return "与当前翻译模型相同"
        }
    }

    public static func load(_ d: UserDefaults = .standard) -> ProcessReviewModelChoice {
        guard let raw = d.string(forKey: defaultsKey), let v = Self(rawValue: raw) else { return .auto }
        return v
    }

    public func save(_ d: UserDefaults = .standard) {
        d.set(rawValue, forKey: Self.defaultsKey)
    }
}

// MARK: - 复核模型独立选择（模型策略 2026-12-29）
//
// 复核阶段与翻译阶段是两个独立选择项：默认官方模型，可选自由版，互不绑定。
// 选中模型缺失或加载失败时明确报错提示，不静默换成另一个模型。
public enum ReviewModelPreference: String, CaseIterable, Identifiable, Sendable {
    // 顺序即验证页选择顺序；默认官方 Qwen3.5 4B（模型策略 2026-12-29）。
    case official4b = "official-qwen3.5-4b"
    case official08b = "official-qwen3.5-0.8b"
    case uncensored4b = "uncensored-qwen3.5-4b"
    case uncensored08b = "uncensored-qwen3.5-0.8b"
    case sameAsTranslation = "same-as-translation"

    public static let defaultsKey = "processReviewPreference"
    public static let defaultChoice: ReviewModelPreference = .official4b

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .official4b: return "Qwen3.5 4B（官方，默认）"
        case .official08b: return "Qwen3.5 0.8B（官方）"
        case .uncensored4b: return "Qwen3.5 4B（自由版）"
        case .uncensored08b: return "Qwen3.5 0.8B（自由版）"
        case .sameAsTranslation: return "与当前翻译模型相同"
        }
    }

    public var shortLabel: String {
        switch self {
        case .official4b: return "Qwen3.5 4B 官方"
        case .official08b: return "Qwen3.5 0.8B 官方"
        case .uncensored4b: return "Qwen3.5 4B 自由版"
        case .uncensored08b: return "Qwen3.5 0.8B 自由版"
        case .sameAsTranslation: return "同翻译模型"
        }
    }

    /// 显式选中的固定模型；sameAsTranslation 由当前翻译模型解析。
    public var fixedModel: TranslateTransformerModel? {
        switch self {
        case .official08b: return .qwen3_0_8b
        case .official4b: return .qwen3_4b_official
        case .uncensored4b: return .qwen3_4b
        case .uncensored08b: return .qwen3_0_8b_uncensored
        case .sameAsTranslation: return nil
        }
    }

    public static let migrateV2Key = "processReviewPreferenceMigratedV2"

    public static func load(_ d: UserDefaults = .standard) -> ReviewModelPreference {
        let raw = d.string(forKey: defaultsKey)
        // 旧版本保存的 same-as-translation 常是默认值迁移残留（同模型自审）；一次性迁到官方 4B。
        if !d.bool(forKey: migrateV2Key) {
            d.set(true, forKey: migrateV2Key)
            if raw == Self.sameAsTranslation.rawValue {
                d.set(Self.official4b.rawValue, forKey: defaultsKey)
                return .official4b
            }
        }
        guard let raw, let v = Self(rawValue: raw) else { return .defaultChoice }
        return v
    }

    public func save(_ d: UserDefaults = .standard) {
        d.set(rawValue, forKey: Self.defaultsKey)
    }
}

// MARK: - 场景预设（P1-1：看剧轻量 / 看剧高保真）

/// 场景预设的模型默认：标准包仍是 0.8B；高精度包（M2/16GB 看剧·高保真）默认翻译切到 4B 官方。
/// 低配/省电/旧机仍可手选 0.8B；自由版包是独立手动选项，不改变官方默认。
public enum ModelScenePreset: String, CaseIterable, Identifiable, Sendable {
    case lightweight = "lightweight"
    case highFidelity = "high-fidelity"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .lightweight: return "看剧·轻量（0.8B）"
        case .highFidelity: return "看剧·高保真（4B 官方）"
        }
    }

    public var shortLabel: String {
        switch self {
        case .lightweight: return "轻量 0.8B"
        case .highFidelity: return "高保真 4B 官方"
        }
    }

    public var blurb: String {
        switch self {
        case .lightweight:
            return "轻量 0.8B：更省内存、延迟最低，适合低配/省电/旧机。"
        case .highFidelity:
            return "高保真 4B 官方：错译明显更少；是否标「推荐」以本机实测 P90 ≤300ms 为准（仅作手选高质量档，不自动替你改）。"
        }
    }

    public var asrTransformer: ASRTransformerModel {
        switch self {
        case .lightweight: return .qwen3_0_6b
        case .highFidelity: return .qwen3_1_7b
        }
    }

    public var mtTransformer: TranslateTransformerModel {
        switch self {
        case .lightweight: return .qwen3_0_8b
        case .highFidelity: return .qwen3_4b_official
        }
    }

    public var reviewPreference: ReviewModelPreference { .official4b }

    /// 默认看剧/直播复核预算：轻量 25%；高保真可提高。
    public var reviewBudgetRatio: Double {
        switch self {
        case .lightweight: return 0.25
        case .highFidelity: return 0.5
        }
    }

    /// 按机器统一内存选默认档：16GB+ 看剧·高保真（4B 官方），其余轻量 0.8B。
    public static func recommended(memoryGB: Double) -> ModelScenePreset {
        memoryGB >= 16 ? .highFidelity : .lightweight
    }

    /// 内置模型包对应的默认场景：标准包→轻量 0.8B；高精度包→高保真 4B 官方。
    /// 自由版包是独立手动选项，不返回预设（避免把官方默认覆盖成自由版）。
    public static func packDefault(packID: String) -> ModelScenePreset? {
        switch packID {
        case "realtimecap-standard": return .lightweight
        case "realtimecap-high-precision": return .highFidelity
        default: return nil
        }
    }
}

// MARK: - 识别后端计划

/// 某一刻「识别侧该用哪个后端」的决定（由运行模式 + 自动兜底状态机算出）。
public enum ASRPlan: Equatable {
    case none
    case transformer(ASRTransformerModel)
    case fallback(ASRFallbackModel)

    public var isTransformer: Bool {
        if case .transformer = self { return true }
        return false
    }

    /// 日志 / 验收用短标签：transformer/qwen3-asr-0.6b · fallback/sense-voice · none
    public var tag: String {
        switch self {
        case .none: return "none"
        case .transformer(let m): return "transformer/\(m.rawValue)"
        case .fallback(let m): return "fallback/\(m.rawValue)"
        }
    }

    public var label: String {
        switch self {
        case .none: return "未启动"
        case .transformer(let m): return m.label
        case .fallback(let m): return m.label
        }
    }
}

// MARK: - 兜底策略（阈值 / 判定窗口 / 切回条件）

/// auto_fallback 的延迟判定参数。全部可配（UserDefaults，见 ModelRoutingConfig.Keys），不是写死常量。
public struct FallbackPolicy: Equatable, Sendable {
    /// 延迟阈值（毫秒）。单次 Transformer 操作超过它就记一次「超阈值」。
    public var thresholdMs: Double
    /// 判定窗口：连续超阈值多少次切到兜底。
    public var failStreak: Int
    /// 切回条件：试切期间连续多少次低于阈值（正常）切回 Transformer。
    public var recoverStreak: Int
    /// 兜底后隔多少秒试切一次 Transformer。
    public var trialIntervalSec: Double

    public static let `default` = FallbackPolicy(
        thresholdMs: 1800,   // B-4：1500 擦线放宽到 1800ms
        failStreak: 3,       // B-4：连续 2 次改 3 次，避免冷启动/瞬时高负载误切
        recoverStreak: 3,
        trialIntervalSec: 15)

    public init(thresholdMs: Double, failStreak: Int, recoverStreak: Int, trialIntervalSec: Double) {
        self.thresholdMs = thresholdMs
        self.failStreak = failStreak
        self.recoverStreak = recoverStreak
        self.trialIntervalSec = trialIntervalSec
    }
}

// MARK: - 配置读写

public struct ModelRoutingConfig: Equatable {
    public init() {}
    public var runMode: RunMode = .autoFallback
    public var asrTransformer: ASRTransformerModel = .qwen3_0_6b
    public var asrFallback: ASRFallbackModel = .senseVoice
    public var mtTransformer: TranslateTransformerModel = .qwen3_0_8b
    public var policy: FallbackPolicy = .default

    /// UserDefaults 键名。要改数值可以直接 `defaults write com.realtimecap.desktop fallbackThresholdMs -float 1200`。
    public enum Keys {
        public static let runMode = "runMode"
        public static let asrTransformer = "asrTransformerModel"
        public static let asrFallback = "asrFallbackModel"
        public static let mtTransformer = "mtTransformerModel"
        public static let thresholdMs = "fallbackThresholdMs"
        public static let failStreak = "fallbackFailStreak"
        public static let recoverStreak = "fallbackRecoverStreak"
        public static let trialIntervalSec = "fallbackTrialIntervalSec"
    }

    public static func load(_ d: UserDefaults = .standard) -> ModelRoutingConfig {
        var c = ModelRoutingConfig()
        if let s = d.string(forKey: Keys.runMode), let v = RunMode(rawValue: s) { c.runMode = v }
        if let s = d.string(forKey: Keys.asrTransformer), let v = ASRTransformerModel(rawValue: s) {
            c.asrTransformer = v
        }
        if let s = d.string(forKey: Keys.asrFallback), let v = ASRFallbackModel(rawValue: s) {
            c.asrFallback = v
        }
        if let s = d.string(forKey: Keys.mtTransformer), let v = TranslateTransformerModel(rawValue: s) {
            c.mtTransformer = v
        }
        var p = FallbackPolicy.default
        if let v = number(d, Keys.thresholdMs), v >= 100 { p.thresholdMs = v }
        if let v = number(d, Keys.failStreak), v >= 1 { p.failStreak = Int(v) }
        if let v = number(d, Keys.recoverStreak), v >= 1 { p.recoverStreak = Int(v) }
        if let v = number(d, Keys.trialIntervalSec), v >= 0 { p.trialIntervalSec = v }
        c.policy = p
        return c
    }

    /// `defaults write ... -int/ -float/ -string` 写进来的都是 NSNumber，统一按 NSNumber 取。
    private static func number(_ d: UserDefaults, _ key: String) -> Double? {
        (d.object(forKey: key) as? NSNumber)?.doubleValue
    }

    public func save(_ d: UserDefaults = .standard) {
        d.set(runMode.rawValue, forKey: Keys.runMode)
        d.set(asrTransformer.rawValue, forKey: Keys.asrTransformer)
        d.set(asrFallback.rawValue, forKey: Keys.asrFallback)
        d.set(mtTransformer.rawValue, forKey: Keys.mtTransformer)
        d.set(policy.thresholdMs, forKey: Keys.thresholdMs)
        d.set(policy.failStreak, forKey: Keys.failStreak)
        d.set(policy.recoverStreak, forKey: Keys.recoverStreak)
        d.set(policy.trialIntervalSec, forKey: Keys.trialIntervalSec)
    }

    /// 一行摘要，日志用
    public var summary: String {
        "runMode=\(runMode.rawValue) asrTransformer=\(asrTransformer.rawValue)"
            + " asrFallback=\(asrFallback.rawValue) mtTransformer=\(mtTransformer.rawValue)"
            + " thresholdMs=\(Int(policy.thresholdMs)) failStreak=\(policy.failStreak)"
            + " recoverStreak=\(policy.recoverStreak) trialIntervalSec=\(Int(policy.trialIntervalSec))"
    }
}

// MARK: - 兜底切换状态机

/// 单个环节（识别、翻译各一个实例）的「Transformer ↔ 兜底」切换状态机。
///
/// 纯逻辑：不碰网络、不碰进程。调用方把每次 Transformer 的实测延迟（ms）喂进来，
/// 由它决定要不要切。验收时可以直接喂假延迟走一遍。
///
///     transformer --(连续 failStreak 次 > thresholdMs)--> fallback
///     fallback --(过了 trialIntervalSec)--> probing（真的再去试 Transformer）
///     probing --(连续 recoverStreak 次 ≤ thresholdMs)--> transformer
///     probing --(任意一次 > thresholdMs)--> fallback（重新计时）
public final class AutoFallbackSwitch {

    public enum Phase: String {
        case transformer
        case fallback
        case probing
    }

    public enum Transition: Equatable {
        case none
        case toFallback(String)      // 参数是写进日志的原因
        case toTransformer(String)
    }

    public private(set) var phase: Phase = .transformer
    public private(set) var failCount = 0
    public private(set) var okCount = 0
    /// 最近一次「落回兜底 / 开始兜底」的时刻，用来算试切间隔。
    public private(set) var lastFallbackAt: Date?

    public var policy: FallbackPolicy
    /// 日志前缀：\"识别\" / \"翻译\"
    public let side: String

    public init(side: String, policy: FallbackPolicy) {
        self.side = side
        self.policy = policy
    }

    /// 喂一次 Transformer 的实测延迟。`.transformer` 与 `.probing` 阶段调用。
    public func note(_ ms: Double, now: Date = Date()) -> Transition {
        switch phase {
        case .transformer:
            guard ms > policy.thresholdMs else {
                failCount = 0
                return .none
            }
            failCount += 1
            guard failCount >= policy.failStreak else { return .none }
            phase = .fallback
            failCount = 0
            okCount = 0
            lastFallbackAt = now
            return .toFallback("\(side) Transformer 连续 \(policy.failStreak) 次超阈值"
                + "（最近一次 \(Int(ms))ms > \(Int(policy.thresholdMs))ms）→ 切到兜底")

        case .probing:
            if ms <= policy.thresholdMs {
                okCount += 1
                guard okCount >= policy.recoverStreak else { return .none }
                phase = .transformer
                okCount = 0
                failCount = 0
                lastFallbackAt = nil
                return .toTransformer("\(side) Transformer 连续 \(policy.recoverStreak) 次正常"
                    + "（最近一次 \(Int(ms))ms ≤ \(Int(policy.thresholdMs))ms）→ 切回 Transformer")
            }
            phase = .fallback
            okCount = 0
            failCount = 0
            lastFallbackAt = now
            return .toFallback("\(side) Transformer 试切仍超阈值（\(Int(ms))ms > \(Int(policy.thresholdMs))ms）→ 继续兜底")

        case .fallback:
            return .none
        }
    }

    /// 兜底阶段：距上次落回兜底是否已满 trialIntervalSec，可以试切了。
    public func shouldProbe(now: Date = Date()) -> Bool {
        guard phase == .fallback else { return false }
        guard let last = lastFallbackAt else { return true }
        return now.timeIntervalSince(last) >= policy.trialIntervalSec
    }

    /// 开始试切（.fallback → .probing）。返回是否真的进入了 probing。
    @discardableResult
    public func beginProbe(now: Date = Date()) -> Bool {
        guard phase == .fallback, shouldProbe(now: now) else { return false }
        phase = .probing
        okCount = 0
        return true
    }

    /// 手动切到兜底（useFallback(true)）。返回是否发生切换。
    @discardableResult
    public func forceFallback(now: Date = Date()) -> Bool {
        guard phase != .fallback else { return false }
        phase = .fallback
        failCount = 0
        okCount = 0
        lastFallbackAt = now
        return true
    }

    /// B2 前瞻过载信号：桥端在结果返回前就报告“连续 decode 超过块预算”或队列丢弃。
    /// 这不依赖结果后的 lag（一次 120s 长 decode 期间没有结果可喂），直接把 transformer/probing 落到兜底。
    public func notePredictiveOverload(reason: String, now: Date = Date()) -> Transition {
        guard phase != .fallback else { return .none }
        phase = .fallback
        failCount = 0
        okCount = 0
        lastFallbackAt = now
        return .toFallback("\(side) 前瞻健康信号：\(reason) → 切到兜底")
    }

    /// 手动切回 Transformer（useFallback(false) / 重新开始）。
    @discardableResult
    public func forceTransformer() -> Bool {
        guard phase != .transformer else { return false }
        phase = .transformer
        failCount = 0
        okCount = 0
        lastFallbackAt = nil
        return true
    }

    public func reset(phase: Phase) {
        self.phase = phase
        failCount = 0
        okCount = 0
        lastFallbackAt = phase == .fallback ? Date() : nil
    }
}