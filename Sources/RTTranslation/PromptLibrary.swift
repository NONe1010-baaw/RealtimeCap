import Foundation
import RTCore

/// P-总纲 §5：提示词与调用参数资源化、带版本号。
/// 资源位于 `Resources/prompts/<用途>-v<版本>.txt` 与 `params-v<版本>.json`；
/// 代码只保留版本常量与加载/模板替换逻辑，改提示词=换版本文件并跑 L3 评测。
public enum PromptLibrary {

    public static let version = "v3"

    /// 调用参数（模型默认、温度、最大 token、超时）；数值改动进 `params-v<版本>.json`。
    public struct Params: Decodable, Sendable {
        public struct Translation: Decodable, Sendable {
            public let temperature: Double
            public let maxTokens: Int
            public let timeoutSeconds: Double
        }
        public struct Retry: Decodable, Sendable {
            public let temperature: Double
            public let maxTokensBase: Int
            public let maxTokensScale: Int
            public let maxTokensMin: Int
            public let maxTokensMax: Int
            public func maxTokens(forTextLength n: Int) -> Int {
                min(maxTokensMax, max(maxTokensMin, n * maxTokensScale + maxTokensBase))
            }
        }
        public struct DefaultModels: Decodable, Sendable {
            public let translation: String
            public let review: String
        }
        public let version: String
        public let defaultModels: DefaultModels
        public let translation: Translation
        public let strictRetry: Retry
        public let review: Retry
    }

    public static let params: Params = loadParams()

    /// 读取 `Resources/prompts/<name>`；保留文件末尾换行之外的原文。
    public static func raw(_ name: String) -> String {
        guard let url = RuntimePaths.promptFileURL(name) else {
            preconditionFailure("缺少提示词资源：Resources/prompts/\(name)")
        }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            preconditionFailure("提示词资源无法读取：\(url.path)")
        }
        return text.replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: CharacterSet.newlines)
    }

    public static func template(_ name: String, vars: [String: String]) -> String {
        var text = raw(name)
        for (key, value) in vars {
            text = text.replacingOccurrences(of: "{{\(key)}}", with: value)
        }
        return text
    }

    private static func loadParams() -> Params {
        let name = "params-\(version).json"
        guard let url = RuntimePaths.promptFileURL(name),
              let data = try? Data(contentsOf: url) else {
            preconditionFailure("缺少提示词参数配置：Resources/prompts/\(name)")
        }
        do {
            let p = try JSONDecoder().decode(Params.self, from: data)
            precondition(p.version == version, "提示词参数版本不一致：\(p.version) != \(version)")
            return p
        } catch {
            preconditionFailure("提示词参数解析失败（\(name)）：\(error)")
        }
    }
}
