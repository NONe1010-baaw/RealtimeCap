import Foundation
import CryptoKit

// MARK: - 模型包领域模型（2026-12-29 界面改造 + 模型策略）
//
// 模型包 = manifest.json + models/（识别/翻译/复核模型）+ 可选 runtime/ + checksums.sha256。
// 支持目录或 zip 容器（扩展名 .rtmodelpack），也兼容单独选择模型文件夹（由导入器补 manifest）。
// 这里只放纯数据结构与校验/哈希函数，不读写 Application Support，不启动任何进程。

public enum ModelPackTag: String, Codable, CaseIterable, Hashable, Sendable {
    case standard
    case translationTuned = "translation-tuned"
    case uncensored
    case fast
    case highPrecision = "high-precision"
    case review

    public var label: String {
        switch self {
        case .standard: return "标准"
        case .translationTuned: return "翻译微调"
        case .uncensored: return "自由版"
        case .fast: return "轻量"
        case .highPrecision: return "高精度"
        case .review: return "可复核"
        }
    }
}

public enum ModelComponentRole: String, Codable, CaseIterable, Sendable {
    case asrTransformer = "asr-transformer"
    case asrFallback = "asr-fallback"
    case translation
    case review
    case runtime
    case systemSpeech = "system-speech"
    case systemTranslation = "system-translation"

    public var label: String {
        switch self {
        case .asrTransformer: return "识别"
        case .asrFallback: return "兜底识别"
        case .translation: return "翻译"
        case .review: return "复核"
        case .runtime: return "运行时"
        case .systemSpeech: return "系统识别资产"
        case .systemTranslation: return "系统机翻语言包"
        }
    }
}

public struct ModelPackComponent: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var role: ModelComponentRole
    /// 映射到现有 ASRTransformerModel / ASRFallbackModel / TranslateTransformerModel 的 rawValue。
    public var modelID: String
    public var name: String
    public var variant: ModelVariant
    public var required: Bool
    public var sizeBytes: Int64
    public var supportedLanguages: [String]
    public var tags: [ModelPackTag]
    public var license: String
    /// 组件位于模型包内的相对目录前缀（models/asr/...、models/mt/...、runtime/...）。
    public var relativePath: String?
    public var minMemoryGB: Double?

    public init(id: String, role: ModelComponentRole, modelID: String, name: String,
                variant: ModelVariant = .official, required: Bool = true, sizeBytes: Int64 = 0,
                supportedLanguages: [String] = [], tags: [ModelPackTag] = [], license: String = "Apache-2.0",
                relativePath: String? = nil, minMemoryGB: Double? = nil) {
        self.id = id; self.role = role; self.modelID = modelID; self.name = name
        self.variant = variant; self.required = required; self.sizeBytes = sizeBytes
        self.supportedLanguages = supportedLanguages; self.tags = tags; self.license = license
        self.relativePath = relativePath; self.minMemoryGB = minMemoryGB
    }
}

public struct ModelPackFile: Codable, Equatable, Sendable {
    public var path: String
    public var bytes: Int64
    public var sha256: String

    public init(path: String, bytes: Int64, sha256: String) {
        self.path = path; self.bytes = bytes; self.sha256 = sha256
    }
}

