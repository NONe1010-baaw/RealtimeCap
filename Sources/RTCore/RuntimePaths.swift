import Foundation

// MARK: - 模型资产路径（阶段 4 从 RTASR/LocalASR 下沉 RTCore：RTTranslation / RTASR / RTPipeline 共用）


// MARK: - 路径解析

/// 模型 / 运行时路径。仓库根下 `models/asr`（识别模型）、`models/mt`（翻译模型）；
/// 兼容旧布局（根目录 `识别模型/`、`翻译模型/`）和离线包内嵌在 App Resources 下的同构目录。
/// 运行时（Python venv、llama-server）在 ~/LocalEngines。
/// 支持用环境变量 / UserDefaults 覆盖（见各函数注释）。
public enum RuntimePaths {
    /// 模型目录基准（下面有 `models/asr` 或旧布局的 `识别模型/`）。
    /// 查找顺序：环境变量 RTCAP_ASSETS_DIR → UserDefaults assetsDir → App bundle 内嵌 → 从 App bundle 往上找仓库根 → 桌面默认路径。
    public static func assetsRoot() -> URL? {
        var candidates: [String] = []
        if let e = ProcessInfo.processInfo.environment["RTCAP_ASSETS_DIR"], !e.isEmpty { candidates.append(e) }
        if let d = UserDefaults.standard.string(forKey: "assetsDir"), !d.isEmpty { candidates.append(d) }
        // 离线完整包：模型随 App 打包在 Contents/Resources/models/{asr,mt}（或旧版 Contents/Resources/识别模型、翻译模型）
        if let r = Bundle.main.resourceURL, hasAnyModelDir(in: r) { return r }
        var u = Bundle.main.bundleURL
        for _ in 0..<6 {
            candidates.append(u.path)
            u = u.deletingLastPathComponent()
        }
        candidates.append(NSHomeDirectory() + "/Desktop/项目/实时翻译-交接包")
        for c in candidates {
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

    public static func speechModelsDir() -> URL? {
        guard let root = assetsRoot() else { return nil }
        return firstExistingDir(in: root, relativePaths: speechDirCandidates)
    }

    public static func translateModelsDir() -> URL? {
        guard let root = assetsRoot() else { return nil }
        return firstExistingDir(in: root, relativePaths: translateDirCandidates)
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

    /// llama-server 可执行文件（4B 翻译模型按需拉起时用）。
    public static var llamaServerBinary: URL? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let e = ProcessInfo.processInfo.environment["RTCAP_LLAMA_SERVER"], !e.isEmpty { candidates.append(e) }
        if let r = Bundle.main.resourceURL {
            candidates.append(r.appendingPathComponent("Runtime/llama-b13171/llama-server").path)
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
