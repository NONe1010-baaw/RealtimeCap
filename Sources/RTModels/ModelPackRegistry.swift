import Foundation
import RTCore
import RTModel

public struct ModelDefaults: Equatable, Sendable {
    public var runMode: RunMode
    public var asrTransformer: ASRTransformerModel
    public var asrFallback: ASRFallbackModel
    public var mtTransformer: TranslateTransformerModel
    public var reviewPreference: ReviewModelPreference

    public init(runMode: RunMode, asrTransformer: ASRTransformerModel,
                asrFallback: ASRFallbackModel, mtTransformer: TranslateTransformerModel,
                reviewPreference: ReviewModelPreference) {
        self.runMode = runMode; self.asrTransformer = asrTransformer
        self.asrFallback = asrFallback; self.mtTransformer = mtTransformer
        self.reviewPreference = reviewPreference
    }
}

public struct ModelAssetRow: Identifiable, Equatable, Sendable {
    public var id: String
    public var modelID: String
    public var name: String
    public var role: ModelComponentRole
    public var variant: ModelVariant
    public var tags: [ModelPackTag]
    public var supportedLanguages: [String]
    public var license: String
    public var sizeBytes: Int64
    public var minMemoryGB: Double
    public var isInstalled: Bool
    public var isDefault: Bool
    public var isLegacy: Bool
    public var isRemovable: Bool
    public var packID: String?
    public var version: String?
    public var path: String?

    public init(id: String, modelID: String, name: String, role: ModelComponentRole,
                variant: ModelVariant, tags: [ModelPackTag] = [], supportedLanguages: [String] = [],
                license: String = "", sizeBytes: Int64 = 0, minMemoryGB: Double = 0,
                isInstalled: Bool = false, isDefault: Bool = false, isLegacy: Bool = false,
                isRemovable: Bool = false, packID: String? = nil, version: String? = nil, path: String? = nil) {
        self.id = id; self.modelID = modelID; self.name = name; self.role = role
        self.variant = variant; self.tags = tags; self.supportedLanguages = supportedLanguages
        self.license = license; self.sizeBytes = sizeBytes; self.minMemoryGB = minMemoryGB
        self.isInstalled = isInstalled; self.isDefault = isDefault; self.isLegacy = isLegacy
        self.isRemovable = isRemovable; self.packID = packID; self.version = version; self.path = path
    }

    public var sizeText: String {
        if role == .systemSpeech || role == .systemTranslation { return "系统自带" }
        return OfflineAssetFormatter.bytes(sizeBytes)
    }

    public var statusText: String {
        if !isInstalled { return "缺失" }
        if role == .review { return "已安装" }
        return isDefault ? "已安装 · 默认" : "已安装 · 按需使用"
    }

    public var selectionActionLabel: String {
        role == .review ? "设为复核模型" : "设为默认"
    }
}

public struct ModelRuntimeRow: Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var detail: String
    public var version: String
    public var sizeBytes: Int64
    public var installed: Bool
    public var inUse: Bool
    public var path: String?
    public var source: String

    public init(id: String, name: String, detail: String, version: String, sizeBytes: Int64,
                installed: Bool, inUse: Bool, path: String?, source: String) {
        self.id = id; self.name = name; self.detail = detail; self.version = version
        self.sizeBytes = sizeBytes; self.installed = installed; self.inUse = inUse
        self.path = path; self.source = source
    }

    public var sizeText: String { installed ? OfflineAssetFormatter.bytes(sizeBytes) : "—" }
}

public struct ModelStorageSummary: Equatable, Sendable {
    public var modelsBytes: Int64 = 0
    public var runtimeBytes: Int64 = 0
    public var offlineBytes: Int64 = 0
    public var totalBytes: Int64 { modelsBytes + runtimeBytes + offlineBytes }
    public var volumeCapacity: Int64 = 0

    public init() {}

    public var summaryText: String {
        "模型 \(OfflineAssetFormatter.bytes(modelsBytes)) · 运行时 \(OfflineAssetFormatter.bytes(runtimeBytes)) · 离线包 \(OfflineAssetFormatter.bytes(offlineBytes))"
    }
}

