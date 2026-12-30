import Foundation
import RTModel

/// App 内“一键安装运行时”：不要求用户自己找 Python / uv / llama.cpp。
///
/// 安装落盘布局与 `RuntimePaths` 的查找顺序一致：
/// - `<AppSupport>/RealtimeCap/Runtime/python-3.12/python/bin/python3.12`
///   （uv 安装的独立 Python 3.12 + 独立 venv，含 mlx_qwen3_asr / sherpa_onnx）
/// - `<AppSupport>/RealtimeCap/Runtime/llama-b13171/llama-server`
///
/// 下载链接与 SHA-256 都来自 `models_link.json` 的 `runtime` 段，不写死在代码里。
/// 同时支持用户环境里已有的 `~/LocalEngines`（由 `RuntimePaths` 优先命中 App Support 新运行时）。
public enum RuntimeComponent: String, Sendable, Equatable {
    case python
    case llama

    public var label: String {
        switch self {
        case .python: return "Python 识别运行时"
        case .llama: return "llama.cpp 翻译运行时"
        }
    }
}

public struct RuntimeInstallUpdate: Sendable, Equatable {
    public enum Stage: String, Sendable {
        case preparing
        case downloading
        case extracting
        case installingPackages
        case verifying
        case done
    }

    public var component: RuntimeComponent
    public var stage: Stage
    public var progress: Double?
    public var detail: String

    public init(component: RuntimeComponent, stage: Stage, progress: Double? = nil, detail: String) {
        self.component = component
        self.stage = stage
        self.progress = progress
        self.detail = detail
    }
}

public enum RuntimeInstallError: Error, LocalizedError, Equatable {
    case missingConfig(String)
    case checksumMismatch(String)
    case missingExecutable(String)
    case commandFailed(String, Int32, String)
    case verificationFailed(String)
    case unsupportedPlatform(String)

    public var errorDescription: String? {
        switch self {
        case .missingConfig(let why): return "运行时下载配置不可用：\(why)"
        case .checksumMismatch(let what): return "下载文件校验失败（SHA-256 不一致）：\(what)"
        case .missingExecutable(let path): return "安装包中找不到可执行文件：\(path)"
        case .commandFailed(let cmd, let code, let tail):
            return "\(cmd) 失败（退出码 \(code)）\(tail.isEmpty ? "" : "：\(tail)")"
        case .verificationFailed(let detail): return "运行时安装后自检失败：\(detail)"
        case .unsupportedPlatform(let detail): return "当前设备不支持自动安装运行时：\(detail)"
        }
    }
}

public enum RuntimeInstaller {
    // MARK: - 公共入口

    /// 安装全部缺失的运行时（已安装的组件会跳过）。返回实际安装/复用的路径。
    public static func installAll(runtimeRoot: URL,
                                  progress: @escaping @Sendable (RuntimeInstallUpdate) -> Void) async throws -> [RuntimeComponent: URL] {
        var out: [RuntimeComponent: URL] = [:]
        out[.python] = try await install(.python, runtimeRoot: runtimeRoot, progress: progress)
        out[.llama] = try await install(.llama, runtimeRoot: runtimeRoot, progress: progress)
        return out
    }

    public static func install(_ component: RuntimeComponent, runtimeRoot: URL,
                               progress: @escaping @Sendable (RuntimeInstallUpdate) -> Void) async throws -> URL {
        guard isAppleSilicon else {
            throw RuntimeInstallError.unsupportedPlatform("当前运行时包仅提供 macOS arm64（Apple Silicon）版本")
        }
        switch component {
        case .python: return try await installPython(runtimeRoot: runtimeRoot, progress: progress)
        case .llama: return try await installLlama(runtimeRoot: runtimeRoot, progress: progress)
        }
    }

    // MARK: - Python 识别运行时

