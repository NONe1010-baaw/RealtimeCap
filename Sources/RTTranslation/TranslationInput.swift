import Foundation
import RTModel

extension TranslationRequest {
    /// 预览可能只翻译末尾子句。调度与本机引擎按同一输入范围判断能否共享结果。
    public var coversFullSource: Bool {
        priority != .preview || LocalLLMTranslator.previewSource(text) == text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// 仅改写送入模型的明确金额，字幕原文、句子身份和历史都保留识别原文。
enum TranslationInput {
    private static let hundreds = [
        "ten", "eleven", "twelve", "thirteen", "fourteen",
        "fifteen", "sixteen", "seventeen", "eighteen", "nineteen"
    ]
    private static let amount = try! NSRegularExpression(
        pattern: #"\b("# + hundreds.joined(separator: "|") + #")\s+hundred(?=\s+(?:dollars|euros|pounds|yen|yuan)\b)"#,
        options: .caseInsensitive)

    /// 口语里的 twelve hundred dollars 容易被小模型误读成 12 或 12000。
    /// 不处理年份、估数、未说完的金额或没有明确计量词的数字。
    static func normalizeAmounts(_ source: String) -> String {
        guard source.localizedCaseInsensitiveContains("hundred") else { return source }
        let matches = amount.matches(in: source, range: NSRange(source.startIndex..., in: source))
        let input = source as NSString
        let result = NSMutableString(string: source)
        for match in matches.reversed() {
            let word = input.substring(with: match.range(at: 1)).lowercased()
            guard let index = hundreds.firstIndex(of: word) else { continue }
            result.replaceCharacters(in: match.range, with: String((index + 10) * 100))
        }
        return result as String
    }
}
