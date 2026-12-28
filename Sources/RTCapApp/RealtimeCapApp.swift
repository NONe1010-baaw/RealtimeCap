import SwiftUI
import RTCore
import RTModel
import RTASR
import RTTranslation
import RTStyle
import RTVerify
import RTPipeline
import RTUI
import RTProbes

@main
struct RealtimeCapApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @ObservedObject private var model = AppModel.shared

    var body: some Scene {
        Window("实时翻译", id: "live") {
            AppWindowView(model: model)
                .frame(minWidth: 760, minHeight: 570)
        }
        .defaultSize(width: 960, height: 720)
        .defaultLaunchBehavior(.presented)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .appSettings) {
                SettingsMenuButton()
            }
            CommandMenu("控制") {
                Button(model.isRunning ? "停止翻译" : "开始翻译") {
                    model.isRunning ? model.stop(reason: "菜单:控制") : model.start()
                }
                .keyboardShortcut(.return, modifiers: [.command])
                .disabled(!model.isRunning && !model.settings.captureSystemOn && !model.settings.captureMicOn)

                if model.isRunning {
                    Button(model.isPaused ? "继续" : "暂停") {
                        if model.isPaused { model.resume() } else { model.pause() }
                    }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                    .disabled(model.isPaused && !model.settings.captureSystemOn && !model.settings.captureMicOn)
                }

                Divider()

                // 两个开关都用 Toggle,标题固定、状态靠勾选表达。
                // 之前用会改标题的 Button:"隐藏字幕浮层"↔"显示字幕浮层"、
                // "关闭朗读"↔"开启朗读" —— 关掉之后看到的是另一句话,
                // 看起来就像菜单里凭空多出一个新开关,也分不清谁控制谁。
                Toggle("字幕浮层", isOn: $model.overlayOn)
                    .keyboardShortcut("s", modifiers: [.command, .shift])

                Button("预览字幕样式") {
                    model.previewOverlay()
                }

                SpeechToggle(speech: model.speech)
                    .keyboardShortcut("v", modifiers: [.command, .shift])
            }
        }

        // 设置是独立窗口(HIG:settings window,不占主窗口的标签)。
        // ⌘, 与「实时翻译 › 设置…」由 SettingsMenuButton 打开它。
        Window("设置", id: "settings") {
            SettingsView(model: model)
                .frame(minWidth: 620, minHeight: 520)
        }
        .defaultSize(width: 680, height: 720)
        .defaultLaunchBehavior(.suppressed)

        MenuBarExtra("实时翻译", systemImage: "captions.bubble") {
            Button(model.isRunning ? "停止翻译" : "开始翻译") {
                model.isRunning ? model.stop(reason: "菜单栏图标") : model.start()
            }
            Divider()
            Toggle("字幕浮层", isOn: $model.overlayOn)
            Button("预览字幕样式") { model.previewOverlay() }
            SpeechToggle(speech: model.speech)
            Divider()
            SettingsMenuButton()
            Divider()
            Button("退出") { NSApplication.shared.terminate(nil) }
        }
    }
}