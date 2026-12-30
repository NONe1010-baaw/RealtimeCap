import Foundation
import AppKit
import Speech
import RTCore
import RTModel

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

    public init(id: String, title: String, bytes: Int64, kind: Kind, family: Family) {
        self.id = id
        self.title = title
        self.bytes = bytes
        self.kind = kind
        self.family = family
    }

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

    public static let defaultAssetsRoot = "/System/Library/AssetsV2"

    /// 测试/验证可指向临时目录；正式运行固定读系统资产目录。
    public static var assetsRoot: String {
        if let raw = ProcessInfo.processInfo.environment["RTCAP_SYSTEM_ASSETS_ROOT"], !raw.isEmpty {
            return raw
        }
        return defaultAssetsRoot
    }

    /// Apple 把识别与翻译模型都放在 AssetsV2 下，一个语言包就是一个 `.asset` 目录，
    /// 目录名是 SHA 哈希，真正的身份写在 Info.plist 的 CFBundleName 里。
    static let families: [(name: String, family: OfflineAssetPack.Family)] = [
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

// MARK: - 系统语音资产清理

public struct SystemAssetCleanupOutcome: Sendable, Equatable {
    public var removedCount: Int
    public var freedBytes: Int64
    public var message: String

    public init(removedCount: Int, freedBytes: Int64, message: String) {
        self.removedCount = removedCount
        self.freedBytes = freedBytes
        self.message = message
    }
}

public enum SystemAssetCleanupError: Error, LocalizedError, Equatable {
    case cancelled
    case invalidTarget(String)
    case commandFailed(Int32, String)
    case stillPresent([String])

    public var errorDescription: String? {
        switch self {
        case .cancelled:
            return "已取消管理员授权，系统语音资产未删除。"
        case .invalidTarget(let p):
            return "拒绝删除非系统语音资产目录：\(p)"
        case .commandFailed(let code, let out):
            return "系统拒绝了删除操作（码 \(code)）：\(out)"
        case .stillPresent(let paths):
            return "删除后仍有资产存在：\(paths.joined(separator: "、"))"
        }
    }
}

/// 系统语音资产（/System/Library/AssetsV2 下 Apple 管理的 .asset）清理。
///
/// `Speech.AssetInventory` 只提供下载/预留/释放预留，没有公开删除接口；这些目录属于 root。
/// 因此 App 提供「清理」入口：
/// - 正式系统目录：通过 osascript 请求管理员授权后删除选中的 .asset 目录；
/// - 测试/验证目录（RTCAP_SYSTEM_ASSETS_ROOT）：直接删除，便于自动化验证同一套路径校验与流程；
/// - 同时提供一键打开系统设置「语言与地区」作为免授权备选。
public enum SystemAssetCleaner {
    public static func assetDirectory(for pack: OfflineAssetPack,
                                      assetsRoot: String = OfflineModels.assetsRoot) -> URL? {
        let parts = pack.id.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 else { return nil }
        let family = parts[0], entry = parts[1]
        guard OfflineModels.families.contains(where: { $0.name == family }),
              entry.hasSuffix(".asset"), !entry.contains(".."), !entry.hasPrefix(".") else {
            return nil
        }
        return URL(fileURLWithPath: assetsRoot, isDirectory: true)
            .appendingPathComponent(family, isDirectory: true)
            .appendingPathComponent("purpose_auto", isDirectory: true)
            .appendingPathComponent(entry, isDirectory: true)
    }

    public static func remove(_ packs: [OfflineAssetPack],
                              assetsRoot: String = OfflineModels.assetsRoot) async throws -> SystemAssetCleanupOutcome {
        let fm = FileManager.default
        var targets: [URL] = []
        var bytes: Int64 = 0
        for pack in packs {
            guard let url = assetDirectory(for: pack, assetsRoot: assetsRoot) else {
                throw SystemAssetCleanupError.invalidTarget(pack.id)
            }
            guard fm.fileExists(atPath: url.path) else { continue }
            targets.append(url)
            bytes += pack.bytes
        }
        guard !targets.isEmpty else {
            return SystemAssetCleanupOutcome(removedCount: 0, freedBytes: 0, message: "没有需要删除的系统语音资产。")
        }

        let usesSystemRoot = URL(fileURLWithPath: assetsRoot).standardizedFileURL.path == OfflineModels.defaultAssetsRoot
        if usesSystemRoot {
            let script = appleScript(for: targets)
            let result = try runAdminAppleScript(script)
            if result.code != 0 {
                let combined = result.output.lowercased()
                if result.code == 1 && (combined.contains("-128") || combined.contains("cancel") || combined.contains("取消")) {
                    throw SystemAssetCleanupError.cancelled
                }
                throw SystemAssetCleanupError.commandFailed(result.code, String(result.output.suffix(240)))
            }
        } else {
            for url in targets {
                try fm.removeItem(at: url)
            }
        }

        let remaining = targets.filter { fm.fileExists(atPath: $0.path) }.map(\.lastPathComponent)
        guard remaining.isEmpty else { throw SystemAssetCleanupError.stillPresent(remaining) }
        return SystemAssetCleanupOutcome(
            removedCount: targets.count,
            freedBytes: bytes,
            message: "已删除 \(targets.count) 项系统语音资产，释放约 \(OfflineAssetSummary.mbText(bytes))。")
    }

    /// 生成管理员删除脚本（独立函数便于单测校验路径白名单与引号转义）。
    public static func appleScript(for urls: [URL]) -> String {
        let quoted = urls.map { "'" + shellSingleQuote($0.path) + "'" }.joined(separator: " ")
        let cmd = "/bin/rm -rf -- \(quoted) 2>&1"
        let escaped = cmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "do shell script \"\(escaped)\" with administrator privileges"
    }

    private static func shellSingleQuote(_ s: String) -> String {
        s.replacingOccurrences(of: "'", with: "'\\''")
    }

    public static func openSystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Localization-Settings.extension") {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
        }
    }

    private static func runAdminAppleScript(_ script: String) throws -> (code: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }
}
