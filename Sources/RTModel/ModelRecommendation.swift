import Darwin
import Foundation

// MARK: - 本机模型自动推荐（2026-12-30 方案落地）
//
// 纯规则与数据结构：只负责按阶段筛选候选、应用延迟/内存/官方优先规则并产出推荐标签；
// 不读磁盘、不启动进程、不依赖 UI，便于单元测试覆盖全部规则。

public enum ModelStage: String, Codable, CaseIterable, Sendable {
    case recognition
    case translation
    case review

    public var label: String {
        switch self {
        case .recognition: return "识别"
        case .translation: return "翻译"
        case .review: return "复核"
        }
    }
}

public enum ModelRecommendationRules {
    /// 测速规则版本：规则/口径变化时递增，旧缓存自动失效。
    /// 2：复核测速改为「真实参数格式校验 + 固定输出 token 数」口径（2026-12-31）。
    public static let ruleVersion = 2
    /// 复核测速固定输出 token 数：统一各模型解码工作量，避免 OK（2 token）与 FIX（多 token）
    /// 的回复长度差异被误算成模型速度差异。
    public static let reviewBenchmarkOutputTokens = 16
    /// 稳定延迟合格线（P90）。
    public static let maxQualifiedP90Ms = 300.0
    /// 固定测试集有效样本下限（8–10 次；实现取 10 次）。
    public static let minValidSampleCount = 8
    public static let warmupCount = 2
    public static let measuredSampleCount = 10
}

public struct HardwareProfile: Codable, Equatable, Sendable {
    public let machineModel: String
    public let chip: String
    public let memoryGB: Int
    public let macOSVersion: String
    public let appVersion: String
    public let ruleVersion: Int

    public init(machineModel: String, chip: String, memoryGB: Int,
                macOSVersion: String, appVersion: String,
                ruleVersion: Int = ModelRecommendationRules.ruleVersion) {
        self.machineModel = machineModel
        self.chip = chip
        self.memoryGB = memoryGB
        self.macOSVersion = macOSVersion
        self.appVersion = appVersion
        self.ruleVersion = ruleVersion
    }

    /// 缓存键的环境部分：换机 / 内存 / macOS / App 版本 / 规则版本都会改变它。
    public var fingerprint: String {
        "\(machineModel)|\(chip)|\(memoryGB)GB|macOS \(macOSVersion)|app \(appVersion)|rule \(ruleVersion)"
    }

    public static func current() -> HardwareProfile {
        let memBytes = ProcessInfo.processInfo.physicalMemory
        let memGB = max(1, Int((Double(memBytes) / 1_073_741_824.0).rounded()))
        let ver = ProcessInfo.processInfo.operatingSystemVersion
        let macVer = "\(ver.majorVersion).\(ver.minorVersion).\(ver.patchVersion)"
        let appVer = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "dev"
        return HardwareProfile(
            machineModel: sysctlString("hw.model") ?? "unknown",
            chip: sysctlString("machdep.cpu.brand_string") ?? sysctlString("hw.machine") ?? "unknown",
            memoryGB: memGB,
            macOSVersion: macVer,
            appVersion: appVer)
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        let s = String(cString: buf).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }
}

public struct ModelLatencySample: Codable, Equatable, Sendable {
    public let modelID: String
    public let ms: Double

    public init(modelID: String, ms: Double) {
        self.modelID = modelID
        self.ms = ms
    }
}

public struct ModelBenchmarkResult: Codable, Equatable, Identifiable, Sendable {
    public var id: String { Self.key(stage: stage, modelID: modelID) }

    public let stage: ModelStage
    public let modelID: String
    public let p50Ms: Double
    public let p90Ms: Double
    public let sampleCount: Int
    public let isValid: Bool
    public let machineFingerprint: String
    public let measuredAt: Date
    public let samples: [ModelLatencySample]
    public let failureReason: String?