public struct ModelPackManifest: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var packID: String
    public var version: String
    public var displayName: String
    public var summary: String
    public var components: [ModelPackComponent]
    public var files: [ModelPackFile]
    public var totalSize: Int64
    public var minMemoryGB: Double
    public var supportedLanguages: [String]
    public var checksum: String
    public var createdAt: String
    public var license: String
    public var tags: [ModelPackTag]
    public var variant: ModelVariant

    public init(schemaVersion: Int = 1, packID: String, version: String, displayName: String,
                summary: String = "", components: [ModelPackComponent], files: [ModelPackFile],
                totalSize: Int64? = nil, minMemoryGB: Double, supportedLanguages: [String] = [],
                checksum: String? = nil, createdAt: String = ModelPackManifest.nowISO(),
                license: String = "Apache-2.0", tags: [ModelPackTag] = [.standard],
                variant: ModelVariant = .official) {
        self.schemaVersion = schemaVersion; self.packID = packID; self.version = version
        self.displayName = displayName; self.summary = summary; self.components = components
        self.files = files
        self.totalSize = totalSize ?? files.reduce(0) { $0 + $1.bytes }
        self.minMemoryGB = minMemoryGB; self.supportedLanguages = supportedLanguages
        self.checksum = checksum ?? ModelPackManifest.canonicalChecksum(files: files)
        self.createdAt = createdAt; self.license = license; self.tags = tags; self.variant = variant
    }

    public static func nowISO(_ date: Date = Date()) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    /// 校验清单自身的完整性（不触碰磁盘）：schema、ID/版本、ASR 必须官方版、文件路径与哈希格式。
    public func validate() throws {
        guard schemaVersion == 1 else { throw ModelPackError.invalidManifest("不支持的 schemaVersion：\(schemaVersion)") }
        guard Self.validToken(packID) else { throw ModelPackError.invalidManifest("packID 非法：\(packID)") }
        guard Self.validToken(version) else { throw ModelPackError.invalidManifest("version 非法：\(version)") }
        guard !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ModelPackError.invalidManifest("displayName 为空")
        }
        guard !components.isEmpty else { throw ModelPackError.invalidManifest("组件列表为空") }
        guard minMemoryGB > 0 else { throw ModelPackError.invalidManifest("minMemoryGB 必须大于 0") }
        var ids = Set<String>()
        for c in components {
            guard !c.id.isEmpty, ids.insert(c.id).inserted else {
                throw ModelPackError.invalidManifest("组件 id 为空或重复：\(c.id)")
            }
            guard !c.modelID.isEmpty else { throw ModelPackError.invalidManifest("组件缺少 modelID：\(c.id)") }
            // 模型策略硬约束：ASR、运行时、VAD、系统组件只允许官方原版；自由版只用于翻译/复核。
            if c.variant != .official {
                switch c.role {
                case .asrTransformer, .asrFallback:
                    throw ModelPackError.invalidManifest("ASR 组件只允许官方原版：\(c.name)")
                case .runtime, .systemSpeech, .systemTranslation:
                    throw ModelPackError.invalidManifest("运行时/VAD/系统组件只允许官方原版：\(c.name)")
                default:
                    break
                }
            }
            if let rel = c.relativePath, !rel.isEmpty, !ModelPackPathSafety.isSafeRelativePath(rel) {
                throw ModelPackError.invalidManifest("组件路径越界：\(rel)")
            }
        }
        var paths = Set<String>()
        for f in files {
            guard ModelPackPathSafety.isSafeRelativePath(f.path) else {
                throw ModelPackError.invalidManifest("文件路径越界：\(f.path)")
            }
            guard paths.insert(f.path).inserted else { throw ModelPackError.invalidManifest("文件路径重复：\(f.path)") }
            guard f.bytes >= 0 else { throw ModelPackError.invalidManifest("文件大小非法：\(f.path)") }
            guard Self.validSHA256(f.sha256) else { throw ModelPackError.invalidManifest("SHA-256 格式非法：\(f.path)") }
        }
        let sum = files.reduce(Int64(0)) { $0 + $1.bytes }
        if !files.isEmpty {
            guard sum == totalSize else { throw ModelPackError.invalidManifest("totalSize 与文件列表不一致") }
        } else {
            guard totalSize >= 0 else { throw ModelPackError.invalidManifest("totalSize 非法") }
        }
        guard Self.validSHA256(checksum) else { throw ModelPackError.invalidManifest("checksum 格式非法") }
        guard checksum == Self.canonicalChecksum(files: files) else {
            throw ModelPackError.checksumMismatch("manifest checksum 与文件列表不一致")
        }
        // 注意：包级 variant=.uncensored 表示“含自由版翻译/复核组件”，可同时携带官方 ASR/运行时组件；
        // 具体阶段是否官方以组件自身的 variant 为准（绝不把官方 ASR 误标成自由版）。
    }

    /// checksum 定义：按 path 排序后的 "path\0sha256\n" 的 SHA-256。
    public static func canonicalChecksum(files: [ModelPackFile]) -> String {
        let sorted = files.sorted { $0.path < $1.path }
        var data = Data()
        for f in sorted {
            data.append(contentsOf: f.path.utf8)
            data.append(0)
            data.append(contentsOf: f.sha256.lowercased().utf8)
            data.append(10)
        }
        return sha256Hex(data)
    }

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(fileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1_048_576) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func validSHA256(_ s: String) -> Bool {
        s.count == 64 && s.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    public static func validToken(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 80 && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-") && $0 != "/" }
    }
}

