import Foundation

// MARK: - 运行日志（阶段 2 从 TranslationEngine.writeLog 原样下沉）
//
// 之前 SubtitleOverlay / ProcessVerifier / SubtitleLog / VerifyCenter 为了写一行日志
// 都要认识 TranslationEngine —— 日志是底层设施，不该挂在翻译引擎上。
// 实现体逐字搬自 TranslationEngine.writeLog（路径、时间格式、写入方式不变）；
// `TranslationEngine.writeLog` 保留为转发，旧调用点与日志格式一个都不动。

/// 运行日志的唯一写入口。默认 `/tmp/rtcap.log`，可用环境变量 `RTCAP_LOG_PATH` 覆盖
/// （验收用独立副本时避免和用户正在用的 App 抢同一个日志文件；只影响日志路径，不影响行为）。
public enum Log {
    /// 路径只留这一份字面量。
    public nonisolated static let fileURL: URL = {
        if let p = ProcessInfo.processInfo.environment["RTCAP_LOG_PATH"], !p.isEmpty {
            return URL(fileURLWithPath: p)
        }
        return URL(fileURLWithPath: "/tmp/rtcap.log")
    }()

    /// 写一行日志。非隔离：可从 detached task / 后台队列调用（与旧 writeLog 一致）。
    /// 日志文件权限收紧为 0600（P2-3：同机其他用户不可读）。
    public nonisolated static func write(_ s: String) {
        let line = "[\(Date().formatted(date: .omitted, time: .standard))] \(s)\n"
        let url = fileURL
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            if let data = line.data(using: .utf8) { h.write(data) }
            try? h.close()
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}