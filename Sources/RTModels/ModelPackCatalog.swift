import Foundation
import RTCore
import RTModel

/// 获取模型页的内置模型包清单。展示用大小/内存/组件都从这里（清单）读取，视图不写死数字。
public struct BuiltInModelPack: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable { case standard, highPrecision, uncensored, fallback }
    public var id: String
    public var kind: Kind
    public var manifest: ModelPackManifest
    public var isRecommended: Bool
    public var downloadFileName: String { "\(id).rtmodelpack" }

    public var title: String { manifest.displayName }
    public var totalSizeText: String {
        manifest.totalSize == 0 ? "系统自带" : OfflineAssetFormatter.bytes(manifest.totalSize)
    }
    public var minMemoryText: String { String(format: "%.0fGB", manifest.minMemoryGB) }
    public var componentSummary: String {
        manifest.components.map(\.name).joined(separator: " + ")
    }
}

public enum ModelPackCatalog {
    public static let fallbackPackID = "realtimecap-fallback"
    public static let standardUncensoredPackID = "realtimecap-standard-uncensored"
    public static let highPrecisionUncensoredPackID = "realtimecap-high-precision-uncensored"

    /// P1-1：内置官方模型包对应的默认场景预设（标准包 0.8B / 高精度包 4B 官方）。
    public static func scenePreset(forPackID packID: String) -> ModelScenePreset? {
        ModelScenePreset.packDefault(packID: packID)
    }

