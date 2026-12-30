import CryptoKit
import Foundation
import RTCore
import RTModel

// MARK: - 模型推荐缓存与模型文件指纹（2026-12-30）

public struct CachedModelBenchmark: Codable, Equatable, Sendable {
    public let stage: ModelStage
    public let modelID: String
    public let modelFileFingerprint: String
    public let result: ModelBenchmarkResult

    public init(stage: ModelStage, modelID: String, modelFileFingerprint: String,
                result: ModelBenchmarkResult) {
        self.stage = stage
        self.modelID = modelID
        self.modelFileFingerprint = modelFileFingerprint
        self.result = result
    }
}

public struct ModelRecommendationCacheFile: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let hardwareFingerprint: String
    public let ruleVersion: Int
    public let entries: [String: CachedModelBenchmark]
    public let updatedAt: Date?

    public init(schemaVersion: Int = 1, hardwareFingerprint: String, ruleVersion: Int,
                entries: [String: CachedModelBenchmark], updatedAt: Date? = nil) {
        self.schemaVersion = schemaVersion
        self.hardwareFingerprint = hardwareFingerprint
        self.ruleVersion = ruleVersion
        self.entries = entries
        self.updatedAt = updatedAt
    }
}

/// 推荐结果缓存：`~/Library/Application Support/RealtimeCap/model_recommendation.json`。
/// 缓存键包含机器/芯片、物理内存、macOS 版本、App 版本、规则版本，以及每个模型自己的
/// `stage + modelID + 模型文件指纹`。JSON 损坏时安全回退为“未测速”（load 返回 nil），不崩溃。
public final class ModelRecommendationStore {
    public let fileURL: URL

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? ModelPackPaths.appSupportRoot()
            .appendingPathComponent("model_recommendation.json")
    }

    public func load() -> ModelRecommendationCacheFile? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let file = try? decoder.decode(ModelRecommendationCacheFile.self, from: data) else {
            return nil
        }
        guard file.schemaVersion == 1 else { return nil }
        return file
    }

    @discardableResult
    public func save(_ file: ModelRecommendationCacheFile) -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: fileURL.deletingLastPathComponent(),
                                   withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(file)
            try data.write(to: fileURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            return true
        } catch {
            Log.write("recommendation: 保存测速缓存失败：\(error.localizedDescription)")
            return false
        }
    }
}

/// 模型文件校验值：路径 + 体积 + 修改时间的 SHA-256 摘要（轻量，避免每次启动重算 3GB 权重）。
/// 模型重装 / 更新（体积或 mtime 变化）会自然使缓存失效。
public enum ModelFileFingerprint {
    public static func asr(_ model: ASRTransformerModel) -> String? {
        guard let dir = RuntimePaths.speechModelDirectory(named: model.dirName) else { return nil }
        let weights = dir.appendingPathComponent("weights.safetensors")
        let target = FileManager.default.fileExists(atPath: weights.path) ? weights : dir
        return fingerprint(at: target)
    }

    public static func translation(_ model: TranslateTransformerModel) -> String? {
        guard let url = RuntimePaths.translateModelFileURL(relativePath: model.relativeModelFile),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return fingerprint(at: url)
    }

    public static func fingerprint(at url: URL) -> String? {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path) else { return nil }
        let isDir = (attrs[.type] as? FileAttributeType) == .typeDirectory
        let size: Int64
        let mtime: TimeInterval
        if isDir {
            // 目录型识别模型：以目录内权重/配置文件的总和与最新 mtime 作为目录指纹。
            var total: Int64 = 0
            var latest: Date = .distantPast
            if let en = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) {
                for case let u as URL in en {
                    guard let v = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                          v.isRegularFile == true else { continue }
                    total += Int64(v.fileSize ?? 0)
                    if let d = v.contentModificationDate, d > latest { latest = d }
                }
            }
            guard total > 0 else { return nil }
            size = total
            mtime = latest.timeIntervalSince1970
        } else {
            size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            guard size > 0 else { return nil }
            mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        }
        let raw = "\(url.standardizedFileURL.path)|\(size)|\(Int64(mtime))"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
