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

    /// 模型管理的两条分支都要走一遍:
    /// 已装 → `assetInstallationRequest` 返回 nil,必须报「本来就在本机」而不是「下载失败」;
    /// 未装 → 才真去装。这里只跑前者(后者会真的往用户机器上装包)。
    public func runModelProbe() {
        Task {
            await models.refresh(source: sourceLocale, target: targetLocale)
            trace("modelprobe: refresh asr=\(models.asr.label) mt=\(models.mt.label)")

            await models.downloadASR(source: sourceLocale)
            trace("modelprobe: asr-download asr=\(models.asr.label) note=\(models.note)")

            await models.downloadTranslation(source: sourceLocale, target: targetLocale)
            trace("modelprobe: mt-download mt=\(models.mt.label) note=\(models.note)")
            trace("modelprobe: done 翻译方式=\(translationMode.rawValue) 通道=\(engine.activeBackend)")
        }
    }


    /// 「手动管理」是否真的拦住了下载 —— 用一个**一定没装**的语言跑到模型检查那一步。
    ///
    /// 为什么不直接看界面文案:文案只能证明"写了这句话",证明不了
    /// `prepare()` 真的在下载前就返回。这里走 `makeTranscriber`(和正式启动同一个构造点),
    /// 抛出的 `ModelUnavailable.manual` 就是"没装、按手动停下"的硬证据。
    /// 自动模式只打印一行状态,不去试装:那会真往用户机器上下几十上百 MB。
    public func runModelPolicyProbe() {
        Task {
            trace("modelpolicy: autoInstallModels=\(autoInstallModels ? 1 : 0)")
            guard !autoInstallModels else {
                trace("modelpolicy: auto=skipped(不试装)")
                return
            }
            let probeLocale = Locale(identifier: "ja-JP")
            let tr = makeTranscriber(locale: probeLocale)
            do {
                try await tr.prepare()
                trace("modelpolicy: manual=prepared(意外:ja 竟然已装或自动下载了)")
            } catch let e as StreamTranscriber.ModelUnavailable {
                trace("modelpolicy: manual=stopped manual_flag=\(e.manual ? 1 : 0)")
            } catch {
                trace("modelpolicy: manual=other \(error)")
            }
        }
    }


    /// 把当前生效的设置在日志里打一行(sortedKeys,便于外部脚本逐项断言)。
    public func dumpEffectiveSettings(reason: String) {
        let s = styleStore.style
        let dict: [String: Any] = [
            "reason": reason,
            "opacity": s.opacity,
            "bgKind": s.background.kind.rawValue,
            "cornerRadius": s.background.cornerRadius,
            "fontFamily": s.font.family,
            "fontWeight": s.font.weight,
            "sourceScale": s.font.sourceScale,
            "fontSize": s.size.fontSize,
            "lineSpacing": s.size.lineSpacing,
            "maxLines": s.size.maxLines,
            "showTarget": s.showTarget,
            "showSource": s.showSource,
            "keepPrevious": s.hold.keepPrevious,
            "holdMode": s.hold.mode.rawValue,
            "holdSeconds": s.hold.seconds,
            "anchor": s.position.anchor.rawValue,
            "offsetX": s.position.offsetX,
            "offsetY": s.position.offsetY,
            "maxWidthRatio": s.position.maxWidthRatio,
            "autoWidth": s.position.autoWidth,
            "cuesCount": cues.count,
            "maxCuesInMemory": Self.maxCuesInMemory,
            "logLines": SubtitleLog.shared.lineCountOnDisk(),
            "pendingCount": pendingCount,
            "backlogAlpha": backlogAlpha,
            "provisional": targetIsProvisional,
            "cues": cues.map { ["s": String($0.source.prefix(40)), "t": String($0.target.prefix(40))] },
            "transitionMode": s.transition.mode.rawValue,
            "transitionDuration": s.transition.duration,
            "overlayOn": overlayOn,
            "clickThrough": clickThrough,
            "alwaysOnTop": alwaysOnTop,
            "translationMode": translationMode.rawValue,
            "autoInstallModels": autoInstallModels,
            "runMode": runMode.rawValue,
            "asrTransformerModel": asrTransformerModel.rawValue,
            "asrFallbackModel": asrFallbackModel.rawValue,
            "mtTransformerModel": mtTransformerModel.rawValue,
            "processReviewModel": processVerification.reviewModelChoice.rawValue,
            "fallbackThresholdMs": fallbackThresholdMs,
            "fallbackFailStreak": currentRoutingConfig().policy.failStreak,
            "fallbackRecoverStreak": currentRoutingConfig().policy.recoverStreak,
            "fallbackTrialIntervalSec": currentRoutingConfig().policy.trialIntervalSec,
            "mtRoute": engine.routeText,
            "asrActivePlan": asrActivePlan.tag,
            "sourceLocale": sourceLocale,
            "targetLocale": targetLocale,
            "speechEnabled": speech.enabled,
            "speechRate": speech.rate,
            "speechVolume": speech.volume,
            "speechVoice": speech.voiceID,
            "presets": styleStore.presets.map { $0.name },
            "presetIsCurrent": styleStore.presets.last.map { $0.style == styleStore.style } ?? false
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return }
        Log.write("settingsdump: \(json)")
    }

    /// 验收用:改一批设置(等价于用户拖滑块/点开关),不打开设置窗口,
    /// 然后回读 style.json —— 证明落盘不依赖设置窗口是否活着。
    public func runSettingsWriteProbe() {
        var s = styleStore.style
        s.opacity = 0.47
        s.background.kind = .liquidGlass
        s.background.cornerRadius = 21
        s.font.family = "STKaiti"
        s.font.weight = 7
        s.font.sourceScale = 0.62
        s.size.fontSize = 41
        s.size.lineSpacing = 9
        s.size.maxLines = 4
        // 两个显示开关各自独立落盘:一个关、一个开,才验得出"独立"
        s.showTarget = false
        s.showSource = true
        s.position.anchor = .topLeft
        s.position.offsetX = 0.38
        s.position.offsetY = 0.62
        s.position.maxWidthRatio = 0.66
        styleStore.style = s

        // 预设也是用户数据:存一份当前样式,重启后应该还在
        styleStore.presets.removeAll()
        styleStore.addPreset(named: "验收预设A")

        clickThrough = false
        alwaysOnTop = false
        speech.enabled = false
        speech.rate = 0.61
        speech.volume = 0.42
        speech.voiceID = ""
        trace("settingswrite: 已改样式与开关,等待防抖落盘")

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self else { return }
            let url = self.styleStore.fileURL
            let data = (try? Data(contentsOf: url)) ?? Data()
            let text = String(data: data, encoding: .utf8) ?? ""
            let ok = text.contains("\"fontSize\":41") && text.contains("\"STKaiti\"")
            self.trace("settingswrite: style.json 落盘=\(ok) bytes=\(data.count) path=\(url.path)")
        }
    }


    /// 验收用:模拟用户在设置页拖滑块,确认样式链路(预览刷新 + 面板重排 + 存盘)通着。
    public func runSettingsProbe() {
        if !overlayOn { overlayOn = true }
        previewOverlay(seconds: 120)

        // 切到设置标签并把主窗口提到最前,验证预览时浮层会让位。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            UserDefaults.standard.set("settings", forKey: "rootTab")
            self.overlay.setSettingsVisible(true)
            NSApp.windows.first { $0.title == "实时翻译" }?.makeKeyAndOrderFront(nil)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            var s = self.styleStore.style
            s.size.fontSize = 38
            s.opacity = 0.55
            s.background.color = RGBA(r: 0.12, g: 0.16, b: 0.30, a: 1)
            s.position.anchor = .topCenter
            s.position.offsetY = 0.4
            self.styleStore.style = s
            self.overlay.applyStyle(self.styleStore.style)
            self.trace("settingstest: 样式已改 fontSize=38 opacity=0.55 anchor=topCenter")
        }
    }

}
