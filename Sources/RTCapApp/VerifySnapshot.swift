import Foundation
import RTCore

// MARK: - 验证页用的只读快照（2026-12-27 新增，不改原有逻辑；阶段 2 扩为端口协议）

/// 「断句与端点」那一步要核对的判据与阈值（只读快照）。
struct VerifyEndpointSnapshot {
    let punctuationSplits: Bool        // 句号/感叹号结尾 → 算句末
    let plainTextNotEnded: Bool        // 普通文本 → 不算句末
    let fusionContinues: Bool          // 同一句的续写 → 判为同一句
    let fusionSeparate: Bool           // 另一句 → 判为不同句
    let endpointSilence: Double        // 普通停顿多少秒断句
    let endpointSentenceSilence: Double // 句末阈值（按当前识别块长动态算）
    let maxCueAge: Double              // 单句最长寿命（秒）
}

/// 体验验证中心（`VerifyCenter`）要的全部输入，打包成一个只读值 —— 验证中心不再认识 AppModel。
struct VerifySnapshot {
    var isRunning: Bool
    var sourceLocale: String
    var targetLocale: String
    var translationMode: TranslationMode
    var runMode: RunMode
    var routingStatusText: String
    var asrTransformerModel: ASRTransformerModel
    var asrFallbackModel: ASRFallbackModel
    var mtTransformerModel: TranslateTransformerModel
    var currentSource: String
    var currentTarget: String
    var cues: [Cue]
    var progressiveLatencyMs: Double
}

/// 验证中心只读快照端口（阶段 2：去反向依赖；阶段 4 随 RTModel/Ports.swift 走）。
/// 只有验证中心需要的 4 个成员：读快照、读端点判据、算识别计划、无历史时当场译一句。
@MainActor
protocol VerifySnapshotProviding: AnyObject {
    var verifySnapshot: VerifySnapshot { get }
    var verifyEndpoint: VerifyEndpointSnapshot { get }
    var verifyASRPlan: ASRPlan { get }
    /// 无历史时当场跑一次定稿翻译（不改模型、不改路由状态，auto_fallback 结束后恢复原状）。
    func verifyTranslateDemo(_ source: String) async throws -> (text: String, elapsed: Double)
}

extension AppModel: VerifySnapshotProviding {

    /// 验证页用：当前运行状态 / 配置 / 屏上文本的只读快照。
    var verifySnapshot: VerifySnapshot {
        VerifySnapshot(
            isRunning: isRunning,
            sourceLocale: sourceLocale,
            targetLocale: targetLocale,
            translationMode: translationMode,
            runMode: runMode,
            routingStatusText: routingStatusText,
            asrTransformerModel: asrTransformerModel,
            asrFallbackModel: asrFallbackModel,
            mtTransformerModel: mtTransformerModel,
            currentSource: currentSource,
            currentTarget: currentTarget,
            cues: cues,
            progressiveLatencyMs: progressiveLatencyMs)
    }

    /// 验证页用：当前运行模式 / 配置下「识别」这一步该用的后端计划（只算计划，不启动采集）。
    var verifyASRPlan: ASRPlan { desiredASRPlan() }

    /// 验证页用：断句 / 端点判据与阈值的只读快照（直接调 AppModel 自己的判据函数，不另写一份）。
    var verifyEndpoint: VerifyEndpointSnapshot {
        VerifyEndpointSnapshot(
            punctuationSplits: EndpointSplitter.endsSentence("今天天气不错。"),
            plainTextNotEnded: !EndpointSplitter.endsSentence("hello everyone"),
            fusionContinues: ASRSentenceFusion.continues(current: "Hello everyone.",
                                                         incoming: "Hello everyone, welcome to today's technology news."),
            fusionSeparate: !ASRSentenceFusion.continues(current: "Hello everyone.",
                                                         incoming: "Please subscribe to our channel."),
            endpointSilence: EndpointSplitter.endpointSilence,
            endpointSentenceSilence: EndpointSplitter.sentenceSilence(for: asrActivePlan),
            maxCueAge: EndpointSplitter.maxCueAge)
    }

    /// 无历史时当场跑一次定稿翻译：不改模型、不改持久路由状态（auto_fallback 结束后恢复原状）。
    func verifyTranslateDemo(_ source: String) async throws -> (text: String, elapsed: Double) {
        let wasFallback = engine.mtPhase == .fallback
        if runMode == .autoFallback { engine.resetSwitch() }
        defer {
            if runMode == .autoFallback {
                if wasFallback { _ = engine.useFallback(true) } else { engine.resetSwitch() }
            }
        }
        let (out, elapsed) = try await engine.translate(source)
        return (text: out, elapsed: elapsed)
    }
}