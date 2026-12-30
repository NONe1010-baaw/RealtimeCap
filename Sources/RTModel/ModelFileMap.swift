import Foundation

// 模型文件相对路径映射（值类型层唯一来源）。
// RTModels / RTTranslation / RTUI 都只依赖 RTModel，避免模型资产模块反向依赖翻译引擎。
public extension TranslateTransformerModel {
    /// 翻译模型主 GGUF 相对 `models/mt` 的路径。
    var relativeModelFile: String {
        switch self {
        case .qwen3_0_8b: return "qwen3.5-0.8b/Qwen3.5-0.8B-Q4_K_M.gguf"
        case .qwen3_4b: return "qwen3.5-4b-abliterated/Huihui-Qwen3.5-4B-abliterated.Q4_K_M.gguf"
        case .qwen3_4b_official: return "qwen3.5-4b-official/Qwen3.5-4B-Q4_K_M.gguf"
        case .qwen3_0_8b_uncensored: return "qwen3.5-0.8b-abliterated/Qwen3.5-0.8B-abliterated.Q4_K_M.gguf"
        }
    }
}
