import Foundation
import RTModel

/// 翻译执行端口：生产由 `TranslationEngine` 实现；测试可注入可控的假引擎验证单飞/配额。
@MainActor
public protocol TranslationPerforming: AnyObject {
    func translate(_ text: String) async throws -> (String, Double)
    func translateOffline(_ text: String) async throws -> (String, Double)
    /// 可选的端侧低延迟草稿，不能复用为模型终稿。语言包未就绪时立即返回 nil。
    func quickLocalPreview(_ text: String) async -> RawTranslation?
    func noteBackend(_ s: String)
    /// 当前翻译路由身份（运行模式/翻译模型/目标语言）；用于作业与缓存失效隔离。
    var translationIdentity: String { get }

    /// 结构化请求入口（上下文/优先级/预算/截止时间）。旧实现只实现 translate(_:) 时自动降级转发，
    /// 保持已有单测 mock 与探针零改动。
    func translate(_ request: TranslationRequest) async throws -> (String, Double)

    func translateRouted(_ request: TranslationRequest) async throws -> RawTranslation

    /// 极短句第二译文（直译提示），只作为复核对照证据；不支持/未走 Transformer 返回 nil。
    func translateSecondary(_ text: String) async throws -> (String, Double)?
}

public extension TranslationPerforming {
    var translationIdentity: String { "" }
    func translateRouted(_ request: TranslationRequest) async throws -> RawTranslation {
        let (text, elapsed) = try await translate(request)
        return RawTranslation(text: text, elapsed: elapsed)
    }
    func quickLocalPreview(_ text: String) async -> RawTranslation? { nil }
    func translate(_ request: TranslationRequest) async throws -> (String, Double) {
        try await translate(request.text)
    }
    func translateSecondary(_ text: String) async throws -> (String, Double)? { nil }
}

extension TranslationEngine: TranslationPerforming {}

/// 单条翻译作业的共享结果（原始译文，不含定稿校验）。
public struct RawTranslation: Sendable, Equatable {
    public let text: String
    public let elapsed: Double

    public let route: TranslationRouteKind

    public init(text: String, elapsed: Double, route: TranslationRouteKind = .transformer) {
        self.route = route
        self.text = text
        self.elapsed = elapsed
    }
}

public enum RawTranslationResult: Sendable, Equatable {
    case success(RawTranslation)
    case failure(String)
}

/// P0-2 单飞键：同一句同一版本共享一次 engine.translate；无句号时退回文本键。
public enum TranslationJobKey {
    /// scope = 源/目标语言 + 模型/路由身份；旧测试不传 scope 保持原键。
    public static func make(text: String, sentenceID: Int?, revision: Int?, scope: String = "") -> String {
        let base: String
        if let sentenceID {
            base = "sentence:\(sentenceID)#\(revision ?? -1)"
        } else {
            base = "text:\(text.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
        return scope.isEmpty ? base : "\(base)|\(scope)"
    }
}
