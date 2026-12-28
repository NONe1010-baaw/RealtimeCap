import Foundation

// MARK: - 音频计时起点（阶段 3 从 AppModel 嵌套类挪到顶层，阶段 4 下沉 RTModel 供 RTASR/RTPipeline 共用）

/// 第一个音频缓冲到达的时刻。音频时间轴(识别结果里的 range)从这一刻开始算。
public final class AudioClockStart: @unchecked Sendable {
    private let lock = NSLock()
    private var first: Date?

    public init() {}

    public func reset() { lock.lock(); first = nil; lock.unlock() }

    public func mark() {
        lock.lock()
        if first == nil { first = Date() }
        lock.unlock()
    }

    public var date: Date? {
        lock.lock(); defer { lock.unlock() }
        return first
    }
}
