import Foundation
import Speech
import RTCore
import RTModel
import RTASR
import RTTranslation
import RTVerify
import RTStyle

/// 端侧模型的占用与就绪状态。
///
/// 用户对这个产品的硬要求是「不担心占用，但要提示占用」，所以这里既是数据源
/// 也是提示文案的来源：每个语言包的体积都从资产目录现算，不写死常量——
/// 系统更新语言包后数字会跟着变，不会出现「界面说 300MB、实际下了 1G」的落差。
public struct OfflineAssetPack: Identifiable, Sendable {
    public let id: String
    /// 展示名，如「语音识别 en」「翻译 en↔zh↔ja↔ko」
    public let title: String
    public let bytes: Int64
    /// 里面的角色：识别 / 翻译 / 公共组件
    public let kind: Kind
    /// 属于哪个系统资产族。两族都可能有识别包，必须分开算，否则会重复计数。
    public let family: Family

    public enum Kind: String, Sendable { case speech, translation, shared }
    public enum Family: String, Sendable { case speech, translation }

    public var mb: Double { Double(bytes) / 1_048_576 }
}

public struct OfflineAssetSummary: Sendable {
    public var packs: [OfflineAssetPack] = []
    /// 系统报告的已装识别语言（框架视角，不是从磁盘猜的）
    public var installedLocales: [String] = []

    public var speechFamilyBytes: Int64 { sum { $0.family == .speech } }
    public var translationFamilyBytes: Int64 { sum { $0.family == .translation } }
    /// 磁盘上端侧模型的总占用
    public var totalBytes: Int64 { speechFamilyBytes + translationFamilyBytes }

    /// 当前语言对实际会用到的：源语言识别包 + 翻译包 + 公共组件。
    /// 用户看到的「为一个语言对付出多少」就是这个数。
    public func activeBytes(sourceToken: String) -> Int64 {
        let asr = packs.first {
            $0.family == .speech && $0.kind == .speech
                && $0.title.lowercased().hasSuffix(sourceToken.lowercased())
        }?.bytes ?? 0
        let mt = packs.filter { $0.kind == .translation }.reduce(0) { $0 + $1.bytes }
        let shared = packs.filter { $0.kind == .shared }.reduce(0) { $0 + $1.bytes }
        return asr + mt + shared
    }

    /// 源语言对应的识别包体积
    public func speechBytes(sourceToken: String) -> Int64 {
        packs.first {
            $0.family == .speech && $0.kind == .speech
                && $0.title.lowercased().hasSuffix(sourceToken.lowercased())
        }?.bytes ?? 0
    }

    public var translationBytes: Int64 {
        packs.filter { $0.kind == .translation }.reduce(0) { $0 + $1.bytes }
    }

    public var sharedBytes: Int64 {
        packs.filter { $0.kind == .shared }.reduce(0) { $0 + $1.bytes }
    }

    private func sum(_ where_: (OfflineAssetPack) -> Bool) -> Int64 {
        packs.filter(where_).reduce(0) { $0 + $1.bytes }
    }

    public static func mbText(_ bytes: Int64) -> String {
        let mb = Double(bytes) / 1_048_576
        // 1000 起就按 GB 显示（1016 MB 的翻译模型目录 = 1.0 GB，与 du -h 口径一致）
        if mb >= 1000 { return String(format: "%.1f GB", mb / 1024) }
        return String(format: "%.0f MB", mb)
    }
}

public enum OfflineModels {

    private static let assetsRoot = "/System/Library/AssetsV2"

    /// Apple 把识别与翻译模型都放在 AssetsV2 下，一个语言包就是一个 `.asset` 目录，
    /// 目录名是 SHA 哈希，真正的身份写在 Info.plist 的 CFBundleName 里。
    private static let families: [(name: String, family: OfflineAssetPack.Family)] = [
        ("com_apple_MobileAsset_UAF_Speech_AutomaticSpeechRecognition", .speech),
        ("com_apple_MobileAsset_UAF_Translation_Assets", .translation)
    ]

