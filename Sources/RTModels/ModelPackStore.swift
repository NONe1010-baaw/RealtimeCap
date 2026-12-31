import Foundation
import Combine
import RTCore
import RTModel

/// 模型包管理状态机：首次启动、模型管理页、设置页「管理模型包…」共用唯一数据源。
/// 视图不直接读写文件 / 不拼路径 / 不调进程；全部状态与动作都在这里。
@MainActor
public final class ModelPackStore: ObservableObject {
    public enum Phase: Equatable {
        case idle
        case scanning
        case downloading(packID: String, progress: Double)
        case verifying(packID: String)
        case installing(packID: String)
        case exporting(progress: Double)
        case succeeded(String)
        case failed(String)

        public var isBusy: Bool {
            switch self {
            case .scanning, .downloading, .verifying, .installing, .exporting: return true
            default: return false
            }
        }

        public var downloadProgress: Double? {
            if case .downloading(_, let p) = self { return p }
            return nil
        }

        public var message: String? {
            switch self {
            case .succeeded(let m), .failed(let m): return m
            default: return nil
            }
        }
    }

    @Published public private(set) var installedPacks: [InstalledModelPack] = []
    @Published public private(set) var legacyPack: InstalledModelPack?
    @Published public private(set) var assetRows: [ModelAssetRow] = []
    @Published public private(set) var runtimeRows: [ModelRuntimeRow] = []
    @Published public private(set) var builtInPacks: [BuiltInModelPack] = ModelPackCatalog.builtInPacks()
    @Published public private(set) var storage = ModelStorageSummary()
    @Published public private(set) var history: [ModelPackHistoryEntry] = []
    @Published public private(set) var scanWarnings: [String] = []
    @Published public private(set) var phase: Phase = .idle
    @Published public private(set) var downloadProgress: [String: Double] = [:]
    // MARK: 运行时安装（App 内一键安装 Python / llama.cpp）与系统语音资产清理
    @Published public private(set) var runtimeInstall: RuntimeInstallUpdate?
    @Published public private(set) var runtimeInstallMessage: String?
    @Published public private(set) var runtimeInstallError: String?
    @Published public private(set) var systemAssetSummary = OfflineAssetSummary()
    @Published public private(set) var systemAssetBusy = false
    @Published public private(set) var systemAssetMessage: String?
    @Published public private(set) var systemAssetError: String?
    /// 离线包是否包含运行时（Python / llama.cpp）与应用本体（导出前由界面开关设置）。
    @Published public var exportIncludeRuntime: Bool = false
    @Published public var exportIncludeApp: Bool = false
    /// 首次启动页「稍后再说」提示：只有当前没有任何可用模型且用户没选择稍后时才自动弹。
    @Published public var dismissedOnboarding: Bool {
        didSet { UserDefaults.standard.set(dismissedOnboarding, forKey: Self.dismissKey) }
    }

    public static let dismissKey = "modelOnboardingDismissed"
    public static let schemaVersion = 1

    public let appSupportRoot: URL
    public let modelsRoot: URL
    public let runtimeRoot: URL
    public let metadataRoot: URL
    public let offlineDir: URL
    private let includeLegacy: Bool

    /// 当前默认配置（由 AppModel 注入并随设置变化刷新）。
    public private(set) var defaults: ModelDefaults?
    /// 「设为默认」落到真实设置的回调（AppModel 注入）。
    public var applyDefaultHandler: ((ModelAssetRow) -> Void)?
    /// 当前是否正在运行翻译：运行中禁止添加/移除/回滚模型包。
    public var isRunningProvider: (() -> Bool)?
    /// 生成离线包的当前选择（AppModel 注入）。
    public var exportRequestProvider: (() -> ModelPackExportRequest?)?
    /// 「仅兜底模式」落到真实设置的切换回调（AppModel 注入：runMode=fallbackOnly、系统识别、本机机翻）。
    public var activateFallbackHandler: (() -> Void)?
    /// P1-1：安装官方标准/高精度包后应用场景预设（AppModel 注入；不覆盖用户手选模型）。
    public var applyScenePresetHandler: ((ModelScenePreset) -> Void)?
    /// 模型包/资产快照变化后通知推荐中心刷新与补测（AppModel 注入；不阻塞当前流程）。
    public var onModelsChanged: (() -> Void)?

    private struct StoredMeta: Codable {
        var activeVersions: [String: String] = [:]
        var previousVersions: [String: String] = [:]
        var installations: [String: ModelPackScan.PackMeta] = [:]
        var versionOrder: [String: [String]] = [:]
        var history: [ModelPackHistoryEntry] = []
    }
    private var meta = StoredMeta()
    private var initialScanPending = false
    private var initialScanTask: Task<Void, Never>?

