import Foundation
import RTCore
import RTModel

/// `models_link.json` 的模型下载链接配置。
///
/// 程序不再内嵌任何模型下载链接或仓库绝对路径：每次点击下载都重新读取配置文件，
/// 按模型包 ID 取对应链接。配置查找顺序：
/// 1. 环境变量 `RTCAP_MODELS_LINK_PATH`（测试/开发显式指定）；
/// 2. `~/Library/Application Support/RealtimeCap/models_link.json`（用户可改的覆盖配置）；
/// 3. App Bundle `Contents/Resources/models_link.json`（随包发布的默认配置）；
/// 4. 当前工作目录 `Resources/models_link.json`（源码目录直接运行）。
public struct ModelsLinkFile: Equatable, Sendable {
    public var path: String
    public var url: URL
    public var expectedSHA256: String?

    public init(path: String, url: URL, expectedSHA256: String? = nil) {
        self.path = path
        self.url = url
        self.expectedSHA256 = expectedSHA256
    }
}

/// 单个模型包的配置值：要么是一个 `.rtmodelpack` 压缩包链接（字符串），
/// 要么是一组“包内相对路径 → 文件下载链接”的多文件来源（对象，`files` 字段）。
public enum ModelsLinkEntry: Equatable, Sendable {
    case archive(String)
    case files([String: String])
}

extension ModelsLinkEntry: Decodable {
    private struct FileEntry: Decodable {
        var files: [String: String]
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let s = try? container.decode(String.self) {
            self = .archive(s)
            return
        }
        let obj = try container.decode(FileEntry.self)
        self = .files(obj.files)
    }
}

/// 运行时下载条目（Python 引导器 / llama.cpp 压缩包），同样只从 models_link.json 读取。
public struct RuntimeLinkEntry: Codable, Equatable, Sendable {
    public var url: String
    public var sha256: String?

    public init(url: String, sha256: String? = nil) {
        self.url = url
        self.sha256 = sha256
    }
}

public struct RuntimeLinkConfig: Codable, Equatable, Sendable {
    public var uv: RuntimeLinkEntry?
    public var llama: RuntimeLinkEntry?
    public var pythonVersion: String?
    public var pythonPackages: [String]?

    public init(uv: RuntimeLinkEntry? = nil, llama: RuntimeLinkEntry? = nil,
                pythonVersion: String? = nil, pythonPackages: [String]? = nil) {
        self.uv = uv
        self.llama = llama
        self.pythonVersion = pythonVersion
        self.pythonPackages = pythonPackages
    }
}

public struct ModelsLinkConfig: Decodable, Equatable, Sendable {
    public var schemaVersion: Int?
    public var models: [String: ModelsLinkEntry]
    public var runtime: RuntimeLinkConfig?

    public init(schemaVersion: Int? = 1, models: [String: ModelsLinkEntry],
                runtime: RuntimeLinkConfig? = nil) {
        self.schemaVersion = schemaVersion
        self.models = models
        self.runtime = runtime
    }

    private enum CodingKeys: String, CodingKey { case schemaVersion, models, runtime }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion)
        models = try c.decode([String: ModelsLinkEntry].self, forKey: .models)
        runtime = try c.decodeIfPresent(RuntimeLinkConfig.self, forKey: .runtime)
    }

}

/// 运行时下载配置解析结果：缺配置/缺条目/链接非法都给出明确原因，不假装可下载。
public enum RuntimeLinksResolution: Equatable, Sendable {
    case configured(RuntimeLinkConfig)
    case missingConfig
    case invalidConfig(String)
    case missingEntry(String)
    case invalidEntry(String)

    public var config: RuntimeLinkConfig? {
        if case .configured(let c) = self { return c }
        return nil
    }

    public var failureReason: String {
        switch self {
        case .configured: return ""
        case .missingConfig: return "找不到 models_link.json 配置文件"
        case .invalidConfig(let detail): return detail
        case .missingEntry(let key): return "models_link.json 的 runtime 中缺少 \(key)"
        case .invalidEntry(let detail): return detail
        }
    }
}

public enum ModelLinkResolution: Equatable, Sendable {
    case configured(URL)
    case configuredFiles([ModelsLinkFile])
    case missingConfig
    case invalidConfig(String)
    case missingEntry(String)
    case emptyEntry(String)
    case invalidURL(String)

    public var url: URL? {
        if case .configured(let url) = self { return url }
        return nil
    }

    public var files: [ModelsLinkFile]? {
        if case .configuredFiles(let files) = self { return files }
        return nil
    }

    public var isConfigured: Bool {
        if case .configured = self { return true }
        if case .configuredFiles = self { return true }
        return false
    }

    public var failureReason: String {
        switch self {
        case .configured, .configuredFiles:
            return ""
        case .missingConfig:
            return "找不到 models_link.json 配置文件"
        case .invalidConfig(let detail):
            return "models_link.json 格式无效：\(detail)"
        case .missingEntry(let packID):
            return "models_link.json 的 models 中缺少 \(packID)"
        case .emptyEntry(let packID):
            return "models_link.json 中 \(packID) 的链接为空"
        case .invalidURL(let value):
            return "models_link.json 中的链接无效：\(value)"
        }
    }
}

public enum ModelLinksConfigLoader {
    public static let envKey = "RTCAP_MODELS_LINK_PATH"
    public static let fileName = "models_link.json"
    public static let supportedSchemaVersion = 1

