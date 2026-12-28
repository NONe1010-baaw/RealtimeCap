import AppKit
import SwiftUI

extension SettingsView {
    // MARK: 验证（2026-12-27 新增，视图在 VerifyPane.swift）

    var verifyPane: some View {
        VerifyPaneView(model: model, proc: model.processVerification)
    }

}