public struct InstalledModelPack: Identifiable, Equatable, Sendable {
    public var id: String { "\(manifest.packID)@\(manifest.version)" }
    public var manifest: ModelPackManifest
    public var rootURL: URL
    public var installedAt: String
    public var source: String
    public var isActive: Bool
    public var isLegacy: Bool
    public var isBuiltIn: Bool
    /// 展示用名称/摘要/组件名：旧安装 manifest 中的旧称统一显示为「自由版」。
    public var displayTitle: String { manifest.displayName.freeEditionWording }
    public var displaySummary: String { manifest.summary.freeEditionWording }
    public var displayComponentSummary: String {
        manifest.components.map { $0.name.freeEditionWording }.joined(separator: " + ")
    }

    public init(manifest: ModelPackManifest, rootURL: URL, installedAt: String,
                source: String, isActive: Bool = true, isLegacy: Bool = false, isBuiltIn: Bool = false) {
        self.manifest = manifest; self.rootURL = rootURL; self.installedAt = installedAt
        self.source = source; self.isActive = isActive; self.isLegacy = isLegacy; self.isBuiltIn = isBuiltIn
    }
}

public enum ModelPackError: Error, LocalizedError, Equatable {
    case invalidManifest(String)
    case checksumMismatch(String)
    case pathEscape(String)
    case unsupportedContainer(String)
    case diskSpaceInsufficient(need: Int64, available: Int64)
    case noDownloadSource(String)
    case runningBusy(String)
    case packNotFound(String)
    case runtimeMissing(String)
    case io(String)

    public var errorDescription: String? {
        switch self {
        case .invalidManifest(let s): return "模型包 manifest 无效：\(s)"
        case .checksumMismatch(let s): return "校验失败：\(s)"
        case .pathEscape(let s): return "模型包包含越界路径或符号链接：\(s)"
        case .unsupportedContainer(let s): return "不支持的模型包格式：\(s)"
        case .diskSpaceInsufficient(let need, let available):
            return "磁盘空间不足：需要 \(OfflineAssetFormatter.bytes(need))，可用 \(OfflineAssetFormatter.bytes(available))"
        case .noDownloadSource(let s): return "未配置下载源：\(s)"
        case .runningBusy(let s): return "运行中不能修改模型包：\(s)（请先停止翻译）"
        case .packNotFound(let s): return "找不到模型包：\(s)"
        case .runtimeMissing(let s): return "缺少运行时：\(s)"
        case .io(let s): return "文件操作失败：\(s)"
        }
    }
}

public enum OfflineAssetFormatter {
    public static func bytes(_ n: Int64) -> String {
        if n <= 0 { return "0 KB" }
        let mb = Double(n) / 1_048_576
        if mb >= 1000 { return String(format: "%.1f GB", mb / 1024) }
        if mb >= 1 { return String(format: "%.0f MB", mb) }
        return String(format: "%.0f KB", max(1, Double(n) / 1024))
    }
}

public enum ModelPackPathSafety {
    /// 合法的包内相对路径：非空、非绝对、不含 `.`/`..` 组件、不含 NUL 与反斜杠。
    public static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.contains("\0"), !path.contains("\\") else { return false }
        guard !path.hasPrefix("/"), !path.hasPrefix("~") else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return false }
        for p in parts where p.isEmpty || p == "." || p == ".." { return false }
        return true
    }

    /// 把相对路径解析到 root 内，并再次确认标准化后仍在 root 边界内。
    public static func resolve(root: URL, relativePath: String) throws -> URL {
        guard isSafeRelativePath(relativePath) else { throw ModelPackError.pathEscape(relativePath) }
        let rootStd = root.standardizedFileURL
        let url = rootStd.appendingPathComponent(relativePath).standardizedFileURL
        let prefix = rootStd.path.hasSuffix("/") ? rootStd.path : rootStd.path + "/"
        guard url.path == rootStd.path || url.path.hasPrefix(prefix) else {
            throw ModelPackError.pathEscape(relativePath)
        }
        return url
    }
}