    public init(appSupportRoot: URL? = nil, includeLegacy: Bool = true, deferInitialScan: Bool = false) {
        let root = appSupportRoot ?? ModelPackPaths.appSupportRoot()
        self.appSupportRoot = root
        self.modelsRoot = root.appendingPathComponent("Models", isDirectory: true)
        self.runtimeRoot = root.appendingPathComponent("Runtime", isDirectory: true)
        self.metadataRoot = root.appendingPathComponent("Metadata", isDirectory: true)
        self.offlineDir = root.appendingPathComponent("OfflinePackages", isDirectory: true)
        self.includeLegacy = includeLegacy
        self.dismissedOnboarding = UserDefaults.standard.bool(forKey: Self.dismissKey)
        loadMeta()
        if deferInitialScan {
            initialScanPending = true
            phase = .scanning
            initialScanTask = Task { @MainActor [weak self] in await self?.refreshAsync() }
        } else {
            refresh()
        }
    }

    /// 等待启动时的后台首轮扫描完成（首次启动页据此决定是否弹出）。
    public func waitForInitialScan() async {
        await initialScanTask?.value
    }

    /// 当前是否有任何可用模型（已安装包、旧模型、或仅兜底包）。
    public var hasAnyInstalledModel: Bool {
        if installedPacks.contains(where: { $0.manifest.packID == ModelPackCatalog.fallbackPackID }) { return true }
        return assetRows.contains { $0.isInstalled && ($0.role == .asrTransformer || $0.role == .translation || $0.role == .asrFallback) }
    }

    public var isRunning: Bool { isRunningProvider?() ?? false }

    public func updateDefaults(_ d: ModelDefaults) {
        defaults = d
        // 启动首轮扫描尚未完成时只更新默认值，后台扫描会带上最新 defaults 一次算完。
        if initialScanPending { return }
        refreshAndPublish()
    }

    /// 重新扫描磁盘上的模型包 / 旧模型 / 运行时 / 存储占用（同步，单测与已授权的小范围刷新用）。
    public func refresh(invalidatingSizes: Bool = false) {
        if invalidatingSizes { ModelPackScan.clearDirectorySizeCache() }
        let snap = ModelPackSnapshotBuilder.build(
            modelsRoot: modelsRoot, activeVersions: meta.activeVersions,
            metadata: meta.installations, defaults: defaults, includeLegacy: includeLegacy, offlineDir: offlineDir)
        applySnapshot(snap)
    }

    /// 后台线程扫描后再回主线程应用：读取桌面上的旧模型目录会触发系统授权/磁盘遍历，
    /// 不能卡在 App 启动主线程上。
    public func refreshAsync(invalidatingSizes: Bool = false) async {
        if invalidatingSizes { ModelPackScan.clearDirectorySizeCache() }
        let active = meta.activeVersions
        let metadata = meta.installations
        let defaults = self.defaults
        let includeLegacy = self.includeLegacy
        let modelsRoot = self.modelsRoot
        let offlineDir = self.offlineDir
        let snap = await Task.detached(priority: .userInitiated) {
            ModelPackSnapshotBuilder.build(modelsRoot: modelsRoot, activeVersions: active,
                                           metadata: metadata, defaults: defaults,
                                           includeLegacy: includeLegacy, offlineDir: offlineDir)
        }.value
        applySnapshot(snap)
    }

    private func applySnapshot(_ snap: ModelPackScanSnapshot) {
        meta.activeVersions = snap.activeVersions
        installedPacks = snap.packs
        legacyPack = snap.legacy
        scanWarnings = snap.invalid
        assetRows = snap.assetRows
        runtimeRows = snap.runtimeRows
        storage = snap.storage
        history = Array(meta.history.suffix(100).reversed())
        builtInPacks = ModelPackCatalog.builtInPacks()
        if phase == .scanning { phase = .idle }
        initialScanPending = false
        onModelsChanged?()
    }

    private func refreshAndPublish() {
        refresh()
        objectWillChange.send()
    }

    public func clearTransientMessage() {
        phase = .idle
    }

    public func fail(_ message: String) {
        phase = .failed(message)
    }

    public func downloadProgress(for packID: String) -> Double? { downloadProgress[packID] }

    public var isRuntimeBusy: Bool { runtimeInstall != nil }