    public static func builtInPacks() -> [BuiltInModelPack] {
        let standard = BuiltInModelPack(
            id: "realtimecap-standard", kind: .standard,
            manifest: ModelPackManifest(
                packID: "realtimecap-standard", version: "1.0.0",
                displayName: "标准包", summary: "Qwen3-ASR 0.6B 官方 + Qwen3.5 0.8B 官方 · 适合大多数 Mac",
                components: [
                    ModelPackComponent(id: "asr-qwen3-asr-0.6b", role: .asrTransformer, modelID: ASRTransformerModel.qwen3_0_6b.rawValue,
                                       name: "Qwen3-ASR 0.6B", variant: .official, sizeBytes: 801_000_000,
                                       supportedLanguages: ["zh", "en", "ja", "ko", "yue", "multi"], tags: [.standard, .fast],
                                       license: "Apache-2.0", relativePath: "models/asr/\(ASRTransformerModel.qwen3_0_6b.dirName)", minMemoryGB: 8),
                    ModelPackComponent(id: "mt-qwen3.5-0.8b", role: .translation, modelID: TranslateTransformerModel.qwen3_0_8b.rawValue,
                                       name: "Qwen3.5 0.8B 官方", variant: .official, sizeBytes: 1_040_000_000,
                                       supportedLanguages: ["zh", "en", "ja", "ko", "multi"], tags: [.standard, .fast, .review],
                                       license: "Qwen License", relativePath: "models/mt/qwen3.5-0.8b", minMemoryGB: 4),
                ], files: [], totalSize: 1_841_000_000, minMemoryGB: 8,
                supportedLanguages: ["zh", "en", "ja", "ko", "yue", "multi"],
                license: "Apache-2.0 / Qwen License", tags: [.standard, .fast], variant: .official),
            isRecommended: true)
        let high = BuiltInModelPack(
            id: "realtimecap-high-precision", kind: .highPrecision,
            manifest: ModelPackManifest(
                packID: "realtimecap-high-precision", version: "1.0.0",
                displayName: "高精度包", summary: "Qwen3-ASR 1.7B 官方 + Qwen3.5 4B 官方（翻译/复核）· 需要 16GB+ 内存",
                components: [
                    ModelPackComponent(id: "asr-qwen3-asr-1.7b", role: .asrTransformer, modelID: ASRTransformerModel.qwen3_1_7b.rawValue,
                                       name: "Qwen3-ASR 1.7B", variant: .official, sizeBytes: 2_000_000_000,
                                       supportedLanguages: ["zh", "en", "ja", "ko", "yue", "multi"], tags: [.highPrecision],
                                       license: "Apache-2.0", relativePath: "models/asr/\(ASRTransformerModel.qwen3_1_7b.dirName)", minMemoryGB: 16),
                    ModelPackComponent(id: "mt-qwen3.5-4b-official", role: .translation, modelID: TranslateTransformerModel.qwen3_4b_official.rawValue,
                                       name: "Qwen3.5 4B 官方", variant: .official, sizeBytes: 2_800_000_000,
                                       supportedLanguages: ["zh", "en", "ja", "ko", "multi"], tags: [.highPrecision, .review],
                                       license: "Qwen License", relativePath: "models/mt/qwen3.5-4b-official", minMemoryGB: 8),
                ], files: [], totalSize: 4_800_000_000, minMemoryGB: 16,
                supportedLanguages: ["zh", "en", "ja", "ko", "yue", "multi"],
                license: "Apache-2.0 / Qwen License", tags: [.highPrecision, .review], variant: .official),
            isRecommended: false)
        let standardUncensored = BuiltInModelPack(
            id: standardUncensoredPackID, kind: .uncensored,
            manifest: ModelPackManifest(
                packID: standardUncensoredPackID, version: "1.0.0",
                displayName: "标准包无审查版", summary: "Qwen3.5 0.8B 无审查（翻译/复核）· 需配合标准包或高精度包提供识别模型",
                components: [
                    ModelPackComponent(id: "mt-qwen3.5-0.8b-uncensored", role: .translation, modelID: TranslateTransformerModel.qwen3_0_8b_uncensored.rawValue,
                                       name: "Qwen3.5 0.8B 无审查", variant: .uncensored, sizeBytes: 1_058_593_857,
                                       supportedLanguages: ["zh", "en", "ja", "ko", "multi"], tags: [.uncensored, .review],
                                       license: "Qwen License", relativePath: "models/mt/qwen3.5-0.8b-abliterated", minMemoryGB: 4),
                ], files: [], totalSize: 1_058_593_857, minMemoryGB: 8,
                supportedLanguages: ["zh", "en", "ja", "ko", "multi"],
                license: "Qwen License", tags: [.uncensored, .review], variant: .uncensored),
            isRecommended: false)
        let highPrecisionUncensored = BuiltInModelPack(
            id: highPrecisionUncensoredPackID, kind: .uncensored,
            manifest: ModelPackManifest(
                packID: highPrecisionUncensoredPackID, version: "1.0.0",
                displayName: "高精度包无审查版", summary: "Qwen3.5 4B 无审查（翻译/复核）· 需配合标准包或高精度包提供识别模型",
                components: [
                    ModelPackComponent(id: "mt-qwen3.5-4b-uncensored", role: .translation, modelID: TranslateTransformerModel.qwen3_4b.rawValue,
                                       name: "Qwen3.5 4B 无审查", variant: .uncensored, sizeBytes: 3_074_409_779,
                                       supportedLanguages: ["zh", "en", "ja", "ko", "multi"], tags: [.uncensored, .review],
                                       license: "Qwen License", relativePath: "models/mt/qwen3.5-4b-abliterated", minMemoryGB: 8),
                ], files: [], totalSize: 3_074_409_779, minMemoryGB: 16,
                supportedLanguages: ["zh", "en", "ja", "ko", "multi"],
                license: "Qwen License", tags: [.uncensored, .review], variant: .uncensored),
            isRecommended: false)
        let fallback = BuiltInModelPack(
            id: fallbackPackID, kind: .fallback,
            manifest: ModelPackManifest(
                packID: fallbackPackID, version: "1.0.0",
                displayName: "仅兜底包", summary: "系统语音资产 + 本机机翻语言包 · 不下载 Transformer 权重",
                components: [
                    ModelPackComponent(id: "sys-speech", role: .systemSpeech, modelID: "system", name: "系统语音资产",
                                       variant: .official, required: true, sizeBytes: 0, tags: [.fast], license: "Apple 系统自带"),
                    ModelPackComponent(id: "sys-mt", role: .systemTranslation, modelID: "local-machine", name: "本机机翻语言包",
                                       variant: .official, required: true, sizeBytes: 0, tags: [.fast], license: "系统自带"),
                ], files: [], totalSize: 0, minMemoryGB: 2,
                supportedLanguages: ["zh", "en", "ja", "ko", "multi"], license: "系统自带", tags: [.fast], variant: .official),
            isRecommended: false)
        return [standard, standardUncensored, high, highPrecisionUncensored, fallback]
    }

    /// 模型下载链接只从 `models_link.json` 读取（不内嵌在程序里）。
    /// 每次调用都重新读文件，用户改完配置后无需重启即可生效。
    public static func downloadLink(for pack: BuiltInModelPack, bundle: Bundle = .main) -> ModelLinkResolution {
        ModelLinksConfigLoader.resolve(packID: pack.id, bundle: bundle)
    }

    /// 兼容旧调用：解析不到或链接无效时返回 nil，由下载器明确报错「未配置下载源」，不静默换模型。
    public static func downloadURL(for pack: BuiltInModelPack, bundle: Bundle = .main) -> URL? {
        downloadLink(for: pack, bundle: bundle).url
    }
}
