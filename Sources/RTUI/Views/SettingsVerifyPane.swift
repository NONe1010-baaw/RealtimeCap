import AppKit
import SwiftUI
import Foundation
import RTCore
import RTModel
import RTStyle
import RTVerify
import RTPipeline
import RTTranslation

extension SettingsView {
    // MARK: 验证（2026-12-27 新增，视图在 VerifyPane.swift）

    public var verifyPane: some View {
        VerifyPaneView(proc: model.processVerification, isRunning: model.isRunning, translationModel: model.mtTransformerModel, recommendation: model.recommendation)
    }

}
