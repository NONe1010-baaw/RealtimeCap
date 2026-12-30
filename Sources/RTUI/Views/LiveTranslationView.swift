import AppKit
import SwiftUI
import Foundation
import RTCore
import RTModel
import RTStyle
import RTVerify
import RTPipeline
import RTTranslation

// MARK: - 实时翻译窗口

public struct LiveTranslationView<Model: AppFacade>: View {
    @ObservedObject public var model: Model
    @Environment(\.openWindow) private var openWindow

    public init(model: Model) {
        self._model = ObservedObject(wrappedValue: model)
    }

    public var body: some View {
        VStack(spacing: 0) {
            LanguageBarView(model: model)
            Divider().opacity(0.6)
            CaptureBarView(model: model)
            Divider().opacity(0.6)
            if let warning = model.inputSilentWarning {
                InputSilentBanner(text: warning)
            }
            LiveSubtitleStageView(model: model)
            Divider()
            HistoryListView(model: model)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .safeAreaInset(edge: .bottom, spacing: 0) { LiveStatusBarView(model: model) }
    }
}


/// P2-6：连续 8s 未检测到声音时主窗口的醒目横幅；恢复输入后自动消失。
private struct InputSilentBanner: View {
    let text: String
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "speaker.slash.fill")
                .foregroundStyle(.orange)
            Text(text)
                .font(.callout.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(Color.orange.opacity(0.14))
        .overlay(alignment: .bottom) { Divider().opacity(0.4) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(text)
    }
}
