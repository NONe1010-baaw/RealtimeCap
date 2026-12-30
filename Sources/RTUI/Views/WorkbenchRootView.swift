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

/// 主工作台根视图（2026-12-29 原生 SwiftUI 改造）：
/// NavigationSplitView 左侧仅「实时翻译」「模型」+ 底部只读 Core 运行状态；右侧 toolbar info.circle 打开只读 Pipeline Inspector。
public struct WorkbenchRootView<Model: AppFacade>: View {
    @ObservedObject public var model: Model
    @ObservedObject private var ui: WorkbenchUIState
    @ObservedObject private var store: ModelPackStore
    @ObservedObject private var speech: SpeechOutput
    @Environment(\.openWindow) private var openWindow

    public init(model: Model) {
        self._model = ObservedObject(wrappedValue: model)
        self._ui = ObservedObject(wrappedValue: model.workbenchUI)
        self._store = ObservedObject(wrappedValue: model.modelPackStore)
        self._speech = ObservedObject(wrappedValue: model.speech)
    }

    public var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            Group {
                switch ui.destination {
                case .live: LiveTranslationView(model: model)
                case .models: ModelManagementView(model: model)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .toolbar { workbenchToolbar }
        }
        .navigationSplitViewStyle(.balanced)
        .inspector(isPresented: $ui.inspectorShown) {
            PipelineInspectorView(model: model)
                .inspectorColumnWidth(min: 260, ideal: 300, max: 380)
        }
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
        .task {
            await store.waitForInitialScan()
            if !ui.onboardingAutoChecked {
                ui.onboardingAutoChecked = true
                if model.shouldPresentOnboarding() {
                    openWindow(id: "onboarding")
                }
            }
        }
    }


    private var captureNoneOn: Bool { !model.settings.captureSystemOn && !model.settings.captureMicOn }

    /// 窗口级工具栏：实时页放字幕/语音/开始或暂停停止，最右固定是只读管线 Inspector 开关（文档 3.1/5.2）。
    @ToolbarContentBuilder
    private var workbenchToolbar: some ToolbarContent {
        if ui.destination == .live {
            ToolbarItem(placement: .primaryAction) {
                Toggle(isOn: $model.settings.overlayOn) {
                    Label("字幕", systemImage: model.overlayOn ? "text.bubble.fill" : "text.bubble")
                }
                .toggleStyle(.button)
                .labelStyle(.titleAndIcon)
                .help(model.overlayOn ? "字幕：显示中（⌘⇧S 切换）" : "字幕：已隐藏（⌘⇧S 切换）")
                .accessibilityLabel("字幕")
            }
            ToolbarItem(placement: .primaryAction) {
                Toggle(isOn: $speech.enabled) {
                    Label("语音", systemImage: speech.enabled
                          ? (speech.speaking ? "speaker.wave.2.fill" : "speaker.wave.2")
                          : "speaker.slash")
                }
                .toggleStyle(.button)
                .labelStyle(.titleAndIcon)
                .help(speech.enabled ? "语音：朗读译文（⌘⇧V 切换）" : "语音：不朗读（⌘⇧V 切换）")
                .accessibilityLabel("语音")
            }
            ToolbarItem(placement: .primaryAction) {
                if model.isRunning {
                    Button(model.isPaused ? "继续" : "暂停") {
                        if model.isPaused { model.resume() } else { model.pause() }
                    }
                    .disabled(model.isPaused && captureNoneOn)
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                    .help(model.isPaused
                          ? (captureNoneOn ? "先打开「电脑内部」或「外部」才能继续" : "继续监听（⌘⇧P）")
                          : "暂停采集（⌘⇧P）：可在暂停期间修改采集来源与会议模式")
                } else {
                    Button("开始") {
                        model.start()
                    }
                    .disabled(captureNoneOn)
                    .keyboardShortcut(.return, modifiers: [.command])
                    .buttonStyle(.borderedProminent)
                    .help(captureNoneOn ? "先打开「电脑内部」或「外部」" : "开始监听（⌘↩）")
                }
            }
            if model.isRunning {
                ToolbarItem(placement: .primaryAction) {
                    Button("停止") {
                        model.stop(reason: "主窗口按钮")
                    }
                    .keyboardShortcut(.return, modifiers: [.command])
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        ToolbarItem(placement: .primaryAction) {
            Button {
                ui.inspectorShown.toggle()
            } label: {
                Image(systemName: "info.circle")
            }
            .help("管线检查器（只读）")
            .accessibilityLabel("管线检查器")
        }
    }

    private var sidebar: some View {
        // 不用 List(selection:)：macOS 在打开调度中心/窗口失去 key 状态时会用系统的
        // inactive 选中态重绘侧边栏，选中图标在白色与强调色之间闪一下。这里用自绘行
        // 固定选中态配色（蓝底白图标、未选中强调色图标），不再跟随窗口 key 状态变化。
        List {
            SidebarItemRow(title: "实时翻译", systemImage: "captions.bubble",
                           isSelected: ui.destination == .live) {
                ui.destination = .live
            }
            .listRowInsets(EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 6))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)

            SidebarItemRow(title: "模型管理", systemImage: "shippingbox",
                           isSelected: ui.destination == .models) {
                ui.destination = .models
            }
            .listRowInsets(EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 6))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 150, ideal: 180, max: 230)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack(spacing: 7) {
                Circle()
                    .fill(model.isRunning ? Color.green : Color.secondary.opacity(0.55))
                    .frame(width: 7, height: 7)
                Text(model.isRunning ? "Core 运行中" : "Core 已停止")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(.bar)
            .overlay(alignment: .top) { Divider() }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(model.isRunning ? "Core 运行中" : "Core 已停止")
        }
    }
}


/// 侧边栏自绘导航行：固定选中配色，不依赖系统 List 选中态在 key/inactive 窗口间的切换。
private struct SidebarItemRow: View {
    let title: String
    let systemImage: String
    let isSelected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: 15, weight: .regular))
                    .frame(width: 20, height: 18)
                    .foregroundStyle(isSelected ? Color.white : Color.accentColor)
                Text(title)
                    .font(.body)
                    .foregroundStyle(isSelected ? Color.white : Color.primary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isSelected ? Color.accentColor : (hovering ? Color.primary.opacity(0.08) : Color.clear))
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .transaction { $0.animation = nil }
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