    public static func installPython(runtimeRoot: URL,
                                     progress: @escaping @Sendable (RuntimeInstallUpdate) -> Void) async throws -> URL {
        let links = try loadRuntimeConfig()
        let version = (links.pythonVersion?.isEmpty == false ? links.pythonVersion! : "3.12")
        let packages = (links.pythonPackages?.isEmpty == false)
            ? links.pythonPackages!
            : ["mlx-qwen3-asr==0.4.4", "sherpa-onnx==2.0.4"]
        let fm = FileManager.default
        let target = runtimeRoot.appendingPathComponent("python-\(version)", isDirectory: true)
        let targetPython = target.appendingPathComponent("python/bin/python3.12")
        if fm.isExecutableFile(atPath: targetPython.path), await verifyPython(targetPython) {
            progress(RuntimeInstallUpdate(component: .python, stage: .done, detail: "已检测到可用 Python 运行时，跳过安装"))
            return targetPython
        }

        try fm.createDirectory(at: runtimeRoot, withIntermediateDirectories: true)
        let temp = fm.temporaryDirectory.appendingPathComponent("rtcap-runtime-python-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }

        let uv = try await ensureUV(runtimeRoot: runtimeRoot, links: links, temp: temp,
                                    component: .python, progress: progress)
        let stage = runtimeRoot.appendingPathComponent(".python-stage-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        var keepStage = false
        defer { if !keepStage { try? fm.removeItem(at: stage) } }

        let cache = temp.appendingPathComponent("uv-cache", isDirectory: true)
        let env = ["UV_CACHE_DIR": cache.path, "UV_NO_PROGRESS": "1"]

        progress(RuntimeInstallUpdate(component: .python, stage: .preparing, detail: "正在下载独立 Python \(version)…"))
        let pyResult = try await runProcess(uv, ["python", "install", "--no-bin", "--install-dir", stage.path, version], env: env)
        guard pyResult.code == 0 else {
            throw RuntimeInstallError.commandFailed("uv python install", pyResult.code, tail(pyResult.output))
        }
        let base = try locateInstalledPython(in: stage, version: version)
        let baseFinal = stage.appendingPathComponent("base", isDirectory: true)
        if fm.fileExists(atPath: baseFinal.path) { try fm.removeItem(at: baseFinal) }
        try fm.moveItem(at: base, to: baseFinal)
        // uv 会额外留下 cpython-3.12-... 相对链接，指向原目录；移到 base 后统一清掉。
        if let children = try? fm.contentsOfDirectory(at: stage, includingPropertiesForKeys: nil) {
            for child in children where child.lastPathComponent.hasPrefix("cpython-") || child.lastPathComponent == ".temp" {
                try? fm.removeItem(at: child)
            }
        }

        progress(RuntimeInstallUpdate(component: .python, stage: .preparing, detail: "正在创建可迁移的 Python 环境…"))
        let venv = stage.appendingPathComponent("python", isDirectory: true)
        let basePython = baseFinal.appendingPathComponent("bin/python3.12")
        guard fm.isExecutableFile(atPath: basePython.path) else {
            throw RuntimeInstallError.missingExecutable(basePython.path)
        }
        let venvResult = try await runProcess(uv, ["venv", "--relocatable", "--python", basePython.path, venv.path], env: env)
        guard venvResult.code == 0 else {
            throw RuntimeInstallError.commandFailed("uv venv", venvResult.code, tail(venvResult.output))
        }
        try makeVenvRelocatable(venv: venv)

        progress(RuntimeInstallUpdate(component: .python, stage: .installingPackages, detail: "正在安装识别依赖（\(packages.joined(separator: "、"))）…"))
        let python = venv.appendingPathComponent("bin/python3.12")
        var pipArgs = ["pip", "install", "--python", python.path, "--no-cache"]
        pipArgs += packages
        let pipResult = try await runProcess(uv, pipArgs, env: env)
        guard pipResult.code == 0 else {
            throw RuntimeInstallError.commandFailed("uv pip install", pipResult.code, tail(pipResult.output))
        }

        progress(RuntimeInstallUpdate(component: .python, stage: .verifying, detail: "正在自检识别依赖…"))
        guard await verifyPython(python) else {
            throw RuntimeInstallError.verificationFailed("导入 mlx_qwen3_asr / sherpa_onnx 失败")
        }

        if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
        try fm.moveItem(at: stage, to: target)
        keepStage = true
        progress(RuntimeInstallUpdate(component: .python, stage: .done, detail: "Python 运行时已就绪（\(version)）"))
        return target.appendingPathComponent("python/bin/python3.12")
    }

    public static func verifyPython(_ python: URL) async -> Bool {
        guard let r = try? await runProcess(python, ["-c", "import mlx_qwen3_asr, sherpa_onnx; print('rtcap-python-ok')"]) else {
            return false
        }
        return r.code == 0 && r.output.contains("rtcap-python-ok")
    }

    /// 让 venv 在导出/导入到另一台 Mac 后仍可用：把 bin/python 改为指向同目录 base 的相对链接，
    /// 并把 pyvenv.cfg 的 home 改成相对路径。uv 的 --relocatable 已写入 relocatable=true。
    public static func makeVenvRelocatable(venv: URL) throws {
        let fm = FileManager.default
        let bin = venv.appendingPathComponent("bin", isDirectory: true)
        let python = bin.appendingPathComponent("python")
        let linkTarget = "../../base/bin/python3.12"
        if fm.fileExists(atPath: python.path) || (try? fm.destinationOfSymbolicLink(atPath: python.path)) != nil {
            try fm.removeItem(at: python)
        }
        try fm.createSymbolicLink(atPath: python.path, withDestinationPath: linkTarget)
        for name in ["python3", "python3.12"] {
            let p = bin.appendingPathComponent(name)
            if fm.fileExists(atPath: p.path) || (try? fm.destinationOfSymbolicLink(atPath: p.path)) != nil {
                try fm.removeItem(at: p)
            }
            try fm.createSymbolicLink(atPath: p.path, withDestinationPath: "python")
        }
        let cfg = venv.appendingPathComponent("pyvenv.cfg")
        var lines = (try? String(contentsOf: cfg, encoding: .utf8))?
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init) ?? []
        lines.removeAll { $0.hasPrefix("home = ") || $0.hasPrefix("relocatable = ") }
        lines.insert("relocatable = true", at: 0)
        lines.insert("home = ../../base/bin", at: 0)
        try (lines.joined(separator: "\n") + "\n").write(to: cfg, atomically: true, encoding: .utf8)
    }

    // MARK: - llama.cpp 翻译运行时

    public static func installLlama(runtimeRoot: URL,
                                    progress: @escaping @Sendable (RuntimeInstallUpdate) -> Void) async throws -> URL {
        let links = try loadRuntimeConfig()
        guard let entry = links.llama else {
            throw RuntimeInstallError.missingConfig("models_link.json 的 runtime 中缺少 llama")
        }
        let release = releaseName(from: entry.url) ?? "llama"
        let fm = FileManager.default
        let target = runtimeRoot.appendingPathComponent("llama-\(release)", isDirectory: true)
        let targetServer = target.appendingPathComponent("llama-server")
        if fm.isExecutableFile(atPath: targetServer.path), await verifyLlamaServer(targetServer) {
            progress(RuntimeInstallUpdate(component: .llama, stage: .done, detail: "已检测到可用 llama.cpp 运行时，跳过安装"))
            return targetServer
        }

        try fm.createDirectory(at: runtimeRoot, withIntermediateDirectories: true)
        let temp = fm.temporaryDirectory.appendingPathComponent("rtcap-runtime-llama-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }

        let url = try resolveURL(entry.url)
        let archive = temp.appendingPathComponent("llama.tar.gz")
        progress(RuntimeInstallUpdate(component: .llama, stage: .downloading, progress: 0, detail: "正在下载 llama.cpp \(release)…"))
        _ = try await ModelPackDownloader().download(from: url, to: archive) { p in
            progress(RuntimeInstallUpdate(component: .llama, stage: .downloading, progress: p,
                                          detail: "正在下载 llama.cpp \(release)… \(Int(p * 100))%"))
        }
        if let expected = entry.sha256, !expected.isEmpty {
            let actual = try ModelPackManifest.sha256Hex(fileAt: archive)
            guard actual.lowercased() == expected.lowercased() else {
                throw RuntimeInstallError.checksumMismatch("llama.tar.gz")
            }
        }

        progress(RuntimeInstallUpdate(component: .llama, stage: .extracting, detail: "正在解压 llama.cpp…"))
        let extract = temp.appendingPathComponent("extract", isDirectory: true)
        try fm.createDirectory(at: extract, withIntermediateDirectories: true)
        let tar = try await runProcess(URL(fileURLWithPath: "/usr/bin/tar"), ["-xzf", archive.path, "-C", extract.path])
        guard tar.code == 0 else {
            throw RuntimeInstallError.commandFailed("tar -xzf", tar.code, tail(tar.output))
        }
        guard let top = firstChild(named: "llama-server", under: extract)?.deletingLastPathComponent() else {
            throw RuntimeInstallError.missingExecutable("llama-server")
        }
        // 解压后可能带只读权限；确保可执行。
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: top.appendingPathComponent("llama-server").path)
        if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
        try fm.moveItem(at: top, to: target)
        let server = target.appendingPathComponent("llama-server")
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: server.path)
        _ = try? await runProcess(URL(fileURLWithPath: "/usr/bin/xattr"), ["-dr", "com.apple.quarantine", target.path])

        progress(RuntimeInstallUpdate(component: .llama, stage: .verifying, detail: "正在自检 llama-server…"))
        guard await verifyLlamaServer(server) else {
            throw RuntimeInstallError.verificationFailed("llama-server --version 失败")
        }
        progress(RuntimeInstallUpdate(component: .llama, stage: .done, detail: "llama.cpp 运行时已就绪（\(release)）"))
        return server
    }