    /// 扫描磁盘。调用方应放在后台线程——这里要遍历一千多个文件。
    public static func scan() -> OfflineAssetSummary {
        var summary = OfflineAssetSummary()
        let fm = FileManager.default

        for (name, family) in families {
            let base = "\(assetsRoot)/\(name)/purpose_auto"
            guard let entries = try? fm.contentsOfDirectory(atPath: base) else { continue }
            for entry in entries where entry.hasSuffix(".asset") {
                let dir = "\(base)/\(entry)"
                guard let spec = specifier(in: dir) else { continue }
                let bytes = directorySize(dir)
                guard bytes > 0 else { continue }
                summary.packs.append(OfflineAssetPack(
                    id: "\(name)/\(entry)",
                    title: displayTitle(for: spec),
                    bytes: bytes,
                    kind: kind(of: spec),
                    family: family))
            }
        }

        summary.packs.sort { $0.bytes > $1.bytes }
        return summary
    }

    /// 系统报告的已装识别语言。磁盘上有包 ≠ 框架认为可用，
    /// 以框架为准，避免「文件在但识别不了」这种假就绪。
    public static func installedSpeechLocales() async -> [String] {
        await SpeechTranscriber.installedLocales
            .map { $0.identifier(.bcp47) }
            .sorted()
    }

    public static func speechInstalled(_ locale: String, in list: [String]) -> Bool {
        let want = locale.replacingOccurrences(of: "_", with: "-").lowercased()
        return list.contains {
            $0.replacingOccurrences(of: "_", with: "-").lowercased() == want
        }
    }

    /// 语言代码 → 资产里的语言标记（en → en，zh-Hans → cmn/zh）
    public static func token(for locale: String) -> String {
        let l = locale.lowercased()
        if l.hasPrefix("zh") { return "cmn" }
        return String(l.prefix(2))
    }

    // MARK: 内部

    private static func specifier(in dir: String) -> String? {
        let plist = dir + "/Info.plist"
        guard let data = FileManager.default.contents(atPath: plist),
              let obj = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let name = obj["CFBundleName"] as? String
        else { return nil }
        return name
    }

    private static func kind(of spec: String) -> OfflineAssetPack.Kind {
        if spec.contains(".mt.") { return .translation }
        if spec.contains(".asr.") { return .speech }
        return .shared
    }

    private static func displayTitle(for spec: String) -> String {
        // com.apple.speech.asr.transcription.en
        if let r = spec.range(of: "asr.transcription.") {
            return "语音识别 " + String(spec[r.upperBound...])
        }
        if spec.contains("mt.bi-") {
            return "翻译 en↔zh↔ja↔ko"
        }
        if spec.contains("language.identification") { return "语言自动识别" }
        if spec.contains("endpointer") { return "断句检测" }
        if spec.contains("lid") { return "语言判定" }
        if spec.contains("pb.") {
            // P3-4：不用 last! 强解包
            return "短语库 " + (spec.components(separatedBy: "pb.").last ?? spec).uppercased()
        }
        if spec.contains("config") { return "模型配置" }
        return spec.replacingOccurrences(of: "com.apple.sequoia.asset.", with: "")
    }

    /// 递归累加已分配大小。用 `totalFileAllocatedSize` 而不是 `fileSize`，
    /// 后者会把稀疏文件和压缩包算小，和 Finder 显示的数字对不上。
    private static func directorySize(_ path: String) -> Int64 {
        let url = URL(fileURLWithPath: path)
        guard let en = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]) else { return 0 }

        var total: Int64 = 0
        for case let f as URL in en {
            guard let v = try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]),
                  v.isRegularFile == true else { continue }
            total += Int64(v.totalFileAllocatedSize ?? 0)
        }
        return total
    }
}
