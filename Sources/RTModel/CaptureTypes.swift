import Foundation

// MARK: - 采集来源与双源识别（2026-12-28 采集来源与会议模式）

/// 一句话是从哪一路来的。单源 / 合并模式恒为 nil（老数据、老探针格式不变）。
public enum CaptureSourceTag: String, Codable, Sendable, CaseIterable {
    case system
    case mic

    public var displayName: String { self == .system ? "电脑" : "现场" }

    /// 会议记录 / 状态栏里的完整来源名。
    public var fullName: String { self == .system ? "电脑内部" : "外部" }
}

/// 双源同时开时的识别方式。
public enum DualCaptureMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case mix
    case separate

    public var id: String { rawValue }
    public var label: String { self == .mix ? "合并成一路" : "分开识别并标来源" }
    public var shortLabel: String { self == .mix ? "合并成一路" : "分开识别并标来源" }
}

/// 采集侧给界面 / 探针读的只读快照。
public struct CaptureStatusSnapshot: Equatable, Sendable {
    public var systemOn: Bool
    public var micOn: Bool
    public var meetingOn: Bool
    public var dualMode: DualCaptureMode
    public var echoGuardOn: Bool
    public var isPaused: Bool
    public var echoSuppressed: Bool
    public var mixFrames: Int
    public var micBuffers: Int
    public var systemBuffers: Int
    public var voiceProcessingApplied: Bool
    public var voiceProcessingNote: String?
    public var meetingFolder: String?

    public init(systemOn: Bool = true, micOn: Bool = false, meetingOn: Bool = false,
                dualMode: DualCaptureMode = .mix, echoGuardOn: Bool = true,
                isPaused: Bool = false, echoSuppressed: Bool = false,
                mixFrames: Int = 0, micBuffers: Int = 0, systemBuffers: Int = 0,
                voiceProcessingApplied: Bool = false, voiceProcessingNote: String? = nil,
                meetingFolder: String? = nil) {
        self.systemOn = systemOn
        self.micOn = micOn
        self.meetingOn = meetingOn
        self.dualMode = dualMode
        self.echoGuardOn = echoGuardOn
        self.isPaused = isPaused
        self.echoSuppressed = echoSuppressed
        self.mixFrames = mixFrames
        self.micBuffers = micBuffers
        self.systemBuffers = systemBuffers
        self.voiceProcessingApplied = voiceProcessingApplied
        self.voiceProcessingNote = voiceProcessingNote
        self.meetingFolder = meetingFolder
    }
}

/// 分开识别模式下主窗口舞台的一条当前句（按来源分两栏显示）。
public struct LaneCaption: Equatable, Sendable {
    public var source: String
    public var target: String
    public var targetState: TargetState
    public var provisional: Bool
    /// 过程验证定稿失败后保留原文 / 未修正结果（F6）
    public var degraded: Bool
    /// 车道句号与原文版本（复核采纳时用来确认屏幕字幕就是同一句；P1-2）
    public var sentenceID: Int?
    public var revision: Int
    /// P1-4：该车道这句完整译文首次上屏的时刻（stage.clock.now() 基准；0 = 尚无完整译文）。
    /// 复核回改只看它是否在 2.5s 窗口内，避免读者已开始读的字幕被“变魔术”。
    public var fullShownAt: Double
    public init(source: String = "", target: String = "", provisional: Bool = false, degraded: Bool = false,
                sentenceID: Int? = nil, revision: Int = 0,
                targetState: TargetState? = nil, targetLocale: String = "zh-Hans") {
        self.source = source
        self.provisional = provisional
        self.degraded = degraded
        self.sentenceID = sentenceID
        self.revision = revision
        self.fullShownAt = 0
        if let targetState {
            self.targetState = targetState
            self.target = targetState.text
        } else {
            let st = TargetStateValidator.make(source: source, candidate: target,
                                               targetLocale: targetLocale, provisional: provisional)
            self.targetState = st
            self.target = st.text
        }
    }

    public mutating func applyTarget(_ candidate: String, source: String, targetLocale: String,
                                     provisional: Bool, degraded: Bool, revision: Int) {
        self.source = source
        let st = TargetStateValidator.make(source: source, candidate: candidate,
                                           targetLocale: targetLocale, provisional: provisional)
        self.targetState = st
        self.target = st.text
        self.provisional = provisional
        self.degraded = degraded
        self.revision = max(self.revision, revision)
    }
}