public struct ModelPackHistoryEntry: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var date: String
    public var action: String
    public var packID: String
    public var version: String
    public var detail: String
    public var success: Bool

    public init(id: String = UUID().uuidString, date: String = ModelPackManifest.nowISO(),
                action: String, packID: String, version: String, detail: String, success: Bool = true) {
        self.id = id; self.date = date; self.action = action; self.packID = packID
        self.version = version; self.detail = detail; self.success = success
    }
}

public enum ModelPackScan {
    public struct PackMeta: Codable, Equatable, Sendable {
        public var installedAt: String
        public var source: String
        public init(installedAt: String, source: String) { self.installedAt = installedAt; self.source = source }
    }

    public static func installedPacks(modelsRoot: URL, activeVersions: [String: String],
                                      metadata: [String: PackMeta]) -> (packs: [InstalledModelPack], invalid: [String]) {
        var packs: [InstalledModelPack] = []
        var invalid: [String] = []
        for root in ModelPackPaths.installedPackRoots(modelsRoot) {
            let manifestURL = root.appendingPathComponent("manifest.json")
            do {
                let data = try Data(contentsOf: manifestURL)
                let m = try JSONDecoder().decode(ModelPackManifest.self, from: data)
                try m.validate()
                let meta = metadata["\(m.packID)@\(m.version)"]
                packs.append(InstalledModelPack(manifest: m, rootURL: root,
                                                installedAt: meta?.installedAt ?? m.createdAt,
                                                source: meta?.source ?? "本机导入",
                                                isActive: activeVersions[m.packID] == m.version,
                                                isLegacy: false, isBuiltIn: false))
            } catch {
                invalid.append("\(root.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        return (packs.sorted { ($0.manifest.packID, $0.manifest.version) < ($1.manifest.packID, $1.manifest.version) }, invalid)
    }

    public static func legacyPack() -> InstalledModelPack? {
        var comps: [ModelPackComponent] = []
        var bytes: Int64 = 0
        for m in ASRTransformerModel.allCases {
            if let dir = RuntimePaths.speechModelDirectory(named: m.dirName) {
                let sz = cachedDirectorySize(dir)
                comps.append(ModelPackComponent(id: "asr-\(m.rawValue)", role: .asrTransformer, modelID: m.rawValue,
                                                name: m.label, variant: .official, sizeBytes: sz,
                                                supportedLanguages: ["zh", "en", "ja", "ko", "yue", "multi"],
                                                tags: [.standard], relativePath: "models/asr/\(m.dirName)", minMemoryGB: m == .qwen3_1_7b ? 16 : 8))
                bytes += sz
            }
        }
        for m in ASRFallbackModel.allCases where m != .system {
            if let dir = RuntimePaths.speechModelDirectory(named: m.dirName) {
                let sz = cachedDirectorySize(dir)
                comps.append(ModelPackComponent(id: "fallback-\(m.rawValue)", role: .asrFallback, modelID: m.rawValue,
                                                name: m.label, variant: .official, sizeBytes: sz,
                                                supportedLanguages: ["zh", "en", "ja", "ko", "yue"], tags: [.fast],
                                                relativePath: "models/asr/\(m.dirName)", minMemoryGB: 4))
                bytes += sz
            }
        }
        if let vad = RuntimePaths.sharedVADFileURL() {
            let sz = fileSize(vad); bytes += sz
            comps.append(ModelPackComponent(id: "vad-silero", role: .runtime, modelID: "silero-vad", name: "Silero VAD",
                                            variant: .official, required: false, sizeBytes: sz, relativePath: "models/asr/silero_vad.onnx"))
        }
        for m in TranslateTransformerModel.allCases {
            if let file = RuntimePaths.translateModelFileURL(relativePath: m.relativeModelFile) {
                let dir = file.deletingLastPathComponent()
                let sz = cachedDirectorySize(dir)
                comps.append(ModelPackComponent(id: "mt-\(m.rawValue)", role: .translation, modelID: m.rawValue,
                                                name: m.label, variant: m.variant, sizeBytes: sz,
                                                supportedLanguages: ["zh", "en", "ja", "ko", "multi"],
                                                tags: m.variant == .uncensored ? [.uncensored, .review] : [.standard, .review],
                                                relativePath: "models/mt/\(dir.lastPathComponent)",
                                                minMemoryGB: m == .qwen3_0_8b ? 4 : 8))
                bytes += sz
            }
        }
        guard !comps.isEmpty else { return nil }
        let manifest = ModelPackManifest(packID: "local-models", version: "legacy",
                                         displayName: "本机模型（兼容）",
                                         summary: "从旧模型目录 / 桌面路径 / LocalEngines 只读接入，不移动、不删除旧文件",
                                         components: comps, files: [], totalSize: bytes, minMemoryGB: 4,
                                         supportedLanguages: ["zh", "en", "ja", "ko", "multi"],
                                         license: "各组件原许可证", tags: [.standard], variant: .official)
        return InstalledModelPack(manifest: manifest, rootURL: URL(fileURLWithPath: "/"),
                                  installedAt: "旧模型目录", source: "本机模型（兼容）", isActive: false,
                                  isLegacy: true, isBuiltIn: true)
    }

    public static func assetRows(packs: [InstalledModelPack], legacy: InstalledModelPack?,
                                 defaults: ModelDefaults?) -> [ModelAssetRow] {
        var rows: [ModelAssetRow] = []
        var covered = Set<String>()
        var reviewModel: TranslateTransformerModel?
        if let d = defaults {
            let pref = d.reviewPreference
            reviewModel = pref == .sameAsTranslation ? d.mtTransformer : (pref.fixedModel ?? .qwen3_4b_official)
        }
        func isDefault(role: ModelComponentRole, modelID: String) -> Bool {
            guard let d = defaults else { return false }
            switch role {
            case .asrTransformer: return d.runMode != .fallbackOnly && d.asrTransformer.rawValue == modelID
            case .asrFallback: return d.asrFallback.rawValue == modelID
            case .translation: return d.runMode != .fallbackOnly && d.mtTransformer.rawValue == modelID
            case .review: return reviewModel?.rawValue == modelID
            default: return false
            }
        }
        func appendComponents(from pack: InstalledModelPack) {
            for c in pack.manifest.components {
                guard c.role == .asrTransformer || c.role == .asrFallback || c.role == .translation || c.role == .review else { continue }
                let key = "\(c.role.rawValue)|\(c.modelID)"
                if covered.contains(key) { continue }
                let path = pack.isLegacy ? legacyPath(role: c.role, modelID: c.modelID)
                        : componentPath(pack: pack, component: c)
                let installed = pack.manifest.packID == "realtimecap-fallback" || (path != nil && FileManager.default.fileExists(atPath: path!))
                covered.insert(key)
                rows.append(ModelAssetRow(id: key, modelID: c.modelID, name: c.name.freeEditionWording, role: c.role,
                                          variant: c.variant, tags: c.tags, supportedLanguages: c.supportedLanguages,
                                          license: c.license, sizeBytes: c.sizeBytes,
                                          minMemoryGB: c.minMemoryGB ?? pack.manifest.minMemoryGB,
                                          isInstalled: installed, isDefault: isDefault(role: c.role, modelID: c.modelID),
                                          isLegacy: pack.isLegacy,
                                          isRemovable: !pack.isLegacy && pack.manifest.packID != "realtimecap-fallback",
                                          packID: pack.isLegacy ? nil : pack.manifest.packID,
                                          version: pack.isLegacy ? nil : pack.manifest.version, path: path))
            }
        }
        for p in packs where p.isActive { appendComponents(from: p) }
        for p in packs where !p.isActive { appendComponents(from: p) }
        if let legacy { appendComponents(from: legacy) }

        func placeholder(role: ModelComponentRole, modelID: String, name: String, variant: ModelVariant,
                         size: Int64, minMem: Double, tags: [ModelPackTag], langs: [String], path: String?) {
            let key = "\(role.rawValue)|\(modelID)"
            if covered.contains(key) { return }
            covered.insert(key)
            rows.append(ModelAssetRow(id: key, modelID: modelID, name: name, role: role, variant: variant,
                                      tags: tags, supportedLanguages: langs, license: "Apache-2.0",
                                      sizeBytes: size, minMemoryGB: minMem, isInstalled: false,
                                      isDefault: isDefault(role: role, modelID: modelID), isLegacy: false,
                                      isRemovable: false, packID: nil, version: nil, path: path))
        }
        for m in ASRTransformerModel.allCases {
            let leg = RuntimePaths.speechModelDirectory(named: m.dirName)
            placeholder(role: .asrTransformer, modelID: m.rawValue, name: m.label, variant: .official,
                        size: leg.map(cachedDirectorySize) ?? 0, minMem: m == .qwen3_1_7b ? 16 : 8,
                        tags: [.standard], langs: ["zh", "en", "ja", "ko", "yue", "multi"], path: leg?.path)
        }
        for m in ASRFallbackModel.allCases where m != .system {
            let leg = RuntimePaths.speechModelDirectory(named: m.dirName)
            placeholder(role: .asrFallback, modelID: m.rawValue, name: m.label, variant: .official,
                        size: leg.map(cachedDirectorySize) ?? 0, minMem: 4, tags: [.fast],
                        langs: ["zh", "en", "ja", "ko", "yue"], path: leg?.path)
        }
        for m in TranslateTransformerModel.allCases {
            let file = RuntimePaths.translateModelFileURL(relativePath: m.relativeModelFile)
            let dir = file?.deletingLastPathComponent()
            placeholder(role: .translation, modelID: m.rawValue, name: m.label, variant: m.variant,
                        size: dir.map(cachedDirectorySize) ?? 0,
                        minMem: m == .qwen3_0_8b || m == .qwen3_0_8b_uncensored ? 4 : 8,
                        tags: m.variant == .uncensored ? [.standard, .uncensored, .review] : [.standard, .review],
                        langs: ["zh", "en", "ja", "ko", "multi"], path: dir?.path)
        }
        let order: [ModelComponentRole: Int] = [.asrTransformer: 0, .asrFallback: 1, .translation: 2, .review: 3, .runtime: 4]
        rows.sort {
            let a = order[$0.role] ?? 9, b = order[$1.role] ?? 9
            if a != b { return a < b }
            if $0.variant != $1.variant { return $0.variant == .official }
            return $0.name < $1.name
        }
        return rows
    }

    public static func runtimeRows(defaults: ModelDefaults?) -> [ModelRuntimeRow] {
        let python = RuntimePaths.pythonURL
        let llama = RuntimePaths.llamaServerBinary
        let usePython = defaults?.runMode != .fallbackOnly || defaults?.asrFallback != .system
        let useLlama = defaults?.runMode != .fallbackOnly
        var rows: [ModelRuntimeRow] = []
        if let py = python {
            let root = runtimeRootOwning(py)
            let ver = py.path.contains("3.12") ? "Python 3.12" : "Python"
            rows.append(ModelRuntimeRow(id: "python", name: "Python 运行时", detail: "本地识别桥 · mlx_qwen3_asr + sherpa-onnx",
                                        version: ver, sizeBytes: cachedDirectorySize(root), installed: true,
                                        inUse: usePython ?? false, path: py.path, source: runtimeSource(py)))
        } else {
            rows.append(ModelRuntimeRow(id: "python", name: "Python 运行时", detail: "本地识别桥 · mlx_qwen3_asr + sherpa-onnx",
                                        version: "未安装", sizeBytes: 232 * 1_048_576, installed: false,
                                        inUse: false, path: nil, source: ""))
        }
        if let ll = llama {
            let root = runtimeRootOwning(ll)
            let comps = ll.path.split(separator: "/").map(String.init)
            let ver = comps.first(where: { $0.hasPrefix("llama-") && $0 != "llama-server" })?.replacingOccurrences(of: "llama-", with: "llama.cpp ") ?? "llama.cpp"
            rows.append(ModelRuntimeRow(id: "llama", name: "llama.cpp 运行时", detail: "翻译 / 复核 · llama-server",
                                        version: ver, sizeBytes: cachedDirectorySize(root), installed: true,
                                        inUse: useLlama ?? false, path: ll.path, source: runtimeSource(ll)))
        } else {
            rows.append(ModelRuntimeRow(id: "llama", name: "llama.cpp 运行时", detail: "翻译 / 复核 · llama-server",
                                        version: "未安装", sizeBytes: 64 * 1_048_576, installed: false,
                                        inUse: false, path: nil, source: ""))
        }
        return rows
    }

    public static func storage(packs: [InstalledModelPack], legacy: InstalledModelPack?,
                               runtimeRows: [ModelRuntimeRow], offlineDir: URL) -> ModelStorageSummary {
        var s = ModelStorageSummary()
        var unique = Set<String>()
        for p in packs where !p.isLegacy {
            if unique.insert(p.rootURL.standardizedFileURL.path).inserted { s.modelsBytes += cachedDirectorySize(p.rootURL) }
        }
        if let legacy {
            for c in legacy.manifest.components where c.role == .asrTransformer || c.role == .translation || c.role == .asrFallback {
                if let p = legacyPath(role: c.role, modelID: c.modelID),
                   unique.insert(p).inserted { s.modelsBytes += cachedDirectorySize(URL(fileURLWithPath: p)) }
            }
        }
        var rtSeen = Set<String>()
        for r in runtimeRows where r.installed {
            if let p = r.path {
                let root = runtimeRootOwning(URL(fileURLWithPath: p))
                if rtSeen.insert(root.path).inserted { s.runtimeBytes += cachedDirectorySize(root) }
            }
        }
        s.offlineBytes = cachedDirectorySize(offlineDir)
        if let vals = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeTotalCapacityKey]),
           let cap = vals.volumeTotalCapacity {
            s.volumeCapacity = Int64(cap)
        }
        return s
    }

    private static let sizeCache = NSCache<NSString, NSNumber>()

    /// 带缓存的目录大小：模型/运行时目录很大，UI 刷新不应反复遍历磁盘。
    /// 通过 refresh(invalidatingSizes: true) 或安装/移除后清除。
    static func cachedDirectorySize(_ url: URL) -> Int64 {
        let key = url.standardizedFileURL.path as NSString
        if let v = sizeCache.object(forKey: key) { return v.int64Value }
        let v = directorySize(url)
        sizeCache.setObject(NSNumber(value: v), forKey: key)
        return v
    }

    public static func clearDirectorySizeCache() {
        sizeCache.removeAllObjects()
    }

    static func directorySize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue { return fileSize(url) }
        var total: Int64 = 0
        if let en = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: []) {
            for case let u as URL in en {
                if let v = try? u.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), v.isRegularFile == true {
                    total += Int64(v.fileSize ?? 0)
                }
            }
        }
        return total
    }

    static func fileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
    }

    static func runtimeRootOwning(_ binary: URL) -> URL {
        // 新运行时布局：Runtime/<组件目录>/...；整目录算一个运行时占用，避免漏算同目录的 Python base 或 dylib。
        if let r = binary.path.range(of: "/Runtime/") {
            let base = String(binary.path[..<r.upperBound])
            let rest = binary.path[r.upperBound...].split(separator: "/").first.map(String.init) ?? ""
            if !rest.isEmpty { return URL(fileURLWithPath: base + rest, isDirectory: true) }
        }
        var u = binary.deletingLastPathComponent()
        if u.lastPathComponent == "bin" { u = u.deletingLastPathComponent() }
        return u
    }

    static func runtimeSource(_ binary: URL) -> String {
        if let r = Bundle.main.resourceURL, binary.path.hasPrefix(r.path) { return "内嵌 App" }
        if let r = binary.path.range(of: "/Runtime/") {
            // 运行时页一键安装的目录名固定为 python-3.12 / llama-b<rev>；其余属于离线模型包解出的 runtime/。
            let name = binary.path[r.upperBound...].split(separator: "/").first.map(String.init) ?? ""
            if name.hasPrefix("python-") || name.hasPrefix("llama-") { return "App 内安装" }
            if binary.path.contains("Application Support/RealtimeCap") { return "模型包安装" }
        }
        if binary.path.contains("Application Support/RealtimeCap") { return "模型包安装" }
        if binary.path.contains("LocalEngines") { return "~/LocalEngines" }
        return "环境变量"
    }

    static func legacyPath(role: ModelComponentRole, modelID: String) -> String? {
        switch role {
        case .asrTransformer:
            guard let m = ASRTransformerModel(rawValue: modelID) else { return nil }
            return RuntimePaths.speechModelDirectory(named: m.dirName)?.path
        case .asrFallback:
            guard let m = ASRFallbackModel(rawValue: modelID), m != .system else { return nil }
            return RuntimePaths.speechModelDirectory(named: m.dirName)?.path
        case .translation, .review:
            guard let m = TranslateTransformerModel(rawValue: modelID) else { return nil }
            return RuntimePaths.translateModelFileURL(relativePath: m.relativeModelFile)?.deletingLastPathComponent().path
        default: return nil
        }
    }

    static func componentPath(pack: InstalledModelPack, component: ModelPackComponent) -> String? {
        let fm = FileManager.default
        if let rel = component.relativePath, !rel.isEmpty,
           let u = try? ModelPackPathSafety.resolve(root: pack.rootURL, relativePath: rel),
           fm.fileExists(atPath: u.path) {
            return u.path
        }
        switch component.role {
        case .asrTransformer:
            guard let m = ASRTransformerModel(rawValue: component.modelID) else { return nil }
            let u = pack.rootURL.appendingPathComponent("models/asr/\(m.dirName)")
            return fm.fileExists(atPath: u.path) ? u.path : nil
        case .asrFallback:
            guard let m = ASRFallbackModel(rawValue: component.modelID), m != .system else { return nil }
            let u = pack.rootURL.appendingPathComponent("models/asr/\(m.dirName)")
            return fm.fileExists(atPath: u.path) ? u.path : nil
        case .translation, .review:
            guard let m = TranslateTransformerModel(rawValue: component.modelID) else { return nil }
            let file = pack.rootURL.appendingPathComponent("models/mt/\(m.relativeModelFile)")
            return fm.fileExists(atPath: file.path) ? file.deletingLastPathComponent().path : nil
        default:
            return nil
        }
    }
}

