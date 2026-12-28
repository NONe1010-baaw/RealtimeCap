import AppKit
import AVFoundation
import Foundation
import RTCore
import SwiftUI
import RTModel
import RTASR
import RTTranslation
import RTStyle
import RTVerify
import RTPipeline
import RTUI

// MARK: - 验收探针（RTCAP_VERIFYPROBE=YES）

extension ProbeHost {
    /// 不开界面，直接走「体验验证」页的同一套代码路径（按钮动作就是 `verify.runAll(provider:)`）：
    ///   1) `verify.runAll` → 等结束；
    ///   2) 按 `verifyprobe: all running=… elapsed=… summary=…` / `verifyprobe: step N 名称 状态 毫秒 detail=…`
    ///      的格式逐项打印（格式沿用旧探针）；3) 打印总评与报告文本；4) 打印 `verifyprobe: done`。
    @MainActor
    public func runVerifyProbe() {
        Task { @MainActor in
            let v = self.verify
            func log(_ s: String) { Log.write(s) }
            let t0 = Date()
            v.runAll(provider: self)
            let deadline = Date().addingTimeInterval(200)
            while v.running && Date() < deadline {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            log(String(format: "verifyprobe: all running=%@ elapsed=%.1fs summary=%@",
                       v.running ? "1" : "0", Date().timeIntervalSince(t0), v.summary))
            for k in VerifyCheckKind.allCases {
                let r = v.results[k] ?? VerifyCheckResult()
                log(String(format: "verifyprobe: step %d %@ %@ %.0fms detail=%@",
                           k.index, k.title, r.health.rawValue, r.ms, r.detail))
            }
            log("verifyprobe: verdict=\(v.verdict)")
            let report = v.reportText.replacingOccurrences(of: "\n", with: " ⏎ ")
            log("verifyprobe: report len=\(v.reportText.count) text=\(report)")
            log("verifyprobe: done")
        }
    }
}
