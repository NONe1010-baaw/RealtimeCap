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

@MainActor
extension ProbeHost {
    public func startDemo() {
        // 和正式采集同一条规则:关着「字幕」就不该冒出浮层。
        // 原先这里无条件 show,于是「字幕关着、Demo 一跑浮层又出现」——
        // 验收时表现为开关像没生效(调试通道也不该有自己的规矩)。
        if overlayOn { showOverlay() }
        let samples: [(String, String)] = [
            ("I'll be there in five minutes.", "我五分钟后到。"),
            ("The thing about this plan is that nobody actually read it before they signed it.",
             "这个计划的问题在于,签字之前根本没有人真正读过它。"),
            ("Look at that.", "你看那个。"),
            ("We need to talk about what happened last night, because it changes everything we thought we knew.",
             "我们得谈谈昨晚发生的事,因为它推翻了我们原本以为知道的一切。"),
            ("And then, when everything had finally settled down, she turned to me and asked the one question I had been dreading all along.",
             "然后,当一切终于尘埃落定的时候,她转过身来问了我那个我一直害怕被问到的问题,而我根本不知道该怎么回答她。")
        ]
        demoTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let s = samples[self.demoTick % samples.count]
                self.demoTick += 1
                // 演示通道也走「顶上去」:调试路径和正式路径必须是同一条规矩,
                // 否则又是「Demo 里看着好好的,真跑起来两码事」。
                self.pushCurrentUp()
                self.currentSource = s.0
                self.currentTarget = s.1
                Log.write("demo: \(self.demoTick) \(s.1.prefix(12))")
            }
        }
        if let t = demoTimer { RunLoop.main.add(t, forMode: .common) }
    }
}