    /// 安装单个运行时（Python 识别桥 / llama.cpp）。运行中或模型下载中禁止，避免抢占资源与目录。
    @discardableResult
    public func installRuntime(_ component: RuntimeComponent) async -> Bool {
        guard !isRunning else {
            runtimeInstallError = ModelPackError.runningBusy("安装运行时").localizedDescription
            return false
        }
        guard !phase.isBusy, runtimeInstall == nil else { return false }
        runtimeInstallError = nil
        runtimeInstallMessage = nil
        runtimeInstall = RuntimeInstallUpdate(component: component, stage: .preparing, detail: "准备安装 \(component.label)…")
        let root = runtimeRoot
        do {
            let installed = try await Task.detached(priority: .userInitiated) { [root] in
                try await RuntimeInstaller.install(component, runtimeRoot: root) { update in
                    Task { @MainActor [weak self] in
                        guard let self, self.runtimeInstall != nil else { return }
                        self.runtimeInstall = update
                    }
                }
            }.value
            runtimeInstall = nil
            let version = component == .python ? "Python 3.12" : "llama.cpp"
            runtimeInstallMessage = "\(component.label)已就绪：\(installed.path)"
            ModelPackScan.clearDirectorySizeCache()
            await refreshAsync(invalidatingSizes: true)
            recordHistory(action: "安装运行时", packID: "runtime-\(component.rawValue)", version: version,
                          detail: "App 内安装完成：\(installed.path)")
            return true
        } catch {
            let msg = error.localizedDescription
            runtimeInstall = nil
            runtimeInstallError = msg
            recordHistory(action: "安装运行时", packID: "runtime-\(component.rawValue)",
                          version: component == .python ? "Python 3.12" : "llama.cpp", detail: msg, success: false)
            return false
        }
    }

    /// 一键补齐缺失的运行时：先 Python 识别运行时，再 llama.cpp 翻译运行时。
    @discardableResult
    public func installAllRuntime() async -> Bool {
        guard !isRunning else {
            runtimeInstallError = ModelPackError.runningBusy("安装运行时").localizedDescription
            return false
        }
        guard !phase.isBusy, runtimeInstall == nil else { return false }
        runtimeInstallError = nil
        runtimeInstallMessage = nil
        for component in [RuntimeComponent.python, .llama] {
            let rowID = component.rawValue
            if runtimeRows.first(where: { $0.id == rowID })?.installed == true { continue }
            if !(await installRuntime(component)) { return false }
        }
        runtimeInstallMessage = "Python 识别运行时与 llama.cpp 翻译运行时均已就绪"
        return true
    }

    /// 重新扫描系统语音资产（AssetsV2）与已装识别语言；遍历文件较多，放后台。
    public func refreshSystemAssets() async {
        let summary = await Task.detached(priority: .utility) { OfflineModels.scan() }.value
        let locales = await OfflineModels.installedSpeechLocales()
        var merged = summary
        merged.installedLocales = locales
        systemAssetSummary = merged
    }

    /// 删除选中的系统语音资产（正式目录会请求管理员授权；测试目录直接删）。
    @discardableResult
    public func deleteSystemAssets(_ packs: [OfflineAssetPack]) async -> Bool {
        guard !systemAssetBusy else { return false }
        systemAssetBusy = true
        systemAssetError = nil
        systemAssetMessage = nil
        defer { systemAssetBusy = false }
        do {
            let outcome = try await SystemAssetCleaner.remove(packs)
            systemAssetMessage = outcome.message
            ModelPackScan.clearDirectorySizeCache()
            await refreshSystemAssets()
            recordHistory(action: "清理系统语音资产", packID: "system-speech-assets", version: "-",
                          detail: outcome.message)
            return true
        } catch {
            let msg = error.localizedDescription
            systemAssetError = msg
            recordHistory(action: "清理系统语音资产", packID: "system-speech-assets", version: "-",
                          detail: msg, success: false)
            return false
        }
    }

    public func isPackInstalled(_ pack: BuiltInModelPack) -> Bool {
        // R2-7：已安装与“当前激活版本/正在使用”分离；只要磁盘上有该包（任意激活版本）就算已安装。
        installedPacks.contains(where: { $0.manifest.packID == pack.id })
    }

    /// E（R2-7）：当前模型策略实际使用哪些包/角色，与 InstalledModelPack.isActive（版本激活）分开。
    public var runtimeUsage: ModelRuntimeUsage {
        ModelRuntimeUsage(defaults: defaults)
    }

