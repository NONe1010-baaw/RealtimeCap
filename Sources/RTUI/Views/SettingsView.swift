import AppKit
import SwiftUI
import Foundation
import RTCore
import RTModel
import RTStyle
import RTVerify
import RTPipeline
import RTTranslation
import RTModels

// MARK: - 设置窗口

/// 设置窗口:独立 Window(id: "settings")。顶部 4 个自绘纯文字页签（通用 / 字幕 / 模型 / 验证）,
/// 不用系统分段控件（系统那套是 Liquid Glass 玻璃胶囊）。窗口标题固定为「设置」。
public struct SettingsView<Model: AppFacade>: View {
    @ObservedObject public var model: Model
    @ObservedObject public var store: StyleStore
    @ObservedObject public var ui: SettingsUIState
    @ObservedObject public var speech: SpeechOutput
    /// 嵌套的 ObservableObject 不会随 model 一起刷新,必须单独观察,
    /// 否则点了「下载」界面一直停在「未安装」。
    @ObservedObject public var models: LocalModelManager
    /// 翻译路由（当前翻译通道文案）也单独观察
    @ObservedObject public var engine: TranslationEngine
    /// 「验证」页的状态中心（体验验证）
    @ObservedObject public var verify: VerifyCenter
    @Environment(\.openWindow) private var openWindow

    public init(model: Model) {
        self.model = model
        self._store = ObservedObject(wrappedValue: model.styleStore)
        self._ui = ObservedObject(wrappedValue: model.settingsUI)
        self._speech = ObservedObject(wrappedValue: model.speech)
        self._models = ObservedObject(wrappedValue: model.models)
        self._engine = ObservedObject(wrappedValue: model.engine)
        self._verify = ObservedObject(wrappedValue: model.verify)
    }

    public var body: some View {
        VStack(spacing: 0) {
            settingsTabs
            Divider().opacity(0.5)
            Group {
                switch ui.settingsPane {
                case .general: generalPane
                case .subtitles: subtitlesPane
                case .models: modelsPane
                case .verify: verifyPane
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // 设置窗口可见时把字幕浮层压到主窗口下面,别挡住预览。
        .onAppear { model.overlay.setSettingsVisible(true) }
        .onDisappear { model.overlay.setSettingsVisible(false) }
        .task {
            model.refreshLocalModelFiles()
            await models.refresh(source: model.sourceLocale, target: model.targetLocale)
            await model.checkOfflineModels()
        }
        .onChange(of: model.sourceLocale) { _, _ in
            Task {
                await models.refresh(source: model.sourceLocale, target: model.targetLocale)
                await model.checkOfflineModels()
            }
        }
        .onChange(of: model.targetLocale) { _, _ in
            Task {
                await models.refresh(source: model.sourceLocale, target: model.targetLocale)
                await model.checkOfflineModels()
            }
        }
    }

    /// 打开主工作台并切到「模型」页（设置 › 模型 底部「管理模型包…」入口）。
    public func openModelManagement() {
        model.workbenchUI.destination = .models
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: "live")
    }

    /// 顶部 4 个页签：自绘纯文字（圆角底 + 描边；选中填深一点 + 加粗），不用系统玻璃材质。
    private var settingsTabs: some View {
        HStack(spacing: 6) {
            ForEach(SettingsPane.allCases) { p in
                let selected = ui.settingsPane == p
                Button {
                    ui.settingsPane = p
                } label: {
                    Text(p.label)
                        .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.primary : Color.secondary)
                        .padding(.horizontal, 14)
                        .frame(height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color.primary.opacity(selected ? 0.14 : 0.07)))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
                        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("设置页：\(p.label)")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(nsColor: .windowBackgroundColor))
    }

}
