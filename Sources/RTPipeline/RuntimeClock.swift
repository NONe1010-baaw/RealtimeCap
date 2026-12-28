import Foundation
import RTCore
import RTModel
import RTASR
import RTTranslation
import RTVerify
import RTStyle

// MARK: - RuntimeClock（阶段 3.3）
//
// 原 AppModel 的 `startedAt` / `now()` / `trace(_:)` 抽成进程级运行时钟与日志入口，
// 供各流水线对象直接使用，不再让每个对象都认识 AppModel。

@MainActor
public enum RuntimeClock {
    private(set) static var startedAt = Date()

    /// AppModel.init() 开头调用一次，把 0 点对齐到 App 启动（与原 `let startedAt = Date()` 同义）。
    public static func markStart() { startedAt = Date() }

    public static func now() -> Double { Date().timeIntervalSince(startedAt) }

    public static func trace(_ s: String) { Log.write(s) }
}

/// `Clock` 端口的默认实现：沿用 RuntimeClock 的进程启动基准，不改变生产行为。
@MainActor
public final class RuntimeClockSource: Clock {
    public init() {}

    public func now() -> Double { RuntimeClock.now() }
}