import Foundation
import RTCore
import RTModel

/// 模型包导入器：支持目录容器、.rtmodelpack（zip）容器、以及单独选择的模型文件夹（补 manifest）。
/// 所有入口都先落临时目录、校验路径/符号链接/权限/哈希，再原子安装到 Models/<packID>/<version>/。
public enum ModelPackInstaller {
    public struct Staged {
        public let root: URL
        public let manifest: ModelPackManifest
        public let runtimeDir: URL?
        public let workDir: URL
    }

    public static func stage(source: URL, workRoot: URL) throws -> Staged {
        let fm = FileManager.default
        try ModelPackPaths.ensureDirectory(workRoot)
        let work = workRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: source.path, isDirectory: &isDir) else {
            throw ModelPackError.unsupportedContainer("文件不存在：\(source.path)")
        }
        let extracted = work.appendingPathComponent("extracted", isDirectory: true)
        if isDir.boolValue {
            let src = source.standardizedFileURL
            try validateTreeNoEscapingSymlinks(src)
            if fm.fileExists(atPath: src.appendingPathComponent("manifest.json").path) {
                try fm.copyItem(at: src, to: extracted)
                return try validateStaged(work: work, extracted: extracted)
            }
            // 单独模型文件夹：先按结构归位，再生成 manifest
            try fm.copyItem(at: src, to: extracted)
            try normalizePlainFolder(extracted, originalName: src.lastPathComponent)
            try validateTreeNoEscapingSymlinks(extracted)
            return try validateStaged(work: work, extracted: extracted, allowMissingManifest: false)
        }
        let lower = source.lastPathComponent.lowercased()
        guard lower.hasSuffix(".rtmodelpack") || lower.hasSuffix(".zip") else {
            throw ModelPackError.unsupportedContainer("只支持目录、.rtmodelpack 或 .zip：\(source.lastPathComponent)")
        }
        try safeUnzip(source, to: extracted)
        try validateTreeNoEscapingSymlinks(extracted)
        // 允许 zip 顶层多一个目录（ditto 打包方式）
        let root = try findManifestRoot(extracted)
        if root != extracted {
            let moved = work.appendingPathComponent("normalized", isDirectory: true)
            try fm.moveItem(at: root, to: moved)
            try fm.removeItem(at: extracted)
            try fm.moveItem(at: moved, to: extracted)
        }
        return try validateStaged(work: work, extracted: extracted)
    }

    /// 把已校验的临时包安装到 Models/<packID>/<version>/；已存在同版本时替换（事务式回滚）。
    public static func install(_ staged: Staged, modelsRoot: URL) throws -> URL {
        let fm = FileManager.default
        try ModelPackPaths.ensureDirectory(modelsRoot)
        try precheckDiskSpace(at: modelsRoot, need: staged.manifest.totalSize)
        let packDir = modelsRoot.appendingPathComponent(staged.manifest.packID, isDirectory: true)
        let destination = packDir.appendingPathComponent(staged.manifest.version, isDirectory: true)
        try fm.createDirectory(at: packDir, withIntermediateDirectories: true)
        let backup = packDir.appendingPathComponent(".backup-\(UUID().uuidString)", isDirectory: true)
        var movedOld = false
        if fm.fileExists(atPath: destination.path) {
            try fm.moveItem(at: destination, to: backup)
            movedOld = true
        }
        var installedRuntime: URL?
        do {
            try fm.moveItem(at: staged.root, to: destination)
            // runtime/ 从模型包目录移到 Application Support/RealtimeCap/Runtime/<packID>-<version>/
            // （按 modelsRoot 的父目录推导，测试可隔离；生产即 App Support Runtime）。
            let rtInDest = destination.appendingPathComponent("runtime", isDirectory: true)
            if fm.fileExists(atPath: rtInDest.path) {
                let supportRoot = modelsRoot.deletingLastPathComponent()
                let runtimeRoot = supportRoot.lastPathComponent == "RealtimeCap" || modelsRoot.lastPathComponent == "Models"
                    ? supportRoot.appendingPathComponent("Runtime", isDirectory: true)
                    : ModelPackPaths.runtimeRoot()
                try fm.createDirectory(at: runtimeRoot, withIntermediateDirectories: true)
                let rtDest = runtimeRoot.appendingPathComponent("\(staged.manifest.packID)-\(staged.manifest.version)", isDirectory: true)
                if fm.fileExists(atPath: rtDest.path) { try fm.removeItem(at: rtDest) }
                try fm.moveItem(at: rtInDest, to: rtDest)
                installedRuntime = rtDest
            }
            if movedOld { try? fm.removeItem(at: backup) }
            return destination
        } catch {
            if let rt = installedRuntime { try? fm.removeItem(at: rt) }
            if fm.fileExists(atPath: destination.path) { try? fm.removeItem(at: destination) }
            if movedOld, fm.fileExists(atPath: backup.path) {
                try? fm.moveItem(at: backup, to: destination)
            }
            throw ModelPackError.io("安装失败已回滚：\(error.localizedDescription)")
        }
    }

    // MARK: - 校验

    private static func validateStaged(work: URL, extracted: URL, allowMissingManifest: Bool = false) throws -> Staged {
        let fm = FileManager.default
        let manifestURL = extracted.appendingPathComponent("manifest.json")
        guard fm.fileExists(atPath: manifestURL.path) else {
            throw ModelPackError.invalidManifest("缺少 manifest.json（请选择已导出的 .rtmodelpack 或包含 manifest.json 的模型包）")
        }
        let manifest: ModelPackManifest
        do {
            let data = try Data(contentsOf: manifestURL)
            manifest = try JSONDecoder().decode(ModelPackManifest.self, from: data)
        } catch {
            throw ModelPackError.invalidManifest("manifest.json 解析失败：\(error.localizedDescription)")
        }
        try manifest.validate()
        // 校验 checksums.sha256
        let checksumURL = extracted.appendingPathComponent("checksums.sha256")
        if !manifest.files.isEmpty {
            guard fm.fileExists(atPath: checksumURL.path) else {
                throw ModelPackError.checksumMismatch("缺少 checksums.sha256")
            }
            let text = try String(contentsOf: checksumURL, encoding: .utf8)
            var listed: [String: String] = [:]
            for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
                let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
                guard parts.count == 2 else { throw ModelPackError.checksumMismatch("checksums.sha256 行格式错误") }
                let hash = String(parts[0]).lowercased()
                var path = String(parts[1]).trimmingCharacters(in: .whitespaces)
                if path.hasPrefix("*") { path.removeFirst() }
                guard ModelPackPathSafety.isSafeRelativePath(path), ModelPackManifest.validSHA256(hash) else {
                    throw ModelPackError.checksumMismatch("checksums.sha256 含非法路径或哈希：\(path)")
                }
                listed[path] = hash
            }
            var manifestMap: [String: String] = [:]
            for f in manifest.files {
                manifestMap[f.path] = f.sha256.lowercased()
                guard listed[f.path] == f.sha256.lowercased() else {
                    throw ModelPackError.checksumMismatch("checksums.sha256 缺少或不同于文件：\(f.path)")
                }
            }
            guard listed.count == manifestMap.count else {
                throw ModelPackError.checksumMismatch("checksums.sha256 与 manifest.files 数量不一致")
            }
        }
        // 校验实际文件大小 / SHA-256；同时收集允许文件白名单，拒绝包内夹带未声明的可执行/数据文件
        let listedPaths = Set(manifest.files.map { $0.path })
        var actualPaths = Set<String>()
        if let en = fm.enumerator(at: extracted, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey],
                                  options: []) {
            for case let u as URL in en {
                let vals = try u.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
                if vals.isSymbolicLink == true { throw ModelPackError.pathEscape("包含符号链接：\(u.lastPathComponent)") }
                guard vals.isRegularFile == true else { continue }
                let rootStd = extracted.resolvingSymlinksInPath().standardizedFileURL.path
                let uStd = u.resolvingSymlinksInPath().standardizedFileURL.path
                guard uStd.hasPrefix(rootStd + "/") else { throw ModelPackError.pathEscape(u.lastPathComponent) }
                let rel = String(uStd.dropFirst(rootStd.count + 1))
                guard ModelPackPathSafety.isSafeRelativePath(rel) else { throw ModelPackError.pathEscape(rel) }
                if rel == "manifest.json" || rel == "checksums.sha256" { continue }
                if rel.hasPrefix("runtime/") { continue } // runtime 可执行文件不要求列入模型文件，但仍验路径
                actualPaths.insert(rel)
            }
        }
        for f in manifest.files {
            let u = try ModelPackPathSafety.resolve(root: extracted, relativePath: f.path)
            guard fm.fileExists(atPath: u.path) else {
                throw ModelPackError.checksumMismatch("缺少文件：\(f.path)")
            }
            let attrs = try fm.attributesOfItem(atPath: u.path)
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            guard size == f.bytes else {
                throw ModelPackError.checksumMismatch("文件大小不一致：\(f.path)（清单 \(f.bytes)，实际 \(size)）")
            }
            let hash = try ModelPackManifest.sha256Hex(fileAt: u)
            guard hash == f.sha256.lowercased() else {
                throw ModelPackError.checksumMismatch("SHA-256 不一致：\(f.path)")
            }
        }
        let extra = actualPaths.subtracting(listedPaths)
        if !extra.isEmpty {
            throw ModelPackError.checksumMismatch("包含未在清单声明的文件：\(extra.sorted().first ?? "")")
        }
        if manifest.totalSize < 0 { throw ModelPackError.invalidManifest("totalSize 非法") }
        let rt = extracted.appendingPathComponent("runtime", isDirectory: true)
        let runtimeDir = fm.fileExists(atPath: rt.path) ? rt : nil
        return Staged(root: extracted, manifest: manifest, runtimeDir: runtimeDir, workDir: work)
    }

    private static func validateTreeNoEscapingSymlinks(_ root: URL) throws {
        let fm = FileManager.default
        let rootStd = root.standardizedFileURL
        let prefix = rootStd.path.hasSuffix("/") ? rootStd.path : rootStd.path + "/"
        if let en = fm.enumerator(at: rootStd, includingPropertiesForKeys: [.isSymbolicLinkKey], options: []) {
            for case let u as URL in en {
                let vals = try u.resourceValues(forKeys: [.isSymbolicLinkKey])
                if vals.isSymbolicLink == true {
                    let dest = try fm.destinationOfSymbolicLink(atPath: u.path)
                    let resolved: URL
                    if dest.hasPrefix("/") { resolved = URL(fileURLWithPath: dest).standardizedFileURL }
                    else {
                        resolved = u.deletingLastPathComponent().appendingPathComponent(dest).standardizedFileURL
                    }
                    if !resolved.path.hasPrefix(prefix) {
                        throw ModelPackError.pathEscape("符号链接逃逸：\(u.lastPathComponent) -> \(dest)")
                    }
                    throw ModelPackError.pathEscape("包含符号链接：\(u.lastPathComponent)")
                }
            }
        }
    }

    private static func safeUnzip(_ zip: URL, to destination: URL) throws {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: "/usr/bin/unzip") else {
            throw ModelPackError.unsupportedContainer("系统缺少 unzip，无法解压模型包")
        }
        let list = try runProcess("/usr/bin/unzip", ["-Z1", zip.path])
        guard list.status == 0 else {
            throw ModelPackError.unsupportedContainer("不是有效的 zip/rtmodelpack：\(zip.lastPathComponent)")
        }
        let entries = list.out.split(separator: "\n").map(String.init)
        guard !entries.isEmpty, entries.count <= 200_000 else {
            throw ModelPackError.unsupportedContainer("压缩包为空或文件数异常")
        }
        for raw in entries {
            var e = raw
            if e.hasPrefix("./") { e.removeFirst(2) }
            if e == "/" || e.hasPrefix("/") { throw ModelPackError.pathEscape(raw) }
            let cleaned = e.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if cleaned.isEmpty { continue }
            guard ModelPackPathSafety.isSafeRelativePath(cleaned) else { throw ModelPackError.pathEscape(raw) }
        }
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let res = try runProcess("/usr/bin/unzip", ["-q", "-o", zip.path, "-d", destination.path])
        guard res.status == 0 || res.status == 1 else {
            throw ModelPackError.io("解压失败：\(res.err.prefix(200))")
        }
    }

    private static func runProcess(_ path: String, _ args: [String]) throws -> (status: Int32, out: String, err: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let outPipe = Pipe(); let errPipe = Pipe()
        p.standardOutput = outPipe; p.standardError = errPipe
        do { try p.run() } catch { throw ModelPackError.io(error.localizedDescription) }
        p.waitUntilExit()
        let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (p.terminationStatus, out, err)
    }

    private static func findManifestRoot(_ dir: URL) throws -> URL {
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.appendingPathComponent("manifest.json").path) { return dir }
        let children = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        // ditto --sequesterRsrc 会在顶层附带 __MACOSX 资源目录，不属于模型包内容。
        let dirs = children.filter {
            $0.lastPathComponent != "__MACOSX" && ((try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true)
        }
        if dirs.count == 1, fm.fileExists(atPath: dirs[0].appendingPathComponent("manifest.json").path) {
            return dirs[0]
        }
        throw ModelPackError.invalidManifest("压缩包根目录（或唯一顶层目录）缺少 manifest.json")
    }

    /// 单独文件夹：识别 models/asr、models/mt、旧目录布局、单个 GGUF 目录、单个 ASR 模型目录并补 manifest。
    private static func normalizePlainFolder(_ dir: URL, originalName: String) throws {
        let fm = FileManager.default
        let models = dir.appendingPathComponent("models", isDirectory: true)
        let hasStructured = ["models/asr", "models/mt", "识别模型", "翻译模型"].contains {
            fm.fileExists(atPath: dir.appendingPathComponent($0).path)
        }
        if hasStructured {
            try fm.createDirectory(at: models.appendingPathComponent("asr"), withIntermediateDirectories: true)
            try fm.createDirectory(at: models.appendingPathComponent("mt"), withIntermediateDirectories: true)
            // 旧布局挪到 models/ 下
            for (old, dest) in [("识别模型", "asr"), ("翻译模型", "mt")] {
                let src = dir.appendingPathComponent(old)
                if fm.fileExists(atPath: src.path) {
                    let target = models.appendingPathComponent(dest)
                    for child in try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil) {
                        let dst = target.appendingPathComponent(child.lastPathComponent)
                        if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
                        try fm.moveItem(at: child, to: dst)
                    }
                    try? fm.removeItem(at: src)
                }
            }
        } else {
            // 单个模型文件夹：GGUF -> 翻译模型；含 weights.safetensors/config -> 识别模型
            let contents = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            let hasGGUF = contents.contains { $0.pathExtension.lowercased() == "gguf" }
            let hasWeights = contents.contains { $0.lastPathComponent == "weights.safetensors" || $0.lastPathComponent == "model.safetensors" || $0.lastPathComponent == "config.json" }
            let roleDir = hasGGUF ? "mt" : (hasWeights ? "asr" : "mt")
            let stash = dir.deletingLastPathComponent().appendingPathComponent("stash-\(UUID().uuidString)", isDirectory: true)
            try fm.moveItem(at: dir, to: stash)
            try fm.createDirectory(at: dir.appendingPathComponent("models/\(roleDir)/\(originalName)"), withIntermediateDirectories: true)
            for child in try fm.contentsOfDirectory(at: stash, includingPropertiesForKeys: nil) {
                try fm.moveItem(at: child, to: dir.appendingPathComponent("models/\(roleDir)/\(originalName)").appendingPathComponent(child.lastPathComponent))
            }
            try? fm.removeItem(at: stash)
        }
        // 生成组件与文件清单
        var components: [ModelPackComponent] = []
        var files: [ModelPackFile] = []
        let asrRoot = dir.appendingPathComponent("models/asr")
        let mtRoot = dir.appendingPathComponent("models/mt")
        let known = KnownModelIndex()
        if let asrDirs = try? fm.contentsOfDirectory(at: asrRoot, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            for d in asrDirs {
                let isDir = (try? d.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                let base = isDir ? d : d.deletingLastPathComponent()
                let name = isDir ? d.lastPathComponent : d.deletingPathExtension().lastPathComponent
                let lowerName = name.lowercased()
                if lowerName.contains("uncensored") || lowerName.contains("abliterated") {
                    throw ModelPackError.invalidManifest("ASR 模型仅允许官方原版，拒绝自由版模型：\(name)")
                }
                let (fs, sz) = try collectFiles(root: dir, sub: isDir ? "models/asr/\(d.lastPathComponent)" : "models/asr/\(d.lastPathComponent)")
                files += fs
                if let m = known.asrModelIDs[name] {
                    components.append(ModelPackComponent(id: "asr-\(m)", role: .asrTransformer, modelID: m, name: ASRTransformerModel(rawValue: m)?.label ?? name, variant: .official, sizeBytes: sz, supportedLanguages: known.languages(forASR: m), relativePath: isDir ? "models/asr/\(d.lastPathComponent)" : nil, minMemoryGB: known.minMemoryASR(m)))
                } else if let fb = known.fallbackIDs[name] {
                    components.append(ModelPackComponent(id: "fallback-\(fb)", role: .asrFallback, modelID: fb, name: ASRFallbackModel(rawValue: fb)?.label ?? name, variant: .official, sizeBytes: sz, relativePath: isDir ? "models/asr/\(d.lastPathComponent)" : nil))
                } else if name == "silero_vad" {
                    continue // 公共 VAD 资产，不单独成组件
                } else {
                    components.append(ModelPackComponent(id: "asr-\(name)", role: .asrTransformer, modelID: name, name: name, variant: .official, sizeBytes: sz, relativePath: "models/asr/\(name)", minMemoryGB: 4))
                }
                _ = base
            }
        }
        if let mtDirs = try? fm.contentsOfDirectory(at: mtRoot, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            for d in mtDirs {
                let isDir = (try? d.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                let name = isDir ? d.lastPathComponent : d.deletingPathExtension().lastPathComponent
                let rel = isDir ? "models/mt/\(d.lastPathComponent)" : "models/mt/\(d.lastPathComponent)"
                let (fs, sz) = try collectFiles(root: dir, sub: rel)
                files += fs
                let match = known.mtModels.first { m in
                    let f = m.relativeModelFile
                    return f.hasPrefix(name + "/") || name.contains(f.split(separator: "/").first.map(String.init) ?? "")
                }
                if let m = match {
                    components.append(ModelPackComponent(id: "mt-\(m.rawValue)", role: .translation, modelID: m.rawValue,
                                                         name: m.label, variant: m.variant, sizeBytes: sz,
                                                         supportedLanguages: ["zh", "en", "ja", "ko", "multi"],
                                                         tags: m.variant == .uncensored ? [.uncensored] : [.standard],
                                                         relativePath: rel, minMemoryGB: m == .qwen3_0_8b ? 4 : 8))
                } else {
                    components.append(ModelPackComponent(id: "mt-\(name)", role: .translation, modelID: name, name: name, variant: .official, sizeBytes: sz, relativePath: rel, minMemoryGB: 8))
                }
            }
        }
        guard !components.isEmpty else {
            throw ModelPackError.invalidManifest("文件夹里没有可识别的模型（需要 models/asr 或 models/mt，或直接选择模型目录）")
        }
        files.sort { $0.path < $1.path }
        let baseName = sanitizeToken(originalName, fallback: "local-models")
        let manifest = ModelPackManifest(packID: baseName, version: "local-\(timestamp())",
                                         displayName: originalName.isEmpty ? "本地模型包" : originalName,
                                         summary: "从本地文件夹导入", components: components, files: files,
                                         minMemoryGB: components.compactMap(\.minMemoryGB).max() ?? 4,
                                         supportedLanguages: Array(Set(components.flatMap(\.supportedLanguages))).sorted(),
                                         license: "组件各自许可证", tags: components.contains(where: { $0.variant == .uncensored }) ? [.standard, .uncensored] : [.standard],
                                         variant: components.contains(where: { $0.variant == .uncensored }) ? .uncensored : .official)
        try writeManifestAndChecksums(manifest, in: dir)
    }

    public static func writeManifestAndChecksums(_ manifest: ModelPackManifest, in root: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(manifest)
        try data.write(to: root.appendingPathComponent("manifest.json"), options: .atomic)
        let lines = manifest.files.sorted { $0.path < $1.path }
            .map { "\($0.sha256.lowercased())  \($0.path)" }.joined(separator: "\n") + (manifest.files.isEmpty ? "" : "\n")
        try lines.write(to: root.appendingPathComponent("checksums.sha256"), atomically: true, encoding: .utf8)
    }

    static func collectFiles(root: URL, sub: String) throws -> ([ModelPackFile], Int64) {
        let fm = FileManager.default
        let base = try ModelPackPathSafety.resolve(root: root, relativePath: sub)
        var out: [ModelPackFile] = []
        var total: Int64 = 0
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: base.path, isDirectory: &isDir) else { return ([], 0) }
        if !isDir.boolValue {
            let size = ((try fm.attributesOfItem(atPath: base.path)[.size]) as? NSNumber)?.int64Value ?? 0
            let hash = try ModelPackManifest.sha256Hex(fileAt: base)
            return ([ModelPackFile(path: sub, bytes: size, sha256: hash)], size)
        }
        guard let en = fm.enumerator(at: base, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: []) else { return ([], 0) }
        for case let u as URL in en {
            let v = try u.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if v.isSymbolicLink == true { throw ModelPackError.pathEscape("符号链接：\(u.path)") }
            guard v.isRegularFile == true else { continue }
            let rootStd = root.resolvingSymlinksInPath().standardizedFileURL.path
            let uStd = u.resolvingSymlinksInPath().standardizedFileURL.path
            guard uStd.hasPrefix(rootStd + "/") else { throw ModelPackError.pathEscape(u.lastPathComponent) }
            let rel = String(uStd.dropFirst(rootStd.count + 1))
            guard ModelPackPathSafety.isSafeRelativePath(rel) else { throw ModelPackError.pathEscape(rel) }
            let size = ((try fm.attributesOfItem(atPath: u.path)[.size]) as? NSNumber)?.int64Value ?? 0
            out.append(ModelPackFile(path: rel, bytes: size, sha256: try ModelPackManifest.sha256Hex(fileAt: u)))
            total += size
        }
        out.sort { $0.path < $1.path }
        return (out, total)
    }

    public static func precheckDiskSpace(at url: URL, need: Int64) throws {
        guard need > 0 else { return }
        try ModelPackPaths.ensureDirectory(url)
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let avail = values?.volumeAvailableCapacityForImportantUsage, avail < need + 50 * 1_048_576 {
            throw ModelPackError.diskSpaceInsufficient(need: need + 50 * 1_048_576, available: avail)
        }
    }

    private static func sanitizeToken(_ s: String, fallback: String) -> String {
        let ok = s.map { c -> Character in
            if c.isASCII && (c.isLetter || c.isNumber || c == "-" || c == "_" || c == ".") { return c }
            return "-"
        }
        var out = String(ok).trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        while out.contains("--") { out = out.replacingOccurrences(of: "--", with: "-") }
        if out.isEmpty || out.count > 60 { out = fallback + "-" + String(UUID().uuidString.prefix(6)).lowercased() }
        return out
    }

    private static func timestamp() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"; f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: Date())
    }
}

/// 模型标识映射小表（避免把已知枚举判断散落在导入器各处）。
struct KnownModelIndex {
    let asrModelIDs: [String: String] = Dictionary(uniqueKeysWithValues: ASRTransformerModel.allCases.map { ($0.dirName, $0.rawValue) })
    let fallbackIDs: [String: String] = {
        var d: [String: String] = [:]
        for m in ASRFallbackModel.allCases where m != .system { d[m.dirName] = m.rawValue }
        return d
    }()
    let mtModels: [TranslateTransformerModel] = TranslateTransformerModel.allCases

    func languages(forASR modelID: String) -> [String] {
        guard ASRTransformerModel(rawValue: modelID) != nil else { return [] }
        return ["zh", "en", "ja", "ko", "yue", "multi"]
    }

    func minMemoryASR(_ modelID: String) -> Double {
        guard let m = ASRTransformerModel(rawValue: modelID) else { return 8 }
        return m == .qwen3_1_7b ? 16 : 8
    }
}

