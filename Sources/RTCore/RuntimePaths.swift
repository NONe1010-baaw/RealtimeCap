import Foundation

// MARK: - 模型资产路径（阶段 4 从 RTASR/LocalASR 下沉 RTCore：RTTranslation / RTASR / RTPipeline 共用）


// MARK: - 路径解析

/// 模型 / 运行时路径。仓库根下 `models/asr`（识别模型）、`models/mt`（翻译模型）；
/// 兼容旧布局（根目录 `识别模型/`、`翻译模型/`）和离线包内嵌在 App Resources 下的同构目录。
/// 运行时（Python venv、llama-server）在 ~/LocalEngines。
/// 支持用环境变量 / UserDefaults 覆盖（见各函数注释）。
public enum RuntimePaths {
    /// 模型目录基准（下面有 `models/asr` 或旧布局的 `识别模型/`）。
    /// 查找顺序（2026-12-29 模型包改造）：环境变量/用户覆盖 → App bundle 内嵌 → Application Support 模型包 → 旧仓库/桌面路径。
    public static func assetsRoot() -> URL? {
        let fm = FileManager.default
        var explicit: [String] = []
        if let e = ProcessInfo.processInfo.environment["RTCAP_ASSETS_DIR"], !e.isEmpty { explicit.append(e) }
        if let d = UserDefaults.standard.string(forKey: "assetsDir"), !d.isEmpty { explicit.append(d) }
        for c in explicit {
            let base = URL(fileURLWithPath: c)
            if fm.fileExists(atPath: base.path), hasAnyModelDir(in: base) { return base }
        }
        // 离线完整包：模型随 App 打包在 Contents/Resources/models/{asr,mt}
        if let r = Bundle.main.resourceURL, hasAnyModelDir(in: r) { return r }
        // 模型包管理器安装位置：~/Library/Application Support/RealtimeCap/Models
        let support = ModelPackPaths.modelsRoot()
        if hasAnyModelDir(in: support) { return support }
        for c in legacyModelRoots() {
            let base = URL(fileURLWithPath: c)
            if hasAnyModelDir(in: base) { return base }
        }
        return nil
    }

    /// 新布局优先 `models/asr`、`models/mt`；兼容旧布局 `识别模型`、`翻译模型`。
    private static let speechDirCandidates = ["models/asr", "识别模型"]
    private static let translateDirCandidates = ["models/mt", "翻译模型"]

    private static func hasAnyModelDir(in base: URL) -> Bool {
        let fm = FileManager.default
        return (speechDirCandidates + translateDirCandidates).contains {
            fm.fileExists(atPath: base.appendingPathComponent($0).path)
        }
    }

    private static func firstExistingDir(in base: URL, relativePaths: [String]) -> URL? {
        let fm = FileManager.default
        for rel in relativePaths where fm.fileExists(atPath: base.appendingPathComponent(rel).path) {
            return base.appendingPathComponent(rel)
        }
        return nil
    }

    private static func legacyModelRoots() -> [String] {
        var out: [String] = []
        var u = Bundle.main.bundleURL
        for _ in 0..<6 {
            out.append(u.path)
            u = u.deletingLastPathComponent()
        }
        out.append(NSHomeDirectory() + "/Desktop/项目/实时翻译-交接包")
        out.append(NSHomeDirectory() + "/LocalEngines/models")
        return out
    }

    /// 所有模型搜索根（去重）：显式覆盖 → bundle → Application Support 模型根及每个已安装包目录 → 旧布局目录。
    /// 模型包可以各自带 models/asr、models/mt，搜索时逐根查，不要求把模型搬到同一个目录。
    public static func modelSearchRoots() -> [URL] {
        let fm = FileManager.default
        var raws: [String] = []
        if let e = ProcessInfo.processInfo.environment["RTCAP_ASSETS_DIR"], !e.isEmpty { raws.append(e) }
        if let d = UserDefaults.standard.string(forKey: "assetsDir"), !d.isEmpty { raws.append(d) }
        if let r = Bundle.main.resourceURL, hasAnyModelDir(in: r) { raws.append(r.path) }
        let supportModels = ModelPackPaths.modelsRoot()
        if fm.fileExists(atPath: supportModels.path) {
            raws.append(supportModels.path)
            for pack in ModelPackPaths.installedPackRoots(supportModels) { raws.append(pack.path) }
        }
        for legacy in legacyModelRoots() {
            let url = URL(fileURLWithPath: legacy)
            if fm.fileExists(atPath: url.path), hasAnyModelDir(in: url) { raws.append(url.path) }
        }
        var seen = Set<String>()
        var out: [URL] = []
        for r in raws {
            let std = URL(fileURLWithPath: r).standardizedFileURL
            if seen.insert(std.path).inserted { out.append(std) }
        }
        return out
    }