    public init(stage: ModelStage, modelID: String, p50Ms: Double, p90Ms: Double,
                sampleCount: Int, isValid: Bool, machineFingerprint: String,
                measuredAt: Date = Date(), samples: [ModelLatencySample] = [],
                failureReason: String? = nil) {
        self.stage = stage
        self.modelID = modelID
        self.p50Ms = p50Ms
        self.p90Ms = p90Ms
        self.sampleCount = sampleCount
        self.isValid = isValid
        self.machineFingerprint = machineFingerprint
        self.measuredAt = measuredAt
        self.samples = samples
        self.failureReason = failureReason
    }

    public static func key(stage: ModelStage, modelID: String) -> String {
        "\(stage.rawValue)|\(modelID)"
    }

    public var isQualified: Bool {
        isValid && sampleCount >= ModelRecommendationRules.minValidSampleCount
            && p90Ms.isFinite && p90Ms <= ModelRecommendationRules.maxQualifiedP90Ms
    }
}

public struct ModelCandidate: Equatable, Sendable {
    public let stage: ModelStage
    public let modelID: String
    public let displayName: String
    public let parameterBillions: Double
    public let minimumMemoryGB: Int
    public let isOfficial: Bool
    public let isInstalled: Bool
    public let isAvailableInCurrentMode: Bool
    /// 模型文件校验指纹（路径/体积/修改时间摘要）；缺失或未安装为 nil。
    public let modelFileFingerprint: String?

    public init(stage: ModelStage, modelID: String, displayName: String,
                parameterBillions: Double, minimumMemoryGB: Int, isOfficial: Bool,
                isInstalled: Bool, isAvailableInCurrentMode: Bool,
                modelFileFingerprint: String?) {
        self.stage = stage
        self.modelID = modelID
        self.displayName = displayName
        self.parameterBillions = parameterBillions
        self.minimumMemoryGB = minimumMemoryGB
        self.isOfficial = isOfficial
        self.isInstalled = isInstalled
        self.isAvailableInCurrentMode = isAvailableInCurrentMode
        self.modelFileFingerprint = modelFileFingerprint
    }
}

public struct ModelRecommendation: Codable, Equatable, Sendable {
    public let stage: ModelStage
    public let recommendedModelID: String?
    public let recommendedDisplayName: String?
    public let basisP90Ms: Double?
    public let parameterBillions: Double?
    public let measuredAt: Date?
    /// 没有合格模型时用于展示“最快：X（P90 xxx ms）”，不把最快强行标推荐。
    public let fastestModelID: String?
    public let fastestDisplayName: String?
    public let fastestP90Ms: Double?
    public let fastestMeasuredAt: Date?

    public init(stage: ModelStage, recommendedModelID: String? = nil,
                recommendedDisplayName: String? = nil, basisP90Ms: Double? = nil,
                parameterBillions: Double? = nil, measuredAt: Date? = nil,
                fastestModelID: String? = nil, fastestDisplayName: String? = nil,
                fastestP90Ms: Double? = nil, fastestMeasuredAt: Date? = nil) {
        self.stage = stage
        self.recommendedModelID = recommendedModelID
        self.recommendedDisplayName = recommendedDisplayName
        self.basisP90Ms = basisP90Ms
        self.parameterBillions = parameterBillions
        self.measuredAt = measuredAt
        self.fastestModelID = fastestModelID
        self.fastestDisplayName = fastestDisplayName
        self.fastestP90Ms = fastestP90Ms
        self.fastestMeasuredAt = fastestMeasuredAt
    }

    public var hasQualified: Bool { recommendedModelID != nil }
}

