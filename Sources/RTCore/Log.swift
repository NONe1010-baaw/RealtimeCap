import Foundation

/// 运行日志入口。
///
/// 高频句级追踪（queue/cue/lat/...）每条都会走这里。旧实现每行都
/// `FileHandle(forWritingTo:) → write → close → setAttributes`，日志行一多
/// 就把主线程拖慢到百毫秒级，直接抬高字幕延迟；这里改成持久的写入句柄 + 锁，
/// 单行写入只做一次 append。
public enum Log {
    /// 路径只留这一份字面量。
    public nonisolated static let fileURL: URL = {
        if let p = ProcessInfo.processInfo.environment["RTCAP_LOG_PATH"], !p.isEmpty {
            return URL(fileURLWithPath: p)
        }
        return URL(fileURLWithPath: "/tmp/rtcap.log")
    }()

    private static let lock = NSLock()
    private nonisolated(unsafe) static var handle: FileHandle?
    private nonisolated(unsafe) static var openedURL: URL?

    private nonisolated static func openHandleIfNeeded() -> FileHandle? {
        if let h = handle, openedURL == fileURL { return h }
        try? handle?.close()
        handle = nil
        openedURL = nil
        let url = fileURL
        let fm = FileManager.default
        let attrs = try? fm.attributesOfItem(atPath: url.path)
        if attrs == nil {
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        guard let h = try? FileHandle(forWritingTo: url) else { return nil }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        handle = h
        openedURL = url
        return h
    }

    /// 写一行日志。非隔离：可从 detached task / 后台队列调用（与旧 writeLog 一致）。
    /// 日志文件权限收紧为 0600（P2-3：同机其他用户不可读）。
    public nonisolated static func write(_ s: String) {
        let line = "[\(Date().formatted(date: .omitted, time: .standard))] \(s)\n"
        let data = line.data(using: .utf8) ?? Data()
        lock.lock()
        defer { lock.unlock() }
        if let h = openHandleIfNeeded() {
            h.seekToEndOfFile()
            h.write(data)
        } else {
            // 兜底：句柄打不开时至少不丢日志
            let url = fileURL
            if let existing = try? String(contentsOf: url, encoding: .utf8) {
                try? (existing + line).write(to: url, atomically: true, encoding: .utf8)
            } else {
                try? line.write(to: url, atomically: true, encoding: .utf8)
            }
        }
    }

    /// 单测/工装需要释放句柄（替换日志文件路径前调用）。
    public nonisolated static func resetHandle() {
        lock.lock()
        try? handle?.close()
        handle = nil
        openedURL = nil
        lock.unlock()
    }
}