    public static func speechModelsDir() -> URL? {
        guard let root = assetsRoot() else { return nil }
        return firstExistingDir(in: root, relativePaths: speechDirCandidates)
    }

    public static func translateModelsDir() -> URL? {
        guard let root = assetsRoot() else { return nil }
        return firstExistingDir(in: root, relativePaths: translateDirCandidates)
    }

    /// 查找某个识别模型目录（支持识别包 / 多版本模型包各自目录）。
    public static func speechModelDirectory(named dirName: String) -> URL? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        for root in modelSearchRoots() {
            for rel in speechDirCandidates {
                let u = root.appendingPathComponent(rel).appendingPathComponent(dirName)
                if fm.fileExists(atPath: u.path, isDirectory: &isDir), isDir.boolValue { return u }
            }
        }
        return nil
    }

    /// 查找翻译模型 GGUF（相对路径形如 `qwen3.5-0.8b/Qwen3.5-0.8B-Q4_K_M.gguf`）。
    public static func translateModelFileURL(relativePath: String) -> URL? {
        let fm = FileManager.default
        let safe = !relativePath.isEmpty && !relativePath.hasPrefix("/") && !relativePath.contains("\\")
            && relativePath.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
        guard safe else { return nil }
        for root in modelSearchRoots() {
            for rel in translateDirCandidates {
                let u = root.appendingPathComponent(rel).appendingPathComponent(relativePath)
                if fm.fileExists(atPath: u.path) { return u }
            }
        }
        return nil
    }

    /// silero_vad.onnx：优先跟着模型包目录，再退回显式/bundle 模型根。
    public static func sharedVADFileURL() -> URL? {
        let fm = FileManager.default
        for root in modelSearchRoots() {
            for rel in speechDirCandidates {
                let u = root.appendingPathComponent(rel).appendingPathComponent("silero_vad.onnx")
                if fm.fileExists(atPath: u.path) { return u }
            }
        }
        if let a = assetsRoot() {
            for rel in speechDirCandidates {
                let u = a.appendingPathComponent(rel).appendingPathComponent("silero_vad.onnx")
                if fm.fileExists(atPath: u.path) { return u }
            }
        }
        return nil
    }

    /// 跑本地识别桥的 Python。默认 ~/LocalEngines/asr-test/venv/bin/python（带 mlx_qwen3_asr + sherpa_onnx）。
    public static var pythonURL: URL? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let e = ProcessInfo.processInfo.environment["RTCAP_PYTHON"], !e.isEmpty { candidates.append(e) }
        if let d = UserDefaults.standard.string(forKey: "pythonPath"), !d.isEmpty { candidates.append(d) }
        // 离线完整包：内置 Python + mlx_qwen3_asr/sherpa_onnx 依赖
        if let r = Bundle.main.resourceURL {
            candidates.append(r.appendingPathComponent("Runtime/python/bin/python3.12").path)
            candidates.append(r.appendingPathComponent("Runtime/python/bin/python3").path)
        }
        // 模型包/运行时管理安装位置：~/Library/Application Support/RealtimeCap/Runtime/.../python/bin/python3*
        let rtRoot = ModelPackPaths.runtimeRoot()
        if let children = try? fm.contentsOfDirectory(at: rtRoot, includingPropertiesForKeys: nil,
                                                      options: [.skipsHiddenFiles]) {
            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                candidates.append(child.appendingPathComponent("python/bin/python3.12").path)
                candidates.append(child.appendingPathComponent("python/bin/python3").path)
                candidates.append(child.appendingPathComponent("bin/python3").path)
                candidates.append(child.appendingPathComponent("Runtime/python/bin/python3").path)
            }
        }
        candidates.append(NSHomeDirectory() + "/LocalEngines/asr-test/venv/bin/python")
        return candidates.first { fm.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    /// 识别桥脚本：App bundle 的 Resources/asr_bridge.py（build.sh 拷贝）。
    /// 开发时（swift run 没打包）退回到源码仓库的 Resources/asr_bridge.py。
    public static var bridgeURL: URL? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let e = ProcessInfo.processInfo.environment["RTCAP_ASR_BRIDGE"], !e.isEmpty { candidates.append(e) }
        if let r = Bundle.main.resourceURL { candidates.append(r.appendingPathComponent("asr_bridge.py").path) }
        if let a = assetsRoot() {
            candidates.append(a.appendingPathComponent("Resources/asr_bridge.py").path)
            // 兼容旧交接包结构（GitHub项目/实时翻译/Resources/）
            candidates.append(a.appendingPathComponent("GitHub项目/实时翻译/Resources/asr_bridge.py").path)
        }
        return candidates.first { fm.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    /// 提示词/参数资源（总纲 §5）：`Resources/prompts/<name>`。
    /// 查找顺序：环境变量 RTCAP_PROMPTS_DIR → App bundle Resources/prompts → 模型资产根 Resources/prompts
    /// → 旧交接包目录 → 源码相对路径（swift test / 开发运行）。
    public static func promptFileURL(_ name: String) -> URL? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let e = ProcessInfo.processInfo.environment["RTCAP_PROMPTS_DIR"], !e.isEmpty {
            candidates.append(URL(fileURLWithPath: e).appendingPathComponent(name).path)
        }
        if let r = Bundle.main.resourceURL {
            candidates.append(r.appendingPathComponent("prompts/\(name)").path)
        }
        if let a = assetsRoot() {
            candidates.append(a.appendingPathComponent("Resources/prompts/\(name)").path)
        }
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        candidates.append(repo.appendingPathComponent("Resources/prompts/\(name)").path)
        candidates.append(NSHomeDirectory() + "/Desktop/项目/实时翻译-交接包/Resources/prompts/\(name)")
        return candidates.first { fm.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    /// llama-server 可执行文件（4B 翻译模型按需拉起时用）。
    public static var llamaServerBinary: URL? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let e = ProcessInfo.processInfo.environment["RTCAP_LLAMA_SERVER"], !e.isEmpty { candidates.append(e) }
        if let r = Bundle.main.resourceURL {
            candidates.append(r.appendingPathComponent("Runtime/llama-b13171/llama-server").path)
        }
        let rtRoot = ModelPackPaths.runtimeRoot()
        if let children = try? fm.contentsOfDirectory(at: rtRoot, includingPropertiesForKeys: nil,
                                                      options: [.skipsHiddenFiles]) {
            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                candidates.append(child.appendingPathComponent("llama-b13171/llama-server").path)
                candidates.append(child.appendingPathComponent("llama.cpp/llama-server").path)
                candidates.append(child.appendingPathComponent("llama-server").path)
                candidates.append(child.appendingPathComponent("bin/llama-server").path)
            }
        }
        candidates.append(NSHomeDirectory() + "/LocalEngines/llama-b13171/llama-server")
        return candidates.first { fm.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    /// 把 App 的 locale（en-US / zh-CN / ja-JP …）映射成 Qwen3-ASR 的语言码。
    /// 认不出来的返回 nil（让模型自动判别）。
    public static func qwenLanguage(for locale: String) -> String? {
        let l = locale.lowercased()
        if l.hasPrefix("zh") { return "zh" }
        if l.hasPrefix("yue") { return "yue" }
        for code in ["en", "ja", "ko", "es", "fr", "de", "it", "pt", "hi", "ar", "ru", "th", "vi", "id"] {
            if l.hasPrefix(code) { return code }
        }
        return nil
    }

    /// SenseVoice 只认 zh/en/ja/ko/yue，其他一律 auto。
    public static func senseVoiceLanguage(for locale: String) -> String {
        let l = locale.lowercased()
        if l.hasPrefix("zh") { return "zh" }
        if l.hasPrefix("yue") { return "yue" }
        for code in ["en", "ja", "ko"] where l.hasPrefix(code) { return code }
        return "auto"
    }
}