/// 一次完整磁盘扫描的结果；构建在后台线程完成，再一次性回到主线程应用。
public struct ModelPackScanSnapshot: @unchecked Sendable {
    public var packs: [InstalledModelPack]
    public var activeVersions: [String: String]
    public var invalid: [String]
    public var legacy: InstalledModelPack?
    public var assetRows: [ModelAssetRow]
    public var runtimeRows: [ModelRuntimeRow]
    public var storage: ModelStorageSummary
}

public enum ModelPackSnapshotBuilder {
    public static func build(modelsRoot: URL, activeVersions: [String: String],
                             metadata: [String: ModelPackScan.PackMeta], defaults: ModelDefaults?,
                             includeLegacy: Bool, offlineDir: URL) -> ModelPackScanSnapshot {
        let scan = ModelPackScan.installedPacks(modelsRoot: modelsRoot, activeVersions: activeVersions,
                                               metadata: metadata)
        var active = activeVersions
        var packs = scan.packs
        let grouped = Dictionary(grouping: packs, by: { $0.manifest.packID })
        for (pid, list) in grouped where active[pid] == nil {
            if let latest = list.sorted(by: { $0.manifest.version < $1.manifest.version }).last?.manifest.version {
                active[pid] = latest
            }
        }
        for i in packs.indices {
            packs[i].isActive = active[packs[i].manifest.packID] == packs[i].manifest.version
        }
        let legacy = includeLegacy ? ModelPackScan.legacyPack() : nil
        let rows = ModelPackScan.assetRows(packs: packs, legacy: legacy, defaults: defaults)
        let runtime = ModelPackScan.runtimeRows(defaults: defaults)
        let storage = ModelPackScan.storage(packs: packs, legacy: legacy, runtimeRows: runtime, offlineDir: offlineDir)
        return ModelPackScanSnapshot(packs: packs, activeVersions: active, invalid: scan.invalid,
                                     legacy: legacy, assetRows: rows, runtimeRows: runtime, storage: storage)
    }
}
