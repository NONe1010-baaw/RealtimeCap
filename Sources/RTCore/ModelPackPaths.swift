import Foundation

/// 模型包 / 运行时的统一落盘位置（模型管理、首次启动、运行时查找共用）。
/// 默认 `~/Library/Application Support/RealtimeCap/`，测试可用环境变量覆盖。
public enum ModelPackPaths {
    public static let envRootKey = "RTCAP_APP_SUPPORT_ROOT"
    public static let modelsEnvKey = "RTCAP_MODEL_PACK_ROOT"

    public static func appSupportRoot() -> URL {
        if let raw = ProcessInfo.processInfo.environment[envRootKey], !raw.isEmpty {
            return URL(fileURLWithPath: raw, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("RealtimeCap", isDirectory: true)
    }

    /// 安装后的模型包根：<AppSupport>/Models/<packID>/<version>/
    public static func modelsRoot() -> URL {
        if let raw = ProcessInfo.processInfo.environment[modelsEnvKey], !raw.isEmpty {
            return URL(fileURLWithPath: raw, isDirectory: true)
        }
        return appSupportRoot().appendingPathComponent("Models", isDirectory: true)
    }

    /// 安装后的运行时根：<AppSupport>/Runtime/
    public static func runtimeRoot() -> URL {
        appSupportRoot().appendingPathComponent("Runtime", isDirectory: true)
    }

    /// 本机离线模型包下载源目录：<AppSupport>/ModelPackSources/<id>.rtmodelpack。
    /// 放在 Application Support 下，避免安装版读取桌面仓库时被 TCC 拦截；可用环境变量覆盖。
    public static let sourcesEnvKey = "RTCAP_MODEL_PACK_SOURCE_DIR"
    public static func packSourcesRoot() -> URL {
        if let raw = ProcessInfo.processInfo.environment[sourcesEnvKey], !raw.isEmpty {
            return URL(fileURLWithPath: raw, isDirectory: true)
        }
        return appSupportRoot().appendingPathComponent("ModelPackSources", isDirectory: true)
    }

    public static func metadataRoot() -> URL {
        appSupportRoot().appendingPathComponent("Metadata", isDirectory: true)
    }

    public static func ensureDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    /// 枚举已安装模型包目录：兼容 Models/<pack>/<version>/ 与 Models/<pack>/ 两种层级。
    public static func installedPackRoots(_ modelsRoot: URL? = nil) -> [URL] {
        let root = modelsRoot ?? Self.modelsRoot()
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                                         options: [.skipsHiddenFiles]) else { return [] }
        var out: [URL] = []
        for child in children {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: child.path, isDirectory: &isDir), isDir.boolValue else { continue }
            // 直接是包根（含 manifest.json）
            if fm.fileExists(atPath: child.appendingPathComponent("manifest.json").path) {
                out.append(child); continue
            }
            // 包目录下多版本并存
            if let versions = try? fm.contentsOfDirectory(at: child, includingPropertiesForKeys: [.isDirectoryKey],
                                                           options: [.skipsHiddenFiles]) {
                for v in versions.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    var vDir: ObjCBool = false
                    if fm.fileExists(atPath: v.path, isDirectory: &vDir), vDir.boolValue,
                       fm.fileExists(atPath: v.appendingPathComponent("manifest.json").path) {
                        out.append(v)
                    }
                }
            }
        }
        return out
    }
}
