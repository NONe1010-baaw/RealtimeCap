import Foundation
import RTCore

// MARK: - 验证页用的只读快照（2026-12-27 新增，不改原有逻辑）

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

extension AppModel {
    /// 验证页用：当前运行模式 / 配置下「识别」这一步该用的后端计划（只算计划，不启动采集）。
    var verifyASRPlan: ASRPlan { desiredASRPlan() }

    /// 验证页用：断句 / 端点判据与阈值的只读快照（直接调 AppModel 自己的判据函数，不另写一份）。
    var verifyEndpointSnapshot: VerifyEndpointSnapshot {
        VerifyEndpointSnapshot(
            punctuationSplits: Self.endsSentence("今天天气不错。"),
            plainTextNotEnded: !Self.endsSentence("hello everyone"),
            fusionContinues: ASRSentenceFusion.continues(current: "Hello everyone.",
                                                         incoming: "Hello everyone, welcome to today's technology news."),
            fusionSeparate: !ASRSentenceFusion.continues(current: "Hello everyone.",
                                                         incoming: "Please subscribe to our channel."),
            endpointSilence: Self.endpointSilence,
            endpointSentenceSilence: endpointSentenceSilence,
            maxCueAge: Self.maxCueAge)
    }
}
