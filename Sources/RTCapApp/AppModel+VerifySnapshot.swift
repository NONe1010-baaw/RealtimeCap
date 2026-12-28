import Foundation
import RTCore
import RTModel
import RTPipeline
import RTASR
import RTTranslation
import RTVerify

// MARK: - VerifySnapshotProviding 实现（阶段 4 从 RTModel/VerifySnapshot.swift 拆回装配层）

@MainActor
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