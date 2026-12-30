import AppKit
import SwiftUI
import Foundation
import RTCore
import RTModel
import RTStyle
import RTVerify
import RTPipeline
import RTTranslation

// MARK: - 菜单项

/// 菜单栏和 ⌘, 都打开独立的设置窗口(Window id: "settings")。
/// HIG: 设置入口放 App 菜单(⌘,),不要占窗口工具栏的位置。
public struct SettingsMenuButton: View {
    @Environment(\.openWindow) private var openWindow
    public init() {}

    public var body: some View {
        Button("设置…") {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "settings")
        }
        .keyboardShortcut(",", modifiers: .command)
    }
}

/// 主窗口根视图:实时翻译。翻译会话挂在最外层,窗口在就不断。
public struct AppWindowView<Model: AppFacade>: View {
    @ObservedObject public var model: Model
    @Environment(\.openWindow) private var openWindow

    public init(model: Model) {
        self._model = ObservedObject(wrappedValue: model)
    }

    public var body: some View {
        LiveTranslationView(model: model)
            .translationTask(model.translationConfig) { session in
                model.engine.attach(session)
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 400_000_000)
                }
                model.engine.detach()
            }
            .onAppear {
                model.refreshTranslationConfig()
                Task { await model.checkPairStatus() }
                if UserDefaults.standard.bool(forKey: "RTCAP_OPENSETTINGS") {
                    openWindow(id: "settings")
                }
            }
    }
}

/// 菜单内容不会随 AppModel 里嵌套的 ObservableObject 刷新,
/// 单独包一层观察 speech,否则菜单里的勾选状态永远是旧的。
///
/// 用 Toggle 而不是「开启朗读 / 关闭朗读」按钮:按钮的标题会随状态变,
/// 用户关掉之后看到的是另一句话,很容易以为菜单里多出了一个新开关。
/// 固定叫「语音」、只改勾选状态,和主界面工具栏的叫法保持一致。
public struct SpeechToggle: View {
    @ObservedObject public var speech: SpeechOutput
    public init(speech: SpeechOutput) { _speech = ObservedObject(wrappedValue: speech) }

    public var body: some View {
        Toggle("语音", isOn: $speech.enabled)
    }
}

