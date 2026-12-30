import Foundation
import RTCore
import RTModel

/// 离线模型包（.rtmodelpack）生成请求。
public struct ModelPackExportRequest {
    public struct Source {
        public var localURL: URL
        public var relativePath: String   // models/asr/xxx 或 models/mt/xxx 或 runtime/xxx
        public var component: ModelPackComponent
        public init(localURL: URL, relativePath: String, component: ModelPackComponent) {
            self.localURL = localURL; self.relativePath = relativePath; self.component = component
        }
    }
    public var packID: String
    public var version: String
    public var displayName: String
    public var summary: String
    public var minMemoryGB: Double
    public var supportedLanguages: [String]
    public var variant: ModelVariant
    public var tags: [ModelPackTag]
    public var sources: [Source]

    public init(packID: String, version: String, displayName: String, summary: String = "",
                minMemoryGB: Double = 4, supportedLanguages: [String] = [], variant: ModelVariant = .official,
                tags: [ModelPackTag] = [.standard], sources: [Source]) {
        self.packID = packID; self.version = version; self.displayName = displayName
        self.summary = summary; self.minMemoryGB = minMemoryGB
        self.supportedLanguages = supportedLanguages; self.variant = variant
        self.tags = tags; self.sources = sources
    }
}

public enum ModelPackExporter {
    /// 把当前模型的完整文件（不含模型包本身）打进离线包：目录临时组装 → 校验 → zip 到 destination。
    /// 目标已存在时会替换；失败保留原文件不破坏。返回生成的 manifest。
    @discardableResult
    public static func export(_ request: ModelPackExportRequest, to destination: URL,
                              progress: ((Double) -> Void)? = nil) throws -> ModelPackManifest {
        let fm = FileManager.default
        guard !request.sources.isEmpty else { throw ModelPackError.invalidManifest("没有可导出的模型组件") }
        // 先检查源是否可用并估算体积
        var totalSource: Int64 = 0
        for src in request.sources {
            guard fm.fileExists(atPath: src.localURL.path) else {
                throw ModelPackError.io("源模型文件不存在：\(src.localURL.path)")
            }
            guard ModelPackPathSafety.isSafeRelativePath(src.relativePath) else {
                throw ModelPackError.pathEscape(src.relativePath)
            }
            totalSource += try directoryBytes(src.localURL)
        }
        let destDir = destination.deletingLastPathComponent()
        try ModelPackInstaller.precheckDiskSpace(at: destDir, need: totalSource * 2 + 64 * 1_048_576)

        let workRoot = fm.temporaryDirectory.appendingPathComponent("rtcap-export-\(UUID().uuidString)", isDirectory: true)
        let packRoot = workRoot.appendingPathComponent("pack", isDirectory: true)
        try fm.createDirectory(at: packRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workRoot) }