    /// 获取模型（下载）：真实下载进度 → 校验 → 原子安装。失败留错误与重试；仅兜底包不下载权重。
    @discardableResult
    public func downloadBuiltIn(_ pack: BuiltInModelPack) async -> Bool {
        if pack.kind == .fallback { return await installFallbackPack() }
        guard !isRunning else {
            fail(ModelPackError.runningBusy("下载 / 安装模型包").localizedDescription)
            return false
        }
        let link = ModelPackCatalog.downloadLink(for: pack)
        switch link {
        case .configuredFiles(let files):
            return await downloadBuiltInFiles(pack, entries: files)
        case .configured(let url):
            return await downloadBuiltInArchive(pack, url: url)
        default:
            let msg = ModelPackError.noDownloadSource("模型包「\(pack.title)」未配置下载链接：\(link.failureReason)。请在 models_link.json 中填写对应链接，或从「从文件选择…」导入离线包").localizedDescription
            fail(msg)
            recordHistory(action: "下载", packID: pack.id, version: pack.manifest.version, detail: msg, success: false)
            return false
        }
    }

    /// 单个 `.rtmodelpack` 压缩包链接。
    private func downloadBuiltInArchive(_ pack: BuiltInModelPack, url: URL) async -> Bool {
        let dest = offlineDir.appendingPathComponent(pack.downloadFileName)
        phase = .downloading(packID: pack.id, progress: 0)
        downloadProgress[pack.id] = 0
        do {
            let downloader = ModelPackDownloader()
            let file = try await downloader.download(from: url, to: dest) { [weak self] p in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.downloadProgress[pack.id] = p
                    if case .downloading = self.phase {
                        self.phase = .downloading(packID: pack.id, progress: p)
                    }
                }
            }
            return await importPackage(from: file, action: "下载", sourceLabel: "下载 \(pack.title)", downloadProgressKey: pack.id)
        } catch {
            let msg = error.localizedDescription
            phase = .failed(msg)
            downloadProgress[pack.id] = nil
            recordHistory(action: "下载", packID: pack.id, version: pack.manifest.version, detail: msg, success: false)
            return false
        }
    }

    /// 多文件来源：按 `models_link.json` 的“包内相对路径 → 文件链接”逐个下载到临时包目录，
    /// 计算真实大小与 SHA-256 后生成本地 manifest/checksums，再走同一个导入校验/原子安装流程。
    private func downloadBuiltInFiles(_ pack: BuiltInModelPack, entries: [ModelsLinkFile]) async -> Bool {
        let fm = FileManager.default
        let workRoot = fm.temporaryDirectory.appendingPathComponent("rtcap-download-\(UUID().uuidString)", isDirectory: true)
        let stageRoot = workRoot.appendingPathComponent("pack", isDirectory: true)
        phase = .downloading(packID: pack.id, progress: 0)
        downloadProgress[pack.id] = 0
        do {
            try fm.createDirectory(at: stageRoot, withIntermediateDirectories: true)
            let downloader = ModelPackDownloader()
            var manifestFiles: [ModelPackFile] = []
            var totalBytes: Int64 = 0
            for (index, entry) in entries.enumerated() {
                try Task.checkCancellation()
                let dest = try ModelPackPathSafety.resolve(root: stageRoot, relativePath: entry.path)
                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                let file = try await downloader.download(from: entry.url, to: dest) { [weak self] p in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        let overall = (Double(index) + max(0, min(1, p))) / Double(max(1, entries.count))
                        self.downloadProgress[pack.id] = overall
                        if case .downloading = self.phase {
                            self.phase = .downloading(packID: pack.id, progress: overall)
                        }
                    }
                }
                let attrs = try fm.attributesOfItem(atPath: file.path)
                let bytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                let hash = try ModelPackManifest.sha256Hex(fileAt: file)
                let expected = entry.expectedSHA256 ?? Self.sha256DigestFromBlobURL(entry.url)
                if let expected, hash.lowercased() != expected.lowercased() {
                    throw ModelPackError.checksumMismatch("下载文件 SHA-256 不一致：\(entry.path)")
                }
                manifestFiles.append(ModelPackFile(path: entry.path, bytes: bytes, sha256: hash))
                totalBytes += bytes
            }
            let base = pack.manifest
            let manifest = ModelPackManifest(
                schemaVersion: base.schemaVersion, packID: base.packID, version: base.version,
                displayName: base.displayName, summary: base.summary, components: base.components,
                files: manifestFiles, totalSize: totalBytes, minMemoryGB: base.minMemoryGB,
                supportedLanguages: base.supportedLanguages, checksum: nil,
                createdAt: base.createdAt, license: base.license, tags: base.tags, variant: base.variant)
            try ModelPackInstaller.writeManifestAndChecksums(manifest, in: stageRoot)
            let ok = await importPackage(from: stageRoot, action: "下载",
                                         sourceLabel: "下载 \(pack.title)",
                                         downloadProgressKey: pack.id)
            try? fm.removeItem(at: workRoot)
            return ok
        } catch {
            try? fm.removeItem(at: workRoot)
            let msg = error.localizedDescription
            phase = .failed(msg)
            downloadProgress[pack.id] = nil
            recordHistory(action: "下载", packID: pack.id, version: pack.manifest.version, detail: msg, success: false)
            return false
        }
    }

    /// Ollama 内容寻址 blob URL（.../blobs/sha256:<hex>）自带的摘要直接作为校验值。
    private static func sha256DigestFromBlobURL(_ url: URL) -> String? {
        guard let range = url.path.range(of: "/blobs/sha256:") else { return nil }
        let hex = String(url.path[range.upperBound...])
        guard hex.count == 64, hex.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0) }) else {
            return nil
        }
        return hex.lowercased()
    }

    /// 仅兜底包：使用系统语音资产 + 本机机翻语言包，不下载 Transformer 权重。
    @discardableResult
    public func installFallbackPack() async -> Bool {
        guard !isRunning else {
            fail(ModelPackError.runningBusy("切换仅兜底包").localizedDescription)
            return false
        }
        phase = .installing(packID: ModelPackCatalog.fallbackPackID)
        do {
            guard let pack = builtInPacks.first(where: { $0.kind == .fallback }) else {
                throw ModelPackError.packNotFound("仅兜底包")
            }
            let dest = modelsRoot.appendingPathComponent(pack.id, isDirectory: true)
                .appendingPathComponent(pack.manifest.version, isDirectory: true)
            try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            try ModelPackInstaller.writeManifestAndChecksums(pack.manifest, in: dest)
            recordInstall(pack: pack.manifest, destination: dest, source: "系统自带（仅兜底包）")
            recordHistory(action: "仅兜底", packID: pack.id, version: pack.manifest.version, detail: "使用系统自带识别与机翻，不下载 Transformer 权重")
            activateFallbackHandler?()
            refreshAndPublish()
            phase = .succeeded("已启用仅兜底模式：系统语音资产 + 本机机翻语言包")
            return true
        } catch {
            let msg = error.localizedDescription
            phase = .failed(msg)
            recordHistory(action: "仅兜底", packID: ModelPackCatalog.fallbackPackID, version: "1.0.0", detail: msg, success: false)
            return false
        }
    }

    /// 将当前运行配置切换到仅兜底模式（已安装或刚安装仅兜底包时可用；运行中禁止切换）。
    @discardableResult
    public func activateFallbackMode() -> Bool {
        guard !isRunning else {
            fail(ModelPackError.runningBusy("切换到仅兜底模式").localizedDescription); return false
        }
        guard activateFallbackHandler != nil else {
            fail("当前环境不支持切换运行模式"); return false
        }
        activateFallbackHandler?()
        refreshAndPublish()
        recordHistory(action: "仅兜底", packID: ModelPackCatalog.fallbackPackID, version: "1.0.0", detail: "切换运行模式：系统语音资产 + 本机机翻语言包")
        phase = .succeeded("已切换为仅兜底模式：系统语音资产 + 本机机翻语言包")
        return true
    }

    /// 从文件选择导入离线包（.rtmodelpack / 目录）或单独模型文件夹。
    @discardableResult
    public func importPackage(from source: URL, action: String = "导入",
                              sourceLabel: String? = nil, downloadProgressKey: String? = nil) async -> Bool {
        guard !isRunning else {
            let msg = ModelPackError.runningBusy("导入模型包").localizedDescription
            phase = .failed(msg)
            recordHistory(action: action, packID: source.lastPathComponent, version: "-", detail: msg, success: false)
            return false
        }
        let workRoot = FileManager.default.temporaryDirectory.appendingPathComponent("rtcap-pack-stage", isDirectory: true)
        phase = .verifying(packID: source.lastPathComponent)
        var staged: ModelPackInstaller.Staged?
        do {
            let s = try await Task.detached(priority: .userInitiated) {
                try ModelPackInstaller.stage(source: source, workRoot: workRoot)
            }.value
            staged = s
            phase = .installing(packID: s.manifest.packID)
            let dest = try await Task.detached(priority: .userInitiated) { [modelsRoot] in
                try ModelPackInstaller.install(s, modelsRoot: modelsRoot)
            }.value
            try? FileManager.default.removeItem(at: s.workDir)
            recordInstall(pack: s.manifest, destination: dest, source: sourceLabel ?? source.lastPathComponent)
            if let preset = ModelPackCatalog.scenePreset(forPackID: s.manifest.packID) {
                applyScenePresetHandler?(preset)
            }
            recordHistory(action: action, packID: s.manifest.packID, version: s.manifest.version,
                          detail: "\(s.manifest.displayName) · \(OfflineAssetFormatter.bytes(s.manifest.totalSize)) · \(sourceLabel ?? source.path)")
            if let key = downloadProgressKey { downloadProgress[key] = nil }
            refresh(invalidatingSizes: true)
            phase = .succeeded("已安装「\(s.manifest.displayName)」\(s.manifest.version)，共 \(OfflineAssetFormatter.bytes(s.manifest.totalSize))")
            return true
        } catch {
            let msg = error.localizedDescription
            if let staged { try? FileManager.default.removeItem(at: staged.workDir) }
            if let key = downloadProgressKey { downloadProgress[key] = nil }
            phase = .failed(msg)
            recordHistory(action: action, packID: staged?.manifest.packID ?? source.lastPathComponent,
                          version: staged?.manifest.version ?? "-", detail: msg, success: false)
            return false
        }
    }

    /// 移除模型包（旧模型只读不可移除；运行中禁止；同包多组件一起移除并确认）。
    @discardableResult
    public func removeAsset(_ row: ModelAssetRow) async -> Bool {
        guard row.isInstalled else { return false }
        guard row.isRemovable, let packID = row.packID, let version = row.version else {
            let msg = "「\(row.name)」来自旧模型目录或系统自带，只读不可移除（不会移动或删除旧文件）"
            fail(msg); return false
        }
        guard !isRunning else {
            fail(ModelPackError.runningBusy("移除 \(packID)").localizedDescription); return false
        }
        phase = .installing(packID: packID)
        let fm = FileManager.default
        let dir = modelsRoot.appendingPathComponent(packID, isDirectory: true).appendingPathComponent(version, isDirectory: true)
        do {
            if fm.fileExists(atPath: dir.path) { try fm.removeItem(at: dir) }
            try? fm.removeItem(at: runtimeRoot.appendingPathComponent("\(packID)-\(version)", isDirectory: true))
            // 清空该包无版本目录
            let packDir = modelsRoot.appendingPathComponent(packID, isDirectory: true)
            if let left = try? fm.contentsOfDirectory(at: packDir, includingPropertiesForKeys: nil), left.isEmpty {
                try? fm.removeItem(at: packDir)
            }
            let remaining = installedVersions(packID: packID).filter { $0 != version }
            meta.versionOrder[packID] = remaining
            if meta.activeVersions[packID] == version {
                meta.activeVersions[packID] = remaining.last
            }
            if meta.previousVersions[packID] == version { meta.previousVersions[packID] = nil }
            recordHistory(action: "移除", packID: packID, version: version, detail: "已移除模型包并保留其他版本")
            saveMeta()
            refresh(invalidatingSizes: true)
            phase = .succeeded("已移除 \(packID) \(version)")
            return true
        } catch {
            let msg = error.localizedDescription
            phase = .failed(msg)
            recordHistory(action: "移除", packID: packID, version: version, detail: msg, success: false)
            return false
        }
    }


    /// 移除整个模型包（确认后调用；旧模型与系统兜底包不可移除；运行中禁止）。
    @discardableResult
    public func removePack(packID: String, version: String) async -> Bool {
        guard !isRunning else {
            fail(ModelPackError.runningBusy("移除 \(packID)").localizedDescription); return false
        }
        guard packID != ModelPackCatalog.fallbackPackID else { fail("系统自带兜底包不可移除"); return false }
        phase = .installing(packID: packID)
        let fm = FileManager.default
        let dir = modelsRoot.appendingPathComponent(packID, isDirectory: true).appendingPathComponent(version, isDirectory: true)
        do {
            if fm.fileExists(atPath: dir.path) { try fm.removeItem(at: dir) }
            try? fm.removeItem(at: runtimeRoot.appendingPathComponent("\(packID)-\(version)", isDirectory: true))
            let packDir = modelsRoot.appendingPathComponent(packID, isDirectory: true)
            if let left = try? fm.contentsOfDirectory(at: packDir, includingPropertiesForKeys: nil), left.isEmpty {
                try? fm.removeItem(at: packDir)
            }
            let remaining = installedVersions(packID: packID).filter { $0 != version }
            meta.versionOrder[packID] = remaining
            if meta.activeVersions[packID] == version { meta.activeVersions[packID] = remaining.last }
            if meta.previousVersions[packID] == version { meta.previousVersions[packID] = nil }
            recordHistory(action: "移除", packID: packID, version: version, detail: "已移除模型包 \(packID) \(version)")
            saveMeta(); refresh(invalidatingSizes: true)
            phase = .succeeded("已移除 \(packID) \(version)")
            return true
        } catch {
            let msg = error.localizedDescription
            phase = .failed(msg)
            recordHistory(action: "移除", packID: packID, version: version, detail: msg, success: false)
            return false
        }
    }

    /// 回滚到该包上一个激活版本（多版本并存、互不覆盖）。
    @discardableResult
    public func rollback(packID: String) async -> Bool {
        guard !isRunning else {
            fail(ModelPackError.runningBusy("回滚 \(packID)").localizedDescription); return false
        }
        guard let cur = meta.activeVersions[packID], let prev = meta.previousVersions[packID], prev != cur else {
            fail("没有可回滚的历史版本"); return false
        }
        let prevDir = modelsRoot.appendingPathComponent(packID, isDirectory: true).appendingPathComponent(prev, isDirectory: true)
        guard FileManager.default.fileExists(atPath: prevDir.path) else {
            fail("上一版本 \(prev) 文件不存在，无法回滚"); return false
        }
        meta.activeVersions[packID] = prev
        meta.previousVersions[packID] = cur
        recordHistory(action: "回滚", packID: packID, version: prev, detail: "从 \(cur) 回滚到 \(prev)")
        saveMeta()
        refresh()
        phase = .succeeded("已回滚 \(packID) 到 \(prev)")
        return true
    }

    public func canRollback(packID: String) -> Bool {
        guard let cur = meta.activeVersions[packID], let prev = meta.previousVersions[packID] else { return false }
        if prev == cur { return false }
        return FileManager.default.fileExists(
            atPath: modelsRoot.appendingPathComponent(packID).appendingPathComponent(prev).path)
    }

    public func activeVersion(packID: String) -> String? { meta.activeVersions[packID] }
    public func previousVersion(packID: String) -> String? { meta.previousVersions[packID] }

    /// 设为默认：切入该模型所在包版本，并让 AppModel 把对应阶段（识别/翻译/复核）切到该模型。
    @discardableResult
    public func setDefault(_ row: ModelAssetRow) -> Bool {
        guard row.isInstalled else {
            fail("「\(row.name)」尚未安装，请先安装模型包"); return false
        }
        guard !isRunning else {
            fail(ModelPackError.runningBusy(row.role == .review ? "切换复核模型" : "切换默认模型").localizedDescription); return false
        }
        if let pid = row.packID, let ver = row.version, meta.activeVersions[pid] != ver {
            if let old = meta.activeVersions[pid] { meta.previousVersions[pid] = old }
            meta.activeVersions[pid] = ver
        }
        applyDefaultHandler?(row)
        recordHistory(action: row.selectionActionLabel, packID: row.packID ?? "local-models", version: row.version ?? "legacy",
                      detail: "\(row.role.label)：\(row.name)")
        saveMeta()
        refresh()
        let label = row.role == .review ? "复核模型" : "\(row.role.label)默认"
        phase = .succeeded("已将 \(row.name) 设为\(label)")
        return true
    }

    /// 导出当前模型组合为离线包（.rtmodelpack）。
    @discardableResult
    public func exportRequestToFile(_ destination: URL) async -> Bool {
        guard let request = exportRequestProvider?() else {
            fail("当前没有可导出的模型"); return false
        }
        phase = .exporting(progress: 0)
        do {
            let dest = destination
            let manifest = try await Task.detached(priority: .userInitiated) {
                try ModelPackExporter.export(request, to: dest) { p in
                    Task { @MainActor [weak self] in
                        if case .exporting = self?.phase { self?.phase = .exporting(progress: p) }
                    }
                }
            }.value
            recordHistory(action: "导出", packID: manifest.packID, version: manifest.version,
                          detail: "\(manifest.displayName) · \(OfflineAssetFormatter.bytes(manifest.totalSize))")
            phase = .succeeded("已生成离线包：\(OfflineAssetFormatter.bytes(manifest.totalSize))")
            refresh()
            return true
        } catch {
            let msg = error.localizedDescription
            phase = .failed(msg)
            recordHistory(action: "导出", packID: "export", version: "-", detail: msg, success: false)
            return false
        }
    }

    /// 导出到临时文件（供 SwiftUI `.fileExporter` 交给系统保存面板，视图不碰路径和文件）。
    public func prepareExportFile() async -> URL? {
        guard let request = exportRequestProvider?() else {
            fail("当前没有可导出的模型"); return nil
        }
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("rtcap-export-\(UUID().uuidString).rtmodelpack")
        phase = .exporting(progress: 0)
        do {
            let dest = tmp
            _ = try await Task.detached(priority: .userInitiated) {
                try ModelPackExporter.export(request, to: dest) { p in
                    Task { @MainActor [weak self] in
                        if case .exporting = self?.phase { self?.phase = .exporting(progress: p) }
                    }
                }
            }.value
            phase = .idle
            return tmp
        } catch {
            try? fm.removeItem(at: tmp)
            let msg = error.localizedDescription
            phase = .failed(msg)
            recordHistory(action: "导出", packID: "export", version: "-", detail: msg, success: false)
            return nil
        }
    }

    /// `.fileExporter` 回调：保存成功写历史；用户取消清理临时文件并回到空闲；其他错误明确报错。
    public func finishExport(tempURL: URL, savedURL: URL?, cancelled: Bool, error: String?) {
        try? FileManager.default.removeItem(at: tempURL)
        if let savedURL {
            recordExportResult(success: true, filename: savedURL.lastPathComponent)
        } else if cancelled {
            phase = .idle
        } else {
            recordExportResult(success: false, filename: "", error: error ?? "保存离线包失败")
        }
    }

    public func recordExportResult(success: Bool, filename: String, error: String? = nil) {
        if success {
            recordHistory(action: "导出", packID: "export", version: "-", detail: "离线包已保存：\(filename)")
            phase = .succeeded("离线包已保存：\(filename)")
        } else if let error {
            phase = .failed(error)
            recordHistory(action: "导出", packID: "export", version: "-", detail: error, success: false)
        }
    }

    // MARK: - 内部

    private func installedVersions(packID: String) -> [String] {
        ModelPackPaths.installedPackRoots(modelsRoot)
            .filter { $0.deletingLastPathComponent().lastPathComponent == packID }
            .map { $0.lastPathComponent }
            .sorted()
    }

    private func recordInstall(pack: ModelPackManifest, destination: URL, source: String) {
        ModelPackScan.clearDirectorySizeCache()
        let key = "\(pack.packID)@\(pack.version)"
        meta.installations[key] = .init(installedAt: ModelPackManifest.nowISO(), source: source)
        if meta.activeVersions[pack.packID] != pack.version {
            if let old = meta.activeVersions[pack.packID], old != pack.version {
                meta.previousVersions[pack.packID] = old
            }
            meta.activeVersions[pack.packID] = pack.version
        }
        var order = meta.versionOrder[pack.packID] ?? []
        order.removeAll { $0 == pack.version }
        order.append(pack.version)
        meta.versionOrder[pack.packID] = order
        saveMeta()
    }

    private func recordHistory(action: String, packID: String, version: String, detail: String, success: Bool = true) {
        meta.history.append(ModelPackHistoryEntry(action: action, packID: packID, version: version, detail: detail, success: success))
        if meta.history.count > 200 { meta.history.removeFirst(meta.history.count - 200) }
        history = Array(meta.history.suffix(100).reversed())
        saveMeta()
    }

    private var metaURL: URL { metadataRoot.appendingPathComponent("model-packs.json") }

    private func loadMeta() {
        guard let data = try? Data(contentsOf: metaURL),
              let m = try? JSONDecoder().decode(StoredMeta.self, from: data) else { return }
        meta = m
    }

    private func saveMeta() {
        do {
            try FileManager.default.createDirectory(at: metadataRoot, withIntermediateDirectories: true)
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try enc.encode(meta)
            try data.write(to: metaURL, options: .atomic)
        } catch {
            // 元数据写失败不掩盖 UI 结果，但记录可见错误
            scanWarnings.append("保存模型历史失败：\(error.localizedDescription)")
        }
    }
}

private extension Optional where Wrapped == Dictionary<String, String> {
    var isEmptyOrNil: Bool { self?.isEmpty ?? true }
}
private extension Dictionary {
    var activeValues: [String] { [] }
}

// 兼容可选值的下标判断辅助
private extension Dictionary where Key == String, Value == String {
    subscript(optionalKey key: String?) -> String? {
        get { key.flatMap { self[$0] } }
        set { if let k = key { self[k] = newValue } }
    }
}
