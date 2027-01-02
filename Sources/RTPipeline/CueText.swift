import Foundation
import RTCore
import RTModel
import RTASR
import RTTranslation
import RTVerify
import RTStyle

// MARK: - CueText（阶段 3.3）
//
// 字幕文本比较的纯函数（原 AppModel 的 normalizedForCompare / isNearDuplicate /
// matchesSameCue / editDistance 逐字搬出）。AppModel 保留同名静态/实例转发。

public enum CueText {

    /// 同一实例追加内容可沿用前缀预览，识别器改写已有词时原译文不再对应。
    public static func canExtendPreview(from old: String, to new: String) -> Bool {
        if old == new { return true }
        let trim = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        let prefix = old.trimmingCharacters(in: trim)
        guard !prefix.isEmpty else { return false }
        guard let match = new.range(of: prefix, options: [.anchored, .caseInsensitive]) else { return false }
        if let last = prefix.last, last.isASCII && last.isLetter,
           let next = new[match.upperBound...].first, next.isASCII && next.isLetter { return false }
        return true
    }

    /// C：历史标记统一指纹（复用 RTModel.HistoryMark 的归一化 + SHA-256，确保全项目同口径）。
    public static func historyFingerprint(_ s: String) -> String {
        HistoryMark.fingerprint(s)
    }

    public static func normalizedForCompare(_ s: String) -> String {
        s.unicodeScalars.filter { !CharacterSet.punctuationCharacters.contains($0)
            && !CharacterSet.whitespacesAndNewlines.contains($0) }
            .map(String.init).joined()
    }

    /// 两条文本是否"几乎同一句"。
    ///
    /// 真实场景:同一句话被识别两次,第二次只差一个字(水缸 / 龟缸),或末尾多了省略号。
    /// 这种文本不相等、音频区间也可能前进,前两道闸都拦不住。
    /// 判据:去掉标点空白后,长度比 ≥ 0.85 且编辑距离 ≤ 3。
    public static func isNearDuplicate(_ a: String, _ b: String) -> Bool {
        let x = normalizedForCompare(a)
        let y = normalizedForCompare(b)
        guard !x.isEmpty, !y.isEmpty else { return false }
        if x == y { return true }
        let short = min(x.count, y.count), long = max(x.count, y.count)
        guard Double(short) / Double(long) >= 0.85 else { return false }
        return editDistance(Array(x), Array(y)) <= 3
    }

    /// 判断异步补翻请求和屏幕字幕是否仍属于同一句。
    /// ASR 可能在请求返回前补上少量词或标点;仅要求字符串完全相等会漏掉这类更新。
    public static func matchesSameCue(_ requested: String, _ displayed: String) -> Bool {
        let a = normalizedForCompare(requested)
        let b = normalizedForCompare(displayed)
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        let shorter = min(a.count, b.count)
        let longer = max(a.count, b.count)
        // 防止短前缀误撞到紧接着的另一句。
        return shorter >= 8 && Double(shorter) / Double(longer) >= 0.8
            && (a.hasPrefix(b) || b.hasPrefix(a))
    }

    /// 编辑距离(带提前退出):句子几十个字,朴素实现足够。
    public static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var cur = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                let cost = a[i-1] == b[j-1] ? 0 : 1
                cur[j] = min(prev[j] + 1, cur[j-1] + 1, prev[j-1] + cost)
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }
}
