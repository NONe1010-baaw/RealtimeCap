import Foundation
import RTModel

/// 主窗口舞台空状态的纯文案决策（可单测，不依赖 SwiftUI 渲染）。
/// 规则：空态必须跟随舞台生命周期——监听中显示聆听中，暂停显示已暂停，只有停止/空闲才引导点按「开始」。
public struct StageEmptyCopy: Equatable, Sendable {
    public let title: String
    public let description: String

    public init(title: String, description: String) {
        self.title = title
        self.description = description
    }

    public static func make(displayState: StageDisplayState,
                            asrIssue: String?,
                            asrDNSBroken: Bool,
                            permissionHint: Bool,
                            errorText: String?,
                            captureNoneOn: Bool,
                            stoppedHint: String,
                            listeningHint: String,
                            awaitingAuthorization: Bool = false) -> StageEmptyCopy {
        let title: String
        if asrIssue != nil {
            title = "尚未就绪"
        } else if awaitingAuthorization {
            title = "等待系统授权…"
        } else {
            switch displayState {
            case .live: title = "正在聆听…"
            case .paused: title = "已暂停"
            case .idle, .stopped: title = "开始播放后点按「开始」"
            }
        }

        let description: String
        if let issue = asrIssue {
            description = asrDNSBroken
                ? issue + "\n可将 DNS 设置为 223.5.5.5 或 119.29.29.29，然后点按「重试」。"
                : issue
        } else if awaitingAuthorization {
            description = "请在系统弹窗中允许「系统音频录制」或麦克风访问；授权后会自动继续。"
        } else if permissionHint {
            description = errorText ?? "需要在 系统设置 › 隐私与安全性 › 系统音频录制 中授权本 App"
        } else if captureNoneOn {
            description = "先打开「电脑内部」或「外部」"
        } else {
            switch displayState {
            case .live: description = listeningHint
            case .paused: description = "点按「继续」恢复监听"
            case .idle, .stopped: description = stoppedHint
            }
        }
        return StageEmptyCopy(title: title, description: description)
    }
}
