import Foundation
import RTModel
import RTCore

/// 复核阶段独立选择的解析结果：只报告选定模型是否可用，不偷偷替换成另一个模型。
public struct ReviewModelTarget: Equatable, Sendable {
    public let preference: ReviewModelPreference
    public let model: TranslateTransformerModel
    public let isInstalled: Bool
    public let sharesTranslationServer: Bool

    public init(preference: ReviewModelPreference, model: TranslateTransformerModel,
                isInstalled: Bool, sharesTranslationServer: Bool) {
        self.preference = preference; self.model = model
        self.isInstalled = isInstalled; self.sharesTranslationServer = sharesTranslationServer
    }
}

public extension ReviewModelPreference {
    /// 解析固定模型/同翻译模型，并检查本机是否安装（不包含任何静默回退）。
    func resolveTarget(translationModel: TranslateTransformerModel) -> ReviewModelTarget {
        let target: TranslateTransformerModel
        switch self {
        case .sameAsTranslation: target = translationModel
        default: target = fixedModel ?? .qwen3_0_8b
        }
        return ReviewModelTarget(preference: self, model: target,
                                 isInstalled: LocalLLMTranslator.modelInstalled(target),
                                 sharesTranslationServer: target == translationModel)
    }
}
