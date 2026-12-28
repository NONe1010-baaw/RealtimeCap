import Foundation
import RTCore
import RTModel

/// 识别文本「同一句改写」融合判据（独立小模块，2026-12-27）。
///
/// 背景：Qwen3-ASR 流式把块长从 2.0s 调到 0.5s 后，模型每 0.5 秒就会改写当前句
/// （Today. → Today is twelve. → Today is December 2. → …）。
/// AppModel 原来只把「前缀延续」（text.hasPrefix(currentSource)）或
/// 「近似重复」（isNearDuplicate：去标点后长度比 ≥0.85 且编辑距离 ≤3）当成同一句；
/// 稍大一点的改写就会命中 startsNewLine → 把半句顶上去定稿 → 碎句。
///
/// 这里补一条纯函数判据：归一化（去标点/空白，和 AppModel.normalizedForCompare 同口径）
/// 后按编辑距离算相似度，≥55% 视作同一句的改写。放在单独文件里，方便审和合并；
/// AppModel.handle 只改两处调用。
public enum ASRSentenceFusion {
    /// 归一化：去标点、空白、换行。
    public static func normalized(_ s: String) -> String {
        s.unicodeScalars.filter {
            !CharacterSet.punctuationCharacters.contains($0)
                && !CharacterSet.whitespacesAndNewlines.contains($0)
        }.map(String.init).joined()
    }

    /// Levenshtein 编辑距离（按 Unicode 标量）。
    public static func editDistance(_ a: [Unicode.Scalar], _ b: [Unicode.Scalar]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var cur = prev
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }

    /// 新到的文本是不是「屏上这一句」的延续或改写（而不是下一句）。
    /// - 前缀延续（任一方向）→ true（沿用原判据）
    /// - 归一化后相等 → true
    /// - 归一化公共前缀 ≥ 较短者的 60%（且 ≥2 字）→ true（尾部在改字/长大的同句改写）
    /// - 归一化后编辑距离相似度 ≥ 55%（d/max ≤ 0.45）→ true（改写）
    ///
    /// 2026-12-27 合入时补「公共前缀」一条：0.5s 块实测有两种改写，编辑距离相似度会掉到 0.55 以下
    /// 被误判成下一句（屏上把半句顶上去 → 碎句）：
    ///   Today is December 2. → Today is December twenty-seventh.（d/max = 0.46）
    ///   我们可以用微。 → 我们可以用 Whisper。（d/max = 0.54）
    /// 两条都是「开头没变、尾部改写/长出来」，公共前缀覆盖率 94% / 83%。
    public static func continues(current: String, incoming: String) -> Bool {
        if current.isEmpty || incoming.isEmpty { return false }
        if incoming.hasPrefix(current) || current.hasPrefix(incoming) { return true }
        let a = normalized(current), b = normalized(incoming)
        if a.isEmpty || b.isEmpty { return false }
        if a == b { return true }
        let pa = Array(a.unicodeScalars), pb = Array(b.unicodeScalars)
        let shorter = min(pa.count, pb.count)
        var common = 0
        while common < shorter, pa[common] == pb[common] { common += 1 }
        if common >= 2, shorter > 0, Double(common) / Double(shorter) >= 0.6 { return true }
        let m = max(pa.count, pb.count)
        let d = editDistance(pa, pb)
        return Double(d) / Double(m) <= 0.45
    }
}