public enum ModelRecommender {
    /// 纯推荐计算：过滤不可用/未测/超时 → 参数量大优先 → 同参数量官方优先 → 第一个为推荐。
    public static func recommend(stage: ModelStage,
                                 candidates: [ModelCandidate],
                                 benchmarks: [String: ModelBenchmarkResult],
                                 hardware: HardwareProfile) -> ModelRecommendation {
        let usable = candidates.filter { c in
            c.stage == stage && c.isInstalled && c.isAvailableInCurrentMode
                && hardware.memoryGB >= c.minimumMemoryGB
                && !(c.modelFileFingerprint ?? "").isEmpty
        }
        let measured: [(ModelCandidate, ModelBenchmarkResult)] = usable.compactMap { c in
            let key = ModelBenchmarkResult.key(stage: stage, modelID: c.modelID)
            guard let b = benchmarks[key], b.stage == stage, b.modelID == c.modelID,
                  b.isValid, b.machineFingerprint == hardware.fingerprint,
                  b.sampleCount >= ModelRecommendationRules.minValidSampleCount,
                  b.p90Ms.isFinite else { return nil }
            return (c, b)
        }
        let qualified = measured
            .filter { $0.1.p90Ms <= ModelRecommendationRules.maxQualifiedP90Ms }
            .sorted { lhs, rhs in
                if lhs.0.parameterBillions != rhs.0.parameterBillions {
                    return lhs.0.parameterBillions > rhs.0.parameterBillions
                }
                if lhs.0.isOfficial != rhs.0.isOfficial { return lhs.0.isOfficial && !rhs.0.isOfficial }
                if lhs.1.p90Ms != rhs.1.p90Ms { return lhs.1.p90Ms < rhs.1.p90Ms }
                return lhs.0.modelID < rhs.0.modelID
            }
        let fastest = measured.sorted { lhs, rhs in
            if lhs.1.p90Ms != rhs.1.p90Ms { return lhs.1.p90Ms < rhs.1.p90Ms }
            if lhs.0.parameterBillions != rhs.0.parameterBillions {
                return lhs.0.parameterBillions > rhs.0.parameterBillions
            }
            return lhs.0.modelID < rhs.0.modelID
        }.first
        let best = qualified.first
        return ModelRecommendation(
            stage: stage,
            recommendedModelID: best?.0.modelID,
            recommendedDisplayName: best?.0.displayName,
            basisP90Ms: best?.1.p90Ms,
            parameterBillions: best?.0.parameterBillions,
            measuredAt: best?.1.measuredAt,
            fastestModelID: fastest?.0.modelID,
            fastestDisplayName: fastest?.0.displayName,
            fastestP90Ms: fastest?.1.p90Ms,
            fastestMeasuredAt: fastest?.1.measuredAt)
    }
}

// MARK: - 阶段模型元数据（参数量 / 最低内存 / 官方或自由版）

public extension ASRTransformerModel {
    /// 参数量（十亿）。
    var parameterBillions: Double {
        switch self {
        case .qwen3_0_6b: return 0.6
        case .qwen3_1_7b: return 1.7
        }
    }

    /// 推荐过滤看总物理内存是否达到最低要求（8GB 机器不推荐 1.7B 识别）。
    var minimumMemoryGB: Int {
        switch self {
        case .qwen3_0_6b: return 8
        case .qwen3_1_7b: return 16
        }
    }
}

public extension TranslateTransformerModel {
    var parameterBillions: Double {
        switch self {
        case .qwen3_0_8b, .qwen3_0_8b_uncensored: return 0.8
        case .qwen3_4b, .qwen3_4b_official: return 4.0
        }
    }

    /// 推荐过滤看总物理内存是否达到最低要求（8GB 机器不推荐 4B 翻译/复核）。
    var minimumMemoryGB: Int {
        switch self {
        case .qwen3_0_8b, .qwen3_0_8b_uncensored: return 8
        case .qwen3_4b, .qwen3_4b_official: return 16
        }
    }
}

// MARK: - 自由版文案归一（兼容旧安装包 manifest 中残留的旧称）

public extension String {
    /// 旧模型包 manifest 的旧称（兼容映射）统一归一为「自由版」，不改写磁盘文件、不破坏校验码。
    var freeEditionWording: String {
        let legacy = "\u{65E0}\u{5BA1}\u{67E5}"
        return replacingOccurrences(of: legacy + "版", with: "自由版")
            .replacingOccurrences(of: legacy, with: "自由版")
    }
}
