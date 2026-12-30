import AppKit
import SwiftUI
import Foundation
import RTCore
import RTModel
import RTStyle
import RTVerify
import RTPipeline
import RTTranslation

// MARK: - 语言对条（识别语言 ⇄ 翻译语言）

public struct LanguageBarView<Model: AppFacade>: View {
    @ObservedObject public var model: Model
    public init(model: Model) { self._model = ObservedObject(wrappedValue: model) }

    // MARK: 语言对条（识别语言 ⇄ 翻译语言）
    //
    // 自绘的胶囊下拉 + 中间可点击的互换箭头（循环双向箭头），不用系统工具栏的 Liquid Glass 胶囊：
    // 两个下拉直接改识别语言（sourceLocale）与翻译语言（targetLocale），箭头一键对调方向。

    public var body: some View { languageBar }

    private var languageBar: some View {
        HStack(spacing: 8) {
            languagePill(
                label: "识别语言",
                title: asrLocaleName(model.sourceLocale),
                options: asrLocales.map { ($0.id, $0.name) },
                selection: Binding(get: { model.sourceLocale },
                                   set: { v in model.sourceLocale = v; model.refreshTranslationConfig() })
            )
            swapButton
            languagePill(
                label: "翻译为",
                title: mtLocaleName(model.targetLocale),
                options: mtLanguages.map { ($0.id, $0.name) },
                selection: Binding(get: { model.targetLocale },
                                   set: { v in model.targetLocale = v; model.refreshTranslationConfig() })
            )
            Text("实时翻译")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(.primary)
                .padding(.leading, 2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func languagePill(label: String, title: String,
                              options: [(id: String, name: String)],
                              selection: Binding<String>) -> some View {
        Menu {
            ForEach(options, id: \.id) { opt in
                Button {
                    selection.wrappedValue = opt.id
                } label: {
                    if opt.id == selection.wrappedValue {
                        Label(opt.name, systemImage: "checkmark")
                    } else {
                        Text(opt.name)
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .frame(height: 30)
            .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.07)))
            .overlay(Capsule(style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(model.isRunning)
        .accessibilityLabel(label)
        .help(label)
    }

    /// 中间这个可点的「循环双向箭头」：对调识别语言与翻译语言。
    private var swapButton: some View {
        let enabled = !model.isRunning && model.canSwapLanguages
        return Button {
            model.swapLanguages()
        } label: {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(enabled ? Color.primary.opacity(0.85) : Color.primary.opacity(0.28))
                .frame(width: 26, height: 26)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(model.isRunning ? "监听中不能切换语言"
              : (model.canSwapLanguages ? "交换识别语言与翻译语言" : "当前语言对不支持互换"))
        .accessibilityLabel("交换识别语言与翻译语言")
    }
}
