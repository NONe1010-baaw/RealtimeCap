import Foundation
import Translation

/// 端侧翻译封装,并负责给出「单次翻译耗时」这一关键测量值。
///
/// 用 `TranslationSession(installedSource:target:preferredStrategy:)` 直接构造,
/// 不依赖 SwiftUI 的 `.translationTask()` 宿主——这是整条链路能跑在命令行里的前提。
public actor LanguageTranslator {

    public struct Outcome: Sendable {
        public let targetText: String
        public let elapsed: Double
    }

    public enum TranslatorError: Error, CustomStringConvertible {
        case languagePairNotInstalled(String)
        case strategyUnavailable

        public var description: String {
            switch self {
            case .languagePairNotInstalled(let d): return "语言对未就绪: \(d)"
            case .strategyUnavailable: return "当前系统不支持低延迟翻译策略"
            }
        }
    }

    private let session: TranslationSession
    private let label: String

    public init(
        source: Locale.Language,
        target: Locale.Language,
        lowLatency: Bool
    ) throws {
        guard #available(macOS 26.4, *) else { throw TranslatorError.strategyUnavailable }
        let strategy: TranslationSession.Strategy = lowLatency ? .lowLatency : .highFidelity
        self.session = TranslationSession(
            installedSource: source,
            target: target,
            preferredStrategy: strategy)
        self.label = "\(source.minimalIdentifier)->\(target.minimalIdentifier) \(lowLatency ? "lowLatency" : "highFidelity")"
    }

    public var description: String { label }

    /// 预热:让模型加载好,避免第一次翻译计入冷启动开销。
    public func warmUp() async throws {
        _ = try? await session.prepareTranslation()
    }

    public func translate(_ text: String) async throws -> Outcome {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Outcome(targetText: "", elapsed: 0) }
        let t0 = Date()
        let response = try await session.translate(trimmed)
        return Outcome(targetText: response.targetText, elapsed: Date().timeIntervalSince(t0))
    }

    /// 预检语言对状态;返回是否已安装。
    /// 这里用默认策略查询——与 App 实际使用的 Configuration 保持一致,
    /// 否则会出现"查询说 supported、实际却翻译不了"的错位。
    public static func status(source: Locale.Language, target: Locale.Language) async -> LanguageAvailability.Status {
        await LanguageAvailability().status(from: source, to: target)
    }

    public static func availableTargets(for source: Locale.Language) async -> [String] {
        let availability = LanguageAvailability()
        let langs = await availability.supportedLanguages
        return langs.map { $0.minimalIdentifier }.sorted()
    }
}