        var components = request.sources.map(\.component)
        var files: [ModelPackFile] = []
        var copied: Int64 = 0
        for (i, src) in request.sources.enumerated() {
            let dst = try ModelPackPathSafety.resolve(root: packRoot, relativePath: src.relativePath)
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try copyTreeWithoutSymlinks(src.localURL, to: dst)
            let isDir = (try? src.localURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            let subFiles: [ModelPackFile]
            let size: Int64
            if isDir {
                (subFiles, size) = try ModelPackInstaller.collectFiles(root: packRoot, sub: src.relativePath)
            } else {
                // 文件作为单文件模型时，需要保留其所在目录层级；调用方给的 localURL 应尽量是模型目录
                let name = src.localURL.lastPathComponent
                let rel = src.relativePath.hasSuffix("/") ? src.relativePath + name : src.relativePath
                let final = rel == src.relativePath ? dst : try ModelPackPathSafety.resolve(root: packRoot, relativePath: rel)
                if final != dst {
                    try fm.createDirectory(at: final.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: dst, to: final)
                }
                let sz = ((try fm.attributesOfItem(atPath: final.path)[.size]) as? NSNumber)?.int64Value ?? 0
                subFiles = [ModelPackFile(path: rel, bytes: sz, sha256: try ModelPackManifest.sha256Hex(fileAt: final))]
                size = sz
            }
            files += subFiles
            components[i].sizeBytes = size
            copied += size
            progress?(Double(i + 1) / Double(request.sources.count) * 0.6)
        }
        files.sort { $0.path < $1.path }
        progress?(0.7)
        let manifest = ModelPackManifest(packID: request.packID, version: request.version,
                                         displayName: request.displayName, summary: request.summary,
                                         components: components, files: files,
                                         totalSize: files.reduce(0) { $0 + $1.bytes },
                                         minMemoryGB: request.minMemoryGB,
                                         supportedLanguages: request.supportedLanguages,
                                         license: components.first?.license ?? "Apache-2.0",
                                         tags: request.tags, variant: request.variant)
        try manifest.validate()
        try ModelPackInstaller.writeManifestAndChecksums(manifest, in: packRoot)
        progress?(0.8)

        // 先写临时 zip，再原子替换目标，避免中断留下半个包
        let tmpZip = workRoot.appendingPathComponent("out.rtmodelpack")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", packRoot.path, tmpZip.path]
        let errPipe = Pipe(); p.standardError = errPipe
        do { try p.run() } catch { throw ModelPackError.io("打包失败：\(error.localizedDescription)") }
        p.waitUntilExit()
        guard p.terminationStatus == 0, fm.fileExists(atPath: tmpZip.path) else {
            let msg = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw ModelPackError.io("zip 打包失败：\(msg.prefix(200))")
        }
        progress?(0.95)
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        let swap = destDir.appendingPathComponent(".rtcap-export-\(UUID().uuidString).tmp")
        if fm.fileExists(atPath: destination.path) {
            // ditto 产生的 zip 替换现有文件
            try? fm.removeItem(at: swap)
            try fm.copyItem(at: tmpZip, to: swap)
            _ = try fm.replaceItemAt(destination, withItemAt: swap)
        } else {
            try fm.moveItem(at: tmpZip, to: destination)
        }
        progress?(1.0)
        return manifest
    }

    /// 复制目录/文件：不把符号链接原样写进离线包（安装器会拒绝符号链接），
    /// 而是把指向源根内部的链接解引用成真实文件/目录；指向源根外部的链接直接拒绝，
    /// 循环链接也拒绝，避免把用户目录外部内容带进离线包或无限递归。
    static func copyTreeWithoutSymlinks(_ src: URL, to dst: URL) throws {
        let fm = FileManager.default
        let srcReal = src.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
        let vals = try srcReal.resourceValues(forKeys: [.isDirectoryKey])
        if vals.isDirectory != true {
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: srcReal, to: dst)
            return
        }
        var ancestors = Set<String>()
        try copyDirectoryTree(from: srcReal, to: dst, rootPath: srcReal.path, ancestors: &ancestors)
    }

    private static func copyDirectoryTree(from dir: URL, to dst: URL,
                                           rootPath: String, ancestors: inout Set<String>) throws {
        let fm = FileManager.default
        let real = dir.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
        guard real.path == rootPath || real.path.hasPrefix(rootPath + "/") else {
            throw ModelPackError.pathEscape(dir.lastPathComponent)
        }
        guard ancestors.insert(real.path).inserted else {
            throw ModelPackError.pathEscape("循环符号链接：\(dir.lastPathComponent)")
        }
        defer { ancestors.remove(real.path) }
        try fm.createDirectory(at: dst, withIntermediateDirectories: true)
        let children = try fm.contentsOfDirectory(at: real,
                                                  includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                                  options: [])
        for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let target = child.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
            guard target.path.hasPrefix(rootPath + "/") else {
                throw ModelPackError.pathEscape(child.lastPathComponent)
            }
            let out = dst.appendingPathComponent(child.lastPathComponent)
            let tv = try target.resourceValues(forKeys: [.isDirectoryKey])
            if tv.isDirectory == true {
                try copyDirectoryTree(from: target, to: out, rootPath: rootPath, ancestors: &ancestors)
            } else {
                try fm.copyItem(at: target, to: out)
            }
        }
    }

    static func directoryBytes(_ url: URL) throws -> Int64 {
        let fm = FileManager.default
        let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        if !isDir {
            return ((try fm.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
        }
        var total: Int64 = 0
        if let en = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: []) {
            for case let u as URL in en {
                let v = try u.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                if v.isRegularFile == true { total += Int64(v.fileSize ?? 0) }
            }
        }
        return total
    }
}