    public static func verifyLlamaServer(_ binary: URL) async -> Bool {
        guard let r = try? await runProcess(binary, ["--version"]) else { return false }
        return r.code == 0
    }

    // MARK: - uv 引导器

    private static func ensureUV(runtimeRoot: URL, links: RuntimeLinkConfig, temp: URL,
                                 component: RuntimeComponent,
                                 progress: @escaping @Sendable (RuntimeInstallUpdate) -> Void) async throws -> URL {
        let fm = FileManager.default
        let tools = runtimeRoot.appendingPathComponent("tools", isDirectory: true)
        let uv = tools.appendingPathComponent("uv")
        if fm.isExecutableFile(atPath: uv.path),
           let r = try? await runProcess(uv, ["--version"]), r.code == 0 {
            return uv
        }
        guard let entry = links.uv else {
            throw RuntimeInstallError.missingConfig("models_link.json 的 runtime 中缺少 uv")
        }
        let url = try resolveURL(entry.url)
        let archive = temp.appendingPathComponent("uv.tar.gz")
        progress(RuntimeInstallUpdate(component: component, stage: .downloading, progress: 0, detail: "正在下载 Python 安装器（uv）…"))
        _ = try await ModelPackDownloader().download(from: url, to: archive) { p in
            progress(RuntimeInstallUpdate(component: component, stage: .downloading, progress: p * 0.15,
                                          detail: "正在下载 Python 安装器（uv）… \(Int(p * 100))%"))
        }
        if let expected = entry.sha256, !expected.isEmpty {
            let actual = try ModelPackManifest.sha256Hex(fileAt: archive)
            guard actual.lowercased() == expected.lowercased() else {
                throw RuntimeInstallError.checksumMismatch("uv.tar.gz")
            }
        }
        let extract = temp.appendingPathComponent("uv-extract", isDirectory: true)
        try fm.createDirectory(at: extract, withIntermediateDirectories: true)
        let tar = try await runProcess(URL(fileURLWithPath: "/usr/bin/tar"), ["-xzf", archive.path, "-C", extract.path])
        guard tar.code == 0 else {
            throw RuntimeInstallError.commandFailed("tar -xzf", tar.code, tail(tar.output))
        }
        guard let found = firstChild(named: "uv", under: extract) else {
            throw RuntimeInstallError.missingExecutable("uv")
        }
        try fm.createDirectory(at: tools, withIntermediateDirectories: true)
        if fm.fileExists(atPath: uv.path) { try fm.removeItem(at: uv) }
        try fm.moveItem(at: found, to: uv)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: uv.path)
        _ = try? await runProcess(URL(fileURLWithPath: "/usr/bin/xattr"), ["-dr", "com.apple.quarantine", uv.path])
        guard let ver = try? await runProcess(uv, ["--version"]), ver.code == 0 else {
            throw RuntimeInstallError.verificationFailed("uv --version 失败")
        }
        return uv
    }

    // MARK: - 配置与工具

    private static var isAppleSilicon: Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }

    private static func loadRuntimeConfig() throws -> RuntimeLinkConfig {
        let bundle = Bundle.main
        switch ModelLinksConfigLoader.runtimeLinks(bundle: bundle) {
        case .configured(let c): return c
        default:
            // swift test / 源码运行时 Bundle.main 可能不是仓库根，退回当前目录的 Resources/models_link.json。
            let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("Resources/models_link.json")
            if FileManager.default.fileExists(atPath: cwd.path) {
                let envKey = ModelLinksConfigLoader.envKey
                let old = ProcessInfo.processInfo.environment[envKey]
                setenv(envKey, cwd.path, 1)
                let res = ModelLinksConfigLoader.runtimeLinks(bundle: bundle)
                if let old { setenv(envKey, old, 1) } else { unsetenv(envKey) }
                if case .configured(let c) = res { return c }
                throw RuntimeInstallError.missingConfig(res.failureReason)
            }
            throw RuntimeInstallError.missingConfig(ModelLinksConfigLoader.runtimeLinks(bundle: bundle).failureReason)
        }
    }

    private static func resolveURL(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" || scheme == "file" else {
            throw RuntimeInstallError.missingConfig("无效的运行时下载链接：\(trimmed)")
        }
        return url
    }

    private static func releaseName(from raw: String) -> String? {
        guard let r = raw.range(of: #"llama-(b\d+)-bin"#, options: .regularExpression) else { return nil }
        return String(raw[r]).replacingOccurrences(of: "llama-", with: "").replacingOccurrences(of: "-bin", with: "")
    }

    private static func locateInstalledPython(in stage: URL, version: String) throws -> URL {
        let fm = FileManager.default
        let children = (try? fm.contentsOfDirectory(at: stage, includingPropertiesForKeys: [.isDirectoryKey],
                                                     options: [.skipsHiddenFiles])) ?? []
        guard let dir = children.first(where: { $0.lastPathComponent.hasPrefix("cpython-\(version)") && !$0.lastPathComponent.hasPrefix("cpython-\(version)-macos") })
            ?? children.first(where: { $0.lastPathComponent.hasPrefix("cpython-\(version)") }) else {
            throw RuntimeInstallError.missingExecutable("cpython-\(version)")
        }
        return dir
    }

    private static func firstChild(named name: String, under dir: URL) -> URL? {
        guard let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { return nil }
        for case let url as URL in en where url.lastPathComponent == name {
            return url
        }
        return nil
    }

    private static func tail(_ output: String) -> String {
        let s = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(s.suffix(280)).replacingOccurrences(of: "\n", with: " | ")
    }

    // MARK: - 子进程

    private final class LockedOutput: @unchecked Sendable {
        private let lock = NSLock()
        private var text = ""
        func append(_ s: String) {
            lock.lock(); text += s; lock.unlock()
        }
        func snapshot() -> String {
            lock.lock(); defer { lock.unlock() }; return text
        }
    }

    private static func runProcess(_ executable: URL, _ args: [String],
                                   env: [String: String]? = nil) async throws -> (code: Int32, output: String) {
        let p = Process()
        p.executableURL = executable
        p.arguments = args
        if let env {
            var merged = ProcessInfo.processInfo.environment
            env.forEach { merged[$0.key] = $0.value }
            p.environment = merged
        }
        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        let box = LockedOutput()
        outPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if !d.isEmpty, let s = String(data: d, encoding: .utf8) { box.append(s) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if !d.isEmpty, let s = String(data: d, encoding: .utf8) { box.append(s) }
        }
        return try await withCheckedThrowingContinuation { cont in
            p.terminationHandler = { proc in
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                let restOut = outPipe.fileHandleForReading.readDataToEndOfFile()
                let restErr = errPipe.fileHandleForReading.readDataToEndOfFile()
                if !restOut.isEmpty, let s = String(data: restOut, encoding: .utf8) { box.append(s) }
                if !restErr.isEmpty, let s = String(data: restErr, encoding: .utf8) { box.append(s) }
                cont.resume(returning: (proc.terminationStatus, box.snapshot()))
            }
            do {
                try p.run()
            } catch {
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                cont.resume(throwing: error)
            }
        }
    }
}