    /// 找到当前生效的配置文件位置；不缓存，方便用户替换配置后立即生效。
    public static func configURL(bundle: Bundle = .main) -> URL? {
        let fm = FileManager.default
        let env = ProcessInfo.processInfo.environment
        if let raw = env[envKey]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let expanded = (raw as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded)
        }
        let userConfig = ModelPackPaths.appSupportRoot().appendingPathComponent(fileName)
        if fm.fileExists(atPath: userConfig.path) { return userConfig }
        if let res = bundle.resourceURL {
            let bundled = res.appendingPathComponent(fileName)
            if fm.fileExists(atPath: bundled.path) { return bundled }
        }
        let cwdConfig = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent("Resources").appendingPathComponent(fileName)
        if fm.fileExists(atPath: cwdConfig.path) { return cwdConfig }
        return nil
    }

    public static func resolve(packID: String, bundle: Bundle = .main) -> ModelLinkResolution {
        guard let configURL = configURL(bundle: bundle) else { return .missingConfig }
        let data: Data
        do {
            data = try Data(contentsOf: configURL)
        } catch {
            return .invalidConfig("无法读取 \(configURL.path)：\(error.localizedDescription)")
        }
        let config: ModelsLinkConfig
        do {
            config = try JSONDecoder().decode(ModelsLinkConfig.self, from: data)
        } catch {
            return .invalidConfig("JSON 解析失败：\(error.localizedDescription)")
        }
        if let version = config.schemaVersion, version != supportedSchemaVersion {
            return .invalidConfig("不支持的 schemaVersion=\(version)（当前支持 \(supportedSchemaVersion)）")
        }
        guard let entry = config.models[packID] else {
            return .missingEntry(packID)
        }
        let baseDir = configURL.deletingLastPathComponent()
        switch entry {
        case .archive(let raw):
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return .emptyEntry(packID) }
            guard let url = parseURL(trimmed, relativeTo: baseDir) else {
                return .invalidURL(trimmed)
            }
            return .configured(url)
        case .files(let map):
            guard !map.isEmpty else { return .emptyEntry(packID) }
            var out: [ModelsLinkFile] = []
            for path in map.keys.sorted() {
                guard ModelPackPathSafety.isSafeRelativePath(path) else {
                    return .invalidConfig("\(packID) 含非法文件路径：\(path)")
                }
                let raw = (map[path] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !raw.isEmpty else { return .emptyEntry(packID) }
                guard let url = parseURL(raw, relativeTo: baseDir) else {
                    return .invalidURL(raw)
                }
                out.append(ModelsLinkFile(path: path, url: url))
            }
            return .configuredFiles(out)
        }
    }

    /// 读取运行时配置（引导器 uv / llama.cpp 压缩包）。链接与校验和都来自 models_link.json。
    public static func runtimeLinks(bundle: Bundle = .main) -> RuntimeLinksResolution {
        guard let configURL = configURL(bundle: bundle) else { return .missingConfig }
        let data: Data
        do { data = try Data(contentsOf: configURL) } catch {
            return .invalidConfig("无法读取 \(configURL.path)：\(error.localizedDescription)")
        }
        let config: ModelsLinkConfig
        do { config = try JSONDecoder().decode(ModelsLinkConfig.self, from: data) } catch {
            return .invalidConfig("JSON 解析失败：\(error.localizedDescription)")
        }
        if let version = config.schemaVersion, version != supportedSchemaVersion {
            return .invalidConfig("不支持的 schemaVersion=\(version)（当前支持 \(supportedSchemaVersion)）")
        }
        guard let runtime = config.runtime else { return .missingEntry("runtime") }
        let baseDir = configURL.deletingLastPathComponent()
        for (key, entry) in [("runtime.uv", runtime.uv), ("runtime.llama", runtime.llama)] {
            guard let entry else { return .missingEntry(key) }
            let trimmed = entry.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, parseURL(trimmed, relativeTo: baseDir) != nil else {
                return .invalidEntry("\(key) 的下载链接无效：\(trimmed)")
            }
            if let hash = entry.sha256, !hash.isEmpty, !isSHA256Hex(hash) {
                return .invalidEntry("\(key) 的 sha256 格式无效：\(hash)")
            }
        }
        return .configured(runtime)
    }

    private static func isSHA256Hex(_ s: String) -> Bool {
        s.count == 64 && s.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0) }
    }

    /// 支持 http(s)://、file://、`~/...`、绝对路径，以及相对于配置文件所在目录的路径。
    private static func parseURL(_ raw: String, relativeTo baseDir: URL) -> URL? {
        let expanded = (raw as NSString).expandingTildeInPath
        if expanded.hasPrefix("~") {
            return URL(fileURLWithPath: expanded).standardizedFileURL
        }
        if expanded.hasPrefix("/") {
            return URL(fileURLWithPath: expanded).standardizedFileURL
        }
        if let url = URL(string: raw), let scheme = url.scheme?.lowercased() {
            switch scheme {
            case "http", "https":
                guard let host = url.host, !host.isEmpty else { return nil }
                return url
            case "file":
                guard !url.path.isEmpty else { return nil }
                return url
            default:
                return nil
            }
        }
        if raw.contains("://") { return nil }
        return URL(fileURLWithPath: expanded, relativeTo: baseDir).standardizedFileURL
    }
}