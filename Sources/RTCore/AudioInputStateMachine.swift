import Foundation

/// B-3：外部音频输入（麦克风）显式生命周期状态机。
/// idle → configuring（voiceProcessing 决定一次）→ settling（格式回读稳定窗口）→ tapping → running
/// 配置变更只走 running → reconciling → running（只重装 tap / 仅 start，不重复 setVoiceProcessingEnabled）；
/// stop 走 stopping（drain/flush）→ idle；能力失败明确转 fallback（普通输入引擎）或 failed。
public final class AudioInputStateMachine: @unchecked Sendable {

    public enum State: String, Equatable, Sendable, CaseIterable {
        case idle
        case configuring
        case settling
        case tapping
        case running
        case reconciling
        case stopping
        case failed
        case fallback
    }

    public enum Event: String, Equatable, Sendable {
        case start              // idle/failed/fallback -> configuring
        case vpEnabled          // configuring -> settling（启用 VP 后等格式稳定）
        case vpSkipped          // configuring -> tapping（不启用 VP，直接装 tap）
        case settleFinished     // settling -> tapping
        case tapInstalled       // configuring/settling/tapping -> tapping
        case engineStarted      // tapping -> running；fallback -> fallback（降级路径保持 fallback 标记）
        case configChanged      // running/fallback -> reconciling
        case reconcileFinished  // reconciling -> running/fallback
        case reconcileNeedsRebuild // reconciling -> failed（随后 restart 重新配置）
        case restart            // failed -> configuring
        case stop               // 任意活动态 -> stopping
        case stopped            // stopping -> idle
        case failure            // 任意活动态 -> failed
        case degradeFallback    // 任意活动/失败态 -> fallback（明确选择普通输入引擎）
    }

    private let lock = NSLock()
    private var _state: State = .idle
    private var _history: [State] = [.idle]
    private var _voiceProcessingEnables = 0
    private var _vpRecordedForCurrentConfig = false
    private var _reconcileCount = 0
    private var _fallbackCount = 0
    private var _stopCount = 0
    private var _invalidTransitions = 0
    /// 降级路径下启动的普通引擎仍在运行，状态记为 .fallback（不是 failed）。
    private var degradedActive = false

    public init() {}

    public var state: State { lock.lock(); defer { lock.unlock() }; return _state }
    public var history: [State] { lock.lock(); defer { lock.unlock() }; return _history }
    public var voiceProcessingEnableCount: Int { lock.lock(); defer { lock.unlock() }; return _voiceProcessingEnables }
    public var reconcileCount: Int { lock.lock(); defer { lock.unlock() }; return _reconcileCount }
    public var fallbackCount: Int { lock.lock(); defer { lock.unlock() }; return _fallbackCount }
    public var stopCount: Int { lock.lock(); defer { lock.unlock() }; return _stopCount }
    public var invalidTransitionCount: Int { lock.lock(); defer { lock.unlock() }; return _invalidTransitions }

    /// 只有配置阶段（每个新引擎一次）允许调用 setVoiceProcessingEnabled；
    /// running/reconciling/stopping/fallback 一律禁止重复调用。
    public func canEnableVoiceProcessing() -> Bool {
        let s = state
        return s == .configuring
    }

    @discardableResult
    public func recordVoiceProcessingEnable() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard _state == .configuring, !_vpRecordedForCurrentConfig else {
            _invalidTransitions += 1
            return false
        }
        _vpRecordedForCurrentConfig = true
        _voiceProcessingEnables += 1
        return true
    }

    @discardableResult
    public func transition(_ event: Event) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let from = _state
        let to: State?
        switch event {
        case .start:
            switch from {
            case .idle, .failed, .fallback: to = .configuring
            default: to = nil
            }
        case .vpEnabled:
            to = from == .configuring ? .settling : nil
        case .vpSkipped:
            to = from == .configuring ? .tapping : nil
        case .settleFinished:
            to = from == .settling ? .tapping : nil
        case .tapInstalled:
            if from == .configuring || from == .settling || from == .tapping { to = .tapping }
            else if from == .fallback { to = .fallback }
            else { to = nil }
        case .engineStarted:
            if from == .tapping { to = .running }
            else if from == .fallback { to = .fallback }
            else { to = nil }
        case .configChanged:
            if from == .running || from == .fallback {
                to = .reconciling
                _reconcileCount += 1
            } else { to = nil }
        case .reconcileFinished:
            if from == .reconciling {
                to = degradedActive ? .fallback : .running
            } else { to = nil }
        case .reconcileNeedsRebuild:
            to = from == .reconciling ? .failed : nil
        case .restart:
            to = from == .failed ? .configuring : nil
        case .stop:
            if from != .stopping && from != .idle {
                to = .stopping
                _stopCount += 1
            } else if from == .stopping {
                to = .stopping
            } else { to = nil }
        case .stopped:
            to = from == .stopping ? .idle : nil
        case .failure:
            if from != .stopping && from != .idle { to = .failed } else { to = nil }
        case .degradeFallback:
            if from == .stopping || from == .idle { to = nil }
            else {
                to = .fallback
                _fallbackCount += 1
                degradedActive = true
            }
        }
        guard let next = to else {
            _invalidTransitions += 1
            return false
        }
        _state = next
        if next == .configuring { _vpRecordedForCurrentConfig = false }
        if _history.last != next { _history.append(next) }
        if next == .configuring || next == .idle {
            if next == .idle { degradedActive = false }
        }
        return true
    }

    /// 重启普通引擎前清除降级标记（下一次 fallback 事件重新置位）。
    public func clearDegradedFlag() {
        lock.lock(); degradedActive = false; lock.unlock()
    }

    /// 单测/诊断：从当前状态按事件迁移后的状态（不修改自身）。
    public static func nextState(from: State, event: Event) -> State? {
        let m = AudioInputStateMachine()
        m._state = from
        let ok = m.transition(event)
        return ok ? m._state : nil
    }
}
