import Foundation

// MARK: - 验证页用的只读快照（2026-12-27 新增，不改原有逻辑；阶段 2 扩为端口协议）

/// 「断句与端点」那一步要核对的判据与阈值（只读快照）。
public struct VerifyEndpointSnapshot {
    public init(punctuationSplits: Bool, plainTextNotEnded: Bool, fusionContinues: Bool, fusionSeparate: Bool, endpointSilence: Double, endpointSentenceSilence: Double, maxCueAge: Double) {
        self.punctuationSplits = punctuationSplits; self.plainTextNotEnded = plainTextNotEnded; self.fusionContinues = fusionContinues; self.fusionSeparate = fusionSeparate
        self.endpointSilence = endpointSilence; self.endpointSentenceSilence = endpointSentenceSilence; self.maxCueAge = maxCueAge
    }
    public let punctuationSplits: Bool        // 句号/感叹号结尾 → 算句末
    public let plainTextNotEnded: Bool        // 普通文本 → 不算句末
    public let fusionContinues: Bool          // 同一句的续写 → 判为同一句
    public let fusionSeparate: Bool           // 另一句 → 判为不同句
    public let endpointSilence: Double        // 普通停顿多少秒断句
    public let endpointSentenceSilence: Double // 句末阈值（按当前识别块长动态算）
    public let maxCueAge: Double              // 单句最长寿命（秒）
}

/// 体验验证中心（`VerifyCenter`）要的全部输入，打包成一个只读值 —— 验证中心不再认识 AppModel。
public struct VerifySnapshot {
    public init(isRunning: Bool, sourceLocale: String, targetLocale: String, translationMode: TranslationMode, runMode: RunMode, routingStatusText: String, asrTransformerModel: ASRTransformerModel, asrFallbackModel: ASRFallbackModel, mtTransformerModel: TranslateTransformerModel, currentSource: String, currentTarget: String, cues: [Cue], progressiveLatencyMs: Double) {
        self.isRunning = isRunning; self.sourceLocale = sourceLocale; self.targetLocale = targetLocale; self.translationMode = translationMode; self.runMode = runMode
        self.routingStatusText = routingStatusText; self.asrTransformerModel = asrTransformerModel; self.asrFallbackModel = asrFallbackModel; self.mtTransformerModel = mtTransformerModel
        self.currentSource = currentSource; self.currentTarget = currentTarget; self.cues = cues; self.progressiveLatencyMs = progressiveLatencyMs
    }
    public var isRunning: Bool
    public var sourceLocale: String
    public var targetLocale: String
    public var translationMode: TranslationMode
    public var runMode: RunMode
    public var routingStatusText: String
    public var asrTransformerModel: ASRTransformerModel
    public var asrFallbackModel: ASRFallbackModel
    public var mtTransformerModel: TranslateTransformerModel
    public var currentSource: String
    public var currentTarget: String
    public var cues: [Cue]
    public var progressiveLatencyMs: Double
}

/// 验证中心只读快照端口（阶段 2：去反向依赖；阶段 4 随 RTModel/Ports.swift 走）。
/// 只有验证中心需要的 4 个成员：读快照、读端点判据、算识别计划、无历史时当场译一句。
@MainActor
public protocol VerifySnapshotProviding: AnyObject {
    var verifySnapshot: VerifySnapshot { get }
    var verifyEndpoint: VerifyEndpointSnapshot { get }
    var verifyASRPlan: ASRPlan { get }
    /// 无历史时当场跑一次定稿翻译（不改模型、不改路由状态，auto_fallback 结束后恢复原状）。
    func verifyTranslateDemo(_ source: String) async throws -> (text: String, elapsed: Double)
}
