import Foundation
import RTModel

/// 极短句双译一致性：主译文（口语意译）与第二译文（忠实直译）只做对照，不直接裁定对错；
/// 差异超阈值或第二译文违反语言合同时标为冲突，交给独立复核模型裁决。
public enum ShortUtteranceConsistency {
    /// 归一化后字符级相似度阈值（0…1）：低于它视为两路译文分歧明显。
    /// P1-4：0.55 对合法的同义改写过严（实测 "I teach chemistry." 两版正确译文 0.38 被误报分歧、
    /// 白跑一遍 4B 复核）；降到 0.30 仍能拦截明显错译（如 "这真是一句。" vs "不可能。" = 0）。
    public static let similarityThreshold: Double = 0.30

    /// 去掉空白、标点与大小写后的比较串（中文按字、拉丁按字母，避免标点差异放大编辑距离）。
    public static func normalize(_ text: String) -> String {
        let lower = text.lowercased()
        let scalars = lower.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        return String(String.UnicodeScalarView(scalars))
    }

    /// 归一化编辑距离相似度；两串都空为 1，一空一非空为 0。
    public static func similarity(_ a: String, _ b: String) -> Double {
        let x = Array(normalize(a)), y = Array(normalize(b))
        if x.isEmpty && y.isEmpty { return 1 }
        if x.isEmpty || y.isEmpty { return 0 }
        var prev = Array(0...y.count)
        var cur = Array(repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            cur[0] = i
            for j in 1...y.count {
                let cost = x[i - 1] == y[j - 1] ? 0 : 1
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &cur)
        }
        let dist = Double(prev[y.count])
        let maxLen = Double(max(x.count, y.count))
        return max(0, 1 - dist / maxLen)
    }

    public struct Verdict: Equatable, Sendable {
        public let alternateUsable: Bool
        public let similarity: Double
        public let conflict: Bool
        public let reason: String
    }

    /// 判定两路译文是否冲突：第二译文不可用/违反语言合同，或两路相似度低于阈值。
    public static func judge(source: String, primary: String, alternate: String,
                             targetLocale: String) -> Verdict {
        let alt = alternate.trimmingCharacters(in: .whitespacesAndNewlines)
        let usable = !alt.isEmpty
            && TranslationText.isUsableTranslation(source: source, target: alt, targetLocale: targetLocale)
        guard usable else {
            let why = alt.isEmpty ? "第二译文为空"
                : (TranslationText.languageViolation(source: source, target: alt, targetLocale: targetLocale) ?? "第二译文不可用")
            return Verdict(alternateUsable: false, similarity: 0, conflict: true, reason: why)
        }
        let sim = similarity(primary, alt)
        let conflict = sim < similarityThreshold
        return Verdict(alternateUsable: true, similarity: sim, conflict: conflict,
                       reason: conflict ? String(format: "双译相似度 %.2f < %.2f", sim, similarityThreshold) : "双译一致")
    }
}
